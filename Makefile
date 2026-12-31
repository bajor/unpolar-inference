SHELL := /bin/sh
PYTHON ?= python3
STAGED ?= 0
BASE_SHA ?=
REF ?=
SKILLS_SOURCE ?=
PERF_REPO ?= $(UNPOLAR_PERFORMANCE_REPO)
REPORT_COMMIT ?= HEAD
PERF_HEAD ?= HEAD
_IS_DARWIN := $(filter Darwin,$(shell (uname -s || /usr/bin/uname -s || /bin/uname -s) 2>/dev/null))
_SHOULD_OFFLOAD := $(if $(and $(_IS_DARWIN),$(strip $(UNPOLAR_LINUX_HOST)),$(if $(filter 1,$(UNPOLAR_LOCAL_ONLY)),,yes),$(if $(filter 1,$(STAGED)),,yes)),1,0)

export UNPOLAR_OFFLOAD_CMD = $(value CMD)

.PHONY: help install-hooks skills-sync check-skills gen-arch-diagram check-arch-diagram check-perf-reports check-metrics-history check-device-perf check-rel02 perf-charts check-perf-charts check-contract-version check-runtime-build check-tokenizer-parity check-tokenizer-parity-3way check-fast-portable-local check-fast-portable check-fast-staged check-hygiene check-format-swift check-lint-swift check-fast check-swift check test mac-preflight offload-check-host offload-fast offload-rust offload-cmd

help:
	@echo "Targets: install-hooks, skills-sync REF=<commit>, check-skills, gen-arch-diagram, check-arch-diagram, check-perf-reports, check-metrics-history, check-device-perf, check-rel02, perf-charts, check-perf-charts, check-contract-version, check-tokenizer-parity, check-fast, check-fast-portable, check-swift, check, test, offload-check-host, offload-fast, offload-rust, offload-cmd"

install-hooks:
	@sh tools/install-hooks.sh

skills-sync:
	@if [ -z "$(REF)" ]; then echo "Usage: make skills-sync REF=<commit-sha>" >&2; exit 1; fi
	@if [ -n "$(SKILLS_SOURCE)" ]; then \
		$(PYTHON) tools/inference skills-sync --ref "$(REF)" --source "$(SKILLS_SOURCE)"; \
	else \
		$(PYTHON) tools/inference skills-sync --ref "$(REF)"; \
	fi

# Verifies lock hashes and upstream main provenance (SKL-01). Set SKILLS_SOURCE=<local-git-repo>
# for offline local checks; ignored when CI=true so CI always verifies canonical GitHub.
check-skills:
	@if [ -n "$(SKILLS_SOURCE)" ] && [ "$${CI:-}" != "true" ]; then \
		$(PYTHON) tools/inference check-skills --verify-source --source "$(SKILLS_SOURCE)"; \
	else \
		$(PYTHON) tools/inference check-skills --verify-source; \
	fi

# Advisory/nightly architecture diagram generator and DIAG-01 drift check (ADR-0064).
# Kept out of check-fast and pre-commit by design.
gen-arch-diagram:
	@$(PYTHON) tools/inference gen-arch-diagram

check-arch-diagram:
	@$(PYTHON) tools/inference check-arch-diagram

# Advisory/weekly PERF-12 performance report check (ADR-0064 decision 16).
# Kept out of check-fast, check, .githooks/pre-push, and GitHub Actions PR builds by design.
check-perf-reports:
	@set -eu; \
	perf_repo="$(PERF_REPO)"; \
	if [ -z "$$perf_repo" ]; then \
		perf_repo="$${UNPOLAR_PERFORMANCE_REPO:-}"; \
	fi; \
	if [ -z "$$perf_repo" ]; then \
		common_dir="$$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)"; \
		if [ -n "$$common_dir" ]; then \
			perf_repo="$$(dirname "$$(dirname "$$common_dir")")/unpolar-performance"; \
		else \
			perf_repo="../unpolar-performance"; \
		fi; \
	fi; \
	if [ ! -f "$$perf_repo/scripts/check_reports.py" ]; then \
		echo "PERF-12: missing unpolar-performance checkout at '$$perf_repo' (clone https://github.com/bajor/unpolar-performance or set UNPOLAR_PERFORMANCE_REPO / PERF_REPO)." >&2; \
		exit 1; \
	fi; \
	target_sha="$$(git rev-parse --verify "$(REPORT_COMMIT)^{commit}")"; \
	$(PYTHON) "$$perf_repo/scripts/check_reports.py" --covers unpolar-inference "$$target_sha" --source .

