import "./styles/tokens.css"
import "./styles/app.css"
import "./styles/overlays.css"
import "./styles/skins.css"

import type { Actions } from "./actions"
import {
  AuthError,
  CommandFault,
  type SocketHandle,
  cmd,
  connectSocket,
  fetchInfo,
  loginWithSecret,
  logout,
  setUnauthorizedHandler,
} from "./api"
import { clear, el } from "./dom"
import { formatFault, isAccountGoogle, isStaleFault } from "./format"
import { isMailFragment, parseMailFragment } from "./mail_link"
import { parseRecipientInput } from "./sanitize"
import { getSkin, isUiKind } from "./skins"
import { unreadSummary } from "./skins/shared"
import { DEFAULT_PREFS, applyPrefs, loadPrefs, savePrefs } from "./theme"
import type {
  AppState,
  AttachmentData,
  ComposeState,
  ConvKey,
  DirectoryData,
  DraftData,
  DraftMode,
  DraftRowData,
  MessageAttachment,
  PaletteMode,
  ReaderWithBodiesData,
  RichBodyData,
  SearchPageData,
  SubmissionData,
  ThreadRow,
  ViewData,
} from "./types"
import { renderBand } from "./views/band"
import { canPickFrom } from "./views/compose"
import { renderFolders } from "./views/folders"
import { draftCursorId, isDraftsScope, threadCursorId } from "./views/list"
import { renderLogin } from "./views/login"
import { renderPalette, renderPaletteList } from "./views/palette"
import { renderSettings } from "./views/settings"

const PAGE_LIMIT = 40

const state: AppState = {
  screen: "loading",
  info: null,
  prefs: (() => {
    const prefs = loadPrefs()
    const ui = new URLSearchParams(window.location.search).get("ui")
    return isUiKind(ui) ? { ...prefs, layout: ui } : prefs
  })(),
  dir: null,
  revision: 0,
  offline: false,
  checking: false,
  scope: "@inboxes",
  tab: null,
  epoch: 1,
  view: null,
  rows: [],
  draftRows: [],
  nextCursor: null,
  loadingList: false,
  loadingMore: false,
  listError: "",
  cursorKey: null,
  searchQuery: null,
  searchHits: [],
  searchTotal: 0,
  searchNext: null,
  reader: null,
  compose: null,
  palette: { kind: "closed" },
  paletteQuery: "",
  paletteIndex: 0,
  foldersOpen: false,
  settingsOpen: false,
  undoStack: [],
  toast: null,
  loginError: "",
  loginBusy: false,
}

applyPrefs(state.prefs)

// Follow OS color scheme when mode === "system"
const darkMedia = window.matchMedia("(prefers-color-scheme: dark)")
darkMedia.addEventListener("change", () => {
  if (state.prefs.mode === "system") {
    applyPrefs(state.prefs)
    if (state.settingsOpen) renderOverlay()
  }
})

const root = document.getElementById("app")!
const viewport = window.visualViewport
if (viewport) {
  const updateViewport = () => {
    const style = document.documentElement.style
    // Keep pinch-to-zoom native. At normal scale, iOS may pan and shrink the
    // visible viewport for the keyboard without resizing the layout viewport.
    if (viewport.scale !== 1) {
      style.removeProperty("--viewport-height")
      style.removeProperty("--viewport-top")
      return
    }
    style.setProperty("--viewport-height", `${viewport.height}px`)
    style.setProperty("--viewport-top", `${viewport.offsetTop}px`)
  }
  viewport.addEventListener("resize", updateViewport)
  viewport.addEventListener("scroll", updateViewport)
  window.addEventListener("pageshow", updateViewport)
  updateViewport()
}

let shellEl: HTMLElement | null = null
const overlaySlot = el("div", { id: "overlay-slot" })
const toastSlot = el("div", { id: "toast-slot", "aria-live": "polite" })
document.body.appendChild(overlaySlot)
document.body.appendChild(toastSlot)

let socket: SocketHandle | null = null
let toastTimer: number | null = null
let toastSeq = 0
let autosaveTimer: number | null = null
let refreshTimer: number | null = null
let readerSeq = 0

function wireScope(scope: string): unknown {
  if (scope === "@inboxes") return "Inboxes"
  if (scope === "@starred") return "Starred"
  return { Mailbox: scope }
}

function triageScope(): string {
  if (state.searchQuery !== null || (state.screen === "reader" && state.reader?.linked)) return "@live"
  return state.scope
}

function listCursorIds(): string[] {
  if (state.searchQuery !== null) {
    return state.searchHits.map((h) => threadCursorId(h.row.key))
  }
  if (isDraftsScope(state)) {
    const scopeAccount = state.dir?.boxes.find((b) => b.id === state.scope)?.account ?? ""
    const ids = state.draftRows
      .filter((d) => !scopeAccount || d.account === scopeAccount)
      .map((d) => draftCursorId(d.id))
    for (const r of state.rows) {
      if ("Thread" in r) ids.push(threadCursorId(r.Thread.key))
    }
    return ids
  }
  const ids: string[] = []
  for (const r of state.rows) {
    if ("Thread" in r) ids.push(threadCursorId(r.Thread.key))
  }
  return ids
}

function visibleThreads(): ThreadRow[] {
  if (state.searchQuery !== null) return state.searchHits.map((h) => h.row)
  const out: ThreadRow[] = []
  for (const r of state.rows) {
    if ("Thread" in r) out.push(r.Thread)
  }
  return out
}

function findThreadByCursor(cursor: string | null): ThreadRow | null {
  if (!cursor || cursor.startsWith("draft:")) return null
  return visibleThreads().find((t) => threadCursorId(t.key) === cursor) ?? null
}

function defaultAccountId(): string {
  if (!state.dir || state.dir.accounts.length === 0) return ""
  const box = state.dir.boxes.find((b) => b.id === state.scope)
  if (box?.account) return box.account
  const canSend = state.dir.accounts.find((a) => a.rights.can_send)
  return (canSend ?? state.dir.accounts[0]).info.id
}

function backLabelForCurrentList(): string {
  if (state.searchQuery !== null) return "Search"
  if (state.scope === "@inboxes") {
    const tabId = state.tab ?? state.view?.active_tab ?? "important"
    const tab = state.view?.tabs?.find((t) => t.id === tabId)
    return tab?.name || "Inbox"
  }
  const u = state.dir?.unified.find((b) => b.id === state.scope)
  if (u) return u.name
  const b = state.dir?.boxes.find((x) => x.id === state.scope)
  if (b) {
    if (b.role === "inbox") {
      const a = state.dir?.accounts.find((x) => x.info.id === b.account)
      return a?.info.name || a?.info.address || b.name
    }
    return b.leaf || b.name
  }
  return "Back"
}

function syncOverlayClass(): void {
  if (!shellEl) return
  const open = state.palette.kind !== "closed" || state.settingsOpen || state.foldersOpen
  shellEl.classList.toggle("has-overlay", open)
}

