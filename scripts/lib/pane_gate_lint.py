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
  - Tracks enclosing parentheses (with preceding callee chains) and significant tokens in a single
    forward pass over `clean`, so opener/callee checks run in O(1) without fixed look-back windows.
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
# before `.user)` (positive lookahead so `)` is still processed for `paren_stack`).
# Group 1 (`user`) distinguishes `.user` cause tokens from ordinary identifiers/punctuation in O(1).
TOKEN = re.compile(
    r"(?P<user>\bcause\s*:\s*(?:PaneCause\s*)?\.\s*user\b"
    r"|\bPaneCause\s*\.\s*user\b"
    r"|\.\s*user\b(?=\s*\)))"
    r"|===|!==|==|!=|<=|>="
    r"|[A-Za-z_][A-Za-z0-9_]*"
    r"|[{}()\[\];:,=?!.<>]"
    r"|[0-9]+"
    r"|[^\sA-Za-z0-9_{}()\[\];:,=?!.<>]+"
)

DEFERRED_SUFFIXES = ("Completion", "Handler", "Ended", "Finished")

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
_DECL_CLEAR_FUNC = frozenset({
    "struct", "class", "enum", "extension", "protocol", "var", "let",
})

# Precompiled regexes (never recompile or pass raw pattern strings inside per-token hot paths).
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


def _is_on_property(name: str) -> bool:
    return len(name) >= 3 and name[0] == "o" and name[1] == "n" and "A" <= name[2] <= "Z"


def _is_task_detached(callee: str) -> bool:
    return callee == "Task.detached" or callee.endswith(".Task.detached")


def _is_uiview_or_motion_animate(callee: str) -> bool:
    parts = callee.split(".")
    return (
        len(parts) >= 2
        and parts[-2] in ("UIView", "Motion")
        and parts[-1] in ("animate", "crossfade")
    )


def _enclosing_paren(paren_stack: list, brace_depth: int, bracket_depth: int):
    """Return the immediately enclosing `callee(...)` paren frame in O(1), or None."""
    if not paren_stack:
        return None
    top = paren_stack[-1]
    if (
        top["brace_depth"] == brace_depth
        and top["bracket_depth"] == bracket_depth
        and not top["saw_semicolon"]
        and top["callee"]
    ):
        return top
    return None


def user_input_opener(
    prev_tok: str,
    prev_is_ident: bool,
    prev2_tok: str,
    prev2_is_ident: bool,
    last_closed_paren,
    enclosing,
):
    """Return the user-input closure label if `{` opens an allowed user-input closure (O(1))."""
    if prev_tok == ":":
        if prev2_is_ident:
            if prev2_tok == "primaryAction":
                return "primaryAction"
            if prev2_tok == "handler" and enclosing is not None:
                tail = enclosing["tail"]
                if tail == "UIAction":
                    return "UIAction(handler:)"
                if tail == "addAction":
                    return "addAction("
        return None
    if prev_is_ident:
        if prev_tok in ("UIAction", "addAction", "primaryAction"):
            return prev_tok
        return None
    if prev_tok == ")":
        if last_closed_paren is not None:
            tail = last_closed_paren["tail"]
            if tail == "UIAction":
                return "UIAction("
            if tail == "addAction":
                return "addAction("
            if tail == "primaryAction":
                return "primaryAction"
        return None
    if prev_tok in ("(", ","):
        if enclosing is not None:
            tail = enclosing["tail"]
            if tail in ("UIAction", "addAction"):
                return f"{tail}("
    return None


