#!/usr/bin/env python3
"""Verify inference contract, iOS Metal-free builds, core purity, envelope, and isolation."""

from __future__ import annotations

import argparse
import datetime as dt
import fnmatch
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from collections.abc import Callable
from pathlib import Path, PurePosixPath
from typing import Any, NamedTuple

MAJOR_VERSION_RE = re.compile(r"^[1-9][0-9]*$")
SCRUBBED_GIT_ENV = (
    "GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE",
    "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_PREFIX",
)
SOURCE_EXTS = frozenset({".swift", ".py", ".sh", ".bash", ".zsh", ".ts", ".tsx", ".js", ".mjs"})
BUILD_EXTS = frozenset(
    {".sh", ".bash", ".zsh", ".cmake", ".xcconfig", ".py", ".yml", ".yaml", ".json", ".pbxproj", ".plist"}
)
BUILD_NAMES = frozenset({"Makefile", "CMakeLists.txt"})
SHEBANG_RE = re.compile(r"^#!\s*/(?:usr/)?bin/(?:env\s+)?(?:python3?|sh|bash|dash|zsh|node)\b")
PURE_CORE_ALLOWED_IMPORTS: dict[str, frozenset[str]] = {
    "Sources/DecisionContract/": frozenset(),
    "Sources/ModelAdmission/": frozenset({"DecisionContract"}),
}
SWIFT_IMPORT_RE = re.compile(
    r"(?:^|[;{}])[ \t]*(?:@[A-Za-z_]\w*(?:\([^)]*\))?\s+)*"
    r"(?:(?:public|package|internal|fileprivate|private)\s+)?import\s+"
    r"(?:(?:typealias|struct|class|enum|protocol|let|var|func|actor)\s+)?(`?[A-Za-z_]\w*`?)",
    re.MULTILINE,
)
IMPURE_API_PATTERNS: tuple[tuple[str, re.Pattern[str]], ...] = tuple(
    (label, re.compile(pat))
    for label, pat in (
        ("Date()", r"\bDate(?:\s*\(|\.init\s*\()"),
        ("Date.now / Foundation.Date", r"\b(?:Date\.now|Foundation\.Date)\b"),
        ("C/Mach/Swift clocks", r"\b(?:CFAbsoluteTimeGetCurrent|CACurrentMediaTime|clock_gettime|ContinuousClock|SuspendingClock|ProcessInfo|systemUptime)\b"),
        ("clock / sleep member", r"(?<![A-Za-z0-9_])\.(?:continuous|suspending|sleep)\b"),
        ("UUID()", r"\bUUID(?:\s*\(|\.init\s*\()"),
        ("randomness API", r"(?:\.(?:random|randomElement|shuffled|shuffle)\b|\b(?:arc4random\w*|SystemRandomNumberGenerator)\b)"),
        ("IO / network / process API", r"\b(?:FileManager|FileHandle|InputStream|OutputStream|URLSession|CommandLine|readLine|dump|debugPrint|print)\b"),
        ("Process() / fopen() / file URL", r"(?:\bProcess(?:\s*\(|\.init\s*\()|\bfopen\s*\(|\b(?:contentsOf(?:File|URL)?|fileURLWithPath)\s*:)"),
        ("llama / Metal / raw FFI", r"(?:\bllama_[a-zA-Z0-9_]+\b|\bMTLCreateSystemDefaultDevice\b|@_(?:silgen_name|extern)\b)"),
    )
)
FORMAT2_NAME_TOKENS = (
    "format2", "format_2", "prompt", "readout", "option", "template", "neutraliz", "calibrat", "chat",
)
FORMAT2_CONTENT_RE = re.compile(
    r"\b(?:format_?2|option_?code|chat_?template|system_?message|neutraliz\w*|"
    r"zero_?width|calibrat\w*|noul|readout|max_?state_?tokens|basal_?prompt)\b",
    re.IGNORECASE,
)
IOS_PATH_RE = re.compile(r"(?:^|[/._-])(?:ios|iphone|ipad|iphoneos|iphonesimulator)(?:$|[/._-])", re.IGNORECASE)
IOS_STMT_RE = re.compile(
    r"(?:\biphoneos\b|\biphonesimulator\b|\bios-arm64(?:-simulator)?\b|\bios-decision\b|"
    r"CMAKE_SYSTEM_NAME\s*=\s*iOS\b|\bOS64\b|\bSIMULATORARM64\b|-mios(?:-simulator)?-version-min|"
    r"--platform(?:=|\s+)ios\b)",
    re.IGNORECASE,
)
MACOS_STMT_RE = re.compile(r"(?:\bmacos\b|\bmacosx\b|\bdarwin\b|\bmacos-arm64\b|\bmacos-decision\b)", re.IGNORECASE)
METAL_ENABLE_PATTERNS: tuple[tuple[str, re.Pattern[str]], ...] = (
    ("GGML_METAL=ON", re.compile(r"(?:-D|\b)GGML_METAL(?::[A-Z]+)?\s*=\s*(?:ON|1|TRUE|YES)\b", re.IGNORECASE)),
    (
        "GGML_METAL_EMBED_LIBRARY=ON",
        re.compile(r"(?:-D|\b)GGML_METAL_EMBED_LIBRARY(?::[A-Z]+)?\s*=\s*(?:ON|1|TRUE|YES)\b", re.IGNORECASE),
    ),
    ("ggml_metal: true", re.compile(r"\bggml_metal\s*:\s*true\b", re.IGNORECASE)),
    ("-framework Metal", re.compile(r"-framework\s+Metal(?:Kit|PerformanceShaders)?\b")),
    ("Metal.framework", re.compile(r"\bMetal(?:Kit|PerformanceShaders)?\.framework\b")),
    (".metallib", re.compile(r"\.metallib\b", re.IGNORECASE)),
)
IOS_BLOCK_HEADER_RE = re.compile(
    r"^\s*(?:(?:function\s+)?[A-Za-z0-9_.-]*(?:ios|iphone|ipad)[A-Za-z0-9_.-]*\s*\(\s*\)|"
    r"(?:ios|iphone|ipad)[A-Za-z0-9_*|-]*\)|(?:if|elif)\b[^\n]*(?:ios|iphone|ipad)|"
    r"[A-Za-z0-9_.-]*(?:ios|iphone|ipad)[A-Za-z0-9_.-]*\s*:)",
    re.IGNORECASE,
)
BLOCK_RESET_RE = re.compile(
    r"^\s*(?:esac\b|fi\b|\}|else\b|elif\b|(?:function\s+)?[A-Za-z0-9_.-]+\s*\(\s*\)|"
    r"[A-Za-z0-9_.-]+(?:macos|mac|darwin|host)[A-Za-z0-9_.-]*\s*[:)])",
    re.IGNORECASE,
)
STAMP_FORBIDDEN_FIELD_RE = re.compile(
    r"\b(?:os_?build|os_?version|operating_?system_?version|"
    r"app_?build(?:_?number)?|build_?number|cf_?bundle_?version|bundle_?version)\b",
    re.IGNORECASE,
)
ASSIGN_OP = r"(?<![=!<>])=(?!=)"
RUNTIME_FORBIDDEN_SWIFT: tuple[tuple[str, re.Pattern[str]], ...] = (
    ("use_extra_bufts enabled", re.compile(rf"\b(?:use_extra_bufts|useExtraBufts)\s*(?:{ASSIGN_OP}|:)\s*true\b")),
    ("no_extra_bufts disabled", re.compile(rf"\b(?:no_extra_bufts|noExtraBufts)\s*(?:{ASSIGN_OP}|:)\s*false\b")),
    ("mlock enabled", re.compile(rf"\b(?:use_mlock|useMlock|mlock)\s*(?:{ASSIGN_OP}|:)\s*true\b")),
    ("POSIX mlock() call", re.compile(r"(?<![A-Za-z0-9_.])mlock\s*\(")),
    ("use_mmap disabled", re.compile(rf"\b(?:use_mmap|useMmap)\s*(?:{ASSIGN_OP}|:)\s*false\b")),
    ("non-MMAP load_mode", re.compile(rf"\b(?:load_mode|loadMode)\s*(?:{ASSIGN_OP}|:)\s*\.(?!mmap\b)[A-Za-z_]\w*")),
    (
        "weight repacking enabled",
        re.compile(
            rf"\b(?:weight_?repack\w*|repack_?weights|repackWeights|allow_?repack\w*|allowRepack\w*)"
            rf"\s*(?:{ASSIGN_OP}|:)\s*true\b",
            re.IGNORECASE,
        ),
    ),
    ("multi-sequence llama_decode (n_seq_id > 1)", re.compile(rf"\bn_seq_id\s*\[[^\]]*\]\s*{ASSIGN_OP}\s*(?:[2-9]|[1-9]\d+)\b")),
    (
        "multi-sequence llama_decode (sequencesPerDecode > 1)",
        re.compile(
            rf"\b(?:sequences_?per_?decode|max_?sequences_?per_?decode|seqs_?per_?decode|"
            rf"sequencesPerDecode|maxSequencesPerDecode|seqsPerDecode)\s*(?:{ASSIGN_OP}|:)\s*(?:[2-9]|[1-9]\d+)\b"
        ),
    ),
    (
        "multi-sequence llama_decode flag enabled",
        re.compile(
            rf"\b(?:allow_?multi_?seq\w*|allowMultiSeq\w*|multi_?seq\w*decode|multiSeq\w*Decode)"
            rf"\s*(?:{ASSIGN_OP}|:)\s*true\b",
            re.IGNORECASE,
        ),
    ),
)
REPACK_BUILD_FLAG_RE = re.compile(r"(?:-D|\b)GGML_CPU_REPACK(?::[A-Z]+)?\s*=\s*(?:ON|1|TRUE|YES)\b", re.IGNORECASE)
CONSUMER_PATTERNS: tuple[tuple[str, re.Pattern[str]], ...] = (
    ("github.com/bajor/unpolar", re.compile(r"github\.com[/:]bajor/unpolar(?![-a-z0-9])", re.IGNORECASE)),
    ("unpolar-training", re.compile(r"\bunpolar-training\b", re.IGNORECASE)),
    ("unpolar-premium", re.compile(r"\bunpolar-premium\b", re.IGNORECASE)),
    ("import unpolar", re.compile(r"^\s*import\s+unpolar\b", re.IGNORECASE | re.MULTILINE)),
)
HF_UPLOAD_PATTERNS: tuple[tuple[str, re.Pattern[str]], ...] = (
    ("hf upload", re.compile(r"\bhf\s+upload\b", re.IGNORECASE)),
    ("huggingface-cli upload", re.compile(r"\bhuggingface-cli\s+upload\b", re.IGNORECASE)),
    (
        "huggingface_hub write API",
        re.compile(r"\b(?:HfApi\s*\(\s*\)|huggingface_hub)\.(?:upload_file|upload_folder|create_repo)\b"),
    ),
    ("git push to huggingface.co", re.compile(r"\bgit\s+push\b[^\n]*huggingface\.co\b", re.IGNORECASE)),
    (
        "curl upload to huggingface.co",
        re.compile(r"\bcurl\b[^\n]*(?:-X\s*(?:POST|PUT|PATCH)|--upload-file|-T\s)[^\n]*huggingface\.co\b", re.IGNORECASE),
    ),
)
SUPPRESSION_PATTERNS: tuple[tuple[str, re.Pattern[str]], ...] = (
    ("swiftlint inline disable", re.compile("swiftlint" + r"\s*:\s*disable", re.IGNORECASE)),
    ("eslint inline disable", re.compile("eslint" + r"-disable", re.IGNORECASE)),
    ("ruff noqa suppression", re.compile("#" + r"\s*noqa\b", re.IGNORECASE)),
    ("type ignore suppression", re.compile("#" + r"\s*type\s*:\s*ignore\b", re.IGNORECASE)),
    ("pyright ignore suppression", re.compile("#" + r"\s*pyright\s*:\s*ignore\b", re.IGNORECASE)),
    ("swift-format inline ignore", re.compile("swift-format" + r"-ignore", re.IGNORECASE)),
    ("git hook-bypass flag", re.compile(r"(?:^|\s)--" + r"no-verify\b")),
)