function render(preserveScroll: boolean | { list?: boolean; reader?: boolean } = false): void {
  const keepList = typeof preserveScroll === "boolean" ? preserveScroll : Boolean(preserveScroll.list)
  const keepReader = typeof preserveScroll === "boolean" ? preserveScroll : Boolean(preserveScroll.reader)
  const prevListScroll = keepList ? (root.querySelector<HTMLElement>(".list-scroll")?.scrollTop ?? 0) : 0
  const prevReaderScroll = keepReader ? (root.querySelector<HTMLElement>(".reader-scroll")?.scrollTop ?? 0) : 0
  const prevNavScroll = root.querySelector<HTMLElement>(".skin-sidebar-scroll")?.scrollTop ?? 0

  // Keep focus and caret in a text field across re-renders (e.g. background search refresh).
  const active = document.activeElement
  const restoreField =
    (active instanceof HTMLInputElement || active instanceof HTMLTextAreaElement) && root.contains(active)
      ? active
      : null
  const focusTag = restoreField?.tagName ?? null
  const focusLabel = restoreField?.getAttribute("aria-label") ?? null
  const focusClass = restoreField?.className ?? null
  const selStart = restoreField?.selectionStart ?? null
  const selEnd = restoreField?.selectionEnd ?? null

  clear(root)
  if (state.screen === "loading") {
    shellEl = el(
      "div",
      { class: "shell is-centered" },
      el("p", { class: "empty-sub" }, "Connecting…"),
    )
    root.appendChild(shellEl)
    return
  }

  if (state.screen === "login") {
    shellEl = renderLogin(state, actions)
    root.appendChild(shellEl)
    renderOverlay()
    renderToast()
    return
  }

  shellEl = getSkin(state.prefs.layout).renderShell({ state, actions })
  root.appendChild(shellEl)
  syncOverlayClass()

  if (prevListScroll > 0) {
    const sc = root.querySelector<HTMLElement>(".list-scroll")
    if (sc) sc.scrollTop = prevListScroll
  }
  if (prevReaderScroll > 0) {
    const sc = root.querySelector<HTMLElement>(".reader-scroll")
    if (sc) sc.scrollTop = prevReaderScroll
  }
  if (prevNavScroll > 0) {
    const sc = root.querySelector<HTMLElement>(".skin-sidebar-scroll")
    if (sc) sc.scrollTop = prevNavScroll
  }

  if (focusTag) {
    const fields = root.querySelectorAll<HTMLInputElement | HTMLTextAreaElement>(focusTag.toLowerCase())
    for (const field of fields) {
      const labelMatch = focusLabel !== null && field.getAttribute("aria-label") === focusLabel
      const classMatch = focusLabel === null && focusClass !== null && field.className === focusClass
      if (!labelMatch && !classMatch) continue
      field.focus({ preventScroll: true })
      if (selStart !== null && selEnd !== null) {
        try {
          field.setSelectionRange(selStart, selEnd)
        } catch {
          // Field does not support selection ranges.
        }
      }
      break
    }
  }

  renderOverlay()
  renderToast()
  updateTitle()
}

function updateTitle(): void {
  if (state.screen === "reader" && state.reader?.page?.title) {
    document.title = `${state.reader.page.title} — Crypt`
  } else if (state.screen === "compose") {
    document.title = state.compose?.subject ? `${state.compose.subject} — Crypt` : "New message — Crypt"
  } else if (state.scope === "@inboxes" && state.view) {
    const activeTab = state.view.tabs.find((t) => t.id === (state.tab ?? state.view?.active_tab))
    const unread = activeTab ? activeTab.unread : state.view.count.unread
    document.title = unread > 0 ? `(${unread}) Crypt` : "Crypt"
  } else {
    document.title = "Crypt"
  }
}

function renderOverlay(): void {
  clear(overlaySlot)
  if (state.palette.kind !== "closed") {
    overlaySlot.appendChild(renderPalette(state, actions))
  } else if (state.settingsOpen) {
    overlaySlot.appendChild(renderSettings(state, actions))
  } else if (state.foldersOpen) {
    overlaySlot.appendChild(renderFolders(state, actions))
  }
  syncOverlayClass()
}

function renderToast(): void {
  clear(toastSlot)
  const t = state.toast
  if (!t) return
  toastSlot.appendChild(
    el(
      "div",
      { class: `toast is-${t.tone}`, role: t.tone === "bad" ? "alert" : "status" },
      el("span", { class: "toast-text" }, t.text),
      t.actionLabel && t.onAction
        ? el(
            "button",
            {
              class: "toast-action",
              type: "button",
              onClick: () => {
                const fn = t.onAction
                dismissToast()
                fn?.()
              },
            },
            t.actionLabel,
          )
        : null,
    ),
  )
}

function showToast(
  text: string,
  tone: "quiet" | "warn" | "bad" = "quiet",
  durationMs = 4000,
  action?: { label: string; run: () => void },
): void {
  if (toastTimer !== null) window.clearTimeout(toastTimer)
  const id = ++toastSeq
  state.toast = {
    id,
    text,
    tone,
    actionLabel: action?.label,
    onAction: action?.run,
  }
  renderToast()
  toastTimer = window.setTimeout(() => {
    if (state.toast?.id === id) dismissToast()
  }, durationMs)
}

function dismissToast(): void {
  if (toastTimer !== null) {
    window.clearTimeout(toastTimer)
    toastTimer = null
  }
  state.toast = null
  renderToast()
}

function applyCursorDom(scrollIntoView: boolean): void {
  const prev = root.querySelector<HTMLElement>(".mail-row.is-cursor")
  if (prev) {
    if (prev.dataset.cursorId === state.cursorKey) {
      if (scrollIntoView) prev.scrollIntoView({ block: "nearest" })
      return
    }
    prev.classList.remove("is-cursor")
    prev.setAttribute("aria-selected", "false")
  }
  if (!state.cursorKey) return
  const rows = root.querySelectorAll<HTMLElement>(".mail-row")
  for (const row of rows) {
    if (row.dataset.cursorId === state.cursorKey) {
      row.classList.add("is-cursor")
      row.setAttribute("aria-selected", "true")
      if (scrollIntoView) row.scrollIntoView({ block: "nearest" })
      break
    }
  }
}

function updateBandOnly(): void {
  if (!shellEl || state.screen === "login" || state.screen === "loading") return
  if (state.prefs.layout === "zen") {
    const old = shellEl.querySelector(".band")
    if (old) old.replaceWith(renderBand(state, actions))
    return
  }
  const compact = window.innerWidth < (state.prefs.layout === "classic" ? 1120 : 680)
  const text = unreadSummary(state, compact)
  for (const node of shellEl.querySelectorAll<HTMLElement>("[data-status-summary]")) {
    node.textContent = text
  }
}

function updateComposeStatus(): void {
  const c = state.compose
  const node = document.getElementById("compose-status")
  if (!c || !node) return
  node.textContent = c.sending
    ? "Sending…"
    : c.saving
      ? "Saving…"
      : c.dirty
        ? "Unsaved"
        : c.status || "Saved"
}

function handleError(err: unknown, fallback?: string): void {
  if (err instanceof AuthError) return
  if (err instanceof CommandFault) {
    showToast(formatFault(err.fault), "bad", 5000)
    return
  }
  showToast(fallback || formatFault(err), "bad", 5000)
}

function enterLogin(error = ""): void {
  if (socket) {
    socket.close()
    socket = null
  }
  if (autosaveTimer !== null) {
    window.clearTimeout(autosaveTimer)
    autosaveTimer = null
  }
  state.screen = "login"
  state.dir = null
  state.view = null
  state.rows = []
  state.draftRows = []
  state.reader = null
  state.compose = null
  state.searchQuery = null
  state.searchHits = []
  state.searchTotal = 0
  state.searchNext = null
  state.cursorKey = null
  state.tab = null
  state.undoStack = []
  state.loadingList = false
  state.loadingMore = false
  state.epoch += 1
  state.palette = { kind: "closed" }
  state.settingsOpen = false
  state.foldersOpen = false
  state.loginError = error
  state.loginBusy = false
  dismissToast()
  render()
}

setUnauthorizedHandler(() => enterLogin(""))

async function loadDirectory(): Promise<DirectoryData | null> {
  try {
    const ans = await cmd<{ Directory: DirectoryData }>("Directory")
    if (ans?.Directory) {
      state.dir = ans.Directory
      if (ans.Directory.revision > state.revision) state.revision = ans.Directory.revision
      return ans.Directory
    }
  } catch (err) {
    if (err instanceof AuthError) return null
    throw err
  }
  return null
}

async function loadDraftRows(): Promise<void> {
  try {
    const ans = await cmd<{ DraftRows: DraftRowData[] }>({
      DraftRows: { account: null, limit: 200 },
    })
    state.draftRows = ans?.DraftRows ?? []
  } catch {
    // Non-fatal
  }
}

