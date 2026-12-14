# Mulatu

**Many agents. One composition.**

Mulatu is a lightweight, tool-agnostic **Agent Skill** for reliable multi-agent coding—designed to keep smaller, cheaper, and local models predictable on real codebases without heavy wrapper scripts or cold CLI loops.

- **Orchestrator** (your primary IDE or chat agent) chooses the speed mode, slices work into self-contained tasks, runs review checkpoints, and merges verified branches.
- **Workers / Subagents** execute one bounded role at a time (`spec`, `impl`, `qa`) inside an isolated workspace or git worktree.

> Named in homage to **Mulatu Astatke**, pioneer of Ethio-jazz—coordinating distinct soloists into one coherent composition. *(Independent open-source project; not affiliated with or endorsed by the artist.)*

---

## Why Mulatu?

1. **Zero script overhead:** Pure `SKILL.md` + role prompts—no bash daemons, no cold CLI startup loops, works natively with any skill-aware agent (Antigravity, Claude Code, Codex, Cursor, OpenCode).
2. **Speed presets (`fast` | `balanced` | `thorough`):** Dial rigor down to a quick reproduce-fix-verify loop for bugfixes, or up to full TDD + spec checkpoint + QA review for critical features.
3. **Self-contained task scoping:** Inline small scoped files and exact test commands so weaker models don't waste turns rediscovering the codebase.
4. **Role separation & anti-cheating:** `spec` writes failing tests, `impl` writes code without deleting assertions or using `.skip`/`.only`, and `qa` reviews the diff (`APPROVED` / `REJECTED`).
5. **Worktree isolation & secret safety:** Workers run in isolated branches/worktrees, `.env*` secrets are never staged, and tests are verified before and after merging.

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
*(Or copy `SKILL.md` and `roles/` anywhere your agent discovers skills.)*

---

## Usage

Ask your coding agent:
- **Bugfix (`fast`):** *"Use the `mulatu` skill in `fast` mode to fix the pagination off-by-one bug."*
- **Feature (`balanced`):** *"Use `mulatu` to implement user API keys."*
- **High-risk (`thorough`):** *"Use `mulatu` in `thorough` mode to refactor the billing ledger."*

---

## Repository Structure

```
mulatu/
├── SKILL.md       # Main Agent Skill (workflow, speed presets, guardrails)
├── README.md      # Overview and installation
├── LICENSE        # MIT License
└── roles/
    ├── spec.md    # Spec & Test Author prompt template
    ├── impl.md    # Implementer prompt template
    └── qa.md      # QA Reviewer prompt template
```

## License

MIT — see [LICENSE](LICENSE).
