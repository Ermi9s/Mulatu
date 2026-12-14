#!/usr/bin/env bash
# Usage: ./mulatu/task.sh <task-id> <spec|build|quick> [--speed fast|balanced|thorough] [--worker <cli>] [--model <model>]
# Runs one pipeline phase for one task inside its own isolated git worktree.
set -uo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(git rev-parse --show-toplevel 2>/dev/null || dirname "$DIR")"
PLAN_DIR="$DIR/plan"
ROLES_DIR="$DIR/roles"

if [ $# -lt 2 ]; then
  echo "Usage: $0 <task-id> <spec|build|quick> [--speed fast|balanced|thorough] [--worker <cli>] [--model <model>]" >&2
  exit 1
fi

ID="$1"
PHASE="$2"
shift 2

SPEED="${SPEED:-}"
WORKER_CLI="${WORKER_CLI:-}"
WORKER_MODEL="${WORKER_MODEL:-}"
SPEC_MODEL="${SPEC_MODEL:-}"
QA_MODEL="${QA_MODEL:-}"
ESCALATE_MODEL="${ESCALATE_MODEL:-}"
WORKER_BIN="${WORKER_BIN:-}"
WORKER_CMD="${WORKER_CMD:-}"
WORKER_TIMEOUT="${WORKER_TIMEOUT:-600}"
REQUIRE_RED_SPEC="${REQUIRE_RED_SPEC:-1}"
TEST_OUTPUT_LINES="${TEST_OUTPUT_LINES:-80}"
IMPL_PATHS="${IMPL_PATHS:-src/}"
TEST_PATHS="${TEST_PATHS:-tests/ specs/}"

while [ $# -gt 0 ]; do
  case "$1" in
    --speed)    SPEED="${2:?--speed requires a value}"; shift 2 ;;
    --speed=*)  SPEED="${1#--speed=}"; shift ;;
    --worker)   WORKER_CLI="${2:?--worker requires a value}"; shift 2 ;;
    --worker=*) WORKER_CLI="${1#--worker=}"; shift ;;
    --model)    WORKER_MODEL="${2:?--model requires a value}"; shift 2 ;;
    --model=*)  WORKER_MODEL="${1#--model=}"; shift ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
done

if [ "$PHASE" = "quick" ]; then
  SPEED="${SPEED:-fast}"
  PHASE="build"
fi
SPEED="${SPEED:-balanced}"

case "$SPEED" in
  fast)     DEFAULT_IMPL=2; DEFAULT_QA=0 ;;
  balanced) DEFAULT_IMPL=3; DEFAULT_QA=2 ;;
  thorough) DEFAULT_IMPL=5; DEFAULT_QA=2 ;;
  *) echo "Unknown SPEED '$SPEED' (expected: fast, balanced, thorough)." >&2; exit 1 ;;
esac

MAX_IMPL="${MAX_IMPL:-$DEFAULT_IMPL}"
MAX_QA="${MAX_QA:-$DEFAULT_QA}"
FEATURE_BRANCH="${FEATURE_BRANCH:-$(git -C "$ROOT" rev-parse --abbrev-ref HEAD)}"
WT="$(dirname "$ROOT")/.wt-$(basename "$ROOT")/$ID"
DIR_NAME="$(basename "$DIR")"

if [ -n "$WORKER_CMD" ]; then
  WORKER_CLI="custom"
elif [ -z "$WORKER_CLI" ]; then
  for c in opencode claude codex gemini; do
    if command -v "$c" >/dev/null 2>&1 || [ -x "$HOME/.npm-global/bin/$c" ]; then
      WORKER_CLI="$c"; break
    fi
  done
  [ -z "$WORKER_CLI" ] && WORKER_CLI="opencode"
fi

resolve_bin() {
  [ -n "$WORKER_BIN" ] && { echo "$WORKER_BIN"; return; }
  local name="$1" found
  found="$(command -v "$name" 2>/dev/null || true)"
  [ -z "$found" ] && [ "$name" = "opencode" ] && [ -x "$HOME/.opencode/bin/opencode" ] && found="$HOME/.opencode/bin/opencode"
  [ -z "$found" ] && [ -x "$HOME/.npm-global/bin/$name" ] && found="$HOME/.npm-global/bin/$name"
  echo "$found"
}

