#!/usr/bin/env bash
# Usage: ./mulatu/task.sh <task-id> <spec|build|quick> [--speed fast|balanced|thorough] [--worker <cli>] [--model <model>] [--tier <cheap|standard|strong|local>]
# Runs one pipeline phase for one task inside its own isolated git worktree.
# All output goes to mulatu/plan/logs/<id>.log; progress is in mulatu/plan/status/<id>;
# per-attempt telemetry is appended to mulatu/plan/metrics.jsonl.
#
# Speed presets (set via --speed or SPEED env var; default: balanced):
#   fast     - Bugfixes & small tweaks: skips spec & QA (MAX_IMPL=2, MAX_QA=0). Use with 'quick' or 'build'.
#   balanced - Standard features: 1 QA round, up to 3 impl attempts (MAX_IMPL=3, MAX_QA=1).
#   thorough - Complex/critical work or weak models: full rigor (MAX_IMPL=5, MAX_QA=2).
#
# Precedence (highest to lowest):
#   CLI flags (--speed/--worker/--model/--tier) > Env vars > Task-file headers > plan/roster.conf > auto-detect
#
# Env overrides:
#   SPEED, TIER, MAX_IMPL, MAX_QA, IMPL_PATHS (default "src/"), TEST_PATHS (default "tests/ specs/"),
#   WORKER_CLI, WORKER_BIN, WORKER_MODEL, WORKER_CMD,
#   SPEC_CLI, SPEC_MODEL, IMPL_CLI, IMPL_MODEL, QA_CLI, QA_MODEL, ESCALATE_CLI, ESCALATE_MODEL,
#   WORKER_TIMEOUT (default 600s, 0=none), REQUIRE_RED_SPEC (default 1),
#   TEST_OUTPUT_LINES (default 80), FEATURE_BRANCH
set -uo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(git rev-parse --show-toplevel 2>/dev/null || dirname "$DIR")"
PLAN_DIR="$DIR/plan"
ROLES_DIR="$DIR/roles"
ROSTER_FILE="${ROSTER_FILE:-$PLAN_DIR/roster.conf}"

if [ $# -lt 2 ]; then
  echo "Usage: $0 <task-id> <spec|build|quick> [--speed fast|balanced|thorough] [--worker <cli>] [--model <model>] [--tier <cheap|standard|strong|local>]" >&2
  exit 1
fi

ID="$1"
PHASE="$2"
shift 2

SPEED="${SPEED:-}"
TIER="${TIER:-}"
WORKER_CLI="${WORKER_CLI:-}"
WORKER_MODEL="${WORKER_MODEL:-}"
SPEC_CLI="${SPEC_CLI:-}"
SPEC_MODEL="${SPEC_MODEL:-}"
IMPL_CLI="${IMPL_CLI:-}"
IMPL_MODEL="${IMPL_MODEL:-}"
QA_CLI="${QA_CLI:-}"
QA_MODEL="${QA_MODEL:-}"
ESCALATE_CLI="${ESCALATE_CLI:-}"
ESCALATE_MODEL="${ESCALATE_MODEL:-}"
WORKER_BIN="${WORKER_BIN:-}"
WORKER_CMD="${WORKER_CMD:-}"
WORKER_TIMEOUT="${WORKER_TIMEOUT:-600}"
REQUIRE_RED_SPEC="${REQUIRE_RED_SPEC:-1}"
TEST_OUTPUT_LINES="${TEST_OUTPUT_LINES:-80}"
IMPL_PATHS="${IMPL_PATHS:-src/}"
TEST_PATHS="${TEST_PATHS:-tests/ specs/}"

CLI_WORKER=""
CLI_MODEL=""
CLI_TIER=""
CLI_SPEED=""

while [ $# -gt 0 ]; do
  case "$1" in
    --speed)    CLI_SPEED="${2:?--speed requires a value (fast|balanced|thorough)}"; shift 2 ;;
    --speed=*)  CLI_SPEED="${1#--speed=}"; shift ;;
    --worker)   CLI_WORKER="${2:?--worker requires a value}"; shift 2 ;;
    --worker=*) CLI_WORKER="${1#--worker=}"; shift ;;
    --model)    CLI_MODEL="${2:?--model requires a value}"; shift 2 ;;
    --model=*)  CLI_MODEL="${1#--model=}"; shift ;;
    --tier)     CLI_TIER="${2:?--tier requires a value}"; shift 2 ;;
    --tier=*)   CLI_TIER="${1#--tier=}"; shift ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
