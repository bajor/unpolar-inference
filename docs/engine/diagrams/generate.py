"""Generate the engine design diagrams for unpolar-inference docs/engine/diagrams.

Each SVG is standalone: own style block, white background, labels >= 12 px,
explicit arrowheads, presentation attributes only. Run: python3 gen_engine_svgs.py <out_dir>.
"""

from __future__ import annotations

import re
import sys
from pathlib import Path
from xml.sax.saxutils import escape

STYLE = """<style>
  .bg { fill: #ffffff; }
  .box { fill: #ffffff; stroke: #1c1b19; stroke-width: 1; }
  .wash { fill: #f6f5f2; stroke: #e4e1da; stroke-width: 1; }
  .edge { fill: none; stroke: #1c1b19; stroke-width: 1; }
  .dashed { stroke-dasharray: 4 3; }
  .label { font-family: -apple-system, 'Helvetica Neue', Helvetica, Arial, sans-serif; font-size: 13px; fill: #1c1b19; }
  .note { font-family: -apple-system, 'Helvetica Neue', Helvetica, Arial, sans-serif; font-size: 12px; fill: #6f6b64; }
  .title { font-family: -apple-system, 'Helvetica Neue', Helvetica, Arial, sans-serif; font-size: 14px; font-weight: 600; fill: #1c1b19; }
  .tip { fill: #1c1b19; }
  .hatch line { stroke: #1c1b19; stroke-width: 1; }
</style>"""


FONT = 'font-family="Helvetica, Arial, sans-serif"'
INLINE = [
    ('class="box dashed"', 'fill="#ffffff" stroke="#1c1b19" stroke-width="1" stroke-dasharray="4 3"'),
    ('class="edge dashed"', 'fill="none" stroke="#1c1b19" stroke-width="1" stroke-dasharray="4 3"'),
    ('class="wash dashed"', 'fill="#f6f5f2" stroke="#e4e1da" stroke-width="1" stroke-dasharray="4 3"'),
    ('class="box"', 'fill="#ffffff" stroke="#1c1b19" stroke-width="1"'),
    ('class="wash"', 'fill="#f6f5f2" stroke="#e4e1da" stroke-width="1"'),
    ('class="edge"', 'fill="none" stroke="#1c1b19" stroke-width="1"'),
    ('class="bg"', 'fill="#ffffff"'),
    ('class="measured"', 'fill="#cfcac0"'),
    ('class="tip"', 'fill="#1c1b19"'),
    ('class="label"', FONT + ' font-size="13" fill="#1c1b19"'),
    ('class="note"', FONT + ' font-size="12" fill="#6f6b64"'),
    ('class="title"', FONT + ' font-size="14" font-weight="600" fill="#1c1b19"'),
    ('class="hatch" ', ''),
    ('<line x1="0" y1="0" x2="0" y2="6"/>', '<line x1="0" y1="0" x2="0" y2="6" stroke="#1c1b19" stroke-width="1"/>'),
]


def inline_styles(svg: str) -> str:
    """Replace classes with presentation attributes so every SVG renderer draws the same picture."""
    svg = svg.replace(STYLE + "\n", "")
    for cls, attrs in INLINE:
        svg = svg.replace(cls, attrs)
    assert "class=" not in svg, "an unmapped class is left in the SVG"
    return svg


def _last_segment(d: str) -> tuple[tuple[float, float], tuple[float, float]]:
    """Return the last two points of a path made of absolute M, L, H and V commands."""
    points: list[tuple[float, float]] = []
    x = y = 0.0
    for cmd, a, b in re.findall(r"([MLHV])\s*(-?[\d.]+)(?:[\s,]+(-?[\d.]+))?", d):
        if cmd in "ML":
            x, y = float(a), float(b)
        elif cmd == "H":
            x = float(a)
        else:
            y = float(a)
        points.append((x, y))
    return points[-2], points[-1]