check-metrics-history:
	@$(PYTHON) tools/inference check-metrics-history

# Commit-freshness HIST-01 + floor-device PERF-11 gate (069a, 078a).
# Kept out of host-safe local feature-PR `make check` by design (ADR-0064, ADR-0092).
check-device-perf:
	@$(PYTHON) tools/inference check-device-perf --head "$(PERF_HEAD)"

# REL-02 release-tag and binary-target integrity gate (078b, ADR-0052).
check-rel02:
	@$(PYTHON) tools/inference check-rel02 --head "$(PERF_HEAD)"

# Deterministic HIST-02 performance charts rendered from docs/measurements/history/ (078a, ADR-0052).
perf-charts check-perf-charts:
	@set -eu; \
	env -u BASE_SHA -u MAKEFLAGS -u MFLAGS -u MAKELEVEL -u STAGED swift build --disable-keychain --product perf-charts -Xswiftc -warnings-as-errors; \
	bin_dir="$$(env -u BASE_SHA -u MAKEFLAGS -u MFLAGS -u MAKELEVEL -u STAGED swift build --disable-keychain --show-bin-path)"; \
	flag=""; [ "$@" = "check-perf-charts" ] && flag="--check"; \
	"$$bin_dir/perf-charts" --repo-root . --history-dir docs/measurements/history --charts-dir docs/measurements/charts $$flag

check-contract-version:
	@if [ "$(STAGED)" = "1" ]; then \
		$(PYTHON) tools/inference check-contract-version --staged; \
	elif [ -n "$(BASE_SHA)" ]; then \
		$(PYTHON) tools/inference check-contract-version --base "$(BASE_SHA)"; \
	else \
		$(PYTHON) tools/inference check-contract-version; \
	fi

check-runtime-build:
	@$(PYTHON) tools/inference check-runtime-build --require-binaries

# TOK-01 Hugging Face Python + Swift BPE (+ mandatory 3-way llama_tokenize when MODEL_DIR/UNPOLAR_PICO_DIR set).
check-tokenizer-parity:
	@set -eu; \
	bin_dir="$$(env -u BASE_SHA -u MAKEFLAGS -u MFLAGS -u MAKELEVEL -u STAGED swift build --disable-keychain --show-bin-path)"; \
	set -- --decisions-bin "$$bin_dir/decisions"; \
	model_dir="$${MODEL_DIR:-$${UNPOLAR_PICO_DIR:-}}"; \
	if [ -n "$$model_dir" ]; then \
		set -- "$$@" --model-dir "$$model_dir" --decisions-reference-bin "$$bin_dir/decisions-reference" --require-shipped-3way; \
	fi; \
	if [ -n "$${TOK01_PYTHON:-}" ]; then \
		"$$TOK01_PYTHON" tools/inference check-tokenizer-parity "$$@"; \
	elif $(PYTHON) -c "import tokenizers" >/dev/null 2>&1; then \
		$(PYTHON) tools/inference check-tokenizer-parity "$$@"; \
	elif command -v uv >/dev/null 2>&1; then \
		uv run --offline --with-requirements tools/requirements-tok01.txt python tools/inference check-tokenizer-parity "$$@"; \
	else \
		echo "TOK-01: install tools/requirements-tok01.txt or set TOK01_PYTHON for HF parity" >&2; \
		exit 1; \
	fi

# Strict 3-way TOK-01 gate requiring MODEL_DIR/UNPOLAR_PICO_DIR (fails loudly if unset).
check-tokenizer-parity-3way:
	@set -eu; \
	model_dir="$${MODEL_DIR:-$${UNPOLAR_PICO_DIR:-}}"; \
	if [ -z "$$model_dir" ]; then \
		echo "TOK-01: check-tokenizer-parity-3way requires MODEL_DIR or UNPOLAR_PICO_DIR" >&2; \
		exit 1; \
	fi; \
	MODEL_DIR="$$model_dir" $(MAKE) check-tokenizer-parity

