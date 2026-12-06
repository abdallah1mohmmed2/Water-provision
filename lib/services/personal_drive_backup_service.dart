import 'dart:convert';
import 'dart:io';

import 'package:google_sign_in/google_sign_in.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// Google Drive REST layer. It only operates on files created by this app
/// through the narrow drive.file OAuth scope.
class PersonalDriveApi {
  PersonalDriveApi({http.Client? client}) : _client = client ?? http.Client();

  final http.Client _client;

  static const _driveBase = 'https://www.googleapis.com/drive/v3';
  static const _uploadBase = 'https://www.googleapis.com/upload/drive/v3';
  static const folderName = 'SaqiaPersonalBackups';
  static const backupPrefix = 'نسخة_السقيا_';
  static const legacyBackupPrefix = 'SaqiaBackup_';
  static const folderMimeType = 'application/vnd.google-apps.folder';

  Map<String, String> _headers(String token) => {
        'Authorization': 'Bearer $token',
        'Accept': 'application/json',
      };

  Future<Map<String, dynamic>> _jsonResponse(
    http.Response response,
    String operation,
  ) async {
    if (response.statusCode < 200 || response.statusCode >= 300) {
      final detail = response.body.length > 700
          ? response.body.substring(0, 700)
          : response.body;
      throw StateError('$operation فشل (HTTP ${response.statusCode}): $detail');
    }
    if (response.body.isEmpty) return <String, dynamic>{};
    final decoded = jsonDecode(response.body);
    if (decoded is! Map<String, dynamic>) {
      throw StateError('استجابة Google Drive غير متوقعة');
    }
    return decoded;
  }

  Future<String> ensureBackupFolder(String token) async {
    final query = "name='$folderName' and mimeType='$folderMimeType' and trashed=false";
    final uri = Uri.parse('$_driveBase/files').replace(queryParameters: {
      'q': query,
      'pageSize': '20',
      'orderBy': 'createdTime',
      'fields': 'files(id,name,mimeType)',
    });
    final response = await _client.get(uri, headers: _headers(token));
    final data = await _jsonResponse(response, 'البحث عن مجلد النسخ');
    final files = data['files'];
    if (files is List) {
      for (final item in files) {
        if (item is Map && item['id'] is String && item['mimeType'] == folderMimeType) {
          return item['id'] as String;
        }
      }
    }

    final created = await _client.post(
      Uri.parse('$_driveBase/files').replace(queryParameters: {
        'fields': 'id,name,mimeType',
      }),
      headers: {
        ..._headers(token),
        'Content-Type': 'application/json; charset=utf-8',
      },
      body: jsonEncode({'name': folderName, 'mimeType': folderMimeType}),
    );
    final folder = await _jsonResponse(created, 'إنشاء مجلد النسخ');
    final id = folder['id'];
    if (id is! String || id.isEmpty) {
      throw StateError('لم يُرجع Google Drive معرّف مجلد النسخ');
    }
    return id;
  }

