#!/usr/bin/env python3
"""Audit that deferred code in ShellUI only changes side-pane state through gated setters.

    pane_gate_lint.py    exit 1 when an ungated side-pane setter sits in a deferred context

Scans Packages/PlainKit/Sources/ShellUI/**/*.swift for calls of the ungated pane setters:
  - sidePaneUI.set(         without ifCurrent:
  - setSidePane(open:       without ifCurrent:
  - setMessagesOpen(        without ifCurrent:
  - givePageItsRoom(for:    without ifCurrent:

that sit inside a closure body opened by:
  - `Task {` / `Task { [` / `Task(...) {` / `Task.detached {`
  - `afterSheetsClose {`
  - `DispatchQueue.main.async` / `DispatchQueue.main.asyncAfter`
  - `setCompletionBlock {`
  - `completion:` trailing closures of animations (and trailing completion after `changes:`/`animations:`)
or after an `await` in the same function/closure.

Allowlist: scripts/lib/pane_gate_allow.txt (`<file>:<function> # reason`, one per line).
`<file>` may be relative to the repo root or to Packages/PlainKit/Sources/ShellUI.

Limits:
  - Deterministic brace/paren counting over comment- and string-stripped Swift source, not a full
    Swift parser.
  - Does not trace indirect calls into separate synchronous helper functions called from a
    deferred closure.
  - Strips string literal contents (including string interpolations) before scanning.
  - Scans `#if DEBUG` code the same as release code unless allowlisted.
"""
import bisect
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
SHELL_UI = os.path.join(ROOT, "Packages", "PlainKit", "Sources", "ShellUI")
ALLOWLIST = os.path.join(ROOT, "scripts", "lib", "pane_gate_allow.txt")

TOKEN = re.compile(
    r"\b(?:func|await|init|struct|class|enum|extension|protocol|var|let"
    r"|sidePaneUI|setSidePane|setMessagesOpen|givePageItsRoom)\b|[{}();]"
)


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
            # Regular escape sequence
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


def find_matching_open_paren(text: str, close_pos: int) -> int:
    depth = 0
    i = close_pos
    while i >= 0:
        ch = text[i]
        if ch == ")":
            depth += 1
        elif ch == "(":
            depth -= 1
            if depth == 0:
                return i
        i -= 1
    return -1


def find_matching_close_paren(text: str, open_pos: int) -> int:
    depth = 0
    i = open_pos
    n = len(text)
    while i < n:
        ch = text[i]
        if ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
            if depth == 0:
                return i
        i += 1
    return -1


def has_top_level_arg(args: str, label: str) -> bool:
    depth = 0
    i = 0
    n = len(args)
    while i < n:
        ch = args[i]
        if ch in "([{":
            depth += 1
        elif ch in ")]}":
            depth = max(0, depth - 1)
        elif depth == 0 and args.startswith(label, i):
            before_ok = i == 0 or not (args[i - 1].isalnum() or args[i - 1] == "_")
            if before_ok and re.match(r"\s*:", args[i + len(label):]):
                return True
        i += 1
    return False


def deferred_opener(clean: str, brace_pos: int):
    """Return the deferred-closure reason if `{` at `brace_pos` opens a tracked deferred closure."""
    prefix = clean[:brace_pos].rstrip()
    if not prefix:
        return None
    if re.search(r"\bcompletion\s*:$", prefix):
        return "completion:"
    if re.search(r"\bTask(?:\.detached)?$", prefix):
        return "Task"
    if re.search(r"\bafterSheetsClose$", prefix):
        return "afterSheetsClose"
    if re.search(r"\bDispatchQueue\.main\.async(?:After)?$", prefix):
        return "DispatchQueue.main.async"
    if re.search(r"\bsetCompletionBlock$", prefix):
        return "setCompletionBlock"
    if re.search(r"\bexecute\s*:$", prefix):
        depth = 0
        j = len(prefix) - 1
        while j >= 0:
            if prefix[j] == ")":
                depth += 1
            elif prefix[j] == "(":
                if depth == 0:
                    before = prefix[:j].rstrip()
                    if re.search(r"\bDispatchQueue\.main\.async(?:After)?$", before):
                        return "DispatchQueue.main.async"
                    break
                depth -= 1
            j -= 1
    if prefix.endswith(")"):
        open_p = find_matching_open_paren(prefix, len(prefix) - 1)
        if open_p >= 0:
            before = prefix[:open_p].rstrip()
            if re.search(r"\bTask(?:\.detached)?$", before):
                return "Task"
            if re.search(r"\bafterSheetsClose$", before):
                return "afterSheetsClose"
            if re.search(r"\bDispatchQueue\.main\.async(?:After)?$", before):
                return "DispatchQueue.main.async"
            if re.search(r"\bsetCompletionBlock$", before):
                return "setCompletionBlock"
            if re.search(r"\b(?:UIView|Motion)\.(?:animate|crossfade)$", before):
                if re.search(r"\b(?:animations|changes)\s*:", prefix[open_p + 1:-1]):
                    return "completion:"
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