if [ "$WORKER_CLI" != "custom" ]; then
  RESOLVED_BIN="$(resolve_bin "$WORKER_CLI")"
  if [ -z "$RESOLVED_BIN" ] || [ ! -x "$RESOLVED_BIN" ]; then
    echo "Worker CLI '$WORKER_CLI' not found. Set WORKER_CLI / WORKER_BIN / WORKER_CMD." >&2
    exit 1
  fi
fi

mkdir -p "$PLAN_DIR/status" "$PLAN_DIR/logs"
LOCK_DIR="$PLAN_DIR/status/$ID.lock"
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
  echo "Task $ID is already running (lock exists at $LOCK_DIR)." >&2
  exit 1
fi
trap 'rmdir "$LOCK_DIR" 2>/dev/null || true' EXIT

LOG="$PLAN_DIR/logs/$ID.log"
exec >>"$LOG" 2>&1

START_TS="$(date +%s)"
ATTEMPTS=0

status() {
  echo "$1" > "$PLAN_DIR/status/$ID"
  echo "[$(date +%T)] [$ID] status: $1"
  local dur=$(( $(date +%s) - START_TS ))
  printf 'id=%s status=%s speed=%s phase=%s attempts=%s duration_s=%s\n' \
    "$ID" "$1" "$SPEED" "$PHASE" "$ATTEMPTS" "$dur" > "$PLAN_DIR/status/$ID.summary"
}
fail() { status "failed:$1"; exit 1; }

[ -f "$PLAN_DIR/tasks/$ID.md" ] || fail "no-task-file"

if [ ! -d "$WT" ]; then
  mkdir -p "$(dirname "$WT")"
  if git -C "$ROOT" show-ref -q --verify "refs/heads/task/$ID"; then
    git -C "$ROOT" worktree add -q "$WT" "task/$ID" || fail worktree
  else
    git -C "$ROOT" worktree add -q -b "task/$ID" "$WT" "$FEATURE_BRANCH" || fail worktree
  fi
fi

prep() {
  mkdir -p "$WT/.ctx" "$WT/handoff"
  cp "$PLAN_DIR/PLAN.md" "$WT/.ctx/PLAN.md" 2>/dev/null || true
  cp "$PLAN_DIR/tasks/$ID.md" "$WT/.ctx/task.md"
  rm -rf "$WT/.ctx/log"
  [ -d "$PLAN_DIR/log" ] && cp -r "$PLAN_DIR/log" "$WT/.ctx/log"

  if [ ! -f "$WT/.ctx/.setup-done" ]; then
    (
      cd "$WT"
      for dep in node_modules .venv venv; do
        [ -d "$ROOT/$dep" ] && [ ! -e "$dep" ] && ln -s "$ROOT/$dep" "$dep"
        for sub in "$ROOT"/*/; do
          [ -d "$sub" ] || continue
          subname="$(basename "$sub")"
          [ "$subname" = "$DIR_NAME" ] && continue
          if [ -d "$sub/$dep" ] && [ ! -e "$subname/$dep" ]; then
            mkdir -p "$subname" && ln -s "$sub/$dep" "$subname/$dep"
          fi
        done
      done
      for envfile in "$ROOT"/.env* "$ROOT"/*/.env*; do
        [ -f "$envfile" ] || continue
        rel="${envfile#$ROOT/}"
        case "$rel" in *.example|*.sample|*.template) continue ;; esac
        if [ ! -f "$rel" ]; then
          mkdir -p "$(dirname "$rel")" && cp "$envfile" "$rel" 2>/dev/null || true
        fi
      done
      exclude_file="$(git rev-parse --git-path info/exclude 2>/dev/null || true)"
      if [ -n "$exclude_file" ]; then
        mkdir -p "$(dirname "$exclude_file")"; touch "$exclude_file"
        for pat in '.env' '.env.*' '!.env.example' '!.env.sample' '!.env.template'; do
          grep -qxF "$pat" "$exclude_file" 2>/dev/null || echo "$pat" >> "$exclude_file"
        done
      fi
    )
    touch "$WT/.ctx/.setup-done"
  fi
}

changed_since() {
  local base="$1"
  {
    git -C "$WT" diff --name-only "$base" HEAD 2>/dev/null || true
    git -C "$WT" diff --name-only 2>/dev/null || true
    git -C "$WT" ls-files --others --exclude-standard 2>/dev/null || true
  } | grep -vE '^(\.ctx/|handoff/)' \
    | grep -vE '(^|/)__pycache__/|\.pyc$|\.(pytest|mypy|ruff)_cache/' \
    | sort -u
}

