#!/usr/bin/env python3
"""Audit that deferred code only changes side-pane state with `cause: .late(...)`.

    pane_gate_lint.py    exit 1 when `cause: .user` (or `.user)` to a pane mutator) sits in a
                         deferred context or after `await`

Scans Packages/PlainKit/Sources/**/*.swift and Plain/**/*.swift.

Rule:
  - `cause: .user` / `cause: PaneCause.user` / `PaneCause.user`, or `.user)` passed to a pane
    mutator, must not appear inside a deferred/escaping closure body or after an `await` in the
    same function/closure.

Deferred closure openers recognized:
  - `Task`, `Task(...)`, `Task.detached`, `Task.detached(...)`
  - `.async`, `async(...)`, `asyncAfter(...)` (including `execute:` closure arguments)
  - `afterSheetsClose`, `closeSheet`, `dismiss(animated:...)`
  - `completion:` (and trailing completion closure of `UIView`/`Motion` `animate`/`crossfade`)
  - `completionHandler`, `setCompletionBlock`
  - `loadObject`, `loadItem`
  - `sink` (including `receiveValue:` / `receiveCompletion:`)
  - `addObserver(forName:...` (trailing or `using:`)
  - `onOpen...` / `on...` property assignments (`= {`)
  - trailing or labeled closure arguments of functions/parameters ending in
    `Completion`, `Handler`, `Ended`, `Finished`

User-input closures explicitly allowed (reset enclosing deferred/await state because the closure
fires on a fresh user tap; an `await` or deferred opener *inside* them is still flagged):
  - `UIAction`, `UIAction(...)`, `handler:` of `UIAction(...)`
  - `addAction(...)`
  - `primaryAction`

Allowlist: scripts/lib/pane_gate_allow.txt (`<file>:<function> # reason`, one per line).
`<file>` may be relative to the repo root or to Packages/PlainKit/Sources/ShellUI.

Limits:
  - Deterministic brace/paren/token scanner over comment- and string-stripped Swift source, not a
    full Swift syntax parser.
  - Does not trace indirect calls into separate synchronous helper functions or local nested
    functions called from a deferred closure or after `await`.
  - Strips string literal contents (including string interpolations) before scanning.
  - Scans `#if DEBUG` code the same as release code unless allowlisted.
  - Unlabeled `.user)` without `cause:` or `PaneCause.` is checked only when the enclosing call
    matches a known pane mutator name, to avoid false positives on unrelated Swift enums.
  - `addAction(` is treated as a user-input opener even on non-UIControl APIs (e.g. UIUpdateLink).
  - Opener and callee look-backs inspect a bounded window (`LOOKBACK_WINDOW = 512` chars before
    `{` or `(`, and up to `PAREN_LOOKBACK_WINDOW = 4096` chars across an enclosing `(...)`
    argument list) so scanning stays linear in file size.
"""
import bisect
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
SCAN_DIRS = (
    os.path.join(ROOT, "Packages", "PlainKit", "Sources"),
    os.path.join(ROOT, "Plain"),
)
SHELL_UI = os.path.join(ROOT, "Packages", "PlainKit", "Sources", "ShellUI")
ALLOWLIST = os.path.join(ROOT, "scripts", "lib", "pane_gate_allow.txt")

PANE_MUTATORS = frozenset({
    "set", "chooseWidth", "beginUserWidthDrag", "allows",
    "setSidePane", "setMessagesOpen", "givePageItsRoom",
    "openSidePane", "closeSidePane", "toggleSidePane", "showSidePaneSection",
    "showMessages", "openMessages", "openMessagesFromNotification",
    "showMessagesRequests", "showMessagesSurface", "hideMessagesSurface",
    "messagesEntryTapped", "messagesOpenLink", "messagesOpenSiteComment",
    "messagesOpenPostInPlain", "messagesBackToConversation", "postBackToConversation",
    "openPostViewer", "postFrameWillShowWebsite", "promotePostViewer",
    "toggleSidePaneTakeOver", "sidePaneWillCloseFromDivider",
    "openFromSidePane", "sidePaneGivesPageItsWidth",
    "move", "step", "begin", "settle", "closeWhileSettling",
    "open", "showArrival", "openLink", "openWebLink", "arrive",
    "perform", "openDroppedLinks", "openInThisWindow",
    "showHistory", "showRequestedTab", "openInOtherPane",
    "openInOtherPaneFromMenu", "openTabFromOtherDevice", "findOnPage",
})

