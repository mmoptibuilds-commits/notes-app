# Agent tooling

Open each agent at its worktree root. [AGENTS.md](../AGENTS.md) is the project rulebook.

## Roles and models

The execution policy is [DECISIONS.md D23](DECISIONS.md#d23-release-priority-scope-and-execution-policy-2026-12-01); it is authoritative for release priority, models, spending and delegation. Apply it with minimal orchestrator tokens and small, task-specific worker context. Do not use automatic paid fallback. Claude Code alone orchestrates execution, creates worktrees, assigns workers, integrates and requests reviews. The approved workers are GPT-6 Luna through the Codex harness (up to Max reasoning, with 1.5x speed when useful), Gemini 4 Hydrogen through Antigravity (`agy`), and Haiku 5.5 for fast tasks, investigations and reviews. No Sol, OpenCode, T3 Code, unnecessary Codex plugins, new spend or automatic paid fallback. Never assign two writers to the same paths. Integrate, verify and publish one release at a time.

## Parallel tasks

1. The orchestrator assigns one active owner per task and records the target branch, base SHA, write scope and acceptance checks in its issue or branch handover. Coordinate overlapping paths before either task starts. Track approved release scope in the [roadmap](ROADMAP.md) and task state in the [backlog](BACKLOG.md).
2. Run `git worktree list` and `git status --short --branch`. Create a task worktree with `git worktree add -b <branch> <path> <base-sha>`. Use a unique branch, directory and `NOTES_DATA_DIR` for each task. Keep real data, signing configuration and cloud sessions out of worktrees. Reserve shared emulators and the test Worker with the orchestrator before running tests that alter them.
3. Keep the task record current. Before switching owners, record the exact checkpoint and next action using the [handover template](HANDOVER.md). Preserve existing dirty worktrees. A committed and authorized pushed checkpoint lets another machine resume.
4. Ask a separate reviewer to inspect the diff and rerun the relevant checks in a detached worktree at the exact candidate SHA. Record their commands and results. Reverify a changed candidate before merging. Follow the owner approval and personal-installation safety rules in [AGENTS.md](../AGENTS.md); agents never install, update or launch the owner's personal Notes apps.

## Skills and harnesses

Each canonical skill is a small `.agents/skills/<name>/SKILL.md`. Generate and commit the byte-identical regular files under `.claude/skills/` with `python3 tool/sync_agent_skills.py generate`. CI runs `python3 tool/sync_agent_skills.py check`. Keep both directories limited to the six project skills. Resolve links in skill bodies from the skill directory.

| Harness | Project rules | Skill discovery |
|---|---|---|
| Codex (GPT-6 Luna workers) | `AGENTS.md` | `.agents/skills/`. Inspect the skill picker or call `skills/list` with the worktree as its cwd. [Rules](https://learn.chatgpt.com/docs/agent-configuration/agents-md) · [Skills](https://learn.chatgpt.com/docs/build-skills) |
| Claude Code (orchestrator, Haiku 5.5 workers) | `CLAUDE.md` imports `AGENTS.md` | `.claude/skills/`. Inspect `/skills` and use `/context all` for memory files. [Rules](https://code.claude.com/docs/en/memory) · [Skills](https://code.claude.com/docs/en/skills) |
| Google Antigravity, `agy` (Gemini 4 Hydrogen workers) | `AGENTS.md` | `.agents/skills/`. Use CLI `/skills` or the app's Installed customizations panel. [Discovery](https://antigravity.google/docs/customization-discovery/) |

Graphify is an [optional local navigation aid](GRAPHIFY.md). External skills are [on-demand references](EXTERNAL_SKILLS.md). Neither is required by CI or the native app.

OpenCode is not used (D23); its former row is removed.
