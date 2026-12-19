# Agent tooling

Open each agent at its worktree root. [AGENTS.md](../AGENTS.md) is the project rulebook.

## Roles and models

For the [combined preview](plans/combined-preview/README.md), follow the [D23 amendment](DECISIONS.md#combined-preview-2026-12-19).
Codex owns integration and assigns one writer per path. Use GPT-6.3 Astra
with low effort for mechanical checks, medium for isolated changes and high
for sync, migrations and cross-platform decisions. Antigravity with Helium
can handle bounded tasks and independent reproduction. Keep handovers small.
Avoid new spending, automatic paid fallback and unnecessary plugins.

These roles apply to the maintainer's preview. Contributors can use the
standard [development commands](DEVELOPMENT.md) without an agent account.
D23 continues to govern other release work. Integrate and verify one release
at a time. Keep preview code, artifacts and operational details private.

## Parallel tasks

1. The orchestrator assigns one active owner per task and records the target branch, base SHA, write scope and acceptance checks in its issue or branch handover. Coordinate overlapping paths before either task starts. Track approved release scope in the [roadmap](ROADMAP.md) and task state in the [backlog](BACKLOG.md).
2. Run `git worktree list` and `git status --short --branch`. Create a task worktree with `git worktree add -b <branch> <path> <base-sha>`. Use a unique branch, directory and `NOTES_DATA_DIR` for each task. Keep real data, signing configuration and cloud sessions out of worktrees. Reserve shared emulators and the test Worker with the orchestrator before running tests that alter them.
3. Keep the task record current. Before switching owners, record the exact checkpoint and next action using the [handover template](HANDOVER.md). Preserve existing dirty worktrees. A committed and authorized pushed checkpoint lets another machine resume.
4. Ask a separate reviewer to inspect the diff and rerun the relevant checks in a detached worktree at the exact candidate SHA. Record their commands and results. Reverify a changed candidate before merging. Follow the owner approval and personal-installation safety rules in [AGENTS.md](../AGENTS.md); agents never install, update or launch the owner's personal Notes apps.

## Skills and harnesses

Each canonical skill is a small `.agents/skills/<name>/SKILL.md`. Generate and commit the byte-identical regular files under `.claude/skills/` with `python3 tool/sync_agent_skills.py generate`. CI runs `python3 tool/sync_agent_skills.py check`. Keep both directories limited to the six project skills. Resolve links in skill bodies from the skill directory.

| Harness | Project rules | Skill discovery |
|---|---|---|
| Codex (preview lead) | `AGENTS.md` | `.agents/skills/`. Inspect the skill picker or call `skills/list` with the worktree as its cwd. [Rules](https://learn.chatgpt.com/docs/agent-configuration/agents-md) · [Skills](https://learn.chatgpt.com/docs/build-skills) |
| Claude Code | `CLAUDE.md` imports `AGENTS.md` | `.claude/skills/`. Inspect `/skills` and use `/context all` for memory files. [Rules](https://code.claude.com/docs/en/memory) · [Skills](https://code.claude.com/docs/en/skills) |
| Google Antigravity, `agy` (preview support) | `AGENTS.md` | `.agents/skills/`. Use CLI `/skills` or the app's Installed customizations panel. [Discovery](https://antigravity.google/docs/customization-discovery/) |

Graphify is an [optional local navigation aid](GRAPHIFY.md). External skills are [on-demand references](EXTERNAL_SKILLS.md). Neither is required by CI or the native app.

OpenCode is not used (D23); its former row is removed.