# Order matters: match `cause: .user` / `cause: PaneCause.user` before bare `PaneCause.user`
# before `.user)` (positive lookahead so `)` is still processed for paren_depth).
TOKEN = re.compile(
    r"\bcause\s*:\s*(?:PaneCause\s*)?\.\s*user\b"
    r"|\bPaneCause\s*\.\s*user\b"
    r"|\.\s*user\b(?=\s*\))"
    r"|\b(?:func|init|await|struct|class|enum|extension|protocol|var|let)\b"
    r"|[{}();]"
)

DEFERRED_SUFFIXES = ("Completion", "Handler", "Ended", "Finished")

# Bounded look-back window (characters) before `{` or `(` for end-anchored opener/callee regexes.
# Keeps every per-brace check O(1) instead of scanning the entire file prefix.
LOOKBACK_WINDOW = 512
# Extended bound used only when walking back across a long `(...)` argument list (e.g. multi-line
# `UIView.animate(animations: { ... }) { ... }`) or finding an enclosing call's `(`.
PAREN_LOOKBACK_WINDOW = 4096

_DEFERRED_DIRECT_IDENTS = frozenset({
    "afterSheetsClose", "closeSheet", "setCompletionBlock", "sink", "completionHandler",
})
_DEFERRED_PAREN_IDENTS = frozenset({
    "asyncAfter", "afterSheetsClose", "closeSheet", "setCompletionBlock",
    "loadObject", "loadItem", "sink", "completionHandler",
})
_DEFERRED_POS_IDENTS = frozenset({
    "async", "asyncAfter", "afterSheetsClose", "closeSheet",
    "setCompletionBlock", "loadObject", "loadItem", "sink", "completionHandler",
})

# Precompiled regexes (never recompile or pass raw pattern strings inside per-token hot paths).
_RE_CALLEE = re.compile(
    r"([A-Za-z_][A-Za-z0-9_]*(?:[?!]?\s*\.\s*[A-Za-z_][A-Za-z0-9_]*)*)$"
)
_RE_CALLEE_STRIP = re.compile(r"[?!\s]+")
_RE_TRAILING_IDENT = re.compile(r"\b([A-Za-z_][A-Za-z0-9_]*)$")
_RE_PRIMARY_ACTION_COLON = re.compile(r"\bprimaryAction\s*:$")
_RE_HANDLER_COLON = re.compile(r"\bhandler\s*:$")
_RE_ON_ASSIGN = re.compile(r"\b(on[A-Z][A-Za-z0-9_]*)\s*(?<![=!<>])=$")
_RE_TYPED_ON_ASSIGN = re.compile(
    r"\b(?:var|let)\s+(on[A-Z][A-Za-z0-9_]*)\s*:[^={;\n]{1,512}(?<![=!<>])=$"
)
_RE_LABEL_COLON = re.compile(r"\b([A-Za-z_][A-Za-z0-9_]*)\s*:$")
_RE_TASK_DETACHED = re.compile(r"\bTask\.detached$")
_RE_DOT_ASYNC = re.compile(r"\.\s*async$")
_RE_FUNC_OR_GET_ASYNC = re.compile(r"(?:\)|\bget)\s+async$")
_RE_UIVIEW_OR_MOTION_ANIMATE = re.compile(r"\b(?:UIView|Motion)\.(?:animate|crossfade)$")
_RE_ANIMATED = re.compile(r"\banimated\s*:")
_RE_FOR_NAME = re.compile(r"\bforName\s*:")
_RE_ANIMATIONS_OR_CHANGES = re.compile(r"\b(?:animations|changes)\s*:")
_RE_FUNC_NAME = re.compile(r"\s+([A-Za-z_][A-Za-z0-9_]*)")
_RE_INIT_HEADER = re.compile(r"\s*[?!]?\s*(?:<[^>]+>\s*)?\(")
_RE_COLON = re.compile(r"\s*:")
_RE_WHITESPACE = re.compile(r"\s+")


