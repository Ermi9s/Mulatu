#!/usr/bin/env bash
# Usage: ./mulatu/task.sh <task-id> <spec|build|quick> [--speed fast|balanced|thorough] [--worker <cli>] [--model <model>]
# Runs one pipeline phase for one task inside its own isolated git worktree.
# All output goes to mulatu/plan/logs/<id>.log; progress is in mulatu/plan/status/<id>.
#
# Speed presets (set via --speed or SPEED env var; default: balanced):
#   fast     - Bugfixes & small tweaks: skips spec & QA (MAX_IMPL=2, MAX_QA=0). Use with 'quick' or 'build'.
#   balanced - Standard features: 1 QA round, up to 3 impl attempts (MAX_IMPL=3, MAX_QA=1).
#   thorough - Complex/critical work or weak models: full rigor (MAX_IMPL=5, MAX_QA=2).
#
# Env overrides:
#   SPEED, MAX_IMPL, MAX_QA, IMPL_PATHS (default "src/"), TEST_PATHS (default "tests/ specs/"),
#   WORKER_CLI, WORKER_BIN, WORKER_MODEL, SPEC_MODEL, QA_MODEL, ESCALATE_MODEL, WORKER_CMD,
#   WORKER_TIMEOUT (default 600s, 0=none), REQUIRE_RED_SPEC (default 1),
#   TEST_OUTPUT_LINES (default 80), FEATURE_BRANCH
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
    --speed)   SPEED="${2:?--speed requires a value (fast|balanced|thorough)}"; shift 2 ;;
    --speed=*) SPEED="${1#--speed=}"; shift ;;
    --worker)  WORKER_CLI="${2:?--worker requires a value}"; shift 2 ;;
    --worker=*) WORKER_CLI="${1#--worker=}"; shift ;;
    --model)   WORKER_MODEL="${2:?--model requires a value}"; shift 2 ;;
    --model=*) WORKER_MODEL="${1#--model=}"; shift ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
done

# 'quick' is a shorthand for fast-mode build (no separate spec phase required)
if [ "$PHASE" = "quick" ]; then
  SPEED="${SPEED:-fast}"
  PHASE="build"
fi

SPEED="${SPEED:-balanced}"

case "$SPEED" in
  fast)     DEFAULT_IMPL=2; DEFAULT_QA=0 ;;
  balanced) DEFAULT_IMPL=3; DEFAULT_QA=1 ;;
  thorough) DEFAULT_IMPL=5; DEFAULT_QA=2 ;;
  *)
    echo "Unknown SPEED preset '$SPEED'. Expected: fast, balanced, or thorough." >&2
    exit 1
    ;;
esac

MAX_IMPL="${MAX_IMPL:-$DEFAULT_IMPL}"
MAX_QA="${MAX_QA:-$DEFAULT_QA}"
FEATURE_BRANCH="${FEATURE_BRANCH:-$(git -C "$ROOT" rev-parse --abbrev-ref HEAD)}"
WT="$(dirname "$ROOT")/.wt-$(basename "$ROOT")/$ID"

# Resolve worker CLI if not using a custom WORKER_CMD
if [ -n "$WORKER_CMD" ]; then
  WORKER_CLI="custom"
elif [ -z "$WORKER_CLI" ]; then
  for candidate in opencode claude codex gemini; do
    if command -v "$candidate" >/dev/null 2>&1; then
      WORKER_CLI="$candidate"
      break
    fi
  done
  if [ -z "$WORKER_CLI" ] && [ -x "$HOME/.opencode/bin/opencode" ]; then
    WORKER_CLI="opencode"
  fi
  WORKER_CLI="${WORKER_CLI:-opencode}"
fi

resolve_bin() {
  local name="$1"
  if [ -n "$WORKER_BIN" ]; then
    echo "$WORKER_BIN"
    return
  fi
  local found
  found="$(command -v "$name" 2>/dev/null || true)"
  if [ -z "$found" ] && [ "$name" = "opencode" ] && [ -x "$HOME/.opencode/bin/opencode" ]; then
    found="$HOME/.opencode/bin/opencode"
  fi
  echo "$found"
}

if [ "$WORKER_CLI" != "custom" ]; then
  RESOLVED_BIN="$(resolve_bin "$WORKER_CLI")"
  if [ -z "$RESOLVED_BIN" ] || [ ! -x "$RESOLVED_BIN" ]; then
    echo "Worker CLI '$WORKER_CLI' not found. Install it or set WORKER_CLI / WORKER_BIN / WORKER_CMD." >&2
    exit 1
  fi
