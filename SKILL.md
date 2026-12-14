---
name: mulatu
description: Coordinate coding agents safely in isolated git worktrees with role guardrails, TDD checks, and speed presets (fast, balanced, thorough). Use when planning or delegating features or bugfixes to smaller, cheaper, or local coding CLIs.
---

# Mulatu — Agent Reliability Skill

**Many agents. One composition.** You (the Orchestrator) plan, slice, and review; worker CLIs (`opencode`, `codex`, `claude`, `gemini`, or custom) execute bounded tasks in isolated git worktrees.

## Workflow
1. **Pick Speed Mode** with the user:
   - `fast` (`./mulatu/task.sh <id> quick`): Bugfixes & small edits (skips `spec` & `qa`, runs `impl` + tests).
   - `balanced` *(default)*: Standard features (`spec` -> `build` with `MAX_IMPL=3`, `MAX_QA=2`).
   - `thorough`: Complex/critical work (`spec` -> manual checkpoint -> `build` with `MAX_IMPL=5`, `MAX_QA=2`).
2. **Write self-contained tasks** in `mulatu/plan/tasks/<id>.md` (Title, Goal, Exact `Scope:` file paths, `Depends on:`). Keeping `Scope:` exact lets `task.sh` inline small files directly into the worker prompt so workers don't waste turns exploring.
3. **Dispatch in background**:
   - `fast`: `nohup ./mulatu/task.sh <id> quick > /dev/null 2>&1 &`
   - `balanced`/`thorough`: `nohup ./mulatu/task.sh <id> spec --speed <mode> > /dev/null 2>&1 &` -> check `mulatu/plan/status/<id>` -> `./mulatu/task.sh <id> build --speed <mode>`
4. **Merge cleanly**: When `mulatu/plan/status/<id>` is `approved`, run `./mulatu/finish.sh <id>` (one at a time).
5. **Check whole branch**: When `mulatu/plan/tasks/` is empty, run `./mulatu/run_tests.sh` and inspect `git diff main..HEAD --stat`.

See `ORCHESTRATION.md` for full details (checkpoints, `blocked` handling, `progress.md` ledger, and model overrides).
