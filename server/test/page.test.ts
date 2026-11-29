import { describe, expect, it } from "vitest";
import { flat, text } from "../src/page";
import { addDirectThread, addMessages, addThread, addUser, blockSite, get, threadId, uniqueSite } from "./fixtures";

const HOSTILE = `<script>alert("x")</script><img src=x onerror=alert(1)>'"&`;
const RLO = "‮gnp.exe";

async function pageText(path: string): Promise<{ status: number; html: string; response: Response }> {
  const response = await get(path);
  return { status: response.status, html: await response.text(), response };
}

function meta(html: string, attr: string, name: string): string | null {
  const re = new RegExp(`<meta ${attr}="${name}" content="([^"]*)">`);
  return re.exec(html)?.[1] ?? null;
}

describe("GET /t/{id}", () => {
  it("renders the site, title, original link, messages and the ways into Plain", async () => {
    const site = uniqueSite();
    const ada = await addUser("ada");
    const id = await addThread({ site, pathKey: "/story", title: "The story", displayUrl: `https://${site}/story` });
    await addMessages(id, [{ body: "Hello there", authorId: ada }, { body: "A reply", authorId: ada, replyTo: 1 }]);

    const { status, html, response } = await pageText(`/t/${id}`);
    expect(status).toBe(200);
    expect(response.headers.get("Content-Type")).toBe("text/html; charset=utf-8");
    expect(response.headers.get("Cache-Control")).toBe("public, max-age=60");
    expect(html).toContain(`<bdi>${site}</bdi>`);
    expect(html).toContain("<bdi>The story</bdi>");
    expect(html).toContain(`href="https://${site}/story"`);
    expect(html).toContain("Hello there");
    expect(html).toContain(`<li class="reply" id="m2">`);
    expect(html).toContain(`href="plainbrowser://t/${id}"`);
    expect(html).toContain(`href="https://apps.apple.com/app/id0000000000"`);
    expect(meta(html, "name", "apple-itunes-app")).toBe(`app-id=0000000000, app-argument=plainbrowser://t/${id}`);
    expect(meta(html, "property", "og:title")).toBe("The story");
    expect(meta(html, "property", "og:description")).toBe(`2 messages about ${site} on Plain`);
    expect(meta(html, "property", "og:url")).toBe(`https://chat.example.invalid/t/${id}`);
  });

  it("never puts message text in the head", async () => {
    const id = await addThread({ site: uniqueSite(), title: "Title" });
    await addMessages(id, [{ body: "very-private-words" }]);
    const { html } = await pageText(`/t/${id}`);
    const head = html.slice(0, html.indexOf("</head>"));
    expect(head).not.toContain("very-private-words");
    expect(html).toContain("very-private-words");
  });

  it("is self-contained: no script, no external resource, a strict policy", async () => {
    const id = await addThread({ site: uniqueSite() });
    const { html, response } = await pageText(`/t/${id}`);
    expect(html).not.toMatch(/<script/i);
    expect(html).not.toMatch(/<link/i);
    expect(html).not.toMatch(/src=/i);
    const csp = response.headers.get("Content-Security-Policy") ?? "";
    expect(csp).toMatch(/^default-src 'none'; style-src 'sha256-[A-Za-z0-9+/]+=*'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'$/);
    expect(response.headers.get("X-Frame-Options")).toBe("DENY");
    expect(response.headers.get("Set-Cookie")).toBeNull();
  });

  it("the style hash in the policy matches the inline style", async () => {
    const id = await addThread({ site: uniqueSite() });
    const { html, response } = await pageText(`/t/${id}`);
    const css = /<style>([\s\S]*?)<\/style>/.exec(html)?.[1] ?? "";
    const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(css));
    const b64 = btoa(String.fromCharCode(...new Uint8Array(digest)));
    expect(response.headers.get("Content-Security-Policy")).toContain(`'sha256-${b64}'`);
  });

  it("escapes every stored string", async () => {
    const author = await addUser(`${HOSTILE}handle`);
    const id = await addThread({ site: uniqueSite(), title: `${HOSTILE}title`, displayUrl: `https://example.com/"><script>x</script>` });
    await addMessages(id, [{ body: `${HOSTILE}body`, authorId: author }]);
    const { html } = await pageText(`/t/${id}`);
    expect(html).not.toContain("<script>");
    expect(html).not.toContain("<img");
    expect(html).not.toContain(`"x")`);
    expect(html).toContain("&lt;script&gt;alert(&quot;x&quot;)&lt;/script&gt;&lt;img src=x onerror=alert(1)&gt;&#39;&quot;&amp;body");
    expect(html).toContain("&lt;script&gt;alert(&quot;x&quot;)&lt;/script&gt;&lt;img src=x onerror=alert(1)&gt;&#39;&quot;&amp;handle");
    // Attribute values stay inside their quotes.
    const ogTitle = meta(html, "property", "og:title");
    expect(ogTitle).toBe("&lt;script&gt;alert(&quot;x&quot;)&lt;/script&gt;&lt;img src=x onerror=alert(1)&gt;&#39;&quot;&amp;title");
  });

  it("isolates right-to-left overrides in the body and strips them from the head", async () => {
    const author = await addUser(`evil${RLO}`);
    const id = await addThread({ site: uniqueSite(), title: `Title${RLO}` });
    await addMessages(id, [{ body: `look ${RLO}`, authorId: author }]);
    const { html } = await pageText(`/t/${id}`);
    const head = html.slice(0, html.indexOf("</head>"));
    expect(head).not.toMatch(/[‪-‮⁦-⁩‎‏؜]/);
    expect(head).toContain("<title>Titlegnp.exe · Plain</title>");
    expect(html).toContain(`<bdi>evil${RLO}</bdi>`);
    expect(html).toContain(`<bdi>look ${RLO}</bdi>`);
    expect(html).toContain(`<bdi>Title${RLO}</bdi>`);
  });

  it("links the original page only for an http(s) displayUrl", async () => {
    for (const bad of ["javascript:alert(1)", "data:text/html,x", "not a url", "  javascript:alert(1)"]) {
      const id = await addThread({ site: uniqueSite(), displayUrl: bad });
      const { html } = await pageText(`/t/${id}`);
      expect(html).not.toContain(`class="original"`);
      expect(html).not.toMatch(/href="(javascript|data):/i);
    }
    const none = await addThread({ site: uniqueSite(), displayUrl: null });
    expect((await pageText(`/t/${none}`)).html).not.toContain(`class="original"`);
  });

  it("shows deleted and hidden messages as such", async () => {
    const author = await addUser("bo");
    const id = await addThread({ site: uniqueSite() });
    await addMessages(id, [{ body: "erased-words", authorId: author, deleted: true }, { body: "behind a tap", authorId: author, hidden: true }]);
    const { html } = await pageText(`/t/${id}`);
    expect(html).not.toContain("erased-words");
    expect(html).toContain(`<p class="body gone">Deleted</p>`);
    expect(html).toContain("<details><summary>Hidden after reports</summary>");
    expect(html).toContain("behind a tap");
  });

  it("says when earlier messages are only in the app", async () => {
    const id = await addThread({ site: uniqueSite() });
    await addMessages(id, Array.from({ length: 51 }, () => ({})));
    const { html } = await pageText(`/t/${id}`);
    expect(html).toContain("Earlier messages are in the app.");
    expect(html).not.toContain(`id="m1"`);
    expect(html).toContain(`id="m51"`);
  });

  it("answers HEAD with the headers and no body", async () => {
    const id = await addThread({ site: uniqueSite() });
    const response = await get(`/t/${id}`, { method: "HEAD" });
    expect(response.status).toBe(200);
    expect(response.headers.get("Content-Type")).toBe("text/html; charset=utf-8");
    expect(await response.text()).toBe("");
  });

  it.each([
    ["unknown", async (): Promise<string> => threadId(), 404],
    ["malformed", async (): Promise<string> => "nope", 404],
    ["direct message", addDirectThread, 404],
    ["removed", async (): Promise<string> => addThread({ site: uniqueSite(), state: "removed" }), 410],
    [
      "blocked site",
      async (): Promise<string> => {
        const site = uniqueSite();
        const id = await addThread({ site });
        await blockSite(site);
        return id;
      },
      403,
    ],
  ] as const)("a %s thread gets a short notice page", async (_, make, status) => {
    const id = await make();
    const { status: got, html, response } = await pageText(`/t/${id}`);
    expect(got).toBe(status);
    expect(response.headers.get("Cache-Control")).toBe("no-store");
    expect(html).toContain(`<meta name="robots" content="noindex">`);
    expect(html).not.toContain("plainbrowser://");
  });
});

describe("escaping helpers", () => {
  it("text escapes the five characters", () => {
    expect(text(`<a href="x" title='y'>&</a>`)).toBe("&lt;a href=&quot;x&quot; title=&#39;y&#39;&gt;&amp;&lt;/a&gt;");
  });
  it("flat also drops direction controls", () => {
    expect(flat("a‮b⁦c‏d<")).toBe("abcd&lt;");
  });
});
