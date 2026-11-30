# v1.3.3 client engine and repository safety

- **Status and owner**: Ready for coordinator review. Previous worker (Codex GPT-6.2 Sol High) left unverified WIP diff at `8d3a172aea1350bba52cff621aa2e40914f07093`; continuation completed by Antigravity Gemini 4 Hydrogen High.
- **Branch and worktree**: `codex/v133-engine` at `/home/mmoptibuilds/Projects/notes-worktrees/v133-engine` (local unsigned commits only; not pushed, merged, signed, or deployed).
- **Base SHA**: `e9e1b4dc193d3bff364a4cb11012c957faeab470` (`7559f7a` Worker code integrated via `e9e1b4d`).
- **WIP takeover SHA**: `8d3a172aea1350bba52cff621aa2e40914f07093`.
- **Final code checkpoint SHA**: `efaf7a43ad98d3b44d60631576ca9f289493cb72` (this handover file is added in the separate handover-only commit immediately following `efaf7a43ad98d3b44d60631576ca9f289493cb72`).

## Scope and changed files

All edits stayed strictly within the claimed write scope (`docs/handovers/v133-engine.md` added in the handover commit):

- `lib/data/note_repository.dart`: added `cloudAttachmentMetadata()` to inspect attachment metadata and dangling `note_attachments` references without reading stored blob bytes.
- `lib/sync/cloud/cloud_api.dart`: exported shared push size/row constants (`cloudMaxRequestBytes`, `cloudMaxPushRowBytes`, `cloudMaxPushRows`), `cloudJsonSize`, `isCloudV1Id`, `cloudPushBody`, `CloudErrorKind.pushRowTooLarge`, `CloudErrorKind.pushRowRejected`, conflict array validation, and 400/413 push error classification.
- `lib/sync/cloud/cloud_service.dart`: reused `cloudPushBatches`, `cloudRecordJson`, `pendingPush`, `deferIncompatiblePush`, `savePushResults`, and `isCloudV1Id` in initial upload/manifest checks and surfaced durable oversized/quarantined row counts in `CloudStatus` without altering setup or retry lifecycle.
- `lib/sync/cloud/cloud_sync_engine.dart`: implemented exact UTF-8 `/v1/push` batching, durable `local_meta` push issue tracking (`cloud.push_issue.*`), `deferIncompatiblePush` (including NUL/unpaired surrogate UTF-16 code unit check `_hasUnrepresentableCodeUnit`, out-of-range ints, non-v1 IDs and `folderId`/`conflictOf` refs, and 180 KiB row limit), batch splitting on explicit `pushRowTooLarge`/`pushRowRejected` server rejections (with same-run deferral), atomic savepoint conflict group application with rollback + quarantine retention, 5-round repeated conflict deferral without advancing `cloud.push_seq`, incoming v1 reference validation on `_apply`, metadata-first `_syncBlobs` loading bytes only for missing/partial uploads, and fixed the `mime!` unnecessary non-null assertion warning.
- `test/support/fake_cloud_server.dart`: recorded `pushBodySizes`, `blobPutOffsets`, 50-row / 256 KiB batch limits, and `pushFault` injection hook.
- `test/data/note_repository_test.dart`: added `cloudAttachmentMetadata` coverage (empty, stored with data, placeholder, dangling reference, sorted order).
- `test/sync/cloud/cloud_service_test.dart`, `test/sync/cloud/cloud_sync_engine_test.dart`, `test/sync/cloud/http_cloud_api_test.dart`, `test/sync/cloud/matrix_crash_test.dart`, `test/sync/cloud/matrix_hostile_test.dart`, `test/sync/cloud/matrix_images_test.dart`, `test/sync/cloud/matrix_races_test.dart`: added regression coverage for A12, A13/H062, A16, A11, and A17.
- `docs/CLOUD_SYNC.md`, `docs/ARCHITECTURE.md`: updated client sync cycle, upload batching, quarantine/conflict isolation, v1 ID/reference validation, and metadata-first attachment transfer documentation.

## Acceptance and implementation summary

- **A12 (exact UTF-8 `/v1/push` batching)**: `cloudPushBatches` measures `cloudPushBody(libraryId, batchId, const [])` plus each encoded `CloudPushItem.toJson()` and `,` separators using `cloudJsonSize` (`utf8.encode(jsonEncode(...)).length`) and `HttpCloudApi`'s `cloudMaxRequestBytes` (256 KiB), `cloudMaxPushRowBytes` (180 KiB), and `cloudMaxPushRows` (50). Verified to the exact byte (256 KiB passes, +1 byte rejects before network I/O) with Unicode, quotes, backslashes, control characters, and `batchId` in both regular sync and `CloudService.uploadLibrary`.
- **A13/H062 and A16 (fault isolation, conflict retention, watermark safety)**:
  - Explicit `413 row_too_large` / `400 Invalid record` rejections split batches to isolate the failing row without reclassifying `network`, `rateLimited`, `unauthorized`, or `ClockSkewException` (tested on both pull and conflict responses).
  - Unrecoverable/repeatedly conflicting rows (5 conflict rounds in one sync) persist durable issue state in `local_meta` (`cloud.push_issue.*`) and `quarantine` (`peer_id='cloud'`), surface via `CloudStatus`, keep local edits and incoming conflict evidence, defer within the run so unrelated valid notes/folders advance, and hold `cloud.push_seq` behind the unrecoverable edit across replay, multiple subsequent accepted writes, restarts, and dropped push responses until resolved or edited cleanly.
  - Conflict groups run inside a SQLite savepoint; an unreadable member rolls back the whole conflict group and retains the failed evidence in cloud quarantine.
  - LAN quarantine (`peer_id != 'cloud'`) is untouched and survives cloud quarantine cleanup.
