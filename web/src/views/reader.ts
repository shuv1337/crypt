import type { Actions } from "../actions"
import { el, keycaps } from "../dom"
import { fmtAddressList, fmtBytes, fmtMessageDate } from "../format"
import { icon } from "../icons"
import { extractOtpCode, renderPlainText, sanitizeHtml } from "../sanitize"
import type { AppState, ReaderMessage } from "../types"

function renderMessage(
  msg: ReaderMessage,
  isOnly: boolean,
  isLast: boolean,
  subject: string,
  state: AppState,
  actions: Actions,
): HTMLElement {
  const r = state.reader!
  const h = msg.header
  const isOpen = isOnly || r.expanded.has(h.id)
  const clock = state.view?.clock ?? null
  const fromName = msg.from_me ? "Me" : h.from?.name?.trim() || msg.from_raw || h.from?.address || "Unknown"
  const fromAddr = h.from?.address?.trim() || ""
  const dateStr = fmtMessageDate(h.date, clock)

  if (!isOpen) {
    return el(
      "button",
      {
        class: "msg-collapsed",
        dataset: { message: h.id },
        type: "button",
        onClick: () => actions.toggleMessage(h.id),
      },
      el("span", { class: "msg-collapsed-from" }, fromName),
      el("span", { class: "msg-collapsed-preview" }, h.preview || ""),
      el("span", { class: "msg-collapsed-date" }, dateStr),
    )
  }

  const toLine = fmtAddressList(h.to)
  const ccLine = fmtAddressList(h.cc)
  const head = el(
    "div",
    {
      class: `msg-open-head${isOnly ? " is-static" : ""}`,
      onClick: isOnly ? undefined : () => actions.toggleMessage(h.id),
    },
    el(
      "div",
      { class: "msg-head-left" },
      el(
        "div",
        { class: "msg-from-line" },
        el("span", { class: "msg-from-name" }, msg.from_me ? h.from?.name || "Me" : fromName),
        fromAddr && fromAddr.toLowerCase() !== fromName.toLowerCase()
          ? el("span", { class: "msg-from-addr" }, fromAddr)
          : null,
      ),
      toLine ? el("div", { class: "msg-rcpt-line" }, `to ${toLine}`) : null,
      ccLine ? el("div", { class: "msg-rcpt-line" }, `cc ${ccLine}`) : null,
    ),
    el(
      "div",
      { class: "msg-head-right" },
      h.starred ? icon("starFilled", 13) : null,
      el("span", null, dateStr),
    ),
  )

  const richHtml = r.bodies.get(h.id)
  const loadingBody = r.loadingBodies.has(h.id)
  let blockedImages = 0
  let trackersRemoved = 0
  const bodyEl = el("div", { class: "msg-body" })

  if (richHtml !== undefined && richHtml.trim().length > 0) {
    const clean = sanitizeHtml(richHtml)
    blockedImages = clean.blockedImages
    trackersRemoved = clean.trackersRemoved
    bodyEl.appendChild(clean.fragment)
  } else if (h.text && h.text.trim().length > 0) {
    bodyEl.appendChild(renderPlainText(h.text))
  } else if (loadingBody) {
    bodyEl.appendChild(el("p", { style: "color: var(--faint)" }, "Loading message…"))
  } else if (h.preview) {
    bodyEl.appendChild(renderPlainText(h.preview))
  } else {
    bodyEl.appendChild(el("p", { style: "color: var(--faint)" }, "(Empty message)"))
  }

  // Privacy / remote image / tracker notice
  let privacyEl: HTMLElement | null = null
  if (blockedImages > 0 || trackersRemoved > 0 || h.images_guarded) {
    const bits: string[] = []
    if (blockedImages > 0 || h.images_guarded) bits.push("The sender may see when you open this.")
    if (blockedImages === 1) bits.push("1 remote picture blocked")
    else if (blockedImages > 1) bits.push(`${blockedImages} remote pictures blocked`)
    if (trackersRemoved === 1) bits.push("1 tracker removed")
    else if (trackersRemoved > 1) bits.push(`${trackersRemoved} trackers removed`)

    privacyEl = el(
      "div",
      { class: "privacy-bar" },
      el("span", { class: "privacy-bar-text" }, icon("shield", 14), el("span", null, bits.join(" · "))),
      blockedImages > 0
        ? el("span", { class: "privacy-bar-note" }, "Open in desktop app to load remote images.")
        : null,
    )
  }

  // OTP sign-in code strip (on latest message)
  let otpEl: HTMLElement | null = null
  if (isLast) {
    const code = extractOtpCode(subject, h.text || h.preview || "", msg.from_me, msg.impostor)
    if (code) {
      const copied = r.copiedCode === code
      const display = /^\d{6}$/.test(code) ? `${code.slice(0, 3)} ${code.slice(3)}` : code
      otpEl = el(
        "div",
        { class: "otp-bar" },
        el(
          "button",
          {
            class: "otp-btn",
            type: "button",
            onClick: () => actions.copyOtp(code),
          },
          icon(copied ? "check" : "copy", 14),
          el("span", null, copied ? "Copied" : "Copy code"),
          el("span", { class: "otp-code" }, display),
        ),
      )
    }
  }

  // Quoted text
  let quoteEl: HTMLElement | null = null
  if (h.quoted && h.quoted.trim().length > 0 && richHtml === undefined) {
    const showing = r.showQuoted.has(h.id)
    quoteEl = el(
      "div",
      null,
      el(
        "button",
        {
          class: "quote-toggle",
          type: "button",
          title: showing ? "Hide quoted text" : "Show quoted text",
          "aria-expanded": showing ? "true" : "false",
          onClick: () => actions.toggleQuoted(h.id),
        },
        "•••",
      ),
      showing ? el("div", { class: "msg-quoted" }, renderPlainText(h.quoted)) : null,
    )
  }

  // Attachments
  const visibleAtts = (h.attachments || []).filter((a) => !a.inline)
  let attsEl: HTMLElement | null = null
  if (visibleAtts.length > 0) {
    attsEl = el(
      "div",
      { class: "msg-attachments" },
      ...visibleAtts.map((att) => {
        const dlKey = `${h.id}\x1f${att.id}`
        const busy = r.downloading.has(dlKey)
        return el(
          "button",
          {
            class: "att-chip",
            type: "button",
            disabled: !att.downloadable || busy,
            title: att.name,
            onClick: () => actions.downloadAttachment(r.key, h.id, att),
          },
          icon("paperclip", 13),
          el("span", { class: "att-name" }, att.name || "Attachment"),
          el("span", { class: "att-size" }, busy ? "Saving…" : fmtBytes(att.size)),
          icon("download", 13),
        )
      }),
    )
  }

  return el("article", { class: "msg-open", dataset: { message: h.id } }, head, privacyEl, otpEl, bodyEl, quoteEl, attsEl)
}

