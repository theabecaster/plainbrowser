// Plain's chat server, phase 1: the read path (docs/research/site-chat-api.md).
//
// No request is logged: no console output, and Workers Logs are off in wrangler.jsonc.
import { errorResponse, forHead, json, methodNotAllowed } from "./http";
import { intParam, isThreadId, parseSite } from "./keys";
import { noticePage, threadPage } from "./page";
import { connectRequest } from "./room";
import { PAGE_LIMIT, readHistory, readSite, readThread } from "./store";

export { SiteRoom } from "./room";

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    try {
      return forHead(request, await route(request, env));
    } catch {
      // Never a stack trace to the client.
      return errorResponse("internal");
    }
  },
} satisfies ExportedHandler<Env>;

async function route(request: Request, env: Env): Promise<Response> {
  const url = new URL(request.url);
  const parts = url.pathname.split("/").slice(1); // "/v1/s/x" → ["v1", "s", "x"]
  if (request.method !== "GET" && request.method !== "HEAD") {
    return isRoute(parts) ? methodNotAllowed() : errorResponse("not_found");
  }
  const [a, b = "", c = "", d] = parts;
  if (a === "v1" && b === "s" && parts.length === 3) return site(c, env);
  if (a === "v1" && b === "t" && parts.length === 3) return history(c, url, env);
  if (a === "v1" && b === "t" && parts.length === 4 && d === "live") return live(c, url, request, env);
  if (a === "t" && parts.length === 2) return page(b, env);
  return errorResponse("not_found");
}

function isRoute(parts: string[]): boolean {
  return (
    (parts[0] === "v1" && (parts[1] === "s" || parts[1] === "t") && (parts.length === 3 || (parts.length === 4 && parts[3] === "live"))) ||
    (parts[0] === "t" && parts.length === 2)
  );
}

/** GET /v1/s/{site}: the site's room. The site arrives percent-encoded as one segment. */
async function site(segment: string, env: Env): Promise<Response> {
  let raw: string;
  try {
    raw = decodeURIComponent(segment);
  } catch {
    return errorResponse("bad_request");
  }
  const key = parseSite(raw);
  if (!key) return errorResponse("bad_request");
  const room = await readSite(env.DB, key);
  return json(
    {
      site: key,
      state: room.blocked ? "blocked" : "open",
      siteThread: room.siteThread,
      threads: room.threads,
      pageHashes: room.pageHashes,
    },
    { cache: "public, max-age=60" },
  );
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
