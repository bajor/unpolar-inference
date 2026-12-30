#!/usr/bin/env python3
"""Run the complete 078 floor-mac qualifying suite in real macOS Safari + persistent ExtXPC."""

from __future__ import annotations

import argparse
import datetime as dt
import http.server
import json
import shutil
import subprocess
import sys
import threading
import time
import urllib.parse
from pathlib import Path
from typing import Any

SCRIPT_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPT_DIR.parent))

from device_lock import device_lock

LOOPBACK_HOST = "127.0.0.1"
LOOPBACK_PORT = 41975


def _cmd_output(cmd: list[str]) -> str:
    return subprocess.run(cmd, capture_output=True, text=True, check=True).stdout.strip()


def _swap_active_app(source_app: Path, active_app: Path, build_dir: Path | None = None) -> None:
    ext_rel = Path("Contents/PlugIns/MacOSMetalProbeExtension.appex")
    lsregister = (
        "/System/Library/Frameworks/CoreServices.framework/Versions/Current/"
        "Frameworks/LaunchServices.framework/Versions/Current/Support/lsregister"
    )
    if build_dir is not None:
        for variant in ("macos-metal", "macos-cpu-ref"):
            stale = build_dir / variant / "DerivedData" / "Build" / "Products" / "Release" / "MacOSMetalProbe.app"
            if stale.exists():
                subprocess.run(["pluginkit", "-r", str(stale / ext_rel)], capture_output=True, check=False)
                subprocess.run([lsregister, "-u", str(stale)], capture_output=True, check=False)
    staging_app = active_app.parent / f"{active_app.name}.staging"
    if staging_app.exists():
        shutil.rmtree(staging_app)
    active_app.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(["cp", "-cR", str(source_app), str(staging_app)], check=True)
    if active_app.exists():
        subprocess.run(["pluginkit", "-r", str(active_app / ext_rel)], capture_output=True, check=False)
        subprocess.run([lsregister, "-u", str(active_app)], capture_output=True, check=False)
        shutil.rmtree(active_app)
    staging_app.rename(active_app)
    subprocess.run(["codesign", "--verify", "--deep", "--strict", str(active_app)], check=True)
    subprocess.run([lsregister, "-f", "-R", str(active_app)], check=True)
    subprocess.run(["pluginkit", "-a", str(active_app / ext_rel)], check=True)


def _kill_xpc_only(settle_seconds: float = 1.5) -> None:
    """Terminate only ExtXPC so each case gets a fresh XPC PID without breaking Safari PlugInKit."""
    subprocess.run(["pkill", "-9", "-x", "MacOSMetalProbeExtXPC"], check=False)
    time.sleep(settle_seconds)


def _kill_xpc_and_appex(settle_seconds: float = 3.5) -> None:
    for proc_name in ("MacOSMetalProbeExtXPC", "MacOSMetalProbeExtension"):
        subprocess.run(["pkill", "-9", "-x", proc_name], check=False)
    time.sleep(settle_seconds)


def _call_safari_extension(
    *,
    command: str,
    out_path: Path,
    timeout_seconds: int = 300,
    extra_params: dict[str, str] | None = None,
) -> dict[str, Any]:
    received: dict[str, Any] = {}
    done = threading.Event()
    run_token = f"{int(time.time() * 1000)}_{command}"

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, format: str, *args: object) -> None:
            return

        def do_GET(self) -> None:
            html = (
                "<!doctype html><html><head><meta charset='utf-8'>"
                "<title>078 MacOS Qualification</title></head>"
                "<body><pre id='probe-result'>pending</pre></body></html>"
            ).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Cache-Control", "no-store")
            self.send_header("Content-Length", str(len(html)))
            self.end_headers()
            self.wfile.write(html)

        def do_POST(self) -> None:
            length = int(self.headers.get("Content-Length", "0"))
            raw = self.rfile.read(length)
            try:
                parsed = json.loads(raw.decode("utf-8"))
            except json.JSONDecodeError as exc:
                parsed = {"status": "error", "error": f"bad_json: {exc}"}
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(b'{"ok":true}')
            if self.path.startswith("/progress"):
                if isinstance(parsed, dict) and parsed.get("run_token") == run_token:
                    print(f"[progress {command}] {parsed.get('stage')}: {parsed.get('detail')}", flush=True)
                return
            if isinstance(parsed, dict) and parsed.get("run_token") != run_token:
                return
            received["payload"] = parsed
            done.set()

    class ReusableThreadingHTTPServer(http.server.ThreadingHTTPServer):
        allow_reuse_address = True

    server = ReusableThreadingHTTPServer((LOOPBACK_HOST, LOOPBACK_PORT), Handler)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()

    params = {"command": command, "timeout_seconds": str(timeout_seconds), "run_token": run_token}
    if extra_params:
        params.update(extra_params)
    url = f"http://{LOOPBACK_HOST}:{LOOPBACK_PORT}/qualify?{urllib.parse.urlencode(params)}"
    try:
        subprocess.run(["open", "-a", "Safari", url], check=True)
        if not done.wait(timeout=timeout_seconds):
            payload: dict[str, Any] = {
                "status": "error",
                "stopCondition": "watchdog_timeout",
                "error": f"Timed out after {timeout_seconds}s waiting for {command}",
            }
        else:
            payload = received.get("payload", {"status": "error", "error": "no_payload"})
    finally:
        server.shutdown()
        server.server_close()

    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    return payload