def _skip_string(src: str, i: int, out: list, hashes: int, multiline: bool) -> int:
    """Append spaces (keeping newlines) for a Swift string literal starting after its opening delimiter."""
    n = len(src)
    end_delim = ('"""' if multiline else '"') + ("#" * hashes)
    esc_prefix = "\\" + ("#" * hashes)
    while i < n:
        if src.startswith(end_delim, i):
            out.append(" " * len(end_delim))
            return i + len(end_delim)
        if src.startswith(esc_prefix, i):
            k = i + len(esc_prefix)
            if k < n and src[k] == "(":
                out.append(" " * (len(esc_prefix) + 1))
                i = k + 1
                depth = 1
                while i < n and depth > 0:
                    ch = src[i]
                    if ch == '"':
                        if src[i:i + 3] == '"""':
                            out.append("   ")
                            i = _skip_string(src, i + 3, out, hashes=0, multiline=True)
                        else:
                            out.append(" ")
                            i = _skip_string(src, i + 1, out, hashes=0, multiline=False)
                    elif ch == "#":
                        j = i
                        while j < n and src[j] == "#":
                            j += 1
                        if j < n and src[j] == '"':
                            h = j - i
                            if src[j:j + 3] == '"""':
                                out.append(" " * (h + 3))
                                i = _skip_string(src, j + 3, out, hashes=h, multiline=True)
                            else:
                                out.append(" " * (h + 1))
                                i = _skip_string(src, j + 1, out, hashes=h, multiline=False)
                        else:
                            out.append(" ")
                            i += 1
                    else:
                        if ch == "(":
                            depth += 1
                        elif ch == ")":
                            depth -= 1
                        out.append("\n" if ch == "\n" else " ")
                        i += 1
                continue
            end = min(k + 1, n)
            for c in src[i:end]:
                out.append("\n" if c == "\n" else " ")
            i = end
            continue
        ch = src[i]
        out.append("\n" if ch == "\n" else " ")
        i += 1
    return i


def strip_comments_and_strings(src: str) -> str:
    """Replace comments and string literal contents with spaces, preserving every newline and offset."""
    out: list = []
    i = 0
    n = len(src)
    while i < n:
        ch = src[i]
        nxt = src[i + 1] if i + 1 < n else ""
        if ch == "/" and nxt == "/":
            while i < n and src[i] != "\n":
                out.append(" ")
                i += 1
            continue
        if ch == "/" and nxt == "*":
            depth = 1
            out.append("  ")
            i += 2
            while i < n and depth > 0:
                if src[i] == "/" and i + 1 < n and src[i + 1] == "*":
                    depth += 1
                    out.append("  ")
                    i += 2
                elif src[i] == "*" and i + 1 < n and src[i + 1] == "/":
                    depth -= 1
                    out.append("  ")
                    i += 2
                elif src[i] == "\n":
                    out.append("\n")
                    i += 1
                else:
                    out.append(" ")
                    i += 1
            continue
        if ch == "#":
            j = i
            while j < n and src[j] == "#":
                j += 1
            if j < n and src[j] == '"':
                h = j - i
                if src[j:j + 3] == '"""':
                    out.append(" " * (h + 3))
                    i = _skip_string(src, j + 3, out, hashes=h, multiline=True)
                else:
                    out.append(" " * (h + 1))
                    i = _skip_string(src, j + 1, out, hashes=h, multiline=False)
                continue
            out.append(ch)
            i += 1
            continue
        if ch == '"':
            if src[i:i + 3] == '"""':
                out.append("   ")
                i = _skip_string(src, i + 3, out, hashes=0, multiline=True)
            else:
                out.append(" ")
                i = _skip_string(src, i + 1, out, hashes=0, multiline=False)
            continue
        out.append(ch)
        i += 1
    return "".join(out)


