import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:saqia_station/services/personal_drive_backup_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('Drive backup folder is created once and reused', () async {
    var listCalls = 0;
    var createCalls = 0;
    final client = MockClient((request) async {
      if (request.method == 'GET' && request.url.path.endsWith('/drive/v3/files')) {
        listCalls++;
        return http.Response(jsonEncode({
          'files': createCalls == 0
              ? []
              : [{'id': 'folder-abc', 'name': PersonalDriveApi.folderName, 'mimeType': PersonalDriveApi.folderMimeType}],
        }), 200);
      }
      if (request.method == 'POST' && request.url.path.endsWith('/drive/v3/files')) {
        createCalls++;
        return http.Response(jsonEncode({
          'id': 'folder-abc',
          'name': PersonalDriveApi.folderName,
          'mimeType': PersonalDriveApi.folderMimeType,
        }), 200);
      }
      return http.Response('unexpected request', 500);
    });
    final api = PersonalDriveApi(client: client);

    expect(await api.ensureBackupFolder('test-token'), 'folder-abc');
    expect(await api.ensureBackupFolder('test-token'), 'folder-abc');
    expect(createCalls, 1);
    expect(listCalls, 2);
    api.close();
  });

  test('resumable upload streams file and receives Drive file response', () async {
    final temp = await Directory.systemTemp.createTemp('saqia_drive_upload_test');
    try {
      final file = File('${temp.path}/test-backup.db');
      final bytes = List<int>.generate(2048, (i) => i % 256);
      await file.writeAsBytes(bytes);

      final client = _DriveUploadTestClient(expectedBytes: bytes.length);

      final api = PersonalDriveApi(client: client);
      final result = await api.uploadBackup(
        token: 'test-token',
        file: file,
        systemType: 'solar',
        stationName: 'Station',
        stationUuid: 'station-uuid',
      );
      expect(client.initiated, isTrue);
      expect(client.uploadedBytes, bytes.length);
      expect(client.uploadStreamError, isNull);
      expect(result['id'], 'backup-123');
      api.close();
    } finally {
      await temp.delete(recursive: true);
    }
  });

  test('latest backup query is scoped to the exact station UUID', () async {
    late String driveQuery;
    final client = MockClient((request) async {
      if (request.method == 'GET' && request.url.path.endsWith('/drive/v3/files')) {
        final query = request.url.queryParameters['q'] ?? '';
        if (query.contains("name='${PersonalDriveApi.folderName}'")) {
          return http.Response(jsonEncode({'files': [
            {'id': 'folder-abc', 'name': PersonalDriveApi.folderName, 'mimeType': PersonalDriveApi.folderMimeType},
          ]}), 200);
        }
        driveQuery = query;
        return http.Response.bytes(utf8.encode(jsonEncode({'files': [
          {'id': 'latest-id', 'name': 'نسخة_السقيا_station-uuid_2026.saqia', 'mimeType': 'application/octet-stream'},
        ]})), 200, headers: {'content-type': 'application/json; charset=utf-8'});
      }
      return http.Response('unexpected request', 500);
    });
    final api = PersonalDriveApi(client: client);
    final latest = await api.latestBackup('test-token', stationUuid: 'station-uuid');
    expect(latest?['id'], 'latest-id');
    expect(driveQuery, contains('نسخة_السقيا_station-uuid'));
    api.close();
  });

  test('retention keeps newest ten app backups and deletes only older owned files', () async {
    final deletedIds = <String>[];
    final backupFiles = List.generate(12, (index) => {
      'id': 'backup-$index',
      'name': '${PersonalDriveApi.backupPrefix}station_$index.saqia',
      'mimeType': 'application/octet-stream',
      'modifiedTime': DateTime.utc(2026, 12, 4, 12 - index).toIso8601String(),
    });
    backupFiles.add({
      'id': 'unrelated-file',
      'name': 'personal-photo.jpg',
      'mimeType': 'image/jpeg',
      'modifiedTime': DateTime.utc(2026, 12, 4, 1).toIso8601String(),
    });
    final client = MockClient((request) async {
      if (request.method == 'GET' && request.url.path.endsWith('/drive/v3/files')) {
        final query = request.url.queryParameters['q'] ?? '';
        if (query.contains("name='${PersonalDriveApi.folderName}'")) {
          return http.Response(jsonEncode({'files': [{
            'id': 'folder-abc',
            'name': PersonalDriveApi.folderName,
            'mimeType': PersonalDriveApi.folderMimeType,
          }]}), 200);
        }
        if (query.contains("'folder-abc' in parents")) {
          return http.Response.bytes(utf8.encode(jsonEncode({'files': backupFiles})), 200, headers: {'content-type': 'application/json; charset=utf-8'});
        }
        return http.Response('unexpected GET query: $query', 500);
      }
      if (request.method == 'DELETE' && request.url.path.contains('/drive/v3/files/')) {
        deletedIds.add(request.url.path.split('/').last);
        return http.Response('', 204);
      }
      return http.Response('unexpected request', 500);
    });
    final api = PersonalDriveApi(client: client);
    final deleted = await api.retainNewestBackups('test-token', keep: 10);
    expect(deleted, 2);
    expect(deletedIds, containsAll(['backup-10', 'backup-11']));
    expect(deletedIds, isNot(contains('unrelated-file')));
    api.close();
  });

}