async function loadView(opts: { more?: boolean; quiet?: boolean; preserveScroll?: boolean } = {}): Promise<void> {
  const { more = false, quiet = false, preserveScroll = false } = opts
  const epoch = ++state.epoch
  if (more) state.loadingMore = true
  else if (!quiet) state.loadingList = true
  state.listError = ""
  if (!quiet) render(preserveScroll)

  const tabParam = state.scope === "@inboxes" ? state.tab : null
  const after = more ? state.nextCursor : null

  try {
    const [ans] = await Promise.all([
      cmd<{ View: ViewData }>({
        View: {
          preset: getSkin(state.prefs.layout).preset,
          route: {
            scope: wireScope(state.scope),
            stack: null,
            all: false,
            tab: tabParam,
            more: false,
            open: [],
          },
          epoch,
          after,
          limit: PAGE_LIMIT,
          at_revision: null,
        },
      }),
      isDraftsScope(state) && !more ? loadDraftRows() : Promise.resolve(),
    ])
    if (epoch !== state.epoch) return
    const v = ans.View
    state.view = v
    if (v.revision >= state.revision) state.revision = v.revision
    if (state.scope === "@inboxes" && v.active_tab && !state.tab) {
      state.tab = v.active_tab
    }
    state.nextCursor = v.next ?? null
    if (more) {
      // Avoid duplicate trailing day heading when paging
      const lastHeading = [...state.rows].reverse().find((r) => "Heading" in r)
      const incoming = v.rows.filter((r, i) => {
        if (i === 0 && "Heading" in r && lastHeading && "Heading" in lastHeading) {
          return r.Heading.key !== lastHeading.Heading.key
        }
        return true
      })
      state.rows = [...state.rows, ...incoming]
    } else {
      state.rows = v.rows
    }
    state.loadingList = false
    state.loadingMore = false
    const splitReader = state.screen === "reader" && getSkin(state.prefs.layout).hasSplitPane
    if ((state.screen === "list" || splitReader) && state.searchQuery === null) {
      render(preserveScroll || more)
    } else {
      updateTitle()
    }
  } catch (err) {
    if (epoch !== state.epoch || err instanceof AuthError) return
    state.loadingList = false
    state.loadingMore = false
    if (more) {
      handleError(err, "Couldn't load more mail.")
      render(true)
    } else {
      state.listError = err instanceof CommandFault ? formatFault(err.fault) : formatFault(err)
      render()
    }
  }
}

async function loadSearch(
  query: string,
  more = false,
  opts: { quiet?: boolean; preserveScroll?: boolean } = {},
): Promise<void> {
  const { quiet = false, preserveScroll = false } = opts
  const epoch = ++state.epoch
  if (more) state.loadingMore = true
  else if (!quiet) {
    state.loadingList = true
    state.searchHits = []
    state.searchTotal = 0
    state.searchNext = null
    state.cursorKey = null
  }
  state.listError = ""
  if (!quiet) render(more || preserveScroll)

  try {
    const ans = await cmd<{ SearchPage: SearchPageData }>({
      SearchMail: {
        text: query,
        scope: "@live",
        limit: PAGE_LIMIT,
        after: more ? state.searchNext : null,
      },
    })
    if (epoch !== state.epoch) return
    if (quiet && state.searchQuery === null) return
    const p = ans.SearchPage
    if (p.revision >= state.revision) state.revision = p.revision
    state.searchHits = more ? [...state.searchHits, ...p.hits] : p.hits
    state.searchTotal = p.total
    state.searchNext = p.more ? p.next : null
    state.loadingList = false
    state.loadingMore = false
    if (quiet) {
      if (state.cursorKey && !listCursorIds().includes(state.cursorKey)) state.cursorKey = null
      const splitReader = state.screen === "reader" && getSkin(state.prefs.layout).hasSplitPane
      if ((state.screen === "list" || splitReader) && state.searchQuery !== null) {
        render(preserveScroll)
      } else {
        updateTitle()
      }
      return
    }
    render(more || preserveScroll)
  } catch (err) {
    if (epoch !== state.epoch || err instanceof AuthError) return
    state.loadingList = false
    state.loadingMore = false
    if (quiet) return
    state.listError = err instanceof CommandFault ? formatFault(err.fault) : formatFault(err)
    render(more || preserveScroll)
  }
}

function scheduleRefresh(): void {
  if (refreshTimer !== null) return
  refreshTimer = window.setTimeout(async () => {
    refreshTimer = null
    if (state.screen === "login" || state.screen === "loading") return
    try {
      await loadDirectory()
      if (state.searchQuery !== null) {
        await loadSearch(state.searchQuery, false, { quiet: true, preserveScroll: true })
      } else {
        await loadView({ quiet: true, preserveScroll: true })
      }
      if (state.screen === "reader" && state.reader) {
        await refreshReader(state.reader.key)
      }
      if (state.palette.kind === "aliases" || state.palette.kind === "fromDraft" || state.palette.kind === "fromDefault") {
        const listEl = document.getElementById("palette-list")
        if (listEl) renderPaletteList(listEl, state, actions)
      }
      if (state.settingsOpen || state.foldersOpen) renderOverlay()
    } catch {
      // Quiet background refresh
    }
  }, 300)
}

async function openConversation(key: ConvKey, linked = false): Promise<void> {
  const threads = visibleThreads()
  const idx = threads.findIndex((t) => t.key.account === key.account && t.key.id === key.id)
  const total = state.searchQuery !== null ? state.searchTotal : (state.view?.count.total ?? threads.length)
  const seq = ++readerSeq

  state.screen = "reader"
  state.foldersOpen = false
  state.reader = {
    key,
    linked,
    index: idx >= 0 ? idx + 1 : 0,
    total,
    backLabel: backLabelForCurrentList(),
    loading: true,
    loadingEarlier: false,
    error: "",
    page: null,
    bodies: new Map(),
    loadingBodies: new Set(),
    expanded: new Set(),
    copiedCode: null,
    showQuoted: new Set(),
    downloading: new Set(),
  }
  render(getSkin(state.prefs.layout).hasSplitPane ? { list: true } : false)

  try {
    const ans = await cmd<{ ReaderWithBodies: ReaderWithBodiesData }>({
      ReaderWithBodies: { key, after: null, bodies: null },
    })
    if (seq !== readerSeq || !state.reader) return
    const { page, bodies } = ans.ReaderWithBodies
    if (page.revision >= state.revision) state.revision = page.revision
    state.reader.page = page
    state.reader.loading = false
    for (const [mid, rich] of bodies || []) {
      if (rich?.html) state.reader.bodies.set(mid, rich.html)
    }
    const msgs = page.messages
    let hadUnread = false
    for (const m of msgs) {
      if (m.header.unread) {
        hadUnread = true
        state.reader.expanded.add(m.header.id)
      }
    }
    if (msgs.length > 0) {
      state.reader.expanded.add(msgs[msgs.length - 1].header.id)
    }
    if (hadUnread) {
      patchThreadLocally(key, { unread: false })
      void submitMailAction(key, { Read: true }, { opened: true, silent: true })
    }
    render(getSkin(state.prefs.layout).hasSplitPane ? { list: true } : false)

    // Ensure HTML/hydrated content for expanded messages
    for (const m of msgs) {
      if (state.reader.expanded.has(m.header.id)) {
        void ensureMessageBody(key, m.header.id)
      }
    }
  } catch (err) {
    if (seq !== readerSeq || err instanceof AuthError || !state.reader) return
    state.reader.loading = false
    state.reader.error = err instanceof CommandFault ? formatFault(err.fault) : formatFault(err)
    render(getSkin(state.prefs.layout).hasSplitPane ? { list: true } : false)
  }
}

async function refreshReader(key: ConvKey): Promise<void> {
  if (!state.reader || state.reader.key.account !== key.account || state.reader.key.id !== key.id) return
  try {
    const ans = await cmd<{ ReaderWithBodies: ReaderWithBodiesData }>({
      ReaderWithBodies: { key, after: null, bodies: null },
    })
    if (!state.reader || state.reader.key.account !== key.account || state.reader.key.id !== key.id) return
    const { page, bodies } = ans.ReaderWithBodies
    if (page.revision >= state.revision) state.revision = page.revision
    state.reader.page = page
    for (const [mid, rich] of bodies || []) {
      if (rich?.html) state.reader.bodies.set(mid, rich.html)
    }
    if (page.messages.length > 0) {
      state.reader.expanded.add(page.messages[page.messages.length - 1].header.id)
    }
    render(true)
  } catch {
    // Ignore background reader refresh error
  }
}

