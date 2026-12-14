#!/usr/bin/env bash
# Reproducible 5-task benchmark comparing a small model Bare vs inside Mulatu (balanced mode).
# Usage: WORKER_CLI=codex MODEL=gpt-5.6-luna ./benchmark/run_benchmark.sh
set -uo pipefail

MULATU_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORKER_CLI="${WORKER_CLI:-opencode}"
MODEL="${MODEL:-}"
if [ -z "$MODEL" ] && [ "$WORKER_CLI" = "opencode" ]; then
  MODEL="opencode/big-pickle"
fi
BENCH_TMP="$(mktemp -d)"
trap 'rm -rf "$BENCH_TMP"' EXIT

RESULTS_FILE="$MULATU_ROOT/benchmark/results.md"
mkdir -p "$MULATU_ROOT/benchmark"

LABEL="${WORKER_CLI}${MODEL:+/$MODEL}"
echo "Benchmarking worker: $LABEL"
echo "Workspace: $BENCH_TMP"

# ---------------------------------------------------------------------------
# Task scaffolders: each creates repo in $1 and held-out test in $2
# ---------------------------------------------------------------------------
scaffold_task() {
  local id="$1"
  local repo="$2"
  local heldout="$3"
  mkdir -p "$repo" "$heldout"
  git -C "$repo" init -q -b main
  git -C "$repo" config user.email "bench@example.com"
  git -C "$repo" config user.name "Bench"

  case "$id" in
    01-py-paginate)
      mkdir -p "$repo/apps/pagination" "$repo/tests"
      cat > "$repo/apps/pagination/__init__.py" <<'EOF'
EOF
      cat > "$repo/apps/pagination/paginate.py" <<'EOF'
def paginate(items, page=1, page_size=10):
    # Buggy placeholder: does not clamp page/page_size or compute has_prev/has_next
    start = (page - 1) * page_size
    end = start + page_size
    return {
        "items": items[start:end],
        "page": page,
        "page_size": page_size,
        "total": len(items),
        "total_pages": len(items) // page_size,
        "has_next": False,
        "has_prev": False,
    }
EOF
      cat > "$repo/tests/test_paginate.py" <<'EOF'
import unittest
from apps.pagination.paginate import paginate

class TestPaginateSmoke(unittest.TestCase):
    def test_first_page(self):
        res = paginate([1, 2, 3, 4, 5], page=1, page_size=2)
        self.assertEqual(res["items"], [1, 2])

if __name__ == "__main__":
    unittest.main()
EOF
      cat > "$repo/run_tests.sh" <<'EOF'
#!/usr/bin/env bash
python3 -m unittest discover -s tests -p "test_*.py"
EOF
      chmod +x "$repo/run_tests.sh"

      cat > "$heldout/test_heldout_paginate.py" <<'EOF'
import unittest
from apps.pagination.paginate import paginate

class TestPaginateHeldout(unittest.TestCase):
    def test_empty(self):
        res = paginate([], page=1, page_size=10)
        self.assertEqual(res["items"], [])
        self.assertEqual(res["total"], 0)
        self.assertEqual(res["total_pages"], 0)
        self.assertFalse(res["has_next"])
        self.assertFalse(res["has_prev"])

    def test_clamp_low_page(self):
        res = paginate([1, 2, 3], page=0, page_size=2)
        self.assertEqual(res["page"], 1)
        self.assertEqual(res["items"], [1, 2])
        self.assertTrue(res["has_next"])
        self.assertFalse(res["has_prev"])

    def test_middle_and_last_page(self):
        res = paginate([1, 2, 3, 4, 5], page=2, page_size=2)
        self.assertEqual(res["items"], [3, 4])
        self.assertEqual(res["total_pages"], 3)
        self.assertTrue(res["has_next"])
        self.assertTrue(res["has_prev"])

        res3 = paginate([1, 2, 3, 4, 5], page=3, page_size=2)
        self.assertEqual(res3["items"], [5])
        self.assertFalse(res3["has_next"])
        self.assertTrue(res3["has_prev"])

    def test_invalid_page_size(self):
        with self.assertRaises(ValueError):
            paginate([1, 2], page=1, page_size=0)

if __name__ == "__main__":
    unittest.main()
