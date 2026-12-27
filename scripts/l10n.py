#!/usr/bin/env python3
"""Plain's String Catalog: keeps Localization/Localizable.xcstrings true to the code (docs/localization.md).

    scripts/l10n.py sync [--dry-run]       add the code's new keys (English), drop keys no code uses
    scripts/l10n.py lint                   problems on stderr, exit 1 (check.sh --lint runs it)
    scripts/l10n.py export [--lang es]     key, English, Spanish as TSV on stdout (help articles)
    scripts/l10n.py verify <derived-data>  the compiler's own keys (SWIFT_EMIT_LOC_STRINGS=YES build)
                                           against the catalog: exact format specifiers; exit 1 on a miss

Runs on this Mac and reads files only: it builds nothing. Keys come from Xcode's own lightweight
extractor (`xcstringstool extract`: String(localized:), LocalizedStringResource, SwiftUI) plus the
typed literals it cannot see (`: LocalizedStringResource = "…"`, a parameter declared
LocalizedStringKey). The extractor cannot type an interpolation, so `\\(n)` is matched against any
format specifier here; `verify` checks the exact ones after a build.

Lint fails on:
  (a) a user-visible literal that does not go through the catalog: prose in a label, title, menu,
      alert, toast or accessibility text (anything that reads as words), unless it is listed in
      Localization/not-shown.txt with the reason it never shows;
  (b) a catalog key without Spanish, or with Spanish still "new" or "needs_review";
  (c) a key no code uses (stale), unless it is a manual key (a push's loc-key);
  (d) Spanish whose format specifiers differ from the English;
  and on InfoPlist.xcstrings keys without Spanish or not in Info.plist.
Localization/pending.txt lists what is known and not done yet (a ratchet: it only shrinks).
"""
import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CATALOG = "Localization/Localizable.xcstrings"
INFOPLIST_CATALOG = "Plain/InfoPlist.xcstrings"
# Siri and Spotlight phrases of the App Shortcuts (Plain/Intents/PlainIntents.swift): their own catalog,
# keys with ${applicationName} and ${parameter} tokens, as App Intents reads them.
SHORTCUTS_CATALOG = "Plain/AppShortcuts.xcstrings"
# The legal pages' Spanish courtesy translations, and the English each one follows (sha256 lines).
LEGAL_DIR = "server/internal/web"
LEGAL_HASHES = "server/internal/web/legal-es.sha256"
INFOPLIST = "Plain/Info.plist"
NOT_SHOWN = "Localization/not-shown.txt"
PENDING = "Localization/pending.txt"
LANGS = ["es"]
SOURCE_DIRS = ["Packages/PlainKit/Sources", "Plain", "PlainShare", "PlainWidgets", "PlainNotifications"]
# Debug-only and test-only code, never in a Release build or never shown to a person.
EXCLUDED_DIRS = ["Packages/PlainKit/Sources/ShellUI/Proofs/"]

SPEC = r"%(?:\d+\$)?[-+ 0#']*(?:\d+|\*)?(?:\.(?:\d+|\*))?(?:hh|h|ll|l|q|z|t|j|L)?[@dDiuUxXoOfFeEgGcCsSpaA]"
SPEC_RE = re.compile(r"%%|" + SPEC)


# ---------------------------------------------------------------- Swift source reading

def swift_files():
    out = []
    for d in SOURCE_DIRS:
        for dp, dns, fns in os.walk(os.path.join(ROOT, d)):
            dns[:] = [x for x in dns if x not in (".build",)]
            for f in fns:
                if f.endswith(".swift"):
                    rel = os.path.relpath(os.path.join(dp, f), ROOT)
                    if not any(rel.startswith(x) for x in EXCLUDED_DIRS):
                        out.append(rel)
    return sorted(out)


def debug_ranges(src):
    """Character ranges compiled only in Debug: `#if DEBUG` (or `A && DEBUG`) up to its #else/#endif."""
    ranges, stack = [], []
    for m in re.finditer(r'^[ \t]*#(if|elseif|else|endif)\b(.*)$', src, re.M):
        kind, cond = m.group(1), m.group(2)
        if kind == "if":
            debug = bool(re.search(r'(?<![!\w])DEBUG\b', cond)) and "||" not in cond
            stack.append([debug, m.end()])
        elif kind in ("else", "elseif"):
            if stack:
                if stack[-1][0]:
                    ranges.append((stack[-1][1], m.start()))
                stack[-1] = [False, m.end()]
        elif kind == "endif" and stack:
            top = stack.pop()
            if top[0]:
                ranges.append((top[1], m.start()))
    return ranges


def blank(src, ranges):
    """The source with these ranges blanked to spaces, newlines kept (line numbers stay)."""
    chars = list(src)
    for a, b in ranges:
        for i in range(a, b):
            if chars[i] != "\n":
                chars[i] = " "
    return "".join(chars)


class Literal:
    __slots__ = ("start", "end", "text", "exprs", "multiline", "line")

    def __init__(self, start, end, text, exprs, multiline, line):
        self.start, self.end, self.text, self.exprs, self.multiline, self.line = start, end, text, exprs, multiline, line


def literals(src):
    """Every string literal outside comments: its text with each interpolation as `\\(…)` kept in exprs."""
    i, n, line = 0, len(src), 1
    out = []
    while i < n:
        c = src[i]
        if c == "\n":
            line += 1; i += 1; continue
        if src.startswith("//", i):
            j = src.find("\n", i); i = n if j < 0 else j; continue
        if src.startswith("/*", i):
            depth, j = 1, i + 2
            while j < n and depth:
                if src.startswith("/*", j): depth += 1; j += 2
                elif src.startswith("*/", j): depth -= 1; j += 2
                else: j += 1
            line += src.count("\n", i, j); i = j; continue
        if c in '#"':
            m = re.match(r'(#*)("""|")', src[i:i + 12])
            if m and src[i + len(m.group(1))] == '"':
                hashes, q = m.group(1), m.group(2)
                start, startline = i, line
                i += len(m.group(0))
                close = q + hashes
                buf, exprs = [], []
                while i < n:
                    if src.startswith(close, i):
                        i += len(close); break
                    ch = src[i]
                    if ch == "\\" and src.startswith(hashes, i + 1):
                        k = i + 1 + len(hashes)
                        if k < n and src[k] == "(":
                            depth, k2 = 1, k + 1
                            while k2 < n and depth:
                                if src[k2] == "(": depth += 1
                                elif src[k2] == ")": depth -= 1
                                elif src[k2] == '"':
                                    k3 = k2 + 1
                                    while k3 < n and src[k3] != '"':
                                        if src[k3] == "\\": k3 += 1
                                        k3 += 1
                                    k2 = k3
                                k2 += 1
                            exprs.append(src[k + 1:k2 - 1])
                            buf.append("\x00"); i = k2; continue
                        buf.append(src[i:k + 1]); i = k + 1; continue
                    if ch == "\n":
                        if q == '"': break
                        line += 1
                    buf.append(ch); i += 1
                out.append(Literal(start, i, "".join(buf), exprs, q == '"""', startline))
                continue
        i += 1
    return out