class CheckResult(NamedTuple):
    errors: list[str]
    notes: list[str]


def sanitized_env() -> dict[str, str]:
    env = dict(os.environ)
    for var in SCRUBBED_GIT_ENV:
        env.pop(var, None)
    return env


def run_cmd(cmd: list[str], cwd: Path) -> subprocess.CompletedProcess[str]:
    return subprocess.run(cmd, cwd=str(cwd), env=sanitized_env(), capture_output=True, text=True, check=False)


def _norm_rel(value: str) -> str:
    while value.startswith("./"):
        value = value[2:]
    return value.lstrip("/")


def _match_glob(path: str, pattern: str) -> bool:
    norm_path, norm_pat = _norm_rel(path), _norm_rel(pattern)
    if "**" not in norm_pat:
        return fnmatch.fnmatchcase(norm_path, norm_pat)
    parts = norm_pat.split("/**")
    if len(parts) == 2 and parts[1] == "":
        prefix = parts[0].rstrip("/")
        return norm_path == prefix or norm_path.startswith(prefix + "/")
    return PurePosixPath(norm_path).match(norm_pat)


def _load_vendored_patterns(repo_root: Path) -> list[str]:
    attrs = repo_root / ".gitattributes"
    if not attrs.is_file():
        return []
    out: list[str] = []
    for raw in attrs.read_text(encoding="utf-8", errors="replace").splitlines():
        fields = raw.strip().split()
        if len(fields) >= 2 and not fields[0].startswith("#") and any(
            a in ("linguist-vendored", "linguist-generated") for a in fields[1:]
        ):
            out.append(fields[0])
    return out


