import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:saqia_station/services/central_apps_script_backup_service.dart';

void main() {
  test('looks up the existing station identity for a clean second device', () async {
    late Map<String, dynamic> request;
    final api = CentralAppsScriptBackupApi(
      client: MockClient((http.Request req) async {
        expect(req.method, 'POST');
        request = jsonDecode(req.body) as Map<String, dynamic>;
        return http.Response(
          jsonEncode({
            'status': 'success',
            'stationUuid': '01234567-89ab-cdef-0123-456789abcdef',
            'systemType': 'solar',
          }),
          200,
        );
      }),
    );
    try {
      final binding = await api.getStationBinding(idToken: 'firebase-token');
      expect(request['action'], 'getStationBinding');
      expect(request['idToken'], 'firebase-token');
      expect(request.containsKey('stationUuid'), isFalse);
      expect(binding, {
        'stationUuid': '01234567-89ab-cdef-0123-456789abcdef',
        'systemType': 'solar',
      });
    } finally {
      api.close();
    }
  });

  test('downloads only the snapshot matching the resolved station identity', () async {
    late Map<String, dynamic> request;
    final bytes = [9, 8, 7, 6];
    final api = CentralAppsScriptBackupApi(
      client: MockClient((http.Request req) async {
        request = jsonDecode(req.body) as Map<String, dynamic>;
        return http.Response(
          jsonEncode({
            'status': 'success',
            'stationUuid': '01234567-89ab-cdef-0123-456789abcdef',
            'systemType': 'solar',
            'fileName': 'base_snapshot.saqia',
            'fileBase64': base64Encode(bytes),
            'sizeBytes': bytes.length,
            'sha256': '63d987d1c6d69751c17297f410f5b3547a65d096a8993b35bcb4f9cad054f176',
            'verified': true,
          }),
          200,
        );
      }),
    );
    File? downloaded;
    try {
      downloaded = await api.downloadEncryptedBackup(
        stationUuid: '01234567-89ab-cdef-0123-456789abcdef',
        systemType: 'solar',
        idToken: 'firebase-token',
      );
      expect(request['action'], 'download');
      expect(request['stationUuid'], '01234567-89ab-cdef-0123-456789abcdef');
      expect(request['systemType'], 'solar');
      expect(await downloaded!.readAsBytes(), bytes);
    } finally {
      api.close();
      if (downloaded != null && await downloaded.exists()) {
        await downloaded.delete();
      }
    }
  });

  test('rejects malformed station identity returned by central service', () async {
    final api = CentralAppsScriptBackupApi(
      client: MockClient((_) async => http.Response(
        jsonEncode({
          'status': 'success',
          'stationUuid': 'not-a-uuid',
          'systemType': 'diesel',
        }),
        200,
      )),
    );
    try {
      await expectLater(
        api.getStationBinding(idToken: 'firebase-token'),
        throwsStateError,
      );
    } finally {
      api.close();
    }
  });

  test('uploads encrypted bytes with authenticated station and type metadata', () async {
    late Map<String, dynamic> request;
    final api = CentralAppsScriptBackupApi(
      client: MockClient((http.Request req) async {
        expect(req.method, 'POST');
        request = jsonDecode(req.body) as Map<String, dynamic>;
        return http.Response(
          jsonEncode({
            'status': 'success',
            'fileId': 'central-file-1',
            'fileName': 'base_snapshot.saqia',
            'sizeBytes': 3,
            'sha256': '039058c6f2c0cb492c533b0a4d14ef77cc0f78abccced5287d84a1a2011cfb81',
            'verified': true,
          }),
          200,
        );
      }),
    );
    final file = File('${Directory.systemTemp.path}/central-upload-test.saqia');
    await file.writeAsBytes([1, 2, 3]);
    try {
      final result = await api.uploadEncryptedBackup(
        file: file,
        stationUuid: '01234567-89ab-cdef-0123-456789abcdef',
        systemType: 'equivalent_hybrid',
        idToken: 'test-firebase-id-token',
      );
      expect(result['fileId'], 'central-file-1');
      expect(request['action'], 'upload');
      expect(request['idToken'], 'test-firebase-id-token');
      expect(request['stationUuid'], '01234567-89ab-cdef-0123-456789abcdef');
      expect(request['systemType'], 'equivalent_hybrid');
      expect(request['fileName'], 'base_snapshot.saqia');
      expect(request['sha256'], '039058c6f2c0cb492c533b0a4d14ef77cc0f78abccced5287d84a1a2011cfb81');
      expect(base64Decode(request['fileBase64'] as String), [1, 2, 3]);
    } finally {
      api.close();
      if (await file.exists()) await file.delete();
    }
  });

  test('preserves binding-not-found code for the first authorized claim flow', () async {
    final api = CentralAppsScriptBackupApi(
      client: MockClient((_) async => http.Response(jsonEncode({
        'status': 'error',
        'code': 'STATION_BINDING_NOT_FOUND',
        'message': 'No binding',
      }), 200)),
    );
    try {
      await expectLater(
        api.getStationBinding(idToken: 'token'),
        throwsA(isA<CentralAppsScriptBackupException>()
            .having((error) => error.code, 'code', 'STATION_BINDING_NOT_FOUND')),
      );
    } finally {
      api.close();
    }
  });

  test('downloads newest archive only after base file reports checksum corruption', () async {
    final requestedActions = <String>[];
    final api = CentralAppsScriptBackupApi(
      client: MockClient((http.Request req) async {
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        requestedActions.add('${body['action']}');
        if (body['action'] == 'download') {
          return http.Response(jsonEncode({
            'status': 'error',
            'code': 'STORED_FILE_CORRUPTED',
            'message': 'Stored checksum failed',
          }), 200);
        }
        final bytes = [4, 3, 2, 1];
        return http.Response(jsonEncode({
          'status': 'success',
          'stationUuid': '01234567-89ab-cdef-0123-456789abcdef',
          'systemType': 'solar',
          'fileName': 'archive_2026-12-08.saqia',
          'fileBase64': base64Encode(bytes),
          'sizeBytes': bytes.length,
          'sha256': 'ee10da4aefe61a37df1dee937ca3221afa3b2351f9ea34edbbb769573c6785f7',
        }), 200);
      }),
    );
    File? recovered;
    try {
      recovered = await api.downloadEncryptedBackup(
        stationUuid: '01234567-89ab-cdef-0123-456789abcdef',
        systemType: 'solar',
        idToken: 'token',
      );
      expect(requestedActions, ['download', 'downloadLatestArchive']);
      expect(await recovered!.readAsBytes(), [4, 3, 2, 1]);
    } finally {
      api.close();
      if (recovered != null && await recovered.exists()) await recovered.delete();
    }
  });

  test('rejects unsupported system type before sending', () async {
    final api = CentralAppsScriptBackupApi(
      client: MockClient((_) async => http.Response('{}', 200)),
    );
    final file = File('${Directory.systemTemp.path}/central-invalid-type.saqia');
    await file.writeAsBytes([1]);
    try {
      await expectLater(
        api.uploadEncryptedBackup(
          file: file,
          stationUuid: 'station',
          systemType: 'other',
          idToken: 'token',
        ),
        throwsStateError,
      );
    } finally {
      api.close();
      if (await file.exists()) await file.delete();
    }
  });

  test('does not acknowledge a non-success Apps Script response', () async {
    final api = CentralAppsScriptBackupApi(
      client: MockClient((_) async => http.Response(
        jsonEncode({'status': 'error', 'message': 'Unauthorized'}),
        200,
      )),
    );
    final file = File('${Directory.systemTemp.path}/central-error.saqia');
    await file.writeAsBytes([1]);
    try {
      await expectLater(
        api.uploadEncryptedBackup(
          file: file,
          stationUuid: '01234567-89ab-cdef-0123-456789abcdef',
          systemType: 'diesel',
          idToken: 'bad-token',
        ),
        throwsStateError,
      );
    } finally {
      api.close();
      if (await file.exists()) await file.delete();
    }
  });
}
