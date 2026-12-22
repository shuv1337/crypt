import type { ConvKey } from "./types"

// Mirrors client/mail_link.blood: `#mail/<account>/<conversation>[/<message>]`, each part an
// id's UTF-8 bytes in URL-safe base64 without padding.
export const MAIL_FRAGMENT = "#mail/"
const NATIVE_PREFIX_LENGTH = "inbox://mail/".length
const LINK_MAX = 8192

export interface MailCite {
  key: ConvKey
  message: string | null
}

export function isMailFragment(hash: string): boolean {
  return hash.startsWith(MAIL_FRAGMENT)
}

export function parseMailFragment(hash: string): MailCite | null {
  if (!isMailFragment(hash)) return null
  const rest = hash.slice(MAIL_FRAGMENT.length)
  if (rest.length + NATIVE_PREFIX_LENGTH > LINK_MAX) return null
  const parts = rest.split("/")
  if (parts.length !== 2 && parts.length !== 3) return null
  const ids = parts.map(decodeId)
  if (ids.some((id) => id === null)) return null
  const [account, id, message = null] = ids as string[]
  return { key: { account, id }, message }
}

function decodeId(part: string): string | null {
  if (!/^[A-Za-z0-9_-]+$/.test(part)) return null
  try {
    const raw = atob(part.replace(/-/g, "+").replace(/_/g, "/"))
    // Stray tail bits would give one id two spellings.
    const canonical = btoa(raw).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "")
    if (canonical !== part) return null
    const bytes = Uint8Array.from(raw, (c) => c.charCodeAt(0))
    const id = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true }).decode(bytes)
    return /[\u0000-\u001f\u007f-\u009f]/.test(id) ? null : id
  } catch {
    return null
  }
}
