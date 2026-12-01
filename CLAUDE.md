@AGENTS.md

Invoke Notes project skills from `.claude/skills/`. Edit their canonical sources in `.agents/skills/`.

Release testing: never install, update, uninstall, downgrade, clear or launch the owner's personal Notes apps; test only with the isolated `com.mmoptibuilds.notes.cloudtest` APK and an isolated Linux `HOME`/`NOTES_DATA_DIR`, against the test Worker with synthetic notes (rules in `AGENTS.md`, procedure in `docs/RELEASE.md` "Acceptance testing").