fi

mkdir -p "$PLAN_DIR/status" "$PLAN_DIR/logs"

# Atomic per-task lock so two runs of the same task cannot collide in one worktree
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

write_summary() {
  local st="$1"
  local dur=$(( $(date +%s) - START_TS ))
  local files=""
  if [ -d "$WT/.git" ] || [ -f "$WT/.git" ]; then
    local base
    base="$(git -C "$WT" merge-base "$FEATURE_BRANCH" HEAD 2>/dev/null || echo HEAD)"
    files="$( { git -C "$WT" diff --name-only "$base" HEAD 2>/dev/null || true; git -C "$WT" diff --name-only 2>/dev/null || true; } | grep -vE '^(\.ctx/|handoff/)' | sort -u | tr '\n' ',' | sed 's/,$//' )"
  fi
  printf 'id=%s status=%s speed=%s phase=%s attempts=%s duration_s=%s files=%s\n' \
    "$ID" "$st" "$SPEED" "$PHASE" "$ATTEMPTS" "$dur" "${files:-none}" > "$PLAN_DIR/status/$ID.summary"
}

status() {
  echo "$1" > "$PLAN_DIR/status/$ID"
  echo "[$(date +%T)] [$ID] status: $1"
  write_summary "$1"
}
fail() { status "failed:$1"; exit 1; }

[ -f "$PLAN_DIR/tasks/$ID.md" ] || fail "no-task-file"

# ---- worktree (created on first use, reused afterwards)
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
  if [ -x "$DIR/worktree_setup.sh" ] && [ ! -f "$WT/.ctx/.setup-done" ]; then
    (cd "$WT" && "$DIR/worktree_setup.sh") || fail worktree-setup
    touch "$WT/.ctx/.setup-done"
  fi
}

# List non-scratch files modified or untracked in the worktree since $1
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

