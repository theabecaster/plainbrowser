// Plain's chat server, phase 1: the read path (docs/research/site-chat-api.md).
//
// No request is logged: no console output, and Workers Logs are off in wrangler.jsonc.
import { errorResponse, forHead, json, methodNotAllowed } from "./http";
import { intParam, isThreadId, parseSite } from "./keys";
import { noticePage, threadPage } from "./page";
import { connectRequest } from "./room";
import { PAGE_LIMIT, SITE_CACHE_S } from "./limits";
import { readHistory, readSite, readThread } from "./store";

export { SiteRoom } from "./room";

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    try {
      return forHead(request, await route(request, env, caches.default));
    } catch {
      // Never a stack trace to the client.
      return errorResponse("internal");
    }
  },
} satisfies ExportedHandler<Env>;

async function route(request: Request, env: Env, cache: Cache): Promise<Response> {
  const url = new URL(request.url);
  const found = match(url.pathname);
  if (!found) return errorResponse("not_found");
  if (request.method !== "GET" && request.method !== "HEAD") return methodNotAllowed();
  switch (found.route) {
    case "site":
      return site(found.segment, url, env, cache);
    case "history":
      return history(found.segment, url, env);
    case "live":
      return live(found.segment, url, request, env);
    case "page":
      return page(found.segment, env);
  }
}

type Route = { route: "site" | "history" | "live" | "page"; segment: string };

/** The route for a path, with its one variable segment (still percent-encoded). */
function match(pathname: string): Route | null {
  const parts = pathname.split("/").slice(1); // "/v1/s/x" → ["v1", "s", "x"]
  const [a, b = "", c = "", d] = parts;
  if (a === "v1" && b === "s" && parts.length === 3 && c) return { route: "site", segment: c };
  if (a === "v1" && b === "t" && parts.length === 3 && c) return { route: "history", segment: c };
  if (a === "v1" && b === "t" && parts.length === 4 && c && d === "live") return { route: "live", segment: c };
  if (a === "t" && parts.length === 2 && b) return { route: "page", segment: b };
  return null;
}

/** GET /v1/s/{site}: the site's room. The site arrives percent-encoded as one segment. */
async function site(segment: string, url: URL, env: Env, cache: Cache): Promise<Response> {
  let raw: string;
  try {
    raw = decodeURIComponent(segment);
  } catch {
    return errorResponse("bad_request");
  }
  const key = parseSite(raw);
  if (!key) return errorResponse("bad_request");

  // Served from this data center's cache for up to SITE_CACHE_S. The app may cache the answer
  // too, so a hit's max-age is what is left of those seconds: a new thread or a block shows
  // within SITE_CACHE_S in all. Only successful answers are cached.
  const cacheKey = new Request(`${url.origin}/v1/s/${encodeURIComponent(key)}`);
  const hit = await cache.match(cacheKey).catch(() => undefined);
  if (hit) return fromCache(hit);

  const room = await readSite(env.DB, key);
  const response = json(
    {
      site: key,
      state: room.blocked ? "blocked" : "open",
      siteThread: room.siteThread,
      threads: room.threads,
      pageHashes: room.pageHashes,
    },
    { cache: `public, max-age=${SITE_CACHE_S}`, headers: { [CACHED_AT]: String(Date.now()) } },
  );
  await cache.put(cacheKey, response.clone()).catch(() => {});
  response.headers.delete(CACHED_AT);
  return response;
}

/** When the cached copy was made. Kept in the cache only, never sent. */
const CACHED_AT = "X-Plain-Cached-At";

function fromCache(hit: Response): Response {
  const madeAt = Number(hit.headers.get(CACHED_AT));
  const age = Number.isFinite(madeAt) ? Math.floor((Date.now() - madeAt) / 1000) : SITE_CACHE_S;
  const left = Math.min(SITE_CACHE_S, Math.max(0, SITE_CACHE_S - age));
  const response = new Response(hit.body, hit);
  response.headers.delete(CACHED_AT);
  response.headers.set("Cache-Control", `public, max-age=${left}`);
  return response;
}

/** GET /v1/t/{id}?before=&limit=: the thread and one page of history. */
async function history(id: string, url: URL, env: Env): Promise<Response> {
  if (!isThreadId(id)) return errorResponse("not_found");
  const before = intParam(url.searchParams.get("before"), 1, Number.MAX_SAFE_INTEGER, null);
  // Above the maximum is served as the maximum.
  const limit = intParam(url.searchParams.get("limit"), 1, Number.MAX_SAFE_INTEGER, PAGE_LIMIT);
  if (before === undefined || limit === undefined || limit === null) return errorResponse("bad_request");
  const result = await readHistory(env.DB, id, before, Math.min(limit, PAGE_LIMIT));
  if (!result.access.ok) return errorResponse(result.access.code);
  // `here` is 0 until the count ships (phase 3); the room already knows it (SiteRoom.here).
  return json({ thread: result.access.thread, messages: result.messages, hasMore: result.hasMore, here: 0 });
}

/** GET /v1/t/{id}/live?after=: the thread's socket, held by its site's room. */
async function live(id: string, url: URL, request: Request, env: Env): Promise<Response> {
  if (request.headers.get("Upgrade")?.toLowerCase() !== "websocket") {
    return errorResponse("bad_request", { Upgrade: "websocket" }, 426);
  }
  if (!isThreadId(id)) return errorResponse("not_found");
  const after = intParam(url.searchParams.get("after"), 0, Number.MAX_SAFE_INTEGER, null);
  if (after === undefined || after === null) return errorResponse("bad_request");
  const access = await readThread(env.DB, id);
  if (!access.ok) return errorResponse(access.code);
  const room = env.ROOMS.get(env.ROOMS.idFromName(access.thread.site));
  return room.fetch(connectRequest(id, after));
}

/** GET /t/{id}: the share link's page. */
async function page(id: string, env: Env): Promise<Response> {
  if (!isThreadId(id)) return noticePage(404, "This thread does not exist.");
  const result = await readHistory(env.DB, id, null, PAGE_LIMIT);
  if (!result.access.ok) {
    switch (result.access.code) {
      case "removed":
        return noticePage(410, "This thread was removed.");
      case "blocked_site":
        return noticePage(403, "Chat is off for this site.");
      default:
        return noticePage(404, "This thread does not exist.");
    }
  }
  return threadPage(result.access.thread, result.messages, result.hasMore, {
    host: env.CHAT_HOST,
    appStoreUrl: env.APP_STORE_URL,
  });
}
