"""Source quality gates: LINT-01 (suppression ban), SIZE-01 (<=1000 lines), PURE-01."""

from __future__ import annotations

import re
import subprocess
from dataclasses import dataclass
from pathlib import Path

from .git_utils import (
    FileSnapshot,
    is_vendored_or_generated,
    list_changed_paths_since,
    load_vendored_patterns,
    read_file_snapshots,
)

MAX_HANDWRITTEN_LINES = 1000
SOURCE_EXTENSIONS = frozenset({".swift", ".py", ".sh", ".bash", ".ts", ".tsx", ".js", ".mjs"})
SIZE_EXEMPT_NAMES = frozenset({"LICENSE", "NOTICE"})
PURE_CORE_ALLOWED_IMPORTS: dict[str, frozenset[str]] = {
    "Sources/DecisionContract/": frozenset(),
    "Sources/ModelAdmission/": frozenset({"DecisionContract"}),
}

SUPPRESSION_PATTERNS: tuple[tuple[str, re.Pattern[str]], ...] = (
    ("swiftlint inline disable", re.compile("swiftlint" + r"\s*:\s*disable", re.IGNORECASE)),
    ("eslint inline disable", re.compile("eslint" + r"-disable", re.IGNORECASE)),
    ("ruff noqa suppression", re.compile("#" + r"\s*(?:ruff\s*:\s*)?noqa\b", re.IGNORECASE)),
    ("type ignore suppression", re.compile("#" + r"\s*type\s*:\s*ignore\b", re.IGNORECASE)),
    ("pyright ignore suppression", re.compile("#" + r"\s*pyright\s*:\s*ignore\b", re.IGNORECASE)),
    ("swift-format inline ignore", re.compile("swift-format" + r"-ignore", re.IGNORECASE)),
    ("ts-ignore suppression", re.compile("@ts" + r"-ignore\b", re.IGNORECASE)),
    ("shellcheck disable suppression", re.compile("shellcheck" + r"\s+disable\s*=", re.IGNORECASE)),
)

SWIFT_IMPORT_DECL_RE = re.compile(
    r"(?:^|[;{}])[ \t]*"
    r"(?:@[A-Za-z_]\w*(?:\([^)]*\))?\s+)*"
    r"(?:(?:public|package|internal|fileprivate|private)\s+)?"
    r"import\s+"
    r"(?:(?:typealias|struct|class|enum|protocol|let|var|func|actor)\s+)?"
    r"(`?[A-Za-z_]\w*`?)",
    re.MULTILINE,
)

IMPURE_API_PATTERNS: tuple[tuple[str, re.Pattern[str]], ...] = (
    ("Date()", re.compile(r"\bDate(?:\s*\(|\.init\s*\()")),
    ("Date.now", re.compile(r"\bDate\.now\b")),
    ("Foundation.Date", re.compile(r"\bFoundation\.Date\b")),
    ("CFAbsoluteTimeGetCurrent", re.compile(r"\bCFAbsoluteTimeGetCurrent\b")),
    ("CACurrentMediaTime", re.compile(r"\bCACurrentMediaTime\b")),
    ("clock_gettime", re.compile(r"\bclock_gettime\b")),
    ("ContinuousClock", re.compile(r"\bContinuousClock\b")),
    ("SuspendingClock", re.compile(r"\bSuspendingClock\b")),
    (".continuous", re.compile(r"(?<![A-Za-z0-9_])\.continuous\b")),
    (".suspending", re.compile(r"(?<![A-Za-z0-9_])\.suspending\b")),
    (".sleep", re.compile(r"\.sleep\b")),
    ("ProcessInfo", re.compile(r"\bProcessInfo\b")),
    ("systemUptime", re.compile(r"\bsystemUptime\b")),
    ("UUID()", re.compile(r"\bUUID(?:\s*\(|\.init\s*\()")),
    (".random", re.compile(r"\.random\b")),
    (".randomElement", re.compile(r"\.randomElement\b")),
    (".shuffled", re.compile(r"\.shuffled\b")),
    (".shuffle", re.compile(r"\.shuffle\b")),
    ("arc4random", re.compile(r"\barc4random\w*\b")),
    ("SystemRandomNumberGenerator", re.compile(r"\bSystemRandomNumberGenerator\b")),
    ("FileManager", re.compile(r"\bFileManager\b")),
    ("FileHandle", re.compile(r"\bFileHandle\b")),
    ("InputStream", re.compile(r"\bInputStream\b")),
    ("OutputStream", re.compile(r"\bOutputStream\b")),
    ("URLSession", re.compile(r"\bURLSession\b")),
    ("Process()", re.compile(r"\bProcess(?:\s*\(|\.init\s*\()")),
    ("CommandLine", re.compile(r"\bCommandLine\b")),
    ("contentsOf:", re.compile(r"\bcontentsOf(?:File|URL)?\s*:")),
    ("fileURLWithPath:", re.compile(r"\bfileURLWithPath\s*:")),
    ("readLine", re.compile(r"\breadLine\b")),
    ("dump", re.compile(r"\bdump\b")),
    ("print", re.compile(r"\b(?:debugPrint|print)\b")),
    ("fopen", re.compile(r"\bfopen\s*\(")),
    ("llama_*", re.compile(r"\bllama_[a-zA-Z0-9_]+\b")),
    ("MTLCreateSystemDefaultDevice", re.compile(r"\bMTLCreateSystemDefaultDevice\b")),
    ("@_silgen_name", re.compile(r"@_silgen_name\b")),
    ("@_extern", re.compile(r"@_extern\b")),
)