def _wait_for_extension_ping(raw_dir: Path, variant: str) -> dict[str, Any]:
    """Wait for Safari PlugInKit to bind the freshly swapped extension bundle."""
    last: dict[str, Any] = {}
    for attempt in range(1, 5):
        last = _call_safari_extension(
            command="ping",
            out_path=raw_dir / f"{variant}-00-ping.json",
            timeout_seconds=45,
        )
        if last.get("status") == "ok":
            return last
        time.sleep(3.0)
    raise RuntimeError(f"{variant} ping failed after bootstrap attempts: {last}")


def _run_qualify_fresh_pid(
    *,
    variant: str,
    run_idx: int,
    raw_dir: Path,
    n_ubatch: int,
    repetitions: int,
) -> dict[str, Any]:
    """Run one fresh-PID qualification completion via short per-shape Safari extension calls."""
    _kill_xpc_only()
    start = _call_safari_extension(
        command="qualify_start",
        out_path=raw_dir / f"{variant}-04-run-{run_idx}-start.json",
        timeout_seconds=90,
        extra_params={
            "run_index": str(run_idx),
            "n_ubatch": str(n_ubatch),
            "repetitions": str(repetitions),
            "keep_connection": "1",
        },
    )
    if start.get("status") != "ok":
        return start
    expected_pid = start.get("pid")
    print(
        f"[{variant} run {run_idx}] start ok pid={expected_pid} loadMS={start.get('loadMS')} "
        f"shader={start.get('shader_check')}",
        flush=True,
    )

    shapes: list[tuple[str, str, int, int]] = []
    for state_key in ("median_pl", "window_pl", "median_en", "window_en"):
        for q_count in (0, 1, 3, 9):
            q_reps = 2 if (variant == "cpu-ref" and q_count == 9) else repetitions
            shapes.append((state_key, "typical", q_count, q_reps))
    for q_count in (1, 3, 9):
        if variant == "cpu-ref" and q_count == 9:
            wc_reps = 1
        elif variant == "cpu-ref" and q_count == 3:
            wc_reps = 2
        else:
            wc_reps = min(3, repetitions)
        shapes.append(("window_pl", "worst_case_pl_5ans", q_count, wc_reps))

    for state_key, fixture_profile, q_count, reps in shapes:
        step = _call_safari_extension(
            command="qualify_shape",
            out_path=raw_dir / f"{variant}-04-run-{run_idx}-shape-{fixture_profile}-{state_key}-q{q_count}.json",
            timeout_seconds=120,
            extra_params={
                "state_key": state_key,
                "fixture_profile": fixture_profile,
                "question_count": str(q_count),
                "repetitions": str(reps),
                "keep_connection": "1",
            },
        )
        if step.get("status") != "ok" or step.get("pid") != expected_pid:
            return {
                "status": "error",
                "error": "shape_failed_or_pid_changed",
                "expectedPid": expected_pid,
                "step": step,
                "shape": {
                    "state_key": state_key,
                    "fixture_profile": fixture_profile,
                    "question_count": q_count,
                },
            }
        row = step.get("row") or {}
        print(
            f"[{variant} run {run_idx}] {fixture_profile} {state_key} q={q_count}: "
            f"p50={row.get('p50ItemMS')}ms p95={row.get('p95ItemMS')}ms",
            flush=True,
        )

    agree = _call_safari_extension(
        command="qualify_agreement",
        out_path=raw_dir / f"{variant}-04-run-{run_idx}-agreement.json",
        timeout_seconds=120,
        extra_params={"keep_connection": "1"},
    )
    if agree.get("status") != "ok" or agree.get("pid") != expected_pid:
        return {
            "status": "error",
            "error": "agreement_failed_or_pid_changed",
            "expectedPid": expected_pid,
            "agreement": agree,
        }

    finished = _call_safari_extension(
        command="qualify_finish",
        out_path=raw_dir / f"{variant}-04-run-{run_idx}.json",
        timeout_seconds=90,
        extra_params={"keep_connection": "1"},
    )
    if finished.get("status") == "ok" and start.get("shader_check"):
        finished["shader_check"] = start["shader_check"]
        (raw_dir / f"{variant}-04-run-{run_idx}.json").write_text(
            json.dumps(finished, indent=2, sort_keys=True) + "\n", encoding="utf-8"
        )
    print(
        f"[{variant} run {run_idx}] finish status={finished.get('status')} "
        f"pid={finished.get('pid')} peakBytes={finished.get('peakFootprintBytes')} "
        f"gpuMS={finished.get('mtlDecodeGPUTimeMS')}",
        flush=True,
    )
    return finished


