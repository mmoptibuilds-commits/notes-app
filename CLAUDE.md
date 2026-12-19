@AGENTS.md

For the combined preview, Codex coordinates the work. Follow the
[D23 amendment](docs/DECISIONS.md#combined-preview-2026-12-19) and [task ownership rules](docs/AGENT_TOOLING.md).
Do not start a second coordinator or assume access to any device or service.

Invoke Notes project skills from `.claude/skills/`. Edit their canonical sources in `.agents/skills/`.

Release testing: never install, update, uninstall, downgrade, clear or launch the owner's personal Notes apps, and never install releases on them even after publication; test only with the isolated `com.mmoptibuilds.notes.cloudtest` APK and an isolated Linux build run with temporary `HOME`/XDG directories, `NOTES_DATA_DIR` and its own D-Bus session (no access to the real keyring), against the test Worker with synthetic notes (rules in `AGENTS.md`, procedure in `docs/RELEASE.md` "Acceptance testing").