done

[ -n "$CLI_SPEED" ]  && SPEED="$CLI_SPEED"
[ -n "$CLI_WORKER" ] && WORKER_CLI="$CLI_WORKER"
[ -n "$CLI_MODEL" ]  && WORKER_MODEL="$CLI_MODEL"
[ -n "$CLI_TIER" ]   && TIER="$CLI_TIER"

# Load machine-local roster.conf if present (without clobbering env/CLI vars)
TIER_CHEAP=""
TIER_STANDARD=""
TIER_STRONG=""
TIER_LOCAL=""
if [ -f "$ROSTER_FILE" ]; then
  # shellcheck source=/dev/null
  . "$ROSTER_FILE"
fi

# Parse optional task-file headers (lowest priority before roster/auto-detect)
TASK_FILE="$PLAN_DIR/tasks/$ID.md"
TASK_SPEED=""
TASK_TIER=""
TASK_SPEC_TIER=""
TASK_IMPL_TIER=""
TASK_QA_TIER=""
TASK_ESCALATE_TIER=""
if [ -f "$TASK_FILE" ]; then
  read_task_header() {
    grep -im1 "^$1:[[:space:]]*" "$TASK_FILE" 2>/dev/null | sed -E "s/^$1:[[:space:]]*//I; s/[[:space:]]+$//" || true
  }
  TASK_SPEED="$(read_task_header "Speed")"
  TASK_TIER="$(read_task_header "Tier")"
  TASK_SPEC_TIER="$(read_task_header "Spec-Tier")"
  TASK_IMPL_TIER="$(read_task_header "Impl-Tier")"
  TASK_QA_TIER="$(read_task_header "QA-Tier")"
  TASK_ESCALATE_TIER="$(read_task_header "Escalate-Tier")"
fi

SPEED="${SPEED:-$TASK_SPEED}"
TIER="${TIER:-$TASK_TIER}"

# 'quick' is a shorthand for fast-mode build (no separate spec phase required)
if [ "$PHASE" = "quick" ]; then
  SPEED="${SPEED:-fast}"
  PHASE="build"
fi

SPEED="${SPEED:-balanced}"

case "$SPEED" in
  fast)     DEFAULT_IMPL=2; DEFAULT_QA=0 ;;
  balanced) DEFAULT_IMPL=3; DEFAULT_QA=2 ;;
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

# Resolve a tier name (cheap|standard|strong|local) to "cli:model" via roster.conf
lookup_tier() {
  local t
  t="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
  case "$t" in
    cheap)    echo "${TIER_CHEAP:-}" ;;
    standard) echo "${TIER_STANDARD:-}" ;;
    strong)   echo "${TIER_STRONG:-}" ;;
    local)    echo "${TIER_LOCAL:-}" ;;
    *)        echo "" ;;
  esac
}

# Resolve default WORKER_CLI if not using a custom WORKER_CMD
auto_detect_cli() {
  local candidate
  for candidate in opencode claude codex gemini; do
    if command -v "$candidate" >/dev/null 2>&1; then
      echo "$candidate"
      return
    fi
    if [ -x "$HOME/.npm-global/bin/$candidate" ]; then
      echo "$candidate"
      return
    fi
  done
  if [ -x "$HOME/.opencode/bin/opencode" ]; then
    echo "opencode"
    return
  fi
  echo "opencode"
}