def unescape(s):
    """Swift escapes to their characters (\\n, \\t, \\", \\\\, \\u{…})."""
    def rep(m):
        e = m.group(1)
        if e.startswith("u{"): return chr(int(e[2:-1], 16))
        return {"n": "\n", "t": "\t", "r": "\r", "0": "\0", '"': '"', "'": "'", "\\": "\\"}.get(e, e)
    return re.sub(r'\\(u\{[0-9a-fA-F]+\}|.)', rep, s)


# ---------------------------------------------------------------- what a literal is

# The literal is a localization key: the text right before it.
LOCALIZED_BEFORE = re.compile(
    r'(?:String\(\s*localized:|AttributedString\(\s*localized:|LocalizedStringResource\(|LocalizedStringKey\(|'
    r':\s*LocalizedStringResource\??\s*=|:\s*LocalizedStringKey\??\s*=|'
    r'\bText\(|\bButton\(|\bLabel\(|\bToggle\(|\bSection\(|\.navigationTitle\(|\.alert\(|\.confirmationDialog\(|'
    r'\bPicker\(|\bMenu\(|\bLink\(|\bTextField\(|\bSecureField\(|\.accessibilityLabel\(|\.accessibilityHint\(|'
    r'\.accessibilityValue\(|\.help\(|\bLabeledContent\(|\bContentUnavailableView\(|\bProgressView\(|\bStepper\(|'
    r'\.accessibilityAction\(\s*named:|\.badge\(|\bShareLink\(|\bControlGroup\(|\bGroupBox\(|\bDisclosureGroup\(|'
    r'\.searchable\([^()]*prompt:|\.navigationSubtitle\(|\.accessibilityInputLabels\(\[)\s*$')
# A localized call whose literal comes after other words: `Text(flag ? "A" : "B")`, `String(localized: x ? "A" : "B")`.
LOCALIZED_TERNARY = re.compile(r'(?:\bText\(|String\(\s*localized:|Button\(|Label\()(?![^"]*systemImage:)[^()"]*(?<!\?)\?\s*(?:"[^"]*"\s*:\s*)?$')
# App Intents text: a LocalizedStringResource the framework takes, its interpolations ${name} tokens.
INTENT_BEFORE = re.compile(
    r'(?:\bIntentDescription\(|\bSummary\(|:\s*TypeDisplayRepresentation\s*=|@Parameter\(\s*title:|\bshortTitle:|'
    r'\bDisplayRepresentation\(\s*title:)\s*$')
INTENT_CASES = re.compile(r'caseDisplayRepresentations\b[^=]*=\s*\[[^\]]*$')
SHORTCUT_PHRASES = re.compile(r'\bphrases:\s*\[[^\]]*$')
VERBATIM_BEFORE = re.compile(r'(?:Text\(\s*verbatim:|verbatim:)\s*$')
# Code, not words for a person: the literal is a key, name, id, format, query or log.
NOT_SHOWN_BEFORE = re.compile(
    r'(?:\bcomment:|\bdefaultValue:|accessibilityIdentifier|\bidentifier:|\bid:|forKey:|forKeyPath:|systemName:|systemImage:|\bnamed:|'
    r'UserDefaults|URL\(string:|URLComponents\(string:|evaluateJavaScript\(|callAsyncJavaScript\(|NSPredicate\(format:|'
    r'Notification\.Name\(|forResource:|ofType:|withExtension:|subsystem:|category:|\bLogger\(|\blogger\.|\blog\.|InAppNoticeLog\.say\(|'
    r'os_log\(|signpost|Signpost|print\(|debugPrint\(|NSLog\(|fatalError\(|precondition\(|preconditionFailure\(|'
    r'assert\(|assertionFailure\(|\bsql:|\.execute\(|\bselector:|#selector\(|forHTTPHeaderField:|httpMethod\s*=|'
    r'setValue\(|value\(forHTTPHeaderField:|contentType:|mimeType:|\bUTType\(|\bfileExtension:|appendingPathComponent\(|'
    r'appending\(path:|appending\(component:|\bcase\s+\w+\s*=|hasPrefix\(|hasSuffix\(|\.contains\(|range\(of:|'
    r'replacingOccurrences\(of:|with:|components\(separatedBy:|\.split\(|\bsuiteName:|\bservice:|\bkSec|'
    r'DispatchQueue\(label:|\bqueue:|\btable:|\bbundle:|scriptMessageHandler|\bname:\s*$|\bkey:\s*$|'
    r'\bdomain:|\bcode:|\bpattern:|NSRegularExpression\(|Regex\(|\bformat:|dateFormat\s*=|\.font\(name:|'
    r'UIFont\(name:|\bfamily:|registerCell|reuseIdentifier|withIdentifier:|\bentitlement|\bscheme:|\bhost:|'
    r'\bpath:|\bquery|percentEncoded|\bscript:|\bsource:\s*$|\bjs\b|\bJS\b|javaScript|\bhtml|\bHTML|'
    r'\bcss|\bCSS|\[\s*$|\]\s*=\s*$|==\s*$|!=\s*$|~=\s*$|\bswitch\b[^\n]*$|^\s*case\s|addAttribute|attributeName|'
    r'NSAttributedString\.Key\(|CodingKey|ClassName|className|NSClassFromString\(|\bsel\b|Selector\()\s*\S*\s*$')

# A switch's one-line value: everything after the pattern's colon is what the case gives.
CASE_VALUE = re.compile(r'^\s*(?:case\s+(?:let\s+)?[.(][^"]*|default)\s*:\s*(?:[^"]*\?\s*(?:"[^"]*"\s*:\s*)?)?$')

