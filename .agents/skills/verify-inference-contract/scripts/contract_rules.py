"""Regex rule tables, git snapshot utilities, and repo-lib loader for verify-inference-contract."""

from __future__ import annotations

import importlib
import os
import re
import subprocess
import sys
from pathlib import Path
from typing import Any, NamedTuple

MAJOR_VERSION_RE = re.compile(r"^[1-9][0-9]*$")
SCRUBBED_GIT_ENV = (
    "GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE",
    "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_PREFIX",
)
BUILD_EXTS = frozenset(
    {".sh", ".bash", ".zsh", ".cmake", ".xcconfig", ".py", ".yml", ".yaml", ".json", ".pbxproj", ".plist"}
)
BUILD_NAMES = frozenset({"Makefile", "CMakeLists.txt"})
MACHO_MAGICS = (
    b"\xcf\xfa\xed\xfe", b"\xfe\xed\xfa\xcf", b"\xca\xfe\xba\xbe",
    b"\xbe\xba\xfe\xca", b"\xce\xfa\xed\xfe", b"\xfe\xed\xfa\xce", b"!<arch>\n",
)

FORMAT2_NAME_TOKENS = (
    "format2", "format_2", "prompt", "readout", "option", "template", "neutraliz", "calibrat", "chat", "render",
)
FORMAT2_CONTENT_RE = re.compile(
    r"(?:format_?2|option_?codes?|chat_?template|system_?message|neutraliz\w*|"
    r"zero_?width|calibrat\w*|noul|readout|max_?state_?tokens|basal_?prompt)",
    re.IGNORECASE,
)

IOS_WORD_RE = re.compile(r"(?<![A-Za-z])(?:ios|iphone|ipad|iphoneos|iphonesimulator)(?![a-z])", re.IGNORECASE)
IOS_STMT_RE = re.compile(
    r"(?:\biphoneos\b|\biphonesimulator\b|\bios-arm64(?:-simulator)?\b|\bios-decision\b|"
    r"CMAKE_SYSTEM_NAME\s*=\s*[\"']?iOS[\"']?\b|\bOS64\b|\bSIMULATORARM64\b|"
    r"-mios(?:-simulator)?-version-min|--platform(?:=|\s+)ios\b|"
    r"(?:function\s+)?[A-Za-z0-9_.-]*(?<![A-Za-z])(?:ios|iphone|ipad)(?![a-z])[A-Za-z0-9_.-]*\s*(?:\(\s*\)|:))",
    re.IGNORECASE,
)
MACOS_STMT_RE = re.compile(r"(?:\bmacos\b|\bmacosx\b|\bdarwin\b|\bmacos-arm64\b|\bmacos-decision\b)", re.IGNORECASE)
MACOS_BLOCK_HEADER_RE = re.compile(
    r"^\s*(?:(?:function\s+)?[A-Za-z0-9_.-]*(?:macos|macosx|darwin)[A-Za-z0-9_.-]*\s*(?:\(\s*\)|:)|"
    r"(?:macos|macosx|darwin)[A-Za-z0-9_*|-]*\)|(?:if|elif)\b[^\n]*(?:macos|macosx|darwin))",
    re.IGNORECASE,
)
TOP_BLOCK_RESET_RE = re.compile(
    r"^(?:[A-Za-z0-9_.-]+\s*:(?!=)|(?:function\s+)?[A-Za-z0-9_.-]+\s*\(\s*\)|\}|\s*(?:else\b|elif\b|fi\b|done\b|esac\b|;;))",
)
METAL_ENABLE_PATTERNS: tuple[tuple[str, re.Pattern[str]], ...] = (
    ("GGML_METAL=ON", re.compile(r"""(?:-D|\b)GGML_METAL(?::[A-Z]+)?\s*=\s*["']?(?:ON|1|TRUE|YES)(?:["']|\b)""", re.IGNORECASE)),
    (
        "GGML_METAL_EMBED_LIBRARY=ON",
        re.compile(r"""(?:-D|\b)GGML_METAL_EMBED_LIBRARY(?::[A-Z]+)?\s*=\s*["']?(?:ON|1|TRUE|YES)(?:["']|\b)""", re.IGNORECASE),
    ),
    ("CMake set(GGML_METAL ON)", re.compile(r"""\bset\s*\(\s*GGML_METAL(?:_EMBED_LIBRARY)?\s+["']?(?:ON|1|TRUE|YES)(?:["']|\b)""", re.IGNORECASE)),
    ("JSON GGML_METAL=ON", re.compile(r"""["']GGML_METAL(?:_EMBED_LIBRARY)?["']\s*:\s*["']?(?:ON|1|TRUE|YES|true)(?:["']|\b)""", re.IGNORECASE)),
    ("ggml_metal enabled", re.compile(r"""\bggml_metal\s*:\s*["']?(?:true|on|yes|1)(?:["']|\b)""", re.IGNORECASE)),
    ("-framework Metal", re.compile(r"-framework\s+Metal(?:Kit|PerformanceShaders)?\b")),
    ("Metal.framework", re.compile(r"\bMetal(?:Kit|PerformanceShaders)?\.framework\b")),
    (".metallib", re.compile(r"\.metallib\b", re.IGNORECASE)),
)

