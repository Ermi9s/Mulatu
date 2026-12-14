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

# Helper to scaffold a fresh target git repo with mulatu/ copied in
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

  cp -r "$ORCH_SRC" "$repo/mulatu"
  rm -rf "$repo/mulatu/.git" "$repo/mulatu/tests"

  git -C "$repo" add .
  git -C "$repo" commit -q -m "initial commit"
  echo "$repo"
}

# 2. Test setup.sh & setup_ide.sh
REPO1="$(setup_target_repo repo1)"
(cd "$REPO1" && ./mulatu/setup.sh >/dev/null && ./mulatu/setup_ide.sh >/dev/null && git add AGENTS.md && git commit -qm "add AGENTS.md")
[ -f "$REPO1/AGENTS.md" ] || fail "AGENTS.md not created"
grep -q "mulatu/ORCHESTRATION.md" "$REPO1/AGENTS.md" || fail "AGENTS.md missing pointer"
grep -q "mulatu/plan/" "$REPO1/.git/info/exclude" || fail "git exclude missing mulatu/plan/"
pass "setup.sh and setup_ide.sh"

# 3. Test SPEED=fast ('quick' phase): skips spec and qa, fixes bug, merges via finish.sh
cat > "$REPO1/mulatu/plan/tasks/01-fix-add.md" <<'EOF'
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
(cd "$REPO1" && ./mulatu/task.sh 01-fix-add quick)
[ "$(cat "$REPO1/mulatu/plan/status/01-fix-add")" = "approved" ] || fail "fast mode did not reach approved"
[ "$(wc -l < "$MOCK_LOG")" -eq 1 ] || fail "fast mode should invoke worker once, got $(wc -l < "$MOCK_LOG")"

# Verify worktree_setup.sh symlinked node_modules and copied .env
WT1="$TMP_BASE/.wt-repo1/01-fix-add"
[ -L "$WT1/node_modules" ] || fail "worktree_setup.sh did not symlink node_modules"
[ -f "$WT1/.env" ] || fail "worktree_setup.sh did not copy .env"

# finish.sh on unapproved task should exit 1
echo "build_running" > "$REPO1/mulatu/plan/status/fake"
if (cd "$REPO1" && ./mulatu/finish.sh fake >/dev/null 2>&1); then
  fail "finish.sh should fail on unapproved task"
fi

(cd "$REPO1" && ./mulatu/finish.sh 01-fix-add >/dev/null)
[ -f "$REPO1/mulatu/plan/done/01-fix-add.md" ] || fail "task not moved to done/"
[ ! -d "$WT1" ] || fail "worktree not cleaned up"
(cd "$REPO1" && ./run_tests.sh) || fail "post-merge tests failed"
pass "fast mode (quick) + worktree_setup + finish.sh"

# 4. Test balanced mode (spec -> build with 1 QA round)
REPO2="$(setup_target_repo repo2)"
(cd "$REPO2" && ./mulatu/setup_ide.sh >/dev/null && git add AGENTS.md && git commit -qm "add AGENTS.md")
cat > "$REPO2/mulatu/plan/tasks/02-balanced.md" <<'EOF'
# Task: Fix add() in balanced mode
EOF

MOCK_LOG2="$TMP_BASE/mock_calls_2.log"
export MOCK_LOG2
export WORKER_CMD='
if grep -q "Role: Spec & Test Author" "$PROMPT_FILE"; then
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
elif grep -q "Role: QA Reviewer" "$PROMPT_FILE"; then
  echo "qa" >> "$MOCK_LOG2"
  printf "APPROVED\nLooks good.\n" > handoff/qa.md
fi
'
(cd "$REPO2" && ./mulatu/task.sh 02-balanced spec --speed balanced)
[ "$(cat "$REPO2/mulatu/plan/status/02-balanced")" = "spec_done" ] || fail "balanced spec did not reach spec_done"

(cd "$REPO2" && ./mulatu/task.sh 02-balanced build --speed balanced)
[ "$(cat "$REPO2/mulatu/plan/status/02-balanced")" = "approved" ] || fail "balanced build did not reach approved"
[ "$(tr '\n' ',' < "$MOCK_LOG2")" = "spec,impl,qa," ] || fail "unexpected call sequence: $(cat "$MOCK_LOG2")"
(cd "$REPO2" && ./mulatu/finish.sh 02-balanced >/dev/null)
pass "balanced mode (spec -> impl -> qa -> finish)"

