// Input checks at the edge (docs/research/site-chat-api.md, "Keys").

// The contract's site check: a registrable domain, never a path.
const SITE = /^[a-z0-9-]{1,63}(\.[a-z0-9-]{1,63}){1,10}$/;
const SITE_MAX = 253;
const THREAD_ID = /^[0-9A-Za-z]{10}$/;

/** A site key the server accepts, or null. */
export function parseSite(raw: string): string | null {
  return raw.length <= SITE_MAX && SITE.test(raw) ? raw : null;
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
