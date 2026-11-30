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
- Initial implementation commit: `56fbcea0149537e9669a0a47c418b926810ec5b1`
- Fix round 1 commit: `72722d372ef02506ae0d1333dbef237b27ae46c3`
- Fix round 2 commit: `11bd8da85951e97d6f63e7e609d9bd33eaa09d32`
- Round 2 race-test integration and fix round 3 base: `60ad4c02e1c983fd695792c71e3aee72968654e5`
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
- Base SHA: `72722d372ef02506ae0d1333dbef237b27ae46c3`.
- Round 2 implementation commit: `11bd8da85951e97d6f63e7e609d9bd33eaa09d32`.
- Round 2 candidate after race-test integration: `60ad4c02e1c983fd695792c71e3aee72968654e5`.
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

## Fix round 3

- Task: resolve the independent review findings against the round 2 candidate.
- Owner: sole writer of this worktree.
- Branch/worktree: `codex/v133-setup`,
  `/home/mmoptibuilds/Projects/notes-worktrees/v133-setup`.
- Base SHA and `HEAD` before edits: `60ad4c02e1c983fd695792c71e3aee72968654e5`.
- Candidate commit SHA: none; the brief prohibits Git add/commit.
- Scope changed: `lib/sync/cloud/cloud_service.dart`,
  `lib/sync/cloud/cloud_api.dart`, `lib/ui/sync/cloud_screen.dart`,
  `test/support/fake_cloud_server.dart`,
  `test/sync/cloud/matrix_join_test.dart`,
  `test/sync/cloud/http_cloud_api_test.dart`,
  `test/ui/sync/cloud_screen_test.dart`, `test/ui/sync/support.dart`,
  `docs/CLOUD_SYNC.md`,
  `docs/ARCHITECTURE.md`, and this handover. No Worker or migration files
  changed.

The initial focused run against the unchanged service reproduced the missing
library, sign-out, phase restoration, stale-base and changed-count regressions,
and exposed the missing rollback injection test. It also showed the API's broad
409 mapping and missing UI state. The regression cases were kept strict; a push
404 now expects `notFound`, while only the Worker's `Wrong library` push
response means a library mismatch.

| Review finding | Assessment | Fix | Regression evidence |
|---|---|---|---|
| 404 on a saved library permanently wedges setup | Real | Keep 404 separate from `cloud.library_mismatch`. Persist `cloud.library_missing`, stop automatic resume without calling init, show a distinct screen, and require verified backup plus explicit re-upload confirmation. Commit the new ID, `cloud_notes` reset and cursor resets together; preserve local rows and edits. Sign-out clears the mismatch marker. | Missing/resume and confirmed-re-upload cases in `matrix_join_test.dart`; explicit confirmation in `cloud_screen_test.dart`; sign-out marker test. |
| Uploading 409 is persisted as a library mismatch | Real | Map only Worker push 409 `{error:"library",message:"Wrong library"}` to mismatch. Map `Library is uploading` to a retryable server error; keep other library 409s retryable conflicts. Worker source was read only. | Exact wrong-library, uploading, other 409, recovery 409 and push 404 cases in `http_cloud_api_test.dart`; service backoff/no-marker case in `matrix_join_test.dart`. |
| Resume mismatch branches leave `cloud.phase` uploading | Real | Persist the phase before upload and restore it on a resume mismatch or missing-library result; infer ready/signed-in for older interrupted uploads without a saved phase. | Missing-library and different-library resume cases in `matrix_join_test.dart`. |
| Re-link keeps old cloud bases absent from both sides | Real | Delete old `cloud_notes` bases inside the re-link transaction, then write bases for exact rows. Local note rows are untouched. | Stale-base re-link case in `matrix_join_test.dart`. |
| Re-link accepts a report after displayed counts change | Real | Compare the fresh report's matching, pending, local-only, unresolved and unavailable-attachment counts as well as IDs and sequence. | Changed local-only count rejects confirmation and preserves the old link in `matrix_join_test.dart`. |
| Join transaction rollback lacked fault injection | Real test gap | Add a SQLite trigger that fails after the old bases and cursors would have been reset. | The join test asserts the previous link, both cursors and old cloud base survive rollback. |
| Handover base/worktree records were stale | Real documentation error | Replace the incorrect “current HEAD” line with distinct implementation, fix-round commits, race-test candidate and fix-round 3 base; record the exact branch and worktree for this round. | Checked branch, worktree path and SHA with `git status --short --branch`, `git rev-parse` and `git worktree list`. |

