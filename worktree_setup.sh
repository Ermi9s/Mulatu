#!/usr/bin/env bash
# worktree_setup.sh: Runs once inside each new worktree (cwd = the worktree).
# Links heavy dependency directories (node_modules, .venv) and copies .env* files
# from the main repository so tests and builds run immediately without reinstalling.
set -euo pipefail

DIR_NAME="$(basename "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)")"

# Determine main repo root from git common dir
COMMON_GIT_DIR="$(git rev-parse --git-common-dir 2>/dev/null || true)"
if [ -n "$COMMON_GIT_DIR" ] && [ "$COMMON_GIT_DIR" != ".git" ]; then
  SRC_ROOT="$(cd "$COMMON_GIT_DIR/.." && pwd)"
else
  SRC_ROOT="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
fi

# Symlink dependency directories (root and 1-level subdirectories)
for dep in node_modules .venv venv; do
  if [ -d "$SRC_ROOT/$dep" ] && [ ! -e "$dep" ]; then
    ln -s "$SRC_ROOT/$dep" "$dep"
  fi
  for sub in "$SRC_ROOT"/*/; do
    [ -d "$sub" ] || continue
    subname="$(basename "$sub")"
    [ "$subname" = "$DIR_NAME" ] && continue
    if [ -d "$sub/$dep" ] && [ ! -e "$subname/$dep" ]; then
      mkdir -p "$subname"
      ln -s "$sub/$dep" "$subname/$dep"
    fi
  done
done

# Copy local environment files if missing in the worktree
copied_env=0
for envfile in "$SRC_ROOT"/.env* "$SRC_ROOT"/*/.env*; do
  [ -f "$envfile" ] || continue
  rel="${envfile#$SRC_ROOT/}"
  case "$rel" in
    *.example|*.sample|*.template) continue ;;
  esac
  if [ ! -f "$rel" ]; then
    mkdir -p "$(dirname "$rel")"
    cp "$envfile" "$rel" 2>/dev/null || true
    copied_env=1
  fi
done

# Never let copied env files be staged, even if the host repo does not gitignore them.
# Note: linked worktrees share info/exclude with the main repo, protecting both.
exclude_file="$(git rev-parse --git-path info/exclude 2>/dev/null || true)"
if [ -n "$exclude_file" ] && [ "$copied_env" -eq 1 -o -d "$(dirname "$exclude_file")" ]; then
  mkdir -p "$(dirname "$exclude_file")"
  touch "$exclude_file"
  for pattern in '.env' '.env.*' '!.env.example' '!.env.sample' '!.env.template'; do
    grep -qxF "$pattern" "$exclude_file" 2>/dev/null || echo "$pattern" >> "$exclude_file"
  done
fi

true
