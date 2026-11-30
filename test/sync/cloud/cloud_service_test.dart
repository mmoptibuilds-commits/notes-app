import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:notes/data/app_database.dart';
import 'package:notes/data/note_repository.dart';
import 'package:notes/sync/cloud/cloud_api.dart';
import 'package:notes/sync/cloud/cloud_service.dart';
import 'package:notes/sync/cloud/record_digest.dart';

import '../../support/fake_cloud_server.dart';

void main() {
  test(
    'a lost init reply resumes an unlinked same-device upload over HTTP',
    () async {
      final fixture = await _httpUploadFixture(
        deviceId: 'resume-device',
        loseNextInitResponse: true,
      );
      final note = fixture.repo.createNote(
        id: 'd0000000-0000-4000-8000-000000000090',
        title: 'synthetic resumed upload',
      );
      final backup = await fixture.service.createVerifiedBackup();

      await expectLater(
        fixture.service.uploadLibrary(backup),
        throwsA(
          isA<CloudApiException>().having(
            (error) => error.kind,
            'kind',
            CloudErrorKind.network,
          ),
        ),
      );
      expect(fixture.server.state, 'uploading');
      expect(fixture.server.uploaderDeviceId, 'resume-device');
      expect(fixture.db.getMeta('cloud.library_id'), isNull);
      expect(fixture.db.getMeta('cloud.phase'), 'uploading');

      await fixture.service.uploadLibrary(backup);

      expect(fixture.server.initCalls, 2);
      expect(fixture.server.libraryCalls, greaterThanOrEqualTo(1));
      expect(fixture.server.recoveryCalls, isEmpty);
      expect(fixture.server.state, 'ready');
      expect(
        fixture.server.records['note:${note.id}']?.row['title'],
        note.title,
      );
      expect(fixture.db.getMeta('cloud.library_id'), fixture.server.libraryId);
      expect(fixture.service.status.phase, CloudPhase.ready);
    },
  );

  test('an unlinked upload recovers through HTTP after its previous uploader is revoked', () async {
    final fixture = await _httpUploadFixture(
      deviceId: 'replacement-device',
      initialState: 'uploading',
      uploaderDeviceId: 'revoked-device',
    );
    final note = fixture.repo.createNote(
      id: 'd0000000-0000-4000-8000-000000000089',
      title: 'synthetic recovered upload',
    );

    await fixture.service.uploadLibrary(
      await fixture.service.createVerifiedBackup(),
    );

    expect(fixture.server.recoveryCalls, [
      ('test-library', 0, 'revoked-device'),
    ]);
    expect(fixture.server.uploaderDeviceId, 'replacement-device');
    expect(fixture.server.state, 'ready');
    expect(fixture.server.records['note:${note.id}']?.row['title'], note.title);
    expect(fixture.db.getMeta('cloud.library_id'), fixture.server.libraryId);
  });

  test(
    'an active different uploader remains surfaced as re-uploading over HTTP',
    () async {
      final fixture = await _httpUploadFixture(
        deviceId: 'replacement-device',
        initialState: 'uploading',
        uploaderDeviceId: 'active-device',
        uploaderActive: true,
      );
      fixture.repo.createNote(
        id: 'd0000000-0000-4000-8000-000000000088',
        title: 'synthetic active upload',
      );

      await expectLater(
        fixture.service.uploadLibrary(
          await fixture.service.createVerifiedBackup(),
        ),
        throwsA(
          isA<CloudApiException>()
              .having(
                (error) => error.kind,
                'kind',
                CloudErrorKind.libraryUploading,
              )
              .having(
                (error) => error.message,
                'message',
                contains('being re-uploaded by another device'),
              ),
        ),
      );

      expect(fixture.server.recoveryCalls, [
        ('test-library', 0, 'active-device'),
      ]);
      expect(fixture.server.uploaderDeviceId, 'active-device');
      expect(fixture.service.status.lastError, contains('being re-uploaded'));
      expect(fixture.service.needsRelink, isFalse);
      expect(fixture.db.getMeta('cloud.library_id'), isNull);
    },
  );

  test(
    'upload recovery compares rows and resumes a partial attachment',
    () async {
      final db = AppDatabase.open(null);
      addTearDown(db.close);
      final repo = NoteRepository(db);
      final bytes = Uint8List.fromList([1, 2, 3, 4]);
      final source = repo.putAttachment(bytes, 'image/test');
      final hash = source.substring(attachmentScheme.length);
      const noteId = 'd0000000-0000-4000-8000-000000000088';
      repo.createNote(
        id: noteId,
        title: 'synthetic recovery',
        body: jsonEncode([
          {
            'insert': {'image': source},
          },
          {'insert': '\n'},
        ]),
      );
      final row = repo.getRecord(noteId)!.toJson();
      final server = FakeCloudServer(deviceId: 'replacement-device')
        ..state = 'uploading'
        ..uploaderDeviceId = 'retired-device'
        ..seq = 1
        ..records['note:$noteId'] = CloudRecord(
          kind: 'note',
          id: noteId,
          rev: 1,
          seq: 1,
          digest: recordDigest(row),
          row: row,
        )
        ..seedPartialBlob(
          hash,
          bytes.sublist(0, 2),
          'image/test',
          bytes.length,
        );
      final dir = await Directory.systemTemp.createTemp(
        'notes-upload-recovery-',
      );
      addTearDown(() => dir.delete(recursive: true));
      final service = CloudService(
        repo: repo,
        api: server,
        sessions: MemoryCloudSessionStore()
          ..session = const CloudSession(
            deviceId: 'replacement-device',
            access: 'fake',
            accessExp: 0,
            refresh: 'fake',
          ),
        dataDir: dir.path,
        deviceName: 'Synthetic',
        loginLauncher: null,
        unavailable: false,
      );
      addTearDown(service.dispose);

      await service.uploadLibrary(await service.createVerifiedBackup());

      expect(server.recoveryCalls, [('test-library', 1, 'retired-device')]);
      expect(server.uploaderDeviceId, 'replacement-device');
      expect(server.blobPutOffsets, [(hash, 2)]);
      expect(server.blobs[hash], bytes);
      expect(server.state, 'ready');
      expect(db.getMeta('cloud.library_id'), 'test-library');
    },
  );

  test(
    'upload recovery refuses a different cloud row before ownership transfer',
    () async {
      final db = AppDatabase.open(null);
      addTearDown(db.close);
      final repo = NoteRepository(db);
      const noteId = 'd0000000-0000-4000-8000-000000000087';
      repo.createNote(id: noteId, title: 'local synthetic version');
      final remoteRow = {
        ...repo.getRecord(noteId)!.toJson(),
        'title': 'different cloud synthetic version',
      };
      final server = FakeCloudServer(deviceId: 'replacement-device')
        ..state = 'uploading'
        ..uploaderDeviceId = 'retired-device'
        ..seq = 1
        ..records['note:$noteId'] = CloudRecord(
          kind: 'note',
          id: noteId,
          rev: 1,
          seq: 1,
          digest: recordDigest(remoteRow),
          row: remoteRow,
        );
      final dir = await Directory.systemTemp.createTemp('notes-upload-diff-');
      addTearDown(() => dir.delete(recursive: true));
      final service = CloudService(
        repo: repo,
        api: server,
        sessions: MemoryCloudSessionStore()
          ..session = const CloudSession(
            deviceId: 'replacement-device',
            access: 'fake',
            accessExp: 0,
            refresh: 'fake',
          ),
        dataDir: dir.path,
        deviceName: 'Synthetic',
        loginLauncher: null,
        unavailable: false,
      );
      addTearDown(service.dispose);

      await expectLater(
        service.uploadLibrary(await service.createVerifiedBackup()),
        throwsA(
          isA<CloudApiException>()
              .having((e) => e.kind, 'kind', CloudErrorKind.conflict)
              .having((e) => e.message, 'message', contains('does not match')),
        ),
      );

      expect(server.recoveryCalls, isEmpty);
      expect(server.uploaderDeviceId, 'retired-device');
      expect(db.getMeta('cloud.library_id'), isNull);
      expect(repo.getNote(noteId)?.title, 'local synthetic version');
    },
  );

  for (final state in ['active uploader', 'ready library']) {
    test('upload recovery refuses a $state library', () async {
      final db = AppDatabase.open(null);
      addTearDown(db.close);
      final repo = NoteRepository(db);
      repo.createNote(
        id: 'd0000000-0000-4000-8000-000000000086',
        title: 'synthetic local note',
      );
      final isReadyLibrary = state == 'ready library';
      final server = FakeCloudServer(deviceId: 'replacement-device')
        ..state = isReadyLibrary ? 'ready' : 'uploading'
        ..uploaderDeviceId = isReadyLibrary
            ? 'replacement-device'
            : 'old-device';
      if (!isReadyLibrary) server.activeDeviceIds.add('old-device');
      final dir = await Directory.systemTemp.createTemp('notes-upload-owner-');
      addTearDown(() => dir.delete(recursive: true));
      final service = CloudService(
        repo: repo,
        api: server,
        sessions: MemoryCloudSessionStore()
          ..session = const CloudSession(
            deviceId: 'replacement-device',
            access: 'fake',
            accessExp: 0,
            refresh: 'fake',
          ),
        dataDir: dir.path,
        deviceName: 'Synthetic',
        loginLauncher: null,
        unavailable: false,
      );
      addTearDown(service.dispose);

      await expectLater(
        service.uploadLibrary(await service.createVerifiedBackup()),
        throwsA(isA<CloudApiException>()),
      );

      expect(
        server.uploaderDeviceId,
        isReadyLibrary ? 'replacement-device' : 'old-device',
      );
      expect(server.state, isReadyLibrary ? 'ready' : 'uploading');
      expect(server.records, isEmpty);
      expect(server.pushCalls, 0);
      expect(server.blobCheckCalls, isEmpty);
      expect(server.recoveryCalls, isReadyLibrary ? isEmpty : hasLength(1));
      expect(db.getMeta('cloud.library_id'), isNull);
    });
  }

  test(
    'initial upload checks distinct attachment hashes in batches of 100',
    () async {
      final expectedCalls = <int, List<int>>{
        0: [],
        100: [100],
        101: [100, 1],
      };
      for (final count in [0, 100, 101]) {
        final db = AppDatabase.open(null);
        addTearDown(db.close);
        final repo = NoteRepository(db);
        final server = FakeCloudServer()..state = 'empty';
        final sessions = MemoryCloudSessionStore()
          ..session = const CloudSession(
            deviceId: 'test-device',
            access: 'fake',
            accessExp: 0,
            refresh: 'fake',
          );
        final dir = await Directory.systemTemp.createTemp(
          'notes-upload-hashes-',
        );
        addTearDown(() => dir.delete(recursive: true));
        final service = CloudService(
          repo: repo,
          api: server,
          sessions: sessions,
          dataDir: dir.path,
          deviceName: 'Synthetic',
          loginLauncher: null,
          unavailable: false,
        );
        addTearDown(service.dispose);

        if (count > 0) {
          final hashes = [
            for (var i = 0; i < count; i++)
              repo.putAttachment(Uint8List.fromList([i + 1]), 'image/test'),
          ];
          repo.createNote(
            id: 'd0000000-0000-4000-8000-${count.toString().padLeft(12, '0')}',
            title: 'synthetic attachments',
            body: jsonEncode([
              for (final hash in [...hashes, hashes.first])
                {
                  'insert': {'image': hash},
                },
              {'insert': '\n'},
            ]),
          );
        }

        await service.uploadLibrary(await service.createVerifiedBackup());
        final uploadCheckCount = server.blobCheckCallsAtReady;
        expect(uploadCheckCount, isNotNull);
        final uploadChecks = server.blobCheckCalls
            .take(uploadCheckCount!)
            .toList();
        expect(
          uploadChecks.map((call) => call.length).toList(),
          expectedCalls[count],
          reason: '$count unique hashes, including a reused attachment',
        );
        expect(uploadChecks.expand((call) => call).toSet(), hasLength(count));
        expect(
          uploadChecks.expand((call) => call).length,
          count,
          reason: 'reused attachments are checked once',
        );
        expect(
          server.blobCheckCalls.every((call) => call.length <= 100),
          isTrue,
        );
      }
    },
  );

  test(
    'join checks 101 distinct hashes once each and counts partial blobs',
    () async {
      final db = AppDatabase.open(null);
      addTearDown(db.close);
      final repo = NoteRepository(db);
      final hashes = [
        for (var i = 1; i <= 101; i++)
          repo.putAttachment(Uint8List.fromList([i, 255 - i]), 'image/test'),
      ];
      repo.createNote(
        id: 'd0000000-0000-4000-8000-000000000201',
        title: 'synthetic reused attachments',
        body: jsonEncode([
          for (final hash in [...hashes, hashes.first])
            {
              'insert': {'image': hash},
            },
          {'insert': '\n'},
        ]),
      );
      final server = FakeCloudServer()
        ..seedPartialBlob(
          hashes.first,
          Uint8List.fromList([1]),
          'image/test',
          2,
        );
      final service = CloudService(
        repo: repo,
        api: server,
        sessions: MemoryCloudSessionStore(),
        dataDir: '',
        deviceName: 'Synthetic',
        loginLauncher: null,
        unavailable: false,
      );
      addTearDown(service.dispose);

      final report = await service.inspectForJoin();

      expect(server.blobCheckCalls.map((call) => call.length).toList(), [
        100,
        1,
      ]);
      expect(
        server.blobCheckCalls.expand((call) => call).toSet(),
        hasLength(101),
      );
      expect(server.blobCheckCalls.expand((call) => call).length, 101);
      expect(report.missingAttachments, 101);
    },
  );

  test(
    'upload rejects a partial attachment offset at its declared size',
    () async {
      final db = AppDatabase.open(null);
      addTearDown(db.close);
      final repo = NoteRepository(db);
      final bytes = Uint8List.fromList([1, 2, 3, 4]);
      final source = repo.putAttachment(bytes, 'image/test');
      final hash = source.substring(attachmentScheme.length);
      repo.createNote(
        id: 'd0000000-0000-4000-8000-000000000202',
        title: 'synthetic invalid partial',
        body: jsonEncode([
          {
            'insert': {'image': source},
          },
          {'insert': '\n'},
        ]),
      );
      final server = FakeCloudServer()
        ..state = 'empty'
        ..partialBlobs[hash] = bytes.length;
      final dir = await Directory.systemTemp.createTemp('notes-upload-offset-');
      addTearDown(() => dir.delete(recursive: true));
      final service = CloudService(
        repo: repo,
        api: server,
        sessions: MemoryCloudSessionStore()
          ..session = const CloudSession(
            deviceId: 'test-device',
            access: 'fake',
            accessExp: 0,
            refresh: 'fake',
          ),
        dataDir: dir.path,
        deviceName: 'Synthetic',
        loginLauncher: null,
        unavailable: false,
      );
      addTearDown(service.dispose);

      await expectLater(
        service.uploadLibrary(await service.createVerifiedBackup()),
        throwsA(
          isA<CloudApiException>()
              .having((e) => e.kind, 'kind', CloudErrorKind.malformed)
              .having(
                (e) => e.message,
                'message',
                contains('invalid attachment upload offset'),
              ),
        ),
      );
      expect(server.blobPutCalls, 0);
      expect(server.records, isEmpty);
    },
  );

  test(
    'upload refuses an uploading library different from the saved link',
    () async {
      final db = AppDatabase.open(null);
      addTearDown(db.close);
      final repo = NoteRepository(db);
      const noteId = 'd0000000-0000-4000-8000-000000000086';
      repo.createNote(id: noteId, title: 'synthetic linked note');
      db.transaction(() {
        db.setMeta('cloud.library_id', 'saved-library');
        db.setMeta('cloud.phase', 'ready');
        db.setMeta('cloud.pull_seq', '12');
        db.setMeta('cloud.push_seq', '7');
        db.execute(
          '''INSERT INTO cloud_notes(kind,id,rev,digest)
             VALUES('note', ?, 3, 'old-library-digest')''',
          [noteId],
        );
      });
      final server = FakeCloudServer()
        ..libraryId = 'different-library'
        ..state = 'uploading'
        ..uploaderDeviceId = 'test-device';
      final dir = await Directory.systemTemp.createTemp(
        'notes-upload-linked-library-',
      );
      addTearDown(() => dir.delete(recursive: true));
      final service = CloudService(
        repo: repo,
        api: server,
        sessions: MemoryCloudSessionStore()
          ..session = const CloudSession(
            deviceId: 'test-device',
            access: 'fake',
            accessExp: 0,
            refresh: 'fake',
          ),
        dataDir: dir.path,
        deviceName: 'Synthetic',
        loginLauncher: null,
        unavailable: false,
      );
      addTearDown(service.dispose);
      final backup = await service.createVerifiedBackup();

      await expectLater(
        service.uploadLibrary(backup),
        throwsA(
          isA<CloudApiException>().having(
            (e) => e.kind,
            'kind',
            CloudErrorKind.libraryMismatch,
          ),
        ),
      );

      expect(db.getMeta('cloud.library_id'), 'saved-library');
      expect(db.getMeta('cloud.phase'), 'ready');
      expect(db.getMeta('cloud.pull_seq'), '12');
      expect(db.getMeta('cloud.push_seq'), '7');
      expect(db.select('SELECT * FROM cloud_notes'), hasLength(1));
      expect(server.state, 'uploading');
      expect(server.records, isEmpty);
    },
  );

  test('a new upload link clears orphaned bases and cursors', () async {
    final db = AppDatabase.open(null);
    addTearDown(db.close);
    final repo = NoteRepository(db);
    const noteId = 'd0000000-0000-4000-8000-000000000084';
    repo.createNote(id: noteId, title: 'synthetic unlinked upload');
    db.transaction(() {
      db.setMeta('cloud.phase', 'signedIn');
      db.setMeta('cloud.pull_seq', '12');
      db.setMeta('cloud.push_seq', '7');
      db.execute(
        '''INSERT INTO cloud_notes(kind,id,rev,digest)
           VALUES('note', ?, 3, 'orphaned-digest')''',
        [noteId],
      );
    });
    final server = FakeCloudServer()
      ..state = 'empty'
      ..pushFault = (_) => const CloudApiException(
        CloudErrorKind.rateLimited,
        'Injected upload throttle.',
        retryAfter: Duration(seconds: 45),
      );
    final dir = await Directory.systemTemp.createTemp('notes-upload-new-link-');
    addTearDown(() => dir.delete(recursive: true));
    final service = CloudService(
      repo: repo,
      api: server,
      sessions: MemoryCloudSessionStore()
        ..session = const CloudSession(
          deviceId: 'test-device',
          access: 'fake',
          accessExp: 0,
          refresh: 'fake',
        ),
      dataDir: dir.path,
      deviceName: 'Synthetic',
      loginLauncher: null,
      unavailable: false,
    );
    addTearDown(service.dispose);
    final backup = await service.createVerifiedBackup();

    await expectLater(
      service.uploadLibrary(backup),
      throwsA(
        isA<CloudApiException>().having(
          (e) => e.kind,
          'kind',
          CloudErrorKind.rateLimited,
        ),
      ),
    );

    expect(db.getMeta('cloud.library_id'), server.libraryId);
    expect(db.getMeta('cloud.pull_seq'), '0');
    expect(db.getMeta('cloud.push_seq'), '0');
    expect(db.select('SELECT * FROM cloud_notes'), isEmpty);
  });

  test('resuming an upload preserves a different saved library link', () async {
    final db = AppDatabase.open(null);
    addTearDown(db.close);
    final repo = NoteRepository(db);
    const noteId = 'd0000000-0000-4000-8000-000000000083';
    repo.createNote(id: noteId, title: 'synthetic interrupted upload');
    db.transaction(() {
      db.setMeta('cloud.library_id', 'saved-library');
      db.setMeta('cloud.phase', 'uploading');
      db.setMeta('cloud.enabled', 'on');
      db.setMeta('cloud.pull_seq', '12');
      db.setMeta('cloud.push_seq', '7');
      db.execute(
        '''INSERT INTO cloud_notes(kind,id,rev,digest)
           VALUES('note', ?, 3, 'old-library-digest')''',
        [noteId],
      );
    });
    final server = FakeCloudServer()
      ..libraryId = 'different-library'
      ..state = 'uploading'
      ..uploaderDeviceId = 'test-device';
    final service = CloudService(
      repo: repo,
      api: server,
      sessions: MemoryCloudSessionStore()
        ..session = const CloudSession(
          deviceId: 'test-device',
          access: 'fake',
          accessExp: 0,
          refresh: 'fake',
        ),
      dataDir: '',
      deviceName: 'Synthetic',
      loginLauncher: null,
      unavailable: false,
    );
    addTearDown(service.dispose);

    await service.start();
    await Future<void>.delayed(const Duration(milliseconds: 5));

    expect(service.needsRelink, isTrue);
    expect(db.getMeta('cloud.library_id'), 'saved-library');
    expect(db.getMeta('cloud.pull_seq'), '12');
    expect(db.getMeta('cloud.push_seq'), '7');
    expect(db.select('SELECT * FROM cloud_notes'), hasLength(1));
    expect(server.records, isEmpty);
  });

  for (final rejection in [
    CloudErrorKind.pushRowRejected,
    CloudErrorKind.pushRowTooLarge,
  ]) {
    test('first upload isolates and retains $rejection for one row', () async {
      final db = AppDatabase.open(null);
      addTearDown(db.close);
      final repo = NoteRepository(db);
      const rejectedId = 'd0000000-0000-4000-8000-000000000099';
      for (var i = 1; i <= 3; i++) {
        repo.createNote(
          id: i == 3 ? rejectedId : 'd0000000-0000-4000-8000-00000000000$i',
          title: 'synthetic $i',
        );
      }
      final server = FakeCloudServer()
        ..state = 'empty'
        ..pushFault = (items) => items.any((item) => item.id == rejectedId)
            ? CloudApiException(rejection, 'Injected row rejection.')
            : null;
      final dir = await Directory.systemTemp.createTemp('notes-upload-reject-');
      addTearDown(() => dir.delete(recursive: true));
      final service = CloudService(
        repo: repo,
        api: server,
        sessions: MemoryCloudSessionStore()
          ..session = const CloudSession(
            deviceId: 'test-device',
            access: 'fake',
            accessExp: 0,
            refresh: 'fake',
          ),
        dataDir: dir.path,
        deviceName: 'Synthetic',
        loginLauncher: null,
        unavailable: false,
      );
      addTearDown(service.dispose);

      await service.uploadLibrary(await service.createVerifiedBackup());

      expect(server.state, 'ready');
      expect(
        server.records.keys,
        contains('note:d0000000-0000-4000-8000-000000000001'),
      );
      expect(
        server.records.keys,
        contains('note:d0000000-0000-4000-8000-000000000002'),
      );
      expect(server.records.keys, isNot(contains('note:$rejectedId')));
      expect(repo.getNote(rejectedId), isNotNull);
      expect(db.getMeta('cloud.push_issue.note:$rejectedId'), isNotNull);
      expect(service.status.needsAttention, isTrue);
      if (rejection == CloudErrorKind.pushRowTooLarge) {
        expect(service.status.oversizedRows, 1);
        expect(service.status.quarantinedRows, 0);
      } else {
        expect(service.status.oversizedRows, 0);
        expect(service.status.quarantinedRows, 1);
      }
      expect(server.pushCalls, greaterThan(1));
    });
  }

  test('first upload splits at the same UTF-8 push limit', () async {
    final db = AppDatabase.open(null);
    addTearDown(db.close);
    final dir = await Directory.systemTemp.createTemp('notes-upload-size-');
    addTearDown(() => dir.delete(recursive: true));
    final repo = NoteRepository(db);
    final server = FakeCloudServer()..state = 'empty';
    final sessions = MemoryCloudSessionStore()
      ..session = const CloudSession(
        deviceId: 'test-device',
        access: 'fake',
        accessExp: 0,
        refresh: 'fake',
      );
    final service = CloudService(
      repo: repo,
      api: server,
      sessions: sessions,
      dataDir: dir.path,
      deviceName: 'Synthetic',
      loginLauncher: null,
      unavailable: false,
    );
    addTearDown(service.dispose);
    for (var i = 1; i <= 2; i++) {
      repo.createNote(
        id: 'd0000000-0000-4000-8000-00000000000$i',
        title: 'Unicode "quote" \\ snow 雪 😀',
        body: jsonEncode([
          {'insert': '${'雪' * 43_440}\n'},
        ]),
      );
    }

    const legacyId = 'existing imported id';
    repo.createNote(id: legacyId, title: 'local legacy note');
    await service.uploadLibrary(await service.createVerifiedBackup());
    expect(repo.getNote(legacyId)?.title, 'local legacy note');
    expect(service.status.needsAttention, isTrue);
    expect(service.status.quarantinedRows, 1);
    final restored = CloudService(
      repo: repo,
      api: server,
      sessions: sessions,
      dataDir: dir.path,
      deviceName: 'Synthetic',
      loginLauncher: null,
      unavailable: false,
    );
    addTearDown(restored.dispose);
    expect(restored.status.needsAttention, isTrue);
    expect(
      restored.status.lastError,
      contains('1 cloud record needs attention'),
    );
    expect(server.records, hasLength(2));
    expect(server.pushBodySizes, hasLength(2));
    expect(server.pushBodySizes, everyElement(lessThanOrEqualTo(256 * 1024)));
  });

  test(
    'a Retry-After upload failure keeps the confirmed upload resumable',
    () async {
      final db = AppDatabase.open(null);
      addTearDown(db.close);
      final repo = NoteRepository(db);
      repo.createNote(
        id: 'd0000000-0000-4000-8000-000000000085',
        title: 'synthetic upload retry',
      );
      final server = FakeCloudServer()
        ..state = 'empty'
        ..pushFault = (_) => CloudApiException(
          CloudErrorKind.rateLimited,
          'Cloud is temporarily busy.',
          retryAfter: const Duration(seconds: 45),
        );
      final dir = await Directory.systemTemp.createTemp('notes-upload-retry-');
      addTearDown(() => dir.delete(recursive: true));
      var now = DateTime.utc(2026, 1, 1);
      final service = CloudService(
        repo: repo,
        api: server,
        sessions: MemoryCloudSessionStore()
          ..session = const CloudSession(
            deviceId: 'test-device',
            access: 'fake',
            accessExp: 0,
            refresh: 'fake',
          ),
        dataDir: dir.path,
        deviceName: 'Synthetic',
        loginLauncher: null,
        unavailable: false,
        clock: () => now,
      );
      addTearDown(service.dispose);
      final backup = await service.createVerifiedBackup();

      await expectLater(
        service.uploadLibrary(backup),
        throwsA(
          isA<CloudApiException>()
              .having((e) => e.kind, 'kind', CloudErrorKind.rateLimited)
              .having(
                (e) => e.retryAfter,
                'retryAfter',
                const Duration(seconds: 45),
              ),
        ),
      );
      expect(server.state, 'uploading');
      expect(server.records, isEmpty);
      expect(server.pushCalls, 1);
      expect(db.getMeta('cloud.phase'), 'uploading');

      await expectLater(
        service.uploadLibrary(backup),
        throwsA(
          isA<CloudApiException>().having(
            (e) => e.retryAfter,
            'retryAfter',
            const Duration(seconds: 45),
          ),
        ),
      );
      expect(server.pushCalls, 1);

      now = now.add(const Duration(seconds: 45));
      server.pushFault = null;
      await service.uploadLibrary(backup);

      expect(server.state, 'ready');
      expect(server.records, hasLength(1));
    },
  );

  test('polling pulls only on head advance and local edits debounce', () async {
    final db = AppDatabase.open(null);
    addTearDown(db.close);
    final repo = NoteRepository(db), server = FakeCloudServer();
    db.transaction(() {
      db.setMeta('cloud.library_id', server.libraryId);
      db.setMeta('cloud.enabled', 'on');
    });
    final sessions = MemoryCloudSessionStore()
      ..session = const CloudSession(
        deviceId: 'test-device',
        access: 'a',
        accessExp: 1,
        refresh: 'r',
      );
    final timers = <_ManualTimer>[];
    var now = DateTime.utc(2026, 1, 1);
    final service = CloudService(
      repo: repo,
      api: server,
      sessions: sessions,
      dataDir: '',
      deviceName: 'Synthetic',
      loginLauncher: null,
      unavailable: false,
      clock: () => now,
      timerFactory: (duration, callback) {
        final timer = _ManualTimer(duration, callback);
        timers.add(timer);
        return timer;
      },
      periodicTimerFactory: (duration, callback) {
        final timer = _ManualTimer(duration, callback, periodic: true);
        timers.add(timer);
        return timer;
      },
      platformIsAndroid: () => false,
    );
    addTearDown(service.dispose);

    await service.start();
    final startingChanges = server.changesCalls;
    final poll = timers.singleWhere((t) => t.duration == cloudPollVisible);
    poll.fire();
    await Future<void>.delayed(const Duration(milliseconds: 5));
    expect(server.headCalls, 1);
    expect(server.changesCalls, startingChanges);
    final sourceDb = AppDatabase.open(null);
    addTearDown(sourceDb.close);
    final source = NoteRepository(sourceDb);
    final remote = source.createNote(
      id: '00000000-0000-4000-8000-000000000090',
      title: 'remote',
    );
    final remoteRow = source.getRecord(remote.id)!.toJson();
    server.seq = 1;
    server.records['note:${remote.id}'] = CloudRecord(
      kind: 'note',
      id: remote.id,
      rev: 1,
      seq: 1,
      digest: recordDigest(remoteRow),
      row: remoteRow,
    );
    poll.fire();
    await Future<void>.delayed(const Duration(milliseconds: 5));
    expect(repo.getNote(remote.id)?.title, 'remote');
    final afterAdvance = server.changesCalls;
    now = now.add(const Duration(hours: 1));
    poll.fire();
    await Future<void>.delayed(const Duration(milliseconds: 5));
    expect(server.changesCalls, afterAdvance + 1);
    await service.lifecycleChanged(resumed: false, paused: true);
    repo.createNote(title: 'edited');
    final debounce = timers.last;
    expect(debounce.duration, cloudSaveDelay);
    final headCalls = server.headCalls;
    server.responseDelay = const Duration(milliseconds: 10);
    debounce.fire();
    poll.fire();
    expect(server.headCalls, headCalls);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(server.records, hasLength(2));
  });

  test(
    'a linked library mismatch stops sync and preserves local rows',
    () async {
      final db = AppDatabase.open(null);
      addTearDown(db.close);
      final repo = NoteRepository(db);
      final note = repo.createNote(title: 'local synthetic note');
      final server = FakeCloudServer()..libraryId = 'replacement-library';
      db.transaction(() {
        db.setMeta('cloud.library_id', 'old-library');
        db.setMeta('cloud.enabled', 'on');
      });
      final service = CloudService(
        repo: repo,
        api: server,
        sessions: MemoryCloudSessionStore()
          ..session = const CloudSession(
            deviceId: 'test-device',
            access: 'a',
            accessExp: 1,
            refresh: 'r',
          ),
        dataDir: '',
        deviceName: 'Synthetic',
        loginLauncher: null,
        unavailable: false,
      );
      addTearDown(service.dispose);
      final sequence = db.currentSeq;

      await service.start();

      expect(service.needsRelink, isTrue);
      expect(service.status.lastError, contains('Re-link before syncing'));
      expect(db.getMeta('cloud.library_id'), 'old-library');
      expect(db.currentSeq, sequence);
      expect(repo.getNote(note.id)?.title, 'local synthetic note');
      expect(db.select('SELECT * FROM cloud_notes'), isEmpty);
    },
  );

  test(
    'a head poll surfaces library mismatch and stops its poll timer',
    () async {
      final db = AppDatabase.open(null);
      addTearDown(db.close);
      final repo = NoteRepository(db);
      final server = FakeCloudServer();
      db.transaction(() {
        db.setMeta('cloud.library_id', server.libraryId);
        db.setMeta('cloud.enabled', 'on');
      });
      final timers = <_ManualTimer>[];
      final service = CloudService(
        repo: repo,
        api: server,
        sessions: MemoryCloudSessionStore()
          ..session = const CloudSession(
            deviceId: 'test-device',
            access: 'a',
            accessExp: 1,
            refresh: 'r',
          ),
        dataDir: '',
        deviceName: 'Synthetic',
        loginLauncher: null,
        unavailable: false,
        timerFactory: (duration, callback) {
          final timer = _ManualTimer(duration, callback);
          timers.add(timer);
          return timer;
        },
        periodicTimerFactory: (duration, callback) {
          final timer = _ManualTimer(duration, callback, periodic: true);
          timers.add(timer);
          return timer;
        },
      );
      addTearDown(service.dispose);
      await service.start();
      final poll = timers.singleWhere((t) => t.duration == cloudPollVisible);
      final localSequence = db.currentSeq;
      server.libraryId = 'replacement-library';

      poll.fire();
      await Future<void>.delayed(const Duration(milliseconds: 5));

      expect(service.needsRelink, isTrue);
      expect(
        service.status.lastError,
        contains('linked cloud library has changed'),
      );
      expect(poll.isActive, isFalse);
      expect(db.getMeta('cloud.library_id'), 'test-library');
      expect(db.currentSeq, localSequence);
      expect(db.select('SELECT * FROM cloud_notes'), isEmpty);

      final requestsAtMismatch = server.requestCount;
      await service.syncNow();
      expect(server.requestCount, requestsAtMismatch);
    },
  );

  test(
    'a detected library mismatch is visible after service restart',
    () async {
      final db = AppDatabase.open(null);
      addTearDown(db.close);
      final repo = NoteRepository(db);
      final server = FakeCloudServer();
      db.transaction(() {
        db.setMeta('cloud.library_id', server.libraryId);
        db.setMeta('cloud.enabled', 'on');
      });
      final sessions = MemoryCloudSessionStore()
        ..session = const CloudSession(
          deviceId: 'test-device',
          access: 'a',
          accessExp: 1,
          refresh: 'r',
        );
      final first = CloudService(
        repo: repo,
        api: server,
        sessions: sessions,
        dataDir: '',
        deviceName: 'Synthetic',
        loginLauncher: null,
        unavailable: false,
      );
      addTearDown(first.dispose);
      await first.start();
      server.libraryId = 'replacement-library';
      await first.start();
      expect(first.needsRelink, isTrue);
      final callsAfterMismatch = server.requestCount;

      final restarted = CloudService(
        repo: repo,
        api: server,
        sessions: sessions,
        dataDir: '',
        deviceName: 'Synthetic',
        loginLauncher: null,
        unavailable: false,
      );
      addTearDown(restarted.dispose);
      await restarted.start();

      expect(restarted.needsRelink, isTrue);
      expect(server.requestCount, callsAfterMismatch);
    },
  );

  test(
    'retry delays progress through the backoff ladder and reset on success',
    () async {
      final db = AppDatabase.open(null);
      addTearDown(db.close);
      final repo = NoteRepository(db), server = FakeCloudServer();
      db.transaction(() {
        db.setMeta('cloud.library_id', server.libraryId);
        db.setMeta('cloud.enabled', 'on');
      });
      final sessions = MemoryCloudSessionStore()
        ..session = const CloudSession(
          deviceId: 'test-device',
          access: 'a',
          accessExp: 1,
          refresh: 'r',
        );
      final timers = <_ManualTimer>[];
      var now = DateTime.utc(2026, 1, 1);
      final service = CloudService(
        repo: repo,
        api: server,
        sessions: sessions,
        dataDir: '',
        deviceName: 'Synthetic',
        loginLauncher: null,
        unavailable: false,
        clock: () => now,
        timerFactory: (duration, callback) {
          final timer = _ManualTimer(duration, callback);
          timers.add(timer);
          return timer;
        },
        periodicTimerFactory: (duration, callback) {
          final timer = _ManualTimer(duration, callback);
          timers.add(timer);
          return timer;
        },
      );
      addTearDown(service.dispose);
      await service.start();
      server.failStatusAtRequest = server.requestCount + 1;
      repo.createNote(title: 'synthetic');
      timers.lastWhere((t) => t.duration == cloudSaveDelay).fire();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      var retry = timers.last;
      expect(retry.duration, const Duration(seconds: 30));
      for (final seconds in [120, 600, 1800]) {
        server.failStatusAtRequest = server.requestCount + 1;
        now = now.add(retry.duration);
        retry.fire();
        await Future<void>.delayed(const Duration(milliseconds: 5));
        retry = timers.last;
        expect(retry.duration, Duration(seconds: seconds));
      }
      server.failStatusAtRequest = null;
      now = now.add(retry.duration);
      retry.fire();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      server.failStatusAtRequest = server.requestCount + 1;
      repo.createNote(title: 'after recovery');
      timers.lastWhere((t) => t.duration == cloudSaveDelay).fire();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      expect(timers.last.duration, const Duration(seconds: 30));
    },
  );

  test('Android pause stops polling and resume starts sync again', () async {
    final db = AppDatabase.open(null);
    addTearDown(db.close);
    final repo = NoteRepository(db), server = FakeCloudServer();
    db.transaction(() {
      db.setMeta('cloud.library_id', server.libraryId);
      db.setMeta('cloud.enabled', 'on');
    });
    final sessions = MemoryCloudSessionStore()
      ..session = const CloudSession(
        deviceId: 'test-device',
        access: 'a',
        accessExp: 1,
        refresh: 'r',
      );
    final timers = <_ManualTimer>[];
    final service = CloudService(
      repo: repo,
      api: server,
      sessions: sessions,
      dataDir: '',
      deviceName: 'Synthetic',
      loginLauncher: null,
      unavailable: false,
      timerFactory: (duration, callback) {
        final timer = _ManualTimer(duration, callback);
        timers.add(timer);
        return timer;
      },
      periodicTimerFactory: (duration, callback) {
        final timer = _ManualTimer(duration, callback);
        timers.add(timer);
        return timer;
      },
      platformIsAndroid: () => true,
    );
    addTearDown(service.dispose);
    await service.start();
    final poll = timers.singleWhere((t) => t.duration == cloudPollVisible);
    await service.lifecycleChanged(resumed: false, paused: true);
    expect(poll.isActive, isFalse);
    final timerCount = timers.length;
    repo.createNote(title: 'while paused');
    expect(timers.length, timerCount);
    await service.lifecycleChanged(resumed: true, paused: false);
    expect(server.records, hasLength(1));
    await service.stop();
    expect(timers.every((timer) => !timer.isActive), isTrue);
  });

  group('automatic sync timing', () {
    late AppDatabase db;
    late NoteRepository repo;
    late FakeCloudServer server;
    late List<_ManualTimer> timers;
    late DateTime now;
    late CloudService service;
    var serviceDisposedManually = false;

    Future<void> open({bool android = false}) async {
      db = AppDatabase.open(null);
      addTearDown(db.close);
      repo = NoteRepository(db);
      server = FakeCloudServer();
      timers = [];
      now = DateTime.utc(2026, 1, 1);
      serviceDisposedManually = false;
      db.transaction(() {
        db.setMeta('cloud.library_id', server.libraryId);
        db.setMeta('cloud.enabled', 'on');
      });
      service = CloudService(
        repo: repo,
        api: server,
        sessions: MemoryCloudSessionStore()
          ..session = const CloudSession(
            deviceId: 'test-device',
            access: 'a',
            accessExp: 1,
            refresh: 'r',
          ),
        dataDir: '',
        deviceName: 'Synthetic',
        loginLauncher: null,
        unavailable: false,
        clock: () => now,
        timerFactory: (duration, callback) {
          final timer = _ManualTimer(duration, callback);
          timers.add(timer);
          return timer;
        },
        periodicTimerFactory: (duration, callback) {
          final timer = _ManualTimer(duration, callback, periodic: true);
          timers.add(timer);
          return timer;
        },
        platformIsAndroid: () => android,
      );
      addTearDown(() {
        if (!serviceDisposedManually) service.dispose();
      });
      await service.start();
    }

    Future<void> settle() =>
        Future<void>.delayed(const Duration(milliseconds: 5));

    test('a burst of saves is pushed after a short pause, never later than the maximum wait', () async {
      await open();
      repo.createNote(title: 'one');
      expect(timers.last.duration, cloudSaveDelay);
      now = now.add(const Duration(milliseconds: 1500));
      repo.createNote(title: 'two');
      expect(timers.last.duration, cloudSaveDelay);
      now = now.add(const Duration(seconds: 7));
      repo.createNote(title: 'three');
      // 8.5 s since the first save: only 1.5 s of the 10 s maximum are left.
      expect(timers.last.duration, const Duration(milliseconds: 1500));
      now = now.add(const Duration(seconds: 3));
      repo.createNote(title: 'four');
      expect(timers.last.duration, Duration.zero);
    });

    test('rows applied from the cloud do not schedule another push', () async {
      await open();
      final source = NoteRepository(AppDatabase.open(null));
      addTearDown(source.db.close);
      final remote = source.createNote(
        id: '00000000-0000-4000-8000-000000000092',
        title: 'remote',
      );
      final row = source.getRecord(remote.id)!.toJson();
      server.seq = 1;
      server.records['note:${remote.id}'] = CloudRecord(
        kind: 'note',
        id: remote.id,
        rev: 1,
        seq: 1,
        digest: recordDigest(row),
        row: row,
      );
      final pushTimers = timers
          .where((t) => t.duration == cloudSaveDelay)
          .length;
      timers.singleWhere((t) => t.duration == cloudPollVisible).fire();
      await settle();
      expect(repo.getNote(remote.id)?.title, 'remote');
      expect(
        timers.where((t) => t.duration == cloudSaveDelay).length,
        pushTimers,
      );
    });

    test(
      'Android pushes waiting edits before it stops syncing in the background',
      () async {
        await open(android: true);
        repo.createNote(title: 'saved just before leaving the app');
        expect(server.records, isEmpty);
        await service.lifecycleChanged(resumed: false, paused: true);
        expect(server.records, hasLength(1));
        expect(timers.every((t) => !t.isActive), isTrue);
      },
    );

    test(
      'a successful head poll does not bypass an active retry deadline',
      () async {
        await open();
        server
          ..failStatusAtRequest = server.requestCount + 1
          ..failRetryAfter = '45';
        repo.createNote(title: 'edited while offline');
        timers.lastWhere((t) => t.duration == cloudSaveDelay).fire();
        await settle();
        final retry = timers.lastWhere(
          (t) => t.duration == const Duration(seconds: 45),
        );
        expect(server.records, isEmpty);
        server.failStatusAtRequest = null;
        final headCalls = server.headCalls;
        final requests = server.requestCount;
        now = now.add(const Duration(seconds: 20));
        timers.singleWhere((t) => t.duration == cloudPollVisible).fire();
        await settle();
        expect(server.headCalls, headCalls);
        expect(server.requestCount, requests);
        expect(server.records, isEmpty);
        expect(retry.isActive, isTrue);
        now = now.add(const Duration(seconds: 25));
        retry.fire();
        await settle();
        expect(server.records, hasLength(1));
        expect(retry.isActive, isFalse);
      },
    );

    test('honors Retry-After while allowing explicit Sync now', () async {
      await open();
      server
        ..failStatusAtRequest = server.requestCount + 1
        ..failRetryAfter = '45';
      repo.createNote(title: 'retry-after synthetic note');
      timers.lastWhere((t) => t.duration == cloudSaveDelay).fire();
      await settle();
      final retry = timers.last;
      expect(retry.duration, const Duration(seconds: 45));
      expect(server.records, isEmpty);

      now = now.add(const Duration(seconds: 20));
      final headCalls = server.headCalls;
      timers.singleWhere((t) => t.duration == cloudPollVisible).fire();
      await settle();
      expect(server.headCalls, headCalls);
      expect(server.records, isEmpty);
      expect(retry.isActive, isTrue);

      await service.syncNow();
      expect(server.records, hasLength(1));
      expect(retry.isActive, isFalse);
    });

    test(
      'queued reruns and app resume keep the active retry deadline',
      () async {
        await open(android: true);
        server
          ..responseDelay = const Duration(milliseconds: 30)
          ..failAtRequest = server.requestCount + 1;
        final before = server.requestCount;
        repo.createNote(title: 'first queued edit');
        timers.lastWhere((t) => t.duration == cloudSaveDelay).fire();
        await Future<void>.delayed(const Duration(milliseconds: 5));
        repo.createNote(title: 'second queued edit');
        timers.lastWhere((t) => t.duration == cloudSaveDelay).fire();
        await Future<void>.delayed(const Duration(milliseconds: 60));

        expect(server.requestCount, before + 1);
        expect(server.records, isEmpty);
        final retry = timers.lastWhere(
          (t) => t.duration == const Duration(seconds: 30),
        );
        expect(retry.isActive, isTrue);

        await service.lifecycleChanged(resumed: false, paused: true);
        now = now.add(const Duration(seconds: 10));
        await service.lifecycleChanged(resumed: true, paused: false);
        expect(server.requestCount, before + 1);
        expect(server.records, isEmpty);
        final resumedRetry = timers.lastWhere(
          (t) => t.duration == const Duration(seconds: 20),
        );
        now = now.add(const Duration(seconds: 20));
        resumedRetry.fire();
        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect(server.records, hasLength(2));

        await service.stop();
        expect(timers.every((timer) => !timer.isActive), isTrue);
      },
    );

    test('a queued manual rerun waits for a Retry-After returned by the active run', () async {
      await open(android: true);
      server
        ..responseDelay = const Duration(milliseconds: 30)
        ..failAtRequest = null
        ..failStatusAtRequest = server.requestCount + 1
        ..failRetryAfter = '45';
      final requestsBefore = server.requestCount;
      repo.createNote(title: 'first queued manual edit');
      timers.lastWhere((t) => t.duration == cloudSaveDelay).fire();
      await Future<void>.delayed(const Duration(milliseconds: 5));

      final manual = service.syncNow();
      await Future<void>.delayed(const Duration(milliseconds: 60));
      await manual;

      expect(server.requestCount, requestsBefore + 1);
      expect(server.records, isEmpty);
      expect(
        timers.where(
          (t) => t.duration == const Duration(seconds: 45) && t.isActive,
        ),
        hasLength(1),
      );
    });

    for (final action in ['stop', 'dispose']) {
      test('$action cancels retry, debounce, and head timers', () async {
        await open();
        server
          ..failStatusAtRequest = server.requestCount + 1
          ..failRetryAfter = '45';
        repo.createNote(title: 'first timer edit');
        timers.lastWhere((t) => t.duration == cloudSaveDelay).fire();
        await settle();
        final retry = timers.singleWhere(
          (t) => t.duration == const Duration(seconds: 45),
        );
        repo.createNote(title: 'pending debounce timer');
        final debounce = timers.lastWhere((t) => t.duration == cloudSaveDelay);
        final poll = timers.singleWhere((t) => t.duration == cloudPollVisible);
        expect(retry.isActive, isTrue);
        expect(debounce.isActive, isTrue);
        expect(poll.isActive, isTrue);

        if (action == 'stop') {
          await service.stop();
        } else {
          serviceDisposedManually = true;
          service.dispose();
          await settle();
        }

        expect(retry.isActive, isFalse);
        expect(debounce.isActive, isFalse);
        expect(poll.isActive, isFalse);
        expect(timers.every((timer) => !timer.isActive), isTrue);
      });
    }

    test('a minimised or backgrounded window polls less often', () async {
      await open();
      expect(
        timers.where((t) => t.duration == cloudPollVisible && t.isActive),
        hasLength(1),
      );
      await service.lifecycleChanged(
        resumed: false,
        paused: false,
        hidden: true,
      );
      expect(
        timers.where((t) => t.duration == cloudPollHidden && t.isActive),
        hasLength(1),
      );
      expect(
        timers.where((t) => t.duration == cloudPollVisible && t.isActive),
        isEmpty,
      );
      await service.lifecycleChanged(resumed: true, paused: false);
      expect(
        timers.where((t) => t.duration == cloudPollVisible && t.isActive),
        hasLength(1),
      );
      expect(
        timers.where((t) => t.duration == cloudPollHidden && t.isActive),
        isEmpty,
      );
      // An unfocused but visible window keeps the fast poll.
      await service.lifecycleChanged(resumed: false, paused: false);
      expect(
        timers.where((t) => t.duration == cloudPollVisible && t.isActive),
        hasLength(1),
      );
    });
  });

  test(
    'upload uses its verified rows and starts ongoing sync for later edits',
    () async {
      final db = AppDatabase.open(null);
      addTearDown(db.close);
      final repo = NoteRepository(db);
      final note = repo.createNote(
        id: '00000000-0000-4000-8000-000000000091',
        title: 'snapshot',
      );
      final server = FakeCloudServer()
        ..state = 'uploading'
        ..uploaderDeviceId = 'test-device';
      db.transaction(() {
        db.setMeta('cloud.library_id', server.libraryId);
        db.setMeta('cloud.phase', 'uploading');
      });
      final sessions = MemoryCloudSessionStore()
        ..session = CloudSession(
          deviceId: 'test-device',
          access: 'access',
          accessExp: 9999999999,
          refresh: 'r1.${'A' * 43}.${'B' * 43}',
        );
      final directory = await Directory.systemTemp.createTemp(
        'notes-cloud-service-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final service = CloudService(
        repo: repo,
        api: server,
        sessions: sessions,
        dataDir: directory.path,
        deviceName: 'Synthetic',
        loginLauncher: null,
        unavailable: false,
      );
      addTearDown(service.dispose);
      final snapshotBackup = await service.createVerifiedBackup();
      server.beforeMarkReady = () async {
        expect(server.records['note:${note.id}']?.row['title'], 'snapshot');
        final current = repo.getRecord(note.id)!;
        repo.saveContent(
          note.id,
          title: 'later edit',
          body: jsonEncode([
            {'insert': 'changed\n'},
          ]),
          base: current.contentVv,
        );
      };

      await service.uploadLibrary(snapshotBackup);

      expect(server.state, 'ready');
      expect(server.records['note:${note.id}']?.row['title'], 'later edit');
      expect(service.status.pendingRows, 0);
      expect(service.status.phase, CloudPhase.ready);
    },
  );
}

