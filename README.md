# Mulatu

[![CI](https://github.com/Ermi9s/Mulatu/actions/workflows/ci.yml/badge.svg)](https://github.com/Ermi9s/Mulatu/actions/workflows/ci.yml)

**Many agents. One composition.**

Mulatu is a lightweight, tool-agnostic **reliability harness** for coding agents—designed to keep smaller, cheaper, and local models safe and predictable on real codebases.

- **Orchestrator** (an IDE agent, chat agent, or human) plans the work into small vertical slices, runs checkpoints, and merges approved branches.
- **Workers** (OpenCode, Claude Code, Codex, Gemini CLI, or any custom CLI via `WORKER_CMD`) execute one scoped task at a time inside an isolated git worktree, bounded by role ownership, TDD guardrails, and automated test loops.

> Named in homage to **Mulatu Astatke**, pioneer of Ethio-jazz—coordinating distinct soloists (`spec`, `impl`, `qa`) into one coherent merge. *(Independent open-source project; not affiliated with or endorsed by the artist.)*

---

## Why Mulatu?

1. **Tiny, explicit scopes:** Each worker sees only its task file (`.ctx/task.md`), the shared plan (`.ctx/PLAN.md`), and prior task notes (`.ctx/log/`).
2. **Role guardrails & anti-cheating checks:**
   - `spec` writes acceptance criteria and failing tests (`TEST_PATHS`) — fails if it touches `IMPL_PATHS` (`src/`) or if tests already pass (`REQUIRE_RED_SPEC=1`).
   - `impl` writes code until tests pass — rejects diffs that modify checksummed tests or add `.only`/`.skip`/`xfail`. *(Guardrails, not an OS sandbox.)*
   - `qa` reviews `git diff` against the spec (`APPROVED` / `REJECTED`) — rejects diffs outside `handoff/` and `tests/qa/`.
3. **Bounded retries + model escalation:** Workers retry with a truncated failure tail (`handoff/test-summary.txt`). Set `ESCALATE_MODEL` to try one final pass with a stronger model if `MAX_IMPL` is exhausted.
4. **Git worktree isolation:** Every task runs in `../.wt-<repo>/<id>` on `task/<id>`. Independent tasks run in parallel without stepping on each other until `./mulatu/finish.sh <id>` merges and re-runs tests.

---

## Speed Presets (`--speed` / `SPEED`)

| Preset | Best For | Spec & QA | `MAX_IMPL` | `MAX_QA` | Command |
| :--- | :--- | :--- | :---: | :---: | :--- |
| **`fast`** | Bugfixes, small edits | Skipped (tests only) | 2 | 0 | `./mulatu/task.sh <id> quick` |
| **`balanced`** *(default)* | Standard features | `spec` -> quick check -> `qa` | 3 | 2 | `./mulatu/task.sh <id> spec` -> `build` |
| **`thorough`** | Complex / critical work | `spec` -> manual approval -> `qa` | 5 | 2 | `./mulatu/task.sh <id> spec --speed thorough` |

---

## Quick Start

### 1. Install in your project
```bash
cd /path/to/your-project
git clone <this-repo-url> mulatu
./mulatu/setup.sh
./mulatu/setup_ide.sh   # optional: --agent-file CLAUDE.md | .cursorrules
```
`setup_ide.sh` creates `mulatu/plan/`, excludes runtime state (`.ctx/`, `handoff/`, `mulatu/plan/`) via `.git/info/exclude`, and appends orchestration instructions to `AGENTS.md`. (`worktree_setup.sh` also excludes `.env` and `.env.*`.)

### 2. Run via an AI IDE / Chat Agent
Tell your agent (Cursor, Antigravity, Claude Code, Windsurf, etc.):
> *"Read `mulatu/ORCHESTRATION.md` and build the feature described in `features/billing.md`."*

The agent will plan tasks in `mulatu/plan/tasks/`, dispatch workers in the background, poll `./mulatu/status.sh`, and merge approved tasks with `./mulatu/finish.sh <id>`.

### 3. Or run manually from the terminal
```bash
git checkout -b fix/login-redirect
# Create mulatu/plan/tasks/01-fix-redirect.md, then:
./mulatu/task.sh 01-fix-redirect quick      # fast mode
# Or balanced/thorough:
./mulatu/task.sh 01-fix-redirect spec && ./mulatu/task.sh 01-fix-redirect build

cat mulatu/plan/status/01-fix-redirect      # approved
./mulatu/finish.sh 01-fix-redirect          # merge + re-run tests + cleanup
```

---

## Mixing Workers, Models & Parallel Execution

`task.sh` auto-detects `opencode`, `claude`, `codex`, or `gemini` on `PATH`, or you can choose a worker and model **per task**—including running multiple instances and different CLIs in parallel:

```bash
# Run independent tasks in parallel with different CLIs and models
./mulatu/task.sh 01-auth-api build --worker gemini --model gemini-2.5-flash &
./mulatu/task.sh 02-ui-form  build --worker opencode --model ollama/qwen2.5-coder:14b &
./mulatu/task.sh 03-billing  quick --worker claude --model claude-haiku-4-5 &

# Or run multiple parallel instances of the same CLI
./mulatu/task.sh 04-export   quick --worker gemini &
./mulatu/task.sh 05-import   quick --worker gemini &

# Or use any custom CLI / local wrapper (reads $PROMPT or $PROMPT_FILE from cwd=worktree)
WORKER_CMD='my-local-agent --prompt-file "$PROMPT_FILE"' ./mulatu/task.sh 06-fix quick
```

You can also mix models **within a single task** by setting `SPEC_MODEL`, `QA_MODEL`, and `ESCALATE_MODEL`, or by passing different `--worker` flags to `spec` and `build`.

- **Parallelism rules** (see [ORCHESTRATION.md](ORCHESTRATION.md)): parallel tasks must have no dependencies on each other and non-overlapping file scopes. Run at most **3 workers at once**, and merge completed tasks **one at a time** with `./mulatu/finish.sh <id>`.
- **Security:** Built-in adapters run non-interactively with auto-approval flags (`opencode run --auto`, `claude --dangerously-skip-permissions`, `gemini --yolo`). Only run Mulatu on repositories and tasks you trust.

---

<details>
<summary><strong>Architecture Flow</strong></summary>

```
  [Orchestrator: IDE Agent / Human]
         │
         ├── 1. Plan & choose speed (fast | balanced | thorough)
         ▼
  ┌── SPEED=fast ────────────────────────────────────────────────┐
  │  task.sh <id> quick  ──► impl (loop) ──► run_tests.sh ──┐    │
  └─────────────────────────────────────────────────────────┼────┘
                                                            │
  ┌── SPEED=balanced / thorough ────────────────────────────┼────┐
  │  task.sh <id> spec ──► [Checkpoint] ──► task.sh build   │    │
  │                          ┌────────────────▼──────────┐  │    │
  │                          │ impl ──► run_tests.sh     │  │    │
  │                          │   ▲          │ pass       │  │    │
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

</details>

<details>
<summary><strong>Configuration Reference</strong></summary>

| Variable / Flag | Default | Description |
| :--- | :--- | :--- |
| `SPEED` / `--speed` | `balanced` | `fast`, `balanced`, or `thorough` preset |
| `MAX_IMPL` | `2` / `3` / `5` (by speed) | Max implementation attempts per QA round |
| `MAX_QA` | `0` / `1` / `2` (by speed) | Max QA review rounds (`0` skips QA agent) |
| `IMPL_PATHS` | `src/` | Space-separated implementation path prefixes blocked during `spec` |
| `TEST_PATHS` | `tests/ specs/` | Space-separated test/spec directories checksummed after `spec` |
| `WORKER_CLI` / `--worker` | auto-detect | `opencode`, `claude`, `codex`, `gemini`, or `custom` |
| `WORKER_MODEL` / `--model` | CLI default | Model identifier passed to the worker CLI |
| `SPEC_MODEL` | `WORKER_MODEL` | Optional model override for `spec` |
| `QA_MODEL` | `WORKER_MODEL` | Optional model override for `qa` |
| `ESCALATE_MODEL` | unset | Stronger model for 1 final `impl` attempt if `MAX_IMPL` is exhausted |
| `WORKER_BIN` | resolved via `PATH` | Explicit path to the worker executable |
| `WORKER_CMD` | unset | Custom shell command (sets `WORKER_CLI=custom`; receives `$PROMPT` & `$PROMPT_FILE`) |
| `WORKER_TIMEOUT` | `600` | Per-worker timeout in seconds (`0` disables) |
| `REQUIRE_RED_SPEC` | `1` | Require `run_tests.sh` to fail after `spec` (`0` disables) |
| `TEST_OUTPUT_LINES` | `80` | Lines of test output written to `handoff/test-summary.txt` |
| `TEST_CMD` | auto-detect | Custom test command if no root `./run_tests.sh` exists (`run_tests.sh` auto-detects `npm test`, `pytest`, `go test`, `cargo test`, `make test`) |
| `FEATURE_BRANCH` | current git branch | Base branch for worktrees and `git diff` |

</details>

<details>
<summary><strong>Repository Structure</strong></summary>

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

</details>

<details>
<summary><strong>Benchmark (<code>opencode/nemotron-3.5-lightning-free</code>)</strong></summary>

5 small, self-contained tasks across Python, Go, and Node.js graded against **held-out tests** (`./benchmark/run_benchmark.sh`), comparing bare `opencode run --auto` against Mulatu (`balanced` mode):

| Task | Bare (Held-out) | Bare Time | Mulatu (Held-out) | Mulatu Time | Mulatu Outcome |
| :--- | :---: | :---: | :---: | :---: | :--- |
| `01-py-paginate` | PASS | 45s | PASS | 94s | `approved` & merged |
| `02-py-ratelimit` | PASS | 35s | PASS | 81s | `approved` & merged |
| `03-go-envparse` | PASS | 154s | FAIL | 162s | Blocked (`failed:role-violation:spec`) |
| `04-go-backoff` | PASS | 75s | PASS | 156s | `approved` & merged (1 impl attempt) |
| `05-js-safepath` | FAIL | 77s | FAIL | 485s | Blocked (`failed:role-violation:impl`, 3 attempts) |

- **Guardrails catch boundary violations:** On `03-go-envparse` and `05-js-safepath`, the small model crossed role boundaries and Mulatu blocked the merge rather than landing unreviewed changes.
- **Overhead on trivial 1-file bugs:** `balanced` mode runs 3 phases (`spec`, `impl`, `qa`), making it ~2x slower on small single-file tasks—use **`fast` (`quick`) mode** for quick bugfixes.

</details>

---

## Testing Mulatu

```bash
./tests/test_orchestrator.sh          # from inside mulatu/ (uses mock worker, no API keys)
./mulatu/tests/test_orchestrator.sh   # from a host project
```

## License

MIT — see [LICENSE](LICENSE).