def _match_swift_string_open(text: str, pos: int) -> tuple[int, str, int] | None:
    """Return (consumed_len, quote_delim, raw_hashes) if a Swift string opens at pos."""
    n = len(text)
    hashes = 0
    while pos + hashes < n and text[pos + hashes] == "#":
        hashes += 1
    quote_pos = pos + hashes
    if text.startswith('"""', quote_pos):
        return hashes + 3, '"""', hashes
    if quote_pos < n and text[quote_pos] == '"':
        return hashes + 1, '"', hashes
    return None


def _match_extended_regex_open(text: str, pos: int) -> int | None:
    """Return hash count if a Swift extended regex literal (#+/) opens at pos."""
    n = len(text)
    hashes = 0
    while pos + hashes < n and text[pos + hashes] == "#":
        hashes += 1
    if hashes > 0 and pos + hashes < n and text[pos + hashes] == "/":
        return hashes
    return None


def _consume_extended_regex(text: str, pos: int, hashes: int) -> tuple[str, int, bool]:
    """Blank a Swift #+.../#+ regex literal respecting backslash escapes."""
    n = len(text)
    open_len = hashes + 1
    close_token = "/" + ("#" * hashes)
    i = pos + open_len
    interior: list[str] = []
    while i < n:
        if text[i] == "\\" and i + 1 < n:
            interior.append("\n" if text[i] == "\n" else " ")
            interior.append("\n" if text[i + 1] == "\n" else " ")
            i += 2
            continue
        if text.startswith(close_token, i):
            close_end = i + len(close_token)
            return text[pos : pos + open_len] + "".join(interior) + close_token, close_end, True
        interior.append("\n" if text[i] == "\n" else " ")
        i += 1
    return text[pos : pos + open_len] + "".join(interior), n, False


def _has_same_line_bare_regex_close(text: str, pos: int) -> bool:
    """Return True if a non-comment, non-space-preceded closing '/' exists on the same line."""
    n = len(text)
    i = pos + 1
    last_escaped = False
    while i < n and text[i] != "\n":
        ch = text[i]
        if ch == "\\" and i + 1 < n and text[i + 1] != "\n":
            i += 2
            last_escaped = True
            continue
        if ch == "/":
            nxt = text[i + 1] if i + 1 < n else ""
            if nxt in ("/", "*"):
                return False
            if not (text[i - 1] in (" ", "\t") and not last_escaped):
                return True
        last_escaped = False
        i += 1
    return False


def _consume_backtick_identifier(text: str, pos: int) -> tuple[str, int, str | None]:
    """Scan a Swift backticked identifier; fail closed on unclosed or SE-0451 raw special chars."""
    n = len(text)
    i = pos + 1
    while i < n and text[i] != "\n":
        if text[i] == "`":
            ident = text[pos + 1 : i]
            if not ident or not all(ch.isalnum() or ch == "_" for ch in ident):
                return (
                    text[pos : i + 1],
                    i + 1,
                    "raw backticked identifier with special characters is forbidden in pure core",
                )
            return text[pos : i + 1], i + 1, None
        i += 1
    return text[pos:i], i, "unclosed backticked identifier"


