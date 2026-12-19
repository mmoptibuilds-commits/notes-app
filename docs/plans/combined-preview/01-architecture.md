# Architecture and integration handoff

Read the [runbook](07-runbook.md) before assigning work. Coordinate schema, session and platform changes in that order.

## Start from the verified baseline

[Main at a711a79](https://github.com/mmoptibuilds-commits/notes-app/tree/a711a79c74c06875f39de8a49aac9028cea69d25) contains MIT-licensed Notes 1.3.3+20261201, Android and Linux runners, encrypted native SQLite schema 5 and optional sync. Windows, web and iPhone need platform work. Recheck heads at kickoff. Preserve the following refs.

| Inspected ref | Reuse and integration risk |
|---|---|
| [plan/v1.4.0 · 268eb4a](https://github.com/mmoptibuilds-commits/notes-app/blob/268eb4a5d8d8a9d95f09bc464ac461f9568f4fc8/docs/plans/v1.4.0.md) | Unapproved editor plan, two commits ahead and one behind the inspected baseline. Reproduce its findings against the selected base. Retain the tests and backlog IDs. |
| [editor/v1.4-toolbar-shortcuts · 4e657e5](https://github.com/mmoptibuilds-commits/notes-app/commit/4e657e53c1e863b13d6bf5af96d42b1af64b15a9) | Port history buttons, hardware Markdown handlers and regressions. Repair keyboard focus. Test Android composition without synthetic key events. Checklist moves still clear history in `lib/ui/editor/editor_session.dart:289`. |
| [library/v1.5-sort-polish · 8a605fa](https://github.com/mmoptibuilds-commits/notes-app/commit/8a605fa3f9a9f0c9c173893c937a1449ca7b8650) | Reuse sort labels, independent view offsets, empty states and narrow layouts. Adapt row changes to the redesigned cards. Recheck selection, search and settings together. |

Both feature tips are one commit ahead and 43 behind the inspected baseline. Their changed paths are disjoint from each other and intervening main changes since `190e731`. No merge or runtime check was performed. Port each separately before redesigning the same screens.

## Integrate in dependency order

Assign one writer per path in isolated worktrees. Record scope, base, checkpoint, tests and next action per `docs/HANDOVER.md`. Integrate sequentially into one private candidate. Keep new dependencies justified in `docs/DECISIONS.md`, with licenses and lockfiles updated.

1. **Reliability owner, storage phase.** Route all mutations through `NoteRepository`. Keep multi-row changes atomic. Append migrations in `lib/data/migrations.dart`. Specify each new field's defaults, ownership, merge, export, restore and older-client behavior before UI work. Preserve IDs, Quill Delta, clocks, tombstones and `att:` hashes. [Export currently skips missing bytes](https://github.com/mmoptibuilds-commits/notes-app/blob/a711a79c74c06875f39de8a49aac9028cea69d25/lib/importer/notes_export.dart#L43-L65). Verify all referenced blobs before declaring backup success. Retain the previous verified backup and defer destructive cleanup.
2. **Platform owner.** Coordinate repository changes with the reliability owner. Isolate native I/O in `lib/platform/bootstrap.dart`, `lib/data/note_repository.dart` and cloud configuration behind injected interfaces. Prove storage, restart, photo capture, file access, identity and reminder delivery early on Windows, web and iPhone. Share document logic. Target the offline web app on iPhone. Test Safari and Home Screen separately.
3. **Editor owner.** Keep one `EditorSession` save path, durable drafts and `EditorSaveBarrier`. Opening writes nothing. Restore caret, selection and scroll without changing note timestamps. Test lazy long-note layout, reversible checklist moves, templates, internal links, images and drawings against the same canonical document.
4. **Library and shell owner.** Render cards from `NoteSummary`. Keep organization, search and internal links consistent after rename, move, trash and restore. Route capture through the editor and return to the originating view after durable save. Share guarded shortcuts and desktop actions. Expose reminders from the same note ID, cancel stale schedules on changes and handle denied permissions. Keep personalization device-local via `AppSettings` unless explicitly synchronized.
5. **Reliability owner, sync phase.** Deliver remote operations through the session with selection mapping and replay protection. Preserve offline changes, drafts, conflict copies and LAN recovery until convergence is proven. Test simultaneous typing, disconnected edits and attachment retries. Block incompatible writers before any lossy round trip. Existing LAN peers do not enforce `hello.proto` or `hello.schema` (see `docs/ARCHITECTURE.md` §10.2).

## Public source and private testing

Keep reusable client and `server/sync` Worker source, public contracts, setup instructions and synthetic fixtures in the open project. Keep credentials, personal data, private deployment settings and preview artifacts separate. The owner-only Worker reads note JSON. Cloud sync lacks end-to-end encryption. [An empty URL can select production](https://github.com/mmoptibuilds-commits/notes-app/blob/a711a79c74c06875f39de8a49aac9028cea69d25/lib/sync/cloud/cloud_config.dart#L5-L30). Make preview builds offline or explicitly test-only and verify that fallback cannot reach production.

Follow [AGENTS.md](../../../AGENTS.md) isolation rules. Use Android cloudtest, temporary Linux HOME/XDG and NOTES_DATA_DIR with separate D-Bus, isolated new-platform profiles and test Worker/Neon only. Never touch personal installations. Point `NOTES_PRIVATE_BACKUP` at a nonexistent file. Run `.github/workflows/ci.yml` checks plus upgrade, crash, restore, mixed-client and device tests. On each target, capture offline, interrupt a save, recover the draft, reconnect, edit from another device and restore into a clean profile. Compare canonical content, checklist order, links and attachment hashes. Verify an untouched note keeps its revision. Check narrow and wide layouts, themes, keyboard focus, large text and reduced motion.

Have an independent reviewer repeat checks on the exact candidate SHA in a clean worktree. Record device, command, result and skips. Mark untested platforms unverified.