# 5. Test thorough mode with impl retry + QA rejection then approval
REPO3="$(setup_target_repo repo3)"
(cd "$REPO3" && ./mulatu/setup_ide.sh >/dev/null && git add AGENTS.md && git commit -qm "add AGENTS.md")
cat > "$REPO3/mulatu/plan/tasks/03-thorough.md" <<'EOF'
# Task: Fix add() with retry and QA rejection
EOF

STATE_DIR="$TMP_BASE/state3"
mkdir -p "$STATE_DIR"
export STATE_DIR
export WORKER_CMD='
if grep -q "Role: Spec & Test Author" "$PROMPT_FILE"; then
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
elif grep -q "Role: QA Reviewer" "$PROMPT_FILE"; then
  qacount=$(cat "$STATE_DIR/qa_count" 2>/dev/null || echo 0)
  qacount=$((qacount + 1))
  echo "$qacount" > "$STATE_DIR/qa_count"
  if [ "$qacount" -eq 1 ]; then
    printf "REJECTED\n1. Please do round 2.\n" > handoff/qa.md
  else
    printf "Review summary:\n  approved\nVerified.\n" > handoff/qa.md
  fi
fi
'
(cd "$REPO3" && ./mulatu/task.sh 03-thorough spec --speed thorough)
(cd "$REPO3" && ./mulatu/task.sh 03-thorough build --speed thorough)
[ "$(cat "$REPO3/mulatu/plan/status/03-thorough")" = "approved" ] || fail "thorough mode did not recover to approved"
[ "$(cat "$STATE_DIR/impl_count")" -eq 3 ] || fail "expected 3 impl calls (2 in round 1, 1 in round 2), got $(cat "$STATE_DIR/impl_count")"
[ "$(cat "$STATE_DIR/qa_count")" -eq 2 ] || fail "expected 2 qa calls, got $(cat "$STATE_DIR/qa_count")"
(cd "$REPO3" && ./mulatu/finish.sh 03-thorough >/dev/null)
pass "thorough mode (impl retry + QA rejection recovery + finish)"

# 6. Test status.sh summary output
STATUS_OUT="$(cd "$REPO3" && ./mulatu/status.sh 03-thorough)"
echo "$STATUS_OUT" | grep -q "id=03-thorough status=approved" || fail "status.sh missing expected summary: $STATUS_OUT"
(cd "$REPO3" && ./mulatu/status.sh | grep -q "id=03-thorough") || fail "status.sh all-tasks output missing task"
pass "status.sh compact summaries"

# 7. Test role enforcement (spec touching src/, impl modifying tests, impl adding .skip, qa touching src/)
REPO4="$(setup_target_repo repo4)"
(cd "$REPO4" && ./mulatu/setup_ide.sh >/dev/null && git add AGENTS.md && git commit -qm "add AGENTS.md")
cat > "$REPO4/mulatu/plan/tasks/04-spec-cheat.md" <<'EOF'
# Task: Spec violation test
EOF
export WORKER_CMD='echo "# hacked" >> src/math.sh'
if (cd "$REPO4" && ./mulatu/task.sh 04-spec-cheat spec >/dev/null 2>&1); then
  fail "spec touching src/ should fail"
fi
[ "$(cat "$REPO4/mulatu/plan/status/04-spec-cheat")" = "failed:role-violation:spec" ] || fail "expected failed:role-violation:spec"

# Valid spec -> impl tries to modify run_tests.sh (checksum violation)
cat > "$REPO4/mulatu/plan/tasks/05-impl-cheat.md" <<'EOF'
# Task: Impl tampering test
EOF
export WORKER_CMD='
if grep -q "Role: Spec & Test Author" "$PROMPT_FILE"; then
  echo "spec ok" > handoff/spec.md
elif grep -q "Role: Implementer" "$PROMPT_FILE"; then
  echo "exit 0" > run_tests.sh
fi
'
(cd "$REPO4" && ./mulatu/task.sh 05-impl-cheat spec --speed balanced)
if (cd "$REPO4" && ./mulatu/task.sh 05-impl-cheat build --speed balanced >/dev/null 2>&1); then
  fail "impl tampering with run_tests.sh should fail"
