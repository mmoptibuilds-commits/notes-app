# Private build runbook

**Planning only.** Application work requires separate owner approval.
Follow the [D23 amendment](../../DECISIONS.md#combined-preview-2026-12-19)
and [repository safety rules](../../../AGENTS.md). Keep task handovers and
test evidence for the private candidate off the public remote.

## One lead, one candidate

1. **Inspect before assigning.** Confirm the accessible machines, approved local checkout, clean status, exact base, policy and current Flutter pins. Use `git status --short --branch`, `git rev-parse HEAD`, `git worktree list`, `flutter doctor -v` and `flutter devices`. Keep uncommitted work intact. Record only non-sensitive results. If a host is unavailable, keep independent work moving and leave its verification open.
2. **Establish a baseline.** Create local worktrees from the agreed commit, for example `git worktree add -b private/preview ../notes-preview <base-sha>`. Give each writer a separate worktree. Use a private task log with owner, paths, dependencies, base, acceptance test, checkpoint commit and next command. No branches pushed to the public upstream. Transfer only reviewed code patches or candidate bundles through an approved private channel.
3. **Prove the difficult paths first.** Run existing checks and capture comparable screenshots. Prove preview isolation and a complete note plus photo round trip. In parallel, reproduce the checklist undo bug, run the Windows and browser storage proofs, and test two devices editing one synthetic note. Release shared interfaces for mutations, recovery, attachments and editor routing before dependent integration. Use fakes in focused tests only.
4. **Integrate continuously.** Apply the old branch changes selectively. Land repository and session safeguards first, then the shell and actions, then cross-device behavior. Pull each accepted change into the private candidate individually. Rerun its regression tests and affected workflows. A failure goes back to the responsible writer with a reproduction. Keep other work moving. Revert only the failing private change if needed. Preserve migration fixtures and the prior known-good candidate.
5. **Freeze and review.** Rebuild from the same exact commit in a clean worktree. Have a different reviewer replay every claimed workflow. Record build hash, device, test, observed result and skipped work. Keep a private bundle of source changes, platform artifacts, checksums, visual evidence, known gaps and recovery instructions. Never mix artifacts from different commits or label a partial build complete.

## Ownership

| Owner | Exclusive writes and handoffs |
|---|---|
| Codex lead, Astra High | Integration, configuration, dependency decisions, CI and final evidence. Resolve competing changes before editing shared files. |
| Reliability, Astra High | Repository, migrations, importer, Worker and sync. Own schema, operation format and recovery. Give other writers typed commands. |
| Editor, Astra High | Session, Quill projection, document history, toolbar, capture and editor commands. Own all changes to the editor host and embed registry. |
| Library and design, Astra Medium | Library host, shell, desktop panes, card UI, menus, settings and theme. Consume feature commands. |
| Features, Astra Medium | Isolated helpers and tests for folder navigation, templates, links, drawing, reminders and tasks. Submit host wiring to the host owner. |
| Platform, Astra High | Runners, native adapters, Android integrations, browser storage, packaging and isolated identities. Send database or protocol changes to reliability. |
| Independent reviewer | Read-only testing from clean candidate. Use Helium for bounded fixture, screenshot and reproduction work if available. Keep final acceptance independent of the author. |

These are responsibilities. Schedule within actual limits, reuse slots and avoid running two agents on one path. Use low effort for mechanical checks. Reserve high effort for data safety, platform blockers and integration decisions. No paid fallback or new infrastructure.

## Test environments

- Use an approved Linux integration host for Android builds and native Linux
  checks. Run a separate clean Windows build and test the complete bundle.
- Use disposable devices for parallel tests. Respect resource and session limits.
  Save evidence before workers expire. Serialize tests that reset a shared fixture.
- Test keyboard behavior, widgets, haptics, reminders and power saving on
  Android hardware. Test both Safari and Home Screen offline restart on iPhone.
  Emulators can help check layouts. They cannot verify real device behavior.

## Reuse the existing checks

Run in disposable worktrees with synthetic data and `NOTES_PRIVATE_BACKUP` pointing to a nonexistent file. Match the repository's CI versions. Keep test credentials outside scripts, logs and source.

```sh
set -eu
flutter pub get --enforce-lockfile
dart format --output=none --set-exit-if-changed lib test tool
flutter analyze --no-pub
flutter test --no-pub
python3 tool/sync_agent_skills.py check
(
  cd server/sync
  npm ci
  npm run typecheck
  npm test
  npm run build
  git diff --exit-code -- package-lock.json
)
flutter test test/visual/review_screens_test.dart
```

The last command can rewrite README screenshots. Keep those changes within the disposable review checkout. Compare matched fonts, inputs, device dimensions and themes against baseline. Inspect rendered images and investigate visual differences. Test large text, reduced motion, keyboard-only use, screen reader labels and overflow. Benchmark launch, library scrolling, long-note typing, photo decoding and save latency on the same hardware before and after.

Reuse existing scripts with thin optional wrappers for isolated dev, checks, visual comparison, cloudtest, benchmark and verification. Keep a small synthetic widget catalogue for cards, toolbars, dialogs and settings. Start with the existing synthetic visual fixtures. Keep them independent of the database and sync account. Avoid requiring a new command runner for contributors.

## Checkpoint and release boundary

Pause at the agreed owner checkpoint. Report **verified / implemented but unverified / blocked / remaining**, the candidate revision, the first workflow worth trying and any data risk. Preserve a resumable checkpoint. No unattended release. Only a separate approval can authorize public changes, production rollout or signing.

Before proposing a public release, test a fresh fork without owner credentials. Include the MIT notice and dependency provenance. Document local-only setup and optional self-hosting separately. Use synthetic fixtures for contributor CI. Give untrusted pull requests no secrets, private runners or deployment permissions.
