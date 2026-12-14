# Mulatu — Orchestration Protocol

You are the **Orchestrator**. Plan, slice, and merge; never implement directly on the main branch. Workers run through `./mulatu/task.sh` in isolated git worktrees (`../.wt-<repo>/<id>`).

## 0. Prepare
- Ensure a clean working tree on `feature/<name>` (or `fix/<name>`).
- Track progress and minor decisions in `mulatu/plan/progress.md` (`Ruling: <what> — <why>`) so a new session can resume without stalling.
- Confirm speed preset with the user:
  - `fast`: Bugfixes/small tweaks (`MAX_IMPL=2`, `MAX_QA=0`, skips `spec` & `qa`).
  - `balanced` *(default)*: Standard features (`MAX_IMPL=3`, `MAX_QA=2`).
  - `thorough`: Complex/critical work (`MAX_IMPL=5`, `MAX_QA=2`, manual spec checkpoint).
- Optional worker overrides: `WORKER_CLI`, `WORKER_MODEL`, `SPEC_MODEL`, `QA_MODEL`, `ESCALATE_MODEL`, `IMPL_PATHS`, `TEST_PATHS`.

## 1. Plan
- Write a brief `mulatu/plan/PLAN.md` (skip for single-task `fast` bugfixes).
- Write self-contained task files `mulatu/plan/tasks/NN-slug.md` with:
  `Title`, `Goal`, `Scope:` (exact file paths so `task.sh` can inline small files), `Depends on:`, `Out of scope:`.
- Only run tasks in parallel if their `Depends on:` is empty/merged and their `Scope:` lists do not overlap (max 3 concurrent workers).

## 2. Run
- `fast`: `nohup ./mulatu/task.sh <id> quick > /dev/null 2>&1 &`
- `balanced` / `thorough`: `nohup ./mulatu/task.sh <id> spec --speed <mode> > /dev/null 2>&1 &`
- Poll `cat mulatu/plan/status/<id>` (or `mulatu/plan/status/<id>.summary`) every 30–60s.
  Statuses: `spec_running`, `spec_done`, `build_running`, `approved`, `blocked`, `failed:<reason>`.
- At `spec_done`: in `thorough` mode, review worktree tests & `handoff/spec.md` with the user; in `balanced` mode, proceed directly to `nohup ./mulatu/task.sh <id> build --speed balanced > /dev/null 2>&1 &`.

## 3. Merge & Finish
- When `approved`, run `./mulatu/finish.sh <id>` (one at a time).
  Exit codes: `0` merged, `1` not approved / dirty tree / test failure, `2` merge conflict, `3` post-merge test failure (`git reset --hard ORIG_HEAD`).
- On `blocked` or `failed:*`: read `mulatu/plan/logs/<id>.log` and `handoff/`, fix the task or tests, and rerun (at most 2 reruns before asking the user).
- When `mulatu/plan/tasks/` is empty: run `./mulatu/run_tests.sh`, inspect `git diff main..HEAD --stat`, and update `mulatu/plan/progress.md`.