class _ManualTimer implements Timer {
  _ManualTimer(this.duration, this.callback, {this.periodic = false});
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

Future<_HttpUploadFixture> _httpUploadFixture({
  required String deviceId,
  String initialState = 'empty',
  String? uploaderDeviceId,
  bool uploaderActive = false,
  bool loseNextInitResponse = false,
}) async {
  final db = AppDatabase.open(null);
  addTearDown(db.close);
  final repo = NoteRepository(db);
  final sessions = MemoryCloudSessionStore()
    ..session = CloudSession(
      deviceId: deviceId,
      access: 'test-access',
      accessExp: 9999999999,
      refresh: 'test-refresh',
    );
  final server =
      _HttpClassifyingFakeCloudServer(deviceId: deviceId, sessions: sessions)
        ..state = initialState
        ..uploaderDeviceId = uploaderDeviceId
        ..loseNextInitResponse = loseNextInitResponse;
  if (uploaderActive && uploaderDeviceId != null) {
    server.activeDeviceIds.add(uploaderDeviceId);
  }
  await server.startHttpApi();
  addTearDown(server.closeHttpServer);
  final directory = await Directory.systemTemp.createTemp('notes-http-upload-');
  addTearDown(() => directory.delete(recursive: true));
  final service = CloudService(
    repo: repo,
    api: server,
    sessions: sessions,
    dataDir: directory.path,
    deviceName: 'Synthetic',
    loginLauncher: null,
    unavailable: false,
  );
  addTearDown(service.dispose);
  return _HttpUploadFixture(db, repo, server, service);
}

class _HttpUploadFixture {
  const _HttpUploadFixture(this.db, this.repo, this.server, this.service);