if [ -n "$WORKER_CMD" ]; then
  WORKER_CLI="custom"
elif [ -z "$WORKER_CLI" ]; then
  if [ -n "$TIER" ]; then
    tier_spec="$(lookup_tier "$TIER")"
    if [ -n "$tier_spec" ]; then
      WORKER_CLI="${tier_spec%%:*}"
      [ -z "$WORKER_MODEL" ] && [ "${tier_spec#*:}" != "$tier_spec" ] && WORKER_MODEL="${tier_spec#*:}"
    fi
  fi
  [ -z "$WORKER_CLI" ] && WORKER_CLI="$(auto_detect_cli)"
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
  if [ -z "$found" ] && [ -x "$HOME/.npm-global/bin/$name" ]; then
    found="$HOME/.npm-global/bin/$name"
  fi
  echo "$found"
}

# Resolve (cli, model) for a given role with explicit precedence:
#   CLI flags (--worker/--model) > role env (SPEC_CLI/SPEC_MODEL) > task *-Tier > global WORKER_CLI/WORKER_MODEL
resolve_role_worker() {
  local role="$1"
  local r_cli="" r_model="" r_tier=""
  case "$role" in
    spec)     r_cli="$SPEC_CLI"; r_model="$SPEC_MODEL"; r_tier="$TASK_SPEC_TIER" ;;
    impl)     r_cli="$IMPL_CLI"; r_model="$IMPL_MODEL"; r_tier="$TASK_IMPL_TIER" ;;
    qa)       r_cli="$QA_CLI"; r_model="$QA_MODEL"; r_tier="$TASK_QA_TIER" ;;
    escalate) r_cli="$ESCALATE_CLI"; r_model="$ESCALATE_MODEL"; r_tier="$TASK_ESCALATE_TIER" ;;
  esac

  # Apply task-level role tier only if role env and CLI flags didn't set it
  if [ -n "$r_tier" ]; then
    local ts
    ts="$(lookup_tier "$r_tier")"
    if [ -n "$ts" ]; then
      [ -z "$r_cli" ] && [ -z "$CLI_WORKER" ] && r_cli="${ts%%:*}"
      [ -z "$r_model" ] && [ -z "$CLI_MODEL" ] && [ "${ts#*:}" != "$ts" ] && r_model="${ts#*:}"
    fi
  fi

  # For escalate, fall back to impl CLI if ESCALATE_CLI is unset
  if [ "$role" = "escalate" ] && [ -z "$r_cli" ]; then
    r_cli="${IMPL_CLI:-$WORKER_CLI}"
  fi

  [ -z "$r_cli" ] && r_cli="$WORKER_CLI"
  [ -z "$r_model" ] && r_model="$WORKER_MODEL"
  echo "$r_cli|$r_model"
}

verify_role_bin() {
  local role="$1"
  local pair cli bin
  pair="$(resolve_role_worker "$role")"
  cli="${pair%%|*}"
  if [ "$cli" != "custom" ]; then
    bin="$(resolve_bin "$cli")"
    if [ -z "$bin" ] || [ ! -x "$bin" ]; then
      echo "Worker CLI '$cli' (for role '$role') not found. Install it or set WORKER_CLI / ${role^^}_CLI / WORKER_BIN / WORKER_CMD." >&2
      exit 1
    fi
  fi
}

# Verify binaries up front for roles that may run in this phase
if [ "$PHASE" = "spec" ]; then
  verify_role_bin spec
else
  verify_role_bin impl
  [ "$MAX_QA" -gt 0 ] && verify_role_bin qa
  if [ -n "$ESCALATE_MODEL" ] || [ -n "$TASK_ESCALATE_TIER" ] || [ -n "$ESCALATE_CLI" ]; then
    verify_role_bin escalate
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
LAST_MODELS=""

record_model_stat() {
  local tag="$1"
  if [ -z "$LAST_MODELS" ]; then
    LAST_MODELS="$tag"
  else
    LAST_MODELS="$LAST_MODELS,$tag"
  fi
}