def prose(text):
    """Reads as words for a person: at least one word, and a space, a capital, or sentence punctuation."""
    t = text.replace("\x00", " ").strip()
    if not re.search(r'[A-Za-z]{2}', t):
        return False
    if re.search(r'\b(SELECT|INSERT|UPDATE|DELETE FROM|CREATE|WHERE|PRAGMA|VALUES|ORDER BY|JOIN|ALTER TABLE|DROP)\b', t):
        return False
    if re.search(r'(const |let |var |function|globalThis|=>|document\.|window\.|\);|===|!==|\{|\})', t):
        return False
    if re.match(r'(https?|plain|about|data|blob|file|mailto|tel|sms|webcal|x-apple|itms)[a-z-]*:', t):
        return False
    if t.startswith(("/", "<", "(", "[", ".", "#", "@", "$", "%", "\\", "-")) and not re.match(r'@\x00?\s?\w', t):
        return False
    if re.fullmatch(r'[\w.\-/:+]+', t) and not re.match(r'[A-Z][a-z]+$', t):
        # One token: an identifier, a path, a key. A single capitalised word ("Done") is a word.
        return t.isalpha() and t[0].isupper() and t[1:].islower()
    if re.fullmatch(r'[A-Za-z0-9]*[a-z][A-Z][A-Za-z0-9]*', t):
        return False
    if re.search(r'(Mozilla/|AppleWebKit|Safari/|Mobile/|KHTML)', t):
        return False
    return bool(re.search(r'[A-Za-z]{2}', t))


def enclosing_call(src, pos):
    """The name of the call this position is an argument of, the argument label before it, and the
    argument's position (0 for the first)."""
    depth, i, commas = 0, pos - 1, 0
    label = None
    m = re.search(r'(\w+)\s*:\s*$', src[max(0, pos - 80):pos])
    if m:
        label = m.group(1)
    while i >= 0 and pos - i < 4000:
        ch = src[i]
        if ch in ")]}":
            depth += 1
        elif ch in "([{":
            if depth == 0:
                if ch != "(":
                    return None, label, commas
                m = re.search(r'([A-Za-z_][\w.]*)\s*$', src[max(0, i - 120):i])
                return (m.group(1).split(".")[-1] if m else None), label, commas
            depth -= 1
        elif ch == "," and depth == 0:
            commas += 1
        elif ch == '"' and depth == 0:
            # Skip back over a string literal so its commas don't count.
            j = i - 1
            while j >= 0 and not (src[j] == '"' and src[j - 1] != "\\"):
                j -= 1
            i = j
        i -= 1
    return None, label, commas


def localized_params():
    """Functions and initializers that take a LocalizedStringKey/LocalizedStringResource: name -> labels."""
    found = {}
    decl = re.compile(r'(?:func\s+(\w+)|(init))\s*(?:<[^>]*>)?\s*\(([^)]*)\)', re.S)
    for rel in swift_files():
        src = open(os.path.join(ROOT, rel), encoding="utf-8").read()
        type_name = None
        for m in decl.finditer(src):
            name = m.group(1)
            if m.group(2):
                tm = None
                for tm in re.finditer(r'(?:struct|class|enum|extension)\s+([A-Z]\w*)', src[:m.start()]):
                    pass
                name = tm.group(1) if tm else None
            if not name:
                continue
            for index, p in enumerate(re.split(r',(?![^<(\[]*[>)\]])', m.group(3))):
                pm = re.match(r'\s*(?:(\w+)\s+)?(\w+)\s*:\s*(?:@\w+\s+)*(LocalizedStringKey|LocalizedStringResource)\??\s*(?:=|$)', p)
                if pm:
                    outer = pm.group(1) or pm.group(2)
                    found.setdefault(name, set()).add(f"_{index}" if outer == "_" else outer)
    return found


def local_plain_func(src, name):
    """This file defines `name` itself, taking no localized text: a same-named function elsewhere does not count."""
    defs = re.findall(r'func\s+' + re.escape(name) + r'\s*(?:<[^>]*>)?\s*\(([^)]*)\)', src)
    return bool(defs) and not any(re.search(r'LocalizedString(?:Key|Resource)', d) for d in defs)


def classify(src, lit, lparams):
    """'key' (a catalog key), 'verbatim', 'code' (never shown), 'words' (shown, not localized), or None."""
    before = src[max(0, lit.start - 160):lit.start]
    line_before = before.split("\n")[-1]
    if SHORTCUT_PHRASES.search(src[max(0, lit.start - 600):lit.start]):
        return "phrase"
    if INTENT_BEFORE.search(line_before) or (re.search(r'^\s*\.\w+:\s*$', line_before)
                                             and INTENT_CASES.search(src[max(0, lit.start - 600):lit.start])):
        return "intent"
    if LOCALIZED_BEFORE.search(line_before) or LOCALIZED_TERNARY.search(line_before):
        return "key"
    if VERBATIM_BEFORE.search(line_before):
        return "verbatim"
    call, label, index = enclosing_call(src, lit.start)
    if call in lparams and not local_plain_func(src, call):
        if (label and label in lparams[call]) or (not label and f"_{index}" in lparams[call]):
            return "key"
    # `case .history: "History"` gives a value; the pattern before the colon is code.
    if not CASE_VALUE.search(line_before) and NOT_SHOWN_BEFORE.search(line_before):
        return "code"
    if lit.multiline:
        # Multi-line literals are scripts, queries and model prompts; shown text is one line.
        return "code"
    if prose(lit.text):
        return "words"
    return None


# ---------------------------------------------------------------- catalog

def load(path):
    p = os.path.join(ROOT, path)
    if not os.path.exists(p):
        return {"sourceLanguage": "en", "strings": {}, "version": "1.0"}
    return json.load(open(p, encoding="utf-8"))


def dumps(o, ind=0):
    """JSON exactly as Xcode writes a String Catalog: ' : ', two spaces, sorted keys, empty {} on two lines."""
    p = "  " * ind
    if isinstance(o, dict):
        if not o:
            return "{\n\n" + p + "}"
        return "{\n" + ",\n".join(f"{p}  {json.dumps(k, ensure_ascii=False)} : {dumps(o[k], ind + 1)}" for k in sorted(o)) + "\n" + p + "}"
    if isinstance(o, list):
        if not o:
            return "[\n\n" + p + "]"
        return "[\n" + ",\n".join(p + "  " + dumps(v, ind + 1) for v in o) + "\n" + p + "]"
    return json.dumps(o, ensure_ascii=False)


def save(path, cat):
    with open(os.path.join(ROOT, path), "w", encoding="utf-8") as f:
        f.write(dumps(cat) + "\n")


def units(loc):
    """Every (variant name, value, state) of one language's entry: plain, plural, device or substitutions."""
    out = []
    if "stringUnit" in loc:
        out.append(("", loc["stringUnit"].get("value", ""), loc["stringUnit"].get("state", "")))
    for kind, variants in loc.get("variations", {}).items():
        for name, v in variants.items():
            for sub, val, st in units(v):
                out.append((f"{kind}.{name}{'.' + sub if sub else ''}", val, st))
    for sname, s in loc.get("substitutions", {}).items():
        for sub, val, st in units(s):
            out.append((f"subst.{sname}.{sub}", val, st))
    return out