def _run_variant_core(
    *,
    variant: str,
    app_path: Path,
    active_app: Path,
    raw_dir: Path,
    n_ubatch: int,
    repetitions: int,
) -> dict[str, Any]:
    _swap_active_app(app_path, active_app, build_dir=active_app.parent.parent)
    _kill_xpc_and_appex(settle_seconds=4.0)

    ping = _wait_for_extension_ping(raw_dir=raw_dir, variant=variant)
    print(f"[{variant}] ping ok pid={ping.get('pid')} appex={ping.get('appex_pid')}", flush=True)

    # Dedicated placement pass in its own fresh XPC PID (strictly isolated from timed runs, B8).
    _kill_xpc_only()
    placement = _call_safari_extension(
        command="placement_pass",
        out_path=raw_dir / f"{variant}-01-placement.json",
        timeout_seconds=120,
        extra_params={"n_ubatch": str(n_ubatch)},
    )
    if placement.get("status") != "ok":
        raise RuntimeError(f"{variant} placement_pass failed: {placement}")
    print(
        f"[{variant}] placement ok mulMatMetal={placement.get('mulMatMetal')} "
        f"mulMatCPU={placement.get('mulMatCPU')}",
        flush=True,
    )

    # Tokenizer digest mismatch refusal (B6).
    _kill_xpc_only()
    tok_mismatch = _call_safari_extension(
        command="tokenizer_mismatch",
        out_path=raw_dir / f"{variant}-02-tokenizer-mismatch.json",
        timeout_seconds=60,
    )
    print(
        f"[{variant}] tokenizer_mismatch refused={tok_mismatch.get('digestMismatchRefused')}",
        flush=True,
    )

    # State reuse agreement (B7).
    _kill_xpc_only()
    state_reuse = _call_safari_extension(
        command="state_reuse_check",
        out_path=raw_dir / f"{variant}-03-state-reuse.json",
        timeout_seconds=180,
        extra_params={"n_ubatch": str(n_ubatch)},
    )
    print(
        f"[{variant}] state_reuse status={state_reuse.get('status')} "
        f"maxDiff={state_reuse.get('maxAbsProbabilityDiff')}",
        flush=True,
    )

    # 3 consecutive fresh-PID timed completions (B2/B3/B4/B8).
    completions: list[dict[str, Any]] = []
    for run_idx in (1, 2, 3):
        run = _run_qualify_fresh_pid(
            variant=variant,
            run_idx=run_idx,
            raw_dir=raw_dir,
            n_ubatch=n_ubatch,
            repetitions=repetitions,
        )
        completions.append(run)
        if run.get("status") != "ok":
            # Stop immediately on first failure (B4: never retry).
            break

    return {
        "ping": ping,
        "placement_pass": placement,
        "tokenizer_mismatch": tok_mismatch,
        "state_reuse_check": state_reuse,
        "completions": completions,
    }