- **A11 (IDs, references, and v1 compatibility)**:
  - `LegacyBackupImporter` continues preserving non-empty string IDs and numeric IDs as strings without rewriting local IDs or adding wire extensions.
  - `isCloudV1Id` requires 36-char lowercase UUID v1–v8 with RFC 4122 variant; `CloudSyncEngine` validates record IDs plus `folderId` and `conflictOf` on both outgoing push and incoming `_apply`, and validates JSON representability (`_hasUnrepresentableCodeUnit` for `\x00` and unpaired UTF-16 surrogates, JS safe integers).
  - Tests establish:
    - Outgoing (`matrix_hostile_test.dart`): malformed `' Not a UUID '`, numeric `'37'`, uppercase UUID, unsupported v9 UUID, non-v1 `folderId` (`'legacy-folder'`), non-v1 `conflictOf` (`'37'`), and NUL (`'\x00'`) stay unmodified in the local DB with surfaced issue state while valid v4, v8, valid `folder` ref, valid `conflictOf` ref, attachments, and `'\x00'`-free UTF-8/emoji notes sync end-to-end to a second device; `deferIncompatiblePush` also rejects unpaired surrogates (`'\uD800'`) in memory (SQLite UTF-8 storage converts lone surrogates to `U+FFFD` on write).
    - Incoming (`matrix_hostile_test.dart`): a change feed containing a non-v1 folder (`'legacy-folder'`), numeric note (`'37'`), uppercase UUID note, note with non-v1 `folderId`, and note with non-v1 `conflictOf` quarantines all 5 without writing them locally while applying an unaffected valid folder and note in the same feed.
    - Attachment references (`matrix_images_test.dart`): invalid attachment ref (`'legacy-image-id'`), corrupt local bytes, and dangling missing hashes stay surfaced in `unavailableBlobs` and block only the referencing note while healthy notes push.
- **A17 (metadata-first attachment sync)**: `NoteRepository.cloudAttachmentMetadata()` reads `(hash, mime, size, hasData)` and dangling `note_attachments` without reading `data`; `_syncBlobs` calls `attachmentBytes` only when `needsUpload && local.hasData`, resumes from `state.partial[hash]` in 96 KiB chunks, verifies SHA-256 on upload and download, and surfaces missing/corrupt/failed transfers in `unavailableBlobs`.
- **A18/H003 and A19**: untouched (no automatic deletion or blob storage changes).

## Verification results

Baseline at `8d3a172`:
- `flutter analyze --no-pub` reported 1 warning (`unnecessary_non_null_assertion` at `lib/sync/cloud/cloud_sync_engine.dart:245:43`).
- `flutter test --no-pub test/sync/cloud test/data`: 157 passed (with loopback proxy unset; default sandbox `HTTP_PROXY`/`HTTPS_PROXY` caused HTTP 403 on Flutter's internal loopback WebSocket until `NO_PROXY=127.0.0.1,localhost http_proxy= https_proxy= HTTP_PROXY= HTTPS_PROXY=` was set).
- During candidate verification, a new test caught a bug in Sol's `RegExp(r'[\x00\uD800-\uDFFF]', unicode: true)` where unpaired UTF-16 surrogates were not matched; replaced with `_hasUnrepresentableCodeUnit`.

Final checks on code checkpoint `efaf7a43ad98d3b44d60631576ca9f289493cb72` (Environment: Linux x86_64, Flutter/Dart at `/home/mmoptibuilds/development/flutter/bin`, `XDG_CONFIG_HOME=/tmp/flutter-config`, synthetic data only, loopback proxy disabled via `NO_PROXY=127.0.0.1,localhost http_proxy= https_proxy= HTTP_PROXY= HTTPS_PROXY=`):

- `flutter pub get --enforce-lockfile` — exit 0.
- `dart format --output=none --set-exit-if-changed lib test tool` — exit 0 (255 files, 0 changed).
- `flutter analyze --no-pub` — exit 0 (`No issues found!`).
- `flutter test --no-pub test/sync/cloud test/data` — exit 0 (162 passed, 0 failed, 0 skipped).
- `flutter test --no-pub` (with `/home/mmoptibuilds/development/flutter/bin` on `PATH` for `test/tool/` subprocesses) — exit 0 (1769 passed, 7 skipped, 0 failed).
- `git diff --check e9e1b4d` — exit 0.

## Skipped checks and remaining risks

Skipped checks (7 environment-gated tests in `flutter test --no-pub`):
- `test/android/backup_config_test.dart`: merged release manifest check (`Skip: no release build output; run a release build`).
- `test/live/cloud_latency_test.dart`, `cloud_live_test.dart`, `cloud_manual_smoke_test.dart`, `cloud_scenario_test.dart` (4 tests): `Skip: Set CLOUD_LIVE_URL to run against the isolated test Worker.`
- `test/perf/seed_datasets_test.dart`: `Skip: set NOTES_PERF_SEED_DIR to an empty directory`.
- `test/private/verify_private_import_test.dart`: `Skip: no .json backup in private/ and NOTES_PRIVATE_BACKUP not set`.
- Also not run in this assignment: Worker `server/sync` checks (no server changes), live Worker integration tests, Android/Linux release builds, and UI/device checks.

Remaining risks and next steps:
- Rows deferred via `cloud.push_issue.*` (e.g. legacy non-v1 IDs or repeated conflicts) remain local and keep `cloud.push_seq` behind their sequence until repaired, deleted, or resolved; `A18/H003` and `A19` UI/lifecycle follow-ups remain with the coordinator/next slice.
- Next action: independent reviewer verification on `codex/v133-engine` (checking `efaf7a43ad98d3b44d60631576ca9f289493cb72` / handover commit) and optional `CLOUD_LIVE_URL` integration testing against the isolated test Worker before merge.
