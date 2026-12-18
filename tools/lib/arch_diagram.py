"""Deterministic SwiftPM architecture diagram generator and DIAG-01 checker."""

from __future__ import annotations

import re
import xml.etree.ElementTree as ET
from dataclasses import dataclass
from pathlib import Path
from xml.sax.saxutils import escape as xml_escape

from .source_checks import PURE_CORE_ALLOWED_IMPORTS

DEFAULT_DIAGRAM_REL_PATH = "docs/diagrams/architecture.svg"

PURE_TARGET_NAMES: frozenset[str] = frozenset(
    Path(prefix.rstrip("/")).name for prefix in PURE_CORE_ALLOWED_IMPORTS
)

TARGET_CALL_KINDS: frozenset[str] = frozenset(
    {
        "target",
        "executableTarget",
        "testTarget",
        "binaryTarget",
        "systemLibrary",
        "plugin",
        "macro",
    }
)

GROUP_ORDER: tuple[str, ...] = ("pure", "effectful", "executables", "tests", "external")

GROUP_META: dict[str, tuple[str, str, str, str, str]] = {
    # key -> (title, group_fill, group_stroke, node_fill, node_stroke)
    "pure": ("Pure Core (PURE-01)", "#ecfdf5", "#047857", "#ffffff", "#059669"),
    "effectful": ("Effectful Targets", "#eff6ff", "#1d4ed8", "#ffffff", "#2563eb"),
    "executables": ("Executables & Harness", "#f5f3ff", "#6d28d9", "#ffffff", "#7c3aed"),
    "tests": ("Test Targets", "#f8fafc", "#475569", "#ffffff", "#64748b"),
    "external": ("External Dependencies", "#fffbeb", "#b45309", "#ffffff", "#d97706"),
}

NODE_WIDTH = 216
NODE_HEIGHT = 56
NODE_GAP_X = 56
GROUP_PAD_X = 28
GROUP_PAD_TOP = 38
GROUP_PAD_BOTTOM = 22
GROUP_GAP_Y = 64
CANVAS_PAD_X = 40
HEADER_HEIGHT = 68
FOOTER_HEIGHT = 54


@dataclass(frozen=True)
class SwiftTarget:
    """One SwiftPM target declared in Package.swift."""

    name: str
    kind: str
    dependencies: tuple[str, ...]
    group: str


@dataclass(frozen=True)
class ArchitectureGraph:
    """Deterministic graph of SwiftPM targets and target dependency edges."""

    package_name: str
    targets: tuple[SwiftTarget, ...]
    edges: tuple[tuple[str, str], ...]


@dataclass(frozen=True)
class _NodeBox:
    x: int
    y: int
    width: int
    height: int
    group: str


def _match_swift_string_open(text: str, pos: int) -> tuple[int, str, int] | None:
    """Return (open_len, quote_delim, hash_count) when a Swift string literal opens at pos."""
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


def _consume_interpolation(text: str, pos: int) -> int:
    """Advance past a balanced Swift string interpolation '(' ... ')' starting at '('."""
    depth = 1
    i = pos + 1
    n = len(text)
    while i < n and depth > 0:
        if _match_swift_string_open(text, i) is not None:
            _, i = _consume_swift_string(text, i)
            continue
        if text[i] == "(":
            depth += 1
        elif text[i] == ")":
            depth -= 1
        i += 1
    if depth != 0:
        raise ValueError("DIAG-01: unclosed string interpolation in Package.swift")
    return i