SWIFT_REGEX_PREFIX_KEYWORDS = frozenset(
    {
        "return",
        "throw",
        "try",
        "await",
        "unsafe",
        "in",
        "case",
        "where",
        "if",
        "while",
        "guard",
        "else",
        "do",
        "repeat",
        "yield",
        "switch",
        "is",
        "as",
    }
)
SWIFT_OPERATOR_CHARS = frozenset("+-=!%&|^~<>.*?/")
SWIFT_REGEX_OPEN_PRECEDERS = frozenset(" \t\n\r([{,;:")
SWIFT_NON_REGEX_PRECEDERS = frozenset(')]}"`')
SWIFT_NON_BARE_REGEX_NEXT = frozenset("/* \t\n\r")
SWIFT_TENTATIVE_BARE_REGEX_NEXT = frozenset(")]},;")


def _can_start_bare_regex(text: str, pos: int) -> bool:
    """Apply Swift SE-0354 left-bound rules to check if '/' at pos can open a bare regex."""
    if pos == 0:
        return True
    prev = text[pos - 1]
    if prev in SWIFT_OPERATOR_CHARS:
        op_start = pos - 1
        while op_start > 0 and text[op_start - 1] in SWIFT_OPERATOR_CHARS:
            op_start -= 1
        return op_start == 0 or text[op_start - 1] in SWIFT_REGEX_OPEN_PRECEDERS
    if prev in ("(", "[", "{", ",", ";", ":", "\n", "\r"):
        return True
    if prev not in (" ", "\t"):
        return False
    j = pos - 1
    while j >= 0 and text[j] in (" ", "\t"):
        j -= 1
    if j < 0:
        return True
    if text[j] in SWIFT_NON_REGEX_PRECEDERS:
        return False
    if text[j] in SWIFT_OPERATOR_CHARS:
        op_start = j
        while op_start > 0 and text[op_start - 1] in SWIFT_OPERATOR_CHARS:
            op_start -= 1
        if op_start == 0 or text[op_start - 1] in SWIFT_REGEX_OPEN_PRECEDERS:
            return True
        is_try_prefix = (
            text[op_start : j + 1] in ("?", "!")
            and op_start >= 3
            and text[op_start - 3 : op_start] == "try"
            and (op_start == 3 or not (text[op_start - 4].isalnum() or text[op_start - 4] == "_"))
        )
        return is_try_prefix
    if text[j].isalnum() or text[j] == "_":
        k = j
        while k >= 0 and (text[k].isalnum() or text[k] == "_"):
            k -= 1
        return text[k + 1 : j + 1] in SWIFT_REGEX_PREFIX_KEYWORDS
    return True


@dataclass
class _SwiftStringFrame:
    quote_delim: str
    raw_hashes: int
    interp_paren_depth: int = 0


def _advance_string_interior(
    text: str, i: int, string_stack: list[_SwiftStringFrame], out: list[str]
) -> tuple[int, str | None]:
    """Advance one token inside a Swift string literal, returning (next_index, error)."""
    frame = string_stack[-1]
    interp_open = "\\" + ("#" * frame.raw_hashes) + "("
    escape_prefix = "\\" + ("#" * frame.raw_hashes)
    close_token = frame.quote_delim + ("#" * frame.raw_hashes)

    if text[i] == "\n" and frame.quote_delim == '"':
        return i, "unclosed single-line string literal"
    if text.startswith(interp_open, i):
        out.append(" " * len(interp_open))
        frame.interp_paren_depth = 1
        return i + len(interp_open), None
    if text.startswith(escape_prefix, i) and i + len(escape_prefix) < len(text):
        step = len(escape_prefix) + 1
        out.extend("\n" if text[idx] == "\n" else " " for idx in range(i, i + step))
        return i + step, None
    if text.startswith(close_token, i):
        out.append(close_token)
        string_stack.pop()
        return i + len(close_token), None
    out.append("\n" if text[i] == "\n" else " ")
    return i + 1, None


def _advance_block_comment(text: str, i: int, block_depth: int, out: list[str]) -> tuple[int, int]:
    """Advance one token inside a nested Swift /* ... */ comment."""
    ch = text[i]
    nxt = text[i + 1] if i + 1 < len(text) else ""
    if ch == "/" and nxt == "*":
        out.append("  ")
        return i + 2, block_depth + 1
    if ch == "*" and nxt == "/":
        out.append("  ")
        return i + 2, block_depth - 1
    out.append("\n" if ch == "\n" else " ")
    return i + 1, block_depth


