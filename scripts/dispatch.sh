#!/usr/bin/env bash
# dispatch.sh: Optional cross-CLI worker dispatcher for Mulatu.
# Lets an Orchestrator route any role/task to opencode, claude, codex, gemini, or custom.
#
# Usage:
#   dispatch.sh discover
#   dispatch.sh --cli <opencode|claude|codex|gemini|custom> [options]
#
# Options:
#   --model <name>         Model override passed to the worker CLI
#   --role <spec|impl|qa>  Prepend roles/<role>.md to the prompt
#   --dir <path>           Working directory (default: current directory)
#   --timeout <seconds>    Timeout in seconds (default: 300; 0 disables)
#   --prompt <text>        Task prompt text
#   --prompt-file <path>   Read task prompt from file
set -uo pipefail

SKILL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

resolve_bin() {
  local name="$1"
  if command -v "$name" >/dev/null 2>&1; then
    command -v "$name"
    return 0
  fi
  local candidate
  for candidate in "$HOME/.npm-global/bin/$name" "$HOME/.local/bin/$name" "/usr/local/bin/$name"; do
    if [ -x "$candidate" ]; then
      printf '%s' "$candidate"
      return 0
    fi
  done
  return 1
}

if [ "${1:-}" = "discover" ]; then
  for cli in opencode claude codex gemini; do
    if bin="$(resolve_bin "$cli")"; then
      printf '%s: available (%s)\n' "$cli" "$bin"
    else
      printf '%s: not found\n' "$cli"
    fi
  done
  exit 0
fi

CLI=""
MODEL=""
ROLE=""
WORKDIR="$(pwd)"
TIMEOUT=300
PROMPT=""
PROMPT_FILE=""

while [ $# -gt 0 ]; do
  case "$1" in
    --cli) shift; CLI="${1:-}" ;;
    --model) shift; MODEL="${1:-}" ;;
    --role) shift; ROLE="${1:-}" ;;
    --dir) shift; WORKDIR="${1:-}" ;;
    --timeout) shift; TIMEOUT="${1:-300}" ;;
    --prompt) shift; PROMPT="${1:-}" ;;
    --prompt-file) shift; PROMPT_FILE="${1:-}" ;;
    -h|--help)
      sed -n '2,15p' "$0"
      exit 0
      ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done

[ -n "$CLI" ] || { echo "ERROR: --cli is required (or use 'dispatch.sh discover')" >&2; exit 2; }
[ -d "$WORKDIR" ] || { echo "ERROR: --dir does not exist: $WORKDIR" >&2; exit 2; }

if [ -n "$PROMPT_FILE" ]; then
  [ -f "$PROMPT_FILE" ] || { echo "ERROR: --prompt-file not found: $PROMPT_FILE" >&2; exit 2; }
  PROMPT="$(cat "$PROMPT_FILE")"
elif [ -z "$PROMPT" ] && [ ! -t 0 ]; then
  PROMPT="$(cat)"
fi
[ -n "$PROMPT" ] || { echo "ERROR: provide --prompt, --prompt-file, or stdin" >&2; exit 2; }

if [ -n "$ROLE" ]; then
  ROLE_FILE="$SKILL_DIR/roles/$ROLE.md"
  [ -f "$ROLE_FILE" ] || { echo "ERROR: unknown role '$ROLE' (expected $ROLE_FILE)" >&2; exit 2; }
  PROMPT="$(cat "$ROLE_FILE")"$'\n\n'"$PROMPT"
fi

run_timed() {
  if [ "$TIMEOUT" -gt 0 ] && command -v timeout >/dev/null 2>&1; then
    timeout "$TIMEOUT" "$@"
  else
    "$@"
  fi
}

case "$CLI" in
  opencode)
    BIN="$(resolve_bin opencode)" || { echo "ERROR: opencode not found" >&2; exit 127; }
    ARGS=(run --auto)
    [ -n "$MODEL" ] && ARGS+=(-m "$MODEL")
    (cd "$WORKDIR" && run_timed "$BIN" "${ARGS[@]}" "$PROMPT")
    ;;
  claude)
    BIN="$(resolve_bin claude)" || { echo "ERROR: claude not found" >&2; exit 127; }
    ARGS=(-p "$PROMPT" --dangerously-skip-permissions)
    [ -n "$MODEL" ] && ARGS+=(--model "$MODEL")
    (cd "$WORKDIR" && run_timed "$BIN" "${ARGS[@]}")
    ;;
  codex)
    BIN="$(resolve_bin codex)" || { echo "ERROR: codex not found" >&2; exit 127; }
    ARGS=(exec -s workspace-write -c 'approval_policy="never"')
    [ -n "$MODEL" ] && ARGS+=(-m "$MODEL")
    (cd "$WORKDIR" && run_timed "$BIN" "${ARGS[@]}" "$PROMPT")
    ;;
  gemini)
    BIN="$(resolve_bin gemini)" || { echo "ERROR: gemini not found" >&2; exit 127; }
    ARGS=(-p "$PROMPT" --yolo)
    [ -n "$MODEL" ] && ARGS+=(-m "$MODEL")
    (cd "$WORKDIR" && run_timed "$BIN" "${ARGS[@]}")
    ;;
  custom)
    [ -n "${WORKER_CMD:-}" ] || { echo "ERROR: WORKER_CMD env var required for --cli custom" >&2; exit 2; }
    (cd "$WORKDIR" && PROMPT="$PROMPT" MODEL_OVERRIDE="$MODEL" run_timed bash -c "$WORKER_CMD")
    ;;
  *)
    echo "ERROR: unsupported --cli '$CLI' (use opencode, claude, codex, gemini, or custom)" >&2
    exit 2
    ;;
esac