### Fix round 3 verification

The installed SDK cache rejected writes, so verification used the writable SDK
copy at `/tmp/notes-flutter-sdk` with the installed path also on `PATH`, as
required by the brief. The first full-suite attempt used a wrapper that let
release-test subprocesses resolve `dart` from the read-only installed SDK; the
9 resulting release-tool failures were environmental. The full suite then
passed with the writable SDK copy. Loopback tests used synthetic data only; no
live Worker was used.

| Command | Result |
|---|---|
| Focused cloud and UI tests | Passed: 83 tests across `cloud_service_test.dart`, `matrix_join_test.dart`, `http_cloud_api_test.dart` and `cloud_screen_test.dart`. |
| Full `flutter test --no-pub` | Passed: 1,810 passed, 7 skipped. One initial run had 9 release-tool subprocess failures because `dart` resolved from the read-only installed SDK; rerun with `/tmp/notes-flutter-sdk/bin` first on `PATH` passed. |
| `dart format lib test tool` | Passed: formatted 255 files; 5 changed. |
| `flutter analyze --no-pub` | Passed: `No issues found!`. |
| `git diff --check` | Passed. |

No files were staged or committed. Manual narrow/wide, theme, keyboard and
accessibility review remains unverified. The coordinator owns staging,
committing, and arranging review of the committed candidate.

## Fix round 4

- Task: resolve independent review findings N1, N2, N3, N4 and N6 against the
  round 3 candidate. Build one Worker-response classifier and use it across
  pull, push, blob upload/download, library, init, ready and upload recovery.
- Owner: sole writer of this worktree.
- Branch/worktree: `codex/v133-setup`,
  `/home/mmoptibuilds/Projects/notes-worktrees/v133-setup`.
- Base SHA and `HEAD` before edits: `1fbc9420aab1a70411bfa15b9d80f86cdf3474e7`.
- Candidate commit SHA: none; no Git metadata writes were made.
- Changed files: `lib/sync/cloud/cloud_api.dart`,
  `lib/sync/cloud/cloud_service.dart`,
  `lib/sync/cloud/cloud_sync_engine.dart`, `lib/ui/sync/cloud_screen.dart`,
  `test/support/fake_cloud_server.dart`,
  `test/sync/cloud/cloud_sync_engine_test.dart`,
  `test/sync/cloud/fake_cloud_server_test.dart`,
  `test/sync/cloud/http_cloud_api_test.dart`,
  `test/sync/cloud/library_response_classification_test.dart`,
  `test/sync/cloud/matrix_join_test.dart`,
  `test/ui/sync/cloud_screen_test.dart`, `test/ui/sync/support.dart`,
  `docs/CLOUD_SYNC.md`, `docs/ARCHITECTURE.md`, and this handover.
  `server/sync/src/worker.ts` and `server/sync/migrations/0001_initial.sql`
  were read only; neither was changed.

### Worker response classification

Worker and migration responses were checked directly. The shared classifier
runs for every JSON request and receives the route, status, response body and,
where relevant, the expected library ID. Ambiguous state errors are resolved
with a fresh `GET /v1/library` before the client chooses a durable state.

