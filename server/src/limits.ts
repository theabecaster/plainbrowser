// Every number the contract fixes (docs/research/site-chat-api.md), in one place.

/** Messages per history page (`limit` default and maximum), and listed threads per site. */
export const PAGE_LIMIT = 50;
/** `pageHashes`: the page threads with the newest activity, at most this many. */
export const PAGE_HASH_LIMIT = 2000;
/** Live connections per thread and per site (one room holds one site). */
export const THREAD_SOCKET_LIMIT = 1000;
export const SITE_SOCKET_LIMIT = 10_000;
/** All transports a room keeps attached, closing ones included (the runtime's cap is 32,768). */
export const TRANSPORT_LIMIT = 12_000;
/** Admission reads a room has in flight at once; past that, 429 before touching D1. */
export const ADMISSION_READ_LIMIT = 200;
/** An admission whose D1 read takes longer is refused; its late result accepts nothing. */
export const ADMISSION_DEADLINE_MS = 5000;
/** Seconds in `Retry-After` when a room is full. */
export const FULL_RETRY_AFTER_S = 30;
/** How long `GET /v1/s/{site}` may be served from cache, server and app together. */
export const SITE_CACHE_S = 60;
/** Presence (`here`) to the other sockets goes out at most this often per room. */
export const PRESENCE_DELAY_MS = 1000;
/** A body: 1 to 500 Unicode scalar values after trimming White_Space (the write path checks it). */
export const BODY_MAX_SCALARS = 500;

/** Unicode White_Space at either end. Not String.trim(): that also strips U+FEFF and keeps U+0085. */
const EDGE_WHITE_SPACE = /^\p{White_Space}+|\p{White_Space}+$/gu;

/** `body` trimmed of Unicode White_Space, as the contract and the app trim it. */
export function trimBody(body: string): string {
  return body.replace(EDGE_WHITE_SPACE, "");
}

/** Unicode scalar values in the trimmed body: `[...body].length`, as the app counts. */
export function bodyLength(body: string): number {
  return [...trimBody(body)].length;
}
