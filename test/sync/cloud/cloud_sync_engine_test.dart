import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:notes/data/app_database.dart';
import 'package:notes/data/note_repository.dart';
import 'package:notes/sync/cloud/cloud_api.dart';
import 'package:notes/sync/cloud/cloud_sync_engine.dart';
import 'package:notes/sync/cloud/record_digest.dart';
import 'package:notes/sync/peers.dart';

import '../../support/fake_cloud_server.dart';
import 'fake_http_client.dart';

void main() {
  test(
    'a null change-page library ID is surfaced as a missing library',
    () async {
      final db = AppDatabase.open(null);
      addTearDown(db.close);
      final repo = NoteRepository(db);
      db.transaction(() => db.setMeta('cloud.library_id', 'linked-library'));
      final api = HttpCloudApi(
        baseUrl: Uri.parse('https://worker.example.invalid'),
        sessions: MemoryCloudSessionStore(),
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

      await expectLater(
        CloudSyncEngine(repo, api).sync(),
        throwsA(
          isA<CloudApiException>().having(
            (error) => error.kind,
            'kind',
            CloudErrorKind.libraryMissing,
          ),
        ),
      );
      expect(db.getMeta('cloud.pull_seq'), isNull);
    },
  );

  test(
    'a blob upload No library response escapes attachment handling',
    () async {
      final db = AppDatabase.open(null);
      addTearDown(db.close);
      final repo = NoteRepository(db);
      final source = repo.putAttachment(
        Uint8List.fromList([1, 2, 3]),
        'image/test',
      );
      repo.createNote(
        id: '00000000-0000-4000-8000-00000000e101',
        title: 'attachment reference',
        body: jsonEncode([
          {
            'insert': {'image': source},
          },
          {'insert': '\n'},
        ]),
      );
      db.transaction(() => db.setMeta('cloud.library_id', 'linked-library'));
      final hash = source.substring(attachmentScheme.length);
      final api = HttpCloudApi(
        baseUrl: Uri.parse('https://worker.example.invalid'),
        sessions: MemoryCloudSessionStore(),
        client: ScriptedHttpClient((_, uri) {
          if (uri.path == '/v1/changes') {
            return (
              status: 200,
              body: '{"libraryId":"linked-library","rows":[],"next":0,"more":false,"head":0}',
            );
          }
          if (uri.path == '/v1/blobs/check') {
            return (status: 200, body: '{"missing":["$hash"],"partial":{}}');
          }
          return (
            status: 404,
            body: '{"error":"library","message":"No library"}',
          );
        }),
      );
      addTearDown(api.close);

      await expectLater(
        CloudSyncEngine(repo, api).sync(),
        throwsA(
          isA<CloudApiException>().having(
            (error) => error.kind,
            'kind',
            CloudErrorKind.libraryMissing,
          ),
        ),
      );
    },
  );

  test(
    'explicit push row rejection is isolated and clears after a repair',
    () async {
      final db = AppDatabase.open(null);
      addTearDown(db.close);
      final repo = NoteRepository(db);
      final server = FakeCloudServer();
      db.transaction(() => db.setMeta('cloud.library_id', server.libraryId));
      final engine = CloudSyncEngine(repo, server);
      const bad = 'd0000000-0000-4000-8000-00000000000a';
      const good = 'd0000000-0000-4000-8000-00000000000b';
      repo.createNote(id: bad, title: 'rejected');
      repo.createNote(id: good, title: 'healthy');
      server.pushFault = (rows) =>
          rows.any((row) => row.row['title'] == 'rejected')
          ? const CloudApiException(
              CloudErrorKind.pushRowTooLarge,
              'Rejected row.',
            )
          : null;

      await engine.sync();
      expect(server.pushCalls, 3); // whole group, rejected row, healthy row
      expect(server.records.keys, ['note:$good']);
      expect(engine.pushSeq, 0);
      expect(CloudSyncEngine(repo, server).oversizedRows, {'note:$bad'});
      final note = repo.getNote(bad)!;
      repo.saveContent(
        bad,
        title: 'repaired',
        body: note.body,
        base: note.contentVv,
      );
      await engine.sync();
      expect(server.records['note:$bad']!.row['title'], 'repaired');
      expect(server.records['note:$good']!.rev, 1);
      expect(engine.oversizedRows, isEmpty);
      expect(engine.pushSeq, db.currentSeq);
    },
  );

  test(
    'network, rate limit and revocation never split or blame push rows',
    () async {
      final db = AppDatabase.open(null);
      addTearDown(db.close);
      final repo = NoteRepository(db);
      final server = FakeCloudServer();
      db.transaction(() => db.setMeta('cloud.library_id', server.libraryId));
      final engine = CloudSyncEngine(repo, server);
      repo.createNote(title: 'one');
      repo.createNote(title: 'two');
      for (final kind in [
        CloudErrorKind.network,
        CloudErrorKind.rateLimited,
        CloudErrorKind.unauthorized,
      ]) {
        final before = server.pushCalls;
        server.pushFault = (_) => CloudApiException(
          kind,
          'Synthetic request failure.',
          retryAfter: const Duration(seconds: 8),
        );
        await expectLater(
          engine.sync(),
          throwsA(
            isA<CloudApiException>()
                .having((e) => e.kind, 'kind', kind)
                .having(
                  (e) => e.retryAfter,
                  'backoff',
                  const Duration(seconds: 8),
                ),
          ),
        );
        expect(server.pushCalls, before + 1);
        expect(server.records, isEmpty);
        expect(engine.quarantinedRows, 0);
        expect(engine.oversizedRows, isEmpty);
        expect(engine.pushSeq, 0);
      }
      server.pushFault = null;
      await engine.sync();
      expect(server.records, hasLength(2));
    },
  );

  test(
    'push splits at the UTF-8 request ceiling including its envelope',
    () async {
      final db = AppDatabase.open(null);
      addTearDown(db.close);
      final repo = NoteRepository(db);
      final server = FakeCloudServer();
      db.transaction(() => db.setMeta('cloud.library_id', server.libraryId));

      for (var i = 1; i <= 2; i++) {
        repo.createNote(
          id: 'd0000000-0000-4000-8000-00000000000$i',
          title: 'Unicode "quote" \\ snow 雪 😀',
          body: jsonEncode([
            {'insert': '${'雪' * 43_440}\n'},
          ]),
        );
      }

      await CloudSyncEngine(repo, server, nowMs: () => 1800000000000).sync();
      expect(server.records, hasLength(2));
      expect(server.pushBodySizes, hasLength(2));
      expect(server.pushBodySizes, everyElement(lessThanOrEqualTo(256 * 1024)));
    },
  );

  test('local note pushes once and a second device pulls it', () async {
    final dbA = AppDatabase.open(null);
    final dbB = AppDatabase.open(null);
    addTearDown(dbA.close);
    addTearDown(dbB.close);
    final a = NoteRepository(dbA);
    final b = NoteRepository(dbB);
    a.createNote(
      title: 'synthetic',
      id: '00000000-0000-4000-8000-000000000001',
    );
    final server = FakeCloudServer();
    dbA.transaction(() => dbA.setMeta('cloud.library_id', server.libraryId));
    dbB.transaction(() => dbB.setMeta('cloud.library_id', server.libraryId));

    await CloudSyncEngine(a, server).sync();
    expect(server.records, hasLength(1));
    await CloudSyncEngine(b, server).sync();
    expect(
      b.getNote('00000000-0000-4000-8000-000000000001')?.title,
      'synthetic',
    );
    expect(dbB.getMeta('cloud.pull_seq'), '1');
  });

  test('lost push response is safe to retry by digest', () async {
    final db = AppDatabase.open(null);
    addTearDown(db.close);
    final repo = NoteRepository(db);
    repo.createNote(
      title: 'synthetic',
      id: '00000000-0000-4000-8000-000000000002',
    );
    final server = FakeCloudServer()..dropNextPushResponse = true;
    db.transaction(() => db.setMeta('cloud.library_id', server.libraryId));
    final engine = CloudSyncEngine(repo, server);
    await expectLater(engine.sync(), throwsA(anything));
    await engine.sync();
    expect(server.records, hasLength(1));
    expect(
      server.records.values.single.digest,
      recordDigest(repo.getRecord('00000000-0000-4000-8000-000000000002')!),
    );
  });

  test('a missing server row resets its revision and is reinserted', () async {
    final db = AppDatabase.open(null);
    addTearDown(db.close);
    final repo = NoteRepository(db);
    const id = '00000000-0000-4000-8000-000000000012';
    repo.createNote(title: 'before', id: id);
    final server = FakeCloudServer();
    db.transaction(() => db.setMeta('cloud.library_id', server.libraryId));
    final engine = CloudSyncEngine(repo, server);

    await engine.sync();
    server.records.remove(
      'note:$id',
    ); // Model a server row lost after a local ack.
    db.transaction(() => db.setMeta('cloud.pull_seq', '${server.seq}'));
    final current = repo.getNote(id)!;
    repo.saveContent(
      id,
      title: 'after',
      body: current.body,
      base: current.contentVv,
    );

    await engine.sync();

    expect(server.records['note:$id']?.row['title'], 'after');
    expect(server.records['note:$id']?.rev, 1);
    expect(
      db.select("SELECT id FROM cloud_notes WHERE kind='note' AND id=?", [id]),
      hasLength(1),
    );
  });

  test(
    'future remote HLC stops sync without advancing cursor or clock',
    () async {
      final db = AppDatabase.open(null);
      addTearDown(db.close);
      final repo = NoteRepository(db);
      final sourceDb = AppDatabase.open(null);
      addTearDown(sourceDb.close);
      final source = NoteRepository(sourceDb);
      source.createNote(
        title: 'synthetic',
        id: '00000000-0000-4000-8000-000000000003',
      );
      final row = source
          .getRecord('00000000-0000-4000-8000-000000000003')!
          .toJson();
      final future =
          DateTime.now().millisecondsSinceEpoch +
          const Duration(days: 3).inMilliseconds;
      row['contentHlc'] =
          '${future.toRadixString(16).padLeft(12, '0')}0000-hostile';
      final server = FakeCloudServer()..seq = 1;
      server.records['note:${row['id']}'] = CloudRecord(
        kind: 'note',
        id: row['id'] as String,
        rev: 1,
        seq: 1,
        digest: recordDigest(row),
        row: row,
      );
      db.transaction(() => db.setMeta('cloud.library_id', server.libraryId));
      db.transaction(() => db.setMeta('cloud.pull_seq', '0'));

      await expectLater(
        CloudSyncEngine(repo, server).sync(),
        throwsA(
          isA<CloudApiException>().having(
            (e) => e.message,
            'message',
            contains("This device's or another device's clock looks wrong"),
          ),
        ),
      );
      expect(db.getMeta('cloud.pull_seq'), '0');
      expect(repo.getRecord(row['id'] as String), isNull);
      expect(db.clock.last.millis, lessThan(future));
    },
  );

  test(
    'clock skew on push conflict stops without quarantining the row',
    () async {
      final db = AppDatabase.open(null);
      addTearDown(db.close);
      final repo = NoteRepository(db);
      final server = FakeCloudServer();
      db.transaction(() => db.setMeta('cloud.library_id', server.libraryId));
      const id = '00000000-0000-4000-8000-000000000004';
      repo.createNote(id: id, title: 'base');
      final engine = CloudSyncEngine(repo, server);
      await engine.sync();

      final current = repo.getRecord(id)!;
      repo.saveContent(
        id,
        title: 'local edit',
        body: current.body,
        base: current.contentVv,
      );
      final future =
          DateTime.now().millisecondsSinceEpoch +
          const Duration(days: 3).inMilliseconds;
      final skewedRow = {
        ...server.records['note:$id']!.row,
        'title': 'skewed remote',
        'contentHlc':
            '${future.toRadixString(16).padLeft(12, '0')}0000-hostile',
      };
      server.beforeNextPush = () async {
        server.records['note:$id'] = CloudRecord(
          kind: 'note',
          id: id,
          rev: 2,
          seq: ++server.seq,
          digest: recordDigest(skewedRow),
          row: skewedRow,
        );
      };

      await expectLater(
        engine.sync(),
        throwsA(
          isA<CloudApiException>().having(
            (e) => e.message,
            'message',
            contains("This device's or another device's clock looks wrong"),
          ),
        ),
      );
      expect(engine.quarantinedRows, 0);
      expect(repo.getNote(id)!.title, 'local edit');
      expect(db.clock.last.millis, lessThan(future));
    },
  );

  test(
    'oversized edit replaces prior conflict issue on the same note',
    () async {
      final db = AppDatabase.open(null);
      addTearDown(db.close);
      final repo = NoteRepository(db);
      final server = FakeCloudServer();
      db.transaction(() => db.setMeta('cloud.library_id', server.libraryId));
      const id = '00000000-0000-4000-8000-000000000005';
      repo.createNote(id: id, title: 'base');
      final engine = CloudSyncEngine(repo, server);
      await engine.sync();

      final note = repo.getRecord(id)!;
      repo.saveContent(
        id,
        title: 'local conflict',
        body: note.body,
        base: note.contentVv,
      );
      server.pushFault = (rows) {
        final existing = server.records['note:$id']!;
        final row = {...existing.row, 'title': 'remote ${existing.rev + 1}'};
        server.records['note:$id'] = CloudRecord(
          kind: 'note',
          id: id,
          rev: existing.rev + 1,
          seq: ++server.seq,
          digest: recordDigest(row),
          row: row,
        );
        return null;
      };
      await engine.sync();
      expect(engine.quarantinedRows, 1);
      expect(engine.oversizedRows, isEmpty);

      server.pushFault = null;
      final after = repo.getRecord(id)!;
      repo.saveContent(
        id,
        title: 'now oversized',
        body: jsonEncode([
          {'insert': '${'x' * (181 * 1024)}\n'},
        ]),
        base: after.contentVv,
      );
      await engine.sync();
      expect(engine.oversizedRows, {'note:$id'});
      expect(engine.quarantinedRows, 0);
    },
  );

  test(
    'malformed row is quarantined without partially writing the note',
    () async {
      final db = AppDatabase.open(null);
      addTearDown(db.close);
      final repo = NoteRepository(db);
      final server = FakeCloudServer()..seq = 1;
      const id = '00000000-0000-4000-8000-000000000097';
      final row = <String, Object?>{'id': id, 'body': '['};
      server.records['note:$id'] = CloudRecord(
        kind: 'note',
        id: id,
        rev: 1,
        seq: 1,
        digest: recordDigest(row),
        row: row,
      );
      db.transaction(() => db.setMeta('cloud.library_id', server.libraryId));

      await CloudSyncEngine(repo, server).sync();

      expect(db.select('SELECT id FROM notes'), isEmpty);
      expect(
        db.select("SELECT id FROM quarantine WHERE peer_id='cloud'"),
        hasLength(1),
      );
      expect(db.getMeta('cloud.pull_seq'), '1');

      final sourceDb = AppDatabase.open(null);
      addTearDown(sourceDb.close);
      final validRepo = NoteRepository(sourceDb);
      validRepo.createNote(id: id, title: 'repaired');
      final valid = validRepo.getRecord(id)!.toJson();
      server.seq = 2;
      server.records['note:$id'] = CloudRecord(
        kind: 'note',
        id: id,
        rev: 2,
        seq: 2,
        digest: recordDigest(valid),
        row: valid,
      );
      await CloudSyncEngine(repo, server).sync();
      expect(repo.getNote(id)?.title, 'repaired');
      expect(
        db.select("SELECT id FROM quarantine WHERE peer_id='cloud'"),
        isEmpty,
      );
    },
  );

  test('cloud quarantine preserves LAN edits and replays a full page after restart', () async {
    final dir = Directory.systemTemp.createTempSync('notes-quarantine-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final path = '${dir.path}/notes.db';
    final key = Uint8List.fromList(List.generate(32, (i) => i));
    var db = AppDatabase.open(path, key: key);
    addTearDown(() => db.close());

    final source = AppDatabase.open(null);
    addTearDown(source.close);
    final sourceRepo = NoteRepository(source);
    final original = sourceRepo.createNote(title: 'Pending from old peer');
    final lanRaw = jsonEncode(sourceRepo.getRecord(original.id)!.toJson());
    final server = FakeCloudServer();
    db.transaction(() {
      db.setMeta('cloud.library_id', server.libraryId);
      PeerStore(db).quarantine('lan-peer', 'note', 'old parser', lanRaw);
    });

    String cloudId(int seq) =>
        '00000000-0000-4000-8000-${seq.toString().padLeft(12, '0')}';
    void publish(int seq, String id, Map<String, Object?> row, {int rev = 1}) {
      server.seq = seq;
      server.records['note:$id'] = CloudRecord(
        kind: 'note',
        id: id,
        seq: seq,
        rev: rev,
        digest: recordDigest(row),
        row: row,
      );
    }

    for (var i = 1; i <= 100; i++) {
      // Same note id on different transports must not link their entries.
      final id = i == 1 ? original.id : cloudId(i);
      publish(i, id, {'id': id, 'body': '['});
    }
    final engine = CloudSyncEngine(NoteRepository(db), server);
    await engine.sync();
    expect(engine.quarantinedRows, 100);
    expect(db.getMeta('cloud.pull_seq'), '100');
    expect(
      PeerStore(db).quarantinePage('lan-peer', afterId: 0).single.raw,
      lanRaw,
    );

    final validId = cloudId(101);
    sourceRepo.createNote(id: validId, title: 'First in retried page');
    publish(101, validId, sourceRepo.getRecord(validId)!.toJson());
    final overflowId = cloudId(102);
    publish(102, overflowId, {'id': overflowId, 'body': '['});
    await expectLater(engine.sync(), throwsA(isA<CloudApiException>()));
    expect(NoteRepository(db).getNote(validId), isNull);
    db.close();
    db = AppDatabase.open(path, key: key);
    expect(db.getMeta('cloud.pull_seq'), '100');
    expect(
      PeerStore(db).quarantinePage('lan-peer', afterId: 0).single.raw,
      lanRaw,
    );
    expect(
      db
          .select("SELECT raw FROM quarantine WHERE peer_id='cloud'")
          .map((r) => r['raw']),
      unorderedEquals(
        server.records.values
            .where((r) => r.seq <= 100)
            .map((r) => jsonEncode(r.toJson())),
      ),
    );

    sourceRepo.createNote(id: overflowId, title: 'Repaired on server');
    publish(
      103,
      overflowId,
      sourceRepo.getRecord(overflowId)!.toJson(),
      rev: 2,
    );
    final repo = NoteRepository(db);
    await CloudSyncEngine(repo, server).sync();
    expect(repo.getNote(validId)?.title, 'First in retried page');
    expect(repo.getNote(overflowId)?.title, 'Repaired on server');
    expect(db.getMeta('cloud.pull_seq'), '103');

    publish(
      104,
      original.id,
      sourceRepo.getRecord(original.id)!.toJson(),
      rev: 2,
    );
    await CloudSyncEngine(repo, server).sync();
    expect(CloudSyncEngine(repo, server).quarantinedRows, 99);
    expect(
      PeerStore(db).quarantinePage('lan-peer', afterId: 0).single.raw,
      lanRaw,
    );
  });

  test('oversized local note stays pending while smaller notes sync', () async {
    final db = AppDatabase.open(null);
    addTearDown(db.close);
    final repo = NoteRepository(db);
    final oversized = repo.createNote(
      title: 'large',
      body: jsonEncode([
        {'insert': '${'x' * (181 * 1024)}\n'},
      ]),
      id: '00000000-0000-4000-8000-00000000e000',
    );
    for (var i = 1; i <= 300; i++) {
      repo.createNote(
        title: 'small',
        id: '00000000-0000-4000-8000-${i.toString().padLeft(12, '0')}',
      );
    }
    final server = FakeCloudServer();
    db.transaction(() => db.setMeta('cloud.library_id', server.libraryId));
    final engine = CloudSyncEngine(repo, server);

    await engine.sync();

    expect(
      server.records.keys,
      contains('note:00000000-0000-4000-8000-000000000300'),
    );
    expect(server.records.keys, isNot(contains('note:${oversized.id}')));
    expect(engine.oversizedRows, contains('note:${oversized.id}'));
    expect(db.getMeta('cloud.push_seq'), '0');
    expect(repo.getRecord(oversized.id), isNotNull);
  });

  test(
    'oversized attachment is reported but does not block its note',
    () async {
      final db = AppDatabase.open(null);
      addTearDown(db.close);
      final repo = NoteRepository(db);
      final source = repo.putAttachment(
        Uint8List(20 * 1024 * 1024 + 1),
        'image/test',
      );
      const id = '00000000-0000-4000-8000-000000000096';
      repo.createNote(
        id: id,
        title: 'attachment reference',
        body: jsonEncode([
          {
            'insert': {'image': source},
          },
          {'insert': '\n'},
        ]),
      );
      final server = FakeCloudServer();
      db.transaction(() => db.setMeta('cloud.library_id', server.libraryId));
      final engine = CloudSyncEngine(repo, server);

      await engine.sync();

      expect(server.blobPutCalls, 0);
      expect(engine.oversizedAttachments, hasLength(1));
      expect(server.records.keys, contains('note:$id'));
    },
  );

  test('push conflict applies current rows and converges after an interleaved push', () async {
    final dbA = AppDatabase.open(null);
    final dbB = AppDatabase.open(null);
    addTearDown(dbA.close);
    addTearDown(dbB.close);
    final a = NoteRepository(dbA);
    final b = NoteRepository(dbB);
    final server = FakeCloudServer();
    for (final db in [dbA, dbB]) {
      db.transaction(() => db.setMeta('cloud.library_id', server.libraryId));
    }
    final created = a.createNote(
      title: 'base',
      id: '00000000-0000-4000-8000-000000000004',
    );
    final engineA = CloudSyncEngine(a, server);
    final engineB = CloudSyncEngine(b, server);
    await engineA.sync();
    await engineB.sync();
    final onA = a.getNote(created.id)!;
    final onB = b.getNote(created.id)!;
    a.saveContent(
      created.id,
      title: 'edited on A',
      body: onA.body,
      base: onA.contentVv,
    );
    b.saveContent(
      created.id,
      title: 'edited on B',
      body: onB.body,
      base: onB.contentVv,
    );
    server.beforeNextPush = engineB.sync;

    await engineA.sync();
    await engineB.sync();

    expect(server.records, hasLength(2));
    expect(a.getRecord(created.id), isNotNull);
    expect(b.getRecord(created.id), isNotNull);
  });

  test(
    'three-way merge clock is later than both remote and local versions',
    () async {
      final dbA = AppDatabase.open(null);
      final dbB = AppDatabase.open(null);
      addTearDown(dbA.close);
      addTearDown(dbB.close);
      final a = NoteRepository(dbA);
      final b = NoteRepository(dbB);
      final server = FakeCloudServer();
      for (final db in [dbA, dbB]) {
        db.transaction(() => db.setMeta('cloud.library_id', server.libraryId));
      }
      const id = '00000000-0000-4000-8000-000000000005';
      final baseBody = jsonEncode([
        {'insert': 'one\ntwo\n'},
      ]);
      a.createNote(title: 'base', body: baseBody, id: id);
      final engineA = CloudSyncEngine(a, server);
      final engineB = CloudSyncEngine(b, server);
      await engineA.sync();
      await engineB.sync();
      final baseA = a.getNote(id)!;
      final baseB = b.getNote(id)!;
      a.saveContent(
        id,
        title: 'base',
        body: jsonEncode([
          {'insert': 'A\ntwo\n'},
        ]),
        base: baseA.contentVv,
      );
      b.saveContent(
        id,
        title: 'base',
        body: jsonEncode([
          {'insert': 'one\nB\n'},
        ]),
        base: baseB.contentVv,
      );
      await engineA.sync();
      final remoteHlc = a.getRecord(id)!.contentHlc;
      final localHlc = b.getRecord(id)!.contentHlc;

      await engineB.sync();

      final merged = b.getRecord(id)!;
      expect(merged.body, contains('A'));
      expect(merged.body, contains('B'));
      expect(merged.contentHlc.compareTo(remoteHlc), greaterThan(0));
      expect(merged.contentHlc.compareTo(localHlc), greaterThan(0));
      expect(
        dbB.select('SELECT id FROM notes WHERE conflict_of IS NOT NULL'),
        isEmpty,
      );
    },
  );
}
