import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:crypto/crypto.dart' as crypto;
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
      expect(client.uploadedBytes, bytes.length * 2);
      expect(client.uploadStreamError, isNull);
      expect(result['id'], 'base-123');
      expect(result['archiveFileId'], 'archive-123');
      expect(client.uploadNames.first, contains('أرشيف_'));
      expect(client.uploadNames.last, contains('أساسية_'));
      api.close();
    } finally {
      await temp.delete(recursive: true);
    }
  });

  test('latest backup matches the full station UUID stored in upload metadata', () async {
    final client = MockClient((request) async {
      if (request.method == 'GET' && request.url.path.endsWith('/drive/v3/files')) {
        final query = request.url.queryParameters['q'] ?? '';
        if (query.contains("name='${PersonalDriveApi.folderName}'")) {
          return http.Response(jsonEncode({'files': [
            {'id': 'folder-abc', 'name': PersonalDriveApi.folderName, 'mimeType': PersonalDriveApi.folderMimeType},
          ]}), 200);
        }
        expect(query, contains("'folder-abc' in parents"));
        return http.Response.bytes(utf8.encode(jsonEncode({'files': [
          {
            'id': 'other-station',
            'name': 'نسخة_السقيا_محطة_2026-12-06_abc12345.saqia',
            'mimeType': 'application/octet-stream',
            'description': 'station_uuid=another-station; system_type=solar',
          },
          {
            'id': 'latest-id',
            'name': 'نسخة_السقيا_محطة_2026-12-06_12-00-full-station-uuid.saqia',
            'mimeType': 'application/octet-stream',
            'description': 'Saqia verified SQLite backup; station_uuid=full-station-uuid; system_type=solar',
          },
          {
            'id': 'fixed-base-id',
            'name': 'نسخة_السقيا_أساسية_محطة_full-station-uuid.saqia',
            'mimeType': 'application/octet-stream',
            'description': 'Saqia verified SQLite backup; station_uuid=full-station-uuid; backup_role=base',
          },
        ]})), 200, headers: {'content-type': 'application/json; charset=utf-8'});
      }
      return http.Response('unexpected request', 500);
    });
    final api = PersonalDriveApi(client: client);
    final latest = await api.latestBackup('test-token', stationUuid: 'full-station-uuid');
    expect(latest?['id'], 'fixed-base-id');
    api.close();
  });

  test('retention prunes only the selected station and preserves other stations', () async {
    final deletedIds = <String>[];
    final backupFiles = List.generate(12, (index) => {
      'id': 'backup-$index',
      'name': '${PersonalDriveApi.backupPrefix}station_${index}_station-A.saqia',
      'mimeType': 'application/octet-stream',
      'description': 'station_uuid=station-A; system_type=solar',
      'modifiedTime': DateTime.utc(2026, 12, 4, 12 - index).toIso8601String(),
    });
    backupFiles.add({
      'id': 'station-A-fixed-base',
      'name': '${PersonalDriveApi.backupPrefix}أساسية_station_station-A.saqia',
      'mimeType': 'application/octet-stream',
      'description': 'station_uuid=station-A; backup_role=base',
      'modifiedTime': DateTime.utc(2026, 12, 4, 13).toIso8601String(),
    });
    backupFiles.add({
      'id': 'station-b-backup',
      'name': '${PersonalDriveApi.backupPrefix}station-B.saqia',
      'mimeType': 'application/octet-stream',
      'description': 'station_uuid=station-B; system_type=diesel',
      'modifiedTime': DateTime.utc(2026, 12, 4, 0).toIso8601String(),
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
    final deleted = await api.retainNewestBackups(
      'test-token',
      keep: 10,
      stationUuid: 'station-A',
    );
    expect(deleted, 2);
    expect(deletedIds, containsAll(['backup-10', 'backup-11']));
    expect(deletedIds, isNot(contains('station-b-backup')));
    expect(deletedIds, isNot(contains('station-A-fixed-base')));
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
  int _sessionCount = 0;
  final List<String> uploadNames = [];
  final Map<String, Map<String, dynamic>> _metadata = {};

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final uri = request.url;
    if (request.method == 'GET' && uri.path.endsWith('/drive/v3/files')) {
      final query = uri.queryParameters['q'] ?? '';
      if (query.contains("name='${PersonalDriveApi.folderName}'")) {
        return _json({'files': [{
          'id': 'folder-abc', 'name': PersonalDriveApi.folderName,
          'mimeType': PersonalDriveApi.folderMimeType,
        }]});
      }
      return _json({'files': []});
    }
    if ((request.method == 'POST' || request.method == 'PATCH') &&
        uri.path.contains('/upload/drive/v3/files')) {
      initiated = true;
      _sessionCount++;
      final metadata = jsonDecode(await request.finalize().bytesToString()) as Map<String, dynamic>;
      _metadata['$_sessionCount'] = metadata;
      uploadNames.add('${metadata['name']}');
      if (request.headers['x-upload-content-length'] != '$expectedBytes') {
        return _response('wrong upload length header', 400);
      }
      return http.StreamedResponse(const Stream<List<int>>.empty(), 200,
          headers: {'location': 'https://upload.example/session/$_sessionCount'});
    }
    if (request.method == 'PUT' && uri.host == 'upload.example') {
      final metadata = _metadata[uri.pathSegments.last]!;
      request.finalize().listen(
        (chunk) { uploadedBytes += chunk.length; },
        onError: (Object error, StackTrace stackTrace) { uploadStreamError = error; },
      );
      final id = '${metadata['name']}'.contains('أساسية_') ? 'base-123' : 'archive-123';
      final bytes = List<int>.generate(expectedBytes, (i) => i % 256);
      return _json({
        'id': id, 'name': metadata['name'], 'size': expectedBytes,
        'md5Checksum': crypto.md5.convert(bytes).toString(),
        'mimeType': 'application/octet-stream', 'description': metadata['description'],
      });
    }
    return _response('unexpected request: ${request.method} $uri', 500);
  }

  http.StreamedResponse _json(Object value) => http.StreamedResponse(
    Stream<List<int>>.value(utf8.encode(jsonEncode(value))), 200,
    headers: {'content-type': 'application/json'},
  );
  http.StreamedResponse _response(String body, int status) => http.StreamedResponse(
    Stream<List<int>>.value(utf8.encode(body)), status,
  );
}
