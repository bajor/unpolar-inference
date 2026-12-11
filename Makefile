SHELL := /bin/sh
PYTHON ?= python3
STAGED ?= 0
REF ?=
SKILLS_SOURCE ?=

.PHONY: help install-hooks skills-sync check-skills check-fast-portable check-fast-staged check-hygiene check-format-swift check-lint-swift check-fast check-swift check test

help:
	@echo "Targets: install-hooks, skills-sync REF=<commit>, check-skills, check-fast, check-fast-portable, check-swift, check, test"

install-hooks:
	@sh tools/install-hooks.sh

skills-sync:
	@if [ -z "$(REF)" ]; then echo "Usage: make skills-sync REF=<commit-sha>" >&2; exit 1; fi
	@if [ -n "$(SKILLS_SOURCE)" ]; then \
		$(PYTHON) tools/inference skills-sync --ref "$(REF)" --source "$(SKILLS_SOURCE)"; \
	else \
		$(PYTHON) tools/inference skills-sync --ref "$(REF)"; \
	fi

check-skills:
	@$(PYTHON) tools/inference check-skills

check-fast-portable:
	@$(PYTHON) tools/inference check-fast-portable

check-hygiene:
	@if [ "$(STAGED)" = "1" ]; then \
		$(PYTHON) tools/inference check-hygiene --staged; \
	else \
		$(PYTHON) tools/inference check-hygiene; \
	fi

check-format-swift:
	@if command -v xcrun >/dev/null 2>&1 && xcrun --find swift-format >/dev/null 2>&1; then \
		xcrun swift-format lint --strict --configuration .swift-format --recursive Sources Tests bench/Sources Package.swift; \
	else \
		echo "FMT-01: xcrun swift-format is required on macOS hosts" >&2; exit 1; \
	fi

check-lint-swift:
	@if ! command -v swiftlint >/dev/null 2>&1; then \
		if [ "$${BUILDKITE:-}" = "true" ] && command -v brew >/dev/null 2>&1; then \
			HOMEBREW_NO_AUTO_UPDATE=1 brew install swiftlint; \
		else \
			echo "LINT-01: swiftlint is required on macOS hosts" >&2; exit 1; \
		fi; \
	fi
	@swiftlint lint --strict --config .swiftlint.yml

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
	fi

check-swift: check-format-swift check-lint-swift
	@swift build -Xswiftc -warnings-as-errors
	@swift test -Xswiftc -warnings-as-errors

check: check-fast-portable check-hygiene check-swift

test: check
