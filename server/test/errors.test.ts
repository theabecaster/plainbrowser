// The fallback error (contract: 500 `internal`, never cached).
import { env } from "cloudflare:workers";
import { describe, expect, it } from "vitest";
import { errorResponse, STATUS } from "../src/http";
import worker from "../src/index";
import { addThread, uniqueSite } from "./fixtures";

/** A D1 that fails every query, as during an outage. */
const brokenDB = {
  prepare() {
    return {
      bind() {
        return this;
      },
      first: () => Promise.reject(new Error("D1_ERROR: unavailable")),
      all: () => Promise.reject(new Error("D1_ERROR: unavailable")),
      run: () => Promise.reject(new Error("D1_ERROR: unavailable")),
    };
  },
  batch: () => Promise.reject(new Error("D1_ERROR: unavailable")),
} as unknown as D1Database;

describe("a failing database", () => {
  it.each(["/v1/s/never-cached.example", "/v1/t/aaaaaaaaaa", "/v1/t/aaaaaaaaaa/live?after=0", "/t/aaaaaaaaaa"])(
    "%s answers 500 internal, no-store, and no detail",
    async (path) => {
      const response = await worker.fetch(new Request(`https://chat.test${path}`, { headers: { Upgrade: "websocket" } }), { ...env, DB: brokenDB });
      expect(response.status).toBe(500);
      expect(response.headers.get("Cache-Control")).toBe("no-store");
      const text = await response.text();
      expect(JSON.parse(text)).toEqual({ error: { code: "internal" } });
      expect(text).not.toContain("D1_ERROR");
    },
  );

  it("a working database still answers (the broken one was only for those requests)", async () => {
    const id = await addThread({ site: uniqueSite() });
    expect((await worker.fetch(new Request(`https://chat.test/v1/t/${id}`), env)).status).toBe(200);
  });
});

describe("every contract code has the contract's status", () => {
  // docs/research/site-chat-api.md, Basics: "Statuses".
  it.each([
    ["bad_request", 400],
    ["ineligible", 400],
    ["unauthorized", 401],
    ["blocked_site", 403],
    ["not_found", 404],
    ["removed", 410],
    ["too_long", 413],
    ["rate_limited", 429],
    ["held", 202],
    ["internal", 500],
  ] as const)("%s is %i, no-store, exact body", async (code, status) => {
    expect(STATUS[code]).toBe(status);
    const response = errorResponse(code);
    expect(response.status).toBe(status);
    expect(response.headers.get("Cache-Control")).toBe("no-store");
    expect(await response.json()).toEqual({ error: { code } });
  });

  it("the table holds exactly the contract's codes", () => {
    expect(Object.keys(STATUS).sort()).toEqual(
      ["bad_request", "ineligible", "unauthorized", "blocked_site", "not_found", "removed", "too_long", "rate_limited", "held", "internal"].sort(),
    );
  });
});
