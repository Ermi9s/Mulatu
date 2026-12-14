#!/usr/bin/env bash
# Usage: ./orchestrator/finish.sh <task-id>     (run from the repo root or orchestrator dir)
# Merges an approved task branch, runs the full test suite, cleans up.
# Exit codes: 0 merged, 1 not approved, 2 merge conflict, 3 tests fail after merge.
set -uo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(git rev-parse --show-toplevel 2>/dev/null || dirname "$DIR")"
PLAN_DIR="$DIR/plan"

ID="${1:?Usage: $0 <task-id>}"
WT="$(dirname "$ROOT")/.wt-$(basename "$ROOT")/$ID"

[ "$(cat "$PLAN_DIR/status/$ID" 2>/dev/null)" = "approved" ] || { echo "Task $ID is not approved."; exit 1; }

if ! git -C "$ROOT" merge --no-ff -q -m "Merge task/$ID" "task/$ID"; then
  echo "MERGE CONFLICT in: $(git -C "$ROOT" diff --name-only --diff-filter=U | tr '\n' ' ')"
  echo "Resolve, commit, then rerun $0 $ID"
  exit 2
fi

if ! "$DIR/run_tests.sh" > "$PLAN_DIR/logs/$ID.merge-test.log" 2>&1; then
  echo "TESTS FAIL after merging $ID. See $PLAN_DIR/logs/$ID.merge-test.log"
  exit 3
fi

mv "$PLAN_DIR/tasks/$ID.md" "$PLAN_DIR/done/" 2>/dev/null || true
git -C "$ROOT" worktree remove --force "$WT" 2>/dev/null || true
git -C "$ROOT" branch -d "task/$ID" >/dev/null 2>&1 || true
echo "Merged $ID."
