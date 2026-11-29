import { evictDurableObject, runDurableObjectAlarm, runInDurableObject } from "cloudflare:test";
import { env } from "cloudflare:workers";
import { describe, expect, it } from "vitest";
import { FULL_RETRY_AFTER_S } from "../src/limits";
import { closeRoomsForBlock, reopenRoomsForUnblock, roomsForBlock } from "../src/moderation";
import { connectRequest, type SiteRoom } from "../src/room";
import type { ThreadAccess } from "../src/store";
import type { LiveFrame, Message } from "../src/types";
import { addDirectThread, addMessages, addThread, blockSite, get, threadId, uniqueSite } from "./fixtures";

interface Socket {
  ws: WebSocket;
  frames: LiveFrame[];
  /** Resolves once `count` frames in all have arrived. */
  until(count: number): Promise<LiveFrame[]>;
  closed: Promise<CloseEvent>;
}

function wrap(response: Response): Socket {
  expect(response.status).toBe(101);
  const ws = response.webSocket;
  if (!ws) throw new Error("no socket");
  const frames: LiveFrame[] = [];
  const waiters: { count: number; resolve: (f: LiveFrame[]) => void }[] = [];
  ws.addEventListener("message", (event) => {
    frames.push(JSON.parse(event.data as string) as LiveFrame);
    for (const w of [...waiters]) {
      if (frames.length >= w.count) {
        waiters.splice(waiters.indexOf(w), 1);
        w.resolve(frames.slice());
      }
    }
  });
  const closed = new Promise<CloseEvent>((resolve) => ws.addEventListener("close", resolve));
  ws.accept();
  const until = (count: number) =>
    new Promise<LiveFrame[]>((resolve, reject) => {
      if (frames.length >= count) return resolve(frames.slice());
      const timer = setTimeout(() => reject(new Error(`timed out at ${frames.length} of ${count} frames: ${JSON.stringify(frames)}`)), 4000);
      waiters.push({ count, resolve: (f) => (clearTimeout(timer), resolve(f)) });
    });
  return { ws, frames, until, closed };
}

function connect(thread: string): Promise<Response> {
  return get(`/v1/t/${thread}/live`, { headers: { Upgrade: "websocket" } });
}

async function open(thread: string): Promise<Socket> {
  return wrap(await connect(thread));
}

function room(site: string) {
  return env.ROOMS.get(env.ROOMS.idFromName(site));
}

const sleep = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));

/** Runs the room's presence pass now (it is scheduled a moment after a connect or close). */
async function flush(site: string): Promise<void> {
  for (let i = 0; i < 20; i++) {
    if (await runDurableObjectAlarm(room(site))) return;
    await sleep(10);
  }
}

/** Waits until the room counts `count` sockets on the thread (a client close reaches it later). */
async function untilHere(site: string, thread: string, count: number): Promise<void> {
  for (let i = 0; i < 200; i++) {
    if ((await room(site).here(thread)) === count) return;
    await sleep(10);
  }
  throw new Error(`here never reached ${count}`);
}

/**
 * Holds the room's next admission read at a gate. `snapshot: "before"` reads D1 first and then
 * waits (the read saw the database as it was); `"after"` waits and then reads.
 */
async function gateNextLoad(site: string, snapshot: "before" | "after"): Promise<() => void> {
  let release!: () => void;
  const gate = new Promise<void>((resolve) => (release = resolve));
  await runInDurableObject(room(site), (instance: SiteRoom) => {
    const original = instance.load;
    let used = false;
    instance.load = async (thread: string): Promise<ThreadAccess> => {
      if (used) return original(thread);
      used = true;
      if (snapshot === "after") await gate;
      const result = await original(thread);
      if (snapshot === "before") await gate;
      return result;
    };
  });
  return release;
}

function message(seq: number, body = `message ${seq}`): Message {
  return { seq, author: null, body, createdAt: 1000 + seq, replyTo: null, deleted: false, hidden: false };
}


/** Lets queued frames arrive, to check that nothing more does. */
const settle = () => sleep(100);

async function setLimits(site: string, thread: number, all: number): Promise<void> {
  await runInDurableObject(room(site), (instance: SiteRoom) => {
    instance.limits = { thread, site: all };
  });
}