  Future<Map<String, dynamic>> uploadBackup({
    required String token,
    required File file,
    required String systemType,
    required String stationName,
    required String stationUuid,
  }) async {
    if (!await file.exists()) throw StateError('ملف النسخة المحلية غير موجود');
    final length = await file.length();
    if (length <= 0) throw StateError('ملف النسخة فارغ');

    final folderId = await ensureBackupFolder(token);
    final now = DateTime.now().toUtc();
    final safeStationName = stationName.trim().replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
    final localTimestamp = now.toLocal().toIso8601String().substring(0, 16).replaceAll(':', '-');
    final filename = '${backupPrefix}${safeStationName.isEmpty ? 'المحطة' : safeStationName}_${localTimestamp}_${stationUuid}.saqia';

    final init = await _client.post(
      Uri.parse('$_uploadBase/files').replace(queryParameters: {
        'uploadType': 'resumable',
        'fields': 'id,name,size,modifiedTime,mimeType',
      }),
      headers: {
        ..._headers(token),
        'Content-Type': 'application/json; charset=utf-8',
        'X-Upload-Content-Type': 'application/octet-stream',
        'X-Upload-Content-Length': '$length',
      },
      body: jsonEncode({
        'name': filename,
        'mimeType': 'application/octet-stream',
        'parents': [folderId],
        'description': 'Saqia verified SQLite backup; station_uuid=$stationUuid; system_type=$systemType; station_name=$stationName',
      }),
    );
    if (init.statusCode < 200 || init.statusCode >= 300) {
      await _jsonResponse(init, 'بدء رفع النسخة');
    }
    final sessionUrl = init.headers['location'];
    if (sessionUrl == null || sessionUrl.isEmpty) {
      throw StateError('لم يُرجع Google Drive رابط جلسة الرفع');
    }

    final request = http.StreamedRequest('PUT', Uri.parse(sessionUrl));
    request.headers['Authorization'] = 'Bearer $token';
    request.headers['Content-Type'] = 'application/octet-stream';
    request.headers['Content-Length'] = '$length';
    // Start the transport before feeding the body. addStream gives us an
    // explicit completion point for the file bytes; close the request sink
    // only after the source stream has been fully consumed.
    final responseFuture = _client.send(request);
    try {
      await request.sink.addStream(file.openRead());
    } finally {
      await request.sink.close();
    }
    final response = await responseFuture;
    final body = await response.stream.bytesToString();
    final parsed = await _jsonResponse(
      http.Response(body, response.statusCode, headers: response.headers),
      'رفع النسخة إلى Google Drive',
    );
    if (parsed['id'] is! String || (parsed['id'] as String).isEmpty) {
      throw StateError('اكتمل رد الرفع دون معرّف الملف');
    }
    return parsed;
  }

  /// Lists every app-created backup in the app's own Drive folder.
  Future<List<Map<String, dynamic>>> listBackups(String token) async {
    final folderId = await ensureBackupFolder(token);
    final query = "'$folderId' in parents and trashed=false";
    final results = <Map<String, dynamic>>[];
    String? pageToken;
    do {
      final params = <String, String>{
        'q': query,
        'pageSize': '100',
        'orderBy': 'modifiedTime desc',
        'fields': 'nextPageToken,files(id,name,size,modifiedTime,mimeType,description)',
      };
      if (pageToken != null) params['pageToken'] = pageToken;
      final uri = Uri.parse('$_driveBase/files').replace(queryParameters: params);
      final response = await _client.get(uri, headers: _headers(token));
      final data = await _jsonResponse(response, 'البحث عن نسخ Drive الشخصية');
      final files = data['files'];
      if (files is List) {
        for (final item in files) {
          if (item is Map && item['id'] is String && item['name'] is String &&
              ((item['name'] as String).startsWith(backupPrefix) ||
               (item['name'] as String).startsWith(legacyBackupPrefix)) &&
              item['mimeType'] != folderMimeType) {
            results.add(Map<String, dynamic>.from(item));
          }
        }
      }
      final next = data['nextPageToken'];
      pageToken = next is String && next.isNotEmpty ? next : null;
    } while (pageToken != null);
    results.sort((a, b) {
      final ad = DateTime.tryParse('${a['modifiedTime'] ?? ''}') ?? DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
      final bd = DateTime.tryParse('${b['modifiedTime'] ?? ''}') ?? DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
      return bd.compareTo(ad);
    });
    return results;
  }