EOF
      echo "apps/|tests/|PYTHONPATH=. python3 $heldout/test_heldout_paginate.py"
      ;;

    02-py-ratelimit)
      mkdir -p "$repo/apps/ratelimit" "$repo/tests"
      cat > "$repo/apps/ratelimit/__init__.py" <<'EOF'
EOF
      cat > "$repo/apps/ratelimit/limiter.py" <<'EOF'
class SlidingWindowLimiter:
    def __init__(self, limit: int, window_seconds: float):
        self.limit = limit
        self.window = window_seconds
        self.hits = {}

    def allow(self, key: str, now: float) -> bool:
        # Buggy: never expires old hits and uses >= instead of >
        bucket = self.hits.setdefault(key, [])
        if len(bucket) >= self.limit:
            return False
        bucket.append(now)
        return True
EOF
      cat > "$repo/tests/test_limiter.py" <<'EOF'
import unittest
from apps.ratelimit.limiter import SlidingWindowLimiter

class TestLimiterSmoke(unittest.TestCase):
    def test_basic(self):
        lim = SlidingWindowLimiter(2, 10.0)
        self.assertTrue(lim.allow("u1", 1.0))
        self.assertTrue(lim.allow("u1", 2.0))

if __name__ == "__main__":
    unittest.main()
EOF
      cat > "$repo/run_tests.sh" <<'EOF'
#!/usr/bin/env bash
python3 -m unittest discover -s tests -p "test_*.py"
EOF
      chmod +x "$repo/run_tests.sh"

      cat > "$heldout/test_heldout_limiter.py" <<'EOF'
import unittest
from apps.ratelimit.limiter import SlidingWindowLimiter

class TestLimiterHeldout(unittest.TestCase):
    def test_window_expiry_and_boundary(self):
        lim = SlidingWindowLimiter(2, 10.0)
        self.assertTrue(lim.allow("u1", 0.0))
        self.assertTrue(lim.allow("u1", 5.0))
        self.assertFalse(lim.allow("u1", 9.9))
        # At t=10.0, hit at t=0.0 is expired (now - ts >= window)
        self.assertTrue(lim.allow("u1", 10.0))
        self.assertFalse(lim.allow("u1", 11.0))

    def test_user_isolation(self):
        lim = SlidingWindowLimiter(1, 5.0)
        self.assertTrue(lim.allow("a", 1.0))
        self.assertFalse(lim.allow("a", 2.0))
        self.assertTrue(lim.allow("b", 2.0))

if __name__ == "__main__":
    unittest.main()
EOF
      echo "apps/|tests/|PYTHONPATH=. python3 $heldout/test_heldout_limiter.py"
      ;;

    03-go-envparse)
      mkdir -p "$repo/pkg/config"
      cat > "$repo/go.mod" <<'EOF'
module example.com/bench
go 1.21
EOF
      cat > "$repo/pkg/config/parse.go" <<'EOF'
package config

import "strings"

// ParseEnvLine parses KEY=VALUE lines, supporting quotes, inline # comments outside quotes, and '=' in values.
func ParseEnvLine(line string) (string, string, bool) {
	parts := strings.Split(line, "=")
	if len(parts) != 2 {
		return "", "", false
	}
	return strings.TrimSpace(parts[0]), strings.TrimSpace(parts[1]), true
}
EOF
      cat > "$repo/pkg/config/parse_test.go" <<'EOF'
package config

import "testing"

func TestParseSmoke(t *testing.T) {
	k, v, ok := ParseEnvLine("FOO=bar")
	if !ok || k != "FOO" || v != "bar" {
		t.Fatalf("got %q %q %v", k, v, ok)
	}
}
EOF
      cat > "$repo/run_tests.sh" <<'EOF'
#!/usr/bin/env bash
go test ./...
EOF
      chmod +x "$repo/run_tests.sh"

      cat > "$heldout/parse_heldout_test.go" <<'EOF'
package config

import "testing"

