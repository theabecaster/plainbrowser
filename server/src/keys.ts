// Input checks at the edge (docs/research/site-chat-api.md, "Keys").

// The contract's site check. A host, then up to two path segments (`github.com/owner/repo`).
const SITE = /^[a-z0-9.-]{1,253}(\/[A-Za-z0-9._~@-]{1,100}){0,2}$/;
const THREAD_ID = /^[0-9A-Za-z]{10}$/;

/** A site key the server accepts, or null. Takes the decoded path segment. */
export function parseSite(raw: string): string | null {
  if (!SITE.test(raw)) return null;
  const [host = "", ...segments] = raw.split("/");
  // The contract: no leading or trailing dot on the host.
  if (host.startsWith(".") || host.endsWith(".")) return null;
  // Not in the contract's regex: `.` and `..` segments name no site and only invite path tricks.
  if (segments.some((s) => s === "." || s === "..")) return null;
  return raw;
}

/** The host part of a site key (`github.com` for `github.com/owner/repo`). */
export function siteHost(site: string): string {
  const slash = site.indexOf("/");
  return slash === -1 ? site : site.slice(0, slash);
}

export function isThreadId(raw: string): boolean {
  return THREAD_ID.test(raw);
}

/**
 * A query parameter as a whole number within [min, max]; `fallback` when it is absent; undefined
 * when it is present but not such a number. Only plain digits: no sign, exponent, spaces or hex.
 */
export function intParam(raw: string | null, min: number, max: number, fallback: number | null): number | null | undefined {
  if (raw === null) return fallback;
  if (!/^\d{1,15}$/.test(raw)) return undefined;
  const n = Number(raw);
  if (n < min || n > max) return undefined;
  return n;
}
