import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:saqia_station/services/personal_drive_backup_service.dart';

class _StreamAwareClient extends http.BaseClient {
  _StreamAwareClient(this.handler);
  final Future<http.StreamedResponse> Function(http.BaseRequest) handler;


  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    // A real HTTP client consumes the request body before completing the
    // response. Start listening now (so the caller can pipe into the sink),
    // then dispatch the fake response only after the stream closes.
    final bodyDone = Completer<void>();
    request.finalize().listen(
      (_) {},
      onError: (Object error, StackTrace stack) {
        if (!bodyDone.isCompleted) bodyDone.completeError(error, stack);
      },
      onDone: () {
        if (!bodyDone.isCompleted) bodyDone.complete();
      },
    );
    return bodyDone.future.then((_) => handler(request));
  }
}

http.StreamedResponse _response(String body, int status,
    {Map<String, String> headers = const {}}) =>
    http.StreamedResponse(Stream.value(utf8.encode(body)), status, headers: headers);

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

  test('resumable upload starts session and receives Drive file response', () async {
    final temp = await Directory.systemTemp.createTemp('saqia_drive_upload_test');
    final file = File('${temp.path}/test-backup.db');
    await file.writeAsBytes(List<int>.generate(2048, (i) => i % 256));
    var initiated = false;
    var uploadStarted = false;

    final client = _StreamAwareClient((request) async {
      if (request.method == 'GET' && request.url.path.endsWith('/drive/v3/files')) {
        return _response(jsonEncode({'files': [
          {'id': 'folder-abc', 'name': PersonalDriveApi.folderName, 'mimeType': PersonalDriveApi.folderMimeType},
        ]}), 200);
      }
      if (request.method == 'POST' && request.url.path.endsWith('/upload/drive/v3/files')) {
        initiated = true;
        expect(request.headers['x-upload-content-length'], '2048');
        return _response('', 200, headers: {
          'location': 'https://upload.example/session/one',
        });
      }
      if (request.method == 'PUT' && request.url.host == 'upload.example') {
        uploadStarted = true;
        return _response(jsonEncode({
          'id': 'backup-123',
          'name': 'SaqiaBackup_station_2026.saqia',
          'mimeType': 'application/octet-stream',
        }), 200);
      }
      return _response('unexpected request', 500);
    });

    final api = PersonalDriveApi(client: client);
    final result = await api.uploadBackup(
      token: 'test-token',
      file: file,
      systemType: 'solar',
      stationName: 'Station',
      stationUuid: 'station-uuid',
    );
    expect(initiated, isTrue);
    expect(uploadStarted, isTrue);
    expect(result['id'], 'backup-123');
    api.close();
    await temp.delete(recursive: true);
  });

  test('latest backup query is scoped to the exact station UUID', () async {
    late String driveQuery;
    final client = _StreamAwareClient((request) async {
      if (request.method == 'GET' && request.url.path.endsWith('/drive/v3/files')) {
        final query = request.url.queryParameters['q'] ?? '';
        if (query.contains("name='${PersonalDriveApi.folderName}'")) {
          return _response(jsonEncode({'files': [
            {'id': 'folder-abc', 'name': PersonalDriveApi.folderName, 'mimeType': PersonalDriveApi.folderMimeType},
          ]}), 200);
        }
        driveQuery = query;
        return _response(jsonEncode({'files': [
          {'id': 'latest-id', 'name': 'SaqiaBackup_station-uuid_2026.saqia', 'mimeType': 'application/octet-stream'},
        ]}), 200);
      }
      return _response('unexpected request', 500);
    });
    final api = PersonalDriveApi(client: client);
    final latest = await api.latestBackup('test-token', stationUuid: 'station-uuid');
    expect(latest?['id'], 'latest-id');
    expect(driveQuery, contains('SaqiaBackup_station-uuid'));
    api.close();
  });
}