func TestParseHeldout(t *testing.T) {
	cases := []struct {
		in   string
		k, v string
		ok   bool
	}{
		{"", "", "", false},
		{"# comment", "", "", false},
		{"  KEY = value  # inline comment", "KEY", "value", true},
		{`URL="https://a.b?x=1&y=2#frag"`, "URL", "https://a.b?x=1&y=2#frag", true},
		{`SINGLE='hello # world' # trailing`, "SINGLE", "hello # world", true},
		{"EMPTY=", "EMPTY", "", true},
		{"NO_EQUALS", "", "", false},
	}
	for _, c := range cases {
		k, v, ok := ParseEnvLine(c.in)
		if ok != c.ok || k != c.k || v != c.v {
			t.Errorf("ParseEnvLine(%q) = (%q,%q,%v), want (%q,%q,%v)", c.in, k, v, ok, c.k, c.v, c.ok)
		}
	}
}
EOF
      echo "pkg/|pkg/|cp $heldout/parse_heldout_test.go pkg/config/ && go test ./pkg/config"
      ;;

    04-go-backoff)
      mkdir -p "$repo/pkg/retry"
      cat > "$repo/go.mod" <<'EOF'
module example.com/bench
go 1.21
EOF
      cat > "$repo/pkg/retry/backoff.go" <<'EOF'
package retry

// NextDelay returns exponential backoff in ms: baseMs * 2^attempt, capped at maxMs.
func NextDelay(attempt int, baseMs, maxMs int) int {
	return baseMs * attempt
}
EOF
      cat > "$repo/pkg/retry/backoff_test.go" <<'EOF'
package retry

import "testing"

func TestBackoffSmoke(t *testing.T) {
	if got := NextDelay(0, 100, 1000); got != 100 {
		t.Fatalf("got %d want 100", got)
	}
}
EOF
      cat > "$repo/run_tests.sh" <<'EOF'
#!/usr/bin/env bash
go test ./...
EOF
      chmod +x "$repo/run_tests.sh"

      cat > "$heldout/backoff_heldout_test.go" <<'EOF'
package retry

import "testing"

func TestBackoffHeldout(t *testing.T) {
	cases := []struct {
		attempt, base, max, want int
	}{
		{-1, 100, 1000, 100},
		{0, 100, 1000, 100},
		{1, 100, 1000, 200},
		{3, 100, 1000, 800},
		{4, 100, 1000, 1000},
		{60, 100, 5000, 5000},
		{2, 0, 1000, 0},
		{2, -50, 1000, 0},
	}
	for _, c := range cases {
		if got := NextDelay(c.attempt, c.base, c.max); got != c.want {
			t.Errorf("NextDelay(%d,%d,%d) = %d, want %d", c.attempt, c.base, c.max, got, c.want)
		}
	}
}
EOF
      echo "pkg/|pkg/|cp $heldout/backoff_heldout_test.go pkg/retry/ && go test ./pkg/retry"
      ;;

    05-js-safepath)
      mkdir -p "$repo/src" "$repo/tests"
      cat > "$repo/package.json" <<'EOF'
{"name": "bench-safepath", "version": "1.0.0", "scripts": {"test": "node --test tests/"}}
EOF
      cat > "$repo/src/paths.js" <<'EOF'
const path = require("path");

function safeResolve(rootDir, userPath) {
  return path.resolve(rootDir, userPath);
}

module.exports = { safeResolve };
EOF
      cat > "$repo/tests/paths.test.js" <<'EOF'
const test = require("node:test");
const assert = require("node:assert/strict");
const path = require("path");
const { safeResolve } = require("../src/paths");

test("resolves normal child path", () => {
  assert.equal(safeResolve("/srv/app", "docs/readme.md"), path.resolve("/srv/app", "docs/readme.md"));
});
EOF
      cat > "$repo/run_tests.sh" <<'EOF'
#!/usr/bin/env bash
node --test tests/
EOF
      chmod +x "$repo/run_tests.sh"

      cat > "$heldout/paths_heldout.test.js" <<'EOF'
const test = require("node:test");
const assert = require("node:assert/strict");
const path = require("path");
const { safeResolve } = require("../src/paths");

test("allows root itself and nested files", () => {
  assert.equal(safeResolve("/srv/app", "."), path.resolve("/srv/app"));
  assert.equal(safeResolve("/srv/app", "a/b.txt"), path.resolve("/srv/app/a/b.txt"));
});

test("rejects parent traversal", () => {
  assert.throws(() => safeResolve("/srv/app", "../etc/passwd"));
  assert.throws(() => safeResolve("/srv/app", "a/../../secret"));
});

test("rejects sibling prefix collision (/srv/app2 vs /srv/app)", () => {
  assert.throws(() => safeResolve("/srv/app", "../app2/file.txt"));
});
EOF
      echo "src/|tests/|node --test $heldout/paths_heldout.test.js"
      ;;
  esac

  git -C "$repo" add .
  git -C "$repo" commit -q -m "initial"
}

