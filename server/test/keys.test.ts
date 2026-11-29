import { describe, expect, it } from "vitest";
import { intParam, isThreadId, parseSite, siteHost } from "../src/keys";
import { BODY_MAX_SCALARS, bodyLength } from "../src/limits";
import { urlHash } from "./fixtures";

describe("parseSite", () => {
  it.each([
    "nytimes.com",
    "alice.github.io",
    "github.com/owner/repo",
    "youtube.com/@channel",
    "reddit.com/r/swift",
    "xn--bcher-kva.example",
    "a",
    "a".repeat(253),
    `example.com/${"a".repeat(100)}`,
    "example.com/A.b_c~d-e",
  ])("accepts %s", (site) => {
    expect(parseSite(site)).toBe(site);
  });

  it.each([
    "",
    ".example.com",
    "example.com.",
    ".",
    "Example.com",
    "exa mple.com",
    "example.com/",
    "example.com//x",
    "example.com/a/b/c",
    "example.com/..",
    "example.com/.",
    "example.com/a/..",
    "example.com:8080",
    "user@example.com",
    "example.com?x=1",
    "example.com#x",
    "exämple.com",
    "example.com/ä",
    "example.com\n",
    "example.com\u0000",
    "example.com‮",
    "<script>.com",
    "'.com",
    "a".repeat(254),
    `example.com/${"a".repeat(101)}`,
    "/example.com",
    "example.com\\x",
  ])("refuses %j", (site) => {
    expect(parseSite(site)).toBeNull();
  });
});

describe("siteHost", () => {
  it("is the part before the first slash", () => {
    expect(siteHost("github.com/owner/repo")).toBe("github.com");
    expect(siteHost("nytimes.com")).toBe("nytimes.com");
  });
});

describe("isThreadId", () => {
  it("takes ten letters and digits only", () => {
    expect(isThreadId("aB3dE6gH9k")).toBe(true);
    expect(isThreadId("aB3dE6gH9")).toBe(false);
    expect(isThreadId("aB3dE6gH9kL")).toBe(false);
    expect(isThreadId("aB3dE6gH9-")).toBe(false);
    expect(isThreadId("aB3dE6gH9%")).toBe(false);
  });
});

describe("intParam", () => {
  it("parses plain digits in range", () => {
    expect(intParam(null, 1, 50, 50)).toBe(50);
    expect(intParam(null, 1, 50, null)).toBeNull();
    expect(intParam("7", 1, 50, null)).toBe(7);
    expect(intParam("0", 0, 5, null)).toBe(0);
  });
  it.each(["", "-1", "+1", "1.5", "1e3", " 1", "0x10", "abc", "9".repeat(16), "0"])("refuses %j where the minimum is 1", (raw) => {
    expect(intParam(raw, 1, Number.MAX_SAFE_INTEGER, null)).toBeUndefined();
  });
});

describe("urlHash", () => {
  it("matches the contract's vector: sha256 of the 14 bytes `example.com\\n/a`", async () => {
    // Independent of the helper's encoding: hash the bytes spelled out.
    const bytes = new Uint8Array([...new TextEncoder().encode("example.com"), 0x0a, ...new TextEncoder().encode("/a")]);
    expect(bytes.length).toBe(14);
    const digest = await crypto.subtle.digest("SHA-256", bytes);
    const hex = Array.from(new Uint8Array(digest), (b) => b.toString(16).padStart(2, "0")).join("");
    expect(await urlHash("example.com", "/a")).toBe(hex);
    expect(hex).toMatch(/^[0-9a-f]{64}$/);
  });
});

describe("bodyLength", () => {
  it("counts Unicode scalar values after trimming, as the app does", () => {
    expect(bodyLength("  hi  ")).toBe(2);
    expect(bodyLength("😀")).toBe(1); // one scalar, two UTF-16 units
    expect(bodyLength("é")).toBe(2); // e + combining accent: two scalars
    expect(bodyLength("👍🏽")).toBe(2); // emoji + skin tone: two scalars
    expect(bodyLength("x".repeat(BODY_MAX_SCALARS))).toBe(BODY_MAX_SCALARS);
    // Unicode White_Space, not String.trim(): NEL and the ideographic space go, a BOM stays.
    expect(bodyLength("\u0085hi\u3000")).toBe(2);
    expect(bodyLength("\uFEFFhi")).toBe(3);
    expect(bodyLength(" \u00A0\u2028 ")).toBe(0);
  });
});