def specs(s):
    """Format specifiers in order of their argument: [(position, kind)]."""
    out, n = [], 0
    for m in SPEC_RE.finditer(s):
        t = m.group(0)
        if t == "%%":
            continue
        pm = re.match(r"%(\d+)\$", t)
        n += 1
        pos = int(pm.group(1)) if pm else n
        conv = t[-1]
        length = re.search(r"(hh|h|ll|l|q|z|t|j|L)?[@dDiuUxXoOfFeEgGcCsSpaA]$", t).group(0)
        kind = {"d": "int", "i": "int", "D": "int", "u": "uint", "U": "uint", "x": "uint", "X": "uint", "o": "uint",
                "O": "uint", "f": "float", "F": "float", "e": "float", "E": "float", "g": "float", "G": "float",
                "a": "float", "A": "float", "@": "object", "c": "char", "C": "char", "s": "cstr", "S": "cstr",
                "p": "ptr"}[conv]
        if kind in ("int", "uint") and length[:-1] in ("ll", "q", "l", "z", "t", "j"):
            kind += "64"
        out.append((pos, kind))
    return out


def key_pattern(extracted):
    """A regex for the catalog keys an extracted key (with %arg for an interpolation) stands for."""
    parts = re.split(r"(%arg|%(?:\d+\$)?arg)", extracted)
    rx = ""
    for i, part in enumerate(parts):
        rx += SPEC if i % 2 else re.escape(part)
    return re.compile(rx + r"\Z", re.S)


# ---------------------------------------------------------------- extraction

def strip_debug_copy(files, dest):
    for rel in files:
        src = open(os.path.join(ROOT, rel), encoding="utf-8").read()
        out = os.path.join(dest, rel)
        os.makedirs(os.path.dirname(out), exist_ok=True)
        with open(out, "w", encoding="utf-8") as f:
            f.write(blank(src, debug_ranges(src)))


def extract_keys(files):
    """Keys Xcode's extractor finds in the code (Debug-only code left out): {key: entry}."""
    if not shutil.which("xcrun"):
        sys.exit("l10n: needs Xcode's xcstringstool (macOS with Xcode 26 or later)")
    with tempfile.TemporaryDirectory() as tmp:
        srcdir, outdir = os.path.join(tmp, "src"), os.path.join(tmp, "out")
        os.makedirs(outdir)
        strip_debug_copy(files, srcdir)
        paths = [os.path.join(srcdir, f) for f in files]
        r = subprocess.run(["xcrun", "xcstringstool", "extract", "--modern-localizable-strings", "--SwiftUI",
                            "--output-format", "xcstrings", "-o", outdir] + paths, capture_output=True, text=True)
        if r.returncode:
            sys.exit("l10n: xcstringstool extract failed:\n" + r.stderr[-2000:])
        keys = {}
        for f in os.listdir(outdir):
            if f.endswith(".xcstrings"):
                table = f[:-len(".xcstrings")]
                for k, v in json.load(open(os.path.join(outdir, f), encoding="utf-8"))["strings"].items():
                    keys[k] = dict(v, _table=table)
        return keys


class Scan:
    """One pass over the code: extracted keys, typed literal keys, shown literals not localized."""

    def __init__(self):
        self.files = swift_files()
        self.keys = extract_keys(self.files)
        self.lparams = localized_params()
        self.words = []          # (file, line, text): shown words not going through the catalog
        self.literal_keys = {}   # key-shaped literals the extractor cannot see (typed keys): text -> exprs
        self.all_literals = set()
        self.phrases = {}        # App Shortcut phrase -> (file, line)
        for rel in self.files:
            src = open(os.path.join(ROOT, rel), encoding="utf-8").read()
            dbg = debug_ranges(src)
            for lit in literals(src):
                if any(a <= lit.start < b for a, b in dbg):
                    continue
                text = unescape(lit.text.replace("\x00", "%arg"))
                self.all_literals.add(text)
                kind = classify(src, lit, self.lparams)
                if kind == "key":
                    self.literal_keys.setdefault(text, (rel, lit.line, lit.exprs))
                elif kind == "intent":
                    self.all_literals.add(intent_text(lit))
                    self.literal_keys.setdefault(intent_text(lit), (rel, lit.line, []))
                elif kind == "phrase":
                    self.phrases.setdefault(intent_text(lit), (rel, lit.line))
                elif kind == "words":
                    self.words.append((rel, lit.line, lit.text.replace("\x00", "\\(…)")))
        for k, (rel, line, exprs) in self.literal_keys.items():
            self.keys.setdefault(k, {"_table": "Localizable", "_from": f"{rel}:{line}", "_exprs": exprs})

    def code_keys(self):
        return {k: v for k, v in self.keys.items() if v.get("_table", "Localizable") == "Localizable"}

    def exprs_for(self, key):
        v = self.literal_keys.get(key)
        return v[2] if v else []


def guess_spec(expr):
    e = expr.strip()
    if re.search(r'(?i)(count|number|total|index|\bn\b|minutes|seconds|hours|days|digits|limit|left|over|position)$', e.split(".")[-1]) \
            or re.search(r'\.count$|Int\(', e):
        return "%lld"
    if re.search(r'(?i)(percent|ratio|fraction|progress)$', e):
        return "%lf"
    return "%@"


def intent_text(lit):
    """App Intents' form of a literal: `\\(.applicationName)` and `\\(\\.$url)` become ${applicationName}, ${url}."""
    i = iter(lit.exprs)
    def token(_):
        e = next(i, "").strip()
        return "${" + re.sub(r'^\\?\.?\$?', "", e).lstrip(".$") + "}"
    return re.sub("\x00", token, unescape(lit.text))


def fill_args(text, key):
    """The extractor's `%arg` / `%1$arg` in an English value, as the key's own specifiers."""
    kinds = [m.group(0) for m in SPEC_RE.finditer(key) if m.group(0) != "%%"]
    def one(m):
        n = int(m.group(1)) if m.group(1) else None
        if n is None:
            return "%@"
        spec = kinds[n - 1] if n - 1 < len(kinds) else "%@"
        return f"%{n}$" + re.sub(r"^%(?:\d+\$)?", "", spec)
    return re.sub(r"%(?:(\d+)\$)?arg", one, text)


