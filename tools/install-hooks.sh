#!/bin/sh
set -eu

REPO_ROOT="$(git rev-parse --show-toplevel)"
GIT_COMMON_DIR="$(git rev-parse --git-common-dir)"
HOOKS_DIR="$GIT_COMMON_DIR/hooks"

if [ "$(git config --get core.hooksPath 2>/dev/null || true)" = ".githooks" ]; then
  echo "ERROR: core.hooksPath must never be set to .githooks; run 'git config --unset core.hooksPath' first." >&2
  exit 1
fi

mkdir -p "$HOOKS_DIR"

cat > "$HOOKS_DIR/pre-commit" <<'EOF'
#!/bin/sh
set -eu

REPO_ROOT="$(git rev-parse --show-toplevel)"
if [ -x "$REPO_ROOT/.githooks/pre-commit" ]; then
  exec "$REPO_ROOT/.githooks/pre-commit" "$@"
fi
EOF
chmod +x "$HOOKS_DIR/pre-commit"

write_pre_push_wrapper() {
  target_path="$1"
  cat > "$target_path" <<'EOF'
#!/bin/sh
set -eu

REPO_ROOT="$(git rev-parse --show-toplevel)"
if [ -x "$REPO_ROOT/.githooks/pre-push" ]; then
  UNPOLAR_HOOK_NO_CHAIN=1 "$REPO_ROOT/.githooks/pre-push" "$@"
fi

if [ -z "${ENTIRE_CHAINING_PRE_PUSH:-}" ] && [ $# -ge 1 ] && command -v entire >/dev/null 2>&1; then
  entire hooks git pre-push "$1"
fi
EOF
  chmod +x "$target_path"
}

if [ -f "$HOOKS_DIR/pre-push" ] && grep -q '^# Entire CLI hooks' "$HOOKS_DIR/pre-push" 2>/dev/null; then
  write_pre_push_wrapper "$HOOKS_DIR/pre-push.pre-entire"
  echo "Installed pre-commit and chained pre-push.pre-entire wrapper under $HOOKS_DIR"
else
  write_pre_push_wrapper "$HOOKS_DIR/pre-push"
  echo "Installed pre-commit and pre-push wrappers under $HOOKS_DIR"
fi
