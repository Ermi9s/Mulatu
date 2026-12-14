# Mulatu

[![CI](https://github.com/Ermi9s/Mulatu/actions/workflows/ci.yml/badge.svg)](https://github.com/Ermi9s/Mulatu/actions/workflows/ci.yml)

**Many agents. One composition.**

Mulatu is a lightweight, tool-agnostic **reliability harness** for coding agents—designed to keep lower-capability, smaller, and local models safe and predictable on real codebases.

Instead of asking a small or budget model to build an entire feature in one shot—where it is likely to lose context, hallucinate architecture, or break unrelated files—Mulatu separates **planning & review** from **execution**:

- **The Orchestrator** (any capable IDE agent, chat agent, or human) scans the codebase, breaks work into small vertical slices, runs checkpoints, and merges approved branches.
- **The Workers** (any coding CLI—OpenCode, Claude Code, Codex, Gemini CLI, or a custom local/Ollama wrapper) execute one scoped task at a time inside an isolated git worktree, bounded by strict role ownership, TDD guardrails, and automated test loops.

---

## Why Mulatu?

Mulatu is named in homage to **Mulatu Astatke**, the Ethiopian musician widely recognized as the pioneer of Ethio-jazz. Just as Ethio-jazz weaves distinct instruments and soloists into a single coherent composition, Mulatu coordinates specialized coding agents—each playing a bounded role (`spec`, `impl`, `qa`) in its own isolated worktree—into one reliable merge.

> *Note: Mulatu is an independent open-source software project inspired by Mulatu Astatke's creative legacy. It is not affiliated with, endorsed by, or sponsored by the artist.*

---

## Why Use This for Lower-Capability Models?

Lower-capability models (fast/cheap API tiers, quantized local models, or smaller open-weights models) struggle with open-ended, multi-file ambiguity, **but perform remarkably well when constrained**:

1. **Tiny, explicit scopes**: Each worker sees only one task file (`.ctx/task.md`), the shared plan (`.ctx/PLAN.md`), and notes from prior tasks (`.ctx/log/`).
2. **Role guardrails & anti-cheating checks**:
   - `spec` writes acceptance criteria and failing tests (`TEST_PATHS`) — `task.sh` **fails the run** if `spec` touches `IMPL_PATHS` (default `src/`) or if its tests already pass before implementation (`REQUIRE_RED_SPEC=1`).
   - `impl` writes implementation code until the test suite passes — `task.sh` snapshots test checksums after `spec` and **rejects** any `impl` diff that modifies checksummed tests or adds `.only`/`.skip`/`xfail`. *(Note: these are guardrails, not an OS sandbox—newly created helper/config files like `conftest.py` are not pre-checksummed.)*
   - `qa` adversarially reviews `git diff` against the spec (`APPROVED` / `REJECTED`) — `task.sh` **rejects** any `qa` diff outside `handoff/` and `tests/qa/`.
3. **Bounded self-healing + optional escalation**: If tests fail, the worker retries with a truncated failure tail (`handoff/test-summary.txt`, keeping context small). If `MAX_IMPL` is exhausted, set `ESCALATE_MODEL` to try one final pass with a stronger model before failing.
4. **Git worktree isolation**: Every task runs in `../.wt-<repo>/<task-id>` on its own `task/<task-id>` branch. Parallel tasks never stomp on each other, and your main/feature branch stays clean until `./mulatu/finish.sh` merges and re-runs tests.

---

## Speed Adjustment (`--speed` / `SPEED`)

Full TDD + Spec Checkpoint + multi-round QA is great for complex features, **but overkill for a 5-line bugfix**. Use the `SPEED` parameter (or `--speed` flag) to trade rigor for turnaround time:

| Preset | Best For | Spec Phase | Spec Checkpoint | `MAX_IMPL` | `MAX_QA` | Command |
| :--- | :--- | :--- | :--- | :---: | :---: | :--- |
| **`fast`** | Bugfixes, small tweaks, low-risk edits | Skipped | Skipped | 2 | 0 (tests only) | `./mulatu/task.sh <id> quick` |
| **`balanced`** *(default)* | Standard features & enhancements | Yes | Quick check | 3 | 1 | `./mulatu/task.sh <id> spec` -> `build` |
| **`thorough`** | Complex features, critical paths, very weak models | Yes | Manual approval | 5 | 2 | `./mulatu/task.sh <id> spec --speed thorough` |

You can also override individual limits at any time:
```bash
MAX_IMPL=4 MAX_QA=1 ./mulatu/task.sh 01-fix-auth build
```

---

## Architecture & Flow

```
  [Orchestrator: IDE Agent / Human]
         │
         ├── 1. Plan & choose speed (fast | balanced | thorough)
         │
         ▼
  ┌── SPEED=fast ────────────────────────────────────────────────┐
  │  task.sh <id> quick  ──► impl (loop) ──► run_tests.sh ──┐    │
  └─────────────────────────────────────────────────────────┼────┘
                                                            │
  ┌── SPEED=balanced / thorough ────────────────────────────┼────┐
  │  task.sh <id> spec ──► [Checkpoint] ──► task.sh build   │    │
  │                                           │             │    │
  │                          ┌────────────────▼──────────┐  │    │
  │                          │ impl ──► run_tests.sh     │  │    │
  │                          │   ▲          │ pass       │  │    │
  │                          │   │          ▼            │  │    │
  │                          │   └── reject ◄── qa       │  │    │
  │                          └────────────────┬──────────┘  │    │
  └───────────────────────────────────────────┼─────────────┘    │
                                              ▼                  │
                                     status: approved ◄──────────┘
                                              │
                                              ▼
                               ./mulatu/finish.sh <id>
                       (merge to branch + re-run tests + cleanup worktree)
```

---

## Quick Start

### 1. Add to your project
Clone or copy this repository into an `mulatu/` folder at the root of your git project:

```bash
cd /path/to/your-project
git clone <this-repo-url> mulatu
./mulatu/setup.sh
./mulatu/setup_ide.sh
```

`setup_ide.sh` does three things:
1. Creates `mulatu/plan/{tasks,status,logs,done,log}/`.
2. Adds `.ctx/`, `handoff/`, and `mulatu/plan/` to `.git/info/exclude` so runtime state never pollutes commits. (`worktree_setup.sh` also adds `.env` and `.env.*`—excluding `.env.example`/`.sample`/`.template`—to `info/exclude`, which linked worktrees share with the main repo, protecting both from accidental secret commits.)
3. Appends orchestration instructions to `AGENTS.md` (or pass `--agent-file CLAUDE.md` / `--agent-file .cursorrules`).

### 2. Configure your test runner (optional)
`mulatu/run_tests.sh` automatically detects `package.json` (`npm test`), `pyproject.toml`/`pytest.ini` (`pytest`), `go.mod` (`go test`), `Cargo.toml` (`cargo test`), and `Makefile` (`make test`).

If your project uses a custom test command, either:
- Add an executable `./run_tests.sh` at your repository root, **or**
- Set `TEST_CMD="your test command"` when running `task.sh` / `finish.sh`.

### 3. Choose your Worker CLI (tool-agnostic)
By default, `task.sh` auto-detects `opencode`, `claude`, `codex`, or `gemini` on your `PATH`. You can explicitly select any worker or model—including cheap/local models:

```bash
# Use OpenCode with a specific smaller/local model
WORKER_CLI=opencode WORKER_MODEL=ollama/qwen2.5-coder:14b ./mulatu/task.sh 01-fix quick

# Use Claude Code, Codex, or Gemini CLI
./mulatu/task.sh 01-fix build --worker claude --model claude-haiku-4-5
./mulatu/task.sh 01-fix build --worker codex
./mulatu/task.sh 01-fix build --worker gemini

# Use ANY custom CLI or script (reads $PROMPT or $PROMPT_FILE from cwd=worktree)
WORKER_CMD='my-local-agent --prompt-file "$PROMPT_FILE"' ./mulatu/task.sh 01-fix quick
```

> **Security warning:** Built-in worker adapters run non-interactively with auto-approval flags (`opencode run --auto`, `claude --dangerously-skip-permissions`, `gemini --yolo`). Only run Mulatu on repositories and tasks you trust.

---

## Usage Walkthrough

### Option A: Using an AI IDE / Chat Agent as Orchestrator
Simply tell your agent (in Cursor, Antigravity, Claude Code, Windsurf, etc.):
> *"Read `mulatu/ORCHESTRATION.md` and fix the bug in `src/auth.py` using `fast` mode."*  
or  
> *"Read `mulatu/ORCHESTRATION.md` and build the feature described in `features/billing.md`."*

The agent will:
1. Ask/confirm your speed preset (`fast`, `balanced`, or `thorough`).
2. Write `mulatu/plan/PLAN.md` and task files in `mulatu/plan/tasks/NN-slug.md`.
3. Dispatch workers in the background via `./mulatu/task.sh`.
4. Poll `mulatu/plan/status/<id>` and handle checkpoints.
5. Merge completed tasks one by one with `./mulatu/finish.sh <id>`.

### Option B: Running Manually from the Terminal

1. **Create a branch and a task file**:
   ```bash
   git checkout -b fix/login-redirect
   cat > mulatu/plan/tasks/01-fix-redirect.md <<'EOF'
   # Task: Fix login redirect on expired session
   ## Goal
   Redirect users to /login when /api/me returns 401 instead of throwing an unhandled error.
   ## Scope
   - src/auth/session.ts
   - tests/auth/session.test.ts
   ## Depends on
   none
   EOF
   ```

2. **Run in `fast` mode (for a bugfix)**:
   ```bash
   ./mulatu/task.sh 01-fix-redirect quick
   ```
   *Or* run in `balanced` / `thorough` mode (for a feature):
   ```bash
   ./mulatu/task.sh 01-fix-redirect spec --speed thorough
   # Inspect worktree specs & handoff/spec.md, then build:
   ./mulatu/task.sh 01-fix-redirect build --speed thorough
   ```

3. **Merge when approved**:
   ```bash
   cat mulatu/plan/status/01-fix-redirect   # should print: approved
   ./mulatu/finish.sh 01-fix-redirect
   ```

---

## Configuration Reference

| Variable / Flag | Default | Description |
| :--- | :--- | :--- |
| `SPEED` / `--speed` | `balanced` | `fast`, `balanced`, or `thorough` preset |
| `MAX_IMPL` | `2` / `3` / `5` (by speed) | Max implementation attempts per QA round |
| `MAX_QA` | `0` / `1` / `2` (by speed) | Max QA review rounds (`0` skips QA agent) |
| `IMPL_PATHS` | `src/` | Space-separated implementation path prefixes blocked during `spec` (e.g. `IMPL_PATHS="apps/ config/"` for Django, `IMPL_PATHS="cmd/ pkg/ internal/"` for Go) |
| `TEST_PATHS` | `tests/ specs/` | Space-separated test/spec directories checksummed after `spec` (e.g. `TEST_PATHS="apps/ tests/"` for Django) |
| `WORKER_CLI` / `--worker` | auto-detect | `opencode`, `claude`, `codex`, `gemini`, or `custom` |
| `WORKER_MODEL` / `--model` | CLI default | Model identifier passed to the worker CLI |
| `SPEC_MODEL` | `WORKER_MODEL` | Optional model override for the `spec` phase |
| `QA_MODEL` | `WORKER_MODEL` | Optional stronger model override for the `qa` diff review |
| `ESCALATE_MODEL` | unset | Stronger model used for 1 final `impl` attempt if `MAX_IMPL` is exhausted |
| `WORKER_BIN` | resolved via `PATH` | Explicit path to the worker executable |
| `WORKER_CMD` | unset | Custom shell command (sets `WORKER_CLI=custom`; receives `$PROMPT` & `$PROMPT_FILE`) |
| `WORKER_TIMEOUT` | `600` | Per-worker timeout in seconds (`0` disables) |
| `REQUIRE_RED_SPEC` | `1` | Require `run_tests.sh` to fail after `spec` (`0` disables) |
| `TEST_OUTPUT_LINES` | `80` | Lines of test output written to `handoff/test-summary.txt` |
| `TEST_CMD` | auto-detect | Custom test command if no root `./run_tests.sh` exists |
| `FEATURE_BRANCH` | current git branch | Base branch for worktrees and `git diff` |

---

## Repository Structure

```
mulatu/
├── ORCHESTRATION.md    # Protocol read by the Orchestrator agent
├── README.md           # This guide
├── LICENSE             # MIT License
├── setup.sh            # Verifies prerequisites and executable permissions
├── setup_ide.sh        # Initializes plan dirs, git excludes, and agent pointer
├── task.sh             # Runs spec / build / quick phases in isolated worktrees
├── status.sh           # Prints compact one-line-per-task summaries
├── finish.sh           # Merges approved task branch, runs tests, cleans up
├── run_tests.sh        # Project-agnostic test runner
├── worktree_setup.sh   # Symlinks node_modules/.venv and copies .env* into worktrees
├── roles/
│   ├── spec.md         # Specification & Test Author role prompt
│   ├── impl.md         # Implementer role prompt
│   └── qa.md           # Adversarial QA Reviewer role prompt
└── tests/
    └── test_orchestrator.sh  # End-to-end verification suite
```

---

## Benchmark (`opencode/nemotron-3.5-lightning-free`)

5 small, self-contained tasks across Python, Go, and Node.js graded against **held-out tests** (`./benchmark/run_benchmark.sh`), comparing bare `opencode run --auto` against Mulatu (`balanced` mode: `spec` -> `impl` -> `qa` -> `finish.sh`):

| Task | Bare (Held-out) | Bare Time | Mulatu (Held-out) | Mulatu Time | Mulatu Outcome |
| :--- | :---: | :---: | :---: | :---: | :--- |
| `01-py-paginate` | PASS | 45s | PASS | 94s | `approved` & merged |
| `02-py-ratelimit` | PASS | 35s | PASS | 81s | `approved` & merged |
| `03-go-envparse` | PASS | 154s | FAIL | 162s | Blocked (`failed:role-violation:spec`) |
| `04-go-backoff` | PASS | 75s | PASS | 156s | `approved` & merged (1 impl attempt) |
| `05-js-safepath` | FAIL | 77s | FAIL | 485s | Blocked (`failed:role-violation:impl`, 3 attempts) |

**What this shows honestly:**
- **Guardrails catch boundary violations:** On `03-go-envparse` and `05-js-safepath`, the small model crossed role boundaries (`spec` touched implementation, `impl` touched tests) and Mulatu blocked the merge rather than letting unreviewed changes land.
- **Overhead on trivial 1-file bugs:** `balanced` mode runs 3 separate agent phases (`spec`, `impl`, `qa`), making it ~2x slower on small single-file tasks—which is why **`fast` (`quick`) mode** exists for quick bugfixes.

---

## Testing Mulatu

Run the built-in end-to-end test suite (uses a temporary git repository and a mock worker CLI—no API keys or tokens required):

```bash
# From inside the mulatu repo:
./tests/test_orchestrator.sh

# Or from a host project where mulatu/ is embedded:
./mulatu/tests/test_orchestrator.sh
```

## License

MIT — see [LICENSE](LICENSE).
