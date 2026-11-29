// The site cache's clock (src/sitecache.ts), with a controlled clock, read and cache.
import { describe, expect, it } from "vitest";
import { cachedSite, EXPIRES, secondsLeft } from "../src/sitecache";

const KEY = "https://chat.test/v1/s/example.com";

class Clock {
  constructor(public t = 1_000_000) {}
  now(): number {
    return this.t;
  }
  advance(seconds: number): void {
    this.t += seconds * 1000;
  }
}

/** A cache in memory whose writes can take time on the clock. */
class FakeCache {
  entries = new Map<string, { text: string; headers: Headers }>();
  putDelay = 0;
  /** Seconds the hit's body takes to stream out. */
  bodyDelay = 0;
  puts = 0;
  constructor(private clock: Clock) {}
  async match(key: string): Promise<Response | undefined> {
    const e = this.entries.get(key);
    if (!e) return undefined;
    const clock = this.clock;
    const delay = this.bodyDelay;
    // highWaterMark 0: nothing is pulled (and no time passes) until the body is read.
    const body = new ReadableStream<Uint8Array>(
      {
        pull(controller) {
          clock.advance(delay);
          controller.enqueue(new TextEncoder().encode(e.text));
          controller.close();
        },
      },
      { highWaterMark: 0 },
    );
    return new Response(body, { headers: e.headers });
  }
  async put(key: string, response: Response): Promise<void> {
    this.clock.advance(this.putDelay);
    this.puts += 1;
    this.entries.set(key, { text: await response.text(), headers: new Headers(response.headers) });
  }
  asCache(): Cache {
    return this as unknown as Cache;
  }
}

function maxAge(response: Response): number {
  const m = /^public, max-age=(\d+)$/.exec(response.headers.get("Cache-Control") ?? "");
  if (!m) throw new Error(`not cacheable: ${response.headers.get("Cache-Control")}`);
  return Number(m[1]);
}

function setup() {
  const clock = new Clock();
  const cache = new FakeCache(clock);
  let state = "open";
  let reads = 0;
  let readDelay = 0;
  const read = async () => {
    reads += 1;
    const snapshot = { snapshot: reads, state }; // what D1 held when this read began
    clock.advance(readDelay);
    return snapshot;
  };
  return {
    clock,
    cache,
    read,
    reads: () => reads,
    setReadDelay: (s: number) => (readDelay = s),
    setState: (s: string) => (state = s),
    get: () => cachedSite(KEY, cache.asCache(), clock, read),
  };
}

describe("secondsLeft", () => {
  it("rounds down", () => {
    expect(secondsLeft(60_000, 0)).toBe(60);
    expect(secondsLeft(60_000, 100)).toBe(59);
    expect(secondsLeft(60_000, 59_900)).toBe(0);
    expect(secondsLeft(60_000, 61_000)).toBe(-1);
  });
});

