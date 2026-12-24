import { describe, expect, test } from "bun:test"
import {
  extractOtpCode,
  fuzzyScore,
  isValidMailbox,
  keywordScore,
  normalizeSenderAlias,
  parseRecipientInput,
  senderAliasKind,
  senderAliasMatches,
} from "../src/sanitize"

describe("sanitize pure helpers", () => {
  test("extractOtpCode requires sign-in intent and ignores own/impostor/year", () => {
    expect(extractOtpCode("Your verification code", "Use code 482910 to sign in.", false, null)).toBe("482910")
    expect(extractOtpCode("Your verification code", "Use code 482910 to sign in.", true, null)).toBeNull()
    expect(extractOtpCode("Your verification code", "Use code 482910 to sign in.", false, { kind: "spoof" })).toBeNull()
    expect(extractOtpCode("Invoice", "Total 482910 due in 2026.", false, null)).toBeNull()
  })

  test("mailbox and sender alias helpers", () => {
    expect(isValidMailbox("alice+1@example.com")).toBe(true)
    expect(isValidMailbox("bad..dot@example.com")).toBe(false)
    expect(isValidMailbox("no-at")).toBe(false)
    expect(normalizeSenderAlias("  Alice@Example.COM ")).toBe("alice@example.com")
    expect(normalizeSenderAlias("*@example.com")).toBe("*@example.com")
    expect(normalizeSenderAlias("*@*.example.com")).toBe("*@*.example.com")
    expect(normalizeSenderAlias("*@localhost")).toBeNull()
    expect(senderAliasKind("a@b.co")).toBe("Exact alias")
    expect(senderAliasKind("*@b.co")).toBe("Domain catch-all")
    expect(senderAliasKind("*@*.b.co")).toBe("Subdomain wildcard")
    expect(senderAliasMatches("*@example.com", "foo@example.com")).toBe(true)
    expect(senderAliasMatches("*@example.com", "foo@sub.example.com")).toBe(false)
    expect(senderAliasMatches("*@*.example.com", "foo@sub.example.com")).toBe(true)
    expect(senderAliasMatches("*@*.example.com", "foo@example.com")).toBe(false)
  })

  test("parseRecipientInput and fuzzy/keyword scoring", () => {
    expect(parseRecipientInput("a@b.co, c@d.co; e@f.co").length).toBe(3)
    expect(fuzzyScore("arc", "Archive")).not.toBeNull()
    expect(fuzzyScore("xyz", "Archive")).toBeNull()
    expect(keywordScore("done", "archive done")).not.toBeNull()
  })
})
