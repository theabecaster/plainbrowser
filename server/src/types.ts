// The wire objects of docs/research/site-chat-api.md, "Objects" and the live frames.

export type ThreadKind = "site" | "page";
export type ThreadState = "live" | "locked" | "removed";

export interface ThreadSummary {
  id: string;
  kind: ThreadKind;
  site: string;
  title: string | null;
  displayUrl: string | null;
  lastMessageAt: number;
  messageCount: number;
  posterCount: number;
}

export interface Thread extends ThreadSummary {
  state: ThreadState;
  listed: boolean;
  createdAt: number;
}

export interface Author {
  id: string;
  handle: string;
}

export interface Message {
  seq: number;
  author: Author | null;
  body: string | null;
  createdAt: number;
  replyTo: number | null;
  deleted: boolean;
  hidden: boolean;
}

export type LiveFrame =
  | { type: "message"; message: Message }
  | { type: "deleted"; seq: number }
  | { type: "hidden"; seq: number; hidden: boolean }
  | { type: "here"; count: number }
  | { type: "state"; state: ThreadState }
  | { type: "resync" }; // reserved by the contract; the server does not send it

export type ErrorCode =
  | "not_found"
  | "ineligible"
  | "blocked_site"
  | "removed"
  | "unauthorized"
  | "rate_limited"
  | "too_long"
  | "held"
  | "bad_request"
  | "internal";