async function expectRefused(response: Response, status: number, code: string): Promise<void> {
  expect(response.status).toBe(status);
  expect(response.webSocket).toBeNull();
  expect(response.headers.get("Cache-Control")).toBe("no-store");
  expect(await response.json()).toEqual({ error: { code } });
}

async function expectFull(response: Response): Promise<void> {
  expect(response.headers.get("Retry-After")).toBe(String(FULL_RETRY_AFTER_S));
  await expectRefused(response, 429, "rate_limited");
}

const removeInD1 = (id: string) => env.DB.prepare(`UPDATE threads SET state = 'removed' WHERE id = ?1`).bind(id).run();
const reviveInD1 = (id: string) => env.DB.prepare(`UPDATE threads SET state = 'live' WHERE id = ?1`).bind(id).run();
const unblockInD1 = (site: string) => env.DB.prepare(`DELETE FROM blocked_sites WHERE site = ?1`).bind(site).run();

describe("GET /v1/t/{id}/live", () => {
  it("replays nothing: the first frame is here", async () => {
    const id = await addThread({ site: uniqueSite() });
    await addMessages(id, [{}, {}]);
    const s = await open(id);
    expect(await s.until(1)).toEqual([{ type: "here", count: 1 }]);
    await settle();
    expect(s.frames).toHaveLength(1);
    s.ws.close(1000);
  });

  it("ignores an old `after` parameter", async () => {
    const id = await addThread({ site: uniqueSite() });
    const response = await get(`/v1/t/${id}/live?after=5`, { headers: { Upgrade: "websocket" } });
    const s = wrap(response);
    expect(await s.until(1)).toEqual([{ type: "here", count: 1 }]);
    s.ws.close(1000);
  });

  it("presence: a new socket hears its count at once, the others after one coalesced pass", async () => {
    const site = uniqueSite();
    const id = await addThread({ site });
    const other = await addThread({ site });
    const a = await open(id);
    expect(await a.until(1)).toEqual([{ type: "here", count: 1 }]);
    const b = await open(id);
    expect(await b.until(1)).toEqual([{ type: "here", count: 2 }]);
    const c = await open(other);
    expect(await c.until(1)).toEqual([{ type: "here", count: 1 }]);

    await flush(site);
    expect((await a.until(2))[1]).toEqual({ type: "here", count: 2 });
    await settle();
    expect(b.frames).toHaveLength(1);
    expect(c.frames).toHaveLength(1);

    b.ws.close(1000);
    await untilHere(site, id, 1);
    await flush(site);
    expect((await a.until(3))[2]).toEqual({ type: "here", count: 1 });
    await settle();
    expect(c.frames).toHaveLength(1);
    a.ws.close(1000);
    c.ws.close(1000);
  });

  it("a burst of connections costs each existing socket one presence frame, not one per arrival", async () => {
    const site = uniqueSite();
    const id = await addThread({ site });
    const first = await open(id);
    await first.until(1);
    const rest: Socket[] = [];
    for (let i = 0; i < 15; i++) rest.push(await open(id));
    await flush(site);
    expect((await first.until(2))[1]).toEqual({ type: "here", count: 16 });
    await settle();
    expect(first.frames).toHaveLength(2);
    for (const [i, s] of rest.entries()) {
      expect(s.frames[0]).toEqual({ type: "here", count: i + 2 });
      expect(s.frames.length).toBe(i + 2 === 16 ? 1 : 2);
    }
    for (const s of [first, ...rest]) s.ws.close(1000);
  });

  it("is held by the room named by the thread's site", async () => {
    const site = uniqueSite();
    const id = await addThread({ site });
    const s = await open(id);
    await s.until(1);
    expect(await room(site).here(id)).toBe(1);
    expect(await room(uniqueSite()).here(id)).toBe(0);
    s.ws.close(1000);
  });

  it("publish sends frames in order to that thread's sockets only", async () => {
    const site = uniqueSite();
    const id = await addThread({ site });
    const other = await addThread({ site });
    const s = await open(id);
    const o = await open(other);
    await s.until(1);
    await o.until(1);
    await room(site).publish(id, { type: "message", message: message(1) });
    await room(site).publish(id, { type: "message", message: message(2) });
    await room(site).publish(id, { type: "deleted", seq: 1 });
    await room(site).publish(id, { type: "hidden", seq: 2, hidden: true });
    await room(site).publish(id, { type: "state", state: "locked" });
    expect((await s.until(6)).slice(1)).toEqual([
      { type: "message", message: message(1) },
      { type: "message", message: message(2) },
      { type: "deleted", seq: 1 },
      { type: "hidden", seq: 2, hidden: true },
      { type: "state", state: "locked" },
    ]);
    await settle();
    expect(o.frames.filter((f) => f.type !== "here")).toEqual([]);
    s.ws.close(1000);
    o.ws.close(1000);
  });

  describe("moderation: the room decides what is closed", () => {
    it("close enters during admission's D1 read, which saw the thread live: 410", async () => {
      const site = uniqueSite();
      const id = await addThread({ site });
      const release = await gateNextLoad(site, "before"); // the read sees "live"
      const pending = connect(id);
      await sleep(50);
      await room(site).closeThread(id); // moderation: room first...
      await removeInD1(id); // ...then D1
      release();
      await expectRefused(await pending, 410, "removed");
      expect(await room(site).here(id)).toBe(0);
    });

    it("close enters before admission: refused without a socket, whatever D1 says", async () => {
      const site = uniqueSite();
      const id = await addThread({ site });
      await room(site).closeThread(id); // moderation was interrupted before its D1 write
      await expectRefused(await connect(id), 410, "removed");
      await evictDurableObject(room(site));
      await expectRefused(await connect(id), 410, "removed"); // the flag is stored, not in memory
    });

    it("an admitted socket is closed by a later close, also after eviction", async () => {
      const site = uniqueSite();
      const id = await addThread({ site });
      const other = await addThread({ site });
      const s = await open(id);
      const o = await open(other);
      await s.until(1);
      await o.until(1);
      await evictDurableObject(room(site));
      await room(site).closeThread(id);
      expect((await s.until(2))[1]).toEqual({ type: "state", state: "removed" });
      expect((await s.closed).code).toBe(1000);
      expect(o.ws.readyState).toBe(WebSocket.OPEN);
      o.ws.close(1000);
    });

    it("closing twice is harmless, and reopen lets sockets in again once D1 agrees", async () => {
      const site = uniqueSite();
      const id = await addThread({ site });
      await room(site).closeThread(id);
      await room(site).closeThread(id);
      await removeInD1(id);
      await reviveInD1(id);
      await expectRefused(await connect(id), 410, "removed"); // the room still says removed
      await room(site).reopenThread(id);
      const s = await open(id);
      await s.until(1);
      s.ws.close(1000);
    });

    it("publishing a removed state closes the thread the same way", async () => {
      const site = uniqueSite();
      const id = await addThread({ site });
      const s = await open(id);
      await s.until(1);
      await room(site).publish(id, { type: "state", state: "removed" });
      expect((await s.until(2))[1]).toEqual({ type: "state", state: "removed" });
      expect((await s.closed).code).toBe(1000);
      await expectRefused(await connect(id), 410, "removed");
    });

    it("a block entering during admission's read: 403", async () => {
      const site = uniqueSite();
      const id = await addThread({ site });
      const release = await gateNextLoad(site, "before");
      const pending = connect(id);
      await sleep(50);
      await closeRoomsForBlock(env, site);
      await blockSite(site);
      release();
      await expectRefused(await pending, 403, "blocked_site");
    });

    it("a block closes every socket in the room and holds across eviction; unblock reopens", async () => {
      const site = uniqueSite();
      const a = await open(await addThread({ site }));
      const id = await addThread({ site });
      const b = await open(id);
      await a.until(1);
      await b.until(1);
      await evictDurableObject(room(site));
      await closeRoomsForBlock(env, site); // interrupted before the D1 write
      expect((await a.closed).code).toBe(1000);
      expect((await b.closed).code).toBe(1000);
      await evictDurableObject(room(site));
      await expectRefused(await connect(id), 403, "blocked_site");
      await reopenRoomsForUnblock(env, site);
      const c = await open(id);
      await c.until(1);
      c.ws.close(1000);
    });

    it("a host-wide block reaches the rooms of its path-based sites", async () => {
      const host = uniqueSite();
      const repo = `${host}/owner/repo`;
      const onHost = await addThread({ site: host });
      const onRepo = await addThread({ site: repo });
      await addThread({ site: `${host}/other/gone`, state: "removed" });
      await addThread({ site: `${host}x.example`, kind: "site" }); // not under the host
      expect((await roomsForBlock(env.DB, host)).sort()).toEqual([host, repo].sort());
      expect(await roomsForBlock(env.DB, repo)).toEqual([repo]);

      const h = await open(onHost);
      const r = await open(onRepo);
      await h.until(1);
      await r.until(1);
      await closeRoomsForBlock(env, host);
      await blockSite(host);
      expect((await h.closed).code).toBe(1000);
      expect((await r.closed).code).toBe(1000);
      await expectRefused(await connect(onRepo), 403, "blocked_site");

      // Unblocking the host leaves a separate block of the repo in place.
      await room(repo).closeSite(repo);
      await unblockInD1(host);
      await reopenRoomsForUnblock(env, host);
      await expectRefused(await connect(onRepo), 403, "blocked_site");
      await room(repo).unblockSite(repo);
      const again = await open(onRepo);
      await again.until(1);
      again.ws.close(1000);
    });

    it("D1 alone still refuses: removed or blocked with no room flag", async () => {
      const site = uniqueSite();
      const id = await addThread({ site });
      await removeInD1(id);
      await expectRefused(await room(site).fetch(connectRequest(id)), 410, "removed");
      await reviveInD1(id);
      await blockSite(site);
      await expectRefused(await room(site).fetch(connectRequest(id)), 403, "blocked_site");
    });
  });

  describe("limits and closing", () => {
    it("refuses past the thread and site limits, and recovers after a close and an eviction", async () => {
      const site = uniqueSite();
      const id = await addThread({ site });
      const other = await addThread({ site });
      await setLimits(site, 2, 3);
      const a = await open(id);
      const b = await open(id);
      await expectFull(await connect(id));
      const c = await open(other);
      await expectFull(await connect(other));

      b.ws.close(1000);
      await b.closed;
      const d = await open(id);
      await d.until(1);

      await evictDurableObject(room(site));
      await setLimits(site, 2, 3); // the field resets; the counts come from the runtime
      await expectFull(await connect(id));
      await expectFull(await connect(other));
      for (const s of [a, c, d]) s.ws.close(1000);
    });

    it("a peer that sends Close gets the handshake completed and can reconnect at a one-slot limit", async () => {
      const site = uniqueSite();
      const id = await addThread({ site });
      await setLimits(site, 1, 1);
      const a = await open(id);
      await a.until(1);
      a.ws.close(4000, "leaving");
      const event = await a.closed; // only arrives once the room echoes the Close
      expect(event.code).toBe(4000);
      expect(event.reason).toBe("leaving");
      const b = await open(id);
      expect(await b.until(1)).toEqual([{ type: "here", count: 1 }]);
      b.ws.close(1000);
    });

    it("connections racing for the last slot: exactly one gets in", async () => {
      const site = uniqueSite();
      const id = await addThread({ site });
      await setLimits(site, 1, 10);
      const responses = await Promise.all(Array.from({ length: 5 }, () => connect(id)));
      expect(responses.filter((r) => r.status === 101)).toHaveLength(1);
      expect(responses.filter((r) => r.status === 429)).toHaveLength(4);
      for (const r of responses) {
        if (r.webSocket) {
          r.webSocket.accept();
          r.webSocket.close(1000);
        } else await r.arrayBuffer();
      }
    });
  });

  describe("failures", () => {
    it("a failed D1 read answers 500 and leaves the slot free at a one-slot limit", async () => {
      const site = uniqueSite();
      const id = await addThread({ site });
      await setLimits(site, 1, 1);
      let original!: SiteRoom["load"];
      await runInDurableObject(room(site), (instance: SiteRoom) => {
        original = instance.load;
        instance.load = async () => {
          throw new Error("D1 is down");
        };
      });
      await expectRefused(await connect(id), 500, "internal");
      await expectRefused(await connect(id), 500, "internal");
      await runInDurableObject(room(site), (instance: SiteRoom) => {
        instance.load = original;
      });
      const s = await open(id);
      await s.until(1);
      s.ws.close(1000);
    });

    it("a socket that fails (an oversized frame) frees its place and the others hear it", async () => {
      const site = uniqueSite();
      const id = await addThread({ site });
      const a = await open(id);
      const b = await open(id);
      await a.until(1);
      await b.until(1);
      await flush(site);
      await a.until(2);
      b.ws.send("x".repeat(2 * 1024 * 1024)); // past the runtime's message size limit
      const event = await b.closed;
      expect(event.code).not.toBe(1000);
      await untilHere(site, id, 1);
      await flush(site);
      expect((await a.until(3))[2]).toEqual({ type: "here", count: 1 });
      a.ws.close(1000);
    });

    it("an application frame closes the socket (1008)", async () => {
      const site = uniqueSite();
      const id = await addThread({ site });
      const s = await open(id);
      await s.until(1);
      s.ws.send(JSON.stringify({ type: "message", body: "hi" }));
      expect((await s.closed).code).toBe(1008);
      await untilHere(site, id, 0);
    });

    it("a binary frame closes the socket too", async () => {
      const site = uniqueSite();
      const id = await addThread({ site });
      const s = await open(id);
      await s.until(1);
      s.ws.send(new Uint8Array([1, 2, 3]));
      expect((await s.closed).code).toBe(1008);
    });

    it("when the presence alarm cannot be set, the pass runs at once instead", async () => {
      const site = uniqueSite();
      const id = await addThread({ site });
      let tries = 0;
      await runInDurableObject(room(site), async (instance: SiteRoom, state) => {
        await state.storage.deleteAlarm();
        instance.armAlarm = async () => {
          tries += 1;
          throw new Error("storage unavailable");
        };
      });
      const a = await open(id);
      const b = await open(id);
      await b.until(1);
      // No alarm, no further activity: a still hears the new count.
      expect((await a.until(2))[1]).toEqual({ type: "here", count: 2 });
      b.ws.close(1000);
      expect((await a.until(3))[2]).toEqual({ type: "here", count: 1 });
      expect(tries).toBeGreaterThanOrEqual(3);
      expect(await runInDurableObject(room(site), (_: SiteRoom, state) => state.storage.getAlarm())).toBeNull();
      a.ws.close(1000);
    });
  });

  describe("after hibernation", () => {
    it("counts and publishes from the runtime's sockets, not memory", async () => {
      const site = uniqueSite();
      const id = await addThread({ site });
      const a = await open(id);
      await a.until(1);
      await evictDurableObject(room(site));
      const b = await open(id);
      expect(await b.until(1)).toEqual([{ type: "here", count: 2 }]);
      await flush(site);
      expect((await a.until(2))[1]).toEqual({ type: "here", count: 2 });
      await evictDurableObject(room(site));
      await room(site).publish(id, { type: "message", message: message(1) });
      expect((await a.until(3))[2]).toEqual({ type: "message", message: message(1) });
      expect((await b.until(2))[1]).toEqual({ type: "message", message: message(1) });
      await evictDurableObject(room(site));
      b.ws.close(1000);
      await untilHere(site, id, 1);
      await flush(site);
      expect((await a.until(4))[3]).toEqual({ type: "here", count: 1 });
      a.ws.close(1000);
    });
  });

  describe("refusals", () => {
    it("without an Upgrade header: 426", async () => {
      const id = await addThread({ site: uniqueSite() });
      const response = await get(`/v1/t/${id}/live`);
      expect(response.status).toBe(426);
      expect(response.headers.get("Upgrade")).toBe("websocket");
      expect(await response.json()).toEqual({ error: { code: "bad_request" } });
    });

    it.each([
      ["unknown", async (): Promise<string> => threadId(), 404, "not_found"],
      ["malformed", async (): Promise<string> => "bad-id", 404, "not_found"],
      ["direct message", addDirectThread, 404, "not_found"],
      ["removed", async (): Promise<string> => addThread({ site: uniqueSite(), state: "removed" }), 410, "removed"],
      [
        "blocked site",
        async (): Promise<string> => {
          const site = uniqueSite();
          const id = await addThread({ site });
          await blockSite(site);
          return id;
        },
        403,
        "blocked_site",
      ],
    ] as const)("a %s thread: %i", async (_, make, status, code) => {
      await expectRefused(await connect(await make()), status, code);
    });
  });
});
