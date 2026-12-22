import { expect, test } from "bun:test"
import { parseMailFragment } from "../src/mail_link"

const enc = (s: string | Uint8Array) => Buffer.from(s as string).toString("base64url")

test("reads a conversation, and one message in it", () => {
  const key = { account: "imap:ebd6-é", id: "imap:ebd6:t:a/b+c?" }
  const base = `#mail/${enc(key.account)}/${enc(key.id)}`
  expect(parseMailFragment(base)).toEqual({ key, message: null })
  expect(parseMailFragment(`${base}/${enc("m1")}`)).toEqual({ key, message: "m1" })
})

test("refuses anything else", () => {
  const a = enc("acct")
  const bad = [
    "",
    "#mail",
    "#mail/",
    `#mail/${a}`,
    `#mail/${a}/`,
    `#mail//${a}`,
    `#mail/${a}/${a}/`,
    `#mail/${a}/${a}/${a}/${a}`,
    `#MAIL/${a}/${a}`,
    `#other/${a}/${a}`,
    `mail/${a}/${a}`,
    `#mail/${a}/YQ==`,
    `#mail/${a}/YR`, // stray tail bits
    `#mail/${a}/Y`,
    `#mail/${a}/a+b/`,
    `#mail/${a}/${a}?x=1`,
    `#mail/${a}/${a} `,
    `#mail/${a}/${enc(new Uint8Array([0xff, 0xfe]))}`,
    `#mail/${a}/${enc("a\nb")}`,
    `#mail/${a}/${enc("a\u0085b")}`,
    `#mail/${a}/${enc("x".repeat(8192))}`,
  ]
  for (const hash of bad) expect(parseMailFragment(hash)).toBeNull()
})
