#!/usr/bin/env bash
# run_tests.sh: Project-agnostic test runner for tasks and worktrees.
# Resolution order:
#   1. Target repo's own ./run_tests.sh (at repo root)
#   2. TEST_CMD environment variable
#   3. Auto-detected test runner (Node, Python/pytest, Go, Rust, Make)
set -uo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(git rev-parse --show-toplevel 2>/dev/null || dirname "$DIR")"

# 1. Delegate to target repository's own run_tests.sh if present
if [ -f "$ROOT/run_tests.sh" ] && [ "$ROOT/run_tests.sh" != "$DIR/run_tests.sh" ] && [ -x "$ROOT/run_tests.sh" ]; then
  exec "$ROOT/run_tests.sh" "$@"
fi

# 2. Honor explicit TEST_CMD override
if [ -n "${TEST_CMD:-}" ]; then
  cd "$ROOT" && exec bash -c "$TEST_CMD"
fi

# 3. Auto-detect common stacks
if [ -f "$ROOT/package.json" ]; then
  if [ $# -gt 0 ]; then
    exec npm --prefix "$ROOT" test -- "$@"
  fi
  exec npm --prefix "$ROOT" test
fi

if [ -f "$ROOT/pyproject.toml" ] || [ -f "$ROOT/pytest.ini" ] || [ -f "$ROOT/setup.py" ]; then
  cd "$ROOT" && exec pytest "$@"
fi

if [ -f "$ROOT/go.mod" ]; then
  cd "$ROOT" && exec go test ./... "$@"
fi

if [ -f "$ROOT/Cargo.toml" ]; then
  cd "$ROOT" && exec cargo test "$@"
fi

if [ -f "$ROOT/Makefile" ] && grep -qE '^test:' "$ROOT/Makefile"; then
  cd "$ROOT" && exec make test
fi

# 4. Self-test fallback when running inside the Mulatu repo itself
if [ -x "$ROOT/tests/test_orchestrator.sh" ]; then
  cd "$ROOT" && exec "$ROOT/tests/test_orchestrator.sh"
fi

echo "No test runner detected in $ROOT." >&2
echo "Create an executable $ROOT/run_tests.sh or set TEST_CMD='your test command'." >&2
exit 1
