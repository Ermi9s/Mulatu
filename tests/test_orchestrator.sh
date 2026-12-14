#!/usr/bin/env bash
# End-to-end test suite for the orchestrator scripts.
# Uses a temporary git repo and a mock worker CLI (no LLM tokens required).
set -euo pipefail

ORCH_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_BASE="$(mktemp -d)"
trap 'rm -rf "$TMP_BASE"' EXIT

pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1" >&2; exit 1; }

# 1. Syntax check all shell scripts
for s in "$ORCH_SRC"/*.sh; do
  bash -n "$s" || fail "bash -n failed for $s"
done
pass "shell syntax checks"

# Helper to scaffold a fresh target git repo with orchestrator/ copied in
setup_target_repo() {
  local name="$1"
  local repo="$TMP_BASE/$name"
  mkdir -p "$repo/src" "$repo/tests" "$repo/node_modules/dummy"
  git -C "$repo" init -q -b main
  git -C "$repo" config user.email "test@example.com"
  git -C "$repo" config user.name "Test User"

  cat > "$repo/.env" <<'EOF'
APP_ENV=test
EOF
  cat > "$repo/src/math.sh" <<'EOF'
#!/usr/bin/env bash
add() { echo $(( $1 - $2 )); } # intentional bug
EOF
  chmod +x "$repo/src/math.sh"

  cat > "$repo/run_tests.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/src/math.sh"
[ "$(add 2 3)" = "5" ]
EOF
  chmod +x "$repo/run_tests.sh"

  cp -r "$ORCH_SRC" "$repo/orchestrator"
  rm -rf "$repo/orchestrator/.git" "$repo/orchestrator/tests"

  git -C "$repo" add .
  git -C "$repo" commit -q -m "initial commit"
  echo "$repo"
}

# 2. Test setup.sh & setup_ide.sh
REPO1="$(setup_target_repo repo1)"
(cd "$REPO1" && ./orchestrator/setup.sh >/dev/null && ./orchestrator/setup_ide.sh >/dev/null)
[ -f "$REPO1/AGENTS.md" ] || fail "AGENTS.md not created"
grep -q "orchestrator/ORCHESTRATION.md" "$REPO1/AGENTS.md" || fail "AGENTS.md missing pointer"
grep -q "orchestrator/plan/" "$REPO1/.git/info/exclude" || fail "git exclude missing orchestrator/plan/"
pass "setup.sh and setup_ide.sh"

# 3. Test SPEED=fast ('quick' phase): skips spec and qa, fixes bug, merges via finish.sh
cat > "$REPO1/orchestrator/plan/tasks/01-fix-add.md" <<'EOF'
# Task: Fix add()
Fix add() in src/math.sh so it adds instead of subtracting.
EOF

MOCK_LOG="$TMP_BASE/mock_calls_1.log"
export MOCK_LOG
export WORKER_CMD='
echo "worker_call" >> "$MOCK_LOG"
cat > src/math.sh <<EOS
#!/usr/bin/env bash
add() { echo \$(( \$1 + \$2 )); }
EOS
chmod +x src/math.sh
echo "Fixed add()" > handoff/impl.md
'
(cd "$REPO1" && ./orchestrator/task.sh 01-fix-add quick)
[ "$(cat "$REPO1/orchestrator/plan/status/01-fix-add")" = "approved" ] || fail "fast mode did not reach approved"
[ "$(wc -l < "$MOCK_LOG")" -eq 1 ] || fail "fast mode should invoke worker once, got $(wc -l < "$MOCK_LOG")"

# Verify worktree_setup.sh symlinked node_modules and copied .env
WT1="$TMP_BASE/.wt-repo1/01-fix-add"
[ -L "$WT1/node_modules" ] || fail "worktree_setup.sh did not symlink node_modules"
[ -f "$WT1/.env" ] || fail "worktree_setup.sh did not copy .env"

# finish.sh on unapproved task should exit 1
echo "build_running" > "$REPO1/orchestrator/plan/status/fake"
if (cd "$REPO1" && ./orchestrator/finish.sh fake >/dev/null 2>&1); then
  fail "finish.sh should fail on unapproved task"
fi

(cd "$REPO1" && ./orchestrator/finish.sh 01-fix-add >/dev/null)
[ -f "$REPO1/orchestrator/plan/done/01-fix-add.md" ] || fail "task not moved to done/"
[ ! -d "$WT1" ] || fail "worktree not cleaned up"
(cd "$REPO1" && ./run_tests.sh) || fail "post-merge tests failed"
pass "fast mode (quick) + worktree_setup + finish.sh"

# 4. Test balanced mode (spec -> build with 1 QA round)
REPO2="$(setup_target_repo repo2)"
(cd "$REPO2" && ./orchestrator/setup_ide.sh >/dev/null)
cat > "$REPO2/orchestrator/plan/tasks/02-balanced.md" <<'EOF'
# Task: Fix add() in balanced mode
EOF

MOCK_LOG2="$TMP_BASE/mock_calls_2.log"
export MOCK_LOG2
export WORKER_CMD='
if grep -q "Role: Specification" "$PROMPT_FILE"; then
  echo "spec" >> "$MOCK_LOG2"
  echo "spec notes" > handoff/spec.md
elif grep -q "Role: Implementer" "$PROMPT_FILE"; then
  echo "impl" >> "$MOCK_LOG2"
  cat > src/math.sh <<EOS
#!/usr/bin/env bash
add() { echo \$(( \$1 + \$2 )); }
EOS
  chmod +x src/math.sh
  echo "impl notes" > handoff/impl.md
elif grep -q "Role: Quality Assurance" "$PROMPT_FILE"; then
  echo "qa" >> "$MOCK_LOG2"
  printf "APPROVED\nLooks good.\n" > handoff/qa.md
fi
'
(cd "$REPO2" && ./orchestrator/task.sh 02-balanced spec --speed balanced)
[ "$(cat "$REPO2/orchestrator/plan/status/02-balanced")" = "spec_done" ] || fail "balanced spec did not reach spec_done"

(cd "$REPO2" && ./orchestrator/task.sh 02-balanced build --speed balanced)
[ "$(cat "$REPO2/orchestrator/plan/status/02-balanced")" = "approved" ] || fail "balanced build did not reach approved"
[ "$(tr '\n' ',' < "$MOCK_LOG2")" = "spec,impl,qa," ] || fail "unexpected call sequence: $(cat "$MOCK_LOG2")"
(cd "$REPO2" && ./orchestrator/finish.sh 02-balanced >/dev/null)
pass "balanced mode (spec -> impl -> qa -> finish)"

# 5. Test thorough mode with impl retry + QA rejection then approval
REPO3="$(setup_target_repo repo3)"
(cd "$REPO3" && ./orchestrator/setup_ide.sh >/dev/null)
cat > "$REPO3/orchestrator/plan/tasks/03-thorough.md" <<'EOF'
# Task: Fix add() with retry and QA rejection
EOF

STATE_DIR="$TMP_BASE/state3"
mkdir -p "$STATE_DIR"
export STATE_DIR
export WORKER_CMD='
if grep -q "Role: Specification" "$PROMPT_FILE"; then
  echo "spec notes" > handoff/spec.md
elif grep -q "Role: Implementer" "$PROMPT_FILE"; then
  count=$(cat "$STATE_DIR/impl_count" 2>/dev/null || echo 0)
  count=$((count + 1))
  echo "$count" > "$STATE_DIR/impl_count"
  if [ "$count" -eq 1 ]; then
    # Attempt 1 still fails tests
    echo "still broken" > handoff/impl.md
  else
    cat > src/math.sh <<EOS
#!/usr/bin/env bash
add() { echo \$(( \$1 + \$2 )); }
EOS
    chmod +x src/math.sh
    echo "fixed on attempt $count" > handoff/impl.md
  fi
elif grep -q "Role: Quality Assurance" "$PROMPT_FILE"; then
  qacount=$(cat "$STATE_DIR/qa_count" 2>/dev/null || echo 0)
  qacount=$((qacount + 1))
  echo "$qacount" > "$STATE_DIR/qa_count"
  if [ "$qacount" -eq 1 ]; then
    printf "REJECTED\n1. Please do round 2.\n" > handoff/qa.md
  else
    printf "APPROVED\nVerified.\n" > handoff/qa.md
  fi
fi
'
(cd "$REPO3" && ./orchestrator/task.sh 03-thorough spec --speed thorough)
(cd "$REPO3" && ./orchestrator/task.sh 03-thorough build --speed thorough)
[ "$(cat "$REPO3/orchestrator/plan/status/03-thorough")" = "approved" ] || fail "thorough mode did not recover to approved"
[ "$(cat "$STATE_DIR/impl_count")" -eq 3 ] || fail "expected 3 impl calls (2 in round 1, 1 in round 2), got $(cat "$STATE_DIR/impl_count")"
[ "$(cat "$STATE_DIR/qa_count")" -eq 2 ] || fail "expected 2 qa calls, got $(cat "$STATE_DIR/qa_count")"
(cd "$REPO3" && ./orchestrator/finish.sh 03-thorough >/dev/null)
pass "thorough mode (impl retry + QA rejection recovery + finish)"

echo "All orchestrator tests passed!"
