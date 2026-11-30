import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:notes/data/editor_draft.dart';
import 'package:notes/data/note_repository.dart';
import 'package:notes/sync/cloud/cloud_api.dart';
import 'package:notes/sync/cloud/cloud_service.dart';
import 'package:notes/sync/cloud/cloud_sync_engine.dart';
import 'package:notes/sync/cloud/record_digest.dart';

import '../../support/fake_cloud_server.dart';
import 'matrix2_support.dart';

void main() {
  test(
    'retryable first join pull honors Retry-After after a healthy head',
    () async {
      final sourceDb = matrixDb();
      final targetDb = matrixDb();
      addTearDown(sourceDb.close);
      addTearDown(targetDb.close);
      final source = NoteRepository(sourceDb);
      final target = NoteRepository(targetDb);
      source.createNote(title: 'synthetic join target', id: matrixId1);
      final server = FakeCloudServer();
      sourceDb.transaction(
        () => sourceDb.setMeta('cloud.library_id', server.libraryId),
      );
      await CloudSyncEngine(source, server).sync();
      cloneServerRowsTo(server, target);
      final dir = await matrixTempDir();
      addTearDown(() => dir.delete(recursive: true));
      var now = DateTime.utc(2026, 1, 1);
      final timers = <_MatrixTimer>[];
      final service = CloudService(
        repo: target,
        api: server,
        sessions: matrixSessions(),
        dataDir: dir.path,
        deviceName: 'Synthetic',
        loginLauncher: null,
        unavailable: false,
        clock: () => now,
        timerFactory: (duration, callback) {
          final timer = _MatrixTimer(duration, callback);
          timers.add(timer);
          return timer;
        },
        periodicTimerFactory: (duration, callback) {
          final timer = _MatrixTimer(duration, callback, periodic: true);
          timers.add(timer);
          return timer;
        },
      );
      addTearDown(service.dispose);
      final report = await service.inspectForJoin();
      server.failNextChangesRetryAfter = const Duration(seconds: 45);

      await service.join(report);

      expect(targetDb.getMeta('cloud.library_id'), server.libraryId);
      expect(targetDb.getMeta('cloud.pull_seq'), '0');
      final retry = timers.singleWhere(
        (timer) =>
            timer.isActive && timer.duration == const Duration(seconds: 45),
      );
      expect(service.status.needsAttention, isTrue);
      final changesAfterFailure = server.changesCalls;
      now = now.add(const Duration(seconds: 44));
      timers.singleWhere((timer) => timer.duration == cloudPollVisible).fire();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      expect(server.changesCalls, changesAfterFailure);
      expect(retry.isActive, isTrue);

      now = now.add(const Duration(seconds: 1));
      retry.fire();
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(targetDb.getMeta('cloud.pull_seq'), '1');
      expect(target.getNote(matrixId1)?.title, 'synthetic join target');
      expect(service.status.needsAttention, isFalse);
    },
  );

  test(
    're-link inspection Retry-After blocks confirmation without more requests',
    () async {
      final db = matrixDb();
      addTearDown(db.close);
      final repo = NoteRepository(db);
      repo.createNote(title: 'synthetic relink row', id: matrixId1);
      final server = FakeCloudServer();
      db.transaction(() {
        db.setMeta('cloud.library_id', server.libraryId);
        db.setMeta('cloud.enabled', 'on');
      });
      await CloudSyncEngine(repo, server).sync();
      server.libraryId = 'replacement-library';
      final dir = await matrixTempDir();
      addTearDown(() => dir.delete(recursive: true));
      final service = matrixService(
        repo: repo,
        api: server,
        sessions: matrixSessions(),
        dataDir: dir.path,
      );
      addTearDown(service.dispose);
      await service.start();
      expect(service.needsRelink, isTrue);
      final report = await service.inspectForRelink();
      expect(report.compatible, isTrue);

      server
        ..failStatusAtRequest = server.requestCount + 1
        ..failRetryAfter = '45';
      await expectLater(
        service.inspectForRelink(),
        throwsA(
          isA<CloudApiException>()
              .having((e) => e.kind, 'kind', CloudErrorKind.rateLimited)
              .having(
                (e) => e.retryAfter,
                'retryAfter',
                greaterThan(const Duration(seconds: 44)),
              ),
        ),
      );
      final callsAfterThrottle = server.requestCount;
      await expectLater(
        service.relink(report),
        throwsA(
          isA<CloudApiException>()
              .having((e) => e.kind, 'kind', CloudErrorKind.rateLimited)
              .having(
                (e) => e.retryAfter,
                'retryAfter',
                greaterThan(const Duration(seconds: 44)),
              ),
        ),
      );
      expect(server.requestCount, callsAfterThrottle);
      expect(db.getMeta('cloud.library_id'), 'test-library');
      expect(db.getMeta('cloud.library_mismatch'), 'on');
    },
  );

  test(
    're-link confirmation applies Retry-After to later inspection',
    () async {
      final db = matrixDb();
      addTearDown(db.close);
      final repo = NoteRepository(db);
      repo.createNote(title: 'synthetic relink row', id: matrixId1);
      final server = FakeCloudServer();
      db.transaction(() {
        db.setMeta('cloud.library_id', server.libraryId);
        db.setMeta('cloud.enabled', 'on');
      });
      await CloudSyncEngine(repo, server).sync();
      server.libraryId = 'replacement-library';
      final dir = await matrixTempDir();
      addTearDown(() => dir.delete(recursive: true));
      final service = matrixService(
        repo: repo,
        api: server,
        sessions: matrixSessions(),
        dataDir: dir.path,
      );
      addTearDown(service.dispose);
      await service.start();
      final report = await service.inspectForRelink();
      expect(report.compatible, isTrue);

      server
        ..failStatusAtRequest = server.requestCount + 1
        ..failRetryAfter = '45';
      await expectLater(
        service.relink(report),
        throwsA(
          isA<CloudApiException>()
              .having((e) => e.kind, 'kind', CloudErrorKind.rateLimited)
              .having(
                (e) => e.retryAfter,
                'retryAfter',
                greaterThan(const Duration(seconds: 44)),
              ),
        ),
      );
      final callsAfterThrottle = server.requestCount;
      await expectLater(
        service.inspectForRelink(),
        throwsA(
          isA<CloudApiException>()
              .having((e) => e.kind, 'kind', CloudErrorKind.rateLimited)
              .having(
                (e) => e.retryAfter,
                'retryAfter',
                greaterThan(const Duration(seconds: 44)),
              ),
        ),
      );
      expect(server.requestCount, callsAfterThrottle);
      expect(db.getMeta('cloud.library_id'), 'test-library');
    },
  );

  test(
    'join resets bookkeeping atomically when the saved link is stale',
    () async {
      final sourceDb = matrixDb();
      final targetDb = matrixDb();
      addTearDown(sourceDb.close);
      addTearDown(targetDb.close);
      final source = NoteRepository(sourceDb);
      final target = NoteRepository(targetDb);
      source.createNote(title: 'synthetic exact row', id: matrixId1);
      final server = FakeCloudServer();
      sourceDb.transaction(
        () => sourceDb.setMeta('cloud.library_id', server.libraryId),
      );
      await CloudSyncEngine(source, server).sync();
      cloneServerRowsTo(server, target);
      targetDb.transaction(() {
        targetDb.setMeta('cloud.library_id', 'stale-library');
        targetDb.setMeta('cloud.pull_seq', '91');
        targetDb.setMeta('cloud.push_seq', '73');
        targetDb.setMeta('cloud.enabled', 'on');
        targetDb.execute(
          '''INSERT INTO cloud_notes(kind,id,rev,digest,base_title)
           VALUES('note', ?, 9, 'stale-digest', 'stale base')''',
          [matrixId1],
        );
      });
      final dir = await matrixTempDir();
      addTearDown(() => dir.delete(recursive: true));
      final service = matrixService(
        repo: target,
        api: server,
        sessions: matrixSessions(),
        dataDir: dir.path,
      );
      addTearDown(service.dispose);
      final report = await service.inspectForJoin();
      expect(report.exact, isTrue);
      server.failNextChangesRetryAfter = const Duration(seconds: 45);

      await service.join(report);

      expect(targetDb.getMeta('cloud.library_id'), server.libraryId);
      expect(targetDb.getMeta('cloud.pull_seq'), '0');
      expect(targetDb.getMeta('cloud.push_seq'), '0');
      expect(targetDb.select('SELECT * FROM cloud_notes'), isEmpty);
    },
  );

  test(
    'compatible re-link replays pending edits and preserves editor drafts',
    () async {
      final db = matrixDb();
      addTearDown(db.close);
      final repo = NoteRepository(db);
      repo.createNote(title: 'agreed base', id: matrixId1);
      final server = FakeCloudServer();
      db.transaction(() {
        db.setMeta('cloud.library_id', server.libraryId);
        db.setMeta('cloud.enabled', 'on');
      });
      await CloudSyncEngine(repo, server).sync();
      final current = repo.getNote(matrixId1)!;
      repo.saveContent(
        matrixId1,
        title: 'pending local edit',
        body: jsonEncode([
          {'insert': 'pending local edit\n'},
        ]),
        base: current.contentVv,
      );
      repo.savePendingEditorDraft(
        const PendingEditorDraft(
          id: 'synthetic-draft',
          noteId: matrixId1,
          folderId: null,
          title: 'draft survives re-link',
          body: '[{"insert":"draft survives re-link\\n"}]',
          baseVv: '{}',
          updatedAt: matrixEpoch,
        ),
      );
      final oldLibrary = server.libraryId;
      server.libraryId = 'replacement-library';
      final dir = await matrixTempDir();
      addTearDown(() => dir.delete(recursive: true));
      final service = matrixService(
        repo: repo,
        api: server,
        sessions: matrixSessions(),
        dataDir: dir.path,
      );
      addTearDown(service.dispose);

      await service.start();
      expect(service.needsRelink, isTrue);
      expect(db.getMeta('cloud.library_id'), oldLibrary);
      final beforeCheck = fullDatabaseDump(db);
      final report = await service.inspectForRelink();
      expect(report.compatible, isTrue);
      expect(report.pendingEdits, 1);
      expect(fullDatabaseDump(db), beforeCheck);

      await service.relink(report);

      expect(db.getMeta('cloud.library_id'), 'replacement-library');
      expect(repo.getNote(matrixId1)?.title, 'pending local edit');
      expect(
        server.records['note:$matrixId1']?.row['title'],
        'pending local edit',
      );
      expect(server.records['note:$matrixId1']?.rev, 2);
      expect(repo.pendingEditorDrafts().single.title, 'draft survives re-link');
      expect(service.needsRelink, isFalse);
    },
  );

  test(
    'unsafe re-link is rejected without changing the local database',
    () async {
      final db = matrixDb();
      addTearDown(db.close);
      final repo = NoteRepository(db);
      repo.createNote(title: 'local base', id: matrixId1);
      final server = FakeCloudServer();
      db.transaction(() {
        db.setMeta('cloud.library_id', server.libraryId);
        db.setMeta('cloud.enabled', 'on');
      });
      await CloudSyncEngine(repo, server).sync();
      final prior = server.records['note:$matrixId1']!;
      final changedRow = {...prior.row, 'title': 'unrelated cloud version'};
      server
        ..libraryId = 'replacement-library'
        ..seq = prior.seq + 1
        ..records['note:$matrixId1'] = CloudRecord(
          kind: 'note',
          id: matrixId1,
          rev: prior.rev + 1,
          seq: prior.seq + 1,
          digest: recordDigest(changedRow),
          row: changedRow,
        );
      final dir = await matrixTempDir();
      addTearDown(() => dir.delete(recursive: true));
      final service = matrixService(
        repo: repo,
        api: server,
        sessions: matrixSessions(),
        dataDir: dir.path,
      );
      addTearDown(service.dispose);
      await service.start();
      final report = await service.inspectForRelink();
      expect(report.compatible, isFalse);
      final before = fullDatabaseDump(db);

      await expectLater(service.relink(report), throwsA(isA<StateError>()));

      expect(fullDatabaseDump(db), before);
      expect(db.getMeta('cloud.library_id'), 'test-library');
      expect(repo.getNote(matrixId1)?.title, 'local base');
      expect(
        server.records['note:$matrixId1']?.row['title'],
        'unrelated cloud version',
      );
    },
  );

  test(
    're-link rejects a report when the remote changes before confirmation',
    () async {
      final db = matrixDb();
      addTearDown(db.close);
      final repo = NoteRepository(db);
      repo.createNote(title: 'synthetic agreed row', id: matrixId1);
      final server = FakeCloudServer();
      db.transaction(() {
        db.setMeta('cloud.library_id', server.libraryId);
        db.setMeta('cloud.enabled', 'on');
      });
      await CloudSyncEngine(repo, server).sync();
      final oldLibraryId = server.libraryId;
      server.libraryId = 'replacement-library';
      final dir = await matrixTempDir();
      addTearDown(() => dir.delete(recursive: true));
      final service = matrixService(
        repo: repo,
        api: server,
        sessions: matrixSessions(),
        dataDir: dir.path,
      );
      addTearDown(service.dispose);
      await service.start();
      final report = await service.inspectForRelink();
      expect(report.compatible, isTrue);

      final original = server.records['note:$matrixId1']!;
      final changedRow = {...original.row, 'title': 'changed after inspection'};
      final changedSeq = original.seq + 1;
      server
        ..seq = changedSeq
        ..records['note:$matrixId1'] = CloudRecord(
          kind: 'note',
          id: matrixId1,
          rev: original.rev + 1,
          seq: changedSeq,
          digest: recordDigest(changedRow),
          row: changedRow,
        );
      final before = fullDatabaseDump(db);

      await expectLater(service.relink(report), throwsA(isA<StateError>()));

      expect(fullDatabaseDump(db), before);
      expect(db.getMeta('cloud.library_id'), oldLibraryId);
      expect(
        server.records['note:$matrixId1']?.row['title'],
        'changed after inspection',
      );
    },
  );

  test('matching copies join and stale reports are re-inspected', () async {
    final sourceDb = matrixDb();
    final peerDb = matrixDb();
    addTearDown(sourceDb.close);
    addTearDown(peerDb.close);
    final source = NoteRepository(sourceDb);
    final peer = NoteRepository(peerDb);
    source.createNote(title: 'synthetic', id: matrixId1);
    final server = FakeCloudServer();
    // A test library is linked explicitly, as production links it after init.
    sourceDb.transaction(
      () => sourceDb.setMeta('cloud.library_id', server.libraryId),
    );
    await CloudSyncEngine(source, server).sync();
    cloneServerRowsTo(server, peer);
    peerDb.transaction(
      () => peerDb.setMeta('cloud.library_id', server.libraryId),
    );
    final dir = await matrixTempDir();
    addTearDown(() => dir.delete(recursive: true));
    final service = matrixService(
      repo: peer,
      api: server,
      sessions: matrixSessions(),
      dataDir: dir.path,
    );
    addTearDown(service.dispose);

    final report = await service.inspectForJoin();
    expect(report.exact, isTrue);
    await service.join(report);
    expect(peerDb.getMeta('cloud.library_id'), server.libraryId);
    expect(report.identical, 1);

    final stale = await service.inspectForJoin();
    peer.createNote(title: 'local addition', id: matrixId2);
    final before = fullDatabaseDump(peerDb);
    await expectLater(service.join(stale), throwsA(isA<StateError>()));
    expect(fullDatabaseDump(peerDb), before);
  });

  test('empty device joins by pulling the ready library', () async {
    final sourceDb = matrixDb();
    final emptyDb = matrixDb();
    addTearDown(sourceDb.close);
    addTearDown(emptyDb.close);
    final source = NoteRepository(sourceDb);
    final empty = NoteRepository(emptyDb);
    source.createNote(title: 'synthetic', id: matrixId1);
    final server = FakeCloudServer();
    sourceDb.transaction(
      () => sourceDb.setMeta('cloud.library_id', server.libraryId),
    );
    await CloudSyncEngine(source, server).sync();
    final service = matrixService(
      repo: empty,
      api: server,
      sessions: matrixSessions(),
      dataDir: (await matrixTempDir()).path,
    );
    addTearDown(service.dispose);
    final result = await service.inspectForJoin();
    expect(result.onlyThere, 1);
    expect(result.exact, isFalse);
    await service.join(result);
    expect(empty.getNote(matrixId1)?.title, 'synthetic');
    expect(emptyDb.getMeta('cloud.pull_seq'), '1');
  });

  test(
    'join mismatch report exposes counts only and leaves both copies intact',
    () async {
      final sourceDb = matrixDb();
      final peerDb = matrixDb();
      addTearDown(sourceDb.close);
      addTearDown(peerDb.close);
      final source = NoteRepository(sourceDb);
      final peer = NoteRepository(peerDb);
      source.createNote(title: 'private synthetic title', id: matrixId1);
      final server = FakeCloudServer();
      sourceDb.transaction(
        () => sourceDb.setMeta('cloud.library_id', server.libraryId),
      );
      await CloudSyncEngine(source, server).sync();
      cloneServerRowsTo(server, peer);
      peerDb.transaction(
        () => peerDb.setMeta('cloud.library_id', server.libraryId),
      );
      final current = peer.getNote(matrixId1)!;
      peer.saveContent(
        matrixId1,
        title: 'different synthetic title',
        body: jsonEncode([
          {'insert': 'different body\n'},
        ]),
        base: current.contentVv,
      );
      final dir = await matrixTempDir();
      addTearDown(() => dir.delete(recursive: true));
      final service = matrixService(
        repo: peer,
        api: server,
        sessions: matrixSessions(),
        dataDir: dir.path,
      );
      addTearDown(service.dispose);
      final report = await service.inspectForJoin();
      expect(report.differing, 1);
      expect(report.exact, isFalse);
      expect(report.toString(), isNot(contains('private synthetic title')));
      final localBefore = fullDatabaseDump(peerDb);
      final serverBefore = server.records.entries
          .map((e) => '${e.key}:${e.value.digest}')
          .toList();
      await expectLater(service.join(report), throwsA(isA<StateError>()));
      expect(fullDatabaseDump(peerDb), localBefore);
      expect(
        server.records.entries
            .map((e) => '${e.key}:${e.value.digest}')
            .toList(),
        serverBefore,
      );
    },
  );

  test('library id mismatch blocks a non-empty join without writes', () async {
    final db = matrixDb();
    addTearDown(db.close);
    final repo = NoteRepository(db);
    repo.createNote(title: 'synthetic', id: matrixId1);
    db.transaction(() => db.setMeta('cloud.library_id', 'different-library'));
    final server = FakeCloudServer()..libraryId = 'another-library';
    final service = matrixService(
      repo: repo,
      api: server,
      sessions: matrixSessions(),
      dataDir: (await matrixTempDir()).path,
    );
    addTearDown(service.dispose);
    final report = await service.inspectForJoin();
    final before = fullDatabaseDump(db);
    await expectLater(service.join(report), throwsA(isA<StateError>()));
    expect(fullDatabaseDump(db), before);
    expect(server.records, isEmpty);
  });

  test('server digest mismatch in manifest is counted as differing', () async {
    final db = matrixDb();
    addTearDown(db.close);
    final repo = NoteRepository(db);
    final note = repo.createNote(title: 'synthetic', id: matrixId1);
    final server = FakeCloudServer();
    final row = repo.getRecord(note.id)!.toJson();
    server.records['note:${note.id}'] = CloudRecord(
      kind: 'note',
      id: note.id,
      rev: 1,
      seq: 1,
      digest: recordDigest(row),
      row: row,
    );
    server.seq = 1;
    final altered = {...row, 'title': 'server-side synthetic'};
    server.records['note:${note.id}'] = CloudRecord(
      kind: 'note',
      id: note.id,
      rev: 1,
      seq: 1,
      digest: recordDigest(altered),
      row: altered,
    );
    final service = matrixService(
      repo: repo,
      api: server,
      sessions: matrixSessions(),
      dataDir: (await matrixTempDir()).path,
    );
    addTearDown(service.dispose);
    expect((await service.inspectForJoin()).differing, 1);
  });

  for (final mismatch in [
    'extra local note',
    'extra server note',
    'different body',
    'different title',
    'different folder reference',
    'folder only local',
    'folder only server',
    'server attachment missing',
    'attachment bytes differ',
    'tombstone differs',
    'pinned differs',
    'archived differs',
    'trashed differs',
  ]) {
    test('$mismatch blocks join without changing either database', () async {
      final sourceDb = matrixDb();
      final peerDb = matrixDb();
      addTearDown(sourceDb.close);
      addTearDown(peerDb.close);
      final source = NoteRepository(sourceDb);
      final peer = NoteRepository(peerDb);
      final folder = source.createFolder('folder marker');
      final bytes = Uint8List.fromList([4, 8, 15, 16, 23, 42]);
      final image = source.putAttachment(bytes, 'image/test');
      source.createNote(
        title: 'title marker',
        body: jsonEncode([
          {
            'insert': {'image': image},
          },
          {'insert': '\n'},
        ]),
        id: matrixId1,
        folderId: folder.id,
      );
      final server = FakeCloudServer();
      sourceDb.transaction(
        () => sourceDb.setMeta('cloud.library_id', server.libraryId),
      );
      await CloudSyncEngine(source, server).sync();
      cloneServerRowsTo(server, peer);
      peerDb.transaction(
        () => peerDb.setMeta('cloud.library_id', server.libraryId),
      );
      final note = peer.getNote(matrixId1)!;
      switch (mismatch) {
        case 'extra local note':
          peer.createNote(title: 'local-only marker', id: matrixId2);
        case 'extra server note':
          source.createNote(title: 'server-only marker', id: matrixId2);
          await CloudSyncEngine(source, server).sync();
        case 'different body':
          peer.saveContent(
            matrixId1,
            title: note.title,
            body: jsonEncode([
              {'insert': 'different body marker\n'},
            ]),
            base: note.contentVv,
          );
        case 'different title':
          peer.saveContent(
            matrixId1,
            title: 'changed title marker',
            body: note.body,
            base: note.contentVv,
          );
        case 'different folder reference':
          peer.moveToFolder([matrixId1], null);
        case 'folder only local':
          peer.createFolder('local-only folder marker');
        case 'folder only server':
          source.createFolder('server-only folder marker');
          await CloudSyncEngine(source, server).sync();
        case 'server attachment missing':
          server.blobs.clear();
          server.blobMimes.clear();
        case 'attachment bytes differ':
          final other = peer.putAttachment(
            Uint8List.fromList([9, 9, 9]),
            'image/test',
          );
          peer.saveContent(
            matrixId1,
            title: note.title,
            body: jsonEncode([
              {
                'insert': {'image': other},
              },
              {'insert': '\n'},
            ]),
            base: note.contentVv,
          );
        case 'tombstone differs':
          peer.purge([matrixId1]);
        case 'pinned differs':
          peer.setPinned([matrixId1], true);
        case 'archived differs':
          peer.setArchived([matrixId1], true);
        case 'trashed differs':
          peer.trash([matrixId1]);
      }
      final dir = await matrixTempDir();
      addTearDown(() => dir.delete(recursive: true));
      final service = matrixService(
        repo: peer,
        api: server,
        sessions: matrixSessions(),
        dataDir: dir.path,
      );
      addTearDown(service.dispose);
      final report = await service.inspectForJoin();
      expect(report.exact, isFalse, reason: mismatch);
      expect(report.toString(), isNot(contains('title marker')));
      expect(report.toString(), isNot(contains('body marker')));
      if (mismatch == 'extra local note' || mismatch == 'folder only local') {
        expect(report.onlyHere, 1);
      } else if (mismatch == 'extra server note' ||
          mismatch == 'folder only server') {
        expect(report.onlyThere, 1);
      } else if (mismatch == 'server attachment missing') {
        expect(report.missingAttachments, 1);
      } else {
        expect(report.differing, greaterThan(0), reason: mismatch);
      }
      final localBefore = fullDatabaseDump(peerDb);
      final remoteBefore = server.records.entries
          .map((e) => '${e.key}:${e.value.digest}:${e.value.seq}')
          .toList();
      final blobsBefore = server.blobs.keys.toList()..sort();
      await expectLater(service.join(report), throwsA(isA<StateError>()));
      expect(fullDatabaseDump(peerDb), localBefore, reason: mismatch);
      expect(
        server.records.entries
            .map((e) => '${e.key}:${e.value.digest}:${e.value.seq}')
            .toList(),
        remoteBefore,
        reason: mismatch,
      );
      expect(server.blobs.keys.toList()..sort(), blobsBefore, reason: mismatch);
    });
  }
}

class _MatrixTimer implements Timer {
  _MatrixTimer(this.duration, this.callback, {this.periodic = false});
  final Duration duration;
  final void Function() callback;
  final bool periodic;
  bool _active = true;
  @override
  bool get isActive => _active;
  @override
  int get tick => 0;
  @override
  void cancel() => _active = false;
  void fire() {
    if (!_active) return;
    if (!periodic) _active = false;
    callback();
  }
}