snapshot_tests() {
  local out="$WT/.ctx/test-files.list"
  (
    cd "$WT"
    {
      for tp in $TEST_PATHS; do
        tp="${tp#./}"; tp="${tp%/}"
        [ -d "$tp" ] && find "./$tp" -type f
      done
      find . -maxdepth 6 \
        \( -path './.git' -o -path './.ctx' -o -path './handoff' -o -path './node_modules' -o -path './.venv' -o -path "./$DIR_NAME" \) -prune \
        -o -type f \( -name '*.test.*' -o -name '*.spec.*' -o -name 'test_*.py' -o -name '*_test.go' -o -name 'run_tests.sh' \) -print
    } | sed 's|^\./||' | sort -u
  ) > "$out"
}

safe_commit() {
  local msg="$1"
  (
    cd "$WT"
    git add -A
    local staged_env
    staged_env="$(git diff --cached --name-only | grep -E '(^|/)\.env(\..+)?$' | grep -vE '\.env\.(example|sample|template)$' || true)"
    if [ -n "$staged_env" ]; then
      echo "[$ID] ERROR: Refusing to commit staged .env file(s):" >&2
      echo "$staged_env" >&2
      git reset -q HEAD -- . >/dev/null 2>&1 || true
      return 1
    fi
    git commit -qm "$msg" || true
  )
}

