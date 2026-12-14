#!/usr/bin/env bash
# setup_ide.sh: Initialize the orchestrator inside a target git repository.
# Connects your IDE / primary coding agent (as Orchestrator) to worker CLIs via task.sh.
#
# Usage: ./mulatu/setup_ide.sh [--agent-file AGENTS.md|CLAUDE.md|.cursorrules]
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(git rev-parse --show-toplevel 2>/dev/null || dirname "$DIR")"
AGENT_FILE="AGENTS.md"

while [ $# -gt 0 ]; do
  case "$1" in
    --agent-file) AGENT_FILE="${2:?--agent-file requires a filename}"; shift 2 ;;
    --agent-file=*) AGENT_FILE="${1#--agent-file=}"; shift ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
done

[ -d "$ROOT/.git" ] || { echo "Run inside a git repo." >&2; exit 1; }
[ -f "$DIR/roles/spec.md" ] && [ -f "$DIR/roles/impl.md" ] && [ -f "$DIR/roles/qa.md" ] && [ -f "$DIR/run_tests.sh" ] \
  || { echo "Run setup.sh first (needs roles/ and run_tests.sh)." >&2; exit 1; }

mkdir -p "$DIR/plan/tasks" "$DIR/plan/status" "$DIR/plan/logs" "$DIR/plan/done" "$DIR/plan/log"

# Keep worker scratch files and runtime state out of commits
DIR_REL="${DIR#$ROOT/}"
EXCLUDE="$(git -C "$ROOT" rev-parse --git-path info/exclude 2>/dev/null || true)"
if [ -n "$EXCLUDE" ]; then
  mkdir -p "$(dirname "$EXCLUDE")"; touch "$EXCLUDE"
  for p in .ctx/ handoff/ "$DIR_REL/plan/"; do
    grep -qx "$p" "$EXCLUDE" || echo "$p" >> "$EXCLUDE"
  done
fi

chmod +x "$DIR/task.sh" "$DIR/finish.sh" "$DIR/status.sh" "$DIR/metrics.sh" "$DIR/discover.sh" "$DIR/worktree_setup.sh" "$DIR/run_tests.sh" "$DIR/setup.sh" "$DIR/setup_ide.sh" 2>/dev/null || true

# ------------------------------------------------------------------ Agent instructions pointer
TARGET_AGENT_FILE="$ROOT/$AGENT_FILE"
touch "$TARGET_AGENT_FILE"
if ! grep -q "$DIR_REL/ORCHESTRATION.md" "$TARGET_AGENT_FILE"; then
cat >> "$TARGET_AGENT_FILE" <<AG_EOF

## Feature & Bugfix Orchestration (Mulatu)
When asked to build a feature or fix a bug using Mulatu, do not implement it
directly in the main branch. Read \`$DIR_REL/ORCHESTRATION.md\` and follow it:
if \`$DIR_REL/plan/roster.conf\` does not exist yet, run \`./$DIR_REL/discover.sh\` and
ask the user once to assign their worker tiers; then plan, dispatch isolated
workers through \`./$DIR_REL/task.sh\`, and merge approved work via \`./$DIR_REL/finish.sh\`.
AG_EOF
fi

echo "Initialized Mulatu in $ROOT (instructions added to $AGENT_FILE)."
echo "Next: ask your IDE/chat agent to build a feature or fix a bug using $DIR_REL/ORCHESTRATION.md."