def respec_entry(entry, key):
    """A renamed key's values with the key's specifier types, argument by argument (same order)."""
    kinds = [re.sub(r"^%(?:\d+\$)?", "", m.group(0)) for m in SPEC_RE.finditer(key) if m.group(0) != "%%"]
    def value(v):
        n = 0
        def one(m):
            nonlocal n
            t = m.group(0)
            if t == "%%" or t.startswith("%#@") or m.string.startswith("%arg", m.start()):
                return t  # a substitution's own placeholder, not an argument
            pm = re.match(r"%(\d+)\$", t)
            n += 1
            pos = int(pm.group(1)) if pm else n
            if pos - 1 >= len(kinds):
                return t
            return (f"%{pos}$" if pm else "%") + kinds[pos - 1]
        return SPEC_RE.sub(one, v)
    def walk(o):
        if isinstance(o, dict):
            out = {k: (value(v) if k == "value" and isinstance(v, str) else walk(v)) for k, v in o.items()}
            if "argNum" in out and "formatSpecifier" in out and 0 < out["argNum"] <= len(kinds):
                out["formatSpecifier"] = kinds[out["argNum"] - 1]  # a substitution's own argument
            return out
        return o
    return walk(entry)


def concrete_key(extracted, exprs):
    i = iter(exprs)
    return re.sub(r"%arg", lambda m: guess_spec(next(i, "")), extracted)


# ---------------------------------------------------------------- exceptions

def read_list(path):
    p = os.path.join(ROOT, path)
    if not os.path.exists(p):
        return []
    rows = []
    for raw in open(p, encoding="utf-8"):
        line = raw.rstrip("\n")
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        rows.append(line.split("\t"))
    return rows


def not_shown():
    """(file, literal or *) -> reason."""
    out = {}
    for row in read_list(NOT_SHOWN):
        if len(row) < 3 or not row[2].strip():
            sys.exit(f"l10n: {NOT_SHOWN}: every line is file<TAB>literal (or *)<TAB>reason: {row}")
        out[(row[0], row[1])] = row[2]
    return out


def pending():
    """('literal', file, text) and ('key', key) entries: known, not done yet."""
    out = set()
    for row in read_list(PENDING):
        if row[0] == "literal" and len(row) >= 3:
            out.add(("literal", row[1], row[2]))
        elif row[0] == "key" and len(row) >= 2:
            out.add(("key", row[1]))
        elif row[0] == "file" and len(row) >= 2:
            out.add(("file", row[1]))
        else:
            sys.exit(f"l10n: {PENDING}: unknown line {row}")
    return out


# ---------------------------------------------------------------- commands

def match_catalog(cat_keys, code_keys):
    """code key -> catalog key it stands for (or None); catalog keys any code key uses."""
    exact = set(cat_keys)
    mapping, used = {}, set()
    by_len = sorted(cat_keys)
    for k in code_keys:
        if k in exact:
            mapping[k] = k; used.add(k); continue
        if "%arg" in k:
            # One interpolated call can stand for several keys that differ only in their
            # specifiers ("Send to \(name)" and "Send to \(count)"): every match is used.
            rx = key_pattern(k)
            hits = [c for c in by_len if rx.match(c)]
            mapping[k] = hits[0] if hits else None
            used.update(hits)
        else:
            mapping[k] = None
    return mapping, used


def cmd_sync(args):
    scan = Scan()
    cat = load(CATALOG)
    strings = cat["strings"]
    code = scan.code_keys()
    if args.stringsdata:
        # The compiler's keys have the exact format specifiers: they replace the guessed ones.
        exact = compiler_keys(args.stringsdata)
        debug = debug_only_keys()
        for k in exact:
            if k in debug:
                continue
            rx = key_pattern(re.sub(SPEC, "%arg", k))
            for g in [c for c in code if "%arg" in c and rx.match(k) and key_pattern(c).match(k)]:
                del code[g]
            code.setdefault(k, {"_table": "Localizable"})
        for c in list(strings):
            if "%" in c and c not in exact and any(key_pattern(re.sub(SPEC, "%arg", c)).match(e) for e in exact):
                # A guessed specifier the compiler contradicts: renamed, translations kept.
                right = next(e for e in exact if key_pattern(re.sub(SPEC, "%arg", c)).match(e))
                if right not in strings:
                    strings[right] = respec_entry(strings.pop(c), right)
                    print(f"renamed (the compiler's specifiers): {c!r} -> {right!r}")
    mapping, used = match_catalog(strings.keys(), code.keys())
    added, removed = [], []
    for k, v in sorted(code.items()):
        if mapping[k]:
            continue
        key = concrete_key(k, scan.exprs_for(k)) if "%arg" in k else k
        entry = {}
        en = v.get("localizations", {}).get("en")
        if en:
            # The source language is final as the code writes it: "translated", so it always compiles.
            en = json.loads(fill_args(json.dumps(en), key).replace('"state": "new"', '"state": "translated"'))
            entry["localizations"] = {"en": en}
        if v.get("comment"):
            entry["comment"] = v["comment"]
        strings[key] = entry
        added.append((key, "%arg" in k))
    used |= {key for key, _ in added}
    for k in list(strings):
        e = strings[k]
        if k in used or e.get("extractionState") == "manual" or k in scan.literal_keys:
            continue
        removed.append(k)
        del strings[k]
    for key, guessed in added:
        print(f"added: {key!r}" + ("  (format specifiers guessed from the code: `scripts/l10n.py verify` checks them after a build)" if guessed else ""))
    for k in removed:
        print(f"removed (no code uses it): {k!r}")
    shortcuts = load(SHORTCUTS_CATALOG)
    for k in sorted(set(scan.phrases) - set(shortcuts["strings"])):
        shortcuts["strings"][k] = {}
        print(f"added phrase: {k!r} ({SHORTCUTS_CATALOG})")
    if not args.dry_run:
        save(CATALOG, cat)
        if scan.phrases:
            save(SHORTCUTS_CATALOG, shortcuts)
    print(f"l10n sync: {len(added)} added, {len(removed)} removed, {len(strings)} keys" + (" (dry run)" if args.dry_run else ""))
    if added:
        print("Give each new key its Spanish in Localization/Localizable.xcstrings (docs/localization.md).")


def wordless(key):
    """Only specifiers, spaces and signs ("%@ · %@"): nothing to translate."""
    return not re.search(r"[^\W\d_]", SPEC_RE.sub("", key))


def flat_units(loc):
    """units(), with each substitution's `%#@name@` and `%arg` written as the argument it stands for."""
    subs = loc.get("substitutions", {})
    spec_of = lambda sb: f"%{sb.get('argNum', 1)}${sb.get('formatSpecifier', '@')}"
    def resolve(val, own=None):
        for name, sb in subs.items():
            val = val.replace(f"%#@{name}@", spec_of(sb))
        return val.replace("%arg", spec_of(own)) if own else val
    out = []
    for name, val, st in units(loc):
        own = subs.get(name.split(".")[1]) if name.startswith("subst.") else None
        out.append((name, resolve(val, own), st))
    return out