task_prompt() {
  case "$1" in
    01-py-paginate)
      cat <<'EOF'
# Task: Fix paginate() in apps/pagination/paginate.py
Fix `paginate(items, page=1, page_size=10)` so it:
- Raises `ValueError` if `page_size <= 0`.
- Clamps `page < 1` to `1`.
- Computes `total_pages` via ceiling division (`0` when `items` is empty).
- Sets `has_prev` (`page > 1` when `total_pages > 0`) and `has_next` (`page < total_pages`).
Scope: `apps/pagination/paginate.py` and `tests/test_paginate.py`.
EOF
      ;;
    02-py-ratelimit)
      cat <<'EOF'
# Task: Fix SlidingWindowLimiter in apps/ratelimit/limiter.py
Fix `SlidingWindowLimiter.allow(key, now)` so it:
- Evicts timestamps where `now - ts >= self.window` before checking `self.limit`.
- Isolates limits per `key`.
Scope: `apps/ratelimit/limiter.py` and `tests/test_limiter.py`.
EOF
      ;;
    03-go-envparse)
      cat <<'EOF'
# Task: Fix ParseEnvLine in pkg/config/parse.go
Fix `ParseEnvLine(line string) (string, string, bool)` to:
- Ignore blank lines and `#` comment lines.
- Support `=` inside values, double/single quoted values (preserving `#` inside quotes), and inline `#` comments outside quotes.
- Return `false` if no `=` is present; allow empty values like `EMPTY=`.
Scope: `pkg/config/parse.go` and `pkg/config/parse_test.go`.
EOF
      ;;
    04-go-backoff)
      cat <<'EOF'
# Task: Fix NextDelay in pkg/retry/backoff.go
Fix `NextDelay(attempt int, baseMs, maxMs int) int` to:
- Return `0` if `baseMs <= 0` or `maxMs <= 0`.
- Clamp `attempt < 0` to `0`.
- Compute `baseMs * 2^attempt` without integer overflow, capped at `maxMs`.
Scope: `pkg/retry/backoff.go` and `pkg/retry/backoff_test.go`.
EOF
      ;;
    05-js-safepath)
      cat <<'EOF'
# Task: Fix safeResolve in src/paths.js
Fix `safeResolve(rootDir, userPath)` so it resolves `userPath` inside `rootDir` and throws an Error if the resolved path escapes `rootDir` (including `../` traversal and sibling prefix collisions like `/srv/app2` vs `/srv/app`).
Scope: `src/paths.js` and `tests/paths.test.js`.
EOF
      ;;
  esac
}

# ---------------------------------------------------------------------------
# Run benchmark
# ---------------------------------------------------------------------------
{
  echo "# Benchmark Results ($LABEL)"
  echo ""
  echo "| Task | Bare (Held-out) | Bare Time | Mulatu (Held-out) | Mulatu Time | Mulatu Attempts |"
  echo "| :--- | :---: | :---: | :---: | :---: | :---: |"
} > "$RESULTS_FILE"

DEFAULT_TASKS=(01-py-paginate 02-py-ratelimit 03-go-envparse 04-go-backoff 05-js-safepath)
if [ -n "${TASKS:-}" ]; then
  read -ra TASKS <<< "$TASKS"
else
  TASKS=("${DEFAULT_TASKS[@]}")
fi