/// BaseClient test double that actively drains the PUT body before replying.
/// This models the transport contract and prevents StreamedRequest.sink.pipe
/// from hanging because a mock response was returned without reading it.
class _DriveUploadTestClient extends http.BaseClient {
  _DriveUploadTestClient({required this.expectedBytes});

  final int expectedBytes;
  bool initiated = false;
  int uploadedBytes = 0;
  Object? uploadStreamError;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final uri = request.url;
    if (request.method == 'GET' && uri.path.endsWith('/drive/v3/files')) {
      return _json({'files': [
        {
          'id': 'folder-abc',
          'name': PersonalDriveApi.folderName,
          'mimeType': PersonalDriveApi.folderMimeType,
        },
      ]});
    }
    if (request.method == 'POST' &&
        uri.path.endsWith('/upload/drive/v3/files')) {
      initiated = true;
      if (request.headers['x-upload-content-length'] != '$expectedBytes') {
        return _response('wrong upload length header', 400);
      }
      return http.StreamedResponse(
        const Stream<List<int>>.empty(),
        200,
        headers: {'location': 'https://upload.example/session/one'},
      );
    }
    if (request.method == 'PUT' && uri.host == 'upload.example') {
      // Attach the consumer before returning the response, so the service's
      // sink can stream without waiting for this mock's response future.
      // Awaiting the body here deadlocks: the service awaits sink.addStream
      // and only closes the request sink after that transfer completes.
      request.finalize().listen(
        (chunk) {
          uploadedBytes += chunk.length;
        },
        onError: (Object error, StackTrace stackTrace) {
          uploadStreamError = error;
        },
      );
      // Return immediately while the body is drained concurrently. The
      // service awaits sink.close(), which guarantees the drain is complete
      // before uploadBackup returns and the byte-count assertion runs.
      return _json({
        'id': 'backup-123',
        'name': 'نسخة_السقيا_Station_2026.saqia',
        'mimeType': 'application/octet-stream',
      });
    }
    return _response('unexpected request: ${request.method} $uri', 500);
  }

  http.StreamedResponse _json(Object value) => http.StreamedResponse(
        Stream<List<int>>.value(utf8.encode(jsonEncode(value))),
        200,
        headers: {'content-type': 'application/json'},
      );

  http.StreamedResponse _response(String body, int status) =>
      http.StreamedResponse(
        Stream<List<int>>.value(utf8.encode(body)),
        status,
      );
}