def plural_shape_problems(key, en, loc, lang):
    """A plural in the English is a plural in the translation, with the forms the language needs
    (Spanish: one and other), and the same substitutions with the same arguments."""
    out = []
    need = {"es": {"one", "other"}}.get(lang, {"other"})
    def forms(where, variations):
        missing = need - set(variations.get("plural", {}))
        if missing:
            out.append(f"(d) plural forms missing: {key!r} ({lang}{', ' + where if where else ''}): {', '.join(sorted(missing))}")
    if "plural" in en.get("variations", {}):
        if "plural" not in loc.get("variations", {}):
            out.append(f"(d) the English is a plural, the {lang} is not: {key!r}")
        else:
            forms("", loc["variations"])
    en_subs, subs = en.get("substitutions", {}), loc.get("substitutions", {})
    for name, sb in en_subs.items():
        mine = subs.get(name)
        if mine is None:
            if "plural" in sb.get("variations", {}):
                # A count the English pluralizes is counted in the translation too: written as a
                # plain argument it would read "1 fotos" (Codex round 2).
                out.append(f"(d) the English counts {name!r} with a plural, the {lang} does not: {key!r}")
                continue
            if f"%#@{name}@" not in json.dumps(loc, ensure_ascii=False):
                continue  # the translation says it another way, checked by its specifiers
            out.append(f"(d) substitution {name!r} missing: {key!r} ({lang})")
            continue
        if (mine.get("argNum", 1), mine.get("formatSpecifier", "@")) != (sb.get("argNum", 1), sb.get("formatSpecifier", "@")):
            out.append(f"(d) substitution {name!r} takes another argument: {key!r} ({lang})")
        if "plural" in sb.get("variations", {}):
            forms(f"substitution {name}", mine.get("variations", {}))
        # Defined but never used in the text, its count would show unpluralized or not at all.
        if f"%#@{name}@" not in json.dumps({k: v for k, v in loc.items() if k != "substitutions"}, ensure_ascii=False):
            out.append(f"(d) the {lang} text never uses its substitution {name!r}: {key!r}")
    for name in subs:
        if name not in en_subs:
            out.append(f"(d) substitution {name!r} has no English: {key!r} ({lang})")
    return out


def check_translation(key, entry, problems, pend):
    if entry.get("shouldTranslate") is False:
        return
    if wordless(key) and "es" not in entry.get("localizations", {}):
        return
    locs = entry.get("localizations", {})
    en_units = flat_units(locs["en"]) if "en" in locs else [("", key, "")]
    # (d) the English variants take the key's arguments: the compiler passes those types, and a
    # plural needs a number (a "%@" plural fails the build).
    key_specs = set(specs(key))
    # An explicit key ("group.added.withYou") names its text: its arguments are its English's
    # (the compiler passes the defaultValue's; `verify` checks them after a build).
    explicit = re.fullmatch(r"[A-Za-z][\w-]*(\.[\w-]+)+", key) is not None
    for name, val, _ in en_units:
        if not explicit and not set(specs(val)) <= key_specs:
            problems.append(f"(d) English specifiers differ from the key's: {key!r}{' [' + name + ']' if name else ''}: key {sorted(key_specs)}, English {sorted(set(specs(val)))}")
    for lang, loc in locs.items():
        if "plural" in loc.get("variations", {}) and not any(k in ("int", "int64", "uint", "uint64") for _, k in specs(key)):
            problems.append(f"(d) a plural needs a number in its key: {key!r} ({lang})")
    for lang in LANGS:
        if ("key", key) in pend:
            continue
        loc = locs.get(lang)
        if not loc:
            problems.append(f"(b) no Spanish: {key!r}")
            continue
        us = flat_units(loc)
        if not us:
            problems.append(f"(b) no Spanish: {key!r}")
            continue
        for name, val, state in us:
            if state not in ("translated",):
                problems.append(f"(b) Spanish is {state or 'empty'!s} for {key!r}{' [' + name + ']' if name else ''}")
            if not val.strip():
                problems.append(f"(b) empty Spanish for {key!r}{' [' + name + ']' if name else ''}")
        # (d) every variant's specifiers are the English's, checked one variant at a time. A
        # plural's `one` (or `zero`, `two`) may leave its number out, never another argument; a
        # substitution's variant holds its own argument (%arg) and nothing the English lacks.
        want = sorted(set(s for _, v, _ in en_units for s in specs(v)))
        want_set = set(want)
        numbers = {sp for sp in want_set if sp[1].startswith(("int", "uint"))}
        plural_one = lambda n: re.search(r"plural\.(one|zero|two)(\.|$)", n)
        problems.extend(plural_shape_problems(key, locs.get("en", {}), loc, lang))
        got_all = set()
        for name, val, _ in us:
            got = set(specs(val))
            got_all |= got
            where = f"{key!r}{' [' + name + ']' if name else ''}"
            if name.startswith("subst."):
                sb = loc.get("substitutions", {}).get(name.split(".")[1], {})
                own = set(specs(f"%{sb.get('argNum', 1)}${sb.get('formatSpecifier', '@')}"))
                if not got <= want_set or (not own <= got and not plural_one(name)):
                    problems.append(f"(d) format specifiers differ: {where}: English {want}, Spanish {sorted(got)}")
            elif re.search(r"(^|\.)plural\.", name):
                missing = want_set - got
                if not got <= want_set or (missing and not (plural_one(name) and missing <= numbers)):
                    problems.append(f"(d) format specifiers differ: {where}: English {want}, Spanish {sorted(got)}")
            elif got != want_set:
                problems.append(f"(d) format specifiers differ: {where}: English {want}, Spanish {sorted(got)}")
        # A styled part is marked *…* (docs/localization.md): the Spanish marks it too.
        en_stars = max((v.count("*") for _, v, _ in en_units), default=0)
        for name, val, _ in us:
            if val.count("*") != en_stars:
                problems.append(f"(d) the styled part's *…* marks differ: {key!r}{' [' + name + ']' if name else ''}")
        if want and sorted(got_all) != want and not any("substitutions" in n for n, _, _ in us):
            problems.append(f"(d) Spanish never uses every English specifier: {key!r}: English {want}, Spanish {sorted(got_all)}")


