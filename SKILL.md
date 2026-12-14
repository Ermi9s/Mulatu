---
name: mulatu
description: Orchestrate coding tasks reliably using speed presets (fast, balanced, thorough), role separation (spec, impl, qa), git worktree isolation, and lower-capability subagents or worker models. Use when building features or fixing bugs where you want predictable, test-verified results without bloating context or letting workers cut corners.
---

# Mulatu — Agent Reliability Skill

**Many agents. One composition.**

Mulatu turns you (the Orchestrator) into a conductor for smaller, cheaper, or specialized subagents/workers—without heavy wrapper scripts or cold CLI loops.

## 1. Pick a Speed Preset First
Ask or confirm the speed mode based on risk and task size:

| Preset | Best For | Flow |
| :--- | :--- | :--- |
| **`fast`** | Bugfixes, small tweaks, low-risk edits | Reproduce bug -> fix in scoped files -> run tests -> merge |
| **`balanced`** *(default)* | Standard features & enhancements | Write failing tests (`spec`) -> implement (`impl`) -> diff review (`qa`) -> merge |
| **`thorough`** | Critical paths, complex features, weak worker models | `spec` -> user checkpoint -> `impl` -> `qa` -> whole-branch test & review |

## 2. Isolate Work (Git Worktrees + Secret Safety)
- **Never** implement features or bugfixes directly on `main` when delegating to workers.
- Use your environment's isolated workspace/branch mode (e.g., subagent `branch` workspace or `git worktree add ../wt-<id> -b task/<id>`).
- **Never stage or commit `.env*` secrets** (excluding `.env.example` / `.env.sample` / `.env.template`). Check `git status` / `git diff --cached --name-only` before every commit.

## 3. Keep Tasks Self-Contained (Don't Make Workers Explore)
Before delegating a task to a subagent or weaker model, give it **everything it needs in the prompt**:
- **Goal:** 1–2 sentences on what to achieve.
- **Exact Scope:** exact file paths and symbol names (and inline small files directly if `<150` lines).
- **Test Command:** the exact command to verify the change.
- **Out of Scope:** what *not* to touch.

Run independent tasks (non-overlapping `Scope` and no dependencies) in parallel (max 3 at once), and merge one at a time.

## 4. Role Separation & Guardrails
When delegating (`balanced` / `thorough`), use the role prompts in `roles/`:
1. **`spec`** (`roles/spec.md`): Writes acceptance criteria and failing tests first. Must not modify implementation files (`src/`, `apps/`, `pkg/`, etc.). Verify the new tests fail for the right reason before `impl` starts.
2. **`impl`** (`roles/impl.md`): Writes the minimum clean code to pass all tests. Must not delete assertions or add `.skip` / `.only` / `xfail`. (Adding a helpful test case or fixing a syntax error in a test is fine if no assertions are weakened.)
3. **`qa`** (`roles/qa.md`): Reviews `git diff` against the task and `spec`. Outputs `APPROVED` or `REJECTED` with numbered, actionable feedback. On round 2+, review only the fix diff against prior findings.

**Escalation & `BLOCKED`:**
- If a worker hits an ambiguity or missing dependency, it should stop immediately with `BLOCKED: <reason>` rather than guessing.
- If a cheaper/smaller worker fails twice on `impl`, escalate once to a stronger model or handle the tricky part directly.

## 5. Verify Before Merging
1. Run the full relevant test suite on the task branch/worktree before merging.
2. Merge cleanly (one task at a time), then re-run tests on the target branch.
3. Clean up temporary worktrees/branches (`git worktree remove`, `git branch -d`) and, for multi-task features, inspect `git diff main..HEAD --stat` before finishing.