check-fast-portable-local:
	@if [ -n "$(BASE_SHA)" ]; then \
		$(PYTHON) tools/inference check-fast-portable --base "$(BASE_SHA)"; \
	else \
		$(PYTHON) tools/inference check-fast-portable; \
	fi
	@$(PYTHON) tools/inference check-perf-charts-portable
	@PYTHONPATH=tools $(PYTHON) -m unittest discover -s tools/tests -p 'test_*.py'

check-fast-portable:
ifeq ($(_SHOULD_OFFLOAD),1)
	@$(PYTHON) tools/rex-offload -- make check-fast-portable-local BASE_SHA="$(BASE_SHA)"
else
	@$(MAKE) check-fast-portable-local
endif

check-hygiene:
	@if [ "$(STAGED)" = "1" ]; then \
		$(PYTHON) tools/inference check-hygiene --staged; \
	elif [ -n "$(BASE_SHA)" ]; then \
		$(PYTHON) tools/inference check-hygiene --base "$(BASE_SHA)"; \
	else \
		$(PYTHON) tools/inference check-hygiene; \
	fi

check-format-swift:
	@if ! command -v xcrun >/dev/null 2>&1 || ! xcrun --find swift-format >/dev/null 2>&1; then \
		echo "FMT-01: xcrun swift-format is required on macOS hosts" >&2; exit 1; \
	fi
	@if [ -n "$(BASE_SHA)" ]; then \
		$(PYTHON) tools/inference run-swift-tool --tool swift-format --base "$(BASE_SHA)"; \
	else \
		xcrun swift-format lint --strict --configuration .swift-format --recursive Sources Tests bench/Sources Package.swift; \
	fi

check-lint-swift:
	@if ! command -v swiftlint >/dev/null 2>&1; then \
		if [ "$${GITHUB_ACTIONS:-}" = "true" ] && command -v brew >/dev/null 2>&1; then \
			HOMEBREW_NO_AUTO_UPDATE=1 brew install swiftlint; \
		else \
			echo "LINT-01: swiftlint is required on macOS hosts" >&2; exit 1; \
		fi; \
	fi
	@if [ -n "$(BASE_SHA)" ]; then \
		$(PYTHON) tools/inference run-swift-tool --tool swiftlint --base "$(BASE_SHA)"; \
	else \
		swiftlint lint --strict --config .swiftlint.yml; \
	fi

check-fast-staged:
	@$(PYTHON) tools/inference check-fast-portable --staged
	@$(PYTHON) tools/inference check-hygiene --staged
	@if [ "$$(uname -s)" = "Darwin" ]; then \
		$(MAKE) check-format-swift; \
		$(MAKE) check-lint-swift; \
	fi

check-fast: check-fast-portable check-hygiene
	@if [ "$$(uname -s)" = "Darwin" ]; then \
		$(MAKE) check-format-swift; \
		$(MAKE) check-lint-swift; \
		$(MAKE) check-perf-charts; \
	fi

check-swift: mac-preflight check-format-swift check-lint-swift
	@env -u BASE_SHA -u MAKEFLAGS -u MFLAGS -u MAKELEVEL -u STAGED swift build --disable-keychain -Xswiftc -warnings-as-errors
	@$(MAKE) check-perf-charts
	@$(PYTHON) tools/inference check-runtime-build --require-binaries
	@$(MAKE) check-tokenizer-parity
	@env -u BASE_SHA -u MAKEFLAGS -u MFLAGS -u MAKELEVEL -u STAGED swift test --disable-keychain -Xswiftc -warnings-as-errors

check: check-fast-portable check-hygiene check-swift

test: check

mac-preflight:
	@$(PYTHON) tools/rex-offload --mac-preflight

offload-check-host:
	@$(PYTHON) tools/rex-offload --check

offload-fast:
	@$(PYTHON) tools/rex-offload -- make check-fast-portable-local check-hygiene

offload-rust:
	@$(PYTHON) tools/rex-offload --cmd-env UNPOLAR_OFFLOAD_CMD

offload-cmd:
	@$(PYTHON) tools/rex-offload --cmd-env UNPOLAR_OFFLOAD_CMD