class Svg:
    def __init__(self, width: int, height: int, title: str) -> None:
        self.w, self.h, self.title = width, height, title
        self.parts: list[str] = []

    def box(self, x, y, w, h, lines, cls="box", dashed=False, note_lines=()):
        klass = cls + (" dashed" if dashed else "")
        self.parts.append(f'<rect class="{klass}" x="{x}" y="{y}" width="{w}" height="{h}" rx="6"/>')
        total = len(lines) + len(note_lines)
        line_h = 16
        top = y + h / 2 - (total - 1) * line_h / 2 + 4.5
        for i, text in enumerate(lines):
            self.text(x + w / 2, top + i * line_h, text, "label", "middle")
        for j, text in enumerate(note_lines):
            self.text(x + w / 2, top + (len(lines) + j) * line_h, text, "note", "middle")

    def text(self, x, y, text, cls="note", anchor="start"):
        self.parts.append(
            f'<text class="{cls}" x="{x}" y="{y}" text-anchor="{anchor}">{escape(text)}</text>'
        )

    def arrow(self, d, dashed=False):
        klass = "edge dashed" if dashed else "edge"
        self.parts.append(f'<path class="{klass}" d="{d}"/>')
        (px, py), (tx, ty) = _last_segment(d)
        length = ((tx - px) ** 2 + (ty - py) ** 2) ** 0.5
        ux, uy = (tx - px) / length, (ty - py) / length
        bx, by = tx - 8 * ux, ty - 8 * uy
        left = (bx - 4 * uy, by + 4 * ux)
        right = (bx + 4 * uy, by - 4 * ux)
        self.parts.append(
            f'<polygon class="tip" points="{tx:.1f},{ty:.1f} {left[0]:.1f},{left[1]:.1f} {right[0]:.1f},{right[1]:.1f}"/>'
        )

    def line(self, d, dashed=False):
        klass = "edge dashed" if dashed else "edge"
        self.parts.append(f'<path class="{klass}" d="{d}"/>')

    def raw(self, s):
        self.parts.append(s)

    def render(self) -> str:
        head = (
            f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {self.w} {self.h}" '
            f'width="{self.w}" height="{self.h}" role="img" aria-label="{escape(self.title)}">\n'
            f"<title>{escape(self.title)}</title>\n{STYLE}\n"
            f'<rect class="bg" x="0" y="0" width="{self.w}" height="{self.h}"/>\n'
        )
        return inline_styles(head + "\n".join(self.parts) + "\n</svg>\n")


def crate_layout() -> Svg:
    s = Svg(720, 314, "Engine crates and their dependencies")
    s.raw('<rect class="wash" x="10" y="30" width="400" height="230" rx="8"/>')
    s.text(90, 252, "shell and mechanism: unsafe in documented blocks")
    s.raw('<rect class="wash" x="430" y="30" width="280" height="230" rx="8"/>')
    s.text(442, 252, "pure: #![forbid(unsafe_code)], no OS API")
    s.box(24, 125, 100, 46, ["ffi"], note_lines=["the C ABI"])
    s.box(150, 125, 100, 46, ["host"], note_lines=["mmap, threads"])
    s.box(276, 70, 120, 46, ["cpu"], note_lines=["NEON kernels"])
    s.box(276, 180, 120, 46, ["metal"], note_lines=["MSL, macOS only"])
    s.box(444, 70, 140, 46, ["decision-contract"], note_lines=["one module"])
    s.box(444, 180, 140, 46, ["core"], note_lines=["GGUF, CpuRef"])
    s.box(604, 125, 96, 46, ["profile"], note_lines=["layers, meet"])
    s.arrow("M124 148 H 144")
    s.arrow("M250 140 L 270 100")
    s.arrow("M250 156 L 270 196")
    s.arrow("M396 100 L 438 192")
    s.arrow("M396 203 H 438")
    s.arrow("M584 93 L 600 134")
    s.arrow("M584 203 L 600 162")
    s.arrow("M74 125 V 18 H 514 V 64")
    s.box(24, 270, 140, 26, ["DecisionKit (Swift)"])
    s.arrow("M74 270 V 177")
    s.text(360, 308, "A -> B: crate A depends on crate B; decision-contract depends on no engine crate", "note", "middle")
    return s


def interpreters() -> Svg:
    s = Svg(720, 200, "One forward pass, three interpreters")
    s.box(10, 70, 240, 56, ["forward pass of a family"], note_lines=["written once, generic over Backend"])
    s.box(450, 10, 260, 50, ["CpuRef"], note_lines=["f32, Infallible: the oracle"])
    s.box(450, 74, 260, 50, ["StaticPlanner"], note_lines=["symbolic slots: predicted ledger"])
    s.box(450, 138, 260, 50, ["cpu, metal"], note_lines=["backend buffers: production"])
    s.arrow("M250 90 L 444 36")
    s.arrow("M250 98 H 444")
    s.arrow("M250 106 L 444 162")
    return s