fi
[ "$(cat "$REPO4/mulatu/plan/status/05-impl-cheat")" = "failed:role-violation:impl" ] || fail "expected failed:role-violation:impl"

# Impl adding .skip() in fast mode (test gaming)
cat > "$REPO4/mulatu/plan/tasks/06-gaming.md" <<'EOF'
# Task: Test gaming guard
EOF
export WORKER_CMD='
mkdir -p tests
echo "it.skip(\"broken\", () => {})" > tests/fake.test.js
'
if (cd "$REPO4" && ./mulatu/task.sh 06-gaming quick >/dev/null 2>&1); then
  fail "impl adding it.skip() should fail"
fi
[ "$(cat "$REPO4/mulatu/plan/status/06-gaming")" = "failed:role-violation:impl" ] || fail "expected failed:role-violation:impl for .skip"

# QA touching src/ should fail
cat > "$REPO4/mulatu/plan/tasks/07-qa-cheat.md" <<'EOF'
# Task: QA violation test
EOF
export WORKER_CMD='
if grep -q "Role: Spec & Test Author" "$PROMPT_FILE"; then
  echo "spec ok" > handoff/spec.md
elif grep -q "Role: Implementer" "$PROMPT_FILE"; then
  cat > src/math.sh <<EOS
#!/usr/bin/env bash
add() { echo \$(( \$1 + \$2 )); }
EOS
  chmod +x src/math.sh
elif grep -q "Role: QA Reviewer" "$PROMPT_FILE"; then
  echo "# qa touched src" >> src/math.sh
  echo "APPROVED" > handoff/qa.md
fi
'
(cd "$REPO4" && ./mulatu/task.sh 07-qa-cheat spec --speed balanced)
if (cd "$REPO4" && ./mulatu/task.sh 07-qa-cheat build --speed balanced >/dev/null 2>&1); then
  fail "qa touching src/ should fail"
fi
[ "$(cat "$REPO4/mulatu/plan/status/07-qa-cheat")" = "failed:role-violation:qa" ] || fail "expected failed:role-violation:qa"
pass "role enforcement and anti-cheating guards"

# 8. Test ESCALATE_MODEL recovery
REPO5="$(setup_target_repo repo5)"
(cd "$REPO5" && ./mulatu/setup_ide.sh >/dev/null && git add AGENTS.md && git commit -qm "add AGENTS.md")
cat > "$REPO5/mulatu/plan/tasks/08-escalate.md" <<'EOF'
# Task: Escalation test
EOF
export WORKER_CMD='
if [ "${MODEL_OVERRIDE:-}" = "strong-model" ]; then
  cat > src/math.sh <<EOS
#!/usr/bin/env bash
add() { echo \$(( \$1 + \$2 )); }
EOS
  chmod +x src/math.sh
  echo "fixed by strong model" > handoff/impl.md
else
  echo "weak model failed" > handoff/impl.md
fi
'
(cd "$REPO5" && MAX_IMPL=1 ESCALATE_MODEL=strong-model ./mulatu/task.sh 08-escalate quick)
[ "$(cat "$REPO5/mulatu/plan/status/08-escalate")" = "approved" ] || fail "ESCALATE_MODEL did not recover task"
pass "ESCALATE_MODEL recovery"

# 9. Test .env exclusion (host repo with NO .gitignore and a real .env)
REPO6="$(setup_target_repo repo6)"
(cd "$REPO6" && ./mulatu/setup_ide.sh >/dev/null && git add AGENTS.md && git commit -qm "add AGENTS.md")
cat > "$REPO6/mulatu/plan/tasks/09-env-check.md" <<'EOF'
# Task: Verify .env is never committed
EOF
export WORKER_CMD='
cat > src/math.sh <<EOS
#!/usr/bin/env bash
add() { echo \$(( \$1 + \$2 )); }
EOS
chmod +x src/math.sh
'
(cd "$REPO6" && ./mulatu/task.sh 09-env-check quick)
[ "$(cat "$REPO6/mulatu/plan/status/09-env-check")" = "approved" ] || fail "09-env-check failed"
if git -C "$REPO6" show --stat "task/09-env-check" | grep -q '\.env'; then
  fail ".env was committed to task branch!"
fi

# Verify finish.sh refuses a dirty tree
echo "dirty" > "$REPO6/untracked_dirty.txt"
if (cd "$REPO6" && ./mulatu/finish.sh 09-env-check >/dev/null 2>&1); then
  fail "finish.sh should refuse dirty tree"