def _is_vendored(rel: str, patterns: list[str]) -> bool:
    return any(_match_glob(rel, pat) for pat in patterns)


def list_repo_files(repo_root: Path) -> list[str]:
    """List tracked and untracked non-ignored files (excluding deleted paths and symlinks)."""
    if run_cmd(["git", "rev-parse", "--is-inside-work-tree"], repo_root).stdout.strip() == "true":
        ls_out = subprocess.run(
            ["git", "ls-files", "--cached", "--others", "--exclude-standard", "-z"],
            cwd=str(repo_root), env=sanitized_env(), capture_output=True, check=False,
        ).stdout
        del_out = subprocess.run(
            ["git", "diff", "--name-only", "--diff-filter=D", "-z"],
            cwd=str(repo_root), env=sanitized_env(), capture_output=True, check=False,
        ).stdout
        deleted = {x.decode("utf-8", "replace") for x in del_out.split(b"\x00") if x}
        found = sorted({x.decode("utf-8", "replace") for x in ls_out.split(b"\x00") if x} - deleted)
        return [r for r in found if (repo_root / r).is_file() and not (repo_root / r).is_symlink()]
    return [
        p.relative_to(repo_root).as_posix()
        for p in sorted(repo_root.rglob("*"))
        if p.is_file() and not p.is_symlink()
        and not any(part in (".git", ".build", "__pycache__", ".ruff_cache") for part in p.relative_to(repo_root).parts)
    ]


def _read_text(path: Path) -> str | None:
    try:
        raw = path.read_bytes()
    except OSError:
        return None
    return None if b"\x00" in raw else raw.decode("utf-8", errors="replace")


def strip_swift_comments_and_strings(text: str) -> tuple[str, str | None]:
    """Blank Swift comments and non-interpolated string text while preserving line numbers."""
    out: list[str] = []
    i, n, block_depth = 0, len(text), 0
    string_stack: list[list[Any]] = []
    while i < n:
        ch, nxt = text[i], (text[i + 1] if i + 1 < n else "")
        if block_depth > 0:
            if ch == "/" and nxt == "*":
                block_depth += 1
                out.append("  ")
                i += 2
            elif ch == "*" and nxt == "/":
                block_depth -= 1
                out.append("  ")
                i += 2
            else:
                out.append("\n" if ch == "\n" else " ")
                i += 1
        elif string_stack and string_stack[-1][2] == 0:
            delim, hashes, _ = string_stack[-1]
            interp, esc, close_tok = "\\" + ("#" * hashes) + "(", "\\" + ("#" * hashes), delim + ("#" * hashes)
            if ch == "\n" and delim == '"':
                return "".join(out), "unclosed single-line string literal"
            if text.startswith(interp, i):
                out.append(" " * len(interp))
                string_stack[-1][2] = 1
                i += len(interp)
            elif text.startswith(esc, i) and i + len(esc) < n:
                step = len(esc) + 1
                out.extend("\n" if text[k] == "\n" else " " for k in range(i, i + step))
                i += step
            elif text.startswith(close_tok, i):
                out.append(close_tok)
                string_stack.pop()
                i += len(close_tok)
            else:
                out.append("\n" if ch == "\n" else " ")
                i += 1
        elif ch == "/" and nxt == "/":
            while i < n and text[i] != "\n":
                out.append(" ")
                i += 1
        elif ch == "/" and nxt == "*":
            block_depth = 1
            out.append("  ")
            i += 2
        elif ch in ("#", '"'):
            hashes = 0
            while i + hashes < n and text[i + hashes] == "#":
                hashes += 1
            qpos = i + hashes
            if hashes > 0 and qpos < n and text[qpos] == "/":
                close_rx = "/" + ("#" * hashes)
                end_rx = text.find(close_rx, qpos + 1)
                if end_rx == -1:
                    return "".join(out), "unclosed extended regex literal"
                out.append("".join("\n" if c == "\n" else " " for c in text[i : end_rx + len(close_rx)]))
                i = end_rx + len(close_rx)
            elif text.startswith('"""', qpos):
                out.append(text[i : i + hashes + 3])
                string_stack.append(['"""', hashes, 0])
                i += hashes + 3
            elif qpos < n and text[qpos] == '"':
                out.append(text[i : i + hashes + 1])
                string_stack.append(['"', hashes, 0])
                i += hashes + 1
            else:
                out.append(ch)
                i += 1
        elif string_stack and ch == "(":
            string_stack[-1][2] += 1
            out.append(ch)
            i += 1
        elif string_stack and ch == ")":
            string_stack[-1][2] -= 1
            out.append(" " if string_stack[-1][2] == 0 else ch)
            i += 1
        else:
            out.append(ch)
            i += 1
    if block_depth > 0:
        return "".join(out), "unclosed block comment"
    if string_stack:
        return "".join(out), "unclosed string literal or interpolation"
    return "".join(out), None


def _strip_swift_comments_only(text: str) -> str:
    return re.sub(r"/\*.*?\*/", lambda m: "\n" * m.group(0).count("\n"), re.sub(r"//[^\n]*", "", text), flags=re.DOTALL)


def check_doctor(repo_root: Path) -> CheckResult:
    """Verify repository layout, git availability, and AGENTS.md hard-guardrails section."""
    errors: list[str] = []
    if not repo_root.is_dir():
        return CheckResult([f"doctor: repository root does not exist: {repo_root}"], [])
    if shutil.which("git") is None:
        errors.append("doctor: required tool 'git' not found on PATH")
    elif run_cmd(["git", "rev-parse", "--is-inside-work-tree"], repo_root).stdout.strip() != "true":
        errors.append(f"doctor: {repo_root} is not a git working tree")
    agents_md = repo_root / "AGENTS.md"
    if not agents_md.is_file():
        errors.append("doctor: AGENTS.md is missing at repository root")
    elif "## Hard Inference Guardrails (NEVER VIOLATE)" not in agents_md.read_text(encoding="utf-8", errors="replace"):
        errors.append("doctor: AGENTS.md missing '## Hard Inference Guardrails (NEVER VIOLATE)' section")
    if not (repo_root / "Package.swift").is_file():
        errors.append("doctor: Package.swift is missing at repository root")
    for req_dir in ("Sources/DecisionContract", "Sources/ModelAdmission"):
        if not (repo_root / req_dir).is_dir():
            errors.append(f"doctor: required pure-core directory missing: {req_dir}")
    notes = [f"{r} not-yet-initialized (pre-066a)" for r in ("contract/VERSION", "contract/profiles.yaml") if not (repo_root / r).is_file()]
    return CheckResult(errors, notes)