def deferred_opener(
    prev_tok: str,
    prev_is_ident: bool,
    prev2_tok: str,
    prev2_is_ident: bool,
    ident_chain: str,
    last_closed_paren,
    enclosing,
    assign_on_name,
):
    """Return the deferred-closure reason if `{` opens a tracked deferred closure (O(1))."""
    # 1. `onOpen...` / `on...` property assignments (`= {`) or typed `var`/`let` declarations.
    if prev_tok == "=":
        if assign_on_name is not None:
            return f"{assign_on_name} ="
        return None

    # 2. Labeled closure parameters (`completion:`, `completionHandler:`, `execute:`, `using:`, ...).
    if prev_tok == ":":
        if prev2_is_ident:
            label = prev2_tok
            if label == "completion":
                return "completion:"
            if label == "completionHandler":
                return "completionHandler"
            if label in ("receiveValue", "receiveCompletion"):
                return "sink"
            if label.endswith(DEFERRED_SUFFIXES):
                return f"{label}:"
            if label == "execute" and enclosing is not None:
                tail = enclosing["tail"]
                if tail in ("async", "asyncAfter"):
                    return tail
            if label == "using" and enclosing is not None:
                if enclosing["tail"] == "addObserver" and enclosing["has_for_name"]:
                    return "addObserver(forName:"
            if label == "operation" and enclosing is not None:
                if _is_task_detached(enclosing["callee"]):
                    return "Task.detached"
                if enclosing["tail"] == "Task":
                    return "Task"
        return None

    # 3. Direct trailing closure without `(...)`.
    if prev_is_ident:
        ident = prev_tok
        if ident == "detached":
            if _is_task_detached(ident_chain):
                return "Task.detached"
            return None
        if ident == "Task":
            return "Task"
        if ident == "async":
            if prev2_tok == "." or prev2_tok not in (")", "get"):
                return "async"
            return None
        if ident in _DEFERRED_DIRECT_IDENTS:
            return ident
        if ident.endswith(DEFERRED_SUFFIXES):
            return ident
        return None

    # 4. Trailing closure after `(...)`.
    if prev_tok == ")":
        if last_closed_paren is not None:
            callee = last_closed_paren["callee"]
            tail = last_closed_paren["tail"]
            if tail == "detached":
                if _is_task_detached(callee):
                    return "Task.detached"
                return None
            if tail == "Task":
                return "Task"
            if tail == "async":
                return "async"
            if tail in _DEFERRED_PAREN_IDENTS:
                return tail
            if tail == "dismiss" and last_closed_paren["has_animated"]:
                return "dismiss(animated:)"
            if tail == "addObserver" and last_closed_paren["has_for_name"]:
                return "addObserver(forName:"
            if tail in ("animate", "crossfade"):
                if _is_uiview_or_motion_animate(callee) and last_closed_paren["has_animations_or_changes"]:
                    return "completion:"
            if tail.endswith(DEFERRED_SUFFIXES):
                return tail
        return None

    # 5. Positional closure argument directly inside `(...)`.
    if prev_tok in ("(", ","):
        if enclosing is not None:
            callee = enclosing["callee"]
            tail = enclosing["tail"]
            if _is_task_detached(callee):
                return "Task.detached"
            if tail == "Task":
                return "Task"
            if tail in _DEFERRED_POS_IDENTS:
                return tail
            if tail == "dismiss" and enclosing["has_animated"]:
                return "dismiss(animated:)"
            if tail == "addObserver" and enclosing["has_for_name"]:
                return "addObserver(forName:"
            if tail.endswith(DEFERRED_SUFFIXES):
                return tail

    return None