STAMP_FORBIDDEN_FIELD_RE = re.compile(
    r"(?:os_?build|os_?version|operating_?system_?version|"
    r"app_?build|build_?number|cf_?bundle_?version|bundle_?version)",
    re.IGNORECASE,
)
ASSIGN_OP = r"(?<![=!<>])=(?!=)"
SWIFT_VAL_OP = rf"\s*(?:(?::\s*[A-Za-z_][\w.?<>]*\s*)?{ASSIGN_OP}|:)\s*"
RUNTIME_FORBIDDEN_SWIFT: tuple[tuple[str, re.Pattern[str]], ...] = (
    ("use_extra_bufts enabled", re.compile(rf"\b(?:use_extra_bufts|useExtraBufts){SWIFT_VAL_OP}true\b")),
    ("no_extra_bufts disabled", re.compile(rf"\b(?:no_extra_bufts|noExtraBufts){SWIFT_VAL_OP}false\b")),
    ("mlock enabled", re.compile(rf"\b(?:use_mlock|useMlock|mlock){SWIFT_VAL_OP}true\b")),
    ("POSIX mlock() call", re.compile(r"(?<![A-Za-z0-9_.])mlock\s*\(")),
    ("use_mmap disabled", re.compile(rf"\b(?:use_mmap|useMmap){SWIFT_VAL_OP}false\b")),
    (
        "non-MMAP load_mode",
        re.compile(rf"\b(?:load_mode|loadMode){SWIFT_VAL_OP}(?:\.(?!mmap\b)[A-Za-z_]\w*|LLAMA_LOAD_MODE_(?!MMAP\b)\w+)", re.IGNORECASE),
    ),
    ("non-MMAP LLAMA_LOAD_MODE_*", re.compile(r"\bLLAMA_LOAD_MODE_(?!MMAP\b)\w+", re.IGNORECASE)),
    (
        "weight repacking enabled",
        re.compile(
            rf"\b(?:weight_?repack\w*|repack_?weights|repackWeights|allow_?repack\w*|allowRepack\w*){SWIFT_VAL_OP}true\b",
            re.IGNORECASE,
        ),
    ),
    ("multi-sequence llama_decode (n_seq_id > 1)", re.compile(rf"\bn_seq_id\s*\[[^\]]*\]\s*{ASSIGN_OP}\s*(?:[2-9]|[1-9]\d+)\b")),
    ("multi-sequence llama_batch_init (n_seq_max > 1)", re.compile(r"\bllama_batch_init\s*\([^,]+,[^,]+,\s*(?:[2-9]|[1-9]\d+)\s*\)")),
    ("n_seq_max exceeds envelope cap of 2", re.compile(rf"\bn_seq_max{SWIFT_VAL_OP}(?:[3-9]|[1-9]\d+)\b")),
    (
        "multi-sequence llama_decode (sequencesPerDecode > 1)",
        re.compile(
            rf"\b(?:sequences_?per_?decode|max_?sequences_?per_?decode|seqs_?per_?decode|"
            rf"sequencesPerDecode|maxSequencesPerDecode|seqsPerDecode){SWIFT_VAL_OP}(?:[2-9]|[1-9]\d+)\b"
        ),
    ),
    (
        "multi-sequence llama_decode flag enabled",
        re.compile(
            rf"\b(?:allow_?multi_?seq\w*|allowMultiSeq\w*|multi_?seq\w*decode|multiSeq\w*Decode){SWIFT_VAL_OP}true\b",
            re.IGNORECASE,
        ),
    ),
)
REPACK_BUILD_FLAG_RE = re.compile(r"""(?:-D|\b)GGML_CPU_REPACK(?::[A-Z]+)?\s*=\s*["']?(?:ON|1|TRUE|YES)(?:["']|\b)""", re.IGNORECASE)