def _resolve_base_ref(repo_root: Path, explicit_base: str | None) -> tuple[str | None, str | None]:
    if explicit_base:
        if run_cmd(["git", "rev-parse", "--verify", f"{explicit_base}^{{commit}}"], repo_root).returncode != 0:
            return None, f"MODEL-08: base ref '{explicit_base}' could not be resolved"
        return explicit_base, None
    if run_cmd(["git", "rev-parse", "--verify", "origin/main^{commit}"], repo_root).returncode == 0:
        return "origin/main", None
    if run_cmd(["git", "remote", "get-url", "origin"], repo_root).returncode == 0:
        return None, "MODEL-08: 'origin/main' not found locally; run 'git fetch origin'"
    branch = run_cmd(["git", "rev-parse", "--abbrev-ref", "HEAD"], repo_root).stdout.strip()
    if branch != "main" and run_cmd(["git", "rev-parse", "--verify", "main^{commit}"], repo_root).returncode == 0:
        return "main", None
    if run_cmd(["git", "rev-parse", "--verify", "HEAD^{commit}"], repo_root).returncode == 0:
        return "HEAD", None
    return None, "MODEL-08: repository has no commits to compare against"


def _is_format2_change(repo_root: Path, merge_base: str, rel: str) -> bool:
    if not (rel.startswith("Sources/BasalRuntime/") and rel.endswith(".swift")):
        return False
    if any(tok in Path(rel).name.lower() for tok in FORMAT2_NAME_TOKENS):
        return True
    diff = run_cmd(["git", "diff", "--no-renames", merge_base, "--", rel], repo_root)
    if diff.returncode == 0 and diff.stdout.strip():
        delta = "\n".join(
            ln[1:] for ln in diff.stdout.splitlines()
            if ln.startswith(("+", "-")) and not ln.startswith(("+++", "---"))
        )
        return bool(FORMAT2_CONTENT_RE.search(delta))
    text = _read_text(repo_root / rel) if (repo_root / rel).is_file() else None
    return bool(text and FORMAT2_CONTENT_RE.search(text))


def check_contract_version(repo_root: Path, base: str | None = None) -> CheckResult:
    """MODEL-08 / REL-02: require contract/VERSION bump on contract/** or BasalRuntime format-2 diffs."""
    resolved_base, base_err = _resolve_base_ref(repo_root, base)
    if base_err is not None or resolved_base is None:
        return CheckResult([base_err or "MODEL-08: unresolved base ref"], [])
    base_show = run_cmd(["git", "show", f"{resolved_base}:contract/VERSION"], repo_root)
    cur_path = repo_root / "contract" / "VERSION"
    if base_show.returncode != 0:
        if cur_path.is_file():
            cur_raw = cur_path.read_text(encoding="utf-8", errors="replace").strip()
            if not MAJOR_VERSION_RE.match(cur_raw):
                return CheckResult([f"MODEL-08: contract/VERSION invalid '{cur_raw}' (expected positive integer)"], [])
            return CheckResult([], [f"contract/VERSION newly initialized ({cur_raw})"])
        return CheckResult([], [f"not-yet-initialized: contract/VERSION absent on {resolved_base} (pre-066a)"])

    base_raw = base_show.stdout.strip()
    if not MAJOR_VERSION_RE.match(base_raw):
        return CheckResult([f"MODEL-08: invalid base contract/VERSION '{base_raw}' at {resolved_base}"], [])
    base_ver = int(base_raw)
    if not cur_path.is_file():
        return CheckResult(["MODEL-08: contract/VERSION was deleted; never remove contract/VERSION"], [])
    cur_raw = cur_path.read_text(encoding="utf-8", errors="replace").strip()
    if not MAJOR_VERSION_RE.match(cur_raw):
        return CheckResult([f"MODEL-08: contract/VERSION invalid '{cur_raw}' (expected positive integer)"], [])
    cur_ver = int(cur_raw)
    if cur_ver < base_ver:
        return CheckResult([f"MODEL-08: contract/VERSION decreased ({base_ver} -> {cur_ver})"], [])

    mb_proc = run_cmd(["git", "merge-base", resolved_base, "HEAD"], repo_root)
    if mb_proc.returncode != 0 or not mb_proc.stdout.strip():
        return CheckResult([f"MODEL-08: no merge-base between {resolved_base} and HEAD"], [])
    merge_base = mb_proc.stdout.strip()
    changed: set[str] = set()
    for args in (
        ["git", "diff", "--name-only", "--no-renames", "-z", merge_base],
        ["git", "diff", "--cached", "--name-only", "--no-renames", "-z", merge_base],
        ["git", "ls-files", "--others", "--exclude-standard", "-z"],
    ):
        proc = subprocess.run(args, cwd=str(repo_root), env=sanitized_env(), capture_output=True, check=False)
        if proc.returncode == 0:
            changed.update(x.decode("utf-8", "replace") for x in proc.stdout.split(b"\x00") if x)
    triggers = [
        rel for rel in sorted(changed)
        if (rel.startswith("contract/") and rel != "contract/VERSION") or _is_format2_change(repo_root, merge_base, rel)
    ]
    if triggers and cur_ver <= base_ver:
        return CheckResult(
            [f"MODEL-08: contract/VERSION must be bumped above {base_ver} (currently {cur_ver}) for: {', '.join(triggers)}"],
            [],
        )
    return CheckResult([], [])


def _logical_lines(text: str) -> list[tuple[int, str]]:
    out: list[tuple[int, str]] = []
    buf: list[str] = []
    start = 1
    for line_no, raw in enumerate(text.splitlines(), start=1):
        stripped = raw.strip()
        if not buf:
            start = line_no
            if not stripped or stripped.startswith(("#", "//")):
                continue
        if raw.rstrip().endswith("\\"):
            buf.append(raw.rstrip()[:-1] + " ")
        else:
            buf.append(raw)
            out.append((start, "".join(buf)))
            buf = []
    if buf:
        out.append((start, "".join(buf)))
    return out


def _check_package_swift_no_ios_metal(repo_root: Path) -> list[str]:
    pkg = repo_root / "Package.swift"
    if not pkg.is_file():
        return []
    text = pkg.read_text(encoding="utf-8", errors="replace")
    _, lex_err = strip_swift_comments_and_strings(text)
    if lex_err is not None:
        return [f"PERF-08: Package.swift: {lex_err} (fail-closed)"]
    clean = _strip_swift_comments_only(text)
    errors: list[str] = []
    for m in re.finditer(r'\.linkedFramework\s*\(\s*"(Metal(?:Kit|PerformanceShaders)?)"((?:[^()]|\([^()]*\))*)\)', clean):
        if ".iOS" in m.group(2) or ".macOS" not in m.group(2) or ".when" not in m.group(2):
            line = clean.count("\n", 0, m.start()) + 1
            errors.append(f'PERF-08: Package.swift:{line}: linkedFramework("{m.group(1)}") must be gated to .when(platforms: [.macOS])')
    for m in re.finditer(r'\.define\s*\(\s*"GGML_METAL"((?:[^()]|\([^()]*\))*)\)', clean):
        if ".iOS" in m.group(1) or ".macOS" not in m.group(1) or ".when" not in m.group(1):
            line = clean.count("\n", 0, m.start()) + 1
            errors.append(f'PERF-08: Package.swift:{line}: .define("GGML_METAL") must never apply to iOS targets')
    return errors