  final AppDatabase db;
  final NoteRepository repo;
  final _HttpClassifyingFakeCloudServer server;
  final CloudService service;
}

class _HttpClassifyingFakeCloudServer extends FakeCloudServer {
  _HttpClassifyingFakeCloudServer({
    required super.deviceId,
    required this.sessions,
  });

  final MemoryCloudSessionStore sessions;
  HttpCloudApi? _httpApi;
  bool loseNextInitResponse = false;

  Future<void> startHttpApi() async {
    final url = await startHttpServer();
    _httpApi = HttpCloudApi(baseUrl: url, sessions: sessions);
  }

  @override
  Future<Map<String, Object?>> initLibrary() async {
    final result = await _httpApi!.initLibrary();
    if (loseNextInitResponse) {
      loseNextInitResponse = false;
      throw const CloudApiException(
        CloudErrorKind.network,
        'Injected lost init response.',
      );
    }
    return result;
  }

  @override
  Future<Map<String, Object?>> recoverUpload(
    String id,
    int expectedSeq,
    String previousUploaderDeviceId,
  ) => _httpApi!.recoverUpload(id, expectedSeq, previousUploaderDeviceId);

  @override
  Future<void> closeHttpServer() async {
    _httpApi?.close();
    _httpApi = null;
    await super.closeHttpServer();
  }
}