def _strip_swift_comments_and_strings(text: str) -> tuple[str, str | None]:
    """Blank Swift comments, regex literals, and non-interpolated string text; fail closed on EOF."""
    out: list[str] = []
    i = 0
    n = len(text)
    block_depth = 0
    string_stack: list[_SwiftStringFrame] = []

    while i < n:
        ch = text[i]
        nxt = text[i + 1] if i + 1 < n else ""

        if block_depth > 0:
            i, block_depth = _advance_block_comment(text, i, block_depth, out)
        elif string_stack and string_stack[-1].interp_paren_depth == 0:
            i, str_err = _advance_string_interior(text, i, string_stack, out)
            if str_err is not None:
                return "".join(out), str_err
        elif ch == "/" and nxt == "/":
            while i < n and text[i] != "\n":
                out.append(" ")
                i += 1
        elif ch == "/" and nxt == "*":
            block_depth = 1
            out.append("  ")
            i += 2
        elif (regex_hashes := _match_extended_regex_open(text, i)) is not None:
            blanked, i, closed = _consume_extended_regex(text, i, regex_hashes)
            out.append(blanked)
            if not closed:
                return "".join(out), "unclosed extended regex literal"
        elif (opened := _match_swift_string_open(text, i)) is not None:
            consumed, quote_delim, raw_hashes = opened
            out.append(text[i : i + consumed])
            string_stack.append(_SwiftStringFrame(quote_delim=quote_delim, raw_hashes=raw_hashes))
            i += consumed
        elif ch == "`":
            token, i, bt_err = _consume_backtick_identifier(text, i)
            out.append(token)
            if bt_err is not None:
                return "".join(out), bt_err
        elif (
            ch == "/"
            and i + 1 < n
            and text[i + 1] not in SWIFT_NON_BARE_REGEX_NEXT
            and _can_start_bare_regex(text, i)
            and (
                text[i + 1] not in SWIFT_TENTATIVE_BARE_REGEX_NEXT
                or _has_same_line_bare_regex_close(text, i)
            )
        ):
            return (
                "".join(out),
                "bare '/.../' regex literal is forbidden in pure core; use '#/.../#'",
            )
        elif string_stack and ch == "(":
            string_stack[-1].interp_paren_depth += 1
            out.append(ch)
            i += 1
        elif string_stack and ch == ")":
            string_stack[-1].interp_paren_depth -= 1
            out.append(" " if string_stack[-1].interp_paren_depth == 0 else ch)
            i += 1
        else:
            out.append(ch)
            i += 1

    if block_depth > 0:
        return "".join(out), "unclosed block comment"
    if string_stack:
        return "".join(out), "unclosed string literal or interpolation"
    return "".join(out), None


strip_swift_comments_and_strings = _strip_swift_comments_and_strings


SHEBANG_INTERPRETER_RE = re.compile(
    r"^#!\s*/(?:usr/)?bin/(?:env\s+)?(?:python3?|sh|bash|dash|zsh|node)\b"
)


def _is_scannable_source(rel_path: str, text: str) -> bool:
    suffix = Path(rel_path).suffix.lower()
    if suffix in SOURCE_EXTENSIONS:
        return True
    if suffix == "":
        first_line = text.splitlines()[0] if text else ""
        return bool(SHEBANG_INTERPRETER_RE.match(first_line))
    return False


def _check_suppression_lines(snapshot: FileSnapshot, text: str) -> list[str]:
    if not _is_scannable_source(snapshot.rel_path, text):
        return []
    errors: list[str] = []
    for line_no, line in enumerate(text.splitlines(), start=1):
        for label, pattern in SUPPRESSION_PATTERNS:
            if pattern.search(line):
                errors.append(
                    f"LINT-01: {snapshot.rel_path}:{line_no}: "
                    f"inline suppression directive '{label}' is forbidden"
                )
    return errors


def _check_size_limit(snapshot: FileSnapshot, text: str) -> list[str]:
    if Path(snapshot.rel_path).name in SIZE_EXEMPT_NAMES:
        return []
    line_count = len(text.splitlines())
    if line_count > MAX_HANDWRITTEN_LINES:
        message = (
            f"SIZE-01: {snapshot.rel_path}: {line_count} lines exceeds "
            f"maximum of {MAX_HANDWRITTEN_LINES} lines"
        )
        return [message]
    return []