def _scan_yaml_ios_metal(rel: str, text: str) -> list[str]:
    errors: list[str] = []
    ios_indent: int | None = None
    for line_no, raw in enumerate(text.splitlines(), start=1):
        stripped = raw.strip()
        if not stripped or stripped.startswith("#"):
            continue
        indent = len(raw) - len(raw.lstrip(" "))
        if ios_indent is not None and indent <= ios_indent:
            ios_indent = None
        key_m = re.match(r"^([A-Za-z0-9_.-]+)\s*:", stripped)
        if key_m and key_m.group(1).lower() in ("ios-decision", "ios-arm64", "ios-arm64-simulator", "ios"):
            ios_indent = indent
            continue
        if ios_indent is not None:
            for label, pat in METAL_ENABLE_PATTERNS:
                if pat.search(stripped):
                    errors.append(f"PERF-08: {rel}:{line_no}: iOS profile enables '{label}'")
    return errors


def _scan_script_ios_metal(rel: str, text: str) -> list[str]:
    errors: list[str] = []
    is_ios_file, in_ios_block = bool(IOS_PATH_RE.search(rel)), False
    for line_no, stmt in _logical_lines(text):
        if not is_ios_file:
            if IOS_BLOCK_HEADER_RE.match(stmt) and not MACOS_STMT_RE.search(stmt):
                in_ios_block = True
            elif in_ios_block and BLOCK_RESET_RE.match(stmt):
                in_ios_block = False
        if not (is_ios_file or in_ios_block or (bool(IOS_STMT_RE.search(stmt)) and not bool(MACOS_STMT_RE.search(stmt)))):
            continue
        for label, pat in METAL_ENABLE_PATTERNS:
            if pat.search(stmt):
                errors.append(f"PERF-08: {rel}:{line_no}: iOS build configuration enables forbidden '{label}'")
    return errors


def check_ios_no_metal(repo_root: Path) -> CheckResult:
    """PERF-08: verify iOS build scripts, Package.swift, and XCFramework slices never enable/link Metal."""
    errors = _check_package_swift_no_ios_metal(repo_root)
    inspected = 0
    for rel in list_repo_files(repo_root):
        lower = rel.lower()
        if lower.endswith(".metallib") and (IOS_PATH_RE.search(rel) or ".xcframework/ios-" in lower):
            errors.append(f"PERF-08: {rel}: forbidden .metallib embedded in iOS path or slice")
            inspected += 1
            continue
        if ".xcframework/ios-" in lower and lower.endswith((".a", ".dylib")):
            inspected += 1
            if shutil.which("nm") is not None:
                nm = run_cmd(["nm", "-g", str(repo_root / rel)], repo_root)
                if nm.returncode == 0 and re.search(r"(?:ggml_backend_metal|MTLCreateSystemDefaultDevice)", nm.stdout):
                    errors.append(f"PERF-08: {rel}: iOS XCFramework slice links forbidden Metal symbols")
            continue
        if rel.startswith((".agents/", ".claude/", "docs/", "Tests/", "tools/tests/")) or rel in (
            "licenses.yaml", "skills.lock.json", "Package.swift",
        ):
            continue
        p = PurePosixPath(rel)
        if p.name not in BUILD_NAMES and p.suffix.lower() not in BUILD_EXTS:
            continue
        text = _read_text(repo_root / rel)
        if text is None:
            continue
        if IOS_PATH_RE.search(rel) or IOS_STMT_RE.search(text):
            inspected += 1
        if p.suffix.lower() in (".yml", ".yaml"):
            errors.extend(_scan_yaml_ios_metal(rel, text))
            if IOS_PATH_RE.search(rel):
                errors.extend(_scan_script_ios_metal(rel, text))
        else:
            errors.extend(_scan_script_ios_metal(rel, text))
    notes = ["not-yet-initialized: no iOS llama.cpp build scripts or XCFramework slices present (pre-069)"] if inspected == 0 else []
    return CheckResult(errors, notes)


def check_purity(repo_root: Path) -> CheckResult:
    """PURE-01: verify DecisionContract and ModelAdmission stay free of impure imports and APIs."""
    errors: list[str] = []
    pkg = repo_root / "Package.swift"
    if pkg.is_file():
        clean = _strip_swift_comments_only(pkg.read_text(encoding="utf-8", errors="replace"))
        for target, allowed in (("DecisionContract", frozenset()), ("ModelAdmission", frozenset({"DecisionContract"}))):
            m = re.search(rf'\.target\s*\(\s*name\s*:\s*"{target}"\s*,\s*dependencies\s*:\s*\[([^\]]*)\]', clean, re.DOTALL)
            if m:
                bad = sorted(set(re.findall(r'"([^"]+)"', m.group(1))) - allowed)
                if bad:
                    line = clean.count("\n", 0, m.start()) + 1
                    errors.append(f"PURE-01: Package.swift:{line}: target '{target}' forbidden deps: {', '.join(bad)}")
    scanned = 0
    for rel in list_repo_files(repo_root):
        if not rel.endswith(".swift"):
            continue
        allowed = next((v for k, v in PURE_CORE_ALLOWED_IMPORTS.items() if rel.startswith(k)), None)
        if allowed is None:
            continue
        scanned += 1
        text = _read_text(repo_root / rel)
        if text is None:
            continue
        stripped, lex_err = strip_swift_comments_and_strings(text)
        if lex_err is not None:
            errors.append(f"PURE-01: {rel}: {lex_err} (fail-closed)")
        for m in SWIFT_IMPORT_RE.finditer(stripped):
            mod = m.group(1).strip("`")
            if mod not in allowed:
                errors.append(f"PURE-01: {rel}:{stripped.count(chr(10), 0, m.start(1)) + 1}: forbidden impure import '{mod}'")
        for line_no, line in enumerate(stripped.splitlines(), start=1):
            for label, pat in IMPURE_API_PATTERNS:
                if pat.search(line):
                    errors.append(f"PURE-01: {rel}:{line_no}: forbidden impure API '{label}'")
    return CheckResult(errors, ["not-yet-initialized: no Swift sources under DecisionContract/ModelAdmission"] if scanned == 0 else [])


