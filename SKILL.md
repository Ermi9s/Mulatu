---
name: mulatu
description: Reliable coding workflow with speed presets (fast, balanced, thorough), role separation (spec, impl, qa), git isolation, and deterministic test/secret checks via check.sh. Triggers on "use mulatu", "fix this bug with tests", "TDD", "delegate to subagents", or multi-step bugfixes and features.
---

# Mulatu: Agent Reliability Skill

**Many agents. One composition.**

Mulatu coordinates coding tasks using one small check script (`scripts/check.sh`) and no wrapper CLI, keeping weak or fast models predictable without cold CLI startup loops.

Replace `<skill-dir>` below with the directory containing this `SKILL.md`.

## 1. Pick a Speed Preset (Silently When Clear)
Default silently based on the request (ask only if truly unclear):
- **`fast`** (default for bugfixes or changes to `<= 2` files): Implement on a git branch -> `check.sh verify` -> merge.
- **`balanced`** (default for features touching `> 2` files): `spec` -> `check.sh snapshot --require-red` -> `impl` -> `check.sh verify` -> `qa` -> merge.
- **`thorough`** (critical paths, high-risk refactors): `spec` -> `check.sh snapshot --require-red` -> user checkpoint -> `impl` -> `check.sh verify` -> fresh-context `qa` -> whole-branch test -> merge.

For bugfixes in `balanced`/`thorough`, `--require-red` is optional.

## 2. Isolate Work
- Never implement directly on `main` when delegating.
- **`fast`:** A git branch is enough (`git checkout -b task/<id>`).
- **`balanced` / `thorough` / parallel tasks:** Use a subagent `branch` workspace or `git worktree add ../wt-<id> -b task/<id>`.
- **Parallelism:** Run independent tasks (non-overlapping `Scope`) in parallel (max 3 at once), and merge one at a time.

## 3. Keep Tasks Self-Contained
Give every worker/phase everything it needs upfront so it does not waste turns exploring:
- **Goal:** 1-2 sentences on what to achieve.
- **Exact Scope:** exact file paths and symbol names (inline small files `< 150` lines directly).
- **Test Command:** the exact command to verify the change.
- **Out of Scope:** what not to touch.

## 4. Authoritative Check Commands & Role Guardrails
Treat `scripts/check.sh` output as authoritative. If it reports a restored test or a violation, fix the implementation and retry; never edit protected tests to get past it.

### Phase Commands
```bash
# Before spec (optional if branch is clean; tracks new untracked files):
bash <skill-dir>/scripts/check.sh start spec

# After spec (sanitizes stray non-test edits, snapshots protected tests, checks red):
bash <skill-dir>/scripts/check.sh snapshot --require-red

# After impl (enforces .env* safety, test integrity, anti-gaming, scope, and runs tests):
bash <skill-dir>/scripts/check.sh verify --scope "<comma-separated-scope-paths>"

# Around qa (preserves impl work and reverts any stray qa edits/files):
bash <skill-dir>/scripts/check.sh qa-checkpoint
bash <skill-dir>/scripts/check.sh qa-sanitize
```

### Roles (load `roles/<role>.md` only when that phase starts)
1. **`spec`** (`roles/spec.md`): Only edit or create test and test-support files matched by `check.sh` (`*_test.go`, `*.test.*`, `*.spec.*`, `test_*.py`, `tests/`, `specs/`, `conftest.py`, `testdata/`, `fixtures/`, `mocks/`). For compiled languages (Go, TypeScript, etc.), an undefined-symbol compile error from a new test counts as a valid red phase.
2. **`impl`** (`roles/impl.md`): Write the minimum clean code to pass all tests. Additive test cases/assertions are allowed; removing existing assertions or using `.skip` / `.only` / `xfail` / `t.Skip` is reverted/flagged by `check.sh verify`.
3. **`qa`** (`roles/qa.md`): Use a separate subagent or fresh session if the host supports it. Otherwise, review only `git diff` and `spec` without referring to your own implementation reasoning. Outputs `APPROVED` or `REJECTED` with numbered feedback. On round 2+, review only the fix diff against prior findings.

### Cross-CLI Dispatch (Optional)
By default, use your host's native subagents. When you want to route a role or task to another installed CLI (`gemini`, `opencode`, `claude`, `codex`, or `custom`), use `scripts/dispatch.sh`:
```bash
bash <skill-dir>/scripts/dispatch.sh discover
bash <skill-dir>/scripts/dispatch.sh --cli <cli> [--model <model>] --role <spec|impl|qa> --dir <workdir> --prompt "<task>"
```

### Retry Cap, Escalation, and `BLOCKED:`
- **Hard cap:** At most **2 `impl` attempts** per task.
- **If a worker hits ambiguity or missing dependencies:** Stop immediately with `BLOCKED: <reason>` rather than guessing.
- **On reaching the 2-attempt cap (`CAP_REACHED`):** Escalate once to a stronger model if the host supports switching models. If it cannot switch models, stop and report to the user with:
  1. Last test output tail
  2. `git diff --stat`
  3. What was tried

## 5. Merge & Clean Up
1. Merge cleanly (one task at a time), then re-run tests on the target branch (`bash <skill-dir>/scripts/run_tests.sh`).
2. Clean up temporary worktrees/branches (`git worktree remove`, `git branch -d`) and inspect `git diff main..HEAD --stat` before finishing.
