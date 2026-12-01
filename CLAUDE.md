@AGENTS.md

Claude Code is the sole execution orchestrator (policy: `docs/DECISIONS.md` D23); delegate worker tasks per `docs/AGENT_TOOLING.md`.

Invoke Notes project skills from `.claude/skills/`. Edit their canonical sources in `.agents/skills/`.

Release testing: never install, update, uninstall, downgrade, clear or launch the owner's personal Notes apps, and never install releases on them even after publication; test only with the isolated `com.mmoptibuilds.notes.cloudtest` APK and an isolated Linux build run with temporary `HOME`/XDG directories, `NOTES_DATA_DIR` and its own D-Bus session (no access to the real keyring), against the test Worker with synthetic notes (rules in `AGENTS.md`, procedure in `docs/RELEASE.md` "Acceptance testing").