async function ensureMessageBody(key: ConvKey, messageId: string): Promise<void> {
  const r = state.reader
  if (!r?.page) return
  const msg = r.page.messages.find((m) => m.header.id === messageId)
  if (!msg) return
  const hasHtml =
    msg.header.mime === "text/html" ||
    msg.header.parts.some((p) => p.mime.toLowerCase() === "text/html")

  if (msg.content !== "Loaded" && msg.header.fetchable && !r.loadingBodies.has(messageId)) {
    r.loadingBodies.add(messageId)
    try {
      await cmd({ Hydrate: { key, message: messageId } })
      await refreshReader(key)
    } catch {
      // ignore
    } finally {
      state.reader?.loadingBodies.delete(messageId)
    }
    return
  }

  if (hasHtml && !r.bodies.has(messageId) && !r.loadingBodies.has(messageId)) {
    r.loadingBodies.add(messageId)
    try {
      const ans = await cmd<{ RichBody: RichBodyData }>({
        RichBody: { key, message: messageId },
      })
      if (state.reader && state.reader.key.id === key.id && ans?.RichBody?.html) {
        state.reader.bodies.set(messageId, ans.RichBody.html)
        render(true)
      }
    } catch {
      // Fall back to plain text
    } finally {
      state.reader?.loadingBodies.delete(messageId)
    }
  }
}

function removeThreadLocally(key: ConvKey): void {
  const id = threadCursorId(key)
  const priorIds = listCursorIds()
  const priorIdx = state.cursorKey === id ? priorIds.indexOf(id) : -1
  let removedUnread = false
  let removedFromView = false

  state.rows = state.rows.filter((r) => {
    if ("Thread" in r && threadCursorId(r.Thread.key) === id) {
      removedFromView = true
      if (r.Thread.facts.unread) removedUnread = true
      return false
    }
    return true
  })
  // Prune orphaned day headings
  const pruned = []
  for (let i = 0; i < state.rows.length; i++) {
    const cur = state.rows[i]
    if ("Heading" in cur) {
      const next = state.rows[i + 1]
      if (!next || "Heading" in next) continue
    }
    pruned.push(cur)
  }
  state.rows = pruned

  const prevHits = state.searchHits.length
  state.searchHits = state.searchHits.filter((h) => threadCursorId(h.row.key) !== id)
  if (state.searchHits.length < prevHits) {
    state.searchTotal = Math.max(0, state.searchTotal - 1)
  }

  if (removedFromView && state.view) {
    state.view.count.total = Math.max(0, state.view.count.total - 1)
    if (removedUnread) {
      state.view.count.unread = Math.max(0, state.view.count.unread - 1)
      const activeTabId = state.tab ?? state.view.active_tab
      const tab = state.view.tabs.find((t) => t.id === activeTabId)
      if (tab) tab.unread = Math.max(0, tab.unread - 1)
    }
  }

  if (state.cursorKey === id) {
    const nextIds = listCursorIds()
    if (priorIdx >= 0 && nextIds.length > 0) {
      state.cursorKey = nextIds[Math.min(priorIdx, nextIds.length - 1)]
    } else {
      state.cursorKey = null
    }
  }
}

function patchThreadLocally(key: ConvKey, patch: { unread?: boolean; starred?: boolean }): void {
  const id = threadCursorId(key)
  let unreadDelta = 0
  const apply = (t: ThreadRow) => {
    if (patch.unread !== undefined && t.facts.unread !== patch.unread) {
      unreadDelta = patch.unread ? 1 : -1
      t.facts.unread = patch.unread
    }
    if (patch.starred !== undefined) t.facts.starred = patch.starred
  }
  for (const r of state.rows) {
    if ("Thread" in r && threadCursorId(r.Thread.key) === id) apply(r.Thread)
  }
  for (const h of state.searchHits) {
    if (threadCursorId(h.row.key) === id) apply(h.row)
  }
  if (unreadDelta !== 0 && state.view) {
    state.view.count.unread = Math.max(0, state.view.count.unread + unreadDelta)
    const activeTabId = state.tab ?? state.view.active_tab
    const tab = state.view.tabs.find((t) => t.id === activeTabId)
    if (tab) tab.unread = Math.max(0, tab.unread + unreadDelta)
  }
  if (state.reader?.page && threadCursorId(state.reader.key) === id) {
    for (const m of state.reader.page.messages) {
      if (patch.unread !== undefined) m.header.unread = patch.unread
      if (patch.starred !== undefined) m.header.starred = patch.starred
    }
  }
}

async function submitMailAction(
  key: ConvKey,
  action: "Archive" | "Trash" | { Read: boolean } | { Star: boolean },
  opts: { opened?: boolean; silent?: boolean; toastLabel?: string; retried?: boolean } = {},
): Promise<void> {
  const payload: Record<string, unknown> = {
    key,
    scope: triageScope(),
    revision: state.revision,
    action,
  }
  if (opts.opened) payload.opened = true

  try {
    const ans = await cmd<{ Action: number } | "NoChange">({ SubmitMail: payload })
    if (ans === "NoChange") return
    if (ans && typeof ans === "object" && typeof ans.Action === "number" && ans.Action > 0) {
      state.revision += 1
      if (!opts.silent) {
        state.undoStack.push({ kind: "mail", op: ans.Action, label: opts.toastLabel || "Done" })
        if (state.undoStack.length > 40) state.undoStack.shift()
        if (opts.toastLabel) {
          showToast(opts.toastLabel, "quiet", 5000, {
            label: "Undo",
            run: () => actions.undoLast(),
          })
        }
      }
      void loadDirectory().then(() => {
        if (state.foldersOpen) renderOverlay()
        if (
          getSkin(state.prefs.layout).hasSidebar &&
          (state.screen === "list" || state.screen === "reader")
        ) {
          render(true)
        }
      })
    }
  } catch (err) {
    if (err instanceof CommandFault && isStaleFault(err.fault) && !opts.retried) {
      await loadDirectory()
      await submitMailAction(key, action, { ...opts, retried: true })
      return
    }
    if (!opts.silent) handleError(err)
    // Re-sync from server on failure
    if (state.searchQuery !== null) void loadSearch(state.searchQuery, false)
    else void loadView({ quiet: true, preserveScroll: true })
  }
}

function scheduleAutosave(): void {
  if (autosaveTimer !== null) window.clearTimeout(autosaveTimer)
  autosaveTimer = window.setTimeout(() => {
    autosaveTimer = null
    if (state.compose && state.compose.dirty && !state.compose.saving && !state.compose.sending) {
      void actions.saveCompose(true)
    }
  }, 1500)
}

function focusComposeInitial(): void {
  const c = state.compose
  if (!c) return
  queueMicrotask(() => {
    if (c.draft.mode === "New" || c.draft.mode === "Forward") {
      root.querySelector<HTMLInputElement>('.compose-input[aria-label="To"]')?.focus()
    } else {
      root.querySelector<HTMLTextAreaElement>(".compose-textarea")?.focus()
    }
  })
}

function openDraftInCompose(draft: DraftData, returnTo: "list" | "reader"): void {
  state.compose = {
    draft,
    toText: (draft.fields.to || []).join(", "),
    ccText: (draft.fields.cc || []).join(", "),
    bccText: (draft.fields.bcc || []).join(", "),
    bccOpen: (draft.fields.bcc || []).length > 0,
    subject: draft.fields.subject || "",
    body: draft.fields.body || "",
    from: draft.from || "",
    choseFrom: false,
    dirty: false,
    dirtyVersion: 0,
    saving: false,
    savePromise: null,
    sending: false,
    status: "Saved",
    error: "",
    returnTo,
  }
  state.screen = "compose"
  state.foldersOpen = false
  render(getSkin(state.prefs.layout).hasSplitPane ? { list: true } : false)
  focusComposeInitial()
}

function buildSavePayload(c: ComposeState): Record<string, unknown> {
  const d = c.draft
  const fields = {
    request_read_receipt: false,
    to: parseRecipientInput(c.toText),
    cc: parseRecipientInput(c.ccText),
    bcc: parseRecipientInput(c.bccText),
    subject: c.subject,
    body: c.body,
  }
  const payload: Record<string, unknown> = {
    from: c.choseFrom && c.from ? c.from : null,
    id: d.id,
    revision: d.revision,
    fields,
  }
  if (state.dir?.keep_draft_copy) {
    payload.preserve = {
      account: d.account,
      from: c.from || null,
      files: (d.attachments || []).map((a) => a.id),
      quote: d.quote || "",
    }
  }
  return payload
}