def has_closure_header(clean: str, brace_pos: int) -> bool:
    """True when `{` starts a Swift closure with an explicit `... in` header."""
    i = brace_pos + 1
    limit = len(clean)
    while i < limit and clean[i].isspace():
        i += 1
    n = min(limit, i + 240)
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
    paren_stack = []
    bracket_depth = 0
    pending_func = None  # (name, saw_parens)
    awaiting_func_name = False
    init_state = None  # None | "after_init" | "after_opt" | "in_generics" | "after_generics"
    init_angle_depth = 0

    prev_tok = ""
    prev_is_ident = False
    prev2_tok = ""
    prev2_is_ident = False
    ident_chain = ""
    expect_dot_or_ident = None  # None | "dot" | "ident"
    last_closed_paren = None

    decl_wait_on = False
    decl_on_candidate = None
    pending_typed_on = None  # (name, brace_depth, paren_depth, colon_pos)
    assign_on_name = None

    for m in TOKEN.finditer(clean):
        tok = m.group(0)
        pos = m.start()
        is_user_match = m.lastindex == 1
        cur_is_ident = (not is_user_match) and (tok[0].isalpha() or tok[0] == "_")
        paren_depth = len(paren_stack)
        brace_depth = len(stack)

        # Resolve `func <name>` before handling the token normally.
        if awaiting_func_name:
            awaiting_func_name = False
            if cur_is_ident:
                pending_func = (tok, False)
            else:
                pending_func = None

        # Resolve `init[?!][<...>](` header incrementally without any fixed char window.
        if init_state is not None:
            if paren_depth != 0:
                init_state = None
            elif init_state == "after_init":
                if tok in ("?", "!"):
                    init_state = "after_opt"
                elif tok == "<":
                    init_state = "in_generics"
                    init_angle_depth = 1
                elif tok == "(":
                    pending_func = ("init", True)
                    init_state = None
                else:
                    init_state = None
                    if pending_func is not None and pending_func[1]:
                        pending_func = None
            elif init_state == "after_opt":
                if tok == "<":
                    init_state = "in_generics"
                    init_angle_depth = 1
                elif tok == "(":
                    pending_func = ("init", True)
                    init_state = None
                else:
                    init_state = None
                    if pending_func is not None and pending_func[1]:
                        pending_func = None
            elif init_state == "in_generics":
                if tok == "<":
                    init_angle_depth += 1
                elif tok == ">":
                    init_angle_depth -= 1
                    if init_angle_depth == 0:
                        init_state = "after_generics"
                elif tok in ("{", "}", ";"):
                    init_state = None
            elif init_state == "after_generics":
                if tok == "(":
                    pending_func = ("init", True)
                    init_state = None
                else:
                    init_state = None
                    if pending_func is not None and pending_func[1]:
                        pending_func = None

        next_last_closed_paren = None
        next_assign_on_name = None

        if is_user_match:
            # One of the `.user` cause forms.
            tok_compact = _RE_WHITESPACE.sub(" ", tok).strip()
            label = None
            if tok_compact.startswith("."):
                # Bare `.user)` without `cause:` or `PaneCause.`: only flag inside a pane mutator call.
                enclosing = _enclosing_paren(paren_stack, brace_depth, bracket_depth)
                if enclosing is not None and enclosing["tail"] in PANE_MUTATORS:
                    label = f"{enclosing['callee']}(... .user)"
            else:
                label = tok_compact

            if label is not None:
                reason = deferred_context(stack)
                if reason is not None:
                    fn_name = "<top-level>"
                    for frame in reversed(stack):
                        if frame["kind"] == "func" and frame["name"]:
                            fn_name = frame["name"]
                            break
                    if (
                        (rel_repo, fn_name) not in allowed
                        and (rel_shell is None or (rel_shell, fn_name) not in allowed)
                    ):
                        line = bisect.bisect_right(line_starts, pos)
                        violations.append((rel_repo, line, label, reason, fn_name))
            decl_wait_on = False
            decl_on_candidate = None
        elif tok == "(":
            callee = ident_chain if expect_dot_or_ident == "dot" else ""
            tail = callee.rsplit(".", 1)[-1] if callee else ""
            paren_stack.append({
                "callee": callee,
                "tail": tail,
                "brace_depth": brace_depth,
                "bracket_depth": bracket_depth,
                "has_animated": False,
                "has_for_name": False,
                "has_animations_or_changes": False,
                "saw_semicolon": False,
            })
            if pending_func is not None and len(paren_stack) == 1:
                pending_func = (pending_func[0], True)
            decl_wait_on = False
            decl_on_candidate = None
        elif tok == ")":
            if paren_stack:
                next_last_closed_paren = paren_stack.pop()
            decl_wait_on = False
            decl_on_candidate = None
        elif tok == "[":
            bracket_depth += 1
            decl_wait_on = False
            decl_on_candidate = None
        elif tok == "]":
            bracket_depth = max(0, bracket_depth - 1)
            decl_wait_on = False
            decl_on_candidate = None
        elif tok == ";":
            if paren_stack:
                top = paren_stack[-1]
                if top["brace_depth"] == brace_depth and top["bracket_depth"] == bracket_depth:
                    top["saw_semicolon"] = True
            if paren_depth == 0:
                pending_func = None
            decl_wait_on = False
            decl_on_candidate = None
            pending_typed_on = None
        elif tok == ":":
            if paren_stack and prev_is_ident:
                top = paren_stack[-1]
                if top["brace_depth"] == brace_depth and top["bracket_depth"] == bracket_depth:
                    if prev_tok == "animated":
                        top["has_animated"] = True
                    elif prev_tok == "forName":
                        top["has_for_name"] = True
                    elif prev_tok in ("animations", "changes"):
                        top["has_animations_or_changes"] = True
            if decl_on_candidate is not None:
                pending_typed_on = (decl_on_candidate, brace_depth, paren_depth, pos)
                decl_on_candidate = None
            decl_wait_on = False
        elif tok == "=":
            if pos == 0 or clean[pos - 1] not in "=!<>+-*/%&|^~":
                if prev_is_ident and _is_on_property(prev_tok):
                    next_assign_on_name = prev_tok
                elif (
                    pending_typed_on is not None
                    and pending_typed_on[1] == brace_depth
                    and pending_typed_on[2] == paren_depth
                    and clean.find("\n", pending_typed_on[3], pos) == -1
                ):
                    next_assign_on_name = pending_typed_on[0]
            pending_typed_on = None
            decl_wait_on = False
            decl_on_candidate = None
        elif tok == "{":
            if paren_depth == 0 and pending_func is not None and pending_func[1]:
                stack.append({"kind": "func", "name": pending_func[0], "reason": None, "saw_await": False})
                pending_func = None
            else:
                enclosing = _enclosing_paren(paren_stack, brace_depth, bracket_depth)
                ui = user_input_opener(
                    prev_tok, prev_is_ident, prev2_tok, prev2_is_ident, last_closed_paren, enclosing
                )
                if ui is not None:
                    stack.append({"kind": "user_input", "name": None, "reason": ui, "saw_await": False})
                else:
                    reason = deferred_opener(
                        prev_tok,
                        prev_is_ident,
                        prev2_tok,
                        prev2_is_ident,
                        ident_chain,
                        last_closed_paren,
                        enclosing,
                        assign_on_name,
                    )
                    if reason is not None:
                        stack.append({"kind": "deferred", "name": None, "reason": reason, "saw_await": False})
                    elif has_closure_header(clean, pos):
                        stack.append({"kind": "closure", "name": None, "reason": None, "saw_await": False})
                    else:
                        stack.append({"kind": "block", "name": None, "reason": None, "saw_await": False})
            decl_wait_on = False
            decl_on_candidate = None
            pending_typed_on = None
        elif tok == "}":
            if stack:
                stack.pop()
            if paren_depth == 0:
                pending_func = None
            decl_wait_on = False
            decl_on_candidate = None
            pending_typed_on = None
        elif tok == "func":
            if paren_depth == 0:
                awaiting_func_name = True
                pending_func = None
                pending_typed_on = None
            decl_wait_on = False
            decl_on_candidate = None
        elif tok == "init":
            if paren_depth == 0:
                if prev_tok != ".":
                    init_state = "after_init"
                elif pending_func is not None and pending_func[1]:
                    pending_func = None
                pending_typed_on = None
            decl_wait_on = False
            decl_on_candidate = None
        elif tok in _DECL_CLEAR_FUNC:
            if paren_depth == 0 and pending_func is not None and pending_func[1]:
                pending_func = None
            if tok in ("var", "let"):
                decl_wait_on = True
                decl_on_candidate = None
                pending_typed_on = None
            else:
                decl_wait_on = False
                decl_on_candidate = None
                if paren_depth == 0:
                    pending_typed_on = None
        elif tok == "await":
            if prev_tok != "." and not _RE_COLON.match(clean, m.end()):
                for frame in reversed(stack):
                    if frame["kind"] in ("func", "deferred", "user_input", "closure"):
                        frame["saw_await"] = True
                        break
            decl_wait_on = False
            decl_on_candidate = None
        else:
            if decl_wait_on:
                decl_wait_on = False
                decl_on_candidate = tok if (cur_is_ident and _is_on_property(tok)) else None
            else:
                decl_on_candidate = None

        # Update identifier chain in O(1) for callee / `Task.detached` recognition.
        if cur_is_ident:
            if expect_dot_or_ident == "ident" and ident_chain:
                ident_chain = f"{ident_chain}.{tok}"
            else:
                ident_chain = tok
            expect_dot_or_ident = "dot"
        elif tok in ("?", "!"):
            if expect_dot_or_ident != "dot":
                ident_chain = ""
                expect_dot_or_ident = None
        elif tok == ".":
            if expect_dot_or_ident == "dot":
                expect_dot_or_ident = "ident"
            else:
                ident_chain = ""
                expect_dot_or_ident = "ident"
        else:
            ident_chain = ""
            expect_dot_or_ident = None

        prev2_tok = prev_tok
        prev2_is_ident = prev_is_ident
        prev_tok = tok
        prev_is_ident = cur_is_ident
        last_closed_paren = next_last_closed_paren
        assign_on_name = next_assign_on_name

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
