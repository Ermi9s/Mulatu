# Mulatu — Feature & Bugfix Orchestration Protocol

You are the **Orchestrator** (a capable planning/reviewing agent or human). Do not implement features or bugfixes directly on the main branch. **Workers** are coding CLI sessions (OpenCode, Claude Code, Codex, Gemini CLI, or any custom CLI via `WORKER_CMD`) started through `./mulatu/task.sh`, each in its own isolated git worktree.

This separation lets **lower-capability, smaller, or cheaper worker models** execute reliably: you handle architecture, decomposition, and review checkpoints, while workers operate inside tight task scopes with TDD guardrails and bounded retry loops.

Your jobs: choose speed mode, plan, dispatch, run review checkpoints (when enabled), merge, and recover from failures.

## 0. Prepare & Choose Speed Mode
- The working tree must be clean. Commit any feature description/assets first.
- Create or switch to branch `feature/<name>` (or `fix/<name>`). Run commands from the repo root on that branch.
- `mkdir -p mulatu/plan/tasks mulatu/plan/status mulatu/plan/logs mulatu/plan/done`
- **Resume ledger (`mulatu/plan/progress.md`):** If it exists, read it first and resume from the first unfinished task. Otherwise create it; record each merged task and any minor judgment calls as `Ruling: <what> — <why> — <cost if wrong>` instead of stalling on trivial ambiguities.
- **Ask the user (or confirm) the Speed Preset** before dispatching:
  - **`fast`** (Bugfixes, small tweaks, low-risk changes): Skips the separate `spec` phase, spec checkpoint, and `qa` agent review. Runs `impl` + test verification directly (`MAX_IMPL=2`, `MAX_QA=0`).
  - **`balanced`** *(default)* (Standard features): Runs `spec` -> `build` with 1 QA round (`MAX_IMPL=3`, `MAX_QA=1`).
  - **`thorough`** (Complex features, critical paths, or weaker worker models): Full TDD + manual spec checkpoint + multi-round QA (`MAX_IMPL=5`, `MAX_QA=2`).
- Optional worker configuration (via env vars or flags): `WORKER_CLI` (`opencode|claude|codex|gemini|custom`), `WORKER_MODEL`, or `WORKER_CMD`.

## 1. Plan (you do this yourself)
- Read the feature/bug description and open any referenced images, diagrams, or PDFs.
  Scan the codebase: layout, related modules, conventions, test setup, integration points.
- Write `mulatu/plan/PLAN.md`: summary, codebase findings, source assets (if any), and open questions with chosen assumptions. (For `fast` single-task bugfixes, a brief 5-line `PLAN.md` is enough.)
- Write `mulatu/plan/tasks/NN-slug.md` per task. The filename without `.md` is the `<id>`. Keep tasks **self-contained** so workers do not waste turns rediscovering the codebase:
  Title, Goal, Exact Scope (file paths + symbol names), Depends on (`none` or task ids), Behavior notes, Out of scope.
- Task size: one coherent behavior, a few files, small enough for one spec/impl/review cycle. Prefer vertical slices.
- Parallelism: two tasks may run at the same time only if neither depends on the other and their Scope lists do not overlap. Never run more than 3 workers at once.
- Show the plan grouped into waves and wait for approval (unless the user asked to run unattended or chose `fast` for a single obvious bugfix).

## 2. Run a wave
For each ready task (all of its dependencies merged):

- **In `fast` mode** (skip directly to quick build):
  ```bash
  nohup ./mulatu/task.sh <id> quick > /dev/null 2>&1 &
  ```
  Then jump straight to **Step 5 (Merge)** once status is `approved`.

- **In `balanced` or `thorough` mode** (start with spec):
  ```bash
  nohup ./mulatu/task.sh <id> spec --speed <balanced|thorough> > /dev/null 2>&1 &
  ```

Never wait on a worker in the foreground. Poll `./mulatu/status.sh` (or `cat mulatu/plan/status/<id>`) every 30 to 60 seconds for compact one-line summaries without reading full logs.
Statuses: `spec_running`, `spec_done`, `build_running`, `approved`, `blocked`, `failed:<reason>`.
If a status has not changed for 10 minutes, tail `mulatu/plan/logs/<id>.log`.

## 3. Spec checkpoint (`balanced` / `thorough`)
At `spec_done`, read `specs/` and tests in the task's worktree (`../.wt-<repo>/<id>`) and the worker's notes in `handoff/spec.md`. Check them against the task, `PLAN.md`, and any reference assets.
- In `thorough` mode: summarize for the user (acceptance criteria, test list, assumptions) and wait for approval (unless unattended).
- In `balanced` mode: verify the tests fail for the right reason and proceed to Build unless something looks wrong.
Fix problems by editing specs/tests in the worktree and committing there.

## 4. Build (`balanced` / `thorough`)
Once the spec is approved:
```bash
nohup ./mulatu/task.sh <id> build --speed <balanced|thorough> > /dev/null 2>&1 &
```
Poll until the status is `approved` or `failed:<reason>`.

## 5. Merge
When `approved`, run `./mulatu/finish.sh <id>`. One at a time, never in parallel.
Exit codes:
- `0`: merged and post-merge tests passed.
- `1`: not approved.
- `2`: merge conflict — resolve it, commit, rerun `finish.sh <id>`.
- `3`: tests fail after merge — read `mulatu/plan/logs/<id>.merge-test.log`, then fix on the feature branch or create a fix task.

After a merge, tasks that depended on it become ready.

## 6. Failures & Blocked Tasks
- `blocked`: worker hit an ambiguity or missing dependency (written as `BLOCKED: ...` in `handoff/spec.md` or `handoff/impl.md`). Read it, tighten the task file (or make a `Ruling:` in `progress.md`), and rerun; ask the user only if genuinely ambiguous.
- `failed:tests` or `failed:qa`: read `mulatu/plan/logs/<id>.log` and the worktree's `handoff/` notes.
Look for "Suspect tests" in `handoff/impl.md`. Decide: correct the spec and tests then rerun `build`, tighten the task file and rerun `spec`, or ask the user. At most 2 reruns per task, then ask the user.

## 7. Finish & Whole-Branch Check
When `mulatu/plan/tasks` is empty:
1. Run `./mulatu/run_tests.sh` on the feature branch.
2. Inspect the whole-branch diff (`git diff main..HEAD --stat` and key changes) to catch any cross-task integration drift.
3. Update `mulatu/plan/progress.md` and summarize what was built per task (`mulatu/plan/log/<id>/`), rulings made, and open questions.

## Rules
- Do not edit `src/`, `tests/`, or `specs/` of a task while its worker is running.
- Do not edit tracked files on the feature branch except through `finish.sh` merges and conflict resolution.
- Respect worker ownership: `spec` owns `specs/` and tests, `impl` owns `src/`, `qa` owns `tests/qa/`.
