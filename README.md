# Mulatu

**Many agents. One composition.**

Mulatu is a lightweight, tool-agnostic **Agent Skill** with one small check script (`scripts/check.sh`) and no wrapper CLI. It keeps smaller, faster, or local coding models predictable on real codebases without cold CLI startup loops.

- **Orchestrator** (your primary IDE or chat agent) picks the speed preset, scopes tasks, runs `scripts/check.sh` between phases, and merges verified branches.
- **Workers / Subagents** execute one bounded role at a time (`spec`, `impl`, `qa`) on an isolated branch or git worktree.

> Named in homage to **Mulatu Astatke**, pioneer of Ethio-jazz: coordinating distinct soloists into one coherent composition. *(Independent open-source project; not affiliated with or endorsed by the artist.)*

---

## Why Mulatu?

1. **One small check script, no wrapper CLI:** Pure `SKILL.md` + `roles/` + `scripts/check.sh` (zero-LLM bash checks). No bash daemons or cold CLI loops.
2. **Speed presets (`fast` | `balanced` | `thorough`):** Default to `fast` (single session + `check.sh verify`) for bugfixes and `<= 2`-file edits, or `balanced` / `thorough` for larger or higher-risk features.
3. **Self-contained task scoping:** Inline small scoped files (`< 150` lines) and exact test commands so weaker models do not waste turns rediscovering the codebase.
4. **Enforced guardrails via `scripts/check.sh`:**
   - Auto-sanitizes stray non-test edits during `spec` and stray edits during `qa` (preserving `impl` work).
   - Auto-restores deleted or weakened protected tests (`*_test.go`, `*.test.*`, `*.spec.*`, `test_*.py`, `tests/`, `specs/`) while allowing additive tests/assertions.
   - Blocks `.skip`, `.only`, `xfail`, `t.Skip`, and staged/modified `.env*` secret files (excluding `.env.example`, `.env.sample`, `.env.template`).

---

## Installation

### Global Skill (all projects)
```bash
git clone https://github.com/Ermi9s/Mulatu ~/.agents/skills/mulatu
```

### Per-Project Skill
```bash
git clone https://github.com/Ermi9s/Mulatu .agents/skills/mulatu
```
*(Ensure `scripts/check.sh`, `scripts/dispatch.sh`, and `scripts/run_tests.sh` are executable.)*

---

## Usage

Ask your coding agent:
- **Bugfix (`fast`):** *"Use the `mulatu` skill to fix the pagination off-by-one bug."*
- **Feature (`balanced`):** *"Use `mulatu` to implement user API keys."*
- **High-risk (`thorough`):** *"Use `mulatu` in `thorough` mode to refactor the billing ledger."*
- **Mix CLIs / models:** *"Use `mulatu` with `gemini` for spec, `opencode` for impl, and `claude` for qa."*

### Cross-CLI Routing (`scripts/dispatch.sh`)
By default, Mulatu delegates through your host's native subagents. To route roles or parallel tasks across `opencode`, `claude`, `codex`, `gemini`, or a custom command:

```bash
# Check which worker CLIs are installed
./scripts/dispatch.sh discover

# Run a role in a target branch/worktree using a specific CLI and model
./scripts/dispatch.sh --cli gemini --role spec --dir ../wt-auth --prompt "Write failing auth tests"
./scripts/dispatch.sh --cli opencode --model opencode/big-pickle --role impl --dir ../wt-auth --prompt "Implement auth"
./scripts/dispatch.sh --cli claude --role qa --dir ../wt-auth --prompt "Review git diff"

# Custom CLI command
WORKER_CMD='my-agent --prompt "$PROMPT"' ./scripts/dispatch.sh --cli custom --prompt "Fix bug"
```

---

## Testing Mulatu

```bash
./tests/test_check.sh
./tests/test_dispatch.sh
```

---

## Repository Structure

```
mulatu/
├── SKILL.md                # Main Agent Skill (presets, literal check.sh commands, retry cap)
├── README.md               # Overview, installation, and verification
├── LICENSE                 # MIT License
├── scripts/
│   ├── check.sh            # Zero-LLM enforcement & auto-sanitization
│   ├── dispatch.sh         # Optional cross-CLI router (opencode, claude, codex, gemini, custom)
│   └── run_tests.sh        # Project-agnostic test runner
├── roles/
│   ├── spec.md             # Spec & Test Author prompt template
│   ├── impl.md             # Implementer prompt template
│   └── qa.md               # QA Reviewer prompt template
└── tests/
    ├── test_check.sh       # End-to-end test suite for scripts/check.sh
    └── test_dispatch.sh    # Unit tests for scripts/dispatch.sh
```

## License

MIT. See [LICENSE](LICENSE).
