# v1.3.3 setup, relink and retry

Implementation handover for the coordinator. The diff is local and unstaged;
the coordinator owns staging, committing and arranging independent review.

## Task and acceptance

Address A09 attachment-check batching, A10 client-side recovery using the
existing Worker route, A14 safe explicit relink, A15 retry deadlines and
`Retry-After`, the Haiku test gaps, and A13 first-upload row isolation. No
Worker, migration or `/v1` wire-format changes were made. Fixtures and test data
are synthetic; no live backend was used.

## Checkout

- Branch: `codex/v133-setup`
- Worktree: `/home/mmoptibuilds/Projects/notes-worktrees/v133-setup`
- Original setup base: `5257ea143f0f8f11cac9c9eee01dc7c3f033ad0e`
- Fix round 1 base and current `HEAD`: `56fbcea0149537e9669a0a47c418b926810ec5b1`
- Candidate commit SHA: none; the brief prohibits Git metadata writes.

## Files from initial setup implementation

This list describes the earlier setup candidate at the fix-round base; the
round 1 worktree diff is listed below.

- `lib/sync/cloud/cloud_api.dart`
- `lib/sync/cloud/cloud_service.dart`
- `lib/sync/cloud/cloud_sync_engine.dart`
- `lib/ui/sync/cloud_screen.dart`
- `test/support/fake_cloud_server.dart`
- `test/sync/cloud/cloud_service_test.dart`
- `test/sync/cloud/http_cloud_api_test.dart`
- `test/sync/cloud/matrix_join_test.dart`
- `test/sync/cloud/matrix_support.dart`
- `test/ui/sync/cloud_screen_test.dart`
- `test/ui/sync/support.dart`
- `docs/CLOUD_SYNC.md`
- `docs/ARCHITECTURE.md`
- `docs/handovers/v133-setup.md`

The UI test support files exercise the confirmation flow added to the
authorized cloud screen scope.

## Implementation

- Attachment checks deduplicate hashes and send batches of at most 100 during
  upload, join and relink. Responses are checked for unknown or overlapping
  results and invalid partial offsets; uploads resume from validated offsets.
- Upload recovery calls `POST /v1/library/recover-upload` with the library ID,
  sequence and prior uploader. The client verifies the remote manifest against
  the verified local snapshot first, then checks the route response and confirms
  the transferred owner and unchanged sequence with a fresh library read. An
  active owner, ready library, or unresolved manifest difference cannot be
  taken over. An init conflict follows these same checks before any blob or row
  writes.
- First-upload pushes reuse engine row isolation and durable issue recording.
  Accepted rows progress while `row_too_large` and invalid-record rows remain
  local with surfaced issue state; upload conflicts do not apply remote rows to
  the local database.
- A library mismatch stops normal sync and exposes a read-only relink report.
  The screen requires explicit confirmation. Confirmation repeats compatibility
  checks, then atomically updates link metadata and cursors while preserving
  pending edits, saved bases and editor drafts. Compatible pending edits replay
  through regular sync.
- Automatic sync triggers respect the active retry deadline, including head
  polling, local-save debounce, queued runs and lifecycle resume. `Retry-After`
  replaces the local backoff for that failure. **Sync now** clears the deadline
  explicitly. The retry timer retains its remaining delay through app
  pause/resume and is cancelled on stop.

## Verification

The configured Flutter SDK launcher could not write its cache stamps. Commands
used the writable wrapper/mirror at `/tmp/notes-v133-flutter`, with
`/home/mmoptibuilds/development/flutter/bin` also on `PATH`. Loopback was
available for these runs.

| Check | Result |
|---|---|
| `flutter test --no-pub test/sync/cloud/cloud_service_test.dart test/sync/cloud/matrix_join_test.dart` | Passed after fixes: all 45 tests. Re-run after formatting and the final lint-only assignment cleanup. |
| Full `flutter test --no-pub` | Passed once: 1,788 passed, 7 skipped. This run preceded the final cascade-to-assignment style cleanup in the retry test; focused tests and analysis passed afterward. One skip reports no release build output. |
| `dart format lib test tool` | Passed; final run formatted 255 files, 0 changed. |
| `flutter analyze --no-pub` | Passed: `No issues found!`. |
| `git diff --check` | Passed. |