write_summary() {
  local st="$1"
  local dur=$(( $(date +%s) - START_TS ))
  local files=""
  if [ -d "$WT/.git" ] || [ -f "$WT/.git" ]; then
    local base
    base="$(git -C "$WT" merge-base "$FEATURE_BRANCH" HEAD 2>/dev/null || echo HEAD)"
    files="$( { git -C "$WT" diff --name-only "$base" HEAD 2>/dev/null || true; git -C "$WT" diff --name-only 2>/dev/null || true; } | grep -vE '^(\.ctx/|handoff/)' | sort -u | tr '\n' ',' | sed 's/,$//' )"
  fi
  printf 'id=%s status=%s speed=%s phase=%s attempts=%s duration_s=%s models=%s files=%s\n' \
    "$ID" "$st" "$SPEED" "$PHASE" "$ATTEMPTS" "$dur" "${LAST_MODELS:-none}" "${files:-none}" > "$PLAN_DIR/status/$ID.summary"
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

json_escape() {
  printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g; s/\t/\\t/g' | tr -d '\n\r'
}

extract_tokens() {
  local f="$1"
  [ -f "$f" ] || { echo "unknown"; return; }
  local tok
  tok="$(grep -oiE '"?(total_tokens|tokens_used|totalTokens)"?[[:space:]]*:[[:space:]]*[0-9]+' "$f" 2>/dev/null | tail -n 1 | grep -oE '[0-9]+' || true)"
  if [ -z "$tok" ]; then
    tok="$(awk '/^tokens used$/{getline; gsub(/,/,""); if ($0 ~ /^[0-9]+$/) v=$0} END{if (v) print v}' "$f" 2>/dev/null || true)"
  fi
  if [ -n "$tok" ]; then
    echo "$tok"
  else
    echo "unknown"
  fi
}

diff_byte_count() {
  local base="$1"
  { git -C "$WT" diff "$base" 2>/dev/null || true; } | wc -c | tr -d ' '
}

log_metric() {
  local role="$1" cli="$2" model="$3" attempt="$4" dur="$5" outcome="$6" diff_bytes="$7" tokens="$8" escalate_reason="${9:-}"
  local ts
  ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  printf '{"ts":"%s","id":"%s","role":"%s","cli":"%s","model":"%s","attempt":%s,"duration_s":%s,"outcome":"%s","diff_bytes":%s,"tokens":"%s","escalate_reason":"%s"}\n' \
    "$ts" "$(json_escape "$ID")" "$(json_escape "$role")" "$(json_escape "$cli")" "$(json_escape "${model:-default}")" \
    "$attempt" "$dur" "$(json_escape "$outcome")" "${diff_bytes:-0}" "$(json_escape "$tokens")" "$(json_escape "$escalate_reason")" \
    >> "$PLAN_DIR/metrics.jsonl"
}

invoke_worker() {
  local cli="$1"
  local model_override="$2"
  local prompt="$3"
  printf '%s' "$prompt" > "$WT/.ctx/.prompt.txt"
  local out_file="$WT/.ctx/.worker.out"
  : > "$out_file"
  local rc=0
  case "$cli" in
    opencode)
      local bin; bin="$(resolve_bin opencode)"
      local args=(run --auto)
      [ -n "$model_override" ] && args+=(-m "$model_override")
      (cd "$WT" && run_with_timeout "$bin" "${args[@]}" "$prompt") 2>&1 | tee "$out_file"; rc=${PIPESTATUS[0]}
      ;;
    claude)
      local bin; bin="$(resolve_bin claude)"
      local args=(-p "$prompt" --dangerously-skip-permissions)
      [ -n "$model_override" ] && args+=(--model "$model_override")
      (cd "$WT" && run_with_timeout "$bin" "${args[@]}") 2>&1 | tee "$out_file"; rc=${PIPESTATUS[0]}
      ;;
    codex)
      local bin; bin="$(resolve_bin codex)"
      local args=(exec -s workspace-write -c 'approval_policy="never"')
      [ -n "$model_override" ] && args+=(-m "$model_override")
      (cd "$WT" && run_with_timeout "$bin" "${args[@]}" "$prompt") 2>&1 | tee "$out_file"; rc=${PIPESTATUS[0]}
      ;;
    gemini)
      local bin; bin="$(resolve_bin gemini)"
      local args=(-p "$prompt" --yolo)
      [ -n "$model_override" ] && args+=(-m "$model_override")
      (cd "$WT" && run_with_timeout "$bin" "${args[@]}") 2>&1 | tee "$out_file"; rc=${PIPESTATUS[0]}
      ;;
    custom)
      (cd "$WT" && PROMPT="$prompt" PROMPT_FILE="$WT/.ctx/.prompt.txt" MODEL_OVERRIDE="$model_override" run_with_timeout bash -c "$WORKER_CMD") 2>&1 | tee "$out_file"; rc=${PIPESTATUS[0]}
      ;;
    *)
      echo "Unsupported worker CLI '$cli'. Use opencode|claude|codex|gemini|custom." >&2
      return 1
      ;;
  esac
  return "$rc"
}