def _consume_swift_string(text: str, pos: int) -> tuple[str, int]:
    """Consume one Swift string literal starting at pos and return (raw_literal, next_index)."""
    opened = _match_swift_string_open(text, pos)
    if opened is None:
        raise ValueError(f"Expected Swift string literal at offset {pos}")
    open_len, quote_delim, hashes = opened
    interp_open = "\\" + ("#" * hashes) + "("
    escape_prefix = "\\" + ("#" * hashes)
    close_token = quote_delim + ("#" * hashes)
    i = pos + open_len
    n = len(text)
    while i < n:
        if quote_delim == '"' and text[i] == "\n":
            raise ValueError("DIAG-01: unclosed single-line Swift string literal in Package.swift")
        if text.startswith(interp_open, i):
            i = _consume_interpolation(text, i + len(interp_open) - 1)
            continue
        if text.startswith(escape_prefix, i) and i + len(escape_prefix) < n:
            i += len(escape_prefix) + 1
            continue
        if text.startswith(close_token, i):
            end = i + len(close_token)
            return text[pos:end], end
        i += 1
    raise ValueError("DIAG-01: unclosed Swift string literal in Package.swift")


def _advance_block_comment(text: str, pos: int, depth: int, out: list[str]) -> tuple[int, int]:
    ch = text[pos]
    nxt = text[pos + 1] if pos + 1 < len(text) else ""
    if ch == "/" and nxt == "*":
        return pos + 2, depth + 1
    if ch == "*" and nxt == "/":
        return pos + 2, depth - 1
    out.append("\n" if ch == "\n" else " ")
    return pos + 1, depth


def _strip_swift_comments(text: str) -> str:
    """Strip Swift // and nested /* ... */ comments while preserving string literals."""
    out: list[str] = []
    i = 0
    n = len(text)
    block_depth = 0
    while i < n:
        if block_depth > 0:
            i, block_depth = _advance_block_comment(text, i, block_depth, out)
            continue
        ch = text[i]
        nxt = text[i + 1] if i + 1 < n else ""
        if ch == "/" and nxt == "/":
            nl = text.find("\n", i)
            i = n if nl == -1 else nl
            continue
        if ch == "/" and nxt == "*":
            block_depth = 1
            i += 2
            continue
        if _match_swift_string_open(text, i) is not None:
            literal, i = _consume_swift_string(text, i)
            out.append(literal)
            continue
        out.append(ch)
        i += 1
    if block_depth > 0:
        raise ValueError("DIAG-01: unclosed block comment in Package.swift")
    return "".join(out)


def _find_matching(text: str, open_idx: int, open_ch: str, close_ch: str) -> int:
    """Return index of matching close_ch for open_ch at open_idx, skipping Swift strings."""
    if open_idx >= len(text) or text[open_idx] != open_ch:
        raise ValueError(f"DIAG-01: expected '{open_ch}' at offset {open_idx} in Package.swift")
    depth = 0
    i = open_idx
    n = len(text)
    while i < n:
        if _match_swift_string_open(text, i) is not None:
            _, i = _consume_swift_string(text, i)
            continue
        ch = text[i]
        if ch == open_ch:
            depth += 1
        elif ch == close_ch:
            depth -= 1
            if depth == 0:
                return i
        i += 1
    raise ValueError(f"DIAG-01: unmatched '{open_ch}' in Package.swift")


def _split_top_level(text: str, sep: str = ",") -> list[str]:
    """Split text by sep at delimiter depth 0, respecting (), [], {}, and Swift strings."""
    parts: list[str] = []
    start = 0
    depth = 0
    i = 0
    n = len(text)
    while i < n:
        if _match_swift_string_open(text, i) is not None:
            _, i = _consume_swift_string(text, i)
            continue
        ch = text[i]
        if ch in "([{":
            depth += 1
        elif ch in ")]}":
            depth -= 1
            if depth < 0:
                raise ValueError("DIAG-01: unbalanced closing delimiter in Package.swift")
        elif ch == sep and depth == 0:
            segment = text[start:i].strip()
            if segment:
                parts.append(segment)
            start = i + 1
        i += 1
    if depth != 0:
        raise ValueError("DIAG-01: unbalanced delimiters in Package.swift")
    tail = text[start:].strip()
    if tail:
        parts.append(tail)
    return parts