async function resolveTargetForReply(
  mode: DraftMode,
  account?: string,
  parentMsgId?: string,
): Promise<{ account: string; parent: string | null } | null> {
  if (mode === "New") {
    const acct = account || defaultAccountId()
    return acct ? { account: acct, parent: null } : null
  }
  if (account && parentMsgId) return { account, parent: parentMsgId }
  if (state.screen === "reader" && state.reader?.page) {
    const last = state.reader.page.messages[state.reader.page.messages.length - 1]
    if (last) return { account: state.reader.key.account, parent: last.header.id }
  }
  const cursorThread = findThreadByCursor(state.cursorKey)
  if (!cursorThread) {
    showToast("Select a message first.")
    return null
  }
  try {
    const ans = await cmd<{ ReaderWithBodies: ReaderWithBodiesData }>({
      ReaderWithBodies: { key: cursorThread.key, after: null, bodies: null },
    })
    const msgs = ans.ReaderWithBodies.page.messages
    const last = msgs[msgs.length - 1]
    if (!last) return null
    return { account: cursorThread.key.account, parent: last.header.id }
  } catch (err) {
    handleError(err)
    return null
  }
}

async function closeComposeFlow(): Promise<boolean> {
  const c = state.compose
  if (!c) return true
  if (c.sending) return false
  if (autosaveTimer !== null) {
    window.clearTimeout(autosaveTimer)
    autosaveTimer = null
  }
  const empty =
    !c.toText.trim() &&
    !c.ccText.trim() &&
    !c.bccText.trim() &&
    !c.subject.trim() &&
    !c.body.trim() &&
    !c.dirty &&
    c.draft.revision === 1
  let saved = false
  if (empty) {
    void cmd({ DiscardDraft: { id: c.draft.id, revision: c.draft.revision } }).catch(() => {})
  } else if (c.dirty || c.saving) {
    let ok = await actions.saveCompose(false)
    if (!ok) {
      if (state.compose === c) render()
      return false
    }
    while (c.dirty && state.compose === c) {
      ok = await actions.saveCompose(false)
      if (!ok) {
        if (state.compose === c) render()
        return false
      }
    }
    if (state.compose !== c) return false
    saved = true
  }
  if (state.compose !== c) return false
  const ret = c.returnTo
  state.compose = null
  state.screen = ret === "reader" && state.reader ? "reader" : "list"
  render(true)
  if (saved) void loadDraftRows()
  return true
}