def _check_preparation_stamp_swift(rel: str, stripped: str) -> tuple[bool, list[str]]:
    errors: list[str] = []
    found = False
    for m in re.finditer(r"\b(?:struct|class|enum)\s+PreparationStamp\b[^{]*\{", stripped):
        found = True
        open_idx, depth, close_idx = m.end() - 1, 0, -1
        for idx in range(open_idx, len(stripped)):
            depth += (stripped[idx] == "{") - (stripped[idx] == "}")
            if depth == 0:
                close_idx = idx
                break
        if close_idx == -1:
            errors.append(f"MODEL-03: {rel}: unclosed PreparationStamp declaration (fail-closed)")
            continue
        body = stripped[open_idx + 1 : close_idx]
        start_line = stripped.count("\n", 0, open_idx) + 1
        stored: list[str] = []
        body_depth = 0
        for off, raw in enumerate(body.splitlines()):
            bad = STAMP_FORBIDDEN_FIELD_RE.search(raw)
            if bad:
                errors.append(f"MODEL-03: {rel}:{start_line + off}: PreparationStamp must omit '{bad.group(0)}' (ADR-0064)")
            line = raw.strip()
            if body_depth == 0 and line:
                prop = re.match(
                    r"^(?:(?:public|package|internal|fileprivate|private|nonisolated)\s+)*"
                    r"(?!static\b|class\b)(?:let|var)\s+(`?[A-Za-z_]\w*`?)\s*(?::|=)",
                    line,
                )
                if prop and not ("{" in line[prop.end() :] and "=" not in line[prop.end() :].split("{", 1)[0]):
                    stored.append(prop.group(1).strip("`"))
            body_depth += raw.count("{") - raw.count("}")
        if len(stored) > 5:
            errors.append(f"MODEL-03: {rel}:{start_line}: PreparationStamp binds {len(stored)} stored fields ({', '.join(stored)}); max is 5")
    return found, errors


def _check_profiles_yaml_envelope(repo_root: Path) -> tuple[bool, list[str]]:
    profiles = repo_root / "contract" / "profiles.yaml"
    if not profiles.is_file():
        return False, []
    errors: list[str] = []
    rules = (
        ("load_mode", re.compile(r"^\s*load_mode\s*:\s*([^\s#]+)"), "MMAP"),
        ("use_extra_bufts", re.compile(r"^\s*use_extra_bufts\s*:\s*([^\s#]+)"), "false"),
        ("mlock", re.compile(r"^\s*(?:use_)?mlock\s*:\s*([^\s#]+)"), "false"),
        ("weight_repacking", re.compile(r"^\s*(?:weight_repacking|repack)\s*:\s*([^\s#]+)"), "false"),
        ("flash_attn_type", re.compile(r"^\s*flash_attn_type\s*:\s*([^\s#]+)"), "disabled"),
        ("lazy_mode", re.compile(r"^\s*lazy_mode\s*:\s*([^\s#]+)"), "off"),
        ("n_rs_seq", re.compile(r"^\s*n_rs_seq\s*:\s*([^\s#]+)"), "0"),
        ("sequences_per_decode", re.compile(r"^\s*(?:max_)?sequences_per_decode\s*:\s*([^\s#]+)"), "1"),
    )
    for line_no, raw in enumerate(profiles.read_text(encoding="utf-8", errors="replace").splitlines(), start=1):
        stripped = raw.strip()
        if not stripped or stripped.startswith("#"):
            continue
        for key, pat, expected in rules:
            m = pat.match(raw)
            if m:
                val = m.group(1).strip().strip("\"'")
                if val.lower() not in ("null", "~", expected.lower()):
                    errors.append(f"PERF-08: contract/profiles.yaml:{line_no}: '{key}' is '{val}' (must be '{expected}')")
    return True, errors


def check_envelope(repo_root: Path) -> CheckResult:
    """MODEL-03 / PERF-08: protect 5-field PreparationStamp and MMAP/no-repack/single-seq RuntimeSettings."""
    profiles_present, errors = _check_profiles_yaml_envelope(repo_root)
    saw_stamp, saw_runtime = False, False
    for rel in list_repo_files(repo_root):
        if rel.startswith("Sources/") and rel.endswith(".swift"):
            text = _read_text(repo_root / rel)
            if text is None:
                continue
            stripped, lex_err = strip_swift_comments_and_strings(text)
            if lex_err is not None:
                errors.append(f"PERF-08: {rel}: {lex_err} (fail-closed)")
            found_stamp, stamp_errs = _check_preparation_stamp_swift(rel, stripped)
            saw_stamp = saw_stamp or found_stamp
            errors.extend(stamp_errs)
            if re.search(r"\b(?:RuntimeSettings|llama_decode|llama_model_params)\b", stripped):
                saw_runtime = True
            for line_no, line in enumerate(stripped.splitlines(), start=1):
                for label, pat in RUNTIME_FORBIDDEN_SWIFT:
                    if pat.search(line):
                        errors.append(f"PERF-08: {rel}:{line_no}: forbidden runtime setting '{label}'")
        elif not rel.startswith((".agents/", ".claude/", "docs/", "Tests/", "tools/tests/")):
            p = PurePosixPath(rel)
            if p.name in BUILD_NAMES or p.suffix.lower() in (".sh", ".bash", ".cmake", ".xcconfig"):
                text = _read_text(repo_root / rel)
                if text is not None:
                    for line_no, stmt in _logical_lines(text):
                        if REPACK_BUILD_FLAG_RE.search(stmt):
                            errors.append(f"PERF-08: {rel}:{line_no}: forbidden GGML_CPU_REPACK=ON")
    notes: list[str] = []
    if not saw_stamp:
        notes.append("not-yet-initialized: PreparationStamp not yet defined (pre-070)")
    if not saw_runtime and not profiles_present:
        notes.append("not-yet-initialized: RuntimeSettings and contract/profiles.yaml not yet defined (pre-069)")
    return CheckResult(errors, notes)


def check_consumer_isolation(repo_root: Path) -> CheckResult:
    """ADR-0052: verify zero references to consumer repositories (unpolar, unpolar-training)."""
    errors: list[str] = []
    vendored = _load_vendored_patterns(repo_root)
    exempt_files = frozenset({"AGENTS.md", "CLAUDE.md", "tools/lib/governance_checks.py"})
    exempt_prefixes = (".agents/skills/", ".claude/", "Tests/", "tools/tests/")
    for rel in list_repo_files(repo_root):
        if rel in exempt_files or rel.startswith(exempt_prefixes) or _is_vendored(rel, vendored):
            continue
        text = _read_text(repo_root / rel)
        if text is None:
            continue
        for line_no, line in enumerate(text.splitlines(), start=1):
            for label, pat in CONSUMER_PATTERNS:
                if pat.search(line):
                    errors.append(f"ADR-0052: {rel}:{line_no}: forbidden consumer reference '{label}'")
    return CheckResult(errors, [])