def _decode_swift_string(expr: str) -> str:
    """Extract the string value from a Swift string literal expression."""
    stripped = expr.strip()
    opened = _match_swift_string_open(stripped, 0)
    if opened is None:
        raise ValueError(f"DIAG-01: expected Swift string literal, got {stripped!r}")
    literal, end_idx = _consume_swift_string(stripped, 0)
    if stripped[end_idx:].strip():
        raise ValueError(f"DIAG-01: unexpected trailing tokens after string literal: {stripped!r}")
    open_len, quote_delim, hashes = opened
    close_len = len(quote_delim) + hashes
    inner = literal[open_len : len(literal) - close_len]
    if hashes > 0:
        return inner
    return inner.replace('\\"', '"').replace("\\\\", "\\")


def _extract_named_arg(args: list[str], label: str) -> str | None:
    """Return value expression for top-level named argument `label: <value>`."""
    prefix_re = re.compile(rf"^{re.escape(label)}\s*:(.*)$", re.DOTALL)
    for arg in args:
        match = prefix_re.match(arg.strip())
        if match:
            return match.group(1).strip()
    return None


def _extract_bracket_items(array_expr: str) -> list[str]:
    """Return top-level items inside a Swift `[ ... ]` array expression."""
    stripped = array_expr.strip()
    if not stripped.startswith("["):
        raise ValueError(f"DIAG-01: expected '[' array literal in Package.swift, got {stripped[:24]!r}")
    close_idx = _find_matching(stripped, 0, "[", "]")
    if stripped[close_idx + 1 :].strip():
        raise ValueError("DIAG-01: unexpected trailing tokens after array literal in Package.swift")
    return _split_top_level(stripped[1:close_idx])


def _parse_dependency_item(item: str) -> str:
    """Extract target or product dependency name from one Package.swift dependency entry."""
    stripped = item.strip()
    if _match_swift_string_open(stripped, 0) is not None:
        return _decode_swift_string(stripped)
    call_match = re.match(r"^\.\s*(target|byName|product)\s*\(", stripped)
    if call_match:
        open_idx = stripped.index("(", call_match.start())
        close_idx = _find_matching(stripped, open_idx, "(", ")")
        call_args = _split_top_level(stripped[open_idx + 1 : close_idx])
        name_expr = _extract_named_arg(call_args, "name")
        if name_expr is None:
            raise ValueError(f"DIAG-01: dependency call missing name: {stripped!r}")
        return _decode_swift_string(name_expr)
    raise ValueError(f"DIAG-01: unsupported dependency syntax in Package.swift: {stripped!r}")


def _classify_target_group(name: str, kind: str) -> str:
    if name in PURE_TARGET_NAMES:
        return "pure"
    if kind == "executableTarget":
        return "executables"
    if kind == "testTarget":
        return "tests"
    return "effectful"


def _parse_target_entry(item: str) -> SwiftTarget:
    """Parse one target declaration element inside Package(targets: [...])."""
    stripped = item.strip()
    match = re.match(r"^\.\s*([A-Za-z_]\w*)\s*\(", stripped)
    if not match:
        raise ValueError(f"DIAG-01: unsupported target entry in Package.swift: {stripped[:40]!r}")
    kind = match.group(1)
    if kind not in TARGET_CALL_KINDS:
        raise ValueError(f"DIAG-01: unsupported SwiftPM target kind '.{kind}' in Package.swift")
    open_idx = stripped.index("(", match.start())
    close_idx = _find_matching(stripped, open_idx, "(", ")")
    args = _split_top_level(stripped[open_idx + 1 : close_idx])

    name_expr = _extract_named_arg(args, "name")
    if name_expr is None:
        raise ValueError(f"DIAG-01: target '.{kind}' is missing required 'name:' argument")
    name = _decode_swift_string(name_expr)
    if not name:
        raise ValueError(f"DIAG-01: target '.{kind}' has an empty name in Package.swift")

    deps_expr = _extract_named_arg(args, "dependencies")
    deps: list[str] = []
    if deps_expr is not None:
        deps = sorted({_parse_dependency_item(dep) for dep in _extract_bracket_items(deps_expr)})

    return SwiftTarget(
        name=name,
        kind=kind,
        dependencies=tuple(deps),
        group=_classify_target_group(name, kind),
    )


