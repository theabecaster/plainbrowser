// GET /t/{id}: the share link's page (site-chat-api.md, "GET /t/{id}").
//
// Every stored string is hostile. All of it goes through `text()` (HTML escaping) and sits in a
// <bdi>, so a right-to-left override in a handle or a body cannot reorder the text around it.
// Strings that land where <bdi> cannot (the <title> and meta tags) also lose their direction
// controls. No script, no external resource; the one inline style is allowed by its hash.
import { withBase } from "./http";
import type { Message, Thread } from "./types";

export interface PageConfig {
  host: string; // CHAT_HOST
  appStoreUrl: string; // APP_STORE_URL
}

const CSS = `
:root{color-scheme:light dark;--bg:#FFF6E6;--card:#FFF9EE;--ink:#0A2133;--ink2:rgba(10,33,51,.72);--line:rgba(10,33,51,.12);--accent:#2973FF;--link:#1A52D0;--on-accent:#FFFFFF}
@media (prefers-color-scheme:dark){:root{--bg:#0A2133;--card:#11293D;--ink:#FFF6E6;--ink2:rgba(255,246,230,.76);--line:rgba(255,246,230,.14);--link:#8DB6FF}}
*{box-sizing:border-box}
body{margin:0;background:var(--bg);color:var(--ink);font:17px/1.45 -apple-system,system-ui,sans-serif;-webkit-text-size-adjust:100%}
main{max-width:640px;margin:0 auto;padding:24px 16px 48px}
header p{margin:0;color:var(--ink2);font-size:15px}
h1{margin:4px 0 8px;font-size:24px;line-height:1.25;overflow-wrap:anywhere}
a{color:var(--link)}
.original{display:inline-block;margin-top:4px;font-size:15px;overflow-wrap:anywhere}
.actions{display:flex;flex-wrap:wrap;gap:12px;margin:20px 0}
.button{display:inline-block;padding:12px 20px;border-radius:999px;text-decoration:none;font-weight:600;background:var(--card);color:var(--link);border:1px solid var(--line)}
.button.primary{background:var(--accent);color:var(--on-accent);border-color:var(--accent)}
ol{list-style:none;margin:0;padding:0;border-top:1px solid var(--line)}
li{padding:12px 0;border-bottom:1px solid var(--line)}
li.reply{padding-left:24px}
.meta{color:var(--ink2);font-size:14px}
.handle{font-weight:600;color:var(--ink)}
.body{margin:4px 0 0;white-space:pre-wrap;overflow-wrap:anywhere}
.gone{color:var(--ink2);font-style:italic}
summary{color:var(--ink2);cursor:pointer}
.note{color:var(--ink2);font-size:14px;margin-top:20px}
`;

let styleHash: Promise<string> | null = null;
function cssHash(): Promise<string> {
  styleHash ??= crypto.subtle.digest("SHA-256", new TextEncoder().encode(CSS)).then((d) => {
    let binary = "";
    for (const byte of new Uint8Array(d)) binary += String.fromCharCode(byte);
    return `'sha256-${btoa(binary)}'`;
  });
  return styleHash;
}

const ESCAPES: Record<string, string> = { "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" };