No Worker checks were needed because `server/sync` was not changed. No live
backend was used. Manual narrow/wide, theme, keyboard and accessibility review
remains unverified; it is outside this fix round.

## Fix round 1

The initial focused run reproduced all six coordinator failures on the assigned
base. Each was caused by a test fixture or assertion mismatch; production sync
code did not need changes. The corrected tests pass without relaxing the
intended safety, retry, issue-retention, or batching coverage.

| Reported failure | Root cause and correction | Result |
|---|---|---|
| Recovery resumed a partial attachment at offset 0 and the key did not match | `putAttachment()` returns an editor source using `att:<sha256>`, while cloud blob keys use the bare SHA-256. The fixture seeded and expected the prefixed key. It now seeds and checks the stored hash while keeping the embed source prefixed. | Recovery resumes at offset 2 and completes the blob. |
| Ready-library recovery did not throw | The loop label was `ready library`, but setup compared it with `ready`, so the test actually created an uploading library. Setup now derives readiness from the exact label. | The ready library is refused with no recovery call, blob checks, or pushes. |
| 100-hash upload check observed `[100, 100]` | The assertion included the immediate steady-state sync check that runs after `markReady`. The fake now records the blob-check count at that phase boundary; initial-upload batching is asserted before ready, and every request is still checked against the 100-hash maximum. | Initial upload observes `[100]` for 100 unique hashes and `[100, 1]` for 101. |
| Partial offset equal to declared size was accepted | As in the recovery fixture, the test seeded `partialBlobs` with the `att:` source string rather than the bare hash, so the fake reported the blob missing. The fixture now seeds the bare hash. | Upload rejects the offset as malformed before any blob or row write. |
| First-upload `pushRowTooLarge` retained issue count was 0 | The durable issue was recorded as `oversized`; `CloudStatus.quarantinedRows` intentionally excludes oversized rows, which have their own `oversizedRows` count. The assertion now checks the matching category for each rejection kind. | Oversized and rejected rows both remain durable and surfaced in their respective status counts. |
| Join retry test expected a null pull cursor but got `1` | A brittle global request offset failed after the first pull had advanced. The fake now injects a one-shot Retry-After directly at the next `changes` call. The timer assertion also selects the active 45-second timer instead of a canceled timer retained by the fake clock. | First join pull retains its cursor on failure, waits 45 seconds, then succeeds. |

Round 1 worktree diff: `test/support/fake_cloud_server.dart`,
`test/sync/cloud/cloud_service_test.dart`, `test/sync/cloud/matrix_join_test.dart`,
and this handover. No source or Worker files changed.

## Fix round 2

- Task: address the second review of setup/relink/retry safety.
- Owner: sole writer of this worktree.
- Branch/worktree: `codex/v133-setup`,
  `/home/mmoptibuilds/Projects/notes-worktrees/v133-setup`.
- Base and current `HEAD`: `72722d372ef02506ae0d1333dbef237b27ae46c3`.
- Candidate commit SHA: none; the brief prohibits Git add/commit.
- Scope changed: `lib/sync/cloud/cloud_service.dart`,
  `test/sync/cloud/cloud_service_test.dart`,
  `test/sync/cloud/matrix_join_test.dart`,
  `test/sync/cloud/http_cloud_api_test.dart`, `docs/CLOUD_SYNC.md`,
  `docs/ARCHITECTURE.md`, and this handover. No Worker or UI files changed.