LAST_RUN_CLI=""
LAST_RUN_MODEL=""
LAST_RUN_DUR=0
LAST_RUN_TOKENS="unknown"

run() {  # run <role> [extra instructions] [cli_override] [model_override]
  local role="$1"
  local extra="${2:-}"
  local pair r_cli r_model
  pair="$(resolve_role_worker "$role")"
  r_cli="${3:-${pair%%|*}}"
  r_model="${4:-${pair#*|}}"
  [ -z "$r_cli" ] && r_cli="${pair%%|*}"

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

  echo "[$ID] invoking role=$role cli=$r_cli model=${r_model:-default}"
  local t0 rc=0
  t0="$(date +%s)"
  invoke_worker "$r_cli" "$r_model" "$prompt" || rc=$?
  LAST_RUN_CLI="$r_cli"
  LAST_RUN_MODEL="$r_model"
  LAST_RUN_DUR=$(( $(date +%s) - t0 ))
  LAST_RUN_TOKENS="$(extract_tokens "$WT/.ctx/.worker.out")"
  record_model_stat "${role}:${r_cli}/${r_model:-default}"
  return "$rc"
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

revert_test_paths_for_impl() {
  local base="$1"
  local f
  # Restore any tracked files in TEST_PATHS or matching test patterns
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    if git -C "$WT" ls-files --error-unmatch "$f" >/dev/null 2>&1; then
      git -C "$WT" checkout -q HEAD -- "$f" 2>/dev/null || true
    fi
  done < <( { git -C "$WT" diff --name-only "$base" HEAD 2>/dev/null || true; git -C "$WT" diff --name-only 2>/dev/null || true; } | grep -E '(^|/)(specs|tests?)/|(\.test\.|\.spec\.|_test\.go$|test_[^/]*\.py$)|run_tests\.sh$' || true )

  # Remove untracked test files containing skip/only gaming patterns
  while IFS= read -r f; do
    [ -f "$WT/$f" ] || continue
    case "$f" in .ctx/*|handoff/*) continue ;; esac
    if grep -qE '\.(only|skip)\(|@pytest\.mark\.(skip|xfail)|\b(it|test|describe)\.skip\b|\bx(it|describe|test)\(' "$WT/$f" 2>/dev/null; then
      rm -f "$WT/$f"
    fi
  done < <(git -C "$WT" ls-files --others --exclude-standard 2>/dev/null || true)
}

run_impl_attempt() {
  local base="$1"
  local extra="$2"
  local cli_override="${3:-}"
  local model_override="${4:-}"
  local escalate_reason="${5:-}"
  local allow_retry="${6:-0}"
  local role_label="impl"
  [ -n "$escalate_reason" ] && role_label="escalate"

  ATTEMPTS=$((ATTEMPTS + 1))
  if ! run impl "$extra" "$cli_override" "$model_override"; then
    log_metric "$role_label" "$LAST_RUN_CLI" "$LAST_RUN_MODEL" "$ATTEMPTS" "$LAST_RUN_DUR" "fail:impl-agent" "$(diff_byte_count "$base")" "$LAST_RUN_TOKENS" "$escalate_reason"
    fail impl-agent
  fi
  if check_blocked impl; then
    log_metric "$role_label" "$LAST_RUN_CLI" "$LAST_RUN_MODEL" "$ATTEMPTS" "$LAST_RUN_DUR" "blocked" "$(diff_byte_count "$base")" "$LAST_RUN_TOKENS" "$escalate_reason"
    status blocked
    exit 1
  fi
  if ! enforce_role impl "$base"; then
    log_metric "$role_label" "$LAST_RUN_CLI" "$LAST_RUN_MODEL" "$ATTEMPTS" "$LAST_RUN_DUR" "fail:role-violation:impl" "$(diff_byte_count "$base")" "$LAST_RUN_TOKENS" "$escalate_reason"
    if [ "$allow_retry" = "1" ]; then
      echo "[$ID] impl touched/gamed tests; reverting test files and retrying"
      revert_test_paths_for_impl "$base"
      printf 'ERROR: Your previous attempt modified/skipped test files. Those test changes were reverted.\nDO NOT edit test files or use .skip/.only. Fix the implementation ONLY.\n' > "$WT/handoff/test-summary.txt"
      return 1
    fi
    fail "role-violation:impl"
  fi
  local db
  db="$(diff_byte_count "$base")"
  if run_test_suite; then
    log_metric "$role_label" "$LAST_RUN_CLI" "$LAST_RUN_MODEL" "$ATTEMPTS" "$LAST_RUN_DUR" "pass" "$db" "$LAST_RUN_TOKENS" "$escalate_reason"
    return 0
  else
    log_metric "$role_label" "$LAST_RUN_CLI" "$LAST_RUN_MODEL" "$ATTEMPTS" "$LAST_RUN_DUR" "fail:tests" "$db" "$LAST_RUN_TOKENS" "$escalate_reason"
    return 1
  fi
}

escalate_enabled() {
  [ -n "$ESCALATE_MODEL" ] || [ -n "$ESCALATE_CLI" ] || [ -n "$TASK_ESCALATE_TIER" ]
}

run_escalate_attempt() {
  local base="$1"
  local reason="$2"
  local pair e_cli e_model
  pair="$(resolve_role_worker escalate)"
  e_cli="${pair%%|*}"
  e_model="${pair#*|}"
  echo "[$ID] escalating impl to cli=$e_cli model=${e_model:-default} reason=$reason"
  run_impl_attempt "$base" "Escalation attempt after $MAX_IMPL failures. Check handoff/test-summary.txt and fix the root cause." "$e_cli" "$e_model" "$reason"
}

echo "[$(date +%T)] [$ID] phase=$PHASE speed=$SPEED max_impl=$MAX_IMPL max_qa=$MAX_QA timeout=${WORKER_TIMEOUT}s spec=$(resolve_role_worker spec) impl=$(resolve_role_worker impl) qa=$(resolve_role_worker qa)"

case "$PHASE" in
spec)
  status spec_running
  prep
  BASE="$(git -C "$WT" merge-base "$FEATURE_BRANCH" HEAD)"
  spec_attempt=1
  if ! run spec; then
    log_metric "spec" "$LAST_RUN_CLI" "$LAST_RUN_MODEL" "$spec_attempt" "$LAST_RUN_DUR" "fail:spec-agent" "$(diff_byte_count "$BASE")" "$LAST_RUN_TOKENS"
    fail spec-agent
  fi
  if check_blocked spec; then
    log_metric "spec" "$LAST_RUN_CLI" "$LAST_RUN_MODEL" "$spec_attempt" "$LAST_RUN_DUR" "blocked" "$(diff_byte_count "$BASE")" "$LAST_RUN_TOKENS"
    status blocked
    exit 1
  fi
  if ! enforce_role spec "$BASE"; then
    log_metric "spec" "$LAST_RUN_CLI" "$LAST_RUN_MODEL" "$spec_attempt" "$LAST_RUN_DUR" "fail:role-violation:spec" "$(diff_byte_count "$BASE")" "$LAST_RUN_TOKENS"
    echo "[$ID] spec touched implementation files; reverting IMPL_PATHS and retrying once"
    revert_impl_paths_for_spec "$BASE"
    spec_attempt=2
    if ! run spec "RETRY: Your previous attempt modified implementation files. ONLY edit test/spec files."; then
      log_metric "spec" "$LAST_RUN_CLI" "$LAST_RUN_MODEL" "$spec_attempt" "$LAST_RUN_DUR" "fail:spec-agent" "$(diff_byte_count "$BASE")" "$LAST_RUN_TOKENS"
      fail spec-agent
    fi
    if check_blocked spec; then
      log_metric "spec" "$LAST_RUN_CLI" "$LAST_RUN_MODEL" "$spec_attempt" "$LAST_RUN_DUR" "blocked" "$(diff_byte_count "$BASE")" "$LAST_RUN_TOKENS"
      status blocked
      exit 1
    fi
    if ! enforce_role spec "$BASE"; then
      log_metric "spec" "$LAST_RUN_CLI" "$LAST_RUN_MODEL" "$spec_attempt" "$LAST_RUN_DUR" "fail:role-violation:spec" "$(diff_byte_count "$BASE")" "$LAST_RUN_TOKENS"
      fail "role-violation:spec"
    fi
  fi
  snapshot_tests
  if [ "$REQUIRE_RED_SPEC" = "1" ]; then
    if run_test_suite; then
      log_metric "spec" "$LAST_RUN_CLI" "$LAST_RUN_MODEL" "$spec_attempt" "$LAST_RUN_DUR" "fail:spec-not-red" "$(diff_byte_count "$BASE")" "$LAST_RUN_TOKENS"
      echo "[$ID] spec tests already pass before implementation; retrying spec once"
      spec_attempt=$((spec_attempt + 1))
      if ! run spec "RETRY: Tests already pass on the current code. Add assertions that fail until the task is implemented."; then
        log_metric "spec" "$LAST_RUN_CLI" "$LAST_RUN_MODEL" "$spec_attempt" "$LAST_RUN_DUR" "fail:spec-agent" "$(diff_byte_count "$BASE")" "$LAST_RUN_TOKENS"
        fail spec-agent
      fi
      if check_blocked spec; then
        log_metric "spec" "$LAST_RUN_CLI" "$LAST_RUN_MODEL" "$spec_attempt" "$LAST_RUN_DUR" "blocked" "$(diff_byte_count "$BASE")" "$LAST_RUN_TOKENS"
        status blocked
        exit 1
      fi
      if ! enforce_role spec "$BASE"; then
        log_metric "spec" "$LAST_RUN_CLI" "$LAST_RUN_MODEL" "$spec_attempt" "$LAST_RUN_DUR" "fail:role-violation:spec" "$(diff_byte_count "$BASE")" "$LAST_RUN_TOKENS"
        fail "role-violation:spec"
      fi
      snapshot_tests
      if run_test_suite; then
        log_metric "spec" "$LAST_RUN_CLI" "$LAST_RUN_MODEL" "$spec_attempt" "$LAST_RUN_DUR" "fail:spec-not-red" "$(diff_byte_count "$BASE")" "$LAST_RUN_TOKENS"
        echo "[$ID] ERROR: spec tests still pass before implementation (REQUIRE_RED_SPEC=1)"
        fail "spec-not-red"
      fi
    fi
  fi
  log_metric "spec" "$LAST_RUN_CLI" "$LAST_RUN_MODEL" "$spec_attempt" "$LAST_RUN_DUR" "pass" "$(diff_byte_count "$BASE")" "$LAST_RUN_TOKENS"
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
      retry_flag="0"
      { [ "$i" -lt "$MAX_IMPL" ] || escalate_enabled; } && retry_flag="1"
      if run_impl_attempt "$BASE" "Fast mode: 1) reproduce the bug with a test if needed, 2) identify the root cause, 3) implement the fix and verify all tests pass." "" "" "" "$retry_flag"; then
        green=1; break
      fi
    done
    if [ "$green" -eq 0 ] && escalate_enabled; then
      if run_escalate_attempt "$BASE" "max_impl_exhausted:${MAX_IMPL}"; then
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
      retry_flag="0"
      { [ "$i" -lt "$MAX_IMPL" ] || escalate_enabled; } && retry_flag="1"
      if run_impl_attempt "$BASE" "" "" "" "" "$retry_flag"; then
        green=1; break
      fi
    done
    if [ "$green" -eq 0 ] && escalate_enabled; then
      if run_escalate_attempt "$BASE" "max_impl_exhausted:${MAX_IMPL}:round_${round}"; then
        green=1
      fi
    fi
    [ "$green" -eq 1 ] || fail tests
    safe_commit "$ID: implementation (round $round)" || fail env-staged

    echo "[$ID] qa round $round"
    QA_BASE="$(git -C "$WT" rev-parse HEAD)"
    git -C "$WT" diff "$QA_DIFF_BASE" HEAD > "$WT/handoff/diff.patch" 2>/dev/null || true
    if [ "$round" -eq 1 ]; then
      if ! run qa "Review handoff/diff.patch against .ctx/task.md."; then
        log_metric "qa" "$LAST_RUN_CLI" "$LAST_RUN_MODEL" "$round" "$LAST_RUN_DUR" "fail:qa-agent" "$(diff_byte_count "$QA_BASE")" "$LAST_RUN_TOKENS"
        fail qa-agent
      fi
    else
      if ! run qa "Scoped re-review (round $round): handoff/diff.patch contains ONLY the fixes since round $((round - 1)). Verify each finding in handoff/qa.md is addressed without new regressions."; then
        log_metric "qa" "$LAST_RUN_CLI" "$LAST_RUN_MODEL" "$round" "$LAST_RUN_DUR" "fail:qa-agent" "$(diff_byte_count "$QA_BASE")" "$LAST_RUN_TOKENS"
        fail qa-agent
      fi
    fi
    if ! enforce_role qa "$QA_BASE"; then
      log_metric "qa" "$LAST_RUN_CLI" "$LAST_RUN_MODEL" "$round" "$LAST_RUN_DUR" "fail:role-violation:qa" "$(diff_byte_count "$QA_BASE")" "$LAST_RUN_TOKENS"
      fail "role-violation:qa"
    fi
    if head -n 3 "$WT/handoff/qa.md" 2>/dev/null | grep -qiE '^[[:space:]]*APPROVED\b'; then
      log_metric "qa" "$LAST_RUN_CLI" "$LAST_RUN_MODEL" "$round" "$LAST_RUN_DUR" "approved" "$(diff_byte_count "$QA_DIFF_BASE")" "$LAST_RUN_TOKENS"
      mkdir -p "$PLAN_DIR/log/$ID" && cp -r "$WT/handoff/." "$PLAN_DIR/log/$ID/"
      status approved
      exit 0
    fi
    log_metric "qa" "$LAST_RUN_CLI" "$LAST_RUN_MODEL" "$round" "$LAST_RUN_DUR" "rejected" "$(diff_byte_count "$QA_DIFF_BASE")" "$LAST_RUN_TOKENS"
    QA_DIFF_BASE="$QA_BASE"
  done
  fail qa
  ;;

*)
  echo "Unknown phase: $PHASE (expected: spec, build, or quick)" >&2
  exit 1
  ;;
esac