def check_weights_and_hf_uploads(repo_root: Path) -> CheckResult:
    """HYG-01 / ADR-0067: verify zero .gguf weights in git and zero R1 Hugging Face upload steps."""
    errors: list[str] = []
    vendored = _load_vendored_patterns(repo_root)
    exempt_files = frozenset({"AGENTS.md", "CLAUDE.md"})
    exempt_prefixes = (".agents/skills/", ".claude/", "Tests/", "tools/tests/", "docs/")
    for rel in list_repo_files(repo_root):
        if rel.lower().endswith(".gguf"):
            errors.append(f"HYG-01: {rel}: committed .gguf model weights are forbidden in git")
            continue
        if rel in exempt_files or rel.startswith(exempt_prefixes) or _is_vendored(rel, vendored):
            continue
        text = _read_text(repo_root / rel)
        if text is None:
            continue
        has_hf_import = bool(re.search(r"\b(?:huggingface_hub|HfApi)\b", text))
        for line_no, line in enumerate(text.splitlines(), start=1):
            stripped = line.strip()
            if not stripped or stripped.startswith(("#", "//")):
                continue
            for label, pat in HF_UPLOAD_PATTERNS:
                if pat.search(line):
                    errors.append(f"ADR-0067: {rel}:{line_no}: forbidden R1 Hugging Face upload '{label}'")
            if has_hf_import and re.search(r"\b(?:upload_file|upload_folder|create_repo)\s*\(", line):
                errors.append(f"ADR-0067: {rel}:{line_no}: forbidden R1 Hugging Face upload call")
    return CheckResult(errors, [])


def _is_suppression_scannable(rel: str, text: str) -> bool:
    p = PurePosixPath(rel)
    if p.suffix.lower() in SOURCE_EXTS or p.name == "Makefile" or rel.startswith(".github/workflows/"):
        return True
    return p.suffix == "" and bool(text and SHEBANG_RE.match(text.splitlines()[0]))


def check_no_suppressions(repo_root: Path) -> CheckResult:
    """LINT-01: verify zero inline lint/type suppressions or git hook-bypass flags."""
    errors: list[str] = []
    vendored = _load_vendored_patterns(repo_root)
    for rel in list_repo_files(repo_root):
        if _is_vendored(rel, vendored):
            continue
        text = _read_text(repo_root / rel)
        if text is None or not _is_suppression_scannable(rel, text):
            continue
        for line_no, line in enumerate(text.splitlines(), start=1):
            for label, pat in SUPPRESSION_PATTERNS:
                if pat.search(line):
                    errors.append(f"LINT-01: {rel}:{line_no}: forbidden suppression or bypass '{label}'")
    return CheckResult(errors, [])


def check_isolation(repo_root: Path) -> CheckResult:
    """ADR-0052 / ADR-0067 / HYG-01 / LINT-01: consumer isolation, no .gguf/HF uploads, no suppressions."""
    errors, notes = [], []
    for fn in (check_consumer_isolation, check_weights_and_hf_uploads, check_no_suppressions):
        res = fn(repo_root)
        errors.extend(res.errors)
        notes.extend(res.notes)
    return CheckResult(errors, notes)


GuardrailFn = Callable[[Path], CheckResult]
HARD_GUARDRAIL_CHECKS: dict[str, GuardrailFn] = {
    "Zero Metal on iOS": check_ios_no_metal,
    "Always bump contract/VERSION": check_contract_version,
    "Keep contract pure": check_purity,
    "Zero consumer coupling": check_consumer_isolation,
    "Protect the 5-field PreparationStamp and MMAP": check_envelope,
    "Zero weights in git & zero HF uploads in R1": check_weights_and_hf_uploads,
    "Zero suppressions": check_no_suppressions,
}


def parse_agents_hard_guardrails(agents_md: Path) -> list[str]:
    """Extract normalized bullet titles under `## Hard Inference Guardrails (NEVER VIOLATE)`."""
    if not agents_md.is_file():
        return []
    in_section, titles = False, []
    for raw in agents_md.read_text(encoding="utf-8", errors="replace").splitlines():
        if raw.startswith("## "):
            if raw.strip() == "## Hard Inference Guardrails (NEVER VIOLATE)":
                in_section = True
                continue
            if in_section:
                break
        if in_section:
            m = re.match(r"^\s*-\s+\*\*([^*]+?):\*\*", raw)
            if m:
                titles.append(m.group(1).replace("`", "").strip())
    return titles


def _init_fixture_repo(path: Path) -> None:
    path.mkdir(parents=True, exist_ok=True)
    for args in (
        ["git", "init", "-b", "main"],
        ["git", "config", "user.name", "SelfTest"],
        ["git", "config", "user.email", "selftest@unpolar.invalid"],
    ):
        proc = run_cmd(args, path)
        if proc.returncode != 0:
            raise RuntimeError(f"git setup failed: {proc.stderr}")
    files = {
        "AGENTS.md": "# AGENTS.md\n\n## Hard Inference Guardrails (NEVER VIOLATE)\n\n" + "\n".join(f"- **{t}:** rule." for t in HARD_GUARDRAIL_CHECKS) + "\n",
        "Package.swift": (
            '// swift-tools-version: 6.0\nimport PackageDescription\nlet package = Package(name: "DecisionKit", targets: [\n'
            '  .target(name: "DecisionContract", dependencies: [], path: "Sources/DecisionContract"),\n'
            '  .target(name: "ModelAdmission", dependencies: ["DecisionContract"], path: "Sources/ModelAdmission"),\n'
            '  .target(name: "BasalRuntime", dependencies: ["DecisionContract"], path: "Sources/BasalRuntime",\n'
            '          linkerSettings: [.linkedFramework("Metal", .when(platforms: [.macOS]))]),\n])\n'
        ),
        "Sources/DecisionContract/Core.swift": "public struct DecisionInput: Sendable { public let text: String }\n",
        "Sources/ModelAdmission/Admission.swift": "import DecisionContract\npublic struct AdmissionResult: Sendable { public let ok: Bool }\n",
        "Sources/ModelPreparation/Stamp.swift": (
            "public struct PreparationStamp: Sendable {\n"
            "    public let artifactDigest: String\n    public let artifactValidationVersion: Int\n"
            "    public let runtimeBinaryDigest: String\n    public let tokenizerDigest: String\n"
            "    public let nUbatch: Int\n}\n"
        ),
        "Sources/BasalRuntime/RuntimeSettings.swift": (
            "public struct RuntimeSettings: Sendable {\n"
            "    public let useExtraBufts: Bool = false\n    public let useMlock: Bool = false\n"
            "    public let sequencesPerDecode: Int = 1\n}\n"
        ),
        "contract/VERSION": "1\n",
        "contract/profiles.yaml": (
            "profiles:\n  ios-decision:\n    envelope:\n      load_mode: MMAP\n"
            "      use_extra_bufts: false\n      ggml_metal: false\n      n_rs_seq: 0\n"
        ),
        "scripts/build-ios.sh": "#!/bin/sh\ncmake -B build-ios -DGGML_METAL=OFF -DGGML_BLAS=ON\n",
    }
    for rel, content in files.items():
        target = path / rel
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(content, encoding="utf-8")
    run_cmd(["git", "add", "-A"], path)
    run_cmd(["git", "commit", "-m", "init fixture"], path)
    run_cmd(["git", "update-ref", "refs/remotes/origin/main", "HEAD"], path)