| Review finding | Assessment | Fix or existing behavior | Regression evidence |
|---|---|---|---|
| Uploading library may differ from the saved link | Real | Refuse a different target, restore the prior phase, and persist mismatch state. Do not overwrite a stale link during interrupted-upload resume. For an accepted new link with no saved ID, clear `cloud_notes`, `pull_seq` and `push_seq` in the same transaction as the new ID. | Upload-to-different-library, interrupted-resume, and orphaned-base reset cases in `cloud_service_test.dart`. |
| Head poll ignores active Retry-After | Real | `_pollHead()` now returns before making a request while its deadline is active. | Test counts head and total requests during a 45-second Retry-After window. |
| Relink inspection is ungated and relink can clear a fresh deadline | Real | Gate both public actions; retain server Retry-After from inspection/confirmation and return the remaining delay without further requests. | Separate inspection and confirmation Retry-After cases in `matrix_join_test.dart`. |
| Queued manual rerun ignores a deadline received by the active run | Real | Drop the queued follow-up when the active run creates a future retry deadline. | A delayed active request receives Retry-After while `Sync now` is queued; no second request is sent. |
| Manual sync can run after a library-mismatch stop | Real | `_runSync()` now gates on mismatch state, including manual calls. | Head-mismatch test calls `syncNow()` and asserts the server request count is unchanged. |
| Mismatch disappears on process restart | Real | Persist `cloud.library_mismatch` in device-local metadata, restore it on start, and clear it after a successful link/sync flow. | Restart test confirms the relink state returns without another cloud request. |
| Join writes link state in three transactions and keeps stale bases/cursors | Real | Store the new link, phase, enabled state, mismatch marker and stale-link resets atomically. Reset `cloud_notes`, `pull_seq` and `push_seq` when the ID changes. | Join with a stale link and injected first-pull Retry-After leaves the new ID with zero cursors and no stale bases. |
| Relink accepts a report after remote data changes | Existing protection; missing test | Confirmation already re-inspects and compares library ID/sequence before writing. No implementation change was needed. | New test changes a remote row after inspection; relink rejects it and the local database remains byte-stable. |
| Active previous uploader returns Worker 409 | Existing mapping; missing scenario test | `HttpCloudApi` already maps a 409 `{error: "library"}` response to `CloudErrorKind.libraryMismatch`. No implementation change was needed. | Loopback HTTP test keeps the previous uploader active and verifies the 409 mapping and unchanged upload owner. |
| Retry/debounce/poll timers after stop and dispose | Existing cancellation; missing coverage | `stop()` already cancels all three; `dispose()` calls `stop()`. No implementation change was needed. | Timer-factory tests assert all timer handles inactive after each path. |

### Verification

The installed Flutter SDK path is read-only to this process. Its first launch
failed while trying to write `bin/cache/engine.stamp` and `engine.realm`; checks
then used the writable copy at `/tmp/notes-flutter-sdk`, with the installed
`/home/mmoptibuilds/development/flutter/bin` also on `PATH`.

| Command | Result |
|---|---|
| `flutter test --no-pub test/sync/cloud/cloud_service_test.dart test/sync/cloud/matrix_join_test.dart test/sync/cloud/http_cloud_api_test.dart` | Passed: 64 tests (final run after cleanup). |
| `flutter test --no-pub` | Passed once: 1,800 passed, 7 skipped. One skip reported no release build output. |
| `dart format lib test tool` | Passed: 255 files checked; 4 changed on first run, 0 changed on final run. |
| `flutter analyze --no-pub` | Passed: `No issues found!` after removing one redundant null check. |
| `git diff --check` | Passed after all edits. |

No live Worker or production backend was used. There are no remaining code
issues known from this review. The full suite ran before the final redundant
null-check cleanup; after that equivalent cleanup, the focused cloud files and
analyzer both passed. No files were staged or committed.

## Risks and next steps

- The full suite passed; manual narrow/wide, theme, keyboard and accessibility
  review remains unverified as noted above.
- Review the full diff, then stage and commit it from the coordinator's workflow
  and have an independent reviewer inspect that exact commit.
- If UI review is available, verify relink counts and confirmation at phone and
  desktop widths and across the three themes.