  /// Keeps the newest [keep] backups and deletes older app-owned copies.
  /// Never deletes files outside the app's backup folder/name convention.
  Future<int> retainNewestBackups(
    String token, {
    int keep = 10,
    required String stationUuid,
  }) async {
    if (keep < 1) throw ArgumentError.value(keep, 'keep', 'must be >= 1');
    if (stationUuid.trim().isEmpty) {
      throw ArgumentError.value(stationUuid, 'stationUuid', 'must not be empty');
    }
    final allBackups = await listBackups(token);
    // Retention is scoped to one station. A shared Google account can contain
    // backups for several stations, and one station must never prune another.
    final backups = allBackups.where((backup) {
      final description = '${backup['description'] ?? ''}';
      final name = '${backup['name'] ?? ''}';
      return description.contains('station_uuid=$stationUuid') ||
          name.contains('_$stationUuid.saqia');
    }).toList();
    var deleted = 0;
    for (final backup in backups.skip(keep)) {
      final id = backup['id'];
      if (id is! String || id.isEmpty) continue;
      final response = await _client.delete(Uri.parse('$_driveBase/files/$id'), headers: _headers(token));
      if (response.statusCode == 404) continue;
      if (response.statusCode < 200 || response.statusCode >= 300) {
        await _jsonResponse(response, 'حذف النسخة القديمة ${backup['name']}');
      }
      deleted++;
    }
    return deleted;
  }

  Future<Map<String, dynamic>?> latestBackup(
    String token, {
    required String stationUuid,
  }) async {
    if (stationUuid.trim().isEmpty) {
      throw ArgumentError.value(stationUuid, 'stationUuid', 'must not be empty');
    }
    // Use the same folder listing and exact station metadata as retention.
    // Older app versions stored only 8 UUID characters in the filename, but
    // their Drive description contains the full UUID.
    final backups = await listBackups(token);
    for (final backup in backups) {
      final description = '${backup['description'] ?? ''}';
      final name = '${backup['name'] ?? ''}';
      if (description.contains('station_uuid=$stationUuid') ||
          name.contains('_$stationUuid.saqia')) {
        return backup;
      }
    }
    return null;
  }

  Future<File> downloadBackup({
    required String token,
    required String fileId,
  }) async {
    final uri = Uri.parse('$_driveBase/files/$fileId').replace(
      queryParameters: {'alt': 'media'},
    );
    final request = http.Request('GET', uri)..headers.addAll(_headers(token));
    final response = await _client.send(request);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      final body = await response.stream.bytesToString();
      throw StateError('تنزيل النسخة فشل (HTTP ${response.statusCode}): $body');
    }
    final directory = await getTemporaryDirectory();
    final target = File(p.join(
      directory.path,
      'drive_restore_${DateTime.now().millisecondsSinceEpoch}.db',
    ));
    try {
      final sink = target.openWrite();
      await response.stream.pipe(sink);
      if (!await target.exists() || await target.length() == 0) {
        throw StateError('الملف المنزّل فارغ');
      }
      return target;
    } catch (_) {
      if (await target.exists()) await target.delete();
      rethrow;
    }
  }

  void close() => _client.close();
}

/// Handles the interactive user authorization. The application asks for the
/// drive.file scope only when the user taps a Drive action.
class PersonalDriveAuthorization {
  PersonalDriveAuthorization({GoogleSignIn? signIn})
      : _signIn = signIn ?? GoogleSignIn.instance;

  final GoogleSignIn _signIn;
  bool _initialized = false;

  static const webClientId =
      '1004981299919-b2n0jdfggd3dqaktvp3uj5k2e05qquqm.apps.googleusercontent.com';
  static const driveFileScope = 'https://www.googleapis.com/auth/drive.file';

  Future<void> _initialize() async {
    if (_initialized) return;
    await _signIn.initialize(serverClientId: webClientId);
    _initialized = true;
  }

  Future<({String token, String email})> authorize() async {
    await _initialize();
    final account = await _signIn.authenticate();
    final authorization = await account.authorizationClient.authorizeScopes(
      const [driveFileScope],
    );
    final token = authorization.accessToken;
    if (token.isEmpty) throw StateError('لم يمنح Google صلاحية Drive للنسخ');
    return (token: token, email: account.email);
  }

  Future<void> disconnect() async {
    await _initialize();
    await _signIn.disconnect();
  }
}