export function renderReader(state: AppState, actions: Actions): HTMLElement {
  const r = state.reader!
  const tray = el("main", { class: "tray" })

  if (r.loading && !r.page) {
    tray.appendChild(el("div", { class: "empty-state" }, el("p", { class: "empty-sub" }, "Loading conversation…")))
    return tray
  }

  if (r.error && !r.page) {
    tray.appendChild(
      el(
        "div",
        { class: "empty-state" },
        el("p", { class: "empty-title" }, "Couldn't open conversation"),
        el("p", { class: "empty-sub" }, r.error),
        el("button", { class: "key-btn", type: "button", onClick: () => actions.backFromReader() }, "Back"),
      ),
    )
    return tray
  }

  const page = r.page!
  const acct = state.dir?.accounts.find((a) => a.info.id === page.key.account)
  const metaParts: string[] = []
  if (acct) {
    const acctLabel = acct.info.name || acct.info.address || acct.info.id
    if (acctLabel) metaParts.push(acctLabel)
    if (!acct.rights.can_send) metaParts.push("Local drafts")
  }
  const subject = page.title || "(No subject)"
  const messages = page.messages
  const lastMsg = messages[messages.length - 1]
  const isOnly = messages.length === 1

  const col = el(
    "div",
    { class: "reader-col" },
    el("h1", { class: "reader-subject" }, subject),
    metaParts.length > 0 ? el("p", { class: "reader-meta" }, metaParts.join(" · ")) : null,
    page.earlier
      ? el(
          "div",
          { class: "reader-earlier" },
          el(
            "button",
            {
              class: "key-btn is-sm",
              type: "button",
              disabled: r.loadingEarlier,
              onClick: () => actions.loadEarlierMessages(),
            },
            r.loadingEarlier ? "Loading…" : "Show earlier messages",
          ),
        )
      : null,
    ...messages.map((m, i) => renderMessage(m, isOnly, i === messages.length - 1, subject, state, actions)),
    lastMsg
      ? el(
          "div",
          { class: "reader-actions" },
          el(
            "span",
            { class: "reader-action-wrap" },
            el(
              "button",
              {
                class: "key-btn",
                type: "button",
                onClick: () => actions.startDraft("Reply", page.key.account, lastMsg.header.id),
              },
              "Reply",
            ),
            keycaps(["R"]),
          ),
          el(
            "span",
            { class: "reader-action-wrap" },
            el(
              "button",
              {
                class: "key-btn",
                type: "button",
                onClick: () => actions.startDraft("ReplyAll", page.key.account, lastMsg.header.id),
              },
              "Reply all",
            ),
            keycaps(["A"]),
          ),
          el(
            "span",
            { class: "reader-action-wrap" },
            el(
              "button",
              {
                class: "key-btn",
                type: "button",
                onClick: () => actions.startDraft("Forward", page.key.account, lastMsg.header.id),
              },
              "Forward",
            ),
            keycaps(["F"]),
          ),
        )
      : null,
  )

  tray.appendChild(el("div", { class: "reader-scroll" }, col))
  return tray
}
