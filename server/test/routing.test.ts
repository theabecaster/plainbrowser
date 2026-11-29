import { describe, expect, it } from "vitest";
import { addThread, get, uniqueSite } from "./fixtures";

describe("routing and headers", () => {
  it.each(["/", "/v1", "/v1/", "/v1/s", "/v1/s/", "/v1/t", "/v1/t/abcdefghij/other", "/t", "/t/", "/t/abcdefghij/x", "/v2/s/example.com", "/robots.txt"])(
    "%s is 404 not_found",
    async (path) => {
      const response = await get(path);
      expect(response.status).toBe(404);
      expect(await response.json()).toEqual({ error: { code: "not_found" } });
    },
  );

  it.each(["POST", "PUT", "DELETE", "PATCH", "OPTIONS"])("%s on a read route is 405 with Allow", async (method) => {
    const id = await addThread({ site: uniqueSite() });
    for (const path of [`/v1/s/example.com`, `/v1/t/${id}`, `/t/${id}`]) {
      const response = await get(path, { method });
      expect(response.status).toBe(405);
      expect(response.headers.get("Allow")).toBe("GET, HEAD");
      expect(await response.json()).toEqual({ error: { code: "bad_request" } });
    }
  });

  it("POST to an unknown route is 404", async () => {
    expect((await get("/v1/threads", { method: "POST" })).status).toBe(404);
  });

  it("every answer carries the security headers, no cookie and no CORS", async () => {
    const id = await addThread({ site: uniqueSite() });
    for (const path of ["/v1/s/example.com", `/v1/t/${id}`, `/t/${id}`, "/nope", "/v1/s/BAD"]) {
      const response = await get(path, { headers: { Origin: "https://evil.example", Cookie: "a=b" } });
      expect(response.headers.get("X-Content-Type-Options")).toBe("nosniff");
      expect(response.headers.get("Referrer-Policy")).toBe("no-referrer");
      expect(response.headers.get("Strict-Transport-Security")).toBe("max-age=31536000");
      expect(response.headers.get("Content-Security-Policy")).toMatch(/^default-src 'none'/);
      expect(response.headers.get("Set-Cookie")).toBeNull();
      expect(response.headers.get("Access-Control-Allow-Origin")).toBeNull();
      await response.arrayBuffer();
    }
  });
});
