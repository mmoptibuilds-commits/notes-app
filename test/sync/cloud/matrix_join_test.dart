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
import 'fake_http_client.dart';

void main() {
  test(
    'a missing linked library is shown without mismatch or automatic init',
    () async {
      final db = matrixDb();
      addTearDown(db.close);
      final repo = NoteRepository(db);
      repo.createNote(title: 'synthetic local note', id: matrixId1);
      final server = FakeCloudServer()
        ..state = 'empty'
        ..libraryId = 'replacement-library';
      db.transaction(() {
        db.setMeta('cloud.library_id', matrixLibraryId);
        db.setMeta('cloud.enabled', 'on');
        db.setMeta('cloud.phase', 'uploading');
        db.setMeta('cloud.upload_previous_phase', 'ready');
      });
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
      await Future<void>.delayed(const Duration(milliseconds: 10));

      expect(service.status.phase, CloudPhase.libraryMissing);
      expect(service.needsRelink, isFalse);
      expect(db.getMeta('cloud.library_mismatch'), isNot('on'));
      expect(db.getMeta('cloud.library_missing'), 'on');
      expect(db.getMeta('cloud.phase'), 'ready');
      expect(db.getMeta('cloud.library_id'), matrixLibraryId);
      expect(server.initCalls, 0);
      expect(repo.getNote(matrixId1)?.title, 'synthetic local note');
    },
  );

  test('a null changes library ID persists the missing state', () async {
    final db = matrixDb();
    addTearDown(db.close);
    final repo = NoteRepository(db);
    db.transaction(() {
      db.setMeta('cloud.library_id', matrixLibraryId);
      db.setMeta('cloud.enabled', 'on');
      db.setMeta('cloud.phase', 'ready');
    });
    final api = HttpCloudApi(
      baseUrl: Uri.parse('https://worker.example.invalid'),
      sessions: matrixSessions(),
      client: ScriptedHttpClient(
        (_, uri) => uri.path == '/v1/changes'
            ? (
                status: 200,
                body: '{"libraryId":null,"rows":[],"next":0,"more":false,"head":0}',
              )
            : (status: 500, body: '{"error":"unexpected"}'),
      ),
    );
    addTearDown(api.close);
    final dir = await matrixTempDir();
    addTearDown(() => dir.delete(recursive: true));
    final service = matrixService(
      repo: repo,
      api: api,
      sessions: matrixSessions(),
      dataDir: dir.path,
    );
    addTearDown(service.dispose);

    await service.start();

    expect(service.status.phase, CloudPhase.libraryMissing);
    expect(service.needsRelink, isFalse);
    expect(db.getMeta('cloud.library_missing'), 'on');
    expect(db.getMeta('cloud.library_mismatch'), 'off');
  });

  test('push Wrong library with no current row persists missing, not mismatch', () async {
    final db = matrixDb();
    addTearDown(db.close);
    final repo = NoteRepository(db);
    repo.createNote(title: 'synthetic pending row', id: matrixId1);
    db.transaction(() {
      db.setMeta('cloud.library_id', matrixLibraryId);
      db.setMeta('cloud.enabled', 'on');
      db.setMeta('cloud.phase', 'ready');
    });
    final api = HttpCloudApi(
      baseUrl: Uri.parse('https://worker.example.invalid'),
      sessions: matrixSessions(),
      client: ScriptedHttpClient((_, uri) {
        if (uri.path == '/v1/changes') {
          return (
            status: 200,
            body:
                '{"libraryId":"$matrixLibraryId","rows":[],"next":0,"more":false,"head":0}',
          );
        }
        if (uri.path == '/v1/push') {
          return (
            status: 409,
            body: '{"error":"library","message":"Wrong library"}',
          );
        }
        return (
          status: 404,
          body: '{"error":"library","message":"No library"}',
        );
      }),
    );
    addTearDown(api.close);
    final dir = await matrixTempDir();
    addTearDown(() => dir.delete(recursive: true));
    final service = matrixService(
      repo: repo,
      api: api,
      sessions: matrixSessions(),
      dataDir: dir.path,
    );
    addTearDown(service.dispose);

    await service.start();

    expect(service.status.phase, CloudPhase.libraryMissing);
    expect(service.needsRelink, isFalse);
    expect(db.getMeta('cloud.library_missing'), 'on');
    expect(db.getMeta('cloud.library_mismatch'), 'off');
    expect(repo.getNote(matrixId1), isNotNull);
  });

  test('upload lookup 404 requires explicit re-upload before init', () async {
    final db = matrixDb();
    addTearDown(db.close);
    final repo = NoteRepository(db);
    repo.createNote(title: 'synthetic local note', id: matrixId1);
    final server = FakeCloudServer()
      ..state = 'empty'
      ..libraryId = 'replacement-library';
    db.transaction(() {
      db.setMeta('cloud.library_id', matrixLibraryId);
      db.setMeta('cloud.enabled', 'on');
      db.setMeta('cloud.phase', 'ready');
    });
    final dir = await matrixTempDir();
    addTearDown(() => dir.delete(recursive: true));
    final service = matrixService(
      repo: repo,
      api: server,
      sessions: matrixSessions(),
      dataDir: dir.path,
    );
    addTearDown(service.dispose);

    await expectLater(
      service.uploadLibrary(await service.createVerifiedBackup()),
      throwsA(
        isA<CloudApiException>().having(
          (error) => error.kind,
          'kind',
          CloudErrorKind.libraryMissing,
        ),
      ),
    );

    expect(server.initCalls, 0);
    expect(db.getMeta('cloud.library_id'), matrixLibraryId);
    expect(db.getMeta('cloud.library_mismatch'), 'off');
    expect(db.getMeta('cloud.library_missing'), 'on');
    expect(db.getMeta('cloud.phase'), 'ready');
    expect(repo.getNote(matrixId1)?.title, 'synthetic local note');
  });

  test('confirmed re-upload after 404 resets cloud bookkeeping and sends every local row', () async {
    final db = matrixDb();
    addTearDown(db.close);
    final repo = NoteRepository(db);
    repo.createNote(title: 'previously synced exact row', id: matrixId1);
    repo.createNote(title: 'previously synced edited row', id: matrixId2);
    final server = FakeCloudServer();
    db.transaction(() {
      db.setMeta('cloud.library_id', server.libraryId);
      db.setMeta('cloud.enabled', 'on');
      db.setMeta('cloud.phase', 'ready');
    });
    await CloudSyncEngine(repo, server).sync();
    final previous = repo.getNote(matrixId2)!;
    repo.saveContent(
      matrixId2,
      title: 'pending edit stays local',
      body: jsonEncode([
        {'insert': 'pending edit stays local\n'},
      ]),
      base: previous.contentVv,
    );
    final previousLibraryId = server.libraryId;
    const replacementLibraryId = 'replacement-library';
    server
      ..state = 'empty'
      ..libraryId = replacementLibraryId
      ..uploaderDeviceId = null
      ..seq = 0
      ..records.clear()
      ..blobs.clear();
    db.transaction(() {
      db.setMeta('cloud.phase', 'uploading');
      db.setMeta('cloud.upload_previous_phase', 'ready');
    });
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
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(service.status.phase, CloudPhase.libraryMissing);
    expect(server.initCalls, 0);
    server.beforeNextPush = () async {
      expect(db.getMeta('cloud.library_id'), replacementLibraryId);
      expect(db.getMeta('cloud.pull_seq'), '0');
      expect(db.getMeta('cloud.push_seq'), '0');
      expect(db.select('SELECT * FROM cloud_notes'), isEmpty);
      expect(repo.getNote(matrixId1)?.title, 'previously synced exact row');
      expect(repo.getNote(matrixId2)?.title, 'pending edit stays local');
    };

    await service.uploadLibrary(
      await service.createVerifiedBackup(),
      reuploadMissingLibrary: true,
    );

    expect(previousLibraryId, matrixLibraryId);
    expect(db.getMeta('cloud.library_id'), replacementLibraryId);
    expect(db.getMeta('cloud.library_mismatch'), 'off');
    expect(db.getMeta('cloud.library_missing'), 'off');
    expect(server.initCalls, 1);
    expect(server.records, hasLength(2));
    expect(
      server.records['note:$matrixId1']?.row['title'],
      'previously synced exact row',
    );
    expect(
      server.records['note:$matrixId2']?.row['title'],
      'pending edit stays local',
    );
    expect(repo.getNote(matrixId1)?.title, 'previously synced exact row');
    expect(repo.getNote(matrixId2)?.title, 'pending edit stays local');
  });

  test('sign-out clears both sticky library markers', () async {
    final db = matrixDb();
    addTearDown(db.close);
    final repo = NoteRepository(db);
    final server = FakeCloudServer();
    db.transaction(() {
      db.setMeta('cloud.library_id', server.libraryId);
      db.setMeta('cloud.library_mismatch', 'on');
      db.setMeta('cloud.library_missing', 'on');
      db.setMeta('cloud.enabled', 'on');
    });
    final dir = await matrixTempDir();
    addTearDown(() => dir.delete(recursive: true));
    final service = matrixService(
      repo: repo,
      api: server,
      sessions: matrixSessions(),
      dataDir: dir.path,
    );
    addTearDown(service.dispose);

    await service.signOut();

    expect(db.getMeta('cloud.library_mismatch'), 'off');
    expect(db.getMeta('cloud.library_missing'), 'off');
    expect(service.needsRelink, isFalse);
    expect(service.libraryMissing, isFalse);
    expect(db.getMeta('cloud.library_id'), server.libraryId);
  });

  test(
    'an uploading-library push failure backs off without sticky mismatch',
    () async {
      final db = matrixDb();
      addTearDown(db.close);
      final repo = NoteRepository(db);
      repo.createNote(title: 'synthetic retry row', id: matrixId1);
      final server = FakeCloudServer()
        ..pushFault = (_) => const CloudApiException(
          CloudErrorKind.libraryUploading,
          'Cloud library is being re-uploaded by another device. Sync will retry automatically.',
        );
      db.transaction(() {
        db.setMeta('cloud.library_id', server.libraryId);
        db.setMeta('cloud.enabled', 'on');
        db.setMeta('cloud.phase', 'ready');
      });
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
      final requestsAfterFailure = server.requestCount;
      expect(service.needsRelink, isFalse);
      expect(db.getMeta('cloud.library_mismatch'), isNot('on'));
      expect(service.status.needsAttention, isTrue);
      expect(
        service.status.lastError,
        contains('being re-uploaded by another device'),
      );

      await service.start();

      expect(server.requestCount, requestsAfterFailure);
      expect(service.needsRelink, isFalse);
    },
  );

  test('an active uploader during resume stays uploading with visible backoff status', () async {
    final db = matrixDb();
    addTearDown(db.close);
    final repo = NoteRepository(db);
    repo.createNote(title: 'synthetic local note', id: matrixId1);
    final server = FakeCloudServer()
      ..state = 'uploading'
      ..uploaderDeviceId = 'active-device'
      ..activeDeviceIds.add('active-device');
    db.transaction(() {
      db.setMeta('cloud.library_id', server.libraryId);
      db.setMeta('cloud.enabled', 'on');
      db.setMeta('cloud.phase', 'uploading');
      db.setMeta('cloud.upload_previous_phase', 'ready');
    });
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
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final requestCountAfterFailure = server.requestCount;

    expect(server.recoveryCalls, hasLength(1));
    expect(service.status.phase, CloudPhase.uploading);
    expect(
      service.status.lastError,
      contains('being re-uploaded by another device'),
    );
    expect(service.needsRelink, isFalse);
    expect(db.getMeta('cloud.library_mismatch'), isNot('on'));

    await service.start();
    await Future<void>.delayed(const Duration(milliseconds: 10));

    expect(server.requestCount, requestCountAfterFailure);
    expect(server.recoveryCalls, hasLength(1));
  });

  test('relink keeps a pending base so concurrent remote edits merge without a copy', () async {
    final db = matrixDb();
    final peerDb = matrixDb();
    addTearDown(db.close);
    addTearDown(peerDb.close);
    final repo = NoteRepository(db);
    final peer = NoteRepository(peerDb);
    const baseBody = 'one\ntwo\n';
    final baseDelta = jsonEncode([
      {'insert': baseBody},
    ]);
    final server = FakeCloudServer();
    final oldLibraryId = server.libraryId;
    db.transaction(() {
      db.setMeta('cloud.library_id', oldLibraryId);
      db.setMeta('cloud.enabled', 'on');
      db.setMeta('cloud.phase', 'ready');
    });
    peerDb.transaction(() => peerDb.setMeta('cloud.library_id', oldLibraryId));
    repo.createNote(id: matrixId1, title: 'base title', body: baseDelta);
    await CloudSyncEngine(repo, server).sync();
    await CloudSyncEngine(peer, server).sync();

    final localBase = repo.getNote(matrixId1)!;
    repo.saveContent(
      matrixId1,
      title: 'base title',
      body: jsonEncode([
        {'insert': 'A\ntwo\n'},
      ]),
      base: localBase.contentVv,
    );
    final peerBase = peer.getNote(matrixId1)!;
    final replacementBody = jsonEncode([
      {'insert': 'one\nB\n'},
    ]);
    final dir = await matrixTempDir();
    addTearDown(() => dir.delete(recursive: true));
    final service = matrixService(
      repo: repo,
      api: server,
      sessions: matrixSessions(),
      dataDir: dir.path,
    );
    addTearDown(service.dispose);

    server.libraryId = 'replacement-library';
    peerDb.transaction(() {
      peerDb.setMeta('cloud.library_id', server.libraryId);
    });
    final report = await service.inspectForRelink();
    expect(report.compatible, isTrue);
    expect(report.pendingEdits, 1);

    server.beforeNextChanges = () async {
      final retained = db.select(
        "SELECT rev,digest,base_title,base_body FROM cloud_notes WHERE kind='note' AND id=?",
        [matrixId1],
      );
      expect(retained, hasLength(1));
      expect(retained.single['base_title'], 'base title');
      expect(retained.single['base_body'], baseDelta);

      peer.saveContent(
        matrixId1,
        title: 'base title',
        body: replacementBody,
        base: peerBase.contentVv,
      );
      await CloudSyncEngine(peer, server).sync();
    };

    await service.relink(report);

    final merged = repo.getNote(matrixId1)!;
    expect(merged.body, contains('A'));
    expect(merged.body, contains('B'));
    expect(
      db.select('SELECT id FROM notes WHERE conflict_of IS NOT NULL'),
      isEmpty,
    );
    expect(server.records['note:$matrixId1']?.row['body'], merged.body);
  });

  test('re-link failure while resuming restores the saved phase', () async {
    final db = matrixDb();
    addTearDown(db.close);
    final repo = NoteRepository(db);
    final server = FakeCloudServer()..libraryId = 'replacement-library';
    db.transaction(() {
      db.setMeta('cloud.library_id', matrixLibraryId);
      db.setMeta('cloud.enabled', 'on');
      db.setMeta('cloud.phase', 'uploading');
      db.setMeta('cloud.upload_previous_phase', 'ready');
      db.setMeta('cloud.last_sync_at', '$matrixEpoch');
    });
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
    await Future<void>.delayed(const Duration(milliseconds: 10));

    expect(db.getMeta('cloud.phase'), 'ready');
    expect(db.getMeta('cloud.library_mismatch'), 'on');
    expect(service.needsRelink, isTrue);
    expect(server.initCalls, 0);
  });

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

  test('join rolls back every link write when its transaction fails', () async {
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
    targetDb.execute('''
      CREATE TRIGGER fail_cloud_join_link
      BEFORE UPDATE OF value ON local_meta
      WHEN OLD.key = 'cloud.library_id'
      BEGIN SELECT RAISE(ABORT, 'injected join transaction failure'); END
    ''');

    await expectLater(service.join(report), throwsA(anything));

    expect(targetDb.getMeta('cloud.library_id'), 'stale-library');
    expect(targetDb.getMeta('cloud.pull_seq'), '91');
    expect(targetDb.getMeta('cloud.push_seq'), '73');
    expect(targetDb.select('SELECT kind,id,rev,digest FROM cloud_notes'), [
      {'kind': 'note', 'id': matrixId1, 'rev': 9, 'digest': 'stale-digest'},
    ]);
  });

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

  test('re-link removes cloud bases left only by the old library', () async {
    final db = matrixDb();
    addTearDown(db.close);
    final repo = NoteRepository(db);
    repo.createNote(title: 'synthetic matching row', id: matrixId1);
    final server = FakeCloudServer();
    db.transaction(() {
      db.setMeta('cloud.library_id', server.libraryId);
      db.setMeta('cloud.enabled', 'on');
    });
    await CloudSyncEngine(repo, server).sync();
    db.transaction(() {
      db.execute(
        '''INSERT INTO cloud_notes(kind,id,rev,digest,base_title)
           VALUES('note', ?, 7, 'old-library-only', 'stale')''',
        [matrixId2],
      );
    });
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
    final report = await service.inspectForRelink();
    expect(report.compatible, isTrue);

    await service.relink(report);

    expect(db.select('SELECT kind,id FROM cloud_notes'), [
      {'kind': 'note', 'id': matrixId1},
    ]);
    expect(repo.getNote(matrixId1)?.title, 'synthetic matching row');
    expect(repo.getNote(matrixId2), isNull);
  });

  test('re-link refuses when reviewed local row counts change', () async {
    final db = matrixDb();
    addTearDown(db.close);
    final repo = NoteRepository(db);
    repo.createNote(title: 'synthetic matching row', id: matrixId1);
    final server = FakeCloudServer();
    db.transaction(() {
      db.setMeta('cloud.library_id', server.libraryId);
      db.setMeta('cloud.enabled', 'on');
    });
    await CloudSyncEngine(repo, server).sync();
    final previousLibraryId = server.libraryId;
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
    final report = await service.inspectForRelink();
    expect(report.pendingEdits, 0);
    expect(report.localOnlyRows, 0);
    expect(report.unresolvedRows, 0);
    repo.createNote(title: 'new local-only row', id: matrixId2);

    await expectLater(service.relink(report), throwsA(isA<StateError>()));

    expect(db.getMeta('cloud.library_id'), previousLibraryId);
    expect(repo.getNote(matrixId2)?.title, 'new local-only row');
    expect(server.records, hasLength(1));
  });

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
