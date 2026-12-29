#!/usr/bin/env python3
"""Shared per-device advisory OS lockfile wrapper matching 017a/026a lock semantics (078-bdd A3)."""

from __future__ import annotations

import argparse
import contextlib
import fcntl
import os
import subprocess
import sys
from collections.abc import Iterator
from pathlib import Path

VALID_DEVICES: frozenset[str] = frozenset({"floor-mobile", "floor-mac"})
DEFAULT_LOCK_DIR = Path("/tmp/unpolar-device-locks")
LOCK_DIR_ENV = "UNPOLAR_DEVICE_LOCK_DIR"
LOCK_HELD_ENV = "UNPOLAR_DEVICE_LOCK_HELD"


def resolve_lock_path(device: str, lock_dir: Path | None = None) -> Path:
    """Return the canonical OS lockfile path for one physical floor device."""
    if device not in VALID_DEVICES:
        raise ValueError(f"Unsupported device '{device}'; expected one of {sorted(VALID_DEVICES)}")
    base = lock_dir if lock_dir is not None else Path(os.environ.get(LOCK_DIR_ENV, str(DEFAULT_LOCK_DIR)))
    base.mkdir(parents=True, exist_ok=True)
    return base / f"{device}.lock"


@contextlib.contextmanager
def device_lock(device: str, lock_dir: Path | None = None) -> Iterator[Path]:
    """Acquire an exclusive OS-level flock for `device` (re-entrant if already held by parent)."""
    lock_path = resolve_lock_path(device=device, lock_dir=lock_dir)
    if os.environ.get(LOCK_HELD_ENV) == device:
        yield lock_path
        return
    with lock_path.open("a+", encoding="utf-8") as handle:
        fcntl.flock(handle.fileno(), fcntl.LOCK_EX)
        prev = os.environ.get(LOCK_HELD_ENV)
        os.environ[LOCK_HELD_ENV] = device
        try:
            yield lock_path
        finally:
            if prev is None:
                os.environ.pop(LOCK_HELD_ENV, None)
            else:
                os.environ[LOCK_HELD_ENV] = prev
            fcntl.flock(handle.fileno(), fcntl.LOCK_UN)


def _parse_args(argv: list[str]) -> tuple[str, list[str]]:
    parser = argparse.ArgumentParser(
        prog="bench/qualification/device_lock.py",
        description="Acquire an exclusive per-device OS lock before running a bench/ device command.",
    )
    sub = parser.add_subparsers(dest="action", required=True)
    acq = sub.add_parser("acquire", help="Acquire exclusive device lock and run command after '--'")
    acq.add_argument("--device", choices=sorted(VALID_DEVICES), required=True)
    acq.add_argument("command", nargs=argparse.REMAINDER)

    args = parser.parse_args(argv)
    cmd = list(args.command)
    if cmd and cmd[0] == "--":
        cmd = cmd[1:]
    if not cmd:
        parser.error("missing command after '--'")
    return str(args.device), cmd


def main(argv: list[str] | None = None) -> int:
    device, command = _parse_args(sys.argv[1:] if argv is None else argv)
    with device_lock(device=device):
        return subprocess.run(command, env=dict(os.environ), check=False).returncode


if __name__ == "__main__":
    raise SystemExit(main())