def find_matching_open_paren(text: str, close_pos: int, min_pos: int = 0) -> int:
    depth = 0
    i = close_pos
    while i >= min_pos:
        ch = text[i]
        if ch == ")":
            depth += 1
        elif ch == "(":
            depth -= 1
            if depth == 0:
                return i
        i -= 1
    return -1


def _before_matching_paren(clean: str, win_start: int, prefix: str):
    """For a `prefix` ending in `)`, return `(before, args_start, args_end)` or None."""
    close_p = win_start + len(prefix) - 1
    open_p_local = find_matching_open_paren(prefix, len(prefix) - 1)
    if open_p_local >= 0:
        open_p = win_start + open_p_local
    else:
        # Long argument list (e.g. multi-line `UIView.animate(animations: { ... })`):
        # extend only the paren walk up to PAREN_LOOKBACK_WINDOW, then bound `before`.
        open_p = find_matching_open_paren(
            clean, close_p, min_pos=max(0, close_p - PAREN_LOOKBACK_WINDOW)
        )
        if open_p < 0:
            return None
    before = clean[max(0, open_p - LOOKBACK_WINDOW):open_p].rstrip()
    return (before, open_p + 1, close_p)


def enclosing_call(clean: str, pos: int):
    """Return `(callee, open_paren_pos)` for the immediately enclosing `callee(...)` call, or None."""
    p = b = c = 0
    i = pos - 1
    min_pos = max(0, pos - PAREN_LOOKBACK_WINDOW)
    while i >= min_pos:
        ch = clean[i]
        if ch == ")":
            p += 1
        elif ch == "(":
            if p == 0 and b == 0 and c == 0:
                before = clean[max(0, i - LOOKBACK_WINDOW):i].rstrip()
                m = _RE_CALLEE.search(before)
                if not m:
                    return None
                callee = _RE_CALLEE_STRIP.sub("", m.group(1))
                return (callee, i)
            if p > 0:
                p -= 1
            else:
                return None
        elif ch == "]":
            b += 1
        elif ch == "[":
            if b > 0:
                b -= 1
            else:
                return None
        elif ch == "}":
            c += 1
        elif ch == "{":
            if c > 0:
                c -= 1
            else:
                return None
        elif ch == ";" and p == 0 and b == 0 and c == 0:
            return None
        i -= 1
    return None


def user_input_opener(clean: str, brace_pos: int):
    """Return the user-input closure label if `{` at `brace_pos` opens an allowed user-input closure."""
    win_start = max(0, brace_pos - LOOKBACK_WINDOW)
    prefix = clean[win_start:brace_pos].rstrip()
    if not prefix:
        return None
    last = prefix[-1]
    if last == ":":
        if _RE_PRIMARY_ACTION_COLON.search(prefix):
            return "primaryAction"
        if _RE_HANDLER_COLON.search(prefix):
            call = enclosing_call(clean, brace_pos)
            if call is not None:
                tail = call[0].split(".")[-1]
                if tail == "UIAction":
                    return "UIAction(handler:)"
                if tail == "addAction":
                    return "addAction("
        return None
    if last.isalnum() or last == "_":
        m = _RE_TRAILING_IDENT.search(prefix)
        if m:
            ident = m.group(1)
            if ident in ("UIAction", "addAction", "primaryAction"):
                return ident
        return None
    if last == ")":
        paren = _before_matching_paren(clean, win_start, prefix)
        if paren is not None:
            m = _RE_TRAILING_IDENT.search(paren[0])
            if m:
                ident = m.group(1)
                if ident == "UIAction":
                    return "UIAction("
                if ident == "addAction":
                    return "addAction("
                if ident == "primaryAction":
                    return "primaryAction"
        return None
    if last in ("(", ","):
        call = enclosing_call(clean, brace_pos)
        if call is not None:
            tail = call[0].split(".")[-1]
            if tail in ("UIAction", "addAction"):
                return f"{tail}("
    return None