CONSUMER_IMPORT_RE = re.compile(r"^\s*(?:@[A-Za-z_]\w*(?:\([^)]*\))?\s+)*import\s+unpolar\w*", re.IGNORECASE | re.MULTILINE)
EXTRA_CONSUMER_PATTERNS: tuple[tuple[str, re.Pattern[str]], ...] = (
    ("consumer path/slug unpolar", re.compile(r"(?<![\w.-])(?:bajor/|\.\./)unpolar(?:-training)?(?![\w-])", re.IGNORECASE)),
    ("import unpolar*", CONSUMER_IMPORT_RE),
)
HF_UPLOAD_PATTERNS: tuple[tuple[str, re.Pattern[str]], ...] = (
    ("hf upload", re.compile(r"\bhf\s+upload\b", re.IGNORECASE)),
    ("huggingface-cli upload", re.compile(r"\bhuggingface-cli\s+upload\b", re.IGNORECASE)),
    (
        "huggingface_hub write API",
        re.compile(r"\b(?:HfApi\s*\(\s*\)|huggingface_hub)\.(?:upload_file|upload_folder|upload_large_folder|create_repo|create_commit)\b"),
    ),
    ("push_to_hub()", re.compile(r"\bpush_to_hub\s*\(")),
    ("git push to huggingface.co", re.compile(r"\bgit\s+push\b[^\n]*huggingface\.co\b", re.IGNORECASE)),
    (
        "curl upload to huggingface.co",
        re.compile(r"\bcurl\b[^\n]*(?:-X\s*(?:POST|PUT|PATCH)|--upload-file|-T\s|-F\s|--form\b|--data-binary\b|--data-raw\b)[^\n]*huggingface\.co\b", re.IGNORECASE),
    ),
)
EXTRA_BYPASS_PATTERNS: tuple[tuple[str, re.Pattern[str]], ...] = (
    ("git hook-bypass flag", re.compile(r"(?:^|\s)--" + r"no-verify\b")),
    ("git commit short hook-bypass flag", re.compile(r"\bgit\s+commit\b[^\n]*\s-[A-Za-z]*n[A-Za-z]*\b")),
    ("git core.hooksPath override", re.compile(r"(?:-c\s+|git\s+config\b(?!\s+--get\b)[^\n]*\s+)core\.hooksPath(?:\s*=|\s+)")),
)


class CheckResult(NamedTuple):
    errors: list[str]
    notes: list[str]


_LIB_CACHE: dict[str, Any] = {}