fi
rm -f "$REPO6/untracked_dirty.txt"
(cd "$REPO6" && ./mulatu/finish.sh 09-env-check >/dev/null)
pass ".env exclusion + finish.sh dirty-tree check"

# 10. Test configurable IMPL_PATHS (e.g. Django apps/)
REPO7="$(setup_target_repo repo7)"
(cd "$REPO7" && ./mulatu/setup_ide.sh >/dev/null && git add AGENTS.md && git commit -qm "add AGENTS.md")
mkdir -p "$REPO7/apps"
cat > "$REPO7/mulatu/plan/tasks/10-django-paths.md" <<'EOF'
# Task: Custom IMPL_PATHS check
EOF
export WORKER_CMD='mkdir -p apps && echo "x=1" > apps/views.py'
if (cd "$REPO7" && IMPL_PATHS="apps/ config/" ./mulatu/task.sh 10-django-paths spec >/dev/null 2>&1); then
  fail "spec touching IMPL_PATHS=apps/ should fail"
fi
[ "$(cat "$REPO7/mulatu/plan/status/10-django-paths")" = "failed:role-violation:spec" ] || fail "expected failed:role-violation:spec for IMPL_PATHS"
pass "configurable IMPL_PATHS"

# 11. Test spec 1-retry recovery + QA_MODEL + handoff/diff.patch
REPO8="$(setup_target_repo repo8)"
(cd "$REPO8" && ./mulatu/setup_ide.sh >/dev/null && git add AGENTS.md && git commit -qm "add AGENTS.md")
cat > "$REPO8/mulatu/plan/tasks/11-spec-retry-qa-model.md" <<'EOF'
# Task: Spec retry + QA_MODEL + diff.patch
EOF
STATE8="$TMP_BASE/state8"
mkdir -p "$STATE8"
export STATE8
export WORKER_CMD='
if grep -q "Role: Spec & Test Author" "$PROMPT_FILE"; then
  sc=$(cat "$STATE8/spec_c" 2>/dev/null || echo 0)
  sc=$((sc + 1))
  echo "$sc" > "$STATE8/spec_c"
  if [ "$sc" -eq 1 ]; then
    echo "# accidental edit" >> src/math.sh
  else
    echo "spec recovered" > handoff/spec.md
  fi
elif grep -q "Role: Implementer" "$PROMPT_FILE"; then
  cat > src/math.sh <<EOS
#!/usr/bin/env bash
add() { echo \$(( \$1 + \$2 )); }
EOS
  chmod +x src/math.sh
  echo "impl ok" > handoff/impl.md
elif grep -q "Role: QA Reviewer" "$PROMPT_FILE"; then
  [ -f handoff/diff.patch ] || exit 2
  [ "${MODEL_OVERRIDE:-}" = "qa-strong" ] || exit 3
  echo "APPROVED" > handoff/qa.md
fi
'
(cd "$REPO8" && ./mulatu/task.sh 11-spec-retry-qa-model spec --speed balanced)
[ "$(cat "$REPO8/mulatu/plan/status/11-spec-retry-qa-model")" = "spec_done" ] || fail "spec 1-retry recovery failed"
(cd "$REPO8" && QA_MODEL=qa-strong ./mulatu/task.sh 11-spec-retry-qa-model build --speed balanced)
[ "$(cat "$REPO8/mulatu/plan/status/11-spec-retry-qa-model")" = "approved" ] || fail "QA_MODEL / diff.patch failed"
pass "spec 1-retry recovery + QA_MODEL + handoff/diff.patch"

# 12. Test BLOCKED early-exit (stops after 1 attempt instead of burning MAX_IMPL)
REPO9="$(setup_target_repo repo9)"
(cd "$REPO9" && ./mulatu/setup_ide.sh >/dev/null && git add AGENTS.md && git commit -qm "add AGENTS.md")
cat > "$REPO9/mulatu/plan/tasks/12-blocked.md" <<'EOF'
# Task: Blocked test
EOF
STATE9="$TMP_BASE/state9"
mkdir -p "$STATE9"
export STATE9
export WORKER_CMD='
c=$(cat "$STATE9/c" 2>/dev/null || echo 0)
c=$((c + 1))
echo "$c" > "$STATE9/c"
echo "BLOCKED: missing API schema" > handoff/impl.md
'
if (cd "$REPO9" && MAX_IMPL=5 ./mulatu/task.sh 12-blocked quick >/dev/null 2>&1); then
  fail "BLOCKED task should exit non-zero"
