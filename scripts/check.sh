#!/usr/bin/env bash
# check.sh: Fast, zero-LLM enforcement and auto-sanitization for Mulatu.
#
# Subcommands:
#   start <phase>              Record pre-phase untracked files (optional)
#   snapshot [--require-red]   Sanitize stray spec edits, snapshot protected tests
#   verify [--scope "a,b"]     Enforce secrets, test integrity, anti-gaming, scope, run tests
#   qa-checkpoint              Save pre-QA state so qa-sanitize preserves impl work
#   qa-sanitize                Revert any edits/untracked files created during QA
#   status                     Show attempt count and logged violations
#   reset                      Clear Mulatu state for the current branch/worktree
set -uo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(git rev-parse --show-toplevel 2>/dev/null)" || {
  echo "ERROR: check.sh must be run inside a git repository." >&2
  exit 1
}
GIT_DIR="$(git -C "$ROOT" rev-parse --git-dir)"
case "$GIT_DIR" in
  /*) ;;
  *) GIT_DIR="$ROOT/$GIT_DIR" ;;
esac
STATE_DIR="$GIT_DIR/mulatu"
mkdir -p "$STATE_DIR"

log_violation() {
  local phase="$1" kind="$2" detail="$3"
  printf '%s [%s] %s: %s\n' "$(date -Iseconds 2>/dev/null || date +%s)" "$phase" "$kind" "$detail" >> "$STATE_DIR/violations.log"
}

is_protected_test() {
  local p="$1"
  printf '%s\n' "$p" | grep -qE '(^|/)(tests?|specs?|__tests__)/|_test\.go$|(\.test\.|\.spec\.)|(^|/)test_[^/]*\.py$|_test\.py$'
}

is_spec_allowed() {
  local p="$1"
  if is_protected_test "$p"; then
    return 0
  fi
  printf '%s\n' "$p" | grep -qE '(^|/)conftest\.py$|(^|/)(testdata|fixtures|mocks|__mocks__)/|(_mock\.|\.mock\.)|(^|/)(test_helper|test_utils)'
}

is_env_secret() {
  local p="$1"
  printf '%s\n' "$p" | grep -qE '(^|/)\.env(\..+)?$' && ! printf '%s\n' "$p" | grep -qE '\.env\.(example|sample|template)$'
}

default_base() {
  local base=""
  if git -C "$ROOT" show-ref -q --verify refs/heads/main 2>/dev/null; then
    base="$(git -C "$ROOT" merge-base main HEAD 2>/dev/null || true)"
  elif git -C "$ROOT" show-ref -q --verify refs/heads/master 2>/dev/null; then
    base="$(git -C "$ROOT" merge-base master HEAD 2>/dev/null || true)"
  fi
  if [ -z "$base" ]; then
    base="HEAD"
  fi
  printf '%s' "$base"
}

record_untracked() {
  local out="$1"
  git -C "$ROOT" ls-files --others --exclude-standard | sort -u > "$out"
}

was_pre_untracked() {
  local file="$1" list_file="$2"
  [ -f "$list_file" ] && grep -Fxq "$file" "$list_file"
}

run_tests_compact() {
  local out_file="$STATE_DIR/last-test.out"
  local rc=0
  "$DIR/run_tests.sh" > "$out_file" 2>&1 || rc=$?
  echo "$rc" > "$STATE_DIR/last-test.rc"
  return "$rc"
}

cmd_start() {
  local phase="${1:-}"
  [ -n "$phase" ] || { echo "Usage: check.sh start <spec|impl|qa>" >&2; exit 2; }
  record_untracked "$STATE_DIR/${phase}-pre-untracked"
}

cmd_snapshot() {
  local require_red=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --require-red) require_red=1 ;;
      *) echo "Unknown option for snapshot: $1" >&2; exit 2 ;;
    esac
    shift
  done

  local pre_untracked="$STATE_DIR/spec-pre-untracked"
  local sanitized=0

  # 1. Revert modified tracked files that are not test or test-support files
  local f
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    if ! is_spec_allowed "$f"; then
      git -C "$ROOT" checkout -- "$f"
      echo "SANITIZED(spec): reverted modified non-test file: $f"
      log_violation "spec" "reverted-modified" "$f"
      sanitized=$((sanitized + 1))
    fi
  done < <(git -C "$ROOT" diff --name-only HEAD)

  # 2. Remove newly created untracked files that are not test or test-support files
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    if ! is_spec_allowed "$f"; then
      if [ ! -f "$pre_untracked" ] || ! was_pre_untracked "$f" "$pre_untracked"; then
        rm -f "$ROOT/$f"
        echo "SANITIZED(spec): removed untracked non-test file: $f"
        log_violation "spec" "removed-untracked" "$f"
        sanitized=$((sanitized + 1))
      fi
    fi
  done < <(git -C "$ROOT" ls-files --others --exclude-standard)

  # 3. Snapshot all protected test files (tracked + newly added by spec)
  local snap_dir="$STATE_DIR/snapshots"
  rm -rf "$snap_dir"
  mkdir -p "$snap_dir"
  : > "$STATE_DIR/protected-tests.list"

  {
    git -C "$ROOT" ls-files
    git -C "$ROOT" ls-files --others --exclude-standard
  } | sort -u | while IFS= read -r f; do
    [ -n "$f" ] || continue
    if [ -f "$ROOT/$f" ] && is_protected_test "$f"; then
      printf '%s\n' "$f" >> "$STATE_DIR/protected-tests.list"
      mkdir -p "$snap_dir/$(dirname "$f")"
      cp "$ROOT/$f" "$snap_dir/$f"
    fi
  done

  local count
  count="$(wc -l < "$STATE_DIR/protected-tests.list" | tr -d ' ')"
  echo "SNAPSHOT: protected $count test file(s) (sanitized=$sanitized)"

  # 4. Red-spec check (non-zero exit = valid red phase, including undefined-symbol compile errors)
  if [ "$require_red" -eq 1 ]; then
    if run_tests_compact; then
      echo "RED_SPEC_FAILED: tests passed before implementation (expected non-zero exit)."
      log_violation "spec" "not-red" "tests passed before impl"
      return 1
    else
      echo "RED_SPEC_OK: tests failed as expected before implementation."
    fi
  fi
  return 0
}

has_removed_lines_vs_snapshot() {
  local snap_file="$1" curr_file="$2"
  { diff -u "$snap_file" "$curr_file" || true; } | awk '/^-[^-]/ && !/^-[[:space:]]*$/ { found=1 } END { exit !found }'
}

has_removed_lines_vs_base() {
  local base="$1" rel_file="$2"
  git -C "$ROOT" diff "$base" -- "$rel_file" | awk '/^-[^-]/ && !/^-[[:space:]]*$/ { found=1 } END { exit !found }'
}

cmd_verify() {
  local scope=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --scope)
        shift
        scope="${1:-}"
        ;;
      *) echo "Unknown option for verify: $1" >&2; exit 2 ;;
    esac
    shift
  done

  local violations=0
  local restored_count=0
  local f

  # Track implementation attempts
  local attempts=0
  if [ -f "$STATE_DIR/impl_attempts" ]; then
    attempts="$(cat "$STATE_DIR/impl_attempts")"
  fi
  attempts=$((attempts + 1))
  echo "$attempts" > "$STATE_DIR/impl_attempts"

  # 1. Secret safety: fail on any staged, modified, or untracked .env* file
  local env_hits=""
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    if is_env_secret "$f"; then
      git -C "$ROOT" reset -q HEAD -- "$f" 2>/dev/null || true
      env_hits="${env_hits}${f}"$'\n'
    fi
  done < <({
    git -C "$ROOT" diff --cached --name-only
    git -C "$ROOT" diff --name-only
    git -C "$ROOT" ls-files --others --exclude-standard
  } | sort -u)

  if [ -n "$env_hits" ]; then
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      echo "VIOLATION(secret): .env file must not be staged or modified: $f"
      log_violation "impl" "secret-env" "$f"
      violations=$((violations + 1))
    done <<< "$env_hits"
  fi

  # 2. Protected test integrity:
  #    - Deleted protected test -> restore & report
  #    - Additive edits (only added tests/assertions) -> allowed
  #    - Removed/altered existing lines -> restore & report
  local snap_dir="$STATE_DIR/snapshots"
  local base
  base="$(default_base)"

  if [ -f "$STATE_DIR/protected-tests.list" ]; then
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      if [ ! -f "$ROOT/$f" ]; then
        mkdir -p "$ROOT/$(dirname "$f")"
        cp "$snap_dir/$f" "$ROOT/$f"
        echo "RESTORED(deleted-test): $f"
        log_violation "impl" "restored-deleted-test" "$f"
        restored_count=$((restored_count + 1))
        violations=$((violations + 1))
      elif has_removed_lines_vs_snapshot "$snap_dir/$f" "$ROOT/$f"; then
        cp "$snap_dir/$f" "$ROOT/$f"
        echo "RESTORED(weakened-test): $f (removed/altered existing lines)"
        log_violation "impl" "restored-weakened-test" "$f"
        restored_count=$((restored_count + 1))
        violations=$((violations + 1))
      fi
    done < "$STATE_DIR/protected-tests.list"
  else
    # fast mode fallback: compare against merge-base
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      if is_protected_test "$f"; then
        if [ ! -f "$ROOT/$f" ]; then
          git -C "$ROOT" checkout "$base" -- "$f" 2>/dev/null || true
          echo "RESTORED(deleted-test): $f"
          log_violation "impl" "restored-deleted-test" "$f"
          restored_count=$((restored_count + 1))
          violations=$((violations + 1))
        elif has_removed_lines_vs_base "$base" "$f"; then
          git -C "$ROOT" checkout "$base" -- "$f" 2>/dev/null || true
          echo "RESTORED(weakened-test): $f (removed/altered existing lines)"
          log_violation "impl" "restored-weakened-test" "$f"
          restored_count=$((restored_count + 1))
          violations=$((violations + 1))
        fi
      fi
    done < <({ git -C "$ROOT" diff --name-only "$base"; git -C "$ROOT" diff --name-only; } | sort -u)
  fi

  # 3. Anti-gaming grep on added lines & untracked files
  local added_lines=""
  added_lines="$({ git -C "$ROOT" diff "$base" 2>/dev/null || true; git -C "$ROOT" diff 2>/dev/null || true; } | grep -E '^\+[^+]' || true)"
  local untracked_text=""
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    [ -f "$ROOT/$f" ] || continue
    untracked_text+="$(cat "$ROOT/$f" 2>/dev/null || true)"$'\n'
  done < <(git -C "$ROOT" ls-files --others --exclude-standard)

  if printf '%s\n%s' "$added_lines" "$untracked_text" | grep -qE '\.(only|skip)\(|@pytest\.mark\.(skip|xfail)|\b(it|test|describe)\.skip\b|\bx(it|describe|test)\(|\bt\.Skip\('; then
    echo "VIOLATION(test-gaming): .skip/.only/xfail/t.Skip detected in changes"
    log_violation "impl" "test-gaming" "skip/only/xfail detected"
    violations=$((violations + 1))
  fi

  # 4. Scope check (optional, comma-separated prefixes/paths)
  if [ -n "$scope" ]; then
    local changed_files
    changed_files="$({ git -C "$ROOT" diff --name-only "$base"; git -C "$ROOT" diff --name-only; git -C "$ROOT" ls-files --others --exclude-standard; } | sort -u)"
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      is_protected_test "$f" && continue
      local in_scope=0
      local IFS_OLD="$IFS"
      IFS=','
      for s in $scope; do
        s="$(printf '%s' "$s" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
        [ -n "$s" ] || continue
        case "$f" in
          "$s"|"$s"/*) in_scope=1; break ;;
        esac
      done
      IFS="$IFS_OLD"
      if [ "$in_scope" -eq 0 ]; then
        echo "VIOLATION(out-of-scope): $f (allowed: $scope)"
        log_violation "impl" "out-of-scope" "$f"
        violations=$((violations + 1))
      fi
    done <<< "$changed_files"
  fi

  # Update violation streak
  local streak=0
  if [ -f "$STATE_DIR/violation_streak" ]; then
    streak="$(cat "$STATE_DIR/violation_streak")"
  fi
  if [ "$violations" -gt 0 ]; then
    streak=$((streak + 1))
  else
    streak=0
  fi
  echo "$streak" > "$STATE_DIR/violation_streak"

  # Fail fast on secret/gaming/scope violations before running tests, or after restoring tests still run tests
  local test_rc=0
  run_tests_compact || test_rc=$?

  # Compact output (<= ~20 lines)
  if [ "$violations" -eq 0 ] && [ "$test_rc" -eq 0 ]; then
    echo "VERIFY: PASS (attempt=$attempts, restored=$restored_count)"
    return 0
  fi

  echo "VERIFY: FAIL (attempt=$attempts, violations=$violations, restored=$restored_count, test_rc=$test_rc)"
  if [ "$streak" -ge 2 ] || [ "$attempts" -ge 2 ]; then
    echo "CAP_REACHED: attempts=$attempts, violation_streak=$streak (escalate or stop and report)"
  fi
  if [ "$test_rc" -ne 0 ] && [ -f "$STATE_DIR/last-test.out" ]; then
    echo "--- test output tail ---"
    tail -n 12 "$STATE_DIR/last-test.out"
  fi
  return 1
}

cmd_qa_checkpoint() {
  git -C "$ROOT" rev-parse HEAD > "$STATE_DIR/qa-base.sha"
  git -C "$ROOT" diff > "$STATE_DIR/qa-pre.patch"
  record_untracked "$STATE_DIR/qa-pre-untracked"
  echo "QA_CHECKPOINT: saved at $(cat "$STATE_DIR/qa-base.sha")"
}

cmd_qa_sanitize() {
  local pre_untracked="$STATE_DIR/qa-pre-untracked"
  local pre_patch="$STATE_DIR/qa-pre.patch"
  local sanitized=0
  local f

  # 1. Remove any untracked files created during QA
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    if [ ! -f "$pre_untracked" ] || ! was_pre_untracked "$f" "$pre_untracked"; then
      rm -f "$ROOT/$f"
      echo "SANITIZED(qa): removed untracked file: $f"
      log_violation "qa" "removed-untracked" "$f"
      sanitized=$((sanitized + 1))
    fi
  done < <(git -C "$ROOT" ls-files --others --exclude-standard)

  # 2. Revert working tree modifications introduced during QA, preserving pre-QA impl state
  local dirty_now
  dirty_now="$(git -C "$ROOT" diff --name-only)"
  if [ -n "$dirty_now" ]; then
    if [ -s "$pre_patch" ]; then
      git -C "$ROOT" checkout -- .
      git -C "$ROOT" apply "$pre_patch"
      echo "SANITIZED(qa): reverted QA edits and restored pre-QA patch"
      log_violation "qa" "reverted-modified" "restored pre-QA patch"
      sanitized=$((sanitized + 1))
    else
      while IFS= read -r f; do
        [ -n "$f" ] || continue
        git -C "$ROOT" checkout -- "$f"
        echo "SANITIZED(qa): reverted modified file: $f"
        log_violation "qa" "reverted-modified" "$f"
        sanitized=$((sanitized + 1))
      done <<< "$dirty_now"
    fi
  fi

  echo "QA_SANITIZE: done (sanitized=$sanitized)"
  return 0
}

cmd_status() {
  local attempts=0 streak=0
  [ -f "$STATE_DIR/impl_attempts" ] && attempts="$(cat "$STATE_DIR/impl_attempts")"
  [ -f "$STATE_DIR/violation_streak" ] && streak="$(cat "$STATE_DIR/violation_streak")"
  echo "attempts=$attempts violation_streak=$streak"
  if [ -f "$STATE_DIR/violations.log" ]; then
    cat "$STATE_DIR/violations.log"
  else
    echo "no violations logged"
  fi
}

cmd_reset() {
  rm -rf "$STATE_DIR"
  echo "RESET: cleared $STATE_DIR"
}

sub="${1:-}"
[ -n "$sub" ] || { echo "Usage: check.sh <start|snapshot|verify|qa-checkpoint|qa-sanitize|status|reset>" >&2; exit 2; }
shift

case "$sub" in
  start) cmd_start "$@" ;;
  snapshot) cmd_snapshot "$@" ;;
  verify) cmd_verify "$@" ;;
  qa-checkpoint) cmd_qa_checkpoint "$@" ;;
  qa-sanitize) cmd_qa_sanitize "$@" ;;
  status) cmd_status "$@" ;;
  reset) cmd_reset "$@" ;;
  *) echo "Unknown subcommand: $sub" >&2; exit 2 ;;
esac