def load_repo_libs(repo_root: Path | None = None) -> tuple[Any, Any, Any]:
    """Import repo-local stdlib-only tools/lib modules (single source of truth)."""
    if all(k in _LIB_CACHE for k in ("git_utils", "source_checks", "governance_checks")):
        return _LIB_CACHE["git_utils"], _LIB_CACHE["source_checks"], _LIB_CACHE["governance_checks"]
    candidates: list[Path] = []
    script_parents = Path(__file__).resolve().parents
    if len(script_parents) >= 5:
        candidates.append(script_parents[4] / "tools")
    if repo_root is not None:
        candidates.append(repo_root / "tools")
    for tools_dir in candidates:
        if (tools_dir / "lib" / "source_checks.py").is_file():
            if str(tools_dir) not in sys.path:
                sys.path.insert(0, str(tools_dir))
            _LIB_CACHE["git_utils"] = importlib.import_module("lib.git_utils")
            _LIB_CACHE["source_checks"] = importlib.import_module("lib.source_checks")
            _LIB_CACHE["governance_checks"] = importlib.import_module("lib.governance_checks")
            return _LIB_CACHE["git_utils"], _LIB_CACHE["source_checks"], _LIB_CACHE["governance_checks"]
    raise RuntimeError("Could not locate repo-local tools/lib modules")


def sanitized_env(isolated_git: bool = False) -> dict[str, str]:
    env = dict(os.environ)
    for var in SCRUBBED_GIT_ENV:
        env.pop(var, None)
    if isolated_git:
        env["GIT_CONFIG_GLOBAL"] = os.devnull
        env["GIT_CONFIG_NOSYSTEM"] = "1"
    return env


def run_cmd(cmd: list[str], cwd: Path, isolated_git: bool = False) -> subprocess.CompletedProcess[str]:
    return subprocess.run(cmd, cwd=str(cwd), env=sanitized_env(isolated_git=isolated_git), capture_output=True, text=True, check=False)


def is_git_worktree(repo_root: Path) -> bool:
    return run_cmd(["git", "rev-parse", "--is-inside-work-tree"], repo_root).stdout.strip() == "true"


def list_repo_files(repo_root: Path) -> list[str]:
    """List tracked and untracked non-ignored working-tree files (excluding deleted paths and symlinks)."""
    if is_git_worktree(repo_root):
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


def list_head_files(repo_root: Path) -> list[str]:
    if not is_git_worktree(repo_root):
        return []
    proc = subprocess.run(
        ["git", "ls-tree", "-r", "--name-only", "-z", "HEAD"],
        cwd=str(repo_root), env=sanitized_env(), capture_output=True, check=False,
    )
    if proc.returncode != 0:
        return []
    return sorted(x.decode("utf-8", "replace") for x in proc.stdout.split(b"\x00") if x)


def dirty_head_paths(repo_root: Path) -> list[str]:
    """Return tracked paths whose working-tree content differs from HEAD (or was deleted in WT)."""
    if not is_git_worktree(repo_root):
        return []
    proc = subprocess.run(
        ["git", "diff", "--name-only", "--no-renames", "-z", "HEAD"],
        cwd=str(repo_root), env=sanitized_env(), capture_output=True, check=False,
    )
    if proc.returncode != 0:
        return []
    return sorted(x.decode("utf-8", "replace") for x in proc.stdout.split(b"\x00") if x)


def read_text(path: Path) -> str | None:
    try:
        raw = path.read_bytes()
    except OSError:
        return None
    return None if b"\x00" in raw else raw.decode("utf-8", errors="replace")


def read_git_blob_bytes(repo_root: Path, ref: str, rel: str) -> bytes | None:
    proc = subprocess.run(
        ["git", "show", f"{ref}:{rel}"], cwd=str(repo_root), env=sanitized_env(), capture_output=True, check=False
    )
    return proc.stdout if proc.returncode == 0 else None


