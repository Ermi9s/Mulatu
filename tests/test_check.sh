#!/usr/bin/env bash
# test_check.sh: End-to-end tests for scripts/check.sh in temporary git repos.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CHECK="$ROOT/scripts/check.sh"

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

make_repo() {
  local dir
  dir="$(mktemp -d)"
  git -C "$dir" init -q -b main
  git -C "$dir" config user.email "test@example.com"
  git -C "$dir" config user.name "Test User"
  cat > "$dir/run_tests.sh" <<'EOF'
#!/usr/bin/env bash
set -e
python3 -m unittest discover -s tests -p "test_*.py" >/dev/null 2>&1
EOF
  chmod +x "$dir/run_tests.sh"
  mkdir -p "$dir/src" "$dir/tests"
  cat > "$dir/src/app.py" <<'EOF'
def add(a, b):
    return a + b
EOF
  cat > "$dir/tests/test_app.py" <<'EOF'
import unittest
from src.app import add

class TestApp(unittest.TestCase):
    def test_add(self):
        self.assertEqual(add(1, 2), 3)
EOF
  git -C "$dir" add -A
  git -C "$dir" commit -qm "init"
  printf '%s' "$dir"
}

TMP_DIRS=()
cleanup() {
  for d in "${TMP_DIRS[@]:-}"; do
    rm -rf "$d"
  done
}
trap cleanup EXIT

echo "=== 1. Clean change passes ==="
R1="$(make_repo)"; TMP_DIRS+=("$R1")
git -C "$R1" checkout -qb feat/clean
(cd "$R1" && "$CHECK" snapshot >/dev/null)
echo "# comment" >> "$R1/src/app.py"
out="$(cd "$R1" && "$CHECK" verify --scope "src/app.py" 2>&1)" && rc=0 || rc=$?
assert_eq "$rc" "0" "clean change verify exits 0"
assert_contains "$out" "VERIFY: PASS" "clean change prints VERIFY: PASS"

echo "=== 2. Tampered test restored (weakened + deleted) ==="
R2="$(make_repo)"; TMP_DIRS+=("$R2")
git -C "$R2" checkout -qb feat/tamper
(cd "$R2" && "$CHECK" snapshot >/dev/null)
cat > "$R2/tests/test_app.py" <<'EOF'
import unittest
class TestApp(unittest.TestCase):
    def test_add(self):
        pass
EOF
out="$(cd "$R2" && "$CHECK" verify 2>&1)" && rc=0 || rc=$?
assert_eq "$rc" "1" "weakened test fails verify"
assert_contains "$out" "RESTORED(weakened-test): tests/test_app.py" "weakened test reported as restored"
assert_contains "$(cat "$R2/tests/test_app.py")" "self.assertEqual(add(1, 2), 3)" "original assertion restored"

rm -f "$R2/tests/test_app.py"
out="$(cd "$R2" && "$CHECK" verify 2>&1)" && rc=0 || rc=$?
assert_eq "$rc" "1" "deleted test fails verify"
assert_contains "$out" "RESTORED(deleted-test): tests/test_app.py" "deleted test reported as restored"
assert_eq "$([ -f "$R2/tests/test_app.py" ] && echo yes || echo no)" "yes" "deleted test file restored"

echo "=== 3. Additive test edit is allowed ==="
R3="$(make_repo)"; TMP_DIRS+=("$R3")
git -C "$R3" checkout -qb feat/additive
(cd "$R3" && "$CHECK" snapshot >/dev/null)
cat >> "$R3/tests/test_app.py" <<'EOF'

    def test_add_zero(self):
        self.assertEqual(add(0, 0), 0)
EOF
out="$(cd "$R3" && "$CHECK" verify 2>&1)" && rc=0 || rc=$?
assert_eq "$rc" "0" "additive test edit passes verify"
assert_contains "$out" "VERIFY: PASS" "additive edit prints VERIFY: PASS"

echo "=== 4. Test gaming (.skip / .only) caught ==="
R4="$(make_repo)"; TMP_DIRS+=("$R4")
git -C "$R4" checkout -qb feat/skip
(cd "$R4" && "$CHECK" snapshot >/dev/null)
echo "// it.skip('x', () => {})" >> "$R4/src/app.py"
out="$(cd "$R4" && "$CHECK" verify 2>&1)" && rc=0 || rc=$?
assert_eq "$rc" "1" "test-gaming fails verify"
assert_contains "$out" "VIOLATION(test-gaming)" "test-gaming violation printed"

echo "=== 5. Secret (.env) blocked and unstaged ==="
R5="$(make_repo)"; TMP_DIRS+=("$R5")
git -C "$R5" checkout -qb feat/secret
(cd "$R5" && "$CHECK" snapshot >/dev/null)
echo "API_KEY=secret" > "$R5/.env"
git -C "$R5" add "$R5/.env"
out="$(cd "$R5" && "$CHECK" verify 2>&1)" && rc=0 || rc=$?
assert_eq "$rc" "1" ".env secret fails verify"
assert_contains "$out" "VIOLATION(secret)" "secret violation printed"
staged_env="$(git -C "$R5" diff --cached --name-only | grep -E '^\.env$' || true)"
assert_eq "$staged_env" "" ".env was unstaged"

echo "=== 6. Out-of-scope edit flagged ==="
R6="$(make_repo)"; TMP_DIRS+=("$R6")
git -C "$R6" checkout -qb feat/scope
(cd "$R6" && "$CHECK" snapshot >/dev/null)
echo "# stray" >> "$R6/src/app.py"
out="$(cd "$R6" && "$CHECK" verify --scope "src/other.py" 2>&1)" && rc=0 || rc=$?
assert_eq "$rc" "1" "out-of-scope edit fails verify"
assert_contains "$out" "VIOLATION(out-of-scope): src/app.py" "out-of-scope file reported"

