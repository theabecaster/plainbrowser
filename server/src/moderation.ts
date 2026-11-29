// Helpers for the moderation path (phase 2; nothing calls them yet).
//
// Order, so that no socket is admitted to a closed thread or site:
//   remove a thread:  room.closeThread(id), THEN set threads.state = 'removed' in D1.
//   block a site:     closeRoomsForBlock(env, site), THEN insert into blocked_sites, THEN
//                     closeRoomsForBlock(env, site) again (a path-based site that got its first
//                     thread between the two steps has a room the first pass did not know).
// Each step is idempotent: an interrupted moderation is repeated from the start.
// Undoing: the D1 write first, then room.reopenThread(id) or reopenRoomsForUnblock(env, site).
import { siteHost } from "./keys";

/**
 * The rooms a block of `site` reaches: the site's own room, and when `site` is a host, the room
 * of every path-based site under it that has a thread (`github.com` -> `github.com/owner/repo`).
 * A path-based site without a thread has no sockets, and its admission checks D1's block list.
 */
export async function roomsForBlock(db: D1Database, site: string): Promise<string[]> {
  const rooms = new Set([site]);
  if (siteHost(site) === site) {
    // '/' is 0x2F and '0' is 0x30: the range holds exactly the keys that start with `site/`.
    // Removed threads hold no sockets, so the two partial indexes of live threads suffice.
    const range = `site > ?1 || '/' AND site < ?1 || '0' AND visibility = 'public' AND state <> 'removed'`;
    const { results } = await db
      .prepare(`SELECT site FROM threads WHERE ${range} AND kind = 'site'
        UNION SELECT site FROM threads WHERE ${range} AND kind = 'page'`)
      .bind(site)
      .all<{ site: string }>();
    for (const row of results) rooms.add(row.site);
  }
  return [...rooms];
}

function room(env: Env, site: string) {
  return env.ROOMS.get(env.ROOMS.idFromName(site));
}

export async function closeRoomsForBlock(env: Env, site: string): Promise<void> {
  await Promise.all((await roomsForBlock(env.DB, site)).map((s) => room(env, s).closeSite(site)));
}

export async function reopenRoomsForUnblock(env: Env, site: string): Promise<void> {
  await Promise.all((await roomsForBlock(env.DB, site)).map((s) => room(env, s).unblockSite(site)));
}