def profile_meet() -> Svg:
    s = Svg(720, 330, "A target profile is the meet of six layers")
    layers = [
        "engine: read-only mmap, one sequence",
        "os/ios: Metal forbidden (PERF-08)",
        "os-version/ios-26.0: deployment target",
        "host/safari-app-extension: static, no env vars",
        "device/apple-mobile-gaming-tier: kill 180 MiB",
        "product/unpolar: 130 MB, 600 MB, 5 s, 3 questions",
    ]
    for i, text in enumerate(layers):
        y = 10 + i * 48
        s.box(10, y, 380, 36, [text])
        s.arrow(f"M390 {y + 18} L 470 150")
    s.box(476, 126, 110, 48, ["meet"], cls="wash", note_lines=["min, ∩, ∪"])
    s.box(612, 126, 100, 48, ["profile"], note_lines=["ios-decision"])
    s.arrow("M586 150 H 606")
    s.text(10, 318, "every layer only narrows; the order of layers does not change the result")
    return s


def memory_budget() -> Svg:
    s = Svg(720, 200, "Memory budget of the required configurations")

    def bar(y, label, device, limit, measured, cap, cap_text, limit_text, measured_text, headroom_text):
        x0, width = 140, 560
        scale = width / limit
        s.text(10, y + 12, label, "label")
        s.text(10, y + 28, device)
        s.raw(f'<rect class="wash" x="{x0}" y="{y}" width="{width}" height="26"/>')
        mw = measured * scale
        s.raw(f'<rect x="{x0}" y="{y}" width="{mw:.1f}" height="26" class="measured"/>')
        s.raw(f'<rect class="edge" x="{x0}" y="{y}" width="{mw:.1f}" height="26"/>')
        cx = x0 + cap * scale
        s.line(f"M{cx:.1f} {y - 8} V {y + 34}", dashed=True)
        s.text(cx, y - 12, cap_text, "note", "middle")
        s.text(x0 + width, y - 12, limit_text, "note", "end")
        s.text(x0, y + 44, measured_text)
        s.text(cx, y + 44, headroom_text, "note", "middle")

    bar(34, "iOS", "floor-mobile", 188.74, 113.13, 130, "cap 130 MB", "kernel limit 188.74 MB",
        "measured 113.13 MB", "headroom 16.87 MB")
    bar(122, "macOS", "floor-mac", 1048.6, 235.8, 730, "cap 730 MB", "handler limit 1048.6 MB",
        "measured 235.8 MB", "headroom 494.2 MB")
    s.text(360, 194, "dark: measured peak (M-2026-12-09) - vertical line: cap - bar end: limit", "note", "middle")
    return s


def model_admission() -> Svg:
    s = Svg(720, 228, "Model admission is a pure function of three inputs")
    s.box(10, 14, 200, 50, ["model manifest"], note_lines=["family, tensors, quantization"])
    s.box(10, 84, 200, 50, ["capability manifest"], note_lines=["generated by the build"])
    s.box(10, 154, 200, 50, ["target profile"], note_lines=["resolved layers and caps"])
    s.box(270, 84, 130, 50, ["admit"], cls="wash", note_lines=["pure, fails closed"])
    s.arrow("M210 39 L 264 100")
    s.arrow("M210 109 H 264")
    s.arrow("M210 179 L 264 118")
    s.box(460, 30, 140, 50, ["admitted plan"], note_lines=["ledger, kernels"])
    s.box(460, 140, 140, 50, ["refusal"], note_lines=["rule and number"])
    s.arrow("M400 100 L 454 60")
    s.arrow("M400 118 L 454 160", dashed=True)
    s.box(626, 30, 86, 50, ["device"], note_lines=["probe"], dashed=True)
    s.arrow("M600 55 H 620", dashed=True)
    s.text(10, 220, "solid: admitted - dashed: refused, or an optional step (device probe, BYOM-03)")
    return s


def hosts() -> Svg:
    s = Svg(720, 270, "Every WebExtensions host speaks one host message schema")
    s.box(10, 10, 280, 50, ["Safari on iOS/iPadOS and macOS"], note_lines=["sendNativeMessage, Swift handler"])
    s.box(10, 76, 280, 50, ["Chrome, Edge, Firefox (desktop)"], note_lines=["Rust native messaging host (outline)"], dashed=True)
    s.box(10, 142, 280, 50, ["Android app"], note_lines=["Kotlin over JNI (outline)"], dashed=True)
    s.box(10, 208, 280, 50, ["extension without a native host"], note_lines=["WebAssembly build (outline)"], dashed=True)
    s.box(340, 100, 180, 54, ["host message schema"], cls="wash", note_lines=["contract/, versioned"])
    s.box(570, 100, 140, 54, ["engine"], note_lines=["C ABI or crates"])
    for y, dashed in ((35, False), (101, True), (167, True), (233, True)):
        s.arrow(f"M290 {y} L 334 127", dashed=dashed)
    s.arrow("M520 127 H 564")
    s.text(340, 200, "solid: ships in R2 - dashed: outline, no card")
    s.text(340, 218, "Swift and Kotlin reach the engine through the C ABI;")
    s.text(340, 236, "Rust hosts use the crates directly")
    return s