/** HTML-escapes a string for text or a quoted attribute. */
export function text(value: string): string {
  return value.replace(/[&<>"']/g, (c) => ESCAPES[c] ?? c);
}

// Direction controls: LRM, RLM, ALM, the embeddings and overrides, the isolates.
const BIDI_CONTROLS = /[‎‏؜‪-‮⁦-⁩]/g;

/** For the title and meta tags, where text cannot be isolated: escaped and without bidi controls. */
export function flat(value: string): string {
  return text(value.replace(BIDI_CONTROLS, ""));
}

/** A user string in the page body: escaped and isolated. */
function iso(value: string): string {
  return `<bdi>${text(value)}</bdi>`;
}

/** Only http and https links to the original page; anything else is not linked. */
function safeHttpUrl(raw: string | null): string | null {
  if (!raw) return null;
  try {
    const url = new URL(raw);
    return url.protocol === "https:" || url.protocol === "http:" ? url.href : null;
  } catch {
    return null;
  }
}

/** The App Store id for the Smart App Banner, from the configured App Store URL. */
function appStoreId(appStoreUrl: string): string | null {
  return /\/id(\d+)(?:[/?#]|$)/.exec(appStoreUrl)?.[1] ?? null;
}

function date(ms: number): string {
  return new Date(ms).toISOString().slice(0, 10);
}

function messageItem(m: Message): string {
  const handle = m.author ? `<span class="handle">${iso(m.author.handle)}</span>` : `<span class="handle">Deleted account</span>`;
  const when = `<time datetime="${new Date(m.createdAt).toISOString()}">${date(m.createdAt)}</time>`;
  let body: string;
  if (m.deleted || m.body === null) body = `<p class="body gone">Deleted</p>`;
  else if (m.hidden) body = `<details><summary>Hidden after reports</summary><p class="body" dir="auto">${iso(m.body)}</p></details>`;
  else body = `<p class="body" dir="auto">${iso(m.body)}</p>`;
  const cls = m.replyTo === null ? "" : ` class="reply"`;
  return `<li${cls} id="m${m.seq}"><div class="meta">${m.deleted ? "" : `${handle} · `}${when}</div>${body}</li>`;
}

function count(n: number): string {
  return n === 1 ? "1 message" : `${n} messages`;
}

/** The thread's page. `hasMore` adds a note that the app has the earlier messages. */
export async function threadPage(thread: Thread, messages: Message[], hasMore: boolean, config: PageConfig): Promise<Response> {
  const pageUrl = `https://${config.host}/t/${thread.id}`;
  const appLink = `plainbrowser://t/${thread.id}`;
  const heading = thread.title ?? thread.site;
  const original = safeHttpUrl(thread.displayUrl);
  const storeId = appStoreId(config.appStoreUrl);
  const description = `${count(thread.messageCount)} about ${thread.site} on Plain`;

  const head = [
    `<meta charset="utf-8">`,
    `<meta name="viewport" content="width=device-width,initial-scale=1">`,
    `<meta name="color-scheme" content="light dark">`,
    `<meta name="referrer" content="no-referrer">`,
    `<title>${flat(heading)} · Plain</title>`,
    storeId ? `<meta name="apple-itunes-app" content="app-id=${storeId}, app-argument=${text(appLink)}">` : "",
    // Link previews: the site, the title and a count. Never message text.
    `<meta property="og:site_name" content="Plain">`,
    `<meta property="og:type" content="website">`,
    `<meta property="og:title" content="${flat(heading)}">`,
    `<meta property="og:description" content="${flat(description)}">`,
    `<meta property="og:url" content="${text(pageUrl)}">`,
    `<meta name="description" content="${flat(description)}">`,
    `<style>${CSS}</style>`,
  ].join("");

  const header = [
    `<header>`,
    `<p>${iso(thread.site)} · ${count(thread.messageCount)}</p>`,
    `<h1 dir="auto">${iso(heading)}</h1>`,
    original ? `<a class="original" href="${text(original)}" rel="nofollow noopener noreferrer ugc">${iso(thread.displayUrl ?? original)}</a>` : "",
    `<p class="note">Not affiliated with ${iso(thread.site)}.</p>`,
    `</header>`,
  ].join("");

  const actions = `<div class="actions"><a class="button primary" href="${text(appLink)}">Open in Plain</a><a class="button" href="${text(config.appStoreUrl)}">Get Plain on the App Store</a></div>`;
  const locked = thread.state === "locked" ? `<p class="note">This thread is closed to new messages.</p>` : "";
  const earlier = hasMore ? `<p class="note">Earlier messages are in the app.</p>` : "";
  const list = messages.length > 0 ? `<ol>${messages.map(messageItem).join("")}</ol>` : `<p class="note">No messages yet.</p>`;

  const html = `<!doctype html><html lang="en"><head>${head}</head><body><main>${header}${actions}${locked}${earlier}${list}</main></body></html>`;
  return htmlResponse(html, 200, "public, max-age=60");
}

/** A plain page for a link that leads nowhere (unknown, removed, blocked). */
export async function noticePage(status: number, message: string): Promise<Response> {
  const html = `<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><meta name="color-scheme" content="light dark"><meta name="robots" content="noindex"><title>Plain</title><style>${CSS}</style></head><body><main><h1>${text(message)}</h1></main></body></html>`;
  return htmlResponse(html, status, "no-store");
}

async function htmlResponse(html: string, status: number, cache: string): Promise<Response> {
  const csp = `default-src 'none'; style-src ${await cssHash()}; base-uri 'none'; form-action 'none'; frame-ancestors 'none'`;
  return new Response(html, {
    status,
    headers: withBase({
      "Content-Type": "text/html; charset=utf-8",
      "Content-Security-Policy": csp,
      "X-Frame-Options": "DENY",
      "Cache-Control": cache,
    }),
  });
}
