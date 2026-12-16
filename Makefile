SHELL := /bin/sh
PYTHON ?= python3
STAGED ?= 0
BASE_SHA ?=
REF ?=
SKILLS_SOURCE ?=
# A git hook run from a worktree exports these; test fixtures that create
# their own repositories would otherwise act on this one.
HOOK_GIT_ENV_UNSET := -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE -u GIT_COMMON_DIR -u GIT_PREFIX -u GIT_OBJECT_DIRECTORY -u GIT_ALTERNATE_OBJECT_DIRECTORIES

.PHONY: help install-hooks skills-sync check-skills check-engine-docs check-fast-portable check-fast-staged check-hygiene check-format-swift check-lint-swift check-fast check-swift check test

help:
	@echo "Targets: install-hooks, skills-sync REF=<commit>, check-skills, check-engine-docs, check-fast, check-fast-portable, check-swift, check, test"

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

check-engine-docs:
	@if [ -n "$(BASE_SHA)" ]; then \
		$(PYTHON) tools/inference check-engine-docs --base "$(BASE_SHA)"; \
	else \
		$(PYTHON) tools/inference check-engine-docs; \
	fi

check-fast-portable:
	@if [ -n "$(BASE_SHA)" ]; then \
		$(PYTHON) tools/inference check-fast-portable --base "$(BASE_SHA)"; \
	else \
		$(PYTHON) tools/inference check-fast-portable; \
	fi
	@env $(HOOK_GIT_ENV_UNSET) PYTHONPATH=tools $(PYTHON) -m unittest discover -s tools/tests -p 'test_*.py'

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
	fi

check-swift: check-format-swift check-lint-swift
	@env $(HOOK_GIT_ENV_UNSET) -u BASE_SHA -u MAKEFLAGS -u MFLAGS -u MAKELEVEL -u STAGED swift build -Xswiftc -warnings-as-errors
	@env $(HOOK_GIT_ENV_UNSET) -u BASE_SHA -u MAKEFLAGS -u MFLAGS -u MAKELEVEL -u STAGED swift test -Xswiftc -warnings-as-errors

check: check-fast-portable check-hygiene check-swift

test: check
