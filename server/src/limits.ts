// Every number the contract fixes (docs/research/site-chat-api.md), in one place.

/** Messages per history page (`limit` default and maximum), and listed threads per site. */
export const PAGE_LIMIT = 50;
/** `pageHashes`: the page threads with the newest activity, at most this many. */
export const PAGE_HASH_LIMIT = 2000;
/** A socket's replay: more missing than this and it gets one `resync` frame instead. */
export const REPLAY_LIMIT = 100;
/** Live connections per thread and per site (one room holds one site). */
export const THREAD_SOCKET_LIMIT = 1000;
export const SITE_SOCKET_LIMIT = 10_000;
/** Seconds in `Retry-After` when a room is full. */
export const FULL_RETRY_AFTER_S = 30;
/** How long `GET /v1/s/{site}` may be served from cache, server and app together. */
export const SITE_CACHE_S = 60;
/** Presence (`here`) to the other sockets goes out at most this often per room. */
export const PRESENCE_DELAY_MS = 1000;
/** A body: 1 to 500 Unicode scalar values after trimming (the write path checks it). */
export const BODY_MAX_SCALARS = 500;

/** Unicode scalar values in `body` after trimming: `[...body].length`, as the app counts. */
export function bodyLength(body: string): number {
  return [...body.trim()].length;
}