def legal_problems():
    import hashlib
    out = []
    recorded = {}
    # No Spanish page and no hash file: there is nothing to check (they land with the owner's
    # approval). A page without the hash file is one nobody approved.
    pages = [n for n in ("privacy.es.md", "terms.es.md") if os.path.exists(os.path.join(ROOT, LEGAL_DIR, n))]
    if not os.path.exists(os.path.join(ROOT, LEGAL_HASHES)):
        if pages:
            out.append(f"(c) {LEGAL_DIR}/{', '.join(pages)}: {LEGAL_HASHES} with the approved sha256 is missing")
        return out
    for row in read_list(LEGAL_HASHES):
        parts = row[0].split()
        if len(parts) == 2:
            recorded[parts[1]] = parts[0]
    for name in ("privacy.md", "terms.md"):
        es = name.replace(".md", ".es.md")
        if not os.path.exists(os.path.join(ROOT, LEGAL_DIR, es)):
            out.append(f"(b) {LEGAL_DIR}/{es}: no Spanish page")
            continue
        now = hashlib.sha256(open(os.path.join(ROOT, LEGAL_DIR, name), "rb").read()).hexdigest()
        if recorded.get(name) != now:
            out.append(f"(c) {LEGAL_DIR}/{name} changed: bring {es} up to date, then record the English's "
                       f"sha256 in {LEGAL_HASHES} (shasum -a 256 {name})")
        # The Spanish wording is the owner's approved text: a change is a new approval.
        es_now = hashlib.sha256(open(os.path.join(ROOT, LEGAL_DIR, es), "rb").read()).hexdigest()
        if recorded.get(es) != es_now:
            out.append(f"(c) {LEGAL_DIR}/{es} differs from the Spanish the owner approved: show him the "
                       f"changed sentences, then record its sha256 and the approval date in {LEGAL_HASHES}")
    return out


def cmd_lint(args):
    problems = []
    scan = Scan()
    cat = load(CATALOG)
    strings = cat["strings"]
    pend = pending()
    ns = not_shown()
    # (a) words a person sees that skip the catalog.
    used_ns = set()
    for rel, line, text in scan.words:
        raw = text
        if (rel, "*") in ns:
            used_ns.add((rel, "*")); continue
        if (rel, raw) in ns:
            used_ns.add((rel, raw)); continue
        if ("literal", rel, raw) in pend or ("file", rel) in pend:
            continue
        problems.append(f"(a) {rel}:{line}: shown text not in the catalog: \"{raw}\" "
                        f"(String(localized:) or a SwiftUI literal; or list it in {NOT_SHOWN} with why it never shows)")
    for k in ns:
        if k not in used_ns:
            problems.append(f"(a) {NOT_SHOWN}: no such literal any more, remove the line: {k[0]}\t{k[1]}")
    # Code keys missing from the catalog.
    code = scan.code_keys()
    mapping, used = match_catalog(strings.keys(), code.keys())
    for k, hit in sorted(mapping.items()):
        if not hit and ("key", k) not in pend:
            where = code[k].get("_from", "")
            problems.append(f"(a) key not in the catalog: {k!r}{' (' + where + ')' if where else ''}: run scripts/l10n.py sync")
    # (c) stale keys.
    for k, e in sorted(strings.items()):
        if k in used or e.get("extractionState") == "manual" or k in scan.literal_keys:
            continue
        problems.append(f"(c) no code uses this key: {k!r} (scripts/l10n.py sync removes it)")
    for k, e in sorted(strings.items()):
        if e.get("extractionState") == "manual" and not e.get("comment"):
            problems.append(f"(c) a manual key needs a comment saying who uses it: {k!r}")
        check_translation(k, e, problems, pend)
    # InfoPlist.xcstrings: the prompts iOS shows for Plain.
    info = load(INFOPLIST_CATALOG)["strings"]
    plist = json.loads(subprocess.run(["plutil", "-convert", "json", "-o", "-", os.path.join(ROOT, INFOPLIST)],
                                      capture_output=True, text=True).stdout or "{}")
    for k, v in plist.items():
        if isinstance(v, str) and k.endswith("UsageDescription") and k not in info:
            problems.append(f"(b) {INFOPLIST_CATALOG}: no entry for {k}")
    for k, e in info.items():
        if k not in plist:
            problems.append(f"(c) {INFOPLIST_CATALOG}: {k} is not in {INFOPLIST}")
        # Without its English here the compiler writes the key itself into en.lproj, and iOS shows it.
        elif [val for _, val, _ in units(e.get("localizations", {}).get("en", {}))] != [plist[k]]:
            problems.append(f"(b) {INFOPLIST_CATALOG}: {k}'s English is not {INFOPLIST}'s sentence")
        check_translation(k, e, problems, set())
    # AppShortcuts.xcstrings: the Siri and Spotlight phrases.
    phrases = load(SHORTCUTS_CATALOG)["strings"]
    for k, (rel, line) in sorted(scan.phrases.items()):
        if k not in phrases:
            problems.append(f"(a) {rel}:{line}: App Shortcut phrase not in {SHORTCUTS_CATALOG}: {k!r}: run scripts/l10n.py sync")
    for k, e in sorted(phrases.items()):
        if k not in scan.phrases:
            problems.append(f"(c) {SHORTCUTS_CATALOG}: no code uses this phrase: {k!r}")
            continue
        check_translation(k, e, problems, pend)
        tokens = sorted(re.findall(r"\$\{\w+\}", k))
        for lang in LANGS:
            for name, val, _ in units(e.get("localizations", {}).get(lang, {})):
                if sorted(re.findall(r"\$\{\w+\}", val)) != tokens:
                    problems.append(f"(d) {SHORTCUTS_CATALOG}: the phrase's tokens differ: {k!r}: {val!r}")
    # The legal pages: each Spanish translation follows the English it was made from.
    problems += legal_problems()
    # The pending list only names what is still there.
    for p in sorted(pend):
        if p[0] == "key" and p[1] in strings and all(st == "translated" for lang in LANGS for _, _, st in units(strings[p[1]].get("localizations", {}).get(lang, {})) or [("", "", "")]) and strings[p[1]].get("localizations", {}).get("es"):
            problems.append(f"{PENDING}: done, remove the line: key\t{p[1]}")
        if p[0] == "literal" and not any(r == p[1] and t == p[2] for r, _, t in scan.words):
            problems.append(f"{PENDING}: done, remove the line: literal\t{p[1]}\t{p[2]}")
        if p[0] == "file" and not any(r == p[1] for r, _, _ in scan.words):
            problems.append(f"{PENDING}: done, remove the line: file\t{p[1]}")
    if problems:
        for p in problems:
            print(p, file=sys.stderr)
        print(f"l10n lint: {len(problems)} problems (docs/localization.md)", file=sys.stderr)
        return 1
    print(f"l10n lint: ok ({len(strings)} keys, {len(pend)} pending)")
    return 0


def cmd_export(args):
    cat = load(CATALOG)
    print("key\ten\t" + args.lang)
    for k, e in sorted(cat["strings"].items()):
        locs = e.get("localizations", {})
        en = " | ".join(f"{n}={v}" if n else v for n, v, _ in units(locs["en"])) if "en" in locs else k
        tr = " | ".join(f"{n}={v}" if n else v for n, v, _ in units(locs.get(args.lang, {})))
        clean = lambda s: s.replace("\t", " ").replace("\n", "\\n")
        print(f"{clean(k)}\t{clean(en)}\t{clean(tr)}")