# Snapshot checksums of test & spec files so impl cannot tamper with them
snapshot_tests() {
  local out="$WT/.ctx/test-checksums.sha256"
  : > "$out"
  (
    cd "$WT"
    {
      # Configured TEST_PATHS prefixes
      for tp in $TEST_PATHS; do
        tp="${tp#./}"
        tp="${tp%/}"
        [ -d "$tp" ] && find "./$tp" -type f
      done
      # Common test file patterns anywhere in the repo
      find . -maxdepth 6 \
        \( -path './.git' -o -path './.ctx' -o -path './handoff' -o -path './node_modules' -o -path './.venv' -o -path "./$(basename "$DIR")" \) -prune \
        -o -type f \( \
          -name '*.test.*' -o -name '*.spec.*' -o -name 'test_*.py' -o -name '*_test.go' \
          -o -name 'run_tests.sh' \
        \) -print
    } | sort -u | while read -r f; do
      [ -f "$f" ] && sha256sum "$f"
    done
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

verify_test_checksums() {
  local snap="$WT/.ctx/test-checksums.sha256"
  [ -s "$snap" ] || return 0
  (cd "$WT" && sha256sum -c --status "$snap")
}

check_test_gaming() {
  local base="$1"
  local diff_added
  diff_added="$( { git -C "$WT" diff "$base" HEAD 2>/dev/null || true; git -C "$WT" diff 2>/dev/null || true; } | grep -E '^\+[^+]' || true )"
  local untracked_content=""
  local uf
  while IFS= read -r uf; do
    [ -f "$WT/$uf" ] || continue
    case "$uf" in
      .ctx/*|handoff/*) continue ;;
    esac
    untracked_content+="$(cat "$WT/$uf" 2>/dev/null || true)"$'\n'
  done < <(git -C "$WT" ls-files --others --exclude-standard 2>/dev/null || true)

  if printf '%s\n%s' "$diff_added" "$untracked_content" | grep -qE '\.(only|skip)\(|@pytest\.mark\.(skip|xfail)|\b(it|test|describe)\.skip\b|\bx(it|describe|test)\('; then
    echo "[$ID] ERROR: test-gaming pattern (.only/.skip/xfail) detected in impl diff"
    return 1
  fi
  return 0
}

enforce_role() {
  local role="$1"
  local base="$2"
  local files
  files="$(changed_since "$base")"

  case "$role" in
    spec)
      # Exempt test files & specs (supports Go *_test.go and colocated *.test.* inside IMPL_PATHS)
      local non_test_files
      non_test_files="$(echo "$files" | grep -vE '(^|/)(specs|tests?)/|(\.test\.|\.spec\.|_test\.go$|test_[^/]*\.py$)' || true)"
      local prefix
      for prefix in $IMPL_PATHS; do
        if echo "$non_test_files" | grep -qE "(^|/)${prefix}"; then
          echo "[$ID] ROLE VIOLATION: spec touched implementation path ($prefix):"
          echo "$non_test_files" | grep -E "(^|/)${prefix}"
          return 1
        fi
      done
      ;;
    impl)
      if [ -f "$WT/.ctx/test-checksums.sha256" ] && ! verify_test_checksums; then
        echo "[$ID] ROLE VIOLATION: impl modified or deleted spec/test files"
        return 1
      fi
      check_test_gaming "$base" || return 1
      ;;
    qa)
      # QA may only create/modify handoff/ (already excluded) and tests/qa/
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

run_test_suite() {
  local rc=0
  if (cd "$WT" && "$DIR/run_tests.sh" > handoff/test-output.txt 2>&1); then
    rc=0
  else
    rc=$?
  fi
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

invoke_worker() {
  local prompt="$1"
  local model_override="${2:-$WORKER_MODEL}"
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
      local args=(exec)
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
    *)
      echo "Unsupported WORKER_CLI '$WORKER_CLI'. Use opencode|claude|codex|gemini|custom." >&2
      return 1
      ;;
  esac
}

run() {  # run <role> [extra instructions] [model_override]
  local role="$1"
  local extra="${2:-}"
  local default_model="$WORKER_MODEL"
  [ "$role" = "spec" ] && [ -n "$SPEC_MODEL" ] && default_model="$SPEC_MODEL"
  [ "$role" = "qa" ] && [ -n "$QA_MODEL" ] && default_model="$QA_MODEL"
  local model_override="${3:-$default_model}"

  local ctx_lines=""
  [ -f "$WT/.ctx/PLAN.md" ] && ctx_lines+="- Feature plan: .ctx/PLAN.md"$'\n'
  [ -d "$WT/.ctx/log" ] && [ -n "$(ls -A "$WT/.ctx/log" 2>/dev/null)" ] && ctx_lines+="- Completed task notes: .ctx/log/"$'\n'
  [ -f "$WT/handoff/spec.md" ] && ctx_lines+="- Spec notes: handoff/spec.md"$'\n'
  [ -f "$WT/handoff/test-summary.txt" ] && ctx_lines+="- Failing test summary: handoff/test-summary.txt"$'\n'
  [ -f "$WT/handoff/qa.md" ] && ctx_lines+="- Previous QA feedback: handoff/qa.md"$'\n'
  [ -f "$WT/handoff/diff.patch" ] && [ "$role" = "qa" ] && ctx_lines+="- Implementation diff: handoff/diff.patch"$'\n'

  local prompt
  prompt="$(cat "$ROLES_DIR/$role.md")

Task (.ctx/task.md):
$(cat "$WT/.ctx/task.md")

${ctx_lines:+Context:
$ctx_lines}Test command: $DIR/run_tests.sh (run from your current directory).
${extra:+$extra
}Write your output to handoff/$role.md and exit."
  invoke_worker "$prompt" "$model_override"
}

revert_impl_paths_for_spec() {
  local base="$1"
  local files non_test_files
  files="$(changed_since "$base")"
  non_test_files="$(echo "$files" | grep -vE '(^|/)(specs|tests?)/|(\.test\.|\.spec\.|_test\.go$|test_[^/]*\.py$)' || true)"
  local prefix f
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

check_blocked() {
  local role="$1"
  local f="$WT/handoff/$role.md"
  if [ -f "$f" ] && head -n 1 "$f" 2>/dev/null | grep -qiE '^[[:space:]]*BLOCKED:'; then
    echo "[$ID] $role reported BLOCKED: $(head -n 1 "$f")"
    return 0
  fi
  return 1
}

run_impl_attempt() {
  local base="$1"
  local extra="$2"
  local model_override="${3:-$WORKER_MODEL}"
  ATTEMPTS=$((ATTEMPTS + 1))
  run impl "$extra" "$model_override" || fail impl-agent
  if check_blocked impl; then
    status blocked
    exit 1
  fi
  enforce_role impl "$base" || fail "role-violation:impl"
  run_test_suite
}

echo "[$(date +%T)] [$ID] phase=$PHASE speed=$SPEED worker=$WORKER_CLI max_impl=$MAX_IMPL max_qa=$MAX_QA timeout=${WORKER_TIMEOUT}s"

case "$PHASE" in
spec)
  status spec_running
  prep
  BASE="$(git -C "$WT" merge-base "$FEATURE_BRANCH" HEAD)"
  run spec || fail spec-agent
  if check_blocked spec; then
    status blocked
    exit 1
  fi
  if ! enforce_role spec "$BASE"; then
    echo "[$ID] spec touched implementation files; reverting IMPL_PATHS and retrying once"
    revert_impl_paths_for_spec "$BASE"
    run spec "RETRY: Your previous attempt modified implementation files. ONLY edit test/spec files." || fail spec-agent
    if check_blocked spec; then
      status blocked
      exit 1
    fi
    enforce_role spec "$BASE" || fail "role-violation:spec"
  fi
  snapshot_tests
  if [ "$REQUIRE_RED_SPEC" = "1" ]; then
    if run_test_suite; then
      echo "[$ID] ERROR: spec tests already pass before implementation (REQUIRE_RED_SPEC=1)"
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

  # When MAX_QA=0 (e.g. fast mode), run impl+test loop without a QA review round
  if [ "$MAX_QA" -le 0 ]; then
    green=0
    for i in $(seq 1 "$MAX_IMPL"); do
      echo "[$ID] impl (fast/no-qa) attempt $i/$MAX_IMPL"
      if run_impl_attempt "$BASE" "Fast mode: 1) reproduce the bug with a test if needed, 2) identify the root cause, 3) implement the fix and verify all tests pass."; then
        green=1; break
      fi
    done
    if [ "$green" -eq 0 ] && [ -n "$ESCALATE_MODEL" ]; then
      echo "[$ID] escalating impl to $ESCALATE_MODEL"
      if run_impl_attempt "$BASE" "Escalation attempt after $MAX_IMPL failures. Check handoff/test-summary.txt and fix the root cause." "$ESCALATE_MODEL"; then
        green=1
      fi
    fi
    [ "$green" -eq 1 ] || fail tests
    safe_commit "$ID: implementation (fast)" || fail env-staged
    mkdir -p "$PLAN_DIR/log/$ID" && cp -r "$WT/handoff/." "$PLAN_DIR/log/$ID/"
    status approved
    exit 0
  fi

  QA_DIFF_BASE="$BASE"
  for round in $(seq 1 "$MAX_QA"); do
    green=0
    for i in $(seq 1 "$MAX_IMPL"); do
      echo "[$ID] impl round $round attempt $i/$MAX_IMPL"
      if run_impl_attempt "$BASE" ""; then
        green=1; break
      fi
    done
    if [ "$green" -eq 0 ] && [ -n "$ESCALATE_MODEL" ]; then
      echo "[$ID] escalating impl to $ESCALATE_MODEL"
      if run_impl_attempt "$BASE" "Escalation attempt after $MAX_IMPL failures. Check handoff/test-summary.txt and fix the root cause." "$ESCALATE_MODEL"; then
        green=1
      fi
    fi
    [ "$green" -eq 1 ] || fail tests
    safe_commit "$ID: implementation (round $round)" || fail env-staged

    echo "[$ID] qa round $round"
    QA_BASE="$(git -C "$WT" rev-parse HEAD)"
    git -C "$WT" diff "$QA_DIFF_BASE" HEAD > "$WT/handoff/diff.patch" 2>/dev/null || true
    if [ "$round" -eq 1 ]; then
      run qa "Review handoff/diff.patch against .ctx/task.md." || fail qa-agent
    else
      run qa "Scoped re-review (round $round): handoff/diff.patch contains ONLY the fixes since round $((round - 1)). Verify each finding in handoff/qa.md is addressed without new regressions." || fail qa-agent
    fi
    enforce_role qa "$QA_BASE" || fail "role-violation:qa"
    if head -n 3 "$WT/handoff/qa.md" 2>/dev/null | grep -qiE '^[[:space:]]*APPROVED\b'; then
      mkdir -p "$PLAN_DIR/log/$ID" && cp -r "$WT/handoff/." "$PLAN_DIR/log/$ID/"
      status approved
      exit 0
    fi
    QA_DIFF_BASE="$QA_BASE"
  done
  fail qa
  ;;

*)
  echo "Unknown phase: $PHASE (expected: spec, build, or quick)" >&2
  exit 1
  ;;
esac
