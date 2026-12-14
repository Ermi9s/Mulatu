#!/usr/bin/env bash
# status.sh: Compact one-line-per-task status overview for Mulatu (saves orchestrator tokens).
# Usage: ./orchestrator/status.sh [task-id]
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STATUS_DIR="$DIR/plan/status"

if [ ! -d "$STATUS_DIR" ]; then
  echo "No status directory at $STATUS_DIR"
  exit 0
fi

if [ $# -gt 0 ]; then
  ID="$1"
  if [ -f "$STATUS_DIR/$ID.summary" ]; then
    cat "$STATUS_DIR/$ID.summary"
  elif [ -f "$STATUS_DIR/$ID" ]; then
    printf 'id=%s status=%s\n' "$ID" "$(cat "$STATUS_DIR/$ID")"
  else
    echo "No status for $ID" >&2
    exit 1
  fi
  exit 0
fi

found=0
for f in "$STATUS_DIR"/*; do
  [ -e "$f" ] || continue
  base="$(basename "$f")"
  case "$base" in
    .gitkeep|*.summary) continue ;;
  esac
  found=1
  if [ -f "$STATUS_DIR/$base.summary" ]; then
    cat "$STATUS_DIR/$base.summary"
  else
    printf 'id=%s status=%s\n' "$base" "$(cat "$f")"
  fi
done

if [ "$found" -eq 0 ]; then
  echo "No tasks in $STATUS_DIR"
fi