def _find_package_call_open_paren(clean: str) -> int:
    """Find the '(' of the Package(...) call outside Swift string literals."""
    i = 0
    n = len(clean)
    while i < n:
        if _match_swift_string_open(clean, i) is not None:
            _, i = _consume_swift_string(clean, i)
            continue
        if clean.startswith("Package", i):
            prev_ok = i == 0 or not (clean[i - 1].isalnum() or clean[i - 1] == "_")
            after = i + len("Package")
            if prev_ok and (after == n or not (clean[after].isalnum() or clean[after] == "_")):
                j = after
                while j < n and clean[j].isspace():
                    j += 1
                if j < n and clean[j] == "(":
                    return j
        i += 1
    raise ValueError("DIAG-01: Package(...) declaration not found in Package.swift")


def parse_package_manifest(manifest_text: str) -> ArchitectureGraph:
    """Parse Package.swift into a deterministically ordered ArchitectureGraph."""
    clean = _strip_swift_comments(manifest_text)
    open_idx = _find_package_call_open_paren(clean)
    close_idx = _find_matching(clean, open_idx, "(", ")")
    pkg_args = _split_top_level(clean[open_idx + 1 : close_idx])

    name_expr = _extract_named_arg(pkg_args, "name")
    package_name = _decode_swift_string(name_expr) if name_expr is not None else "Package"

    targets_expr = _extract_named_arg(pkg_args, "targets")
    if targets_expr is None:
        raise ValueError("DIAG-01: Package(...) is missing 'targets:' in Package.swift")

    parsed: list[SwiftTarget] = []
    seen_names: set[str] = set()
    for entry in _extract_bracket_items(targets_expr):
        target = _parse_target_entry(entry)
        if target.name in seen_names:
            raise ValueError(f"DIAG-01: duplicate SwiftPM target '{target.name}' in Package.swift")
        seen_names.add(target.name)
        parsed.append(target)

    if not parsed:
        raise ValueError("DIAG-01: Package.swift declares zero SwiftPM targets")

    group_rank = {key: idx for idx, key in enumerate(GROUP_ORDER)}
    ordered_targets = tuple(sorted(parsed, key=lambda t: (group_rank[t.group], t.name)))
    edges = tuple(sorted((t.name, dep) for t in ordered_targets for dep in t.dependencies))
    return ArchitectureGraph(package_name=package_name, targets=ordered_targets, edges=edges)


def _group_buckets(graph: ArchitectureGraph) -> list[tuple[str, list[SwiftTarget]]]:
    """Return non-empty target groups in fixed deterministic GROUP_ORDER."""
    declared_names = {t.name for t in graph.targets}
    external_names = sorted({dst for _, dst in graph.edges if dst not in declared_names})
    buckets: dict[str, list[SwiftTarget]] = {key: [] for key in GROUP_ORDER}
    for target in graph.targets:
        buckets[target.group].append(target)
    for ext in external_names:
        buckets["external"].append(
            SwiftTarget(name=ext, kind="external", dependencies=(), group="external")
        )
    return [(key, buckets[key]) for key in GROUP_ORDER if buckets[key]]


def _compute_layout(
    buckets: list[tuple[str, list[SwiftTarget]]],
) -> tuple[int, int, dict[str, tuple[int, int, int, int]], dict[str, _NodeBox]]:
    """Compute integer canvas dimensions, group rectangles, and target node boxes."""
    max_nodes = max(len(items) for _, items in buckets)
    inner_width = max(
        560,
        max_nodes * NODE_WIDTH + max(0, max_nodes - 1) * NODE_GAP_X + 2 * GROUP_PAD_X,
    )
    canvas_width = inner_width + 2 * CANVAS_PAD_X
    group_height = GROUP_PAD_TOP + NODE_HEIGHT + GROUP_PAD_BOTTOM

    group_rects: dict[str, tuple[int, int, int, int]] = {}
    node_boxes: dict[str, _NodeBox] = {}
    cur_y = HEADER_HEIGHT
    for key, items in buckets:
        group_rects[key] = (CANVAS_PAD_X, cur_y, inner_width, group_height)
        row_width = len(items) * NODE_WIDTH + max(0, len(items) - 1) * NODE_GAP_X
        start_x = CANVAS_PAD_X + (inner_width - row_width) // 2
        node_y = cur_y + GROUP_PAD_TOP
        for idx, target in enumerate(items):
            node_x = start_x + idx * (NODE_WIDTH + NODE_GAP_X)
            node_boxes[target.name] = _NodeBox(
                x=node_x, y=node_y, width=NODE_WIDTH, height=NODE_HEIGHT, group=key
            )
        cur_y += group_height + GROUP_GAP_Y

    canvas_height = cur_y - GROUP_GAP_Y + FOOTER_HEIGHT
    return canvas_width, canvas_height, group_rects, node_boxes