| Worker response and call site | Classification | Regression coverage |
|---|---|---|
| `GET /v1/head` returns 200 with `libraryId: null`; `GET /v1/changes` returns 200 with `libraryId: null` | Missing | Head/changes cases in `library_response_classification_test.dart`; sync-engine null-ID case in `cloud_sync_engine_test.dart` |
| `GET /v1/changes` returns a different non-null `libraryId` than requested | Wrong library | Changes mismatch case in `library_response_classification_test.dart` |
| `GET /v1/library` or `PUT /v1/blobs/{hash}` returns 404 `{error: "library", message: "No library"}` | Missing | Library and blob PUT cases in `library_response_classification_test.dart`; engine bubbling case in `cloud_sync_engine_test.dart` |
| `POST /v1/push` returns 409 `{error: "library", message: "Wrong library"}` | Resolve current library: absent means missing; different ID means wrong library; same ID uploading under another device means uploading; otherwise wrong library | Push absent/different-ID cases in `library_response_classification_test.dart`; service missing-state case in `matrix_join_test.dart` |
| `POST /v1/library/init` returns 409 `exists` with no current library, an uploading library, or a ready library | Missing, uploading, or genuine conflict respectively | Three init cases in `library_response_classification_test.dart` |
| `POST /v1/push` returns 409 `Library is uploading`; `PUT /v1/blobs/{hash}` returns 409 `Only the uploader can upload during initialization` | Uploading (transient) | Push and blob PUT cases in `library_response_classification_test.dart`; fake server and service retry cases |
| `POST /v1/library/recover-upload` returns 409 `Upload recovery unavailable`; `POST /v1/library/ready` returns 409 `Library unavailable` | Resolve current library: absent means missing; different ID means wrong library; same ID uploading under another device means uploading; otherwise genuine conflict | Recover-upload and ready cases in `library_response_classification_test.dart`; active-uploader resume case in `matrix_join_test.dart` |
| `POST /v1/push` returns 409 `{error: "conflict", conflicts: [...]}` | Genuine conflict | Push conflict case in `library_response_classification_test.dart` |
| `GET /v1/blobs/{hash}` returns 404 `Blob not found` | Other (`notFound`); the Worker does not distinguish a missing blob from an absent library on this route | Blob GET case in `library_response_classification_test.dart`; existing engine behavior retains the unavailable attachment |
| Any response without one of the signals above | Other; existing HTTP error handling applies | Existing HTTP API and engine suites |

### Findings and fixes

| Finding | Fix | Regression evidence |
|---|---|---|
| N1: an absent linked library could become malformed pull state or sticky mismatch | Classify null head/change IDs, exact `No library` responses and an absent library found after `Wrong library` as missing. Missing state is persisted and stops automatic sync without invoking init. | Endpoint matrix and sync-engine missing-library tests; service test confirms no automatic init or mismatch marker. |
| N2: relink discarded the base for a pending local edit | The relink transaction deletes only bases outside `exactRows ∪ pendingRows`, then refreshes bases for exact rows. Pending rows retain their three-way merge base. | `relink keeps a pending base so concurrent remote edits merge without a copy` in `matrix_join_test.dart`. |
| N3: non-push library 409s were misclassified | Resolve `Upload recovery unavailable` and `Library unavailable` against the current library; classify uploader-only blob writes as uploading. Real conflicts remain conflicts and blob download `Blob not found` remains `notFound`. | Recovery, ready, blob PUT, genuine conflict and blob GET cases in `library_response_classification_test.dart`. |
| N4: another device's active upload was not visible or retried | Preserve the interrupted upload phase, keep `libraryUploading` retryable with backoff even when regular sync is stopped, show the re-upload status, and do not set relink/missing markers. | Active-uploader resume/backoff case in `matrix_join_test.dart`; phone/desktop status case in `cloud_screen_test.dart`; fake HTTP/API cases. |
| N6: sign-out cleared mismatch but retained missing state | Sign-out clears both persistent markers and both in-memory flags. Updated `CLOUD_SYNC.md` and `ARCHITECTURE.md`. | Sign-out test checks both markers in `matrix_join_test.dart`. |

### Fix round 4 verification

The installed SDK cache is read-only, so commands used `/tmp/notes-flutter-sdk`
with the installed Flutter path also available on `PATH`. Tests used synthetic
data and loopback/scripted HTTP only; no live Worker was used.

| Check | Result |
|---|---|
| Focused cloud and UI files | Passed: 127 tests across `cloud_service_test.dart`, `matrix_join_test.dart`, `http_cloud_api_test.dart`, `cloud_sync_engine_test.dart`, `library_response_classification_test.dart` and `cloud_screen_test.dart`. |
| Full `flutter test --no-pub` | Run once: 1,838 passed, 7 skipped, 1 failed. The failure was the stale `fake_cloud_server_test.dart` expectation that a non-uploader push during upload was a generic conflict. Updated the expected kind to `libraryUploading`; the affected file then passed 5/5. The full suite was not run again. |
| `dart format lib test tool` | Passed: 256 files checked, 10 changed. |
| `flutter analyze --no-pub` | Passed: `No issues found!`. |
| `git diff --check` | Passed after handover update. |

