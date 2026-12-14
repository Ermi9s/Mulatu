#!/usr/bin/env bash
# setup.sh: Initialize Mulatu inside a git repository.
# Usage: ./mulatu/setup.sh [--agent-file AGENTS.md|CLAUDE.md|.cursorrules]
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
  || { echo "Missing roles/ or run_tests.sh in $DIR." >&2; exit 1; }

mkdir -p "$DIR/plan/tasks" "$DIR/plan/status" "$DIR/plan/logs" "$DIR/plan/done" "$DIR/plan/log"
chmod +x "$DIR/task.sh" "$DIR/finish.sh" "$DIR/run_tests.sh" "$DIR/setup.sh" 2>/dev/null || true

DIR_REL="${DIR#$ROOT/}"
EXCLUDE="$(git -C "$ROOT" rev-parse --git-path info/exclude 2>/dev/null || true)"
if [ -n "$EXCLUDE" ]; then
  mkdir -p "$(dirname "$EXCLUDE")"; touch "$EXCLUDE"
  for p in .ctx/ handoff/ "$DIR_REL/plan/" '.env' '.env.*' '!.env.example' '!.env.sample' '!.env.template'; do
    grep -qxF "$p" "$EXCLUDE" || echo "$p" >> "$EXCLUDE"
  done
fi

TARGET_AGENT_FILE="$ROOT/$AGENT_FILE"
touch "$TARGET_AGENT_FILE"
if ! grep -q "$DIR_REL/ORCHESTRATION.md" "$TARGET_AGENT_FILE"; then
cat >> "$TARGET_AGENT_FILE" <<AG_EOF

## Mulatu Orchestration
When asked to build a feature or fix a bug using Mulatu, read \`$DIR_REL/SKILL.md\`
and \`$DIR_REL/ORCHESTRATION.md\`: plan and dispatch workers via \`./$DIR_REL/task.sh\`,
and merge approved work via \`./$DIR_REL/finish.sh\`.
AG_EOF
fi

echo "Initialized Mulatu in $ROOT (instructions added to $AGENT_FILE)."