const actions: Actions = {
  async login(secret: string) {
    state.loginBusy = true
    state.loginError = ""
    render()
    try {
      await loginWithSecret(secret)
      await bootstrapAuthenticated()
    } catch (err) {
      state.loginBusy = false
      state.loginError = err instanceof Error ? err.message : "Sign-in failed."
      render()
    }
  },

  async logout() {
    if (socket) {
      socket.close()
      socket = null
    }
    await logout()
    enterLogin("")
  },

  async openScope(scope: string, tab: string | null = null) {
    if (state.screen === "compose" && state.compose) {
      if (!(await closeComposeFlow())) return
    }
    state.screen = "list"
    state.scope = scope
    state.tab = scope === "@inboxes" ? tab : null
    state.searchQuery = null
    state.searchHits = []
    state.searchNext = null
    state.rows = []
    state.nextCursor = null
    state.cursorKey = null
    state.reader = null
    state.foldersOpen = false
    void loadView()
  },

  async selectTab(tabId: string) {
    const wasInboxes = state.scope === "@inboxes"
    if (!wasInboxes) state.scope = "@inboxes"
    if (wasInboxes && state.tab === tabId && state.searchQuery === null) {
      if (state.screen === "list") return
      if (state.screen === "compose" && state.compose) {
        if (!(await closeComposeFlow())) return
      }
      state.screen = "list"
      state.reader = null
      render(true)
      return
    }
    if (state.screen === "compose" && state.compose) {
      if (!(await closeComposeFlow())) return
    }
    state.screen = "list"
    state.reader = null
    state.tab = tabId
    state.searchQuery = null
    state.rows = []
    state.nextCursor = null
    state.cursorKey = null
    void loadView()
  },

  toggleFolders() {
    state.foldersOpen = !state.foldersOpen
    if (state.foldersOpen) {
      state.palette = { kind: "closed" }
      state.settingsOpen = false
    }
    renderOverlay()
  },

  closeFolders() {
    if (!state.foldersOpen) return
    state.foldersOpen = false
    renderOverlay()
  },

  openSettings() {
    state.settingsOpen = true
    state.palette = { kind: "closed" }
    state.foldersOpen = false
    renderOverlay()
  },

  closeSettings() {
    if (!state.settingsOpen) return
    state.settingsOpen = false
    renderOverlay()
  },

  openPalette(mode: PaletteMode = { kind: "commands" }) {
    state.palette = mode
    state.paletteQuery = ""
    state.paletteIndex = 0
    state.settingsOpen = false
    state.foldersOpen = false
    renderOverlay()
  },

  closePalette() {
    if (state.palette.kind === "closed") return
    state.palette = { kind: "closed" }
    state.paletteQuery = ""
    state.paletteIndex = 0
    renderOverlay()
  },

  setPaletteQuery(q: string) {
    state.paletteQuery = q
    state.paletteIndex = 0
    const listEl = document.getElementById("palette-list")
    if (listEl) renderPaletteList(listEl, state, actions)
  },

  setPaletteIndex(i: number) {
    state.paletteIndex = i
    const listEl = document.getElementById("palette-list")
    if (!listEl) return
    const rows = listEl.querySelectorAll<HTMLElement>(".palette-row")
    rows.forEach((row, idx) => {
      const on = idx === i
      row.classList.toggle("is-active", on)
      row.setAttribute("aria-selected", on ? "true" : "false")
      if (on) row.scrollIntoView({ block: "nearest" })
    })
  },

  setCursor(key: string | null) {
    if (state.cursorKey === key) return
    state.cursorKey = key
    applyCursorDom(false)
  },

  async openThread(thread: ThreadRow) {
    if (state.screen === "compose" && state.compose) {
      if (!(await closeComposeFlow())) return
    }
    state.cursorKey = threadCursorId(thread.key)
    void openConversation(thread.key)
  },

  async openDraftRow(row: DraftRowData) {
    if (state.screen === "compose" && state.compose) {
      if (state.compose.draft.id === row.id) return
      if (!(await closeComposeFlow())) return
    }
    try {
      const ans = await cmd<{ Draft: DraftData }>({ GetDraft: row.id })
      if (ans?.Draft) openDraftInCompose(ans.Draft, "list")
    } catch (err) {
      handleError(err, "Couldn't open draft.")
    }
  },

  loadMore() {
    if (state.loadingMore) return
    if (state.searchQuery !== null && state.searchNext) {
      void loadSearch(state.searchQuery, true)
    } else if (state.nextCursor) {
      void loadView({ more: true, preserveScroll: true })
    }
  },

  runSearch(query: string) {
    const q = query.trim()
    if (!q) {
      actions.exitSearch()
      return
    }
    state.screen = "list"
    state.reader = null
    state.searchQuery = q
    state.foldersOpen = false
    void loadSearch(q, false)
  },

  exitSearch() {
    if (state.searchQuery === null) return
    state.searchQuery = null
    state.searchHits = []
    state.searchNext = null
    state.searchTotal = 0
    state.cursorKey = null
    render()
  },

  async checkNow() {
    if (state.checking) return
    state.checking = true
    updateBandOnly()
    try {
      await cmd({ CheckNow: null })
      await loadDirectory()
      await loadView({ quiet: true, preserveScroll: true })
      showToast("Mail checked")
    } catch (err) {
      handleError(err, "Couldn't check mail.")
    } finally {
      state.checking = false
      updateBandOnly()
    }
  },

  archiveKey(key: ConvKey, leaveReader = false) {
    removeThreadLocally(key)
    if (leaveReader && state.screen === "reader") {
      state.screen = "list"
      state.reader = null
    }
    render(true)
    void submitMailAction(key, "Archive", { toastLabel: "Marked done" })
  },

  trashKey(key: ConvKey, leaveReader = false) {
    removeThreadLocally(key)
    if (leaveReader && state.screen === "reader") {
      state.screen = "list"
      state.reader = null
    }
    render(true)
    void submitMailAction(key, "Trash", { toastLabel: "Deleted" })
  },

  toggleStar(key: ConvKey, currentlyStarred: boolean) {
    const next = !currentlyStarred
    patchThreadLocally(key, { starred: next })
    render(true)
    void submitMailAction(key, { Star: next }, { toastLabel: next ? "Starred" : "Star removed" })
  },

  toggleRead(key: ConvKey, currentlyUnread: boolean) {
    const markRead = currentlyUnread
    patchThreadLocally(key, { unread: !markRead })
    if (!markRead && state.screen === "reader") {
      state.screen = "list"
      state.reader = null
    }
    render(true)
    void submitMailAction(key, { Read: markRead }, { toastLabel: markRead ? "Marked read" : "Marked unread" })
  },

  async undoLast() {
    const entry = state.undoStack.pop()
    if (!entry) return
    dismissToast()
    try {
      if (entry.kind === "send") {
        await cmd({ UndoSend: entry.op })
        showToast("Send cancelled")
        await loadDraftRows()
      } else {
        await cmd({ UndoMail: entry.op })
        showToast("Undone")
      }
      await loadDirectory()
      if (state.searchQuery !== null) await loadSearch(state.searchQuery, false)
      else await loadView({ quiet: true, preserveScroll: true })
    } catch (err) {
      handleError(err, "Couldn't undo.")
    }
  },

  backFromReader() {
    state.screen = "list"
    state.reader = null
    render(true)
  },

  toggleMessage(msgId: string) {
    const r = state.reader
    if (!r) return
    if (r.expanded.has(msgId)) {
      r.expanded.delete(msgId)
    } else {
      r.expanded.add(msgId)
      void ensureMessageBody(r.key, msgId)
    }
    render(true)
  },

  toggleQuoted(msgId: string) {
    const r = state.reader
    if (!r) return
    if (r.showQuoted.has(msgId)) r.showQuoted.delete(msgId)
    else r.showQuoted.add(msgId)
    render(true)
  },

  async loadEarlierMessages() {
    const r = state.reader
    if (!r?.page?.earlier || r.loadingEarlier) return
    r.loadingEarlier = true
    render(true)
    try {
      const ans = await cmd<{ ReaderWithBodies: ReaderWithBodiesData }>({
        ReaderWithBodies: { key: r.key, after: r.page.earlier, bodies: null },
      })
      if (!state.reader || state.reader.key.id !== r.key.id || !state.reader.page) return
      const prev = ans.ReaderWithBodies
      const seen = new Set(state.reader.page.messages.map((m) => m.header.id))
      const added = prev.page.messages.filter((m) => !seen.has(m.header.id))
      state.reader.page.messages = [...added, ...state.reader.page.messages]
      state.reader.page.earlier = prev.page.earlier
      for (const [mid, rich] of prev.bodies || []) {
        if (rich?.html) state.reader.bodies.set(mid, rich.html)
      }
      state.reader.loadingEarlier = false
      render(true)
    } catch (err) {
      if (state.reader) state.reader.loadingEarlier = false
      handleError(err, "Couldn't load earlier messages.")
      render(true)
    }
  },

  async copyOtp(code: string) {
    try {
      await navigator.clipboard.writeText(code)
      if (state.reader) state.reader.copiedCode = code
      showToast(`Copied ${code}`)
      render(true)
    } catch {
      showToast("Couldn't copy code.", "warn")
    }
  },

  async downloadAttachment(key: ConvKey, messageId: string, att: MessageAttachment) {
    const r = state.reader
    if (!r) return
    const dlKey = `${messageId}\x1f${att.id}`
    if (r.downloading.has(dlKey)) return
    r.downloading.add(dlKey)
    render(true)
    try {
      const ans = await cmd<{ Attachment: AttachmentData }>({
        Attachment: { key, message: messageId, part: att.id },
      })
      const a = ans.Attachment
      const bin = atob(a.data || "")
      const bytes = new Uint8Array(bin.length)
      for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i)
      const blob = new Blob([bytes], { type: a.mime || att.mime || "application/octet-stream" })
      const url = URL.createObjectURL(blob)
      const link = document.createElement("a")
      link.href = url
      link.download = a.name || att.name || "attachment"
      document.body.appendChild(link)
      link.click()
      document.body.removeChild(link)
      window.setTimeout(() => URL.revokeObjectURL(url), 5000)
    } catch (err) {
      handleError(err, "Couldn't download attachment.")
    } finally {
      state.reader?.downloading.delete(dlKey)
      render(true)
    }
  },

  async startDraft(mode: DraftMode, account?: string, parentMsgId?: string) {
    const target = await resolveTargetForReply(mode, account, parentMsgId)
    if (!target) return
    if (state.compose) {
      if (!(await closeComposeFlow())) return
    }
    const returnTo: "list" | "reader" = state.screen === "reader" ? "reader" : "list"
    try {
      const ans = await cmd<{ Draft: DraftData }>({
        BeginDraft: {
          from: null,
          account: target.account,
          mode,
          parent: target.parent,
        },
      })
      if (ans?.Draft) openDraftInCompose(ans.Draft, returnTo)
    } catch (err) {
      handleError(err, "Couldn't start draft.")
    }
  },

  updateComposeField(field, value) {
    if (!state.compose) return
    state.compose[field] = value
    state.compose.dirty = true
    state.compose.dirtyVersion += 1
    state.compose.error = ""
    updateComposeStatus()
    scheduleAutosave()
  },

  toggleComposeBcc() {
    if (!state.compose) return
    state.compose.bccOpen = !state.compose.bccOpen
    render()
    if (state.compose.bccOpen) {
      queueMicrotask(() => root.querySelector<HTMLInputElement>('.compose-input[aria-label="Bcc"]')?.focus())
    }
  },

  async saveCompose(quiet = false): Promise<boolean> {
    const c = state.compose
    if (!c || c.sending) return false
    if (c.saving) return c.savePromise ?? false
    if (autosaveTimer !== null) {
      window.clearTimeout(autosaveTimer)
      autosaveTimer = null
    }
    const version = c.dirtyVersion
    c.saving = true
    c.error = ""
    updateComposeStatus()
    const run = (async (): Promise<boolean> => {
      try {
        const ans = await cmd<{ Draft: DraftData } | { SavedCopy: { source: string; draft: DraftData } }>({
          SaveDraft: buildSavePayload(c),
        })
        const saved = "Draft" in ans ? ans.Draft : ans.SavedCopy?.draft
        if (saved && state.compose === c) {
          c.draft = saved
          if (c.dirtyVersion === version) {
            c.dirty = false
            c.status = "Saved"
          } else {
            scheduleAutosave()
          }
        }
        if (!quiet && state.compose === c) showToast("Draft saved")
        return true
      } catch (err) {
        if (state.compose === c) {
          c.error = err instanceof CommandFault ? formatFault(err.fault) : formatFault(err)
          if (!quiet) render()
        }
        return false
      } finally {
        c.saving = false
        c.savePromise = null
        if (state.compose === c) updateComposeStatus()
      }
    })()
    c.savePromise = run
    return run
  },

  async sendCompose() {
    const c = state.compose
    if (!c || c.sending) return
    const toList = parseRecipientInput(c.toText)
    if (toList.length === 0) {
      c.error = "Add at least one recipient in To."
      render()
      return
    }
    if (c.dirty || c.choseFrom) {
      let ok = await actions.saveCompose(true)
      if (!ok) {
        if (state.compose === c) render()
        return
      }
      while (c.dirty && state.compose === c) {
        ok = await actions.saveCompose(true)
        if (!ok) {
          if (state.compose === c) render()
          return
        }
      }
    }
    if (state.compose !== c) return
    c.sending = true
    c.error = ""
    render()
    try {
      const ans = await cmd<{ Submission: SubmissionData }>({
        SendDraft: { id: c.draft.id, revision: c.draft.revision },
      })
      const sub = ans.Submission
      if (state.compose === c) {
        const ret = c.returnTo
        state.compose = null
        state.screen = ret === "reader" && state.reader ? "reader" : "list"
        render(true)

        const acct = state.dir?.accounts.find((a) => a.info.id === sub.account)
        const manual = sub.waiting?.reason === "manual" || (acct && !acct.rights.can_send)
        if (manual) {
          state.undoStack.push({ kind: "send", op: sub.id, label: "Send" })
          showToast("Kept in the outbox. This mailbox can't send it.", "warn", 7000, {
            label: "Undo",
            run: () => actions.undoLast(),
          })
        } else if (sub.state === "held" && sub.id > 0) {
          const nowMs = state.view?.clock?.now_ms ?? Date.now()
          const holdMs = sub.due_ms && sub.due_ms > nowMs ? sub.due_ms - nowMs : 8000
          state.undoStack.push({ kind: "send", op: sub.id, label: "Sent" })
          showToast("Sent", "quiet", Math.min(12000, Math.max(4000, holdMs)), {
            label: "Undo",
            run: () => actions.undoLast(),
          })
        } else {
          showToast("Sent")
        }
        void loadDraftRows()
      }
    } catch (err) {
      if (state.compose === c) {
        c.sending = false
        c.error = err instanceof CommandFault ? formatFault(err.fault) : formatFault(err)
        render()
      }
    }
  },

  async discardCompose() {
    const c = state.compose
    if (!c || c.sending) return
    if (c.saving) {
      if (c.savePromise) await c.savePromise
      if (state.compose !== c) return
    }
    if (c.sending) return
    if (autosaveTimer !== null) {
      window.clearTimeout(autosaveTimer)
      autosaveTimer = null
    }
    const { id, revision } = c.draft
    const ret = c.returnTo
    state.compose = null
    state.screen = ret === "reader" && state.reader ? "reader" : "list"
    render(true)
    try {
      await cmd({ DiscardDraft: { id, revision } })
      showToast("Draft discarded")
      await loadDraftRows()
      if (isDraftsScope(state) && state.screen === "list") render(true)
    } catch (err) {
      handleError(err, "Couldn't discard draft.")
    }
  },

  closeCompose() {
    void closeComposeFlow()
  },

  pickDraftFrom(address: string) {
    const c = state.compose
    if (!c) return
    c.from = address
    c.choseFrom = true
    c.dirty = true
    c.dirtyVersion += 1
    render()
    void actions.saveCompose(true)
  },

  async setDefaultFrom(account: string, address: string | null) {
    try {
      await cmd({ SetDefaultFrom: { account, address } })
      await loadDirectory()
      showToast(address ? `Default sender set to ${address}` : "Default sender reset")
    } catch (err) {
      handleError(err, "Couldn't update default sender.")
    }
  },

  async addSenderAlias(account: string, pattern: string) {
    try {
      await cmd({ AddSenderAlias: { account, pattern, name: "" } })
      await loadDirectory()
      state.paletteQuery = ""
      state.paletteIndex = 0
      const input = document.getElementById("palette-input") as HTMLInputElement | null
      if (input) input.value = ""
      const listEl = document.getElementById("palette-list")
      if (listEl) renderPaletteList(listEl, state, actions)
      showToast(`Added ${pattern}`)
    } catch (err) {
      handleError(err, "Couldn't add alias.")
    }
  },

  async removeSenderAlias(account: string, pattern: string) {
    try {
      await cmd({ RemoveSenderAlias: { account, pattern } })
      await loadDirectory()
      const listEl = document.getElementById("palette-list")
      if (listEl) renderPaletteList(listEl, state, actions)
      showToast(`Removed ${pattern}`)
    } catch (err) {
      handleError(err, "Couldn't remove alias.")
    }
  },

  openAliases(account?: string) {
    if (account) {
      actions.openPalette({ kind: "aliases", account })
      return
    }
    const eligible = (state.dir?.accounts ?? []).filter((a) => !isAccountGoogle(a.info.kind))
    if (eligible.length === 0) {
      showToast("No accounts support custom sender aliases.", "warn")
      actions.closePalette()
    } else if (eligible.length === 1) {
      actions.openPalette({ kind: "aliases", account: eligible[0].info.id })
    } else {
      actions.openPalette({ kind: "aliasAccount" })
    }
  },

  setMode(mode) {
    state.prefs = { ...state.prefs, mode }
    savePrefs(state.prefs)
    applyPrefs(state.prefs)
    if (state.settingsOpen) renderOverlay()
  },

  setTheme(theme) {
    state.prefs = { ...state.prefs, theme }
    savePrefs(state.prefs)
    applyPrefs(state.prefs)
    if (state.settingsOpen) renderOverlay()
  },

  setAccent(accent) {
    state.prefs = { ...state.prefs, accent }
    savePrefs(state.prefs)
    applyPrefs(state.prefs)
    if (state.settingsOpen) renderOverlay()
  },

  setDensity(density) {
    state.prefs = { ...state.prefs, density }
    savePrefs(state.prefs)
    applyPrefs(state.prefs)
    if (state.settingsOpen) renderOverlay()
  },

  setTextSize(textSize) {
    state.prefs = { ...state.prefs, textSize }
    savePrefs(state.prefs)
    applyPrefs(state.prefs)
    if (state.settingsOpen) renderOverlay()
  },

  setLayout(layout) {
    if (state.prefs.layout === layout) return
    const prevPreset = getSkin(state.prefs.layout).preset
    state.prefs = { ...state.prefs, layout }
    savePrefs(state.prefs)
    applyPrefs(state.prefs)
    render(true)
    if (getSkin(layout).preset !== prevPreset && state.screen !== "login" && state.screen !== "loading") {
      void loadView({ quiet: true, preserveScroll: true })
    }
  },

  resetPrefs() {
    state.prefs = { ...DEFAULT_PREFS, layout: state.prefs.layout }
    savePrefs(state.prefs)
    applyPrefs(state.prefs)
    if (state.settingsOpen) renderOverlay()
  },
}

