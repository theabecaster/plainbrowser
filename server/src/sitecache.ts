// GET /v1/s/{site} through this data center's cache (Cache API), at most SITE_CACHE_S old.
//
// The app may cache the answer too, so every answer's max-age is what is left of the snapshot's
// minute, and the minute starts BEFORE the D1 read: a thread created or a site blocked at any
// moment shows within SITE_CACHE_S in all. Remaining seconds round down. An expired snapshot is
// never served or stored: a hit with nothing left is a miss, and a fill that outlived its
// minute (a slow read or a slow cache write) reads again; after two such reads the answer is
// 500 internal, never stale content.
import { errorResponse, jsonText } from "./http";
import { SITE_CACHE_S } from "./limits";

/** When the cached copy's minute ends, in ms. Kept in the cache only, never sent. */
export const EXPIRES = "X-Plain-Expires";

export interface Clock {
  now(): number;
}

export function secondsLeft(deadline: number, now: number): number {
  return Math.floor((deadline - now) / 1000);
}

/**
 * The site's answer: from cache while it has whole seconds left, otherwise `read()` (the D1
 * listing), stored with its remaining lifetime. Only successful answers come through here.
 */
export async function cachedSite(cacheKey: string, cache: Cache, clock: Clock, read: () => Promise<unknown>): Promise<Response> {
  const hit = await cache.match(cacheKey).catch(() => undefined);
  if (hit) {
    const text = await hit.text();
    // Counted after the body is read: reading it takes time too.
    const left = secondsLeft(Number(hit.headers.get(EXPIRES)), clock.now());
    if (left > 0) return answer(text, left);
  }
  for (let attempt = 0; attempt < 2; attempt++) {
    const deadline = clock.now() + SITE_CACHE_S * 1000;
    const text = JSON.stringify(await read());
    if (secondsLeft(deadline, clock.now()) <= 0) continue;
    const stored = jsonText(text, { cache: `public, max-age=${secondsLeft(deadline, clock.now())}`, headers: { [EXPIRES]: String(deadline) } });
    await cache.put(cacheKey, stored).catch(() => {});
    const left = secondsLeft(deadline, clock.now());
    if (left > 0) return answer(text, left);
  }
  // Two snapshots each outlived their minute: no answer is better than a stale one.
  return errorResponse("internal");
}

function answer(text: string, left: number): Response {
  return jsonText(text, { cache: `public, max-age=${left}` });
}