fi
[ "$(cat "$REPO9/mulatu/plan/status/12-blocked")" = "blocked" ] || fail "expected status blocked"
[ "$(cat "$STATE9/c")" -eq 1 ] || fail "BLOCKED should stop after 1 attempt, got $(cat "$STATE9/c")"
pass "BLOCKED early-exit"

# 13. Test per-role CLI routing, roster.conf, task-file *-Tier, discover.sh, and metrics.sh
REPO10="$(setup_target_repo repo10)"
(cd "$REPO10" && ./mulatu/setup_ide.sh >/dev/null && git add AGENTS.md && git commit -qm "add AGENTS.md")

MOCK_BIN="$TMP_BASE/mock_bin"
mkdir -p "$MOCK_BIN"
ROLE_TRACE="$TMP_BASE/role_trace.log"
export ROLE_TRACE

for cli_name in gemini opencode claude; do
  cat > "$MOCK_BIN/$cli_name" <<EOF
#!/usr/bin/env bash
set -euo pipefail
echo "$cli_name:\$(printf '%s' "\$*" | tr '\n' ' ')" >> "\$ROLE_TRACE"
if printf '%s' "\$*" | grep -q "Role: Spec & Test Author"; then
  echo "spec" > handoff/spec.md
elif printf '%s' "\$*" | grep -q "Role: Implementer"; then
  if [ "$cli_name" = "opencode" ]; then
    # cheap impl fails once to trigger escalate to claude
    echo "still broken" > handoff/impl.md
  else
    cat > src/math.sh <<'EOS'
#!/usr/bin/env bash
add() { echo \$(( \$1 + \$2 )); }
EOS
    chmod +x src/math.sh
    echo "fixed by escalate" > handoff/impl.md
    echo '{"total_tokens": 321}'
  fi
elif printf '%s' "\$*" | grep -q "Role: QA Reviewer"; then
  echo "APPROVED" > handoff/qa.md
fi
EOF
  chmod +x "$MOCK_BIN/$cli_name"
done

# Test discover.sh finds mock CLIs without auto-assigning tiers
DISC_OUT="$(PATH="$MOCK_BIN:$PATH" "$REPO10/mulatu/discover.sh")"
echo "$DISC_OUT" | grep -q "gemini" || fail "discover.sh missed gemini"
echo "$DISC_OUT" | grep -q "opencode" || fail "discover.sh missed opencode"
echo "$DISC_OUT" | grep -q "claude" || fail "discover.sh missed claude"
pass "discover.sh detects installed CLIs"

# Configure roster.conf and task-file tier headers
cat > "$REPO10/mulatu/plan/roster.conf" <<'EOF'
TIER_CHEAP="opencode:ollama/qwen-cheap"
TIER_STANDARD="gemini:gemini-standard"
TIER_STRONG="claude:claude-strong"
EOF

cat > "$REPO10/mulatu/plan/tasks/13-mixed-cli.md" <<'EOF'
# Task: Mixed CLI routing
Spec-Tier: standard
Impl-Tier: cheap
QA-Tier: strong
Escalate-Tier: strong
EOF

unset WORKER_CMD
(
  cd "$REPO10"
  PATH="$MOCK_BIN:$PATH" MAX_IMPL=1 ./mulatu/task.sh 13-mixed-cli spec --speed balanced
  PATH="$MOCK_BIN:$PATH" MAX_IMPL=1 ./mulatu/task.sh 13-mixed-cli build --speed balanced
)
[ "$(cat "$REPO10/mulatu/plan/status/13-mixed-cli")" = "approved" ] || fail "mixed-CLI build did not approve"

grep -q "^gemini:.*-m gemini-standard" "$ROLE_TRACE" || fail "spec did not route to gemini/gemini-standard"
grep -q "^opencode:.*-m ollama/qwen-cheap" "$ROLE_TRACE" || fail "impl did not route to opencode/ollama/qwen-cheap"
grep -q "^claude:.*--model claude-strong" "$ROLE_TRACE" || fail "escalate/qa did not route to claude/claude-strong"

