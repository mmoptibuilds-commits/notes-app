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
- Base and current `HEAD`: `5257ea143f0f8f11cac9c9eee01dc7c3f033ad0e`
- Candidate commit SHA: none; the brief prohibited Git metadata writes.

## Changed files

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

The configured Flutter SDK path could not write its cache stamps in this
restricted environment. Commands below used a writable wrapper/mirror at
`/tmp/notes-v133-flutter` with the repository's cached SDK packages.

| Check | Result |
|---|---|
| `dart format lib test tool` | Passed; final run formatted 255 files, 0 changed. |
| `flutter analyze --no-pub` | Passed: `No issues found!`. |
| `git diff --check` | Passed. |
| Focused cloud service, join matrix, HTTP API and cloud screen tests | Attempted. Flutter could not bind its test server to `127.0.0.1` (`Operation not permitted`, port `0`), so the test files did not load. |
| Full `flutter test --no-pub` | Attempted once as requested. The same denied loopback bind prevented all test files from loading; 123 files were reported as load failures. |

The focused test blocker is environmental, before test execution. Re-run the
focused and full suites in an environment that permits Flutter's local test
server sockets. No Worker checks were needed because `server/sync` was not
changed. Manual narrow/wide, theme, keyboard and accessibility review remains
unverified; the relink confirmation widget test is present but could not launch
under the socket restriction.

## Risks and next steps

- Runtime regressions remain possible until the blocked Flutter suites run.
- Review the full diff, then stage and commit it from the coordinator's workflow
  and have an independent reviewer inspect that exact commit.
- If UI review is available, verify relink counts and confirmation at phone and
  desktop widths and across the three themes.