def cpu_gpu_boundary() -> Svg:
    s = Svg(720, 210, "Rust drives the GPU; GPU kernels are written in MSL")
    s.raw('<rect class="wash" x="10" y="14" width="340" height="130" rx="8"/>')
    s.text(22, 34, "CPU: Rust, compiler guarantees")
    s.box(24, 52, 150, 74, ["Rust engine"], note_lines=["plan, buffers,", "arguments"])
    s.box(196, 62, 140, 54, ["Metal API"], note_lines=["unsafe, crate metal"])
    s.arrow("M174 89 H 190")
    s.line("M370 8 V 150", dashed=True)
    s.text(370, 166, "Rust's guarantees end here", "note", "middle")
    s.raw('<rect class="wash" x="390" y="14" width="320" height="130" rx="8"/>')
    s.text(402, 34, "GPU: MSL kernels")
    s.box(410, 58, 280, 62, ["matmul_q8, rms_norm, attention ..."], note_lines=["no borrow checker, no Miri"])
    s.arrow("M336 89 H 404")
    s.text(360, 196, "build: .metal sources -> Apple metal compiler -> .metallib in the package", "note", "middle")
    return s


def metal_on_ios() -> Svg:
    s = Svg(720, 150, "Linking Metal on iOS would exceed the handler cap")
    x0, width, limit = 140, 560, 200.0
    scale = width / limit
    s.text(10, 66, "iOS", "label")
    s.text(10, 82, "with Metal")
    s.raw(f'<rect class="wash" x="{x0}" y="54" width="{width}" height="26"/>')
    mw = 113.13 * scale
    s.raw(f'<rect x="{x0}" y="54" width="{mw:.1f}" height="26" class="measured"/>')
    s.raw(f'<rect class="edge" x="{x0}" y="54" width="{mw:.1f}" height="26"/>')
    s.box(x0 + mw, 54, 75 * scale, 26, ["+ Metal 74-76 MB"])
    cap = x0 + 130 * scale
    kill = x0 + 188.74 * scale
    s.line(f"M{cap:.1f} 40 V 92", dashed=True)
    s.text(cap, 32, "cap 130 MB", "note", "middle")
    s.line(f"M{kill:.1f} 22 V 92", dashed=True)
    s.text(712, 14, "kernel limit 188.74 MB", "note", "end")
    s.text(x0, 104, "today 113.13 MB")
    s.text(kill, 112, "about 187-189 MB in total", "note", "end")
    s.text(360, 140, "scale 0-200 MB; Metal charge from M-2026-11-24 (llama.cpp Metal backend)", "note", "middle")
    return s


def delivery_phases() -> Svg:
    s = Svg(720, 330, "Delivery phases of track PE")
    rows = [
        ("R1 until June 2027: llama.cpp b12110, section 34, Gate G1", False),
        ("PE-01, PE-02: design approval, empty workspace, rulebook", False),
        ("PEG-01..PEG-10, PE-12: one card per guardrail; no engine code", False),
        ("PE-03..PE-08, PE-13, PE-15: engine in bench/, parity with llama.cpp", False),
        ("PE-09..PE-11, PE-14: second runtime; owner switches profiles", False),
        ("later (outline): retire llama.cpp from shipped slices", True),
    ]
    for i, (text, dashed) in enumerate(rows):
        y = 10 + i * 52
        s.box(80, y, 560, 36, [text], dashed=dashed)
        if i:
            s.arrow(f"M360 {y - 16} V {y - 2}")
    s.text(360, 322, "each phase closes before the next; dashed: outline without a card", "note", "middle")
    return s


def coarse_abi() -> Svg:
    s = Svg(720, 200, "A coarse ABI: four calls per item")
    s.text(10, 18, "coarse (chosen)", "title")
    s.box(10, 30, 160, 48, ["RustRuntime (Swift)"])
    s.arrow("M170 54 H 404")
    s.text(287, 46, "prefill, read x3 = 4 calls per item", "note", "middle")
    s.box(410, 30, 100, 48, ["C ABI"], cls="wash")
    s.box(550, 30, 160, 48, ["whole forward pass"])
    s.arrow("M510 54 H 544")
    s.text(10, 118, "fine-grained (rejected)", "title")
    s.box(10, 130, 160, 48, ["Swift builds", "the model graph"])
    for dy in (-7, 0, 7):
        s.arrow(f"M170 {154 + dy} H 404")
    s.text(287, 140, "tensor, matmul, norm ... per layer", "note", "middle")
    s.box(410, 130, 100, 48, ["C ABI"], cls="wash")
    s.box(550, 130, 160, 48, ["single kernels"])
    s.arrow("M510 154 H 544")
    return s