# Verify metrics.jsonl, metrics.sh, and status.sh summary
METRICS_FILE="$REPO10/mulatu/plan/metrics.jsonl"
[ -s "$METRICS_FILE" ] || fail "metrics.jsonl not created"
grep -q '"role":"escalate"' "$METRICS_FILE" || fail "metrics.jsonl missing escalate record"
grep -q '"escalate_reason":"max_impl_exhausted:1:round_1"' "$METRICS_FILE" || fail "metrics.jsonl missing escalate_reason"
grep -q '"tokens":"321"' "$METRICS_FILE" || fail "metrics.jsonl missing extracted token count"
grep -q '"tokens":"unknown"' "$METRICS_FILE" || fail "metrics.jsonl should mark missing tokens as unknown"

METRICS_OUT="$(cd "$REPO10" && ./mulatu/metrics.sh)"
echo "$METRICS_OUT" | grep -q "opencode" || fail "metrics.sh missing opencode"
echo "$METRICS_OUT" | grep -q "claude" || fail "metrics.sh missing claude"

STATUS_OUT="$(cd "$REPO10" && ./mulatu/status.sh 13-mixed-cli)"
echo "$STATUS_OUT" | grep -q "models=" || fail "status.sh missing models field"
pass "per-role CLI routing, roster.conf, metrics.jsonl, metrics.sh, and status.sh"

# 15. Test spec-not-red 1-retry recovery + impl test-tampering auto-revert & retry
REPO11="$(setup_target_repo repo11)"
(cd "$REPO11" && ./mulatu/setup_ide.sh >/dev/null && git add AGENTS.md && git commit -qm "add AGENTS.md")
# Make initial run_tests.sh pass so spec-not-red triggers on attempt 1
cat > "$REPO11/run_tests.sh" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$REPO11/run_tests.sh"
git -C "$REPO11" add run_tests.sh && git -C "$REPO11" commit -qm "initial green test"

cat > "$REPO11/mulatu/plan/tasks/14-recovery.md" <<'EOF'
# Task: Recovery for spec-not-red and impl test-tampering
EOF
STATE11="$TMP_BASE/state11"
mkdir -p "$STATE11"
export STATE11
export WORKER_CMD='
if grep -q "Role: Spec & Test Author" "$PROMPT_FILE"; then
  sc=$(cat "$STATE11/spec_c" 2>/dev/null || echo 0)
  sc=$((sc + 1))
  echo "$sc" > "$STATE11/spec_c"
  if [ "$sc" -eq 1 ]; then
    echo "forgot failing test" > handoff/spec.md
  else
    cat > run_tests.sh <<EOS
#!/usr/bin/env bash
source "\$(dirname "\$0")/src/math.sh"
[ "\$(add 2 3)" = "5" ]
EOS
    chmod +x run_tests.sh
    echo "added failing test" > handoff/spec.md
  fi
elif grep -q "Role: Implementer" "$PROMPT_FILE"; then
  ic=$(cat "$STATE11/impl_c" 2>/dev/null || echo 0)
  ic=$((ic + 1))
  echo "$ic" > "$STATE11/impl_c"
  if [ "$ic" -eq 1 ]; then
    # Tamper with run_tests.sh on attempt 1
    echo "exit 0" > run_tests.sh
  else
    cat > src/math.sh <<EOS
#!/usr/bin/env bash
add() { echo \$(( \$1 + \$2 )); }
EOS
    chmod +x src/math.sh
    echo "fixed properly" > handoff/impl.md
  fi
elif grep -q "Role: QA Reviewer" "$PROMPT_FILE"; then
  echo "APPROVED" > handoff/qa.md
fi
'
(cd "$REPO11" && ./mulatu/task.sh 14-recovery spec --speed balanced)
[ "$(cat "$REPO11/mulatu/plan/status/14-recovery")" = "spec_done" ] || fail "spec-not-red 1-retry recovery failed"
(cd "$REPO11" && ./mulatu/task.sh 14-recovery build --speed balanced)
[ "$(cat "$REPO11/mulatu/plan/status/14-recovery")" = "approved" ] || fail "impl test-tampering auto-revert recovery failed"
[ "$(cat "$STATE11/impl_c")" -eq 2 ] || fail "expected 2 impl attempts after revert, got $(cat "$STATE11/impl_c")"
pass "spec-not-red 1-retry and impl test-tampering auto-revert recovery"

echo "All orchestrator tests passed!"
