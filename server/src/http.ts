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

export interface JsonInit {
  status?: number;
  cache?: string;
  headers?: Record<string, string>;
}

export function json(body: unknown, init: JsonInit = {}): Response {
  return jsonText(JSON.stringify(body), init);
}

/** A response for JSON already serialised. */
export function jsonText(text: string, init: JsonInit = {}): Response {
  return new Response(text, {
    status: init.status ?? 200,
    headers: withBase({
      "Content-Type": "application/json; charset=utf-8",
      "Content-Security-Policy": JSON_CSP,
      "Cache-Control": init.cache ?? "no-store",
      ...init.headers,
    }),
  });
}

// The contract's statuses (site-chat-api.md, Basics). 405 and 426 are bad_request with their own
// status, passed by the caller.
export const STATUS: Record<ErrorCode, number> = {
  bad_request: 400,
  ineligible: 400,
  unauthorized: 401,
  blocked_site: 403,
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