def load_allowlist() -> set:
    allowed = set()
    if not os.path.exists(ALLOWLIST):
        return allowed
    with open(ALLOWLIST, encoding="utf-8") as f:
        for raw in f:
            line = raw.split("#", 1)[0].strip()
            if not line or ":" not in line:
                continue
            path, _, fn = line.partition(":")
            path = path.strip()
            fn = fn.strip()
            if path and fn:
                allowed.add((path, fn))
    return allowed


def match_pane_call(clean: str, tok: str, start: int, end: int):
    """If the token starts one of the four audited pane-setter calls, return `(label, open_paren)`."""
    if tok == "sidePaneUI":
        m = re.match(r"\s*\.\s*set\s*\(", clean[end:])
        if m:
            return ("sidePaneUI.set(", end + m.end() - 1)
        return None
    # Skip `func setSidePane(...)` / `func setMessagesOpen(...)` / `func givePageItsRoom(...)`
    if re.search(r"\bfunc\s+$", clean[max(0, start - 20):start]):
        return None
    if tok == "setSidePane":
        m = re.match(r"\s*\(\s*open\s*:", clean[end:])
        if m:
            return ("setSidePane(open:", clean.find("(", end))
        return None
    if tok == "setMessagesOpen":
        m = re.match(r"\s*\(", clean[end:])
        if m:
            return ("setMessagesOpen(", end + m.end() - 1)
        return None
    if tok == "givePageItsRoom":
        m = re.match(r"\s*\(\s*for\s*:", clean[end:])
        if m:
            return ("givePageItsRoom(for:", clean.find("(", end))
        return None
    return None


def scan_file(path: str, allowed: set) -> list:
    with open(path, encoding="utf-8", errors="replace") as f:
        src = f.read()
    clean = strip_comments_and_strings(src)
    line_starts = [0]
    for idx, ch in enumerate(clean):
        if ch == "\n":
            line_starts.append(idx + 1)

    rel_repo = os.path.relpath(path, ROOT)
    rel_shell = os.path.relpath(path, SHELL_UI)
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
                nm = re.match(r"\s+([A-Za-z_][A-Za-z0-9_]*)", clean[m.end():])
                pending_func = (nm.group(1), False) if nm else None
        elif tok in ("init", "struct", "class", "enum", "extension", "protocol", "var", "let"):
            if paren_depth == 0 and pending_func is not None and pending_func[1]:
                pending_func = None
        elif tok == "{":
            if paren_depth == 0 and pending_func is not None and pending_func[1]:
                stack.append({"kind": "func", "name": pending_func[0], "reason": None, "saw_await": False})
                pending_func = None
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
            for frame in reversed(stack):
                if frame["kind"] in ("func", "deferred", "closure"):
                    frame["saw_await"] = True
                    break
        else:
            matched = match_pane_call(clean, tok, pos, m.end())
            if matched is None:
                continue
            call_label, open_p = matched
            close_p = find_matching_close_paren(clean, open_p)
            if close_p < 0:
                continue
            if has_top_level_arg(clean[open_p + 1:close_p], "ifCurrent"):
                continue

            deferred_reason = None
            for frame in reversed(stack):
                if frame["kind"] == "deferred":
                    deferred_reason = f"inside {frame['reason']}"
                    break
            if deferred_reason is None:
                for frame in reversed(stack):
                    if frame["kind"] in ("func", "deferred", "closure"):
                        if frame["saw_await"]:
                            deferred_reason = "after await"
                        break
            if deferred_reason is None:
                continue

            fn_name = "<top-level>"
            for frame in reversed(stack):
                if frame["kind"] == "func" and frame["name"]:
                    fn_name = frame["name"]
                    break
            if (rel_repo, fn_name) in allowed or (rel_shell, fn_name) in allowed:
                continue
            line = bisect.bisect_right(line_starts, pos)
            violations.append((rel_repo, line, call_label, deferred_reason, fn_name))

    return violations


def main() -> None:
    allowed = load_allowlist()
    violations = []
    for folder, _, files in os.walk(SHELL_UI):
        for name in sorted(files):
            if not name.endswith(".swift"):
                continue
            violations.extend(scan_file(os.path.join(folder, name), allowed))
    violations.sort()
    for rel, line, call, reason, fn in violations:
        print(
            f"{rel}:{line}: ungated {call} {reason} (in {fn}); "
            f"use the ifCurrent: gated form or allowlist in scripts/lib/pane_gate_allow.txt",
            file=sys.stderr,
        )
    sys.exit(1 if violations else 0)


if __name__ == "__main__":
    main()