function isTypingTarget(target: EventTarget | null): boolean {
  if (!(target instanceof HTMLElement)) return false
  const tag = target.tagName
  return tag === "INPUT" || tag === "TEXTAREA" || tag === "SELECT" || target.isContentEditable
}

function moveCursor(delta: number): void {
  const ids = listCursorIds()
  if (ids.length === 0) return
  if (!state.cursorKey) {
    state.cursorKey = delta > 0 ? ids[0] : ids[ids.length - 1]
  } else {
    const idx = ids.indexOf(state.cursorKey)
    if (idx === -1) state.cursorKey = delta > 0 ? ids[0] : ids[ids.length - 1]
    else state.cursorKey = ids[Math.max(0, Math.min(ids.length - 1, idx + delta))]
  }
  applyCursorDom(true)
}

window.addEventListener("keydown", (ev) => {
  if (state.screen === "login" || state.screen === "loading") return
  const mod = ev.metaKey || ev.ctrlKey
  const key = ev.key

  // Global chords
  if (mod && !ev.altKey && !ev.shiftKey && key.toLowerCase() === "k") {
    ev.preventDefault()
    if (state.palette.kind === "closed") actions.openPalette({ kind: "commands" })
    else actions.closePalette()
    return
  }
  if (mod && !ev.altKey && !ev.shiftKey && key === ",") {
    ev.preventDefault()
    if (state.settingsOpen) actions.closeSettings()
    else actions.openSettings()
    return
  }
  if (mod && ev.shiftKey && !ev.altKey && key.toLowerCase() === "f" && state.screen === "compose" && state.compose) {
    ev.preventDefault()
    if (canPickFrom(state, state.compose.draft.account, state.compose.from)) {
      actions.openPalette({ kind: "fromDraft", account: state.compose.draft.account })
    }
    return
  }
  if (mod && !ev.altKey && !ev.shiftKey && key === "Enter" && state.screen === "compose" && state.compose) {
    ev.preventDefault()
    const acct = state.dir?.accounts.find((a) => a.info.id === state.compose!.draft.account)
    if (!acct || acct.rights.can_send) void actions.sendCompose()
    else void actions.saveCompose(false)
    return
  }

  // Escape hierarchy
  if (key === "Escape") {
    if (state.palette.kind !== "closed") {
      ev.preventDefault()
      actions.closePalette()
      return
    }
    if (state.settingsOpen) {
      ev.preventDefault()
      actions.closeSettings()
      return
    }
    if (state.foldersOpen) {
      ev.preventDefault()
      actions.closeFolders()
      return
    }
    if (state.screen === "compose") {
      ev.preventDefault()
      actions.closeCompose()
      return
    }
    if (state.screen === "reader") {
      ev.preventDefault()
      actions.backFromReader()
      return
    }
    if (state.searchQuery !== null) {
      ev.preventDefault()
      actions.exitSearch()
      return
    }
    if (state.cursorKey !== null) {
      ev.preventDefault()
      state.cursorKey = null
      applyCursorDom(false)
      return
    }
    return
  }

  // Ignore single-key shortcuts while an overlay is open or typing in a field
  if (state.palette.kind !== "closed" || state.settingsOpen || state.foldersOpen) return
  if (state.screen === "compose" || isTypingTarget(ev.target)) return
  if (mod || ev.altKey) return

  const lower = key.toLowerCase()

  if (lower === "c") {
    ev.preventDefault()
    actions.startDraft("New")
    return
  }
  if (lower === "z") {
    ev.preventDefault()
    actions.undoLast()
    return
  }

  if (state.screen === "list") {
    if (lower === "j" || key === "ArrowDown") {
      ev.preventDefault()
      moveCursor(1)
    } else if (lower === "k" || key === "ArrowUp") {
      ev.preventDefault()
      moveCursor(-1)
    } else if (key === "Enter" && state.cursorKey) {
      ev.preventDefault()
      if (state.cursorKey.startsWith("draft:")) {
        const id = state.cursorKey.slice(6)
        const d = state.draftRows.find((x) => x.id === id)
        if (d) actions.openDraftRow(d)
      } else {
        const t = findThreadByCursor(state.cursorKey)
        if (t) actions.openThread(t)
      }
    } else if (lower === "e") {
      const t = findThreadByCursor(state.cursorKey)
      if (t) {
        ev.preventDefault()
        actions.archiveKey(t.key)
      }
    } else if (key === "#") {
      const t = findThreadByCursor(state.cursorKey)
      if (t) {
        ev.preventDefault()
        actions.trashKey(t.key)
      }
    } else if (lower === "s") {
      const t = findThreadByCursor(state.cursorKey)
      if (t) {
        ev.preventDefault()
        actions.toggleStar(t.key, t.facts.starred)
      }
    } else if (lower === "u") {
      const t = findThreadByCursor(state.cursorKey)
      if (t) {
        ev.preventDefault()
        actions.toggleRead(t.key, t.facts.unread)
      }
    } else if (lower === "r") {
      if (findThreadByCursor(state.cursorKey)) {
        ev.preventDefault()
        actions.startDraft("Reply")
      }
    } else if (lower === "a") {
      if (findThreadByCursor(state.cursorKey)) {
        ev.preventDefault()
        actions.startDraft("ReplyAll")
      }
    } else if (lower === "f") {
      if (findThreadByCursor(state.cursorKey)) {
        ev.preventDefault()
        actions.startDraft("Forward")
      }
    }
    return
  }

  if (state.screen === "reader" && getSkin(state.prefs.layout).hasSplitPane && window.innerWidth >= 768) {
    if (lower === "j") {
      ev.preventDefault()
      moveCursor(1)
      return
    }
    if (lower === "k") {
      ev.preventDefault()
      moveCursor(-1)
      return
    }
    if (key === "Enter" && state.cursorKey) {
      ev.preventDefault()
      if (state.cursorKey.startsWith("draft:")) {
        const id = state.cursorKey.slice(6)
        const d = state.draftRows.find((x) => x.id === id)
        if (d) void actions.openDraftRow(d)
      } else {
        const t = findThreadByCursor(state.cursorKey)
        if (t && (!state.reader || threadCursorId(state.reader.key) !== state.cursorKey)) {
          actions.openThread(t)
        }
      }
      return
    }
  }

  if (state.screen === "reader" && state.reader?.page) {
    const p = state.reader.page
    const last = p.messages[p.messages.length - 1]
    const anyUnread = p.messages.some((m) => m.header.unread)
    const anyStarred = p.messages.some((m) => m.header.starred)
    if (lower === "e") {
      ev.preventDefault()
      actions.archiveKey(p.key, true)
    } else if (key === "#") {
      ev.preventDefault()
      actions.trashKey(p.key, true)
    } else if (lower === "s") {
      ev.preventDefault()
      actions.toggleStar(p.key, anyStarred)
    } else if (lower === "u") {
      ev.preventDefault()
      actions.toggleRead(p.key, anyUnread)
    } else if (lower === "r" && last) {
      ev.preventDefault()
      actions.startDraft("Reply", p.key.account, last.header.id)
    } else if (lower === "a" && last) {
      ev.preventDefault()
      actions.startDraft("ReplyAll", p.key.account, last.header.id)
    } else if (lower === "f" && last) {
      ev.preventDefault()
      actions.startDraft("Forward", p.key.account, last.header.id)
    }
  }
})

