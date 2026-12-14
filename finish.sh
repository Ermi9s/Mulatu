#!/usr/bin/env bash
# Usage: ./mulatu/finish.sh <task-id>     (run from the repo root or mulatu dir)
# Verifies clean tree, tests task branch in its worktree before merging,
# merges an approved task branch, runs post-merge tests, and cleans up.
# Exit codes: 0 merged, 1 not approved / dirty tree / pre-merge test fail, 2 merge conflict, 3 tests fail after merge.
set -uo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(git rev-parse --show-toplevel 2>/dev/null || dirname "$DIR")"
PLAN_DIR="$DIR/plan"

ID="${1:?Usage: $0 <task-id>}"
WT="$(dirname "$ROOT")/.wt-$(basename "$ROOT")/$ID"

[ "$(cat "$PLAN_DIR/status/$ID" 2>/dev/null)" = "approved" ] || { echo "Task $ID is not approved." >&2; exit 1; }

# Refuse to merge into a dirty tree
if [ -n "$(git -C "$ROOT" status --porcelain)" ]; then
  echo "Working tree is dirty. Commit or stash before finish." >&2
  git -C "$ROOT" status --short >&2
  exit 1
fi

# Test the task branch in its own worktree BEFORE merging
if [ -d "$WT" ]; then
  if ! (cd "$WT" && "$DIR/run_tests.sh" > "$PLAN_DIR/logs/$ID.pre-merge-test.log" 2>&1); then
    echo "Tests fail on task/$ID worktree. Not merging. See $PLAN_DIR/logs/$ID.pre-merge-test.log" >&2
    exit 1
  fi
fi

if ! git -C "$ROOT" merge --no-ff -q -m "Merge task/$ID" "task/$ID"; then
  echo "MERGE CONFLICT in: $(git -C "$ROOT" diff --name-only --diff-filter=U | tr '\n' ' ')" >&2
  echo "Resolve, commit, then rerun $0 $ID" >&2
  exit 2
fi

if ! "$DIR/run_tests.sh" > "$PLAN_DIR/logs/$ID.merge-test.log" 2>&1; then
  echo "TESTS FAIL after merging $ID. See $PLAN_DIR/logs/$ID.merge-test.log" >&2
  echo "To roll back this merge: git reset --hard ORIG_HEAD" >&2
  exit 3
fi

mv "$PLAN_DIR/tasks/$ID.md" "$PLAN_DIR/done/" 2>/dev/null || true
git -C "$ROOT" worktree remove --force "$WT" 2>/dev/null || true
git -C "$ROOT" branch -d "task/$ID" >/dev/null 2>&1 || true
echo "Merged $ID."