def check_lint_and_size(
    root: Path,
    staged: bool = False,
    base: str | None = None,
) -> list[str]:
    """Run LINT-01 suppression bans and SIZE-01 line limits over tracked, diff-scoped, or staged files."""
    vendored = load_vendored_patterns(root)
    errors: list[str] = []
    for snapshot in read_file_snapshots(root, staged=staged, base=base):
        if is_vendored_or_generated(snapshot.rel_path, vendored):
            continue
        if b"\x00" in snapshot.content:
            continue
        text = snapshot.content.decode("utf-8", errors="replace")
        errors.extend(_check_suppression_lines(snapshot, text))
        errors.extend(_check_size_limit(snapshot, text))
    return errors


def _allowed_imports_for(rel_path: str) -> frozenset[str] | None:
    """Return allowed module imports for a pure-core Swift path, or None if not in pure core."""
    if not rel_path.endswith(".swift"):
        return None
    for prefix, allowed in PURE_CORE_ALLOWED_IMPORTS.items():
        if rel_path.startswith(prefix):
            return allowed
    return None


def check_swift_purity_source(rel_path: str, text: str) -> list[str]:
    """Check one Swift source string against PURE-01 import allowlist and impure stdlib/clock APIs."""
    allowed_imports = _allowed_imports_for(rel_path)
    if allowed_imports is None:
        return []

    stripped, lexer_err = _strip_swift_comments_and_strings(text)
    errors: list[str] = []
    if lexer_err is not None:
        errors.append(f"PURE-01: {rel_path}: {lexer_err} (fail-closed)")

    for match in SWIFT_IMPORT_DECL_RE.finditer(stripped):
        module_name = match.group(1).strip("`")
        if module_name not in allowed_imports:
            line_no = stripped.count("\n", 0, match.start(1)) + 1
            errors.append(
                f"PURE-01: {rel_path}:{line_no}: "
                f"forbidden impure import '{module_name}'"
            )

    for line_no, line in enumerate(stripped.splitlines(), start=1):
        for label, pattern in IMPURE_API_PATTERNS:
            if pattern.search(line):
                errors.append(
                    f"PURE-01: {rel_path}:{line_no}: "
                    f"forbidden impure call '{label}'"
                )
    return errors


def check_purity(
    root: Path,
    staged: bool = False,
    base: str | None = None,
) -> list[str]:
    """Run PURE-01 over DecisionContract and ModelAdmission Swift sources."""
    errors: list[str] = []
    for snapshot in read_file_snapshots(root, staged=staged, base=base):
        if _allowed_imports_for(snapshot.rel_path) is None:
            continue
        text = snapshot.content.decode("utf-8", errors="replace")
        errors.extend(check_swift_purity_source(snapshot.rel_path, text))
    return errors


SWIFT_INCLUDED_PREFIXES = ("Sources/", "Tests/", "bench/Sources/")
SWIFT_INCLUDED_FILES = frozenset({"Package.swift"})


def is_included_swift_path(rel_path: str) -> bool:
    """Return True when rel_path falls inside the SwiftLint/swift-format source set."""
    if not rel_path.endswith(".swift"):
        return False
    return rel_path in SWIFT_INCLUDED_FILES or rel_path.startswith(SWIFT_INCLUDED_PREFIXES)


def run_diff_swift_tool(root: Path, tool: str, base: str, head: str = "HEAD") -> int:
    """Run swift-format or swiftlint strictly on included Swift files changed since base."""
    changed = [
        rel
        for rel in list_changed_paths_since(root, base=base, head=head)
        if is_included_swift_path(rel) and (root / rel).is_file()
    ]
    if not changed:
        gate = "FMT-01" if tool == "swift-format" else "LINT-01"
        print(f"{gate}: no changed Swift files since {base}")
        return 0
    if tool == "swift-format":
        cmd = [
            "xcrun",
            "swift-format",
            "lint",
            "--strict",
            "--configuration",
            ".swift-format",
            *changed,
        ]
    elif tool == "swiftlint":
        cmd = ["swiftlint", "lint", "--strict", "--config", ".swiftlint.yml", *changed]
    else:
        raise ValueError(f"Unsupported Swift tool: {tool}")
    proc = subprocess.run(cmd, cwd=root, check=False)
    return proc.returncode