def _render_edge_path(
    src_box: _NodeBox,
    dst_box: _NodeBox,
    out_slot: int,
    out_total: int,
    in_slot: int,
    in_total: int,
) -> str:
    """Compute a deterministic SVG path connecting dependent src_box to dependency dst_box."""
    if src_box.y == dst_box.y:
        if abs(src_box.x - dst_box.x) > NODE_WIDTH + NODE_GAP_X:
            x1 = src_box.x + (src_box.width * (out_slot + 1)) // (out_total + 1)
            x2 = dst_box.x + (dst_box.width * (in_slot + 1)) // (in_total + 1)
            y_base = src_box.y + src_box.height
            y_arc = y_base + 18
            return f"M {x1} {y_base} C {x1} {y_arc}, {x2} {y_arc}, {x2} {y_base}"
        if src_box.x > dst_box.x:
            x1, x2 = src_box.x, dst_box.x + dst_box.width
        else:
            x1, x2 = src_box.x + src_box.width, dst_box.x
        y = src_box.y + src_box.height // 2
        return f"M {x1} {y} L {x2} {y}"

    x1 = src_box.x + (src_box.width * (out_slot + 1)) // (out_total + 1)
    x2 = dst_box.x + (dst_box.width * (in_slot + 1)) // (in_total + 1)
    if src_box.y > dst_box.y:
        y1 = src_box.y
        y2 = dst_box.y + dst_box.height
    else:
        y1 = src_box.y + src_box.height
        y2 = dst_box.y
    mid_y = (y1 + y2) // 2
    return f"M {x1} {y1} C {x1} {mid_y}, {x2} {mid_y}, {x2} {y2}"


def _xml_attr(value: str) -> str:
    return xml_escape(value, {'"': "&quot;"})


def _render_edges_svg(edges: tuple[tuple[str, str], ...], boxes: dict[str, _NodeBox]) -> list[str]:
    """Render deterministic SVG <path> elements for all target dependency edges."""
    out_edges: dict[str, list[str]] = {}
    in_edges: dict[str, list[str]] = {}
    for src, dst in edges:
        out_edges.setdefault(src, []).append(dst)
        in_edges.setdefault(dst, []).append(src)

    lines = ['  <g id="edges" fill="none" stroke="#475569" stroke-width="1.6">']
    for src, dst in edges:
        src_box = boxes[src]
        dst_box = boxes[dst]
        out_list = out_edges[src]
        in_list = in_edges[dst]
        d = _render_edge_path(
            src_box,
            dst_box,
            out_slot=out_list.index(dst),
            out_total=len(out_list),
            in_slot=in_list.index(src),
            in_total=len(in_list),
        )
        lines.append(
            f'    <path class="edge" data-from="{_xml_attr(src)}" data-to="{_xml_attr(dst)}" '
            f'd="{d}" marker-end="url(#arrow)" />'
        )
    lines.append("  </g>")
    return lines