def deferred_opener(clean: str, brace_pos: int):
    """Return the deferred-closure reason if `{` at `brace_pos` opens a tracked deferred closure."""
    win_start = max(0, brace_pos - LOOKBACK_WINDOW)
    prefix = clean[win_start:brace_pos].rstrip()
    if not prefix:
        return None
    last = prefix[-1]

    # 1. `onOpen...` / `on...` property assignments (`= {`) or typed `var`/`let` declarations.
    if last == "=":
        if len(prefix) >= 2 and prefix[-2] in "=!<>":
            return None
        m = _RE_ON_ASSIGN.search(prefix)
        if not m:
            m = _RE_TYPED_ON_ASSIGN.search(prefix)
        if m:
            return f"{m.group(1)} ="
        return None

    # 2. Labeled closure parameters (`completion:`, `completionHandler:`, `execute:`, `using:`, ...).
    if last == ":":
        m = _RE_LABEL_COLON.search(prefix)
        if m:
            label = m.group(1)
            if label == "completion":
                return "completion:"
            if label == "completionHandler":
                return "completionHandler"
            if label in ("receiveValue", "receiveCompletion"):
                return "sink"
            if label.endswith(DEFERRED_SUFFIXES):
                return f"{label}:"
            if label == "execute":
                call = enclosing_call(clean, brace_pos)
                if call is not None:
                    tail = call[0].split(".")[-1]
                    if tail in ("async", "asyncAfter"):
                        return tail
            if label == "using":
                call = enclosing_call(clean, brace_pos)
                if call is not None and call[0].split(".")[-1] == "addObserver":
                    if _RE_FOR_NAME.search(clean, call[1] + 1, brace_pos):
                        return "addObserver(forName:"
            if label == "operation":
                call = enclosing_call(clean, brace_pos)
                if call is not None:
                    if call[0].endswith("Task.detached"):
                        return "Task.detached"
                    if call[0].split(".")[-1] == "Task":
                        return "Task"
        return None

    # 3. Direct trailing closure without `(...)`.
    if last.isalnum() or last == "_":
        m = _RE_TRAILING_IDENT.search(prefix)
        if m:
            ident = m.group(1)
            if ident == "detached":
                if _RE_TASK_DETACHED.search(prefix):
                    return "Task.detached"
                return None
            if ident == "Task":
                return "Task"
            if ident == "async":
                if _RE_DOT_ASYNC.search(prefix) or not _RE_FUNC_OR_GET_ASYNC.search(prefix):
                    return "async"
                return None
            if ident in _DEFERRED_DIRECT_IDENTS:
                return ident
            if ident.endswith(DEFERRED_SUFFIXES):
                return ident
        return None

    # 4. Trailing closure after `(...)`.
    if last == ")":
        paren = _before_matching_paren(clean, win_start, prefix)
        if paren is not None:
            before, args_start, args_end = paren
            m = _RE_TRAILING_IDENT.search(before)
            if m:
                ident = m.group(1)
                if ident == "detached":
                    if _RE_TASK_DETACHED.search(before):
                        return "Task.detached"
                    return None
                if ident == "Task":
                    return "Task"
                if ident == "async":
                    return "async"
                if ident in _DEFERRED_PAREN_IDENTS:
                    return ident
                if ident == "dismiss" and _RE_ANIMATED.search(clean, args_start, args_end):
                    return "dismiss(animated:)"
                if ident == "addObserver" and _RE_FOR_NAME.search(clean, args_start, args_end):
                    return "addObserver(forName:"
                if ident in ("animate", "crossfade"):
                    if _RE_UIVIEW_OR_MOTION_ANIMATE.search(before):
                        if _RE_ANIMATIONS_OR_CHANGES.search(clean, args_start, args_end):
                            return "completion:"
                if ident.endswith(DEFERRED_SUFFIXES):
                    return ident
        return None

    # 5. Positional closure argument directly inside `(...)`.
    if last in ("(", ","):
        call = enclosing_call(clean, brace_pos)
        if call is not None:
            callee, open_p = call
            tail = callee.split(".")[-1]
            if callee.endswith("Task.detached"):
                return "Task.detached"
            if tail == "Task":
                return "Task"
            if tail in _DEFERRED_POS_IDENTS:
                return tail
            if tail == "dismiss" and _RE_ANIMATED.search(clean, open_p + 1, brace_pos):
                return "dismiss(animated:)"
            if tail == "addObserver" and _RE_FOR_NAME.search(clean, open_p + 1, brace_pos):
                return "addObserver(forName:"
            if tail.endswith(DEFERRED_SUFFIXES):
                return tail

    return None


