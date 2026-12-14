#!/usr/bin/env bash
# Usage: ./orchestrator/task.sh <task-id> <spec|build|quick> [--speed fast|balanced|thorough] [--worker <cli>]
# Runs one pipeline phase for one task inside its own isolated git worktree.
# All output goes to orchestrator/plan/logs/<id>.log; progress is in orchestrator/plan/status/<id>.
#
# Speed presets (set via --speed or SPEED env var; default: balanced):
#   fast     - Bugfixes & small tweaks: skips QA agent (MAX_IMPL=2, MAX_QA=0). Use with 'quick' or 'build'.
#   balanced - Standard features: 1 QA round, up to 3 impl attempts (MAX_IMPL=3, MAX_QA=1).
#   thorough - Complex/critical work or weak models: full rigor (MAX_IMPL=5, MAX_QA=2).
#
# Worker CLI (set via --worker or WORKER_CLI env var; default: auto-detect):
#   opencode | claude | codex | gemini | custom (uses WORKER_CMD)
#
# Env overrides:
#   SPEED, MAX_IMPL, MAX_QA, WORKER_CLI, WORKER_BIN, WORKER_MODEL, WORKER_CMD, FEATURE_BRANCH
set -uo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(git rev-parse --show-toplevel 2>/dev/null || dirname "$DIR")"
PLAN_DIR="$DIR/plan"
ROLES_DIR="$DIR/roles"

if [ $# -lt 2 ]; then
  echo "Usage: $0 <task-id> <spec|build|quick> [--speed fast|balanced|thorough] [--worker <cli>]" >&2
  exit 1
fi

ID="$1"
PHASE="$2"
shift 2

SPEED="${SPEED:-}"
WORKER_CLI="${WORKER_CLI:-}"
WORKER_MODEL="${WORKER_MODEL:-}"
WORKER_BIN="${WORKER_BIN:-}"
WORKER_CMD="${WORKER_CMD:-}"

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

# Apply speed preset defaults (explicit MAX_IMPL / MAX_QA env vars take precedence)
case "$SPEED" in
  fast)
    DEFAULT_IMPL=2
    DEFAULT_QA=0
    ;;
  balanced)
    DEFAULT_IMPL=3
    DEFAULT_QA=1
    ;;
  thorough)
    DEFAULT_IMPL=5
    DEFAULT_QA=2
    ;;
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
LOG="$PLAN_DIR/logs/$ID.log"
exec >>"$LOG" 2>&1

status() { echo "$1" > "$PLAN_DIR/status/$ID"; echo "[$(date +%T)] [$ID] status: $1"; }
fail()   { status "failed:$1"; exit 1; }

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

invoke_worker() {
  local prompt="$1"
  printf '%s' "$prompt" > "$WT/.ctx/.prompt.txt"
  case "$WORKER_CLI" in
    opencode)
      local args=(run --auto)
      [ -n "$WORKER_MODEL" ] && args+=(-m "$WORKER_MODEL")
      (cd "$WT" && "$RESOLVED_BIN" "${args[@]}" "$prompt")
      ;;
    claude)
      local args=(-p "$prompt" --dangerously-skip-permissions)
      [ -n "$WORKER_MODEL" ] && args+=(--model "$WORKER_MODEL")
      (cd "$WT" && "$RESOLVED_BIN" "${args[@]}")
      ;;
    codex)
      local args=(exec)
      [ -n "$WORKER_MODEL" ] && args+=(-m "$WORKER_MODEL")
      (cd "$WT" && "$RESOLVED_BIN" "${args[@]}" "$prompt")
      ;;
    gemini)
      local args=(-p "$prompt" --yolo)
      [ -n "$WORKER_MODEL" ] && args+=(-m "$WORKER_MODEL")
      (cd "$WT" && "$RESOLVED_BIN" "${args[@]}")
      ;;
    custom)
      (cd "$WT" && PROMPT="$prompt" PROMPT_FILE="$WT/.ctx/.prompt.txt" bash -c "$WORKER_CMD")
      ;;
    *)
      echo "Unsupported WORKER_CLI '$WORKER_CLI'. Use opencode|claude|codex|gemini|custom." >&2
      return 1
      ;;
  esac
}

run() {  # run <role> [extra instructions]
  local role="$1"
  local extra="${2:-}"
  local prompt
  prompt="$(cat "$ROLES_DIR/$role.md")

Task (also in .ctx/task.md):
$(cat "$WT/.ctx/task.md")

Context: .ctx/PLAN.md is the overall feature plan and .ctx/log/ holds notes from completed tasks. Read them first so your work fits what exists. The task may list reference assets (images, diagrams, PDFs) under References: open them with your file reading tool when the text leaves any doubt, and always for UI, layout, or architecture details.
Run the test suite with: $DIR/run_tests.sh (from your current directory).
$extra
Read handoff/ for notes from other roles, and handoff/test-output.txt if present.
When finished, write your notes to handoff/$role.md and exit."
  invoke_worker "$prompt"
}

echo "[$(date +%T)] [$ID] phase=$PHASE speed=$SPEED worker=$WORKER_CLI max_impl=$MAX_IMPL max_qa=$MAX_QA"

case "$PHASE" in
spec)
  status spec_running
  prep
  run spec || fail spec-agent
  (cd "$WT" && git add -A && git commit -qm "$ID: spec + tests") || true
  status spec_done
  ;;

build)
  status build_running
  prep
  BASE="$(git -C "$ROOT" merge-base "$FEATURE_BRANCH" HEAD)"

  # When MAX_QA=0 (e.g. fast mode), run impl+test loop without a QA review round
  if [ "$MAX_QA" -le 0 ]; then
    green=0
    for i in $(seq 1 "$MAX_IMPL"); do
      echo "[$ID] impl (fast/no-qa) attempt $i/$MAX_IMPL"
      run impl "Fast mode: no separate spec or QA phase was run. Write a targeted regression test if needed, implement the fix, and ensure the test suite passes." || fail impl-agent
      if (cd "$WT" && "$DIR/run_tests.sh" > handoff/test-output.txt 2>&1); then
        green=1; break
      fi
    done
    [ "$green" -eq 1 ] || fail tests
    (cd "$WT" && git add -A && git commit -qm "$ID: implementation (fast)") || true
    mkdir -p "$PLAN_DIR/log/$ID" && cp -r "$WT/handoff/." "$PLAN_DIR/log/$ID/"
    status approved
    exit 0
  fi

  for round in $(seq 1 "$MAX_QA"); do
    green=0
    for i in $(seq 1 "$MAX_IMPL"); do
      echo "[$ID] impl round $round attempt $i/$MAX_IMPL"
      run impl || fail impl-agent
      if (cd "$WT" && "$DIR/run_tests.sh" > handoff/test-output.txt 2>&1); then
        green=1; break
      fi
    done
    [ "$green" -eq 1 ] || fail tests
    (cd "$WT" && git add -A && git commit -qm "$ID: implementation (round $round)") || true

    echo "[$ID] qa round $round"
    run qa "Review everything this task changed with: git diff $BASE HEAD (this replaces the diff command in your instructions). Focus on src/." || fail qa-agent
    if head -1 "$WT/handoff/qa.md" 2>/dev/null | grep -qx "APPROVED"; then
      mkdir -p "$PLAN_DIR/log/$ID" && cp -r "$WT/handoff/." "$PLAN_DIR/log/$ID/"
      status approved
      exit 0
    fi
  done
  fail qa
  ;;

*)
  echo "Unknown phase: $PHASE (expected: spec, build, or quick)" >&2
  exit 1
  ;;
esac