def _render_target_svg(target: SwiftTarget, box: _NodeBox, n_fill: str, n_stroke: str) -> list[str]:
    """Render one SwiftPM target box inside its architectural group."""
    cx = box.x + box.width // 2
    return [
        (
            f'    <g class="target" id="target-{_xml_attr(target.name)}" '
            f'data-target="{_xml_attr(target.name)}" data-kind="{_xml_attr(target.kind)}" '
            f'data-group="{box.group}">'
        ),
        (
            f'      <rect x="{box.x}" y="{box.y}" width="{box.width}" height="{box.height}" '
            f'rx="8" fill="{n_fill}" stroke="{n_stroke}" stroke-width="1.6" />'
        ),
        (
            f'      <text x="{cx}" y="{box.y + 24}" text-anchor="middle" font-size="14" '
            f'font-weight="600" fill="#0f172a">{xml_escape(target.name)}</text>'
        ),
        (
            f'      <text x="{cx}" y="{box.y + 42}" text-anchor="middle" font-size="11" '
            f'fill="#475569">.{xml_escape(target.kind)}</text>'
        ),
        "    </g>",
    ]


def _render_group_svg(
    key: str,
    targets: list[SwiftTarget],
    rect: tuple[int, int, int, int],
    boxes: dict[str, _NodeBox],
) -> list[str]:
    """Render one architectural layer group and its target nodes."""
    title, g_fill, g_stroke, n_fill, n_stroke = GROUP_META[key]
    gx, gy, gw, gh = rect
    gate_attr = ' data-gate="PURE-01"' if key == "pure" else ""
    lines = [
        f'  <g id="group-{key}" data-group="{key}"{gate_attr}>',
        (
            f'    <rect x="{gx}" y="{gy}" width="{gw}" height="{gh}" rx="12" '
            f'fill="{g_fill}" stroke="{g_stroke}" stroke-width="1.8" />'
        ),
        (
            f'    <text x="{gx + 16}" y="{gy + 24}" font-size="13" font-weight="700" '
            f'fill="{g_stroke}">{xml_escape(title)}</text>'
        ),
    ]
    for target in targets:
        lines.extend(_render_target_svg(target, boxes[target.name], n_fill, n_stroke))
    lines.append("  </g>")
    return lines


def render_architecture_svg(graph: ArchitectureGraph) -> str:
    """Render an ArchitectureGraph into deterministic standalone SVG XML (no timestamps)."""
    buckets = _group_buckets(graph)
    width, height, group_rects, boxes = _compute_layout(buckets)

    lines = [
        '<?xml version="1.0" encoding="UTF-8"?>',
        (
            f'<svg xmlns="http://www.w3.org/2000/svg" width="{width}" height="{height}" '
            f'viewBox="0 0 {width} {height}" role="img" '
            f'aria-label="{_xml_attr(graph.package_name)} SwiftPM architecture diagram">'
        ),
        "  <defs>",
        (
            '    <marker id="arrow" viewBox="0 0 10 10" refX="9" refY="5" '
            'markerWidth="7" markerHeight="7" orient="auto-start-reverse">'
        ),
        '      <path d="M 0 1 L 10 5 L 0 9 z" fill="#475569" />',
        "    </marker>",
        "  </defs>",
        "  <style>",
        "    text { font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', Helvetica, Arial, sans-serif; }",
        "  </style>",
        f'  <rect x="0" y="0" width="{width}" height="{height}" fill="#ffffff" />',
        (
            f'  <text x="{CANVAS_PAD_X}" y="34" font-size="18" font-weight="700" fill="#0f172a">'
            f"{xml_escape(graph.package_name)} — SwiftPM Target Architecture</text>"
        ),
        (
            f'  <text x="{CANVAS_PAD_X}" y="54" font-size="12" fill="#475569">'
            "Generated from Package.swift (DIAG-01; do not hand-edit)</text>"
        ),
    ]
    for key, targets in buckets:
        lines.extend(_render_group_svg(key, targets, group_rects[key], boxes))
    lines.extend(_render_edges_svg(graph.edges, boxes))
    lines.append(
        f'  <text x="{CANVAS_PAD_X}" y="{height - 18}" font-size="11" fill="#64748b">'
        "Legend: Arrow A -&gt; B means target A depends on target B. "
        "Pure Core (PURE-01) holds immutable value-only targets.</text>"
    )
    lines.append("</svg>")
    return "\n".join(lines) + "\n"


