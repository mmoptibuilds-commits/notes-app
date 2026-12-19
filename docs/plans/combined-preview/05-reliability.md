# Saves, recovery and live editing

## Report what reached each destination

Keep separate states for unsaved edits, a durable recovery draft, a committed local note and delivery to each destination. In `lib/ui/editor/editor_session.dart`, mark local success only after the repository transaction commits. Preserve retries and closed-editor handoffs. If even draft storage fails, keep the editor open with Retry and a way to copy the text. A crash before any durable write can lose typing. Test disk full, busy database, pause, close and restart in `test/ui/editor/editor_session_test.dart`.

[CloudService.syncNow](https://github.com/mmoptibuilds-commits/notes-app/blob/a711a79c74c06875f39de8a49aac9028cea69d25/lib/sync/cloud/cloud_service.dart#L1426-L1576) can finish normally after a skip, partial transfer or handled error. `lib/ui/sync/cloud_screen.dart` supplies “Up to date” on normal return. Return a typed outcome for the run covering each request, including a queued follow-up. Separate last attempt from last complete sync. Show pending counts, blocked items and a specific recovery action. In `sync_screen.dart`, count failed and skipped peers, quarantine and missing attachments even when one peer succeeds. LAN acknowledges rows before exchanging images. Never infer complete delivery from that cursor. Test sign-out, retries, mid-run edits, mixed peer results and a dropped image transfer.

## Close the attachment gap

`editor_screen.dart` admits 25 MiB, cloud accepts 20 MiB and `lib/sync/protocol.dart` allows 64 MiB on LAN. [The readiness check](https://github.com/mmoptibuilds-commits/notes-app/blob/a711a79c74c06875f39de8a49aac9028cea69d25/lib/sync/cloud/cloud_sync_engine.dart#L706-L720) exempts oversized blobs. Initial upload also filters bytes independently of notes. Share one dependency check across setup, resume and incremental push. Keep local originals, explain the limit before insertion and offer a smaller replacement. Durably defer affected notes, continue unrelated rows and retry after repair. Find already-published dangling references by hash even when row digests match. Recover from another device or backup where possible. Test each boundary at, above and below the limit, plus the 180 KiB serialized row cap, using `test/sync/cloud/cloud_service_test.dart` and Worker fixtures. Verify bytes on a clean second device.

## Make history recoverable

For H017, apply the [history gates](../../ROADMAP.md#release-sequence) before implementation. Investigate immutable revisions linked to the note, parent revisions, originating device, operation range, canonical title/body and attachment hashes. Capture meaningful edit groups and both sides before merge, replacement or restore. Append migrations in `lib/data/migrations.dart`. Save revisions, outgoing changes and current state together through `NoteRepository`. Preview a revision and restore as a new edit or separate note. Keep the previous head recoverable. Synchronize history separately from the current record.

Measure the latest 30 revisions versus 30 days on large, image-heavy libraries. Specify retention, storage and replay limits before enabling pruning. Protect pending operations, offline bases, drafts, tombstones and referenced blobs. `collectUnusedAttachments` checks only current note links. Block destructive cleanup until history, replay and restoration pass across devices.

## Merge in the open editor

`lib/sync/three_way.dart` combines compatible line edits with a shared base. Overlap can produce a conflict copy. First refresh clean open sessions without writing back. Preserve selection, scroll and composition. Retain Review edits for unresolved changes.

For H067, compare operational transformation with a sequence CRDT using identical Quill fixtures. Require stable operation IDs, causal dependencies, deterministic same-position ordering, durable offline queues, duplicate suppression and snapshot recovery after a sequence gap. Apply remote changes through the session, transform cursors and local undo, and defer interference with IME composition. Keep named, colored presence ephemeral. Benchmark 1–3 second visible updates across up to five owner devices against actual free-tier cost. Preserve catch-up polling if faster delivery exceeds budget. Keep Linux syncing while minimized. For H065, test battery-aware Android scheduling, process death and resume. Show queued changes when offline. Background timing is best effort.

Version the Worker protocol before accepting new writes. Reject incompatible writers server-side while retaining local edits for upgrade and replay. LAN peers checking only identity cannot safely exchange new operations. Preserve LAN through this preview and reconcile outstanding rows, quarantines and missing images per peer. Export unresolved records intact for a tested recovery reader. Never clear queues on unlink. Exercise simultaneous typing, formatting, checklist moves, embeds, edit versus delete, offline restarts, reordered delivery and old clients. Require identical canonical documents and hashes after replay, no duplicated operations and retrievable alternatives for ambiguities. Block rollout if a stale client can overwrite richer data. Practice disabling live transport while preserving the outbox and local editing.

## Verify backups by restoring them

`lib/importer/notes_export.dart` omits missing bytes and pending drafts. `lib/ui/data/data_screen.dart` rejects imports above 300 MiB. Reuse the editor save barrier briefly to capture a consistent snapshot. Check all referenced hashes. Block a complete-backup claim on unresolved gaps. Include history and recovery data in a versioned format, exclude credentials and keep readable JSON explicit. Benchmark memory and prevent creation of archives the restore path cannot read.

For H077/H080, use a reviewed authenticated encryption library with password-based key derivation, fresh salt and nonces, and versioned parameters. Test recovery on a fresh installation with only the file and passphrase. Protect unattended key material in platform secure storage. Skip visibly if unavailable. Offer daily or weekly backups to a chosen folder, catch up missed runs and show the last verified time. Write a new file, reopen, authenticate, parse and compare before rotating to seven verified copies. Never overwrite the last good file on failure.

Retain Notes JSON and supported unencrypted Notebook imports. Extend `notes_restore.dart` for preview and transactional merge. Recheck the preview against current data before commit. Recover drafts into review and never replay a different installation’s device identity or sync cursors. Preserve the pre-restore snapshot. Test wrong passwords, truncation, revoked folder access, interruption, repeat imports and rollback in `test/importer/notes_restore_test.dart` plus new archive tests.

## Isolate private deployment

Keep reusable Worker code and synthetic contract tests public. Keep existing installations and explicitly configured private releases working. Remove the implicit owner endpoint from generic builds in `lib/sync/cloud/cloud_config.dart`. Test absent and empty overrides. Require explicit private configuration and separate test credentials. The Worker can read synced JSON. Backup encryption does not change that.