def _run_mac_lifecycle_and_pressure(
    *,
    raw_dir: Path,
    n_ubatch: int,
    idle_hold_seconds: int,
) -> dict[str, Any]:
    """Verify persistent XPC across .appex requests, 200 s wired hold, and section 33.13 pressure."""
    _kill_xpc_only(settle_seconds=2.0)

    start = _call_safari_extension(
        command="session_start",
        out_path=raw_dir / "metal-05-session-start.json",
        timeout_seconds=90,
        extra_params={"n_ubatch": str(n_ubatch), "keep_connection": "1"},
    )
    if start.get("status") != "ok":
        raise RuntimeError(f"session_start failed: {start}")

    xpc_pid = start.get("pid")
    initial_appex_pid = start.get("appex_pid")

    # Verify persistent XPC survival across independent Safari tab/extension invocations (zero cold reload).
    after_recycle = _call_safari_extension(
        command="session_sample",
        out_path=raw_dir / "metal-05-after-appex-recycle.json",
        timeout_seconds=45,
        extra_params={"elapsed_seconds": "5", "keep_connection": "1", "run_decode": "1"},
    )
    recycle_same_xpc = after_recycle.get("status") == "ok" and after_recycle.get("pid") == xpc_pid
    if not recycle_same_xpc:
        # Restart persistent session cleanly if OS tore down appex-scoped XPC on SIGKILL of .appex.
        start = _call_safari_extension(
            command="session_start",
            out_path=raw_dir / "metal-05-session-restart.json",
            timeout_seconds=90,
            extra_params={"n_ubatch": str(n_ubatch), "keep_connection": "1"},
        )
        xpc_pid = start.get("pid")

    # Section 33.13 memory-pressure probe (unprivileged macOS memory_pressure -S -l warn).
    pressure_cmd = "memory_pressure -S -l warn"
    pressure_proc = subprocess.Popen(
        ["memory_pressure", "-S", "-l", "warn"],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    time.sleep(3.0)
    during_pressure = _call_safari_extension(
        command="session_sample",
        out_path=raw_dir / "metal-05-during-pressure.json",
        timeout_seconds=60,
        extra_params={"elapsed_seconds": "10", "keep_connection": "1", "run_decode": "1"},
    )
    pressure_proc.terminate()
    try:
        pressure_stdout, pressure_stderr = pressure_proc.communicate(timeout=10)
    except subprocess.TimeoutExpired:
        pressure_proc.kill()
        pressure_stdout, pressure_stderr = pressure_proc.communicate()

    # Hold persistent session across 200 s idle window sampling wired pages.
    samples: list[dict[str, Any]] = []
    t0 = time.monotonic()
    checkpoints = [t for t in (40, 80, 120, 160, 200) if t <= idle_hold_seconds]
    if idle_hold_seconds > 0 and (not checkpoints or checkpoints[-1] < idle_hold_seconds):
        checkpoints.append(idle_hold_seconds)
    last_sample = during_pressure
    for sec in checkpoints:
        wait = sec - (time.monotonic() - t0)
        if wait > 0:
            time.sleep(wait)
        sample = _call_safari_extension(
            command="session_sample",
            out_path=raw_dir / f"metal-05-idle-{sec:03d}s.json",
            timeout_seconds=45,
            extra_params={"elapsed_seconds": str(sec), "keep_connection": "1"},
        )
        samples.append(sample)
        last_sample = sample

    unload = _call_safari_extension(
        command="session_unload",
        out_path=raw_dir / "metal-05-session-unload.json",
        timeout_seconds=45,
        extra_params={"keep_connection": "1"},
    )

    return {
        "session_start": start,
        "initial_appex_pid": initial_appex_pid,
        "after_appex_recycle": after_recycle,
        "xpc_persisted_across_appex_requests": recycle_same_xpc,
        "pressure_command": pressure_cmd,
        "pressure_stdout_excerpt": pressure_stdout.strip()[:400],
        "pressure_stderr_excerpt": pressure_stderr.strip()[:400],
        "during_pressure_sample": during_pressure,
        "idle_samples": samples,
        "last_idle_sample": last_sample,
        "session_unload": unload,
    }


def main() -> int:
    parser = argparse.ArgumentParser(prog="run_macos_qualification.py")
    parser.add_argument("--build-dir", type=Path, required=True)
    parser.add_argument("--raw-out-dir", type=Path, required=True)
    parser.add_argument("--out-json", type=Path, required=True)
    parser.add_argument("--n-ubatch", type=int, default=128)
    parser.add_argument("--repetitions", type=int, default=5)
    parser.add_argument("--idle-hold-seconds", type=int, default=200)
    parser.add_argument(
        "--reuse-metal-raw",
        action="store_true",
        help="Reuse already-captured metal-* raw JSONs in --raw-out-dir and run only cpu-ref.",
    )
    args = parser.parse_args()

    metal_app = (
        args.build_dir / "macos-metal" / "DerivedData" / "Build" / "Products" / "Release" / "MacOSMetalProbe.app"
    )
    cpu_app = (
        args.build_dir / "macos-cpu-ref" / "DerivedData" / "Build" / "Products" / "Release" / "MacOSMetalProbe.app"
    )
    active_app = args.build_dir / "active" / "MacOSMetalProbe.app"
    args.raw_out_dir.mkdir(parents=True, exist_ok=True)

    with device_lock("floor-mac"):
        power_state = _cmd_output(["pmset", "-g", "batt"])
        hw_model = _cmd_output(["sysctl", "-n", "hw.model"])
        os_ver = _cmd_output(["sw_vers", "-productVersion"])
        os_build = _cmd_output(["sw_vers", "-buildVersion"])
        xcode_ver = " ".join(_cmd_output(["xcodebuild", "-version"]).splitlines())

        if args.reuse_metal_raw:
            def _load_raw(name: str) -> dict[str, Any]:
                return json.loads((args.raw_out_dir / name).read_text(encoding="utf-8"))

            metal_core = {
                "ping": _load_raw("metal-00-ping.json"),
                "placement_pass": _load_raw("metal-01-placement.json"),
                "tokenizer_mismatch": _load_raw("metal-02-tokenizer-mismatch.json"),
                "state_reuse_check": _load_raw("metal-03-state-reuse.json"),
                "completions": [
                    _load_raw("metal-04-run-1.json"),
                    _load_raw("metal-04-run-2.json"),
                    _load_raw("metal-04-run-3.json"),
                ],
            }
            s_start = _load_raw("metal-05-session-start.json")
            after_rec = _load_raw("metal-05-after-appex-recycle.json")
            idle_files = sorted(args.raw_out_dir.glob("metal-05-idle-*.json"))
            idle_samples = [json.loads(p.read_text(encoding="utf-8")) for p in idle_files]
            lifecycle = {
                "session_start": s_start,
                "initial_appex_pid": s_start.get("appex_pid"),
                "after_appex_recycle": after_rec,
                "xpc_persisted_across_appex_requests": after_rec.get("status") == "ok"
                and after_rec.get("pid") == s_start.get("pid"),
                "pressure_command": "memory_pressure -S -l warn",
                "during_pressure_sample": _load_raw("metal-05-during-pressure.json"),
                "idle_samples": idle_samples,
                "last_idle_sample": idle_samples[-1],
                "session_unload": _load_raw("metal-05-session-unload.json"),
            }
        else:
            metal_core = _run_variant_core(
                variant="metal",
                app_path=metal_app,
                active_app=active_app,
                raw_dir=args.raw_out_dir,
                n_ubatch=args.n_ubatch,
                repetitions=args.repetitions,
            )
            lifecycle = _run_mac_lifecycle_and_pressure(
                raw_dir=args.raw_out_dir,
                n_ubatch=args.n_ubatch,
                idle_hold_seconds=args.idle_hold_seconds,
            )
        cpu_core = _run_variant_core(
            variant="cpu-ref",
            app_path=cpu_app,
            active_app=active_app,
            raw_dir=args.raw_out_dir,
            n_ubatch=args.n_ubatch,
            repetitions=args.repetitions,
        )

    summary = {
        "schema": 1,
        "source_commit": _cmd_output(["git", "-C", str(SCRIPT_DIR.parents[2]), "rev-parse", "--verify", "HEAD^{commit}"]),
        "measured_at_utc": dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "hardware_model": hw_model,
        "os_version": os_ver,
        "os_build": os_build,
        "xcode_version": xcode_ver,
        "power_state": power_state,
        "n_ubatch": args.n_ubatch,
        "repetitions": args.repetitions,
        "metal_build_provenance": (
            json.loads((args.build_dir / "macos-metal" / "build-provenance.json").read_text(encoding="utf-8"))
            if (args.build_dir / "macos-metal" / "build-provenance.json").is_file()
            else None
        ),
        "cpu_ref_build_provenance": (
            json.loads((args.build_dir / "macos-cpu-ref" / "build-provenance.json").read_text(encoding="utf-8"))
            if (args.build_dir / "macos-cpu-ref" / "build-provenance.json").is_file()
            else None
        ),
        "metal": metal_core,
        "lifecycle_and_pressure": lifecycle,
        "cpu_reference": cpu_core,
    }
    args.out_json.parent.mkdir(parents=True, exist_ok=True)
    args.out_json.write_text(json.dumps(summary, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    print(f"run_macos_qualification: DONE -> {args.out_json}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