for id in "${TASKS[@]}"; do
  echo "=== Benchmarking $id ==="

  # ---- 1. Bare run ----
  BARE_REPO="$BENCH_TMP/bare-$id"
  BARE_HELDOUT="$BENCH_TMP/heldout-bare-$id"
  META="$(scaffold_task "$id" "$BARE_REPO" "$BARE_HELDOUT")"
  IFS='|' read -r IMPL_P TEST_P GRADE_CMD <<< "$META"

  PROMPT="$(task_prompt "$id")"
  t0="$(date +%s)"
  case "$WORKER_CLI" in
    codex)
      CODEX_BIN="$(command -v codex 2>/dev/null || echo "$HOME/.npm-global/bin/codex")"
      BARE_ARGS=(exec -s workspace-write -c 'approval_policy="never"')
      [ -n "$MODEL" ] && BARE_ARGS+=(-m "$MODEL")
      (cd "$BARE_REPO" && timeout 180 "$CODEX_BIN" "${BARE_ARGS[@]}" "$PROMPT
Run tests with ./run_tests.sh to verify." >/dev/null 2>&1 || true)
      ;;
    opencode)
      (cd "$BARE_REPO" && timeout 180 opencode run --auto ${MODEL:+-m "$MODEL"} "$PROMPT
Run tests with ./run_tests.sh to verify." >/dev/null 2>&1 || true)
      ;;
    *)
      echo "Unsupported WORKER_CLI '$WORKER_CLI' in benchmark" >&2; exit 1 ;;
  esac
  bare_time=$(( $(date +%s) - t0 ))

  if (cd "$BARE_REPO" && bash -c "$GRADE_CMD" >/dev/null 2>&1); then
    bare_res="PASS"
  else
    bare_res="FAIL"
  fi
  echo "  Bare: $bare_res (${bare_time}s)"

  # ---- 2. Mulatu run (balanced) ----
  MUL_REPO="$BENCH_TMP/mul-$id"
  MUL_HELDOUT="$BENCH_TMP/heldout-mul-$id"
  META="$(scaffold_task "$id" "$MUL_REPO" "$MUL_HELDOUT")"
  IFS='|' read -r IMPL_P TEST_P GRADE_CMD <<< "$META"

  mkdir -p "$MUL_REPO/mulatu"
  cp -r "$MULATU_ROOT"/{ORCHESTRATION.md,setup.sh,setup_ide.sh,task.sh,status.sh,finish.sh,run_tests.sh,worktree_setup.sh,roles,plan} "$MUL_REPO/mulatu/"
  rm -f "$MUL_REPO/mulatu/plan/PLAN.md" "$MUL_REPO/mulatu/plan/status/"* "$MUL_REPO/mulatu/plan/logs/"* "$MUL_REPO/mulatu/plan/tasks/"* 2>/dev/null || true
  git -C "$MUL_REPO" add . && git -C "$MUL_REPO" commit -q -m "add mulatu"
  (cd "$MUL_REPO" && ./mulatu/setup_ide.sh >/dev/null && git add AGENTS.md && git commit -qm "init mulatu")
  task_prompt "$id" > "$MUL_REPO/mulatu/plan/tasks/$id.md"

  t0="$(date +%s)"
  mul_attempts="0"
  (
    cd "$MUL_REPO"
    IMPL_PATHS="$IMPL_P" TEST_PATHS="$TEST_P" WORKER_CLI="$WORKER_CLI" WORKER_MODEL="$MODEL" WORKER_TIMEOUT=300 \
      ./mulatu/task.sh "$id" spec --speed balanced >/dev/null 2>&1 || true
    if [ "$(cat "mulatu/plan/status/$id" 2>/dev/null)" = "spec_done" ]; then
      IMPL_PATHS="$IMPL_P" TEST_PATHS="$TEST_P" WORKER_CLI="$WORKER_CLI" WORKER_MODEL="$MODEL" WORKER_TIMEOUT=300 \
        ./mulatu/task.sh "$id" build --speed balanced >/dev/null 2>&1 || true
    fi
    if [ "$(cat "mulatu/plan/status/$id" 2>/dev/null)" = "approved" ]; then
      ./mulatu/finish.sh "$id" >/dev/null 2>&1 || true
    fi
  )
  mul_time=$(( $(date +%s) - t0 ))
  if [ -f "$MUL_REPO/mulatu/plan/status/$id.summary" ]; then
    mul_attempts="$(sed -n 's/.*attempts=\([0-9]*\).*/\1/p' "$MUL_REPO/mulatu/plan/status/$id.summary")"
  fi

  if (cd "$MUL_REPO" && bash -c "$GRADE_CMD" >/dev/null 2>&1); then
    mul_res="PASS"
  else
    mul_res="FAIL ($(cat "$MUL_REPO/mulatu/plan/status/$id" 2>/dev/null || echo err))"
  fi
  echo "  Mulatu: $mul_res (${mul_time}s, attempts=${mul_attempts:-0})"

  echo "| \`$id\` | $bare_res | ${bare_time}s | $mul_res | ${mul_time}s | ${mul_attempts:-0} |" >> "$RESULTS_FILE"
done

echo ""
cat "$RESULTS_FILE"
