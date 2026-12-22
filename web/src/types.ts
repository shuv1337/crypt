import type { UiKind } from "./skins/types"

export interface ConvKey {
  account: string
  id: string
}

export interface CountPair {
  total: number
  unread: number
}

export interface Identity {
  address: string
  name: string
  default: boolean
  verified: boolean
  signature?: string
  signature_html?: string
}

export interface SenderAlias {
  pattern: string
  name: string
}

export interface AccountInfo {
  id: string
  name: string
  kind: string
  owner: string
  address: string | null
  hue?: number
  filing?: string
}

export interface AccountRights {
  can_draft: boolean
  can_send: boolean
  open: boolean
  mark: string
  star: string
  archive: string
  trash: string
  remote_writes: boolean
}

export interface AccountTrouble {
  kind: string
  since_ms: number
  attempts: number
  next_attempt_ms: number | null
  reason: string | null
}

export interface AccountEntry {
  info: AccountInfo
  identities: Identity[]
  sender_aliases: SenderAlias[]
  rights: AccountRights
  trouble: AccountTrouble | null
  sync: string
  pending_changes?: number
}

export interface MailboxEntry {
  account: string
  id: string
  name: string
  role: string
  count: CountPair
  parent: string | null
  leaf: string
  depth: number
  hidden: boolean
}

export interface DirectoryData {
  keep_draft_copy: boolean
  repairing: boolean
  network: string
  download_anyway: boolean
  auto_images: boolean
  revision: number
  auto_archive_signin: boolean
  accounts: AccountEntry[]
  boxes: MailboxEntry[]
  unified: MailboxEntry[]
  inbox: CountPair
  starred: CountPair
}

export interface ViewClock {
  now_ms: number
  offset_s: number
  zone: string
  hour12: boolean
}

export interface ThreadFacts {
  account: string
  id: string
  subject: string
  date: number
  category: string
  team: boolean
  unread: boolean
  starred: boolean
  attachment: boolean
  invite: boolean
  messages: number
  sender: string
  preview: string
  sender_address: string
  unread_count: number
  draft: boolean
  basis?: string | null
  arrived_at?: string | null
}

export interface ThreadPerson {
  name: string
  address: string
  me: boolean
  sender: boolean
}

export interface ThreadRow {
  key: ConvKey
  facts: ThreadFacts
  participants: string
  people: ThreadPerson[]
  lead: string
  mailboxes: string[]
  fresh: boolean
  impostor: unknown
  signin: { code?: string; link?: string; service?: string } | null
}

export type ViewRow =
  | { Heading: { key: string; label: string; count: number } }
  | { Thread: ThreadRow }

export interface ViewTab {
  id: string
  name: string
  unread: number
}

export interface ViewData {
  first_ordinal: number
  first_conversation: number
  revision: number
  epoch: number
  clock: ViewClock
  title: string
  rows_total: number
  count: CountPair
  rows: ViewRow[]
  next: string | null
  tabs: ViewTab[]
  active_tab: string | null
}

export interface SearchHit {
  row: ThreadRow
  matches?: {
    subject?: Array<[number, number]>
    preview?: Array<[number, number]>
  }
  server?: boolean
}

export interface SearchPageData {
  revision: number
  top: number
  hits: SearchHit[]
  total: number
  more: boolean
  next: string | null
}

export interface MailAddress {
  name: string
  address: string
}

export interface MessageAttachment {
  id: string
  name: string
  size: number
  mime: string
  downloadable: boolean
  inline: boolean
  cached: boolean
  too_large?: boolean
  original_name?: string | null
}

export interface MessagePart {
  id: string
  mime: string
  bytes: number
  attachment: boolean
  cached: boolean
}

export interface ReaderMessageHeader {
  id: string
  date: number
  from: MailAddress | null
  to: MailAddress[]
  cc: MailAddress[]
  preview: string
  quoted: string | null
  attachments: MessageAttachment[]
  parts: MessagePart[]
  mailboxes: string[]
  mime: string
  fetchable: boolean
  text: string
  clipped: boolean
  unread: boolean
  starred: boolean
  images_allowed: boolean
  images_guarded: boolean
  automated: string | null
  problem: string | null
  arrived_at: string | null
}

export interface ReaderMessage {
  text_cut: unknown
  from_raw: string
  text: string
  from_me: boolean
  header: ReaderMessageHeader
  content: string
  impostor: unknown
}

export interface RichBodyData {
  html: string
  inline_images: unknown[]
  legacy_metadata: boolean
}