check_test_gaming() {
  local base="$1"
  local diff_added untracked_content="" uf
  diff_added="$( { git -C "$WT" diff "$base" HEAD 2>/dev/null || true; git -C "$WT" diff 2>/dev/null || true; } | grep -E '^\+[^+]' || true )"
  while IFS= read -r uf; do
    [ -f "$WT/$uf" ] || continue
    case "$uf" in .ctx/*|handoff/*) continue ;; esac
    untracked_content+="$(cat "$WT/$uf" 2>/dev/null || true)"$'\n'
  done < <(git -C "$WT" ls-files --others --exclude-standard 2>/dev/null || true)

  if printf '%s\n%s' "$diff_added" "$untracked_content" | grep -qE '\.(only|skip)\(|@pytest\.mark\.(skip|xfail)|\b(it|test|describe)\.skip\b|\bx(it|describe|test)\('; then
    echo "[$ID] ERROR: test-gaming pattern (.only/.skip/xfail) detected"
    return 1
  fi
  return 0
}

enforce_role() {
  local role="$1" base="$2" files
  files="$(changed_since "$base")"
  case "$role" in
    spec)
      local non_test_files prefix
      non_test_files="$(echo "$files" | grep -vE '(^|/)(specs|tests?)/|(\.test\.|\.spec\.|_test\.go$|test_[^/]*\.py$)' || true)"
      for prefix in $IMPL_PATHS; do
        if echo "$non_test_files" | grep -qE "(^|/)${prefix}"; then
          echo "[$ID] ROLE VIOLATION: spec touched implementation path ($prefix)"
          return 1
        fi
      done
      ;;
    impl)
      # Block deleting snapshotted test files, removing test assertions, or adding .skip/.only
      if [ -f "$WT/.ctx/test-files.list" ]; then
        local tf
        while IFS= read -r tf; do
          [ -n "$tf" ] || continue
          if [ ! -f "$WT/$tf" ]; then
            echo "[$ID] ROLE VIOLATION: impl deleted test file $tf"
            return 1
          fi
          local removed_asserts
          removed_asserts="$( { git -C "$WT" diff HEAD -- "$tf" 2>/dev/null || true; } | grep -E '^\-[^-]' || true )"
          if echo "$removed_asserts" | grep -qiE 'assert|expect\(|t\.(Error|Fatal|Fail)|it\(|test\(|def test_|func Test|exit |\[ "'; then
            echo "[$ID] ROLE VIOLATION: impl removed assertions/tests in $tf"
            return 1
          fi
        done < "$WT/.ctx/test-files.list"
      fi
      check_test_gaming "$base" || return 1
      ;;
    qa)
      local illegal
      illegal="$(echo "$files" | grep -vE '^(tests/qa/|$)' || true)"
      if [ -n "$illegal" ]; then
        echo "[$ID] ROLE VIOLATION: qa modified files outside handoff/ and tests/qa/:"
        echo "$illegal"
        return 1
      fi
      ;;
  esac
  return 0
}

revert_impl_paths_for_spec() {
  local base="$1" files non_test_files prefix f
  files="$(changed_since "$base")"
  non_test_files="$(echo "$files" | grep -vE '(^|/)(specs|tests?)/|(\.test\.|\.spec\.|_test\.go$|test_[^/]*\.py$)' || true)"
  for prefix in $IMPL_PATHS; do
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      if git -C "$WT" ls-files --error-unmatch "$f" >/dev/null 2>&1; then
        git -C "$WT" checkout -q "$base" -- "$f" 2>/dev/null || git -C "$WT" checkout -q -- "$f" 2>/dev/null || true
      else
        rm -f "$WT/$f"
      fi
    done < <(echo "$non_test_files" | grep -E "(^|/)${prefix}" || true)
  done
}

revert_test_paths_for_impl() {
  local base="$1" f
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    git -C "$WT" ls-files --error-unmatch "$f" >/dev/null 2>&1 && git -C "$WT" checkout -q HEAD -- "$f" 2>/dev/null || true
  done < <( { git -C "$WT" diff --name-only "$base" HEAD 2>/dev/null || true; git -C "$WT" diff --name-only 2>/dev/null || true; } | grep -E '(^|/)(specs|tests?)/|(\.test\.|\.spec\.|_test\.go$|test_[^/]*\.py$)|run_tests\.sh$' || true )
  while IFS= read -r f; do
    [ -f "$WT/$f" ] || continue
    case "$f" in .ctx/*|handoff/*) continue ;; esac
    grep -qE '\.(only|skip)\(|@pytest\.mark\.(skip|xfail)|\b(it|test|describe)\.skip\b|\bx(it|describe|test)\(' "$WT/$f" 2>/dev/null && rm -f "$WT/$f"
  done < <(git -C "$WT" ls-files --others --exclude-standard 2>/dev/null || true)
}

run_test_suite() {
  local rc=0
  (cd "$WT" && "$DIR/run_tests.sh" > handoff/test-output.txt 2>&1) || rc=$?
  tail -n "$TEST_OUTPUT_LINES" "$WT/handoff/test-output.txt" > "$WT/handoff/test-summary.txt" 2>/dev/null || true
  return "$rc"
}

run_with_timeout() {
  if [ "$WORKER_TIMEOUT" -gt 0 ] && command -v timeout >/dev/null 2>&1; then
    timeout "$WORKER_TIMEOUT" "$@"
  else
    "$@"
  fi
}

inline_scoped_files() {
  local candidates p count=0
  candidates="$(grep -oE '[A-Za-z0-9_./-]+\.[A-Za-z0-9]+' "$WT/.ctx/task.md" 2>/dev/null | sort -u || true)"
  for p in $candidates; do
    [ -f "$WT/$p" ] || continue
    local lines
    lines="$(wc -l < "$WT/$p" 2>/dev/null || echo 999)"
    if [ "$lines" -le 150 ] && [ "$count" -lt 4 ]; then
      printf '\n--- %s ---\n' "$p"
      cat "$WT/$p"
      count=$((count + 1))
    fi
  done
}

invoke_worker() {
  local prompt="$1" model_override="${2:-$WORKER_MODEL}"
  printf '%s' "$prompt" > "$WT/.ctx/.prompt.txt"
  case "$WORKER_CLI" in
    opencode)
      local args=(run --auto)
      [ -n "$model_override" ] && args+=(-m "$model_override")
      (cd "$WT" && run_with_timeout "$RESOLVED_BIN" "${args[@]}" "$prompt")
      ;;
    claude)
      local args=(-p "$prompt" --dangerously-skip-permissions)
      [ -n "$model_override" ] && args+=(--model "$model_override")
      (cd "$WT" && run_with_timeout "$RESOLVED_BIN" "${args[@]}")
      ;;
    codex)
      local args=(exec -s workspace-write -c 'approval_policy="never"')
      [ -n "$model_override" ] && args+=(-m "$model_override")
      (cd "$WT" && run_with_timeout "$RESOLVED_BIN" "${args[@]}" "$prompt")
      ;;
    gemini)
      local args=(-p "$prompt" --yolo)
      [ -n "$model_override" ] && args+=(-m "$model_override")
      (cd "$WT" && run_with_timeout "$RESOLVED_BIN" "${args[@]}")
      ;;
    custom)
      (cd "$WT" && PROMPT="$prompt" PROMPT_FILE="$WT/.ctx/.prompt.txt" MODEL_OVERRIDE="$model_override" run_with_timeout bash -c "$WORKER_CMD")
      ;;
    *) echo "Unsupported WORKER_CLI '$WORKER_CLI'." >&2; return 1 ;;
  esac
}

run() {  # run <role> [extra] [model_override]
  local role="$1" extra="${2:-}" default_model="$WORKER_MODEL"
  [ "$role" = "spec" ] && [ -n "$SPEC_MODEL" ] && default_model="$SPEC_MODEL"
  [ "$role" = "qa" ] && [ -n "$QA_MODEL" ] && default_model="$QA_MODEL"
  local model_override="${3:-$default_model}"

  local ctx_lines="" scoped_block=""
  [ -f "$WT/.ctx/PLAN.md" ] && ctx_lines+="- Feature plan: .ctx/PLAN.md"$'\n'
  [ -d "$WT/.ctx/log" ] && [ -n "$(ls -A "$WT/.ctx/log" 2>/dev/null)" ] && ctx_lines+="- Completed task notes: .ctx/log/"$'\n'
  [ -f "$WT/handoff/spec.md" ] && ctx_lines+="- Spec notes: handoff/spec.md"$'\n'
  [ -f "$WT/handoff/test-summary.txt" ] && ctx_lines+="- Failing test summary: handoff/test-summary.txt"$'\n'
  [ -f "$WT/handoff/qa.md" ] && ctx_lines+="- Previous QA feedback: handoff/qa.md"$'\n'
  [ -f "$WT/handoff/diff.patch" ] && [ "$role" = "qa" ] && ctx_lines+="- Implementation diff: handoff/diff.patch"$'\n'

  if [ "$role" != "qa" ]; then
    scoped_block="$(inline_scoped_files)"
  fi

  local prompt
  prompt="$(cat "$ROLES_DIR/$role.md")

Task (.ctx/task.md):
$(cat "$WT/.ctx/task.md")
${scoped_block:+
Scoped Files:$scoped_block}

${ctx_lines:+Context:
$ctx_lines}Test command: $DIR/run_tests.sh (run from your current directory).
${extra:+$extra
}Write your output to handoff/$role.md and exit."
  invoke_worker "$prompt" "$model_override"
}

check_blocked() {
  local f="$WT/handoff/$1.md"
  if [ -f "$f" ] && head -n 1 "$f" 2>/dev/null | grep -qiE '^[[:space:]]*BLOCKED:'; then
    echo "[$ID] $1 reported BLOCKED: $(head -n 1 "$f")"
    return 0
  fi
  return 1
}

run_impl_attempt() {
  local base="$1" extra="$2" model_override="${3:-$WORKER_MODEL}" allow_retry="${4:-0}"
  ATTEMPTS=$((ATTEMPTS + 1))
  run impl "$extra" "$model_override" || fail impl-agent
  if check_blocked impl; then status blocked; exit 1; fi
  if ! enforce_role impl "$base"; then
    if [ "$allow_retry" = "1" ]; then
      echo "[$ID] impl removed/skipped tests; reverting test files and retrying"
      revert_test_paths_for_impl "$base"
      printf 'ERROR: Your previous attempt removed assertions or skipped tests. Those changes were reverted.\nFix the implementation ONLY.\n' > "$WT/handoff/test-summary.txt"
      return 1
    fi
    fail "role-violation:impl"
  fi
  run_test_suite
}

echo "[$(date +%T)] [$ID] phase=$PHASE speed=$SPEED worker=$WORKER_CLI max_impl=$MAX_IMPL max_qa=$MAX_QA timeout=${WORKER_TIMEOUT}s"

case "$PHASE" in
spec)
  status spec_running
  prep
  BASE="$(git -C "$WT" merge-base "$FEATURE_BRANCH" HEAD)"
  run spec || fail spec-agent
  if check_blocked spec; then status blocked; exit 1; fi
  if ! enforce_role spec "$BASE"; then
    echo "[$ID] spec touched implementation files; reverting IMPL_PATHS and retrying once"
    revert_impl_paths_for_spec "$BASE"
    run spec "RETRY: Your previous attempt modified implementation files. ONLY edit test/spec files." || fail spec-agent
    if check_blocked spec; then status blocked; exit 1; fi
    enforce_role spec "$BASE" || fail "role-violation:spec"
  fi
  snapshot_tests
  if [ "$REQUIRE_RED_SPEC" = "1" ] && run_test_suite; then
    echo "[$ID] spec tests already pass before implementation; retrying spec once"
    run spec "RETRY: Tests already pass on the current code. Add assertions that fail until the task is implemented." || fail spec-agent
    if check_blocked spec; then status blocked; exit 1; fi
    enforce_role spec "$BASE" || fail "role-violation:spec"
    snapshot_tests
    if run_test_suite; then
      echo "[$ID] ERROR: spec tests still pass before implementation (REQUIRE_RED_SPEC=1)"
      fail "spec-not-red"
    fi
  fi
  safe_commit "$ID: spec + tests" || fail env-staged
  status spec_done
  ;;

build)
  status build_running
  prep
  BASE="$(git -C "$WT" merge-base "$FEATURE_BRANCH" HEAD)"

  if [ "$MAX_QA" -le 0 ]; then
    green=0
    for i in $(seq 1 "$MAX_IMPL"); do
      echo "[$ID] impl (fast/no-qa) attempt $i/$MAX_IMPL"
      retry_flag="0"
      { [ "$i" -lt "$MAX_IMPL" ] || [ -n "$ESCALATE_MODEL" ]; } && retry_flag="1"
      if run_impl_attempt "$BASE" "Fast mode: 1) reproduce the bug with a test if needed, 2) identify the root cause, 3) implement the fix and verify all tests pass." "" "$retry_flag"; then
        green=1; break
      fi
    done
    if [ "$green" -eq 0 ] && [ -n "$ESCALATE_MODEL" ]; then
      echo "[$ID] escalating impl to $ESCALATE_MODEL"
      run_impl_attempt "$BASE" "Escalation attempt after $MAX_IMPL failures. Check handoff/test-summary.txt and fix the root cause." "$ESCALATE_MODEL" "0" && green=1
    fi
    [ "$green" -eq 1 ] || fail tests
    safe_commit "$ID: implementation (fast)" || fail env-staged
    git -C "$WT" rev-parse HEAD > "$PLAN_DIR/status/$ID.green_sha"
    mkdir -p "$PLAN_DIR/log/$ID" && cp -r "$WT/handoff/." "$PLAN_DIR/log/$ID/"
    status approved
    exit 0
  fi

  QA_DIFF_BASE="$BASE"
  for round in $(seq 1 "$MAX_QA"); do
    green=0
    for i in $(seq 1 "$MAX_IMPL"); do
      echo "[$ID] impl round $round attempt $i/$MAX_IMPL"
      retry_flag="0"
      { [ "$i" -lt "$MAX_IMPL" ] || [ -n "$ESCALATE_MODEL" ]; } && retry_flag="1"
      if run_impl_attempt "$BASE" "" "" "$retry_flag"; then
        green=1; break
      fi
    done
    if [ "$green" -eq 0 ] && [ -n "$ESCALATE_MODEL" ]; then
      echo "[$ID] escalating impl to $ESCALATE_MODEL"
      run_impl_attempt "$BASE" "Escalation attempt after $MAX_IMPL failures. Check handoff/test-summary.txt and fix the root cause." "$ESCALATE_MODEL" "0" && green=1
    fi
    [ "$green" -eq 1 ] || fail tests
    safe_commit "$ID: implementation (round $round)" || fail env-staged

    echo "[$ID] qa round $round"
    QA_BASE="$(git -C "$WT" rev-parse HEAD)"
    git -C "$WT" diff "$QA_DIFF_BASE" HEAD > "$WT/handoff/diff.patch" 2>/dev/null || true
    if [ "$round" -eq 1 ]; then
      run qa "Review handoff/diff.patch against .ctx/task.md." || fail qa-agent
    else
      run qa "Scoped re-review (round $round): handoff/diff.patch contains ONLY the fixes since round $((round - 1)). Verify each finding in handoff/qa.md is addressed." || fail qa-agent
    fi
    enforce_role qa "$QA_BASE" || fail "role-violation:qa"
    if head -n 3 "$WT/handoff/qa.md" 2>/dev/null | grep -qiE '^[[:space:]]*APPROVED\b'; then
      echo "$QA_BASE" > "$PLAN_DIR/status/$ID.green_sha"
      mkdir -p "$PLAN_DIR/log/$ID" && cp -r "$WT/handoff/." "$PLAN_DIR/log/$ID/"
      status approved
      exit 0
    fi
    QA_DIFF_BASE="$QA_BASE"
  done
  fail qa
  ;;

*) echo "Unknown phase: $PHASE (expected: spec, build, or quick)" >&2; exit 1 ;;
esac