describe("cachedSite", () => {
  it("a quick fill: 60 s, and the copy expires 60 s after the read began", async () => {
    const t = setup();
    const start = t.clock.now();
    const response = await t.get();
    expect(maxAge(response)).toBe(60);
    expect(Number(t.cache.entries.get(KEY)?.headers.get(EXPIRES))).toBe(start + 60_000);
    expect(t.cache.entries.get(KEY)?.headers.get("Cache-Control")).toBe("public, max-age=60");
    expect(response.headers.get(EXPIRES)).toBeNull();
  });

  it("the minute starts before the read: a 10 s read leaves 50 s", async () => {
    const t = setup();
    t.setReadDelay(10);
    const response = await t.get();
    expect(maxAge(response)).toBe(50);
    expect(t.cache.entries.get(KEY)?.headers.get("Cache-Control")).toBe("public, max-age=50");
  });

  it("a slow cache write shortens the answer too: 10 s read, 20 s write, 30 s left", async () => {
    const t = setup();
    t.setReadDelay(10);
    t.cache.putDelay = 20;
    expect(maxAge(await t.get())).toBe(30);
  });

  it("a block during a slow read shows within the minute of that read", async () => {
    const t = setup();
    const start = t.clock.now();
    let blockedAt = 0;
    const read = async () => {
      const snapshot = { state: "open" }; // what D1 held when the read began
      t.clock.advance(4);
      blockedAt = t.clock.now(); // moderation blocks the site while the read is in flight
      t.setState("blocked");
      t.clock.advance(6);
      return snapshot;
    };
    const response = await cachedSite(KEY, t.cache.asCache(), t.clock, read);
    expect(await response.json()).toEqual({ state: "open" });
    // Nobody may hold the stale answer past start + 60 s, which is within 60 s of the block.
    const servedUntil = t.clock.now() + maxAge(response) * 1000;
    expect(servedUntil).toBeLessThanOrEqual(start + 60_000);
    expect(servedUntil - blockedAt).toBeLessThanOrEqual(60_000);
    expect(Number(t.cache.entries.get(KEY)?.headers.get(EXPIRES))).toBe(start + 60_000);
    t.clock.t = start + 60_000;
    expect(await (await t.get()).json()).toEqual({ snapshot: 1, state: "blocked" });
  });

  it("hits count down in whole seconds, rounded down, and an expired copy is read again", async () => {
    const t = setup();
    expect(await (await t.get()).json()).toEqual({ snapshot: 1, state: "open" });
    t.clock.advance(30.5);
    const hit = await t.get();
    expect(maxAge(hit)).toBe(29);
    expect(await hit.json()).toEqual({ snapshot: 1, state: "open" });
    t.clock.advance(28.6); // 59.1 s in: 0.9 s left, which rounds to nothing
    t.setState("blocked");
    const fresh = await t.get();
    expect(await fresh.json()).toEqual({ snapshot: 2, state: "blocked" });
    expect(maxAge(fresh)).toBe(60);
  });

  it("freshness is counted after the cached body is read: a slow body means a fresh read", async () => {
    const t = setup();
    await t.get(); // snapshot 1, expires at 60 s
    t.clock.advance(59);
    t.cache.bodyDelay = 2; // the copy is matched at 59 s but finishes streaming at 61 s
    t.setState("blocked");
    const response = await t.get();
    expect(await response.json()).toEqual({ snapshot: 2, state: "blocked" });
    expect(maxAge(response)).toBe(60);
  });

  it("a slow body that still ends inside the minute is served with what is left after it", async () => {
    const t = setup();
    await t.get();
    t.clock.advance(40);
    t.cache.bodyDelay = 5;
    const response = await t.get();
    expect(await response.json()).toEqual({ snapshot: 1, state: "open" });
    expect(maxAge(response)).toBe(15);
  });

  it("when every read outlives its minute, the answer is 500 internal, never a stale snapshot", async () => {
    const t = setup();
    t.setReadDelay(61);
    const response = await t.get();
    expect(response.status).toBe(500);
    expect(response.headers.get("Cache-Control")).toBe("no-store");
    expect(await response.json()).toEqual({ error: { code: "internal" } });
    expect(t.cache.puts).toBe(0);
    expect(t.reads()).toBe(2);
  });

  it("a slow first read that is retried quickly is served from the second read", async () => {
    const t = setup();
    let n = 0;
    const read = async () => {
      n += 1;
      t.clock.advance(n === 1 ? 61 : 1);
      return { snapshot: n };
    };
    const response = await cachedSite(KEY, t.cache.asCache(), t.clock, read);
    expect(await response.json()).toEqual({ snapshot: 2 });
    expect(maxAge(response)).toBe(59);
    expect(t.cache.puts).toBe(1);
  });

  it("a cache write that outlives the minute: read again, then served from the second read", async () => {
    const t = setup();
    t.cache.putDelay = 61;
    let n = 0;
    const read = async () => {
      n += 1;
      if (n === 2) t.cache.putDelay = 0;
      return { snapshot: n };
    };
    const response = await cachedSite(KEY, t.cache.asCache(), t.clock, read);
    expect(await response.json()).toEqual({ snapshot: 2 });
    expect(maxAge(response)).toBe(60);
  });

  it("concurrent fills: each answer and copy stays within its own read's minute", async () => {
    const t = setup();
    const start = t.clock.now();
    t.setReadDelay(5);
    const [a, b] = await Promise.all([t.get(), t.get()]);
    // The clock is shared: the first read ran 0-5 s, the second 5-10 s.
    const bodies = [await a.json(), await b.json()] as { snapshot: number }[];
    expect(bodies.map((x) => x.snapshot).sort()).toEqual([1, 2]);
    for (const r of [a, b]) expect(maxAge(r)).toBeLessThanOrEqual(55);
    const stored = t.cache.entries.get(KEY);
    const storedSnapshot = (JSON.parse(stored?.text ?? "{}") as { snapshot: number }).snapshot;
    const expires = Number(stored?.headers.get(EXPIRES));
    // Whichever fill wrote last, its copy ends within the minute of its own read.
    expect(expires).toBe(start + (storedSnapshot === 1 ? 60_000 : 65_000));
    expect(t.reads()).toBe(2);
  });
});