def has_closure_header(clean: str, brace_pos: int) -> bool:
    """True when `{` starts a Swift closure with an explicit `... in` header."""
    i = brace_pos + 1
    n = min(len(clean), brace_pos + 240)
    pdepth = 0
    bdepth = 0
    while i < n:
        ch = clean[i]
        if ch in "{};":
            return False
        if ch == "=" and pdepth == 0 and bdepth == 0:
            return False
        if ch == "(":
            pdepth += 1
        elif ch == ")":
            if pdepth == 0:
                return False
            pdepth -= 1
        elif ch == "[":
            bdepth += 1
        elif ch == "]":
            if bdepth == 0:
                return False
            bdepth -= 1
        elif pdepth == 0 and bdepth == 0 and (ch.isalpha() or ch == "_"):
            j = i
            while j < n and (clean[j].isalnum() or clean[j] == "_"):
                j += 1
            word = clean[i:j]
            if word == "in":
                return True
            if word in (
                "for", "if", "while", "guard", "switch", "return", "case",
                "let", "var", "do", "try", "await", "func",
            ):
                return False
            i = j
            continue
        i += 1
    return False


def deferred_context(stack: list):
    """Return the deferred/post-await reason for `stack`, or None when synchronous / user-input."""
    deferred_reason = None
    saw_await = False
    for frame in reversed(stack):
        kind = frame["kind"]
        if kind == "user_input":
            if frame["saw_await"]:
                saw_await = True
            break
        if kind == "deferred":
            if deferred_reason is None:
                deferred_reason = f"inside {frame['reason']}"
            if frame["saw_await"]:
                saw_await = True
        elif kind == "func":
            if frame["saw_await"]:
                saw_await = True
            break
        elif kind == "closure":
            if frame["saw_await"]:
                saw_await = True
    if deferred_reason is not None:
        return deferred_reason
    if saw_await:
        return "after await"
    return None


def load_allowlist(path: str = ALLOWLIST) -> set:
    allowed = set()
    if not os.path.exists(path):
        return allowed
    with open(path, encoding="utf-8") as f:
        for raw in f:
            line = raw.split("#", 1)[0].strip()
            if not line or ":" not in line:
                continue
            file_part, _, fn = line.partition(":")
            file_part = file_part.strip()
            fn = fn.strip()
            if file_part and fn:
                allowed.add((file_part, fn))
    return allowed


