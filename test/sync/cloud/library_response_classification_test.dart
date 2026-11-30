import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:notes/sync/cloud/cloud_api.dart';

import 'fake_http_client.dart';

const _libraryId = '11111111-1111-4111-8111-111111111111';
const _otherLibraryId = '22222222-2222-4222-8222-222222222222';
final _hash = 'a' * 64;
const _noLibrary = '{"error":"library","message":"No library"}';

String _library({
  String id = _libraryId,
  String state = 'ready',
  String? uploader = 'owner-device',
}) =>
    '{"libraryId":"$id","state":"$state","createdAt":"2026-01-01T00:00:00Z","seq":4,"counts":{"notes":0,"folders":0,"blobs":0},"uploaderDeviceId":${uploader == null ? 'null' : '"$uploader"'}}';

HttpCloudApi _api(FakeHttpHandler handler) => HttpCloudApi(
  baseUrl: Uri.parse('https://worker.example.invalid'),
  sessions: MemoryCloudSessionStore()
    ..session = const CloudSession(
      deviceId: 'current-device',
      access: 'test-access',
      accessExp: 9999999999,
      refresh: 'test-refresh',
    ),
  client: ScriptedHttpClient(handler),
);

void main() {
  group('HTTP library response classification', () {
    test('GET library 404 No library is missing', () async {
      final api = _api((_, _) => (status: 404, body: _noLibrary));
      addTearDown(api.close);

      await expectLater(
        api.library(),
        throwsA(
          isA<CloudApiException>().having(
            (error) => error.kind,
            'kind',
            CloudErrorKind.libraryMissing,
          ),
        ),
      );
    });

    test('head 200 with null libraryId is missing', () async {
      final api = _api(
        (_, _) =>
            (status: 200, body: '{"libraryId":null,"state":"empty","seq":0}'),
      );
      addTearDown(api.close);

      await expectLater(
        api.head(),
        throwsA(
          isA<CloudApiException>().having(
            (error) => error.kind,
            'kind',
            CloudErrorKind.libraryMissing,
          ),
        ),
      );
    });

    test('changes 200 with null libraryId is missing', () async {
      final api = _api(
        (_, _) => (
          status: 200,
          body: '{"libraryId":null,"rows":[],"next":0,"more":false,"head":0}',
        ),
      );
      addTearDown(api.close);

      await expectLater(
        api.changes(_libraryId, 0),
        throwsA(
          isA<CloudApiException>().having(
            (error) => error.kind,
            'kind',
            CloudErrorKind.libraryMissing,
          ),
        ),
      );
    });

    test('changes with another libraryId is a wrong-library response', () async {
      final api = _api(
        (_, _) => (
          status: 200,
          body:
              '{"libraryId":"$_otherLibraryId","rows":[],"next":0,"more":false,"head":0}',
        ),
      );
      addTearDown(api.close);

      await expectLater(
        api.changes(_libraryId, 0),
        throwsA(
          isA<CloudApiException>().having(
            (error) => error.kind,
            'kind',
            CloudErrorKind.libraryMismatch,
          ),
        ),
      );
    });

    test('init exists without a current library is missing', () async {
      final api = _api((_, _) => (status: 409, body: '{"error":"exists"}'));
      addTearDown(api.close);

      await expectLater(
        api.initLibrary(),
        throwsA(
          isA<CloudApiException>().having(
            (error) => error.kind,
            'kind',
            CloudErrorKind.libraryMissing,
          ),
        ),
      );
    });

    test('init exists with an uploading library is transient', () async {
      final api = _api(
        (_, _) => (
          status: 409,
          body:
              '{"error":"exists","library":{"libraryId":"$_libraryId","state":"uploading","seq":4}}',
        ),
      );
      addTearDown(api.close);

      await expectLater(
        api.initLibrary(),
        throwsA(
          isA<CloudApiException>().having(
            (error) => error.kind,
            'kind',
            CloudErrorKind.libraryUploading,
          ),
        ),
      );
    });

    test('init exists with a ready library is a genuine conflict', () async {
      final api = _api(
        (_, _) => (
          status: 409,
          body:
              '{"error":"exists","library":{"libraryId":"$_libraryId","state":"ready","seq":4}}',
        ),
      );
      addTearDown(api.close);

      await expectLater(
        api.initLibrary(),
        throwsA(
          isA<CloudApiException>().having(
            (error) => error.kind,
            'kind',
            CloudErrorKind.conflict,
          ),
        ),
      );
    });

    test('push Wrong library resolves an absent row to missing', () async {
      final api = _api((_, uri) {
        if (uri.path == '/v1/push') {
          return (
            status: 409,
            body: '{"error":"library","message":"Wrong library"}',
          );
        }
        return (status: 404, body: _noLibrary);
      });
      addTearDown(api.close);

      await expectLater(
        api.push(_libraryId, 'batch', const []),
        throwsA(
          isA<CloudApiException>().having(
            (error) => error.kind,
            'kind',
            CloudErrorKind.libraryMissing,
          ),
        ),
      );
    });

    test('push Wrong library with another current ID is a mismatch', () async {
      final api = _api((_, uri) {
        if (uri.path == '/v1/push') {
          return (
            status: 409,
            body: '{"error":"library","message":"Wrong library"}',
          );
        }
        return (status: 200, body: _library(id: _otherLibraryId));
      });
      addTearDown(api.close);

      await expectLater(
        api.push(_libraryId, 'batch', const []),
        throwsA(
          isA<CloudApiException>().having(
            (error) => error.kind,
            'kind',
            CloudErrorKind.libraryMismatch,
          ),
        ),
      );
    });

    test('push uploading is retryable uploading state', () async {
      final api = _api(
        (_, _) => (
          status: 409,
          body: '{"error":"library","message":"Library is uploading"}',
        ),
      );
      addTearDown(api.close);

      await expectLater(
        api.push(_libraryId, 'batch', const []),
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
    });

    test('push conflict with rows is a genuine conflict', () async {
      final api = _api(
        (_, _) => (
          status: 409,
          body: '{"error":"conflict","conflicts":[{"kind":"note","id":"note-id"}]}',
        ),
      );
      addTearDown(api.close);

      await expectLater(
        api.push(_libraryId, 'batch', const []),
        throwsA(
          isA<CloudApiException>()
              .having((error) => error.kind, 'kind', CloudErrorKind.conflict)
              .having((error) => error.currentRows, 'rows', hasLength(1)),
        ),
      );
    });

    test(
      'recover-upload unavailable resolves an absent row to missing',
      () async {
        final api = _api((_, uri) {
          if (uri.path == '/v1/library/recover-upload') {
            return (
              status: 409,
              body:
                  '{"error":"library","message":"Upload recovery unavailable"}',
            );
          }
          return (status: 404, body: _noLibrary);
        });
        addTearDown(api.close);

        await expectLater(
          api.recoverUpload(_libraryId, 4, 'old-device'),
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
      'recover-upload unavailable while another device uploads is transient',
      () async {
        final api = _api((_, uri) {
          if (uri.path == '/v1/library/recover-upload') {
            return (
              status: 409,
              body:
                  '{"error":"library","message":"Upload recovery unavailable"}',
            );
          }
          return (status: 200, body: _library(state: 'uploading'));
        });
        addTearDown(api.close);

        await expectLater(
          api.recoverUpload(_libraryId, 4, 'old-device'),
          throwsA(
            isA<CloudApiException>().having(
              (error) => error.kind,
              'kind',
              CloudErrorKind.libraryUploading,
            ),
          ),
        );
      },
    );

    test(
      'recover-upload unavailable for a different ID is a mismatch',
      () async {
        final api = _api((_, uri) {
          if (uri.path == '/v1/library/recover-upload') {
            return (
              status: 409,
              body:
                  '{"error":"library","message":"Upload recovery unavailable"}',
            );
          }
          return (status: 200, body: _library(id: _otherLibraryId));
        });
        addTearDown(api.close);

        await expectLater(
          api.recoverUpload(_libraryId, 4, 'old-device'),
          throwsA(
            isA<CloudApiException>().having(
              (error) => error.kind,
              'kind',
              CloudErrorKind.libraryMismatch,
            ),
          ),
        );
      },
    );

    test(
      'recover-upload unavailable after ready is a genuine conflict',
      () async {
        final api = _api((_, uri) {
          if (uri.path == '/v1/library/recover-upload') {
            return (
              status: 409,
              body:
                  '{"error":"library","message":"Upload recovery unavailable"}',
            );
          }
          return (status: 200, body: _library());
        });
        addTearDown(api.close);

        await expectLater(
          api.recoverUpload(_libraryId, 4, 'old-device'),
          throwsA(
            isA<CloudApiException>().having(
              (error) => error.kind,
              'kind',
              CloudErrorKind.conflict,
            ),
          ),
        );
      },
    );

    test('ready unavailable resolves an absent row to missing', () async {
      final api = _api((_, uri) {
        if (uri.path == '/v1/library/ready') {
          return (
            status: 409,
            body: '{"error":"library","message":"Library unavailable"}',
          );
        }
        return (status: 404, body: _noLibrary);
      });
      addTearDown(api.close);

      await expectLater(
        api.markReady(_libraryId),
        throwsA(
          isA<CloudApiException>().having(
            (error) => error.kind,
            'kind',
            CloudErrorKind.libraryMissing,
          ),
        ),
      );
    });

    test('ready unavailable for a different ID is a mismatch', () async {
      final api = _api((_, uri) {
        if (uri.path == '/v1/library/ready') {
          return (
            status: 409,
            body: '{"error":"library","message":"Library unavailable"}',
          );
        }
        return (status: 200, body: _library(id: _otherLibraryId));
      });
      addTearDown(api.close);

      await expectLater(
        api.markReady(_libraryId),
        throwsA(
          isA<CloudApiException>().having(
            (error) => error.kind,
            'kind',
            CloudErrorKind.libraryMismatch,
          ),
        ),
      );
    });

    test(
      'ready unavailable while another device uploads is transient',
      () async {
        final api = _api((_, uri) {
          if (uri.path == '/v1/library/ready') {
            return (
              status: 409,
              body: '{"error":"library","message":"Library unavailable"}',
            );
          }
          return (status: 200, body: _library(state: 'uploading'));
        });
        addTearDown(api.close);

        await expectLater(
          api.markReady(_libraryId),
          throwsA(
            isA<CloudApiException>().having(
              (error) => error.kind,
              'kind',
              CloudErrorKind.libraryUploading,
            ),
          ),
        );
      },
    );

    test('ready unavailable without uploading is a genuine conflict', () async {
      final api = _api((_, uri) {
        if (uri.path == '/v1/library/ready') {
          return (
            status: 409,
            body: '{"error":"library","message":"Library unavailable"}',
          );
        }
        return (status: 200, body: _library(uploader: 'current-device'));
      });
      addTearDown(api.close);

      await expectLater(
        api.markReady(_libraryId),
        throwsA(
          isA<CloudApiException>().having(
            (error) => error.kind,
            'kind',
            CloudErrorKind.conflict,
          ),
        ),
      );
    });

    test('blob PUT No library is missing', () async {
      final api = _api((_, _) => (status: 404, body: _noLibrary));
      addTearDown(api.close);

      await expectLater(
        api.putBlobChunk(_hash, 0, 0, 'image/test', Uint8List(0)),
        throwsA(
          isA<CloudApiException>().having(
            (error) => error.kind,
            'kind',
            CloudErrorKind.libraryMissing,
          ),
        ),
      );
    });

    test('blob PUT only-uploader response is transient uploading', () async {
      final api = _api(
        (_, _) => (
          status: 409,
          body: '{"error":"library","message":"Only the uploader can upload during initialization"}',
        ),
      );
      addTearDown(api.close);

      await expectLater(
        api.putBlobChunk(_hash, 0, 0, 'image/test', Uint8List(0)),
        throwsA(
          isA<CloudApiException>().having(
            (error) => error.kind,
            'kind',
            CloudErrorKind.libraryUploading,
          ),
        ),
      );
    });

    test('blob GET Blob not found remains an other not-found item', () async {
      final api = _api(
        (_, _) =>
            (status: 404, body: '{"error":"blob","message":"Blob not found"}'),
      );
      addTearDown(api.close);

      await expectLater(
        api.getBlobChunk(_hash, 0),
        throwsA(
          isA<CloudApiException>().having(
            (error) => error.kind,
            'kind',
            CloudErrorKind.notFound,
          ),
        ),
      );
    });
  });
}
