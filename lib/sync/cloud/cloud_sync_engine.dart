import 'dart:convert';
import 'dart:typed_data';

import '../../core/ids.dart';
import '../../core/version_vector.dart';
import '../../data/models.dart';
import '../../data/note_repository.dart';
import '../merge.dart' show ClockSkewException, RemoteApplier;
import '../three_way.dart';
import 'cloud_api.dart';
import 'record_digest.dart';

class CloudSyncProgress {
  const CloudSyncProgress({this.uploaded = 0, this.total = 0});
  final int uploaded, total;
}

/// Pulls and pushes revisioned cloud rows. Each server page and push batch is
/// committed locally in its own SQLite transaction.
class CloudSyncEngine {
  CloudSyncEngine(this.repo, this.api, {int Function()? nowMs})
    : _now = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch);
  final NoteRepository repo;
  final CloudApi api;
  final int Function() _now;

  /// True while this engine writes cloud rows into the local database, so the
  /// service does not treat those writes as new local edits.
  bool applyingRemote = false;
  CloudSyncProgress progress = const CloudSyncProgress();
  final Set<String> unavailableBlobs = {};
  final Set<String> oversizedAttachments = {};
  final _readyBlobs = <String>{};

  static const _issuePrefix = 'cloud.push_issue.';
  static const _oversized = 'oversized';
  static const _incompatible = 'incompatible';

  Set<String> get oversizedRows => {
    for (final row in repo.db.select(
      "SELECT key FROM local_meta WHERE key GLOB '$_issuePrefix*' AND value=?",
      [_oversized],
    ))
      (row['key'] as String).substring(_issuePrefix.length),
  };

  int get quarantinedRows =>
      repo.db
              .select(
                """SELECT
          (SELECT count(*) FROM quarantine WHERE peer_id='cloud') +
          (SELECT count(*) FROM local_meta
           WHERE key GLOB '$_issuePrefix*' AND value<>?) AS n""",
                [_oversized],
              )
              .single['n']
          as int;

  void _retainPushIssue(CloudPushItem item, String issue) {
    final key = '$_issuePrefix${item.kind}:${item.id}';
    if (repo.db.getMeta(key) != issue) repo.db.setMeta(key, issue);
  }

  // Called in the same transaction that records the accepted revision/digest.
  void _clearPushIssue(CloudPushItem item) => repo.db.execute(
    'DELETE FROM local_meta WHERE key=?',
    ['$_issuePrefix${item.kind}:${item.id}'],
  );

  /// The original stays in the repository and is picked up again from its
  /// current local sequence. Regular sync and first upload use the same rules.
  bool deferIncompatiblePush(CloudPushItem item) {
    final issue = _pushIssue(item);
    if (issue == null) return false;
    repo.db.transaction(() => _retainPushIssue(item, issue));
    return true;
  }

  String? _pushIssue(CloudPushItem item) {
    if (!isCloudV1Id(item.id) ||
        item.baseRev < 0 ||
        item.baseRev >= 2147483647 ||
        !_isV1Json(item.row)) {
      return _incompatible;
    }
    for (final field in ['folderId', 'conflictOf']) {
      final ref = item.row[field] as String?;
      if (ref != null && !isCloudV1Id(ref)) return _incompatible;
    }
    return cloudJsonSize(item.row) > cloudMaxPushRowBytes ? _oversized : null;
  }

  bool _cancelled = false;

  void cancel() => _cancelled = true;
  void resume() => _cancelled = false;

  void _checkActive() {
    if (_cancelled) {
      throw const CloudApiException(
        CloudErrorKind.network,
        'Cloud sync was paused.',
      );
    }
  }

  String? get libraryId => repo.db.getMeta('cloud.library_id');
  int get pullSeq => int.tryParse(repo.db.getMeta('cloud.pull_seq') ?? '') ?? 0;
  int get pushSeq => int.tryParse(repo.db.getMeta('cloud.push_seq') ?? '') ?? 0;

  Future<void> sync() async {
    _checkActive();
    final library = libraryId;
    if (library == null) {
      throw const CloudApiException(
        CloudErrorKind.libraryMissing,
        'No cloud library is linked.',
      );
    }
    final conflicts = <(String, String), int>{};
    final deferred = <(String, String)>{};
    do {
      await _pull(library);
      await _syncBlobs();
    } while (!await _push(library, conflicts, deferred));
  }

  Future<void> _syncBlobs() async {
    _readyBlobs.clear();
    unavailableBlobs.clear();
    oversizedAttachments.clear();
    var downloadedBytes = 0;
    final candidates = repo.cloudAttachmentMetadata().where((local) {
      if (!_blobHash.hasMatch(local.hash) || local.hash.length != 64) {
        unavailableBlobs.add(local.hash);
        return false;
      }
      if (local.size > 20 * 1024 * 1024) {
        oversizedAttachments.add(local.hash);
        return false;
      }
      return true;
    }).toList();
    for (var i = 0; i < candidates.length; i += 100) {
      final group = candidates.skip(i).take(100).toList();
      final state = await api.checkBlobs([
        for (final local in group) local.hash,
      ]);
      _checkActive();
      for (final local in group) {
        final hash = local.hash;
        final needsUpload =
            state.missing.contains(hash) || state.partial.containsKey(hash);
        try {
          if (needsUpload && local.hasData) {
            await _uploadBlob(
              hash,
              local.mime,
              local.size,
              state.partial[hash],
            );
          } else if (needsUpload) {
            unavailableBlobs.add(hash);
            continue;
          } else if (!local.hasData) {
            downloadedBytes += await _downloadBlob(hash, downloadedBytes);
          }
          _readyBlobs.add(hash);
        } on CloudApiException catch (e) {
          _checkActive();
          if (e.kind != CloudErrorKind.notFound &&
              e.kind != CloudErrorKind.malformed) {
            rethrow;
          }
          unavailableBlobs.add(hash);
        } on FormatException {
          unavailableBlobs.add(hash);
        }
      }
    }
  }

  Future<void> _uploadBlob(
    String hash,
    String mime,
    int size,
    int? partial,
  ) async {
    final data = repo.attachmentBytes(hash);
    var offset = partial ?? 0;
    if (data == null ||
        data.length != size ||
        sha256Hex(data) != hash ||
        offset < 0 ||
        (partial != null && offset >= size)) {
      throw const FormatException('Invalid local attachment or upload offset.');
    }
    do {
      final end = (offset + 96 * 1024).clamp(0, size);
      final next = await api.putBlobChunk(
        hash,
        offset,
        size,
        mime,
        Uint8List.sublistView(data, offset, end),
      );
      _checkActive();
      if ((next <= offset && next < size) || next > size) {
        throw const FormatException('Attachment upload offset is invalid.');
      }
      offset = next;
    } while (offset < size);
  }

  Future<int> _downloadBlob(String hash, int alreadyDownloaded) async {
    var offset = 0;
    int? size;
    String? mime;
    final builder = BytesBuilder();
    while (true) {
      final part = await api.getBlobChunk(hash, offset);
      _checkActive();
      size ??= part.size;
      mime ??= part.mime;
      if (size != part.size ||
          part.offset != offset ||
          part.data.isEmpty && !part.complete ||
          size < 0 ||
          size > 20 * 1024 * 1024 ||
          part.data.length > size - offset ||
          alreadyDownloaded + offset + part.data.length > 200 * 1024 * 1024) {
        throw const FormatException('Cloud attachment data is malformed.');
      }
      builder.add(part.data);
      offset += part.data.length;
      if (part.complete) break;
    }
    if (offset != size) {
      throw const FormatException('Cloud attachment length does not match.');
    }
    applyingRemote = true;
    try {
      repo.storeCloudAttachment(hash, mime, builder.takeBytes());
    } finally {
      applyingRemote = false;
    }
    return offset;
  }

  Future<void> _pull(String library) async {
    _retryQuarantine();
    var cursor = pullSeq;
    var pages = 0;
    while (true) {
      if (++pages > 10000) {
        throw const CloudApiException(
          CloudErrorKind.malformed,
          'Cloud returned too many change pages.',
        );
      }
      final page = await api.changes(library, cursor);
      _checkActive();
      if (page.libraryId != library) {
        throw const CloudApiException(
          CloudErrorKind.libraryMismatch,
          'The linked cloud library has changed.',
        );
      }
      if (page.next < cursor ||
          page.rows.length > 100 ||
          page.head < cursor ||
          page.head < page.next) {
        throw const CloudApiException(
          CloudErrorKind.malformed,
          'Cloud returned an inconsistent change page.',
        );
      }
      final ids = <String>{};
      var previousSeq = cursor;
      for (final remote in page.rows) {
        if (remote.seq <= previousSeq ||
            !ids.add('${remote.kind}:${remote.id}')) {
          throw const CloudApiException(
            CloudErrorKind.malformed,
            'Cloud returned an invalid change page.',
          );
        }
        previousSeq = remote.seq;
      }
      if ((page.rows.isNotEmpty && page.next != previousSeq) ||
          (page.rows.isEmpty && (page.more || page.head > cursor)) ||
          (page.more && page.next >= page.head)) {
        throw const CloudApiException(
          CloudErrorKind.malformed,
          'Cloud returned an inconsistent change cursor.',
        );
      }
      applyingRemote = true;
      try {
        repo.db.transaction(() {
          for (final remote in page.rows) {
            Object? failure;
            try {
              repo.db.savepoint(() => _apply(remote));
            } on ClockSkewException {
              throw _clockError;
            } on FormatException catch (e) {
              failure = e;
            } on TypeError catch (e) {
              failure = e;
            }
            if (failure == null) {
              _deleteQuarantineFor(remote);
            } else {
              _retainRemoteIssue(remote.toJson(), failure);
            }
            cursor = remote.seq;
          }
          repo.db.setMeta('cloud.pull_seq', '$cursor');
        });
      } finally {
        applyingRemote = false;
      }
      if (!page.more) break;
      cursor = page.next;
    }
  }

  static const _clockError = CloudApiException(
    CloudErrorKind.malformed,
    "This device's or another device's clock looks wrong. Cloud sync stopped.",
  );

  void _retryQuarantine() {
    final rows = repo.db.select(
      "SELECT raw FROM quarantine WHERE peer_id='cloud' ORDER BY id",
    );
    applyingRemote = true;
    try {
      for (final entry in rows) {
        try {
          final decoded = jsonDecode(entry['raw'] as String);
          if (decoded is! Map<String, Object?>) continue;
          final remote = CloudRecord.fromJson(decoded);
          repo.db.transaction(() {
            _apply(remote);
            _deleteQuarantineFor(remote);
          });
        } on ClockSkewException {
          throw _clockError;
        } on FormatException {
          // Retain the evidence for a later retry.
        } on TypeError {
          // A row written by a different client may have unreadable fields.
        }
      }
    } finally {
      applyingRemote = false;
    }
  }

  void _deleteQuarantineFor(CloudRecord remote) {
    repo.db.execute(
      r"""DELETE FROM quarantine WHERE peer_id='cloud' AND kind=? AND
         CASE WHEN json_valid(raw) THEN
           json_extract(raw,'$.id')=? AND
           (typeof(json_extract(raw,'$.seq'))!='integer' OR json_extract(raw,'$.seq')<=?)
         ELSE 0 END""",
      [remote.kind, remote.id, remote.seq],
    );
  }

  void _retainRemoteIssue(Map<String, Object?> evidence, Object failure) {
    final raw = jsonEncode(evidence);
    final kind = evidence['kind'] as String;
    if (repo.db.select(
      "SELECT 1 FROM quarantine WHERE peer_id='cloud' AND kind=? AND raw=?",
      [kind, raw],
    ).isNotEmpty) {
      return;
    }
    final remote = CloudRecord.fromJson(evidence);
    if (isCloudV1Id(remote.id) && remote.seq > 0) {
      _deleteQuarantineFor(remote);
    }
    final count =
        repo.db
                .select(
                  "SELECT count(*) AS n FROM quarantine WHERE peer_id='cloud'",
                )
                .single['n']
            as int;
    if (count >= 100 || utf8.encode(raw).length > cloudMaxRequestBytes) {
      throw const CloudApiException(
        CloudErrorKind.malformed,
        'Cloud sync could not retain another unreadable record. '
        'The page will be retried. Check for a Notes update.',
      );
    }
    repo.db.execute(
      'INSERT INTO quarantine(peer_id,kind,received_at,reason,raw) VALUES(?,?,?,?,?)',
      ['cloud', kind, _now(), failure.runtimeType.toString(), raw],
    );
  }

  Set<(String, String)> _unreadableRecords() => {
    for (final row in repo.db.select(r"""SELECT kind, CASE WHEN json_valid(raw)
          THEN json_extract(raw,'$.id') END AS record_id
         FROM quarantine WHERE peer_id='cloud'"""))
      if (row['record_id'] case final String id) (row['kind'] as String, id),
  };

  Future<void> _applyConflicts(
    String library,
    List<CloudPushItem> sent,
    List<Map<String, Object?>> rows,
    Map<(String, String), int> attempts,
    Set<(String, String)> deferred,
  ) async {
    const invalid = CloudApiException(
      CloudErrorKind.malformed,
      'Cloud returned an invalid conflict response.',
    );
    if (rows.isEmpty || rows.length > sent.length) throw invalid;
    final sentByKey = {for (final item in sent) (item.kind, item.id): item};
    final keys = <(String, String)>[];
    final seen = <(String, String)>{};
    for (final row in rows) {
      final kind = row['kind'];
      final id = row['id'];
      if (kind is! String || id is! String) throw invalid;
      final key = (kind, id);
      if (!sentByKey.containsKey(key) || !seen.add(key)) throw invalid;
      keys.add(key);
    }
    final head = await api.head();
    _checkActive();
    if (head['libraryId'] == null) {
      throw const CloudApiException(
        CloudErrorKind.libraryMissing,
        'The linked cloud library is missing.',
      );
    }
    if (head['libraryId'] != library) {
      throw const CloudApiException(
        CloudErrorKind.libraryMismatch,
        'Cloud library changed.',
      );
    }
    applyingRemote = true;
    try {
      repo.db.transaction(() {
        // Roll back earlier merges and missing-row resets when a member
        // cannot be applied. Retain the failed input outside the savepoint.
        var index = 0;
        try {
          repo.db.savepoint(() {
            for (final row in rows) {
              final (kind, id) = keys[index];
              if (row['missing'] == true) {
                repo.db.execute(
                  'DELETE FROM cloud_notes WHERE kind=? AND id=?',
                  [kind, id],
                );
              } else {
                final remote = CloudRecord.fromJson(row);
                _apply(remote);
                _deleteQuarantineFor(remote);
              }
              index++;
            }
          });
        } on ClockSkewException {
          throw _clockError;
        } on FormatException catch (e) {
          _retainRemoteIssue(rows[index], e);
          return;
        } on TypeError catch (e) {
          _retainRemoteIssue(rows[index], e);
          return;
        }
        for (var i = 0; i < keys.length; i++) {
          final key = keys[i];
          final count = attempts.update(key, (n) => n + 1, ifAbsent: () => 1);
          if (count >= 5) {
            _retainPushIssue(
              sentByKey[key]!,
              'conflict\n${jsonEncode(rows[i])}',
            );
            deferred.add(key);
          }
        }
        // Only the ordered change feed advances the pull cursor.
      });
    } finally {
      applyingRemote = false;
    }
  }

  void _apply(CloudRecord remote) {
    if ((remote.kind != 'note' && remote.kind != 'folder') ||
        remote.id != remote.row['id'] ||
        !isCloudV1Id(remote.id) ||
        remote.rev < 1 ||
        remote.rev > 2147483647 ||
        remote.seq < 1 ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(remote.digest) ||
        recordDigest(remote.row) != remote.digest) {
      throw const FormatException('Invalid row identity or digest.');
    }
    final saved = repo.db.select(
      'SELECT rev,digest FROM cloud_notes WHERE kind=? AND id=?',
      [remote.kind, remote.id],
    );
    if (saved.isNotEmpty) {
      final revision = saved.single['rev'] as int;
      if (remote.rev < revision ||
          (remote.rev == revision && remote.digest == saved.single['digest'])) {
        return; // An earlier feed row or an already applied conflict replay.
      }
      if (remote.rev == revision) {
        throw const FormatException('Cloud revision has inconsistent digests.');
      }
    }
    if (remote.kind == 'folder') {
      final record = FolderRecord.fromJson(remote.row);
      _checkSkew([record.nameHlc, record.deletedHlc]);
      repo.db.clock
        ..observe(record.nameHlc)
        ..observe(record.deletedHlc);
      RemoteApplier(repo).applyFolder(record);
      _saveCloud(remote, baseTitle: record.name);
      return;
    }
    final record = NoteRecord.fromJson(remote.row);
    if ((record.folderId != null && !isCloudV1Id(record.folderId!)) ||
        (record.conflictOf != null && !isCloudV1Id(record.conflictOf!))) {
      throw const FormatException('Invalid note reference identity.');
    }
    final stamps = [
      record.contentHlc,
      record.pinnedHlc,
      record.archivedHlc,
      record.folderHlc,
      record.trashedHlc,
      record.conflictHlc,
    ];
    _checkSkew(stamps);
    for (final h in stamps) {
      repo.db.clock.observe(h);
    }
    final local = repo.getRecord(record.id);
    if (local == null) {
      RemoteApplier(repo).applyNote(record);
    } else {
      final baseRow = repo.db.select(
        "SELECT base_title,base_body,base_vv FROM cloud_notes WHERE kind='note' AND id=?",
        [record.id],
      );
      MergeBase? base;
      if (baseRow.isNotEmpty && baseRow.first['base_vv'] != null) {
        base = MergeBase(
          title: baseRow.first['base_title'] as String,
          body: baseRow.first['base_body'] as String,
          contentVv: VersionVector.decode(baseRow.first['base_vv'] as String),
        );
      }
      final merged = mergeNotesThreeWay(
        local,
        record,
        base: base,
        node: repo.db.deviceId,
        now: repo.db.clock.now(),
      );
      repo.db.transaction(() {
        if (merged.conflictLoser case final loser?) {
          repo.insertConflictCopyIfAbsent(loser);
        }
        if (recordDigest(local) != recordDigest(merged.merged)) {
          repo.writeRecord(merged.merged);
        }
      });
    }
    _saveCloud(
      remote,
      baseTitle: record.title,
      baseBody: record.body,
      baseVv: record.contentVv.encode(),
      baseHlc: record.contentHlc.encode(),
    );
  }

  void _checkSkew(Iterable<dynamic> stamps) {
    final latest = stamps
        .map((h) => h.millis as int)
        .reduce((a, b) => a > b ? a : b);
    final skew = latest - _now();
    if (skew > const Duration(days: 2).inMilliseconds) {
      throw ClockSkewException(Duration(milliseconds: skew));
    }
  }

  void _saveCloud(
    CloudRecord r, {
    String? baseTitle,
    String? baseBody,
    String? baseVv,
    String? baseHlc,
  }) {
    repo.db.execute(
      '''INSERT INTO cloud_notes(kind,id,rev,digest,base_title,base_body,base_vv,base_hlc) VALUES(?,?,?,?,?,?,?,?)
      ON CONFLICT(kind,id) DO UPDATE SET rev=excluded.rev,digest=excluded.digest,base_title=excluded.base_title,base_body=excluded.base_body,base_vv=excluded.base_vv,base_hlc=excluded.base_hlc''',
      [r.kind, r.id, r.rev, r.digest, baseTitle, baseBody, baseVv, baseHlc],
    );
  }

  /// Returns false after a conflict so the next scan reads the current local
  /// rows, including merges and edits made while the rejected push was in flight.
  Future<bool> _push(
    String library,
    Map<(String, String), int> attempts,
    Set<(String, String)> deferred,
  ) async {
    var cursor = pushSeq;
    var scanCursor = cursor;
    var cursorBlocked = false;
    final unreadable = _unreadableRecords();
    final stamp = _now();
    String batchId(int seq) => '${repo.db.deviceId}-$stamp-$seq';
    while (true) {
      final candidates = repo.cloudRecordsSince(scanCursor, limit: 300);
      if (candidates.isEmpty) break;
      final completed = <int>{};
      final folders = <CloudPushCandidate>[];
      final notes = <CloudPushCandidate>[];
      for (final candidate in candidates) {
        final kind = candidate.kind;
        final row = cloudRecordJson(candidate.record);
        final id = row['id'] as String;
        if (unreadable.contains((kind, id)) || deferred.contains((kind, id))) {
          continue;
        }
        final item = pendingPush(kind, row);
        if (item == null) {
          completed.add(candidate.seq);
          continue;
        }
        if (deferIncompatiblePush(item) ||
            (kind == 'note' && !_attachmentsReady(id))) {
          continue;
        }
        (kind == 'folder' ? folders : notes).add((
          seq: candidate.seq,
          item: item,
        ));
      }
      for (final eligible in [folders, notes]) {
        for (final batch in cloudPushBatches(library, batchId, eligible)) {
          if (!await _sendBatch(
            library,
            batch,
            batchId,
            completed,
            attempts,
            deferred,
          )) {
            return false;
          }
        }
      }
      for (final candidate in candidates) {
        if (!completed.contains(candidate.seq)) cursorBlocked = true;
        if (!cursorBlocked) cursor = candidate.seq;
      }
      // This cursor describes the scanned snapshot. A failure pins it even
      // when later batches succeed. Edits during I/O receive higher sequences.
      repo.db.transaction(() => repo.db.setMeta('cloud.push_seq', '$cursor'));
      if (candidates.length < 300) break;
      scanCursor = candidates.last.seq;
    }
    return true;
  }

  CloudPushItem? pendingPush(String kind, Map<String, Object?> row) {
    final id = row['id'] as String;
    final digest = recordDigest(row);
    final old = repo.db.select(
      'SELECT rev,digest FROM cloud_notes WHERE kind=? AND id=?',
      [kind, id],
    );
    final item = CloudPushItem(
      kind,
      id,
      old.isEmpty ? 0 : old.single['rev'] as int,
      digest,
      row,
    );
    if (old.isNotEmpty && old.single['digest'] == digest) {
      if (repo.db.getMeta('$_issuePrefix$kind:$id') != null) {
        repo.db.transaction(() => _clearPushIssue(item));
      }
      return null;
    }
    return item;
  }

  bool _attachmentsReady(String id) {
    var ready = true;
    for (final row in repo.db.select(
      'SELECT hash FROM note_attachments WHERE note_id=?',
      [id],
    )) {
      final hash = row['hash'] as String;
      if (!_readyBlobs.contains(hash) && !oversizedAttachments.contains(hash)) {
        unavailableBlobs.add(hash);
        ready = false;
      }
    }
    return ready;
  }

  Future<bool> _sendBatch(
    String library,
    CloudPushBatch batch,
    String Function(int) batchId,
    Set<int> completed,
    Map<(String, String), int> attempts,
    Set<(String, String)> deferred, {
    bool applyConflicts = true,
  }) async {
    final items = [for (final row in batch.rows) row.item];
    late final List<CloudPushResult> results;
    try {
      results = await api.push(library, batch.id, items);
      _checkActive();
    } on CloudApiException catch (e) {
      _checkActive();
      if (e.kind == CloudErrorKind.conflict) {
        if (!applyConflicts) rethrow;
        await _applyConflicts(
          library,
          items,
          e.currentRows,
          attempts,
          deferred,
        );
        return false;
      }
      if (e.kind != CloudErrorKind.pushRowTooLarge &&
          e.kind != CloudErrorKind.pushRowRejected) {
        rethrow;
      }
      if (items.length == 1) {
        final item = items.single;
        repo.db.transaction(
          () => _retainPushIssue(
            item,
            e.kind == CloudErrorKind.pushRowTooLarge
                ? _oversized
                : _incompatible,
          ),
        );
        deferred.add((item.kind, item.id));
        return true;
      }
      // The Worker rejected the whole group before writing. Split only on
      // explicit row rejections so ordinary request failures keep their backoff.
      final middle = batch.rows.length ~/ 2;
      for (final half in [
        batch.rows.sublist(0, middle),
        batch.rows.sublist(middle),
      ]) {
        final split = (id: batchId(half.first.seq), rows: half);
        if (!await _sendBatch(
          library,
          split,
          batchId,
          completed,
          attempts,
          deferred,
          applyConflicts: applyConflicts,
        )) {
          return false;
        }
      }
      return true;
    }
    savePushResults(items, results);
    completed.addAll(batch.rows.map((row) => row.seq));
    return true;
  }

  /// Pushes one first-upload batch through the same row isolation and durable
  /// issue handling used by regular sync. Upload conflicts abort without
  /// applying remote rows to the local library.
  Future<Set<int>> sendUploadBatch(
    String library,
    CloudPushBatch batch,
    String Function(int) batchId,
  ) async {
    final completed = <int>{};
    await _sendBatch(
      library,
      batch,
      batchId,
      completed,
      <(String, String), int>{},
      <(String, String)>{},
      applyConflicts: false,
    );
    return completed;
  }

  void savePushResults(
    List<CloudPushItem> items,
    List<CloudPushResult> results,
  ) {
    final pending = {for (final item in items) (item.kind, item.id): item};
    repo.db.transaction(() {
      for (final result in results) {
        final item = pending.remove((result.kind, result.id));
        if (item == null ||
            result.rev < 1 ||
            result.rev > 2147483647 ||
            result.seq < 1) {
          throw _invalidPushResults;
        }
        final row = item.row;
        final isNote = item.kind == 'note';
        _saveCloud(
          CloudRecord(
            kind: result.kind,
            id: result.id,
            rev: result.rev,
            seq: result.seq,
            digest: item.digest,
            row: row,
          ),
          baseTitle: row[isNote ? 'title' : 'name'] as String,
          baseBody: isNote ? row['body'] as String : null,
          baseVv: isNote ? jsonEncode(row['contentVv']) : null,
          baseHlc: isNote ? row['contentHlc'] as String : null,
        );
        _clearPushIssue(item);
      }
      if (pending.isNotEmpty) throw _invalidPushResults;
    });
  }

  static const _invalidPushResults = CloudApiException(
    CloudErrorKind.malformed,
    'Cloud returned incomplete or invalid push results.',
  );
}