The seven full-suite skips include checks requiring a release build output or
an explicitly configured test Worker. The focused UI tests cover phone and
desktop layouts, themes and larger text. Manual keyboard and accessibility
review remains unverified. No files were staged or committed.

## Risks and next steps

- The one full-suite failure was fixed and its test file passed; the full suite
  was not rerun. Manual keyboard and accessibility review remains unverified.
- Review the full diff, then stage and commit it from the coordinator's workflow
  and have an independent reviewer inspect that exact commit.
- If UI review is available, verify relink counts and confirmation at phone and
  desktop widths and across the three themes.

## Fix round 5

- Task: resume an initial upload after `POST /v1/library/init` committed but its
  response was lost, recover an unlinked upload from a revoked previous owner,
  and preserve the retryable status only when another active device still owns
  the upload.
- Owner: sole writer of this worktree.
- Branch/worktree: `codex/v133-setup`,
  `/home/mmoptibuilds/Projects/notes-worktrees/v133-setup`.
- Base SHA and `HEAD` before edits: `0de0bf54e57236f2d21e0dd5136137ecb86b434e`.
- Candidate SHA: none; no Git add/commit was performed.
- Changed files: `lib/sync/cloud/cloud_service.dart`,
  `test/support/fake_cloud_server.dart`,
  `test/sync/cloud/cloud_service_test.dart`, `docs/CLOUD_SYNC.md`, and this
  handover. No Worker, migration, or UI files changed.

### Implementation

`uploadLibrary` now handles an init `libraryUploading` response the same way as
an init conflict: it reads the current library, verifies the remote manifest
against the local snapshot, resumes directly if this device owns the upload,
or asks the Worker to recover ownership. The Worker continues to refuse an
active previous uploader; that refusal is what surfaces the retryable
“being re-uploaded by another device” status. The sync guide now documents the
same-device, revoked-owner, and active-owner cases.

The fake HTTP server now emits the Worker-shaped `409 exists` response for an
existing library. The service regression tests route init and recovery through
`HttpCloudApi`, so they exercise the real HTTP classifier. The direct fake API
also returns the same `libraryUploading` kind for an existing uploading
library.

### Verification

| Check | Result |
|---|---|
| Baseline `flutter test --no-pub test/sync/cloud/cloud_service_test.dart` before the service fix | Reproduced 6 failures: the three new retry/recovery regressions and three existing upload-recovery cases blocked by the fake's classifier-equivalent `libraryUploading` response. |
| Focused cloud files: `cloud_service_test.dart`, `http_cloud_api_test.dart`, `fake_cloud_server_test.dart`, `library_response_classification_test.dart`, `matrix_join_test.dart` | Passed: 107 tests. |
| `dart format lib test tool` | Passed: 256 files checked, 1 changed (`cloud_service_test.dart`). |
| `flutter analyze --no-pub` | Passed: `No issues found!`. |
| `git diff --check` | Passed. |
| Full `flutter test --no-pub`, with `CLOUD_LIVE_URL` unset and a missing `NOTES_PRIVATE_BACKUP` path | Passed: 1,842 passed, 7 skipped. The skips require release build output or an explicitly configured test Worker. |

The first full-suite invocation set `CLOUD_LIVE_URL` to an empty string. Since
the live tests treat any present value as configured, four live tests ran and
failed against that invalid empty URL. The corrected invocation unsets the
variable; the isolated live Worker was not used. The configured SDK cache is
read-only, so commands used `/tmp/notes-flutter-sdk` with loopback enabled.

### Remaining work and next step

- This is an uncommitted candidate on the assigned branch. No Worker or live
  backend checks were needed. Independent clean-worktree review is not assigned
  in this worktree; the coordinator owns review, staging and commit.
- The required post-handover full suite passed: 1,842 passed, 7 skipped. Leave
  the diff unstaged for coordinator review, then stop.
