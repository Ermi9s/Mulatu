#!/usr/bin/env bash
# test_dispatch.sh: Tests for scripts/dispatch.sh using mock custom worker.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DISPATCH="$ROOT/scripts/dispatch.sh"

PASS=0
FAIL=0

assert_eq() {
  local got="$1" want="$2" msg="$3"
  if [ "$got" = "$want" ]; then
    PASS=$((PASS + 1))
    echo "  PASS: $msg"
  else
    FAIL=$((FAIL + 1))
    echo "  FAIL: $msg (got='$got', want='$want')" >&2
  fi
}

assert_contains() {
  local haystack="$1" needle="$2" msg="$3"
  if printf '%s\n' "$haystack" | grep -qF "$needle"; then
    PASS=$((PASS + 1))
    echo "  PASS: $msg"
  else
    FAIL=$((FAIL + 1))
    echo "  FAIL: $msg (missing '$needle')" >&2
  fi
}

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "=== 1. discover runs cleanly ==="
out="$("$DISPATCH" discover)" && rc=0 || rc=$?
assert_eq "$rc" "0" "discover exits 0"
assert_contains "$out" "opencode:" "discover lists opencode"
assert_contains "$out" "claude:" "discover lists claude"
assert_contains "$out" "codex:" "discover lists codex"
assert_contains "$out" "gemini:" "discover lists gemini"

echo "=== 2. custom CLI passes role + prompt + model + dir ==="
out="$(WORKER_CMD='printf "PWD=%s MODEL=%s\n%s\n" "$(pwd)" "$MODEL_OVERRIDE" "$PROMPT"' \
  "$DISPATCH" --cli custom --model "my-model" --role impl --dir "$TMP_DIR" --prompt "Do thing")"
assert_contains "$out" "PWD=$TMP_DIR MODEL=my-model" "workdir and model passed"
assert_contains "$out" "# Role: Implementer (impl)" "role template prepended"
assert_contains "$out" "Do thing" "task prompt included"

echo "=== 3. prompt-file + stdin ==="
printf 'From file' > "$TMP_DIR/p.txt"
out="$(WORKER_CMD='printf "%s" "$PROMPT"' "$DISPATCH" --cli custom --prompt-file "$TMP_DIR/p.txt")"
assert_eq "$out" "From file" "prompt-file read"

out="$(printf 'From stdin' | WORKER_CMD='printf "%s" "$PROMPT"' "$DISPATCH" --cli custom)"
assert_eq "$out" "From stdin" "stdin prompt read"

echo "=== 4. unknown role fails cleanly ==="
rc=0
"$DISPATCH" --cli custom --role nope --prompt "hi" >/dev/null 2>&1 || rc=$?
assert_eq "$rc" "2" "unknown role exits 2"

echo ""
echo "Summary: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