def render_repo_architecture_svg(root: Path) -> str:
    """Read root/Package.swift and render its deterministic SVG diagram."""
    manifest_path = root / "Package.swift"
    if not manifest_path.is_file():
        raise ValueError("DIAG-01: Package.swift is missing at repository root")
    graph = parse_package_manifest(manifest_path.read_text(encoding="utf-8"))
    return render_architecture_svg(graph)


def write_architecture_diagram(root: Path, output_rel: str = DEFAULT_DIAGRAM_REL_PATH) -> Path:
    """Generate and write docs/diagrams/architecture.svg deterministically."""
    svg_text = render_repo_architecture_svg(root)
    output_path = root / output_rel
    if output_path.is_symlink():
        raise ValueError(f"DIAG-01: {output_rel} must be a regular file, not a symlink")
    output_path.parent.mkdir(parents=True, exist_ok=True)
    output_path.write_bytes(svg_text.encode("utf-8"))
    return output_path


def _extract_svg_summary(svg_bytes: bytes) -> tuple[set[str], set[tuple[str, str]]] | None:
    """Best-effort extraction of target names and edges from an SVG for drift diagnostics."""
    try:
        root_el = ET.fromstring(svg_bytes)
    except ET.ParseError:
        return None
    targets = {
        el.attrib["data-target"]
        for el in root_el.iter()
        if "data-target" in el.attrib
    }
    edges = {
        (el.attrib["data-from"], el.attrib["data-to"])
        for el in root_el.iter()
        if "data-from" in el.attrib and "data-to" in el.attrib
    }
    return targets, edges


def _describe_drift(committed: bytes, fresh: bytes) -> str:
    """Return a concise human-readable reason why committed SVG differs from fresh render."""
    old_summary = _extract_svg_summary(committed)
    new_summary = _extract_svg_summary(fresh)
    if old_summary is None or new_summary is None:
        return "committed SVG differs from fresh render (invalid or hand-edited XML)"
    old_targets, old_edges = old_summary
    new_targets, new_edges = new_summary
    notes: list[str] = []
    added_targets = sorted(new_targets - old_targets)
    removed_targets = sorted(old_targets - new_targets)
    added_edges = sorted(new_edges - old_edges)
    removed_edges = sorted(old_edges - new_edges)
    if added_targets:
        notes.append(f"added targets: {', '.join(added_targets)}")
    if removed_targets:
        notes.append(f"removed targets: {', '.join(removed_targets)}")
    if added_edges:
        notes.append("added dependencies: " + ", ".join(f"{a}->{b}" for a, b in added_edges))
    if removed_edges:
        notes.append("removed dependencies: " + ", ".join(f"{a}->{b}" for a, b in removed_edges))
    if not notes:
        return "SVG contents differ from fresh render (hand-edited or formatting drift)"
    return "; ".join(notes)


def check_architecture_diagram(root: Path, diagram_rel: str = DEFAULT_DIAGRAM_REL_PATH) -> list[str]:
    """Verify committed docs/diagrams/architecture.svg equals a fresh render of Package.swift."""
    try:
        fresh_bytes = render_repo_architecture_svg(root).encode("utf-8")
    except ValueError as exc:
        return [str(exc)]

    diagram_path = root / diagram_rel
    if diagram_path.is_symlink():
        return [f"DIAG-01: {diagram_rel} must be a regular file, not a symlink"]
    if not diagram_path.is_file():
        return [
            f"DIAG-01: {diagram_rel} is missing; run 'make gen-arch-diagram' to generate it"
        ]

    committed_bytes = diagram_path.read_bytes()
    if committed_bytes != fresh_bytes:
        reason = _describe_drift(committed_bytes, fresh_bytes)
        return [
            (
                f"DIAG-01: {diagram_rel} is out of date with Package.swift ({reason}); "
                "run 'make gen-arch-diagram' and commit the regenerated file"
            )
        ]
    return []