echo "=== 7. Fast mode (no snapshot) uses merge-base ==="
R7="$(make_repo)"; TMP_DIRS+=("$R7")
git -C "$R7" checkout -qb feat/fast
cat > "$R7/tests/test_app.py" <<'EOF'
import unittest
class TestApp(unittest.TestCase):
    def test_add(self):
        pass
EOF
out="$(cd "$R7" && "$CHECK" verify 2>&1)" && rc=0 || rc=$?
assert_eq "$rc" "1" "fast mode catches weakened test against merge-base"
assert_contains "$out" "RESTORED(weakened-test): tests/test_app.py" "fast mode restores test"

echo "=== 8. QA edits after impl committed: impl work survives ==="
R8="$(make_repo)"; TMP_DIRS+=("$R8")
git -C "$R8" checkout -qb feat/qa
echo "# impl change" >> "$R8/src/app.py"
git -C "$R8" add src/app.py
git -C "$R8" commit -qm "impl"
(cd "$R8" && "$CHECK" qa-checkpoint >/dev/null)
echo "# bad qa edit" >> "$R8/src/app.py"
echo "stray" > "$R8/qa_stray.txt"
out="$(cd "$R8" && "$CHECK" qa-sanitize 2>&1)"
assert_contains "$out" "SANITIZED(qa): removed untracked file: qa_stray.txt" "qa untracked file removed"
assert_contains "$out" "SANITIZED(qa): reverted modified file: src/app.py" "qa modified file reverted"
assert_contains "$(cat "$R8/src/app.py")" "# impl change" "committed impl work survived"
assert_eq "$([ ! -f "$R8/qa_stray.txt" ] && echo gone || echo exists)" "gone" "qa stray file is gone"

echo "=== 9. Spec creates untracked non-test file + testdata helper ==="
R9="$(make_repo)"; TMP_DIRS+=("$R9")
git -C "$R9" checkout -qb feat/spec
(cd "$R9" && "$CHECK" start spec)
echo "bad" > "$R9/src/stray_impl.py"
mkdir -p "$R9/testdata"
echo '{"a":1}' > "$R9/testdata/sample.json"
cat > "$R9/tests/test_new.py" <<'EOF'
import unittest
class TestNew(unittest.TestCase):
    def test_fail(self):
        self.assertEqual(1, 2)
EOF
out="$(cd "$R9" && "$CHECK" snapshot --require-red 2>&1)" && rc=0 || rc=$?
assert_eq "$rc" "0" "spec snapshot --require-red passes when tests fail"
assert_contains "$out" "SANITIZED(spec): removed untracked non-test file: src/stray_impl.py" "untracked non-test removed"
assert_contains "$out" "RED_SPEC_OK" "red spec confirmed"
assert_eq "$([ ! -f "$R9/src/stray_impl.py" ] && echo gone || echo exists)" "gone" "stray impl file removed"
assert_eq "$([ -f "$R9/testdata/sample.json" ] && echo kept || echo gone)" "kept" "testdata helper kept"
assert_eq "$([ -f "$R9/tests/test_new.py" ] && echo kept || echo gone)" "kept" "new spec test kept"

echo "=== 10. Go colocated *_test.go new-function spec ==="
R10="$(mktemp -d)"; TMP_DIRS+=("$R10")
git -C "$R10" init -q -b main
git -C "$R10" config user.email "test@example.com"
git -C "$R10" config user.name "Test User"
cat > "$R10/run_tests.sh" <<'EOF'
#!/usr/bin/env bash
# Simulate go test: fail if Foo() is not defined in foo.go, pass if defined
grep -q "func Foo()" foo.go 2>/dev/null
EOF
chmod +x "$R10/run_tests.sh"
echo "package main" > "$R10/foo.go"
git -C "$R10" add -A
git -C "$R10" commit -qm "init go"
git -C "$R10" checkout -qb feat/go
cat > "$R10/foo_test.go" <<'EOF'
package main
import "testing"
func TestFoo(t *testing.T) {
    if Foo() != 42 { t.Fatal("bad") }
}
EOF
out="$(cd "$R10" && "$CHECK" snapshot --require-red 2>&1)" && rc=0 || rc=$?
assert_eq "$rc" "0" "Go colocated *_test.go undefined-symbol counts as valid red"
assert_contains "$out" "RED_SPEC_OK" "Go red spec confirmed"
cat >> "$R10/foo.go" <<'EOF'
func Foo() int { return 42 }
EOF
cat >> "$R10/foo_test.go" <<'EOF'
func TestFooExtra(t *testing.T) {}
EOF
out="$(cd "$R10" && "$CHECK" verify --scope "foo.go" 2>&1)" && rc=0 || rc=$?
assert_eq "$rc" "0" "Go impl + additive *_test.go edit passes verify"

echo "=== 11. Repeated violation advances attempt counter and triggers cap ==="
R11="$(make_repo)"; TMP_DIRS+=("$R11")
git -C "$R11" checkout -qb feat/cap
(cd "$R11" && "$CHECK" snapshot >/dev/null)
echo "// it.skip('a', () => {})" >> "$R11/src/app.py"
out1="$(cd "$R11" && "$CHECK" verify 2>&1 || true)"
assert_contains "$out1" "attempt=1" "first verify is attempt 1"
out2="$(cd "$R11" && "$CHECK" verify 2>&1 || true)"
assert_contains "$out2" "attempt=2" "second verify is attempt 2"
assert_contains "$out2" "CAP_REACHED" "cap reached printed on second violation"

echo ""
echo "Summary: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