def scan_source(src: str, rel_repo: str = "<snippet>", rel_shell=None, allowed: set = frozenset()) -> list:
    """Scan Swift source text and return `(rel_repo, line, token, reason, fn_name)` violations."""
    clean = strip_comments_and_strings(src)
    line_starts = [0]
    for idx, ch in enumerate(clean):
        if ch == "\n":
            line_starts.append(idx + 1)

    violations = []
    stack = []
    paren_depth = 0
    pending_func = None  # (name, saw_parens)

    for m in TOKEN.finditer(clean):
        tok = m.group(0)
        pos = m.start()
        if tok == "(":
            paren_depth += 1
            if pending_func is not None and paren_depth == 1:
                pending_func = (pending_func[0], True)
        elif tok == ")":
            paren_depth = max(0, paren_depth - 1)
        elif tok == ";":
            if paren_depth == 0:
                pending_func = None
        elif tok == "func":
            if paren_depth == 0:
                nm = _RE_FUNC_NAME.match(clean, m.end())
                pending_func = (nm.group(1), False) if nm else None
        elif tok == "init":
            if paren_depth == 0:
                if (pos == 0 or clean[pos - 1] != ".") and _RE_INIT_HEADER.match(
                    clean, m.end(), min(len(clean), m.end() + LOOKBACK_WINDOW)
                ):
                    pending_func = ("init", False)
                elif pending_func is not None and pending_func[1]:
                    pending_func = None
        elif tok in ("struct", "class", "enum", "extension", "protocol", "var", "let"):
            if paren_depth == 0 and pending_func is not None and pending_func[1]:
                pending_func = None
        elif tok == "{":
            if paren_depth == 0 and pending_func is not None and pending_func[1]:
                stack.append({"kind": "func", "name": pending_func[0], "reason": None, "saw_await": False})
                pending_func = None
            else:
                ui = user_input_opener(clean, pos)
                if ui is not None:
                    stack.append({"kind": "user_input", "name": None, "reason": ui, "saw_await": False})
                else:
                    reason = deferred_opener(clean, pos)
                    if reason is not None:
                        stack.append({"kind": "deferred", "name": None, "reason": reason, "saw_await": False})
                    elif has_closure_header(clean, pos):
                        stack.append({"kind": "closure", "name": None, "reason": None, "saw_await": False})
                    else:
                        stack.append({"kind": "block", "name": None, "reason": None, "saw_await": False})
        elif tok == "}":
            if stack:
                stack.pop()
            if paren_depth == 0:
                pending_func = None
        elif tok == "await":
            if pos > 0 and clean[pos - 1] == ".":
                continue
            if _RE_COLON.match(clean, m.end()):
                continue
            for frame in reversed(stack):
                if frame["kind"] in ("func", "deferred", "user_input", "closure"):
                    frame["saw_await"] = True
                    break
        else:
            # One of the `.user` cause forms.
            tok_compact = _RE_WHITESPACE.sub(" ", tok).strip()
            if tok_compact.startswith("."):
                # Bare `.user)` without `cause:` or `PaneCause.`: only flag inside a pane mutator call.
                call = enclosing_call(clean, pos)
                if call is None or call[0].split(".")[-1] not in PANE_MUTATORS:
                    continue
                label = f"{call[0]}(... .user)"
            else:
                label = tok_compact

            reason = deferred_context(stack)
            if reason is None:
                continue

            fn_name = "<top-level>"
            for frame in reversed(stack):
                if frame["kind"] == "func" and frame["name"]:
                    fn_name = frame["name"]
                    break
            if (rel_repo, fn_name) in allowed or (rel_shell is not None and (rel_shell, fn_name) in allowed):
                continue
            line = bisect.bisect_right(line_starts, pos)
            violations.append((rel_repo, line, label, reason, fn_name))

    return violations


def scan_file(path: str, allowed: set) -> list:
    with open(path, encoding="utf-8", errors="replace") as f:
        src = f.read()
    rel_repo = os.path.relpath(path, ROOT)
    rel_shell = None
    if os.path.commonpath([path, SHELL_UI]) == SHELL_UI:
        rel_shell = os.path.relpath(path, SHELL_UI)
    return scan_source(src, rel_repo=rel_repo, rel_shell=rel_shell, allowed=allowed)


def main() -> None:
    allowed = load_allowlist()
    violations = []
    for root_dir in SCAN_DIRS:
        if not os.path.isdir(root_dir):
            continue
        for folder, _, files in os.walk(root_dir):
            for name in sorted(files):
                if not name.endswith(".swift"):
                    continue
                violations.extend(scan_file(os.path.join(folder, name), allowed))
    violations.sort()
    for rel, line, call, reason, fn in violations:
        print(
            f"{rel}:{line}: {call} {reason} (in {fn}); "
            f"capture a ticket before the wait and pass cause: .late(ticket, door:) "
            f"or allowlist in scripts/lib/pane_gate_allow.txt",
            file=sys.stderr,
        )
    sys.exit(1 if violations else 0)


if __name__ == "__main__":
    main()