def read_git_blob_text(repo_root: Path, ref: str, rel: str) -> str | None:
    raw = read_git_blob_bytes(repo_root, ref, rel)
    if raw is None or b"\x00" in raw:
        return None
    return raw.decode("utf-8", errors="replace")


def iter_text_snapshots(repo_root: Path) -> list[tuple[str, str, str]]:
    """Return (rel_path, label, text) for working-tree files plus HEAD blobs of dirty tracked files."""
    snapshots: list[tuple[str, str, str]] = []
    for rel in list_repo_files(repo_root):
        text = read_text(repo_root / rel)
        if text is not None:
            snapshots.append((rel, rel, text))
    for rel in dirty_head_paths(repo_root):
        head_text = read_git_blob_text(repo_root, "HEAD", rel)
        if head_text is not None:
            snapshots.append((rel, f"{rel} (HEAD)", head_text))
    return snapshots


def strip_swift_comments_only(text: str) -> str:
    return re.sub(r"/\*.*?\*/", lambda m: "\n" * m.group(0).count("\n"), re.sub(r"//[^\n]*", "", text), flags=re.DOTALL)


def split_yaml_workflow_jobs(text: str) -> list[tuple[str, list[tuple[int, str]]]]:
    """Extract (job_key, [(line_no, raw_line), ...]) blocks under top-level `jobs:` in workflow YAML."""
    jobs: list[tuple[str, list[tuple[int, str]]]] = []
    in_jobs = False
    jobs_indent = 0
    job_indent: int | None = None
    cur_key: str | None = None
    cur_lines: list[tuple[int, str]] = []
    for line_no, raw in enumerate(text.splitlines(), start=1):
        stripped = raw.strip()
        if not stripped or stripped.startswith("#"):
            continue
        indent = len(raw) - len(raw.lstrip(" "))
        if not in_jobs:
            if re.match(r"^jobs\s*:\s*$", stripped):
                in_jobs = True
                jobs_indent = indent
            continue
        if indent <= jobs_indent:
            break
        key_m = re.match(r"^([A-Za-z0-9_.-]+)\s*:", stripped)
        if key_m and (job_indent is None or indent == job_indent):
            if cur_key is not None:
                jobs.append((cur_key, cur_lines))
            job_indent = indent
            cur_key = key_m.group(1)
            cur_lines = [(line_no, raw)]
        elif cur_key is not None:
            cur_lines.append((line_no, raw))
    if cur_key is not None:
        jobs.append((cur_key, cur_lines))
    return jobs


def scan_yaml_workflow_jobs_ios_metal(label: str, text: str) -> list[str]:
    """Scan GitHub Actions `jobs:` blocks for Metal flags inside iOS-targeting jobs."""
    errors: list[str] = []
    for job_key, job_lines in split_yaml_workflow_jobs(text):
        job_text = "\n".join(raw for _, raw in job_lines)
        has_ios_step_name = any(
            re.match(r"^\s*-?\s*name\s*:", raw) and IOS_WORD_RE.search(raw) and not MACOS_STMT_RE.search(raw)
            for _, raw in job_lines
        )
        job_is_ios = (
            (bool(IOS_WORD_RE.search(job_key)) and not bool(MACOS_STMT_RE.search(job_key)))
            or bool(IOS_STMT_RE.search(job_text))
            or has_ios_step_name
        )
        if not job_is_ios:
            continue
        start_offset = job_lines[0][0] - 1
        for rel_ln, stmt in logical_lines(job_text):
            if MACOS_STMT_RE.search(stmt) and not IOS_WORD_RE.search(stmt):
                continue
            for pat_label, pat in METAL_ENABLE_PATTERNS:
                if pat.search(stmt):
                    msg = f"PERF-08: {label}:{start_offset + rel_ln}: iOS workflow job '{job_key}' enables '{pat_label}'"
                    if msg not in errors:
                        errors.append(msg)
    return errors


def logical_lines(text: str) -> list[tuple[int, str]]:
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