def cmd_apply(args):
    """Translations from a JSON file into the catalog: {key: {"es": "…"} or {"es": {"one": "…", "other": "…"}},
    and optionally "en": {"one": "…", "other": "…"} for a plural key's English}. A value already in the
    catalog's shape ({"stringUnit": …, "substitutions": …}) is written as is."""
    cat = load(CATALOG)
    strings = cat["strings"]
    data = json.load(open(args.file, encoding="utf-8"))
    done, missing = 0, []
    for key, langs in data.items():
        if key not in strings:
            missing.append(key)
            continue
        entry = strings[key]
        locs = entry.setdefault("localizations", {})
        for lang, value in langs.items():
            if lang == "comment":
                entry["comment"] = value
                continue
            if isinstance(value, dict) and ({"stringUnit", "variations", "substitutions"} & value.keys()):
                # Already in the catalog's own shape: a key with two plural numbers (substitutions).
                locs[lang] = value
            elif isinstance(value, dict):
                locs[lang] = {"variations": {"plural": {n: {"stringUnit": {"state": "translated", "value": v}}
                                                         for n, v in value.items()}}}
            else:
                locs[lang] = {"stringUnit": {"state": "translated", "value": value}}
        done += 1
    save(CATALOG, cat)
    for k in missing:
        print(f"not in the catalog (run sync first, or the key differs): {k!r}", file=sys.stderr)
    print(f"l10n apply: {done} keys written, {len(missing)} not found")
    return 1 if missing else 0


def compiler_keys(path):
    """Keys from .stringsdata files (a folder, or a .tgz of them): {key: file}."""
    import tarfile
    out = {}
    def read(name, raw):
        try:
            d = json.loads(raw)
        except (ValueError, UnicodeDecodeError):
            return
        for table, entries in d.get("tables", {}).items():
            if table != "Localizable":
                continue
            for entry in entries:
                k = entry.get("key")
                if k is not None:
                    out.setdefault(k, name)
    if os.path.isfile(path):
        with tarfile.open(path) as t:
            for m in t.getmembers():
                if m.isfile() and m.name.endswith(".stringsdata"):
                    read(m.name, t.extractfile(m).read())
    else:
        for dp, _, fns in os.walk(path):
            for f in fns:
                if f.endswith(".stringsdata"):
                    read(os.path.join(dp, f), open(os.path.join(dp, f), "rb").read())
    return out


def cmd_verify(args):
    """The compiler's keys (.stringsdata from a SWIFT_EMIT_LOC_STRINGS=YES build) against the catalog."""
    keys = compiler_keys(args.derived_data)
    if not keys:
        print(f"l10n verify: no .stringsdata keys under {args.derived_data} (build with SWIFT_EMIT_LOC_STRINGS=YES)", file=sys.stderr)
        return 1
    strings = load(CATALOG)["strings"]
    debug = debug_only_keys()
    missing = []
    for k, f in sorted(keys.items()):
        if k in strings or k in debug:
            continue
        rel = f.split("/Objects-normal/")[-1] if "/Objects-normal/" in f else os.path.basename(f)
        near = [c for c in strings if re.sub(SPEC, "%", c) == re.sub(SPEC, "%", k)]
        missing.append(f"key the compiler extracts is not in the catalog: {k!r} ({rel})"
                       + (f"; the catalog has {near[0]!r}: fix the format specifier there" if near else ""))
    for m in missing:
        print(m, file=sys.stderr)
    print(f"l10n verify: {len(keys)} keys from the compiler, {len(missing)} not in the catalog",
          file=sys.stderr if missing else sys.stdout)
    return 1 if missing else 0


def debug_only_keys():
    """Keys that appear only in Debug-only code: the compiler sees them, Release never shows them."""
    files = swift_files()
    with tempfile.TemporaryDirectory() as tmp:
        srcdir, outdir = os.path.join(tmp, "src"), os.path.join(tmp, "out")
        os.makedirs(outdir)
        for rel in files:
            src = open(os.path.join(ROOT, rel), encoding="utf-8").read()
            rs = debug_ranges(src)
            if not rs:
                continue
            keep = []
            last = 0
            for a, b in rs:
                keep.append((last, a)); last = b
            keep.append((last, len(src)))
            out = os.path.join(srcdir, rel)
            os.makedirs(os.path.dirname(out), exist_ok=True)
            open(out, "w", encoding="utf-8").write(blank(src, keep))
        paths = [os.path.join(dp, f) for dp, _, fns in os.walk(srcdir) for f in fns]
        if not paths:
            return set()
        subprocess.run(["xcrun", "xcstringstool", "extract", "--modern-localizable-strings", "--SwiftUI",
                        "--output-format", "xcstrings", "-o", outdir] + paths, capture_output=True, text=True)
        keys = set()
        for f in os.listdir(outdir):
            if f.endswith(".xcstrings"):
                keys |= set(json.load(open(os.path.join(outdir, f), encoding="utf-8"))["strings"])
        # Debug keys may hold %arg; the compiler's have real specifiers.
        rx = [key_pattern(k) for k in keys]
        class AnyDebug(set):
            def __contains__(self, k):
                return any(r.match(k) for r in rx)
        return AnyDebug()


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("sync"); s.add_argument("--dry-run", action="store_true")
    s.add_argument("--stringsdata", help="a folder or .tgz of .stringsdata from a SWIFT_EMIT_LOC_STRINGS=YES build")
    a = sub.add_parser("apply"); a.add_argument("file")
    sub.add_parser("lint")
    e = sub.add_parser("export"); e.add_argument("--lang", default="es")
    v = sub.add_parser("verify"); v.add_argument("derived_data")
    w = sub.add_parser("words", help="list shown literals not in the catalog (for the extraction work)")
    w.add_argument("paths", nargs="*")
    args = ap.parse_args()
    os.chdir(ROOT)
    if args.cmd == "sync":
        return cmd_sync(args)
    if args.cmd == "lint":
        return cmd_lint(args)
    if args.cmd == "export":
        return cmd_export(args)
    if args.cmd == "verify":
        return cmd_verify(args)
    if args.cmd == "apply":
        return cmd_apply(args)
    if args.cmd == "words":
        scan = Scan()
        ns = not_shown()
        for rel, line, text in scan.words:
            if args.paths and not any(rel.startswith(p) for p in args.paths):
                continue
            if (rel, "*") in ns or (rel, text) in ns:
                continue
            print(f"{rel}:{line}\t{text}")
        return 0


if __name__ == "__main__":
    sys.exit(main() or 0)