typedef CloudPushCandidate = ({int seq, CloudPushItem item});
typedef CloudPushBatch = ({String id, List<CloudPushCandidate> rows});

Map<String, Object?> cloudRecordJson(Object record) => switch (record) {
  NoteRecord note => note.toJson(),
  FolderRecord folder => folder.toJson(),
  _ => throw StateError('Unexpected local cloud record.'),
};

/// Measures the empty request envelope, each encoded row envelope, and the
/// separators between them. The batch ID is the one sent on the wire.
Iterable<CloudPushBatch> cloudPushBatches(
  String library,
  String Function(int) batchId,
  List<CloudPushCandidate> candidates,
) sync* {
  var id = '';
  var rows = <CloudPushCandidate>[];
  var bytes = 0;
  for (final candidate in candidates) {
    final size = cloudJsonSize(candidate.item.toJson());
    if (rows.isNotEmpty &&
        (rows.length == cloudMaxPushRows ||
            bytes + size + 1 > cloudMaxRequestBytes)) {
      yield (id: id, rows: rows);
      rows = [];
    }
    if (rows.isEmpty) {
      id = batchId(candidate.seq);
      bytes = cloudJsonSize(cloudPushBody(library, id, const []));
    } else {
      bytes++; // comma
    }
    if (bytes + size > cloudMaxRequestBytes) {
      throw const CloudApiException(
        CloudErrorKind.malformed,
        'A cloud push request exceeds the size limit.',
      );
    }
    rows.add(candidate);
    bytes += size;
  }
  if (rows.isNotEmpty) yield (id: id, rows: rows);
}

final _blobHash = RegExp(r'^[0-9a-f]{64}$');

bool _hasUnrepresentableCodeUnit(String text) {
  final units = text.codeUnits;
  for (var i = 0; i < units.length; i++) {
    final unit = units[i];
    if (unit == 0) return true;
    if (unit >= 0xD800 && unit <= 0xDBFF) {
      if (i + 1 >= units.length) return true;
      final next = units[i + 1];
      if (next < 0xDC00 || next > 0xDFFF) return true;
      i++;
    } else if (unit >= 0xDC00 && unit <= 0xDFFF) {
      return true;
    }
  }
  return false;
}

// JavaScript must round-trip the values exactly and Postgres JSONB does not
// accept NUL or unpaired surrogates, even when escaped in the request.
bool _isV1Json(Object? value) => switch (value) {
  null || bool() => true,
  String text => !_hasUnrepresentableCodeUnit(text),
  int number => number >= -9007199254740991 && number <= 9007199254740991,
  Map<String, Object?> map => map.entries.every(
    (entry) => _isV1Json(entry.key) && _isV1Json(entry.value),
  ),
  _ => false,
};
