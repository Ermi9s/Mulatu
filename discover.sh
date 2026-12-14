#!/usr/bin/env bash
# discover.sh: Detect installed coding-agent CLIs and local Ollama models on this machine.
# Does NOT auto-assign capability tiers—present these options to the human once to write plan/roster.conf.
# Usage: ./mulatu/discover.sh
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

echo "Installed worker CLIs (verify login, subscription, and quota before assigning):"
found_any=0
for cli in opencode claude codex gemini; do
  path="$(command -v "$cli" 2>/dev/null || true)"
  if [ -z "$path" ] && [ "$cli" = "opencode" ] && [ -x "$HOME/.opencode/bin/opencode" ]; then
    path="$HOME/.opencode/bin/opencode"
  fi
  if [ -z "$path" ] && [ -x "$HOME/.npm-global/bin/$cli" ]; then
    path="$HOME/.npm-global/bin/$cli"
  fi
  if [ -n "$path" ] && [ -x "$path" ]; then
    echo "  - $cli ($path)"
    found_any=1
  fi
done

if [ "$found_any" -eq 0 ]; then
  echo "  (none of opencode, claude, codex, gemini found on PATH)"
fi

if command -v ollama >/dev/null 2>&1; then
  echo ""
  echo "Detected local Ollama models:"
  ollama_out="$(ollama list 2>/dev/null | tail -n +2 | awk '{print "  - ollama/" $1}' || true)"
  if [ -n "$ollama_out" ]; then
    printf '%s\n' "$ollama_out"
  else
    echo "  (ollama installed, no models listed or daemon not running)"
  fi
fi

echo ""
echo "Note: An installed CLI is not guaranteed to be authenticated, subscribed, or within quota."
echo "Confirm which CLIs and models actually work before writing $DIR/plan/roster.conf."
echo ""
echo "Roster file: $DIR/plan/roster.conf (human assigns verified tiers once; never auto-assigned):"
echo "  TIER_CHEAP=\"<cli>:<model>\""
echo "  TIER_STANDARD=\"<cli>:<model>\""
echo "  TIER_STRONG=\"<cli>:<model>\""
echo "  TIER_LOCAL=\"<cli>:<model>\""
