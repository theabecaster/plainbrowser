// Responses: JSON bodies, the contract's error shape, and the headers every answer carries.
import type { ErrorCode } from "./types";

/** Headers on every response. No cookies are ever set, and no CORS headers: only the app calls. */
const BASE_HEADERS: Record<string, string> = {
  "X-Content-Type-Options": "nosniff",
  "Referrer-Policy": "no-referrer",
  "Strict-Transport-Security": "max-age=31536000",
  "Cross-Origin-Resource-Policy": "same-origin",
};

/** For JSON: nothing in it may load or run. */
const JSON_CSP = "default-src 'none'; frame-ancestors 'none'";

export function withBase(headers: Record<string, string>): Headers {
  return new Headers({ ...BASE_HEADERS, ...headers });
}

export function json(body: unknown, init: { status?: number; cache?: string; headers?: Record<string, string> } = {}): Response {
  return new Response(JSON.stringify(body), {
    status: init.status ?? 200,
    headers: withBase({
      "Content-Type": "application/json; charset=utf-8",
      "Content-Security-Policy": JSON_CSP,
      "Cache-Control": init.cache ?? "no-store",
      ...init.headers,
    }),
  });
}

// The contract names the codes, not their statuses. Phase 1 uses bad_request, not_found, removed,
// blocked_site and internal; the write-path ones are provisional until phase 2 fixes them.
const STATUS: Record<ErrorCode, number> = {
  bad_request: 400,
  unauthorized: 401,
  blocked_site: 403,
  ineligible: 403,
  not_found: 404,
  removed: 410,
  too_long: 413,
  held: 202,
  rate_limited: 429,
  internal: 500,
};

export function errorResponse(code: ErrorCode, headers: Record<string, string> = {}, status = STATUS[code]): Response {
  return json({ error: { code } }, { status, headers });
}

export function methodNotAllowed(): Response {
  return errorResponse("bad_request", { Allow: "GET, HEAD" }, 405);
}

/** HEAD answers with GET's status and headers, and no body. */
export function forHead(request: Request, response: Response): Response {
  if (request.method !== "HEAD" || response.webSocket) return response;
  return new Response(null, { status: response.status, headers: response.headers });
}
