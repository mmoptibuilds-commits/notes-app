import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:notes/sync/cloud/cloud_api.dart';

import '../../support/fake_cloud_server.dart';
import 'fake_http_client.dart';

void main() {
  test(
    'push writes exactly the measured UTF-8 bytes and rejects one byte over',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final bodies = <List<int>>[];
      server.listen((request) async {
        bodies.add(await request.expand((chunk) => chunk).toList());
        request.response
          ..headers.contentType = ContentType.json
          ..write('{"results":[]}');
        await request.response.close();
      });
      final api = HttpCloudApi(
        baseUrl: Uri(scheme: 'http', host: '127.0.0.1', port: server.port),
        sessions: MemoryCloudSessionStore(),
      );
      addTearDown(api.close);
      const library = '11111111-1111-4111-8111-111111111111';
      const batchId = 'device " \\ 雪 😀 -1800000000000-12345678';
      final items = [
        CloudPushItem(
          'note',
          '11111111-1111-4111-8111-111111111112',
          2147483646,
          'a' * 64,
          {'title': 'escaped " \\ \t\n 😀', 'body': '雪' * 41000},
        ),
        CloudPushItem(
          'note',
          '11111111-1111-4111-8111-111111111113',
          0,
          'b' * 64,
          {'body': '雪' * 41000},
        ),
      ];
      List<int> encode() => utf8.encode(
        jsonEncode({
          'libraryId': library,
          'batchId': batchId,
          'rows': [for (final item in items) item.toJson()],
        }),
      );
      final padding = cloudMaxRequestBytes - encode().length;
      items.last.row['body'] = '${items.last.row['body']}${'x' * padding}';
      final expected = encode();
      expect(expected, hasLength(cloudMaxRequestBytes));
      await api.push(library, batchId, items);
      expect(bodies.single, orderedEquals(expected));

      items.last.row['body'] = '${items.last.row['body']}x';
      await expectLater(
        api.push(library, batchId, items),
        throwsA(
          isA<CloudApiException>().having(
            (e) => e.kind,
            'kind',
            CloudErrorKind.malformed,
          ),
        ),
      );
      expect(bodies, hasLength(1));
    },
  );

  test(
    'only a Worker push row error is classified as a row rejection',
    () async {
      Future<CloudErrorKind> pushError(int status, String body) async {
        final api = HttpCloudApi(
          baseUrl: Uri.parse('https://worker.example.invalid'),
          sessions: MemoryCloudSessionStore(),
          client: ScriptedHttpClient((_, _) => (status: status, body: body)),
        );
        try {
          await api.push('library', 'batch', const []);
          fail('Expected a push error');
        } on CloudApiException catch (e) {
          return e.kind;
        } finally {
          api.close();
        }
      }

      expect(
        await pushError(413, '{"error":"row_too_large"}'),
        CloudErrorKind.pushRowTooLarge,
      );
      expect(
        await pushError(413, '{"error":"too_large"}'),
        CloudErrorKind.malformed,
      );
      expect(
        await pushError(400, '{"error":"input","message":"Invalid record"}'),
        CloudErrorKind.pushRowRejected,
      );
      expect(
        await pushError(400, '{"error":"input","message":"Invalid batch"}'),
        CloudErrorKind.malformed,
      );
      expect(
        await pushError(429, '{"error":"row_too_large"}'),
        CloudErrorKind.rateLimited,
      );
      expect(
        await pushError(409, '{"error":"conflict","conflicts":[{}, null]}'),
        CloudErrorKind.malformed,
      );
    },
  );

  test(
    'HTTP client talks to a loopback server and sends the stored bearer',
    () async {
      final server = FakeCloudServer();
      final url = await server.startHttpServer();
      addTearDown(server.closeHttpServer);
      final sessions = MemoryCloudSessionStore()
        ..session = const CloudSession(
          deviceId: 'test-device',
          access: 'test-access',
          accessExp: 9999999999,
          refresh: 'test-refresh',
        );
      final api = HttpCloudApi(baseUrl: url, sessions: sessions);
      addTearDown(api.close);
      expect((await api.health())['ok'], isTrue);
      expect((await api.head())['libraryId'], 'test-library');
    },
  );

  test(
    'upload recovery sends the expected library revision and old owner',
    () async {
      final server = FakeCloudServer(deviceId: 'new-device')
        ..libraryId = 'library-id'
        ..state = 'uploading'
        ..uploaderDeviceId = 'old-device'
        ..seq = 7;
      final url = await server.startHttpServer();
      addTearDown(server.closeHttpServer);
      final sessions = MemoryCloudSessionStore()
        ..session = const CloudSession(
          deviceId: 'new-device',
          access: 'test-access',
          accessExp: 9999999999,
          refresh: 'test-refresh',
        );
      final api = HttpCloudApi(baseUrl: url, sessions: sessions);
      addTearDown(api.close);

      final result = await api.recoverUpload('library-id', 7, 'old-device');

      expect(result, {'libraryId': 'library-id', 'deviceId': 'new-device'});
      expect(server.recoveryCalls, [('library-id', 7, 'old-device')]);
      expect(server.uploaderDeviceId, 'new-device');
    },
  );

  test('an active previous uploader is classified as uploading', () async {
    final server = FakeCloudServer(deviceId: 'new-device')
      ..libraryId = 'library-id'
      ..state = 'uploading'
      ..uploaderDeviceId = 'old-device'
      ..seq = 7
      ..activeDeviceIds.add('old-device');
    final url = await server.startHttpServer();
    addTearDown(server.closeHttpServer);
    final sessions = MemoryCloudSessionStore()
      ..session = const CloudSession(
        deviceId: 'new-device',
        access: 'test-access',
        accessExp: 9999999999,
        refresh: 'test-refresh',
      );
    final api = HttpCloudApi(baseUrl: url, sessions: sessions);
    addTearDown(api.close);

    await expectLater(
      api.recoverUpload('library-id', 7, 'old-device'),
      throwsA(
        isA<CloudApiException>()
            .having((e) => e.kind, 'kind', CloudErrorKind.libraryUploading)
            .having(
              (e) => e.message,
              'message',
              contains('being re-uploaded by another device'),
            ),
      ),
    );
    expect(server.recoveryCalls, [('library-id', 7, 'old-device')]);
    expect(server.uploaderDeviceId, 'old-device');
    expect(server.state, 'uploading');
  });

  test('an authenticated POST with a body carries its bearer header', () async {
    // Regression: the authorization header used to be set after the body was
    // written, which fails with "HTTP headers are not mutable" on a real server.
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    String? seenAuth;
    String? seenBody;
    server.listen((request) async {
      seenAuth = request.headers.value(HttpHeaders.authorizationHeader);
      seenBody = await utf8.decoder.bind(request).join();
      request.response
        ..headers.contentType = ContentType.json
        ..write(jsonEncode({'ok': true}));
      await request.response.close();
    });
    final sessions = MemoryCloudSessionStore()
      ..session = const CloudSession(
        deviceId: 'test-device',
        access: 'test-access',
        accessExp: 9999999999,
        refresh: 'test-refresh',
      );
    final api = HttpCloudApi(
      baseUrl: Uri(scheme: 'http', host: '127.0.0.1', port: server.port),
      sessions: sessions,
    );
    addTearDown(api.close);
    await api.logout();
    expect(seenAuth, 'Bearer test-access');
    expect(seenBody, isNotEmpty);
  });

  test(
    'an empty library response is classified as missing on library routes',
    () async {
      const workerBody = '{"error":"library","message":"No library"}';

      HttpCloudApi apiFor(
        int status,
        String body, {
        bool signedIn = true,
        String? libraryBody,
      }) {
        final sessions = MemoryCloudSessionStore();
        if (signedIn) {
          sessions.session = const CloudSession(
            deviceId: 'test-device',
            access: 'test-access',
            accessExp: 9999999999,
            refresh: 'test-refresh',
          );
        }
        final api = HttpCloudApi(
          baseUrl: Uri.parse('https://worker.example.invalid'),
          sessions: sessions,
          client: ScriptedHttpClient((method, uri) {
            if (uri.path == '/v1/library' && libraryBody != null) {
              return (status: 200, body: libraryBody);
            }
            return (status: status, body: body);
          }),
        );
        addTearDown(api.close);
        return api;
      }

      final empty = apiFor(404, workerBody);
      await expectLater(
        empty.library(),
        throwsA(
          isA<CloudApiException>().having(
            (e) => e.kind,
            'kind',
            CloudErrorKind.libraryMissing,
          ),
        ),
      );

      final otherEndpoint = apiFor(404, workerBody);
      await expectLater(
        otherEndpoint.push('library-id', 'batch-id', const []),
        throwsA(
          isA<CloudApiException>().having(
            (e) => e.kind,
            'kind',
            CloudErrorKind.libraryMissing,
          ),
        ),
      );

      final wrongLibrary = apiFor(
        409,
        '{"error":"library","message":"Wrong library"}',
        libraryBody: '{"libraryId":"replacement-library","state":"ready","createdAt":"2026-01-01T00:00:00Z","seq":1,"counts":{"notes":0,"folders":0,"blobs":0},"uploaderDeviceId":"owner"}',
      );
      await expectLater(
        wrongLibrary.push('library-id', 'batch-id', const []),
        throwsA(
          isA<CloudApiException>().having(
            (e) => e.kind,
            'kind',
            CloudErrorKind.libraryMismatch,
          ),
        ),
      );

      final uploadingLibrary = apiFor(
        409,
        '{"error":"library","message":"Library is uploading"}',
      );
      await expectLater(
        uploadingLibrary.push('library-id', 'batch-id', const []),
        throwsA(
          isA<CloudApiException>()
              .having((e) => e.kind, 'kind', CloudErrorKind.libraryUploading)
              .having(
                (e) => e.message,
                'message',
                contains('being re-uploaded by another device'),
              ),
        ),
      );

      final otherLibraryError = apiFor(
        409,
        '{"error":"library","message":"Library unavailable"}',
      );
      await expectLater(
        otherLibraryError.push('library-id', 'batch-id', const []),
        throwsA(
          isA<CloudApiException>().having(
            (e) => e.kind,
            'kind',
            CloudErrorKind.conflict,
          ),
        ),
      );

      final unauthorized = apiFor(401, '{"error":"auth"}', signedIn: false);
      await expectLater(
        unauthorized.library(),
        throwsA(
          isA<CloudApiException>().having(
            (e) => e.kind,
            'kind',
            CloudErrorKind.unauthorized,
          ),
        ),
      );

      final serverFailure = apiFor(500, '{"error":"internal"}');
      await expectLater(
        serverFailure.library(),
        throwsA(
          isA<CloudApiException>().having(
            (e) => e.kind,
            'kind',
            CloudErrorKind.server,
          ),
        ),
      );

      final malformed = apiFor(400, 'not-json');
      await expectLater(
        malformed.library(),
        throwsA(
          isA<CloudApiException>().having(
            (e) => e.kind,
            'kind',
            CloudErrorKind.malformed,
          ),
        ),
      );

      final offline = HttpCloudApi(
        baseUrl: Uri.parse('https://worker.example.invalid'),
        sessions: MemoryCloudSessionStore(),
        timeout: const Duration(milliseconds: 100),
        client: ScriptedHttpClient(
          (method, uri) => throw const SocketException('offline'),
        ),
      );
      addTearDown(offline.close);
      await expectLater(
        offline.library(),
        throwsA(
          isA<CloudApiException>().having(
            (e) => e.kind,
            'kind',
            CloudErrorKind.network,
          ),
        ),
      );
    },
  );

  test(
    'refresh retains credentials for retryable errors and clears only auth',
    () async {
      final server = FakeCloudServer();
      final url = await server.startHttpServer();
      addTearDown(server.closeHttpServer);
      const session = CloudSession(
        deviceId: 'test-device',
        access: 'old-access',
        accessExp: 1,
        refresh: 'opaque-refresh-token',
      );
      final store = MemoryCloudSessionStore()..session = session;
      final api = HttpCloudApi(baseUrl: url, sessions: store);
      addTearDown(api.close);
      for (final kind in [CloudErrorKind.server, CloudErrorKind.rateLimited]) {
        server.refreshFailure = kind;
        server.refreshRetryAfter = const Duration(seconds: 47);
        await expectLater(
          api.refresh(session),
          throwsA(
            isA<CloudApiException>().having(
              (e) => e.retryAfter,
              'retryAfter',
              const Duration(seconds: 47),
            ),
          ),
        );
        expect(await store.read(), same(session));
      }
      server.responseDelay = const Duration(milliseconds: 100);
      final slowApi = HttpCloudApi(
        baseUrl: url,
        sessions: store,
        timeout: const Duration(milliseconds: 10),
      );
      addTearDown(slowApi.close);
      await expectLater(
        slowApi.refresh(session),
        throwsA(isA<CloudApiException>()),
      );
      expect(await store.read(), same(session));
      final offlineApi = HttpCloudApi(
        baseUrl: Uri.parse('http://127.0.0.1:1'),
        sessions: store,
        timeout: const Duration(milliseconds: 100),
      );
      addTearDown(offlineApi.close);
      await expectLater(
        offlineApi.refresh(session),
        throwsA(
          isA<CloudApiException>().having(
            (e) => e.kind,
            'kind',
            CloudErrorKind.network,
          ),
        ),
      );
      expect(await store.read(), same(session));
      server.responseDelay = Duration.zero;
      server.refreshFailure = CloudErrorKind.unauthorized;
      server.refreshError = 'other';
      await expectLater(
        api.refresh(session),
        throwsA(
          isA<CloudApiException>().having(
            (e) => e.kind,
            'kind',
            CloudErrorKind.malformed,
          ),
        ),
      );
      expect(await store.read(), same(session));
      server.refreshError = 'auth';
      await expectLater(
        api.refresh(session),
        throwsA(
          isA<CloudApiException>().having(
            (e) => e.kind,
            'kind',
            CloudErrorKind.unauthorized,
          ),
        ),
      );
      expect(await store.read(), isNull);
    },
  );
}