export interface ReaderPage {
  earlier: string | null
  failure: string | null
  failed: number
  ready: number
  key: ConvKey
  title: string
  revision: number
  total: number
  messages: ReaderMessage[]
}

export interface ReaderWithBodiesData {
  page: ReaderPage
  bodies: Array<[string, RichBodyData | null]>
}

export interface AttachmentData {
  name: string
  mime: string
  detected: string | null
  bytes: number
  data: string
}

export type DraftMode = "New" | "Reply" | "ReplyAll" | "Forward"

export interface DraftFields {
  to: string[]
  cc: string[]
  bcc: string[]
  subject: string
  body: string
}

export interface DraftData {
  server: string
  other_version: string | null
  quote: string
  from: string
  id: string
  account: string
  revision: number
  mode: DraftMode
  fields: DraftFields
  thread: string | null
  parent_id: string | null
  refs: string[]
  attachments: Array<{ id: string; name?: string; size?: number }>
}

export interface DraftRowData {
  on_server: boolean
  account: string
  id: string
  local: boolean
  revision: number
  conversation: string | null
  to: string[]
  subject: string
  preview: string
  date: number
}

export interface SubmissionData {
  id: number
  account: string
  state: string
  due_ms: number | null
  waiting: { reason?: string; next_try_ms?: number } | null
  failure: string | null
}

export interface ServerInfo {
  version: string
  protocol: number
  local?: boolean
}

export type AppearanceMode = "system" | "light" | "dark"
export type ThemeId = "opencode" | "slate"
export type AccentId =
  | "indigo"
  | "blue"
  | "teal"
  | "green"
  | "amber"
  | "vermilion"
  | "rose"
  | "violet"
  | "ink"
export type DensityId = "compact" | "default" | "roomy"
export type TextSizeId = 90 | 100 | 110 | 125

export interface Prefs {
  mode: AppearanceMode
  theme: ThemeId
  accent: AccentId
  density: DensityId
  textSize: TextSizeId
  layout: UiKind
}

export type Screen = "loading" | "login" | "list" | "reader" | "compose"

export type PaletteMode =
  | { kind: "closed" }
  | { kind: "commands" }
  | { kind: "fromDraft"; account: string }
  | { kind: "fromDefault"; account: string }
  | { kind: "aliases"; account: string }
  | { kind: "aliasAccount" }

export interface UndoEntry {
  kind: "mail" | "send"
  op: number
  label: string
}

export interface ToastState {
  id: number
  text: string
  tone: "quiet" | "warn" | "bad"
  actionLabel?: string
  onAction?: () => void
}

export interface ComposeState {
  draft: DraftData
  toText: string
  ccText: string
  bccText: string
  bccOpen: boolean
  subject: string
  body: string
  from: string
  choseFrom: boolean
  dirty: boolean
  dirtyVersion: number
  saving: boolean
  savePromise: Promise<boolean> | null
  sending: boolean
  status: string
  error: string
  returnTo: "list" | "reader"
}

export interface ReaderState {
  key: ConvKey
  /** Opened from a link, so it need not be in the list behind it. */
  linked: boolean
  index: number
  total: number
  backLabel: string
  loading: boolean
  loadingEarlier: boolean
  error: string
  page: ReaderPage | null
  bodies: Map<string, string>
  loadingBodies: Set<string>
  expanded: Set<string>
  copiedCode: string | null
  showQuoted: Set<string>
  downloading: Set<string>
}

export interface AppState {
  screen: Screen
  info: ServerInfo | null
  prefs: Prefs
  dir: DirectoryData | null
  revision: number
  offline: boolean
  checking: boolean
  // List state
  scope: string
  tab: string | null
  epoch: number
  view: ViewData | null
  rows: ViewRow[]
  draftRows: DraftRowData[]
  nextCursor: string | null
  loadingList: boolean
  loadingMore: boolean
  listError: string
  cursorKey: string | null // `${account}\x1f${id}` or `draft:${id}`
  // Search state
  searchQuery: string | null
  searchHits: SearchHit[]
  searchTotal: number
  searchNext: string | null
  // Sub-screens
  reader: ReaderState | null
  compose: ComposeState | null
  // Overlays
  palette: PaletteMode
  paletteQuery: string
  paletteIndex: number
  foldersOpen: boolean
  settingsOpen: boolean
  // Feedback
  undoStack: UndoEntry[]
  toast: ToastState | null
  // Login
  loginError: string
  loginBusy: boolean
}