def decisionkit() -> Svg:
    s = Svg(720, 240, "DecisionKit stays the product's API; engines change behind it")
    s.box(120, 10, 200, 36, ["unpolar app"])
    s.box(400, 10, 200, 36, ["Safari handler"])
    s.raw('<rect class="wash" x="20" y="70" width="680" height="76" rx="8"/>')
    s.text(32, 88, "DecisionKit (Swift package, pinned by tag)")
    s.box(40, 98, 190, 36, ["DecisionContract"])
    s.box(250, 98, 190, 36, ["ModelAdmission"])
    s.box(460, 98, 220, 36, ["DecisionEngine protocol"])
    s.arrow("M220 46 V 64")
    s.arrow("M500 46 V 64")
    s.box(330, 176, 170, 52, ["BasalRuntime"], note_lines=["llama.cpp b12110 (R1)"])
    s.box(520, 176, 180, 52, ["RustRuntime"], note_lines=["Rust engine (R2)"], dashed=True)
    s.arrow("M540 134 L 430 170")
    s.arrow("M590 134 L 610 170", dashed=True)
    s.text(20, 206, "dashed: R2")
    s.text(20, 222, "facades over decision-contract (PE-15)")
    return s


def regression_gate() -> Svg:
    s = Svg(720, 180, "ENG-03 compares with the merge base; PERF-11 checks the cap")
    s.arrow("M40 112 H 690")
    s.text(40, 136, "better")
    s.text(690, 160, "worse (time, memory)", "note", "end")
    s.raw('<rect class="wash" x="215" y="94" width="70" height="36"/>')
    s.line("M250 88 V 136")
    s.text(250, 156, "merge base +/- noise band", "note", "middle")
    s.line("M610 40 V 122", dashed=True)
    s.text(610, 32, "cap (PERF-11)", "note", "middle")
    s.raw('<circle class="box" cx="272" cy="112" r="6"/>')
    s.text(272, 66, "PR A", "label", "middle")
    s.text(272, 82, "inside the band: passes", "note", "middle")
    s.raw('<circle class="box" cx="470" cy="112" r="6"/>')
    s.text(470, 50, "PR B", "label", "middle")
    s.text(470, 66, "under the cap, worse than the base:", "note", "middle")
    s.text(470, 82, "PERF-11 passes, ENG-03 blocks", "note", "middle")
    return s


def approval_flow() -> Svg:
    s = Svg(720, 230, "Every engine PR and every release waits for the owner")
    s.text(10, 20, "engine PR (engine/**, contract/**)", "title")
    steps = ["agent push", "checks", "protected-paths", "owner approves", "ci-gate, merge"]
    for i, text in enumerate(steps):
        x = 10 + i * 142
        s.box(x, 32, 124, 46, [text], cls="wash" if i == 2 else "box")
        if i:
            s.arrow(f"M{x - 18} 55 H {x - 4}")
    s.text(10, 120, "published version", "title")
    steps = ["merge to main", "release job", "release-approval", "owner approves", "tag, upload"]
    for i, text in enumerate(steps):
        x = 10 + i * 142
        s.box(x, 132, 124, 46, [text], cls="wash" if i == 2 else "box")
        if i:
            s.arrow(f"M{x - 18} 155 H {x - 4}")
    s.text(360, 214, "grey: protected GitHub Environment; a new push starts a new run that waits again", "note", "middle")
    return s


DIAGRAMS = {
    "crate-layout.svg": crate_layout,
    "interpreters.svg": interpreters,
    "profile-meet.svg": profile_meet,
    "memory-budget.svg": memory_budget,
    "model-admission.svg": model_admission,
    "hosts.svg": hosts,
    "cpu-gpu-boundary.svg": cpu_gpu_boundary,
    "metal-on-ios.svg": metal_on_ios,
    "delivery-phases.svg": delivery_phases,
    "coarse-abi.svg": coarse_abi,
    "decisionkit.svg": decisionkit,
    "regression-gate.svg": regression_gate,
    "approval-flow.svg": approval_flow,
}


def main() -> int:
    out = Path(sys.argv[1])
    out.mkdir(parents=True, exist_ok=True)
    for name, build in DIAGRAMS.items():
        (out / name).write_text(build().render(), encoding="utf-8")
    print(f"wrote {len(DIAGRAMS)} diagrams to {out}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