def run_self_test(repo_root: Path) -> int:
    """A1: verify 1:1 AGENTS.md guardrail mapping against positive and negative disposable fixtures."""
    errors: list[str] = []
    agents_titles = parse_agents_hard_guardrails(repo_root / "AGENTS.md")
    if agents_titles != list(HARD_GUARDRAIL_CHECKS.keys()):
        errors.append(
            f"A1: AGENTS.md Hard Inference Guardrails mismatch: agents={agents_titles!r} vs registered={list(HARD_GUARDRAIL_CHECKS.keys())!r}"
        )
    mutators: dict[str, list[tuple[str, str]]] = {
        "Zero Metal on iOS": [("scripts/build-ios.sh", "#!/bin/sh\ncmake -DGGML_METAL=ON\n")],
        "Always bump contract/VERSION": [("contract/profiles.yaml", "profiles:\n  ios-decision:\n    model_artifact_mib: 572\n")],
        "Keep contract pure": [
            ("Sources/DecisionContract/Core.swift", "import Foundation\npublic struct X {}\n"),
            ("Sources/DecisionContract/Core.swift", "public func now() -> Int { _ = Date(); return 0 }\n"),
        ],
        "Zero consumer coupling": [("Sources/BasalRuntime/RuntimeSettings.swift", "// https://github.com/bajor/unpolar\n")],
        "Protect the 5-field PreparationStamp and MMAP": [
            ("Sources/ModelPreparation/Stamp.swift", "public struct PreparationStamp {\n    let osBuild: String\n}\n"),
            ("Sources/BasalRuntime/RuntimeSettings.swift", "public struct RuntimeSettings { let useExtraBufts = true }\n"),
        ],
        "Zero weights in git & zero HF uploads in R1": [
            ("scripts/publish.sh", "#!/bin/sh\nhf upload org/model pico.gguf\n"),
            ("fixtures/model.gguf", "GGUF"),
        ],
        "Zero suppressions": [("Sources/BasalRuntime/RuntimeSettings.swift", "// " + "swiftlint" + ":disable line_length\n")],
    }
    with tempfile.TemporaryDirectory(prefix="verify-inference-selftest-") as tmp:
        clean_fx = Path(tmp) / "clean"
        _init_fixture_repo(clean_fx)
        for title, fn in HARD_GUARDRAIL_CHECKS.items():
            pos = fn(clean_fx)
            if pos.errors:
                errors.append(f"self-test positive FAILED for '{title}': {pos.errors}")
        for idx, (title, fn) in enumerate(HARD_GUARDRAIL_CHECKS.items()):
            for sub_idx, (rel, content) in enumerate(mutators[title]):
                neg_fx = Path(tmp) / f"neg-{idx}-{sub_idx}"
                _init_fixture_repo(neg_fx)
                target = neg_fx / rel
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_text(content, encoding="utf-8")
                if not fn(neg_fx).errors:
                    errors.append(f"self-test negative FAILED (expected error) for '{title}' ({rel})")
    status = "PASS" if not errors else "FAIL"
    print(f"[self-test] {status} (guardrails={len(HARD_GUARDRAIL_CHECKS)}, errors={len(errors)})")
    for err in errors:
        print(f"  ERROR: {err}")
    print(f"Overall: {status} (total_errors={len(errors)})")
    return 0 if not errors else 1


def write_evidence(evidence_dir: Path, repo_root: Path, results: dict[str, CheckResult]) -> None:
    evidence_dir.mkdir(parents=True, exist_ok=True)
    head = run_cmd(["git", "rev-parse", "HEAD"], repo_root).stdout.strip() or "unknown"
    utc_tz = getattr(dt, "UTC", dt.timezone(dt.timedelta(0)))
    total_errors = sum(len(res.errors) for res in results.values())
    payload: dict[str, Any] = {
        "generated_at_utc": dt.datetime.now(utc_tz).isoformat(),
        "repo_root": str(repo_root),
        "repo_head": head,
        "total_errors": total_errors,
        "checks": {
            k: {"status": "OK" if not v.errors else "FAIL", "error_count": len(v.errors), "errors": v.errors, "notes": v.notes}
            for k, v in results.items()
        },
    }
    (evidence_dir / "report.json").write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
    md = [
        "# verify-inference-contract report", "",
        f"- Generated UTC: `{payload['generated_at_utc']}`",
        f"- Repo HEAD: `{head}`",
        f"- Overall: `{'PASS' if total_errors == 0 else 'FAIL'}` (`total_errors={total_errors}`)", "",
    ]
    for name, res in results.items():
        md.append(f"## {name}: {'OK' if not res.errors else 'FAIL'} ({len(res.errors)} errors)")
        md.extend(f"- Note: {n}" for n in res.notes)
        md.extend(f"- ERROR: {e}" for e in res.errors)
        md.append("")
    (evidence_dir / "summary.md").write_text("\n".join(md), encoding="utf-8")


def _run_suite(suite: str, repo_root: Path, base: str | None) -> CheckResult:
    if suite == "doctor":
        return check_doctor(repo_root)
    if suite == "contract-version":
        return check_contract_version(repo_root, base=base)
    if suite == "ios-no-metal":
        return check_ios_no_metal(repo_root)
    if suite == "purity":
        return check_purity(repo_root)
    if suite == "envelope":
        return check_envelope(repo_root)
    return check_isolation(repo_root)


def _build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "command", nargs="?",
        choices=("doctor", "contract-version", "ios-no-metal", "purity", "envelope", "isolation", "all"),
        help="Verification check to run (omit only with --self-test)",
    )
    parser.add_argument("--repo-root", type=Path, default=Path(__file__).resolve().parents[4], help="Repository root")
    parser.add_argument("--base", default=None, help="Base git ref for contract-version diff (default: origin/main)")
    parser.add_argument("--evidence-dir", type=Path, default=None, help="Directory for report.json and summary.md")
    parser.add_argument("--self-test", action="store_true", help="Verify 1:1 AGENTS.md guardrail mapping")
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = _build_parser()
    args = parser.parse_args(argv)
    repo_root = args.repo_root.resolve()
    if args.self_test:
        return run_self_test(repo_root)
    if args.command is None:
        parser.error("a command is required unless --self-test is passed")
    suites = ("doctor", "contract-version", "ios-no-metal", "purity", "envelope", "isolation") if args.command == "all" else (args.command,)
    results: dict[str, CheckResult] = {}
    for suite in suites:
        res = _run_suite(suite, repo_root, base=args.base)
        results[suite] = res
        print(f"[{suite}] {'OK' if not res.errors else 'FAIL'} (errors={len(res.errors)})")
        for note in res.notes:
            print(f"  NOTE: {note}")
        for err in res.errors:
            print(f"  ERROR: {err}")
    if args.evidence_dir is not None:
        write_evidence(args.evidence_dir.resolve(), repo_root, results)
    total = sum(len(res.errors) for res in results.values())
    print(f"Overall: {'PASS' if total == 0 else 'FAIL'} (total_errors={total})")
    return 0 if total == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