function clearMailFragment(hash: string): void {
  if (window.location.hash !== hash) return
  window.history.replaceState(window.history.state, "", window.location.pathname + window.location.search)
}

/** Opens the conversation a `#mail/…` address names. The address stays until it is dealt with,
 * so one that arrives signed out is followed after sign-in. */
async function followMailFragment(): Promise<void> {
  const hash = window.location.hash
  if (!isMailFragment(hash) || state.screen === "login" || state.screen === "loading") return
  const cite = parseMailFragment(hash)
  if (!cite) {
    clearMailFragment(hash)
    showToast("That mail link isn't valid.", "bad", 5000)
    return
  }
  try {
    await cmd({ LocateMail: { key: cite.key, message: cite.message } })
  } catch (err) {
    if (err instanceof AuthError) return
    clearMailFragment(hash)
    if (err instanceof CommandFault) showToast("That conversation isn't in this mailbox.", "bad", 5000)
    else handleError(err)
    return
  }
  if (window.location.hash !== hash) return
  if (state.compose && !(await closeComposeFlow())) {
    clearMailFragment(hash)
    showToast("Finish your draft, then open the link again.", "warn", 5000)
    return
  }
  if (window.location.hash !== hash) return
  clearMailFragment(hash)
  state.palette = { kind: "closed" }
  state.settingsOpen = false
  state.cursorKey = threadCursorId(cite.key)
  await openConversation(cite.key, true)
  if (cite.message) await revealMessage(cite.key, cite.message)
}

async function revealMessage(key: ConvKey, messageId: string): Promise<void> {
  const here = () => state.screen === "reader" && state.reader?.key === key
  const loaded = () => state.reader?.page?.messages.some((m) => m.header.id === messageId) ?? false
  while (here() && !loaded() && state.reader?.page?.earlier) {
    const before = state.reader.page.messages.length
    await actions.loadEarlierMessages()
    if (here() && state.reader?.page?.messages.length === before) break
  }
  if (!here() || !loaded()) return
  state.reader!.expanded.add(messageId)
  render(true)
  await ensureMessageBody(key, messageId)
  if (!here()) return
  const nodes = root.querySelectorAll<HTMLElement>("[data-message]")
  Array.from(nodes).find((n) => n.dataset.message === messageId)?.scrollIntoView({ block: "start" })
}

window.addEventListener("hashchange", () => void followMailFragment())

async function bootstrapAuthenticated(knownInfo = state.info): Promise<void> {
  state.screen = "list"
  state.loadingList = true
  state.loginBusy = false
  state.loginError = ""
  render()

  try {
    state.info = knownInfo ?? (await fetchInfo())
    if (!state.info) {
      enterLogin("")
      return
    }
  } catch (err) {
    enterLogin(err instanceof Error ? err.message : "Couldn't reach server.")
    return
  }

  if (socket) socket.close()
  socket = connectSocket({
    onRefresh: () => scheduleRefresh(),
    onStatus: (offline) => {
      if (state.offline !== offline) {
        state.offline = offline
        updateBandOnly()
      }
    },
    onUnauthorized: () => enterLogin(""),
  })

  try {
    await Promise.all([loadDirectory(), loadView(), loadDraftRows()])
  } catch (err) {
    if (!(err instanceof AuthError)) {
      state.listError = formatFault(err)
      state.loadingList = false
      render()
    }
  }
  await followMailFragment()
}

async function init(): Promise<void> {
  render()
  try {
    const info = await fetchInfo()
    if (!info) {
      enterLogin("")
      return
    }
    await bootstrapAuthenticated(info)
  } catch (err) {
    enterLogin(err instanceof Error ? err.message : "Couldn't reach Crypt server.")
  }
}

void init()
