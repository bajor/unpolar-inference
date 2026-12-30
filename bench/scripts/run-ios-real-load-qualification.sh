#!/bin/sh
set -eu

# Reproducible 078p R1 iOS real-load Jetsam & mmap thrashing qualification runner (ADR-0072 / ADR-0085).
# Usage:
#   bench/scripts/run-ios-real-load-qualification.sh --tabs 12-15 --posts 20 --filters 3-5 \
#     [--model-dir <external-picot-dir>] [--build-dir <dir>] [--out-dir <dir>] [--skip-build]

SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname "$0")" && pwd)"
REPO_ROOT="$(CDPATH='' cd -- "$SCRIPT_DIR/../.." && pwd)"

exec python3 "$REPO_ROOT/bench/qualification/ios/run_ios_real_load_qualification.py" "$@"
