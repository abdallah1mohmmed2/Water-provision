import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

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
    if (!const {'diesel', 'solar', 'equivalent_hybrid'}.contains(systemType)) {
      throw StateError('نوع المنظومة غير صالح للنسخ الشخصي');
    }
    if (!await file.exists()) throw StateError('ملف النسخة المحلية غير موجود');
    final length = await file.length();
    if (length <= 0) throw StateError('ملف النسخة فارغ');
    if (stationUuid.trim().isEmpty) throw StateError('هوية المحطة غير متوفرة');

    final safeStationName = stationName.trim().replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
    final stationLabel = safeStationName.isEmpty ? 'المحطة' : safeStationName;
    final localTimestamp = DateTime.now().toLocal().toIso8601String()
        .substring(0, 16).replaceAll(':', '-');
    final baseName = '${backupPrefix}أساسية_${stationLabel}_${stationUuid}.saqia';
    final archiveName = '${backupPrefix}أرشيف_${stationLabel}_${localTimestamp}_${stationUuid}.saqia';
    final descriptionBase = 'Saqia verified SQLite backup; station_uuid=$stationUuid; system_type=$systemType; station_name=$stationName';

    final existingFiles = await listBackups(token);
    Map<String, dynamic>? existingBase;
    for (final item in existingFiles) {
      final description = '${item['description'] ?? ''}';
      if (description.contains('station_uuid=$stationUuid') &&
          description.contains('backup_role=base')) {
        existingBase = item;
        break;
      }
    }

    // 1. Archive is uploaded and verified first. The previous base is untouched on failure.
    final archive = await _uploadFile(
      token: token, file: file, fileName: archiveName,
      description: '$descriptionBase; backup_role=archive',
      existingFileId: null,
    );

    // 2. Update the one stable base file only after the archive is safe.
    final base = await _uploadFile(
      token: token, file: file, fileName: baseName,
      description: '$descriptionBase; backup_role=base',
      existingFileId: existingBase?['id'] as String?,
    );

    // 3. Prune archives only after both uploads are verified. Base is excluded.
    await retainNewestBackups(token, keep: 10, stationUuid: stationUuid);
    return {
      ...base,
      'archiveFileId': archive['id'],
      'archiveFileName': archive['name'],
      'archiveCountLimit': 10,
    };
  }

  Future<Map<String, dynamic>> _uploadFile({
    required String token,
    required File file,
    required String fileName,
    required String description,
    required String? existingFileId,
  }) async {
    final length = await file.length();
    final expectedMd5 = await md5.bind(file.openRead()).first;
    final folderId = await ensureBackupFolder(token);
    final isUpdate = existingFileId != null && existingFileId.isNotEmpty;
    final uploadUri = Uri.parse(
      isUpdate ? '$_uploadBase/files/$existingFileId' : '$_uploadBase/files',
    ).replace(queryParameters: {
      'uploadType': 'resumable',
      'fields': 'id,name,size,modifiedTime,mimeType,description,md5Checksum',
    });
    final initRequest = http.Request(isUpdate ? 'PATCH' : 'POST', uploadUri)
      ..headers.addAll({
        ..._headers(token),
        'Content-Type': 'application/json; charset=utf-8',
        'X-Upload-Content-Type': 'application/octet-stream',
        'X-Upload-Content-Length': '$length',
      })
      ..body = jsonEncode({
        'name': fileName,
        'mimeType': 'application/octet-stream',
        if (!isUpdate) 'parents': [folderId],
        'description': description,
      });
    final init = await _client.send(initRequest);
    final initBody = await init.stream.bytesToString();
    if (init.statusCode < 200 || init.statusCode >= 300) {
      await _jsonResponse(http.Response(initBody, init.statusCode, headers: init.headers),
          isUpdate ? 'بدء تحديث النسخة الأساسية' : 'بدء رفع الأرشيف');
    }
    final sessionUrl = init.headers['location'];
    if (sessionUrl == null || sessionUrl.isEmpty) {
      throw StateError('لم يُرجع Google Drive رابط جلسة الرفع');
    }

    final request = http.StreamedRequest('PUT', Uri.parse(sessionUrl));
    request.headers['Authorization'] = 'Bearer $token';
    request.headers['Content-Type'] = 'application/octet-stream';
    request.headers['Content-Length'] = '$length';
    final responseFuture = _client.send(request);
    try { await request.sink.addStream(file.openRead()); }
    finally { await request.sink.close(); }
    final response = await responseFuture;
    final body = await response.stream.bytesToString();
    final parsed = await _jsonResponse(
      http.Response(body, response.statusCode, headers: response.headers),
      isUpdate ? 'تحديث النسخة الأساسية في Google Drive' : 'رفع الأرشيف إلى Google Drive',
    );
    final storedSize = int.tryParse('${parsed['size'] ?? ''}');
    if (parsed['id'] is! String || (parsed['id'] as String).isEmpty ||
        storedSize != length ||
        parsed['md5Checksum'] != expectedMd5.toString()) {
      throw StateError('لم يجتز الملف تحقق المعرّف والحجم وMD5 بعد الرفع');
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
      final belongsToStation = description.contains('station_uuid=$stationUuid') ||
          name.contains('_$stationUuid.saqia');
      final isFixedBase = description.contains('backup_role=base') ||
          name.contains('${backupPrefix}أساسية_');
      return belongsToStation && !isFixedBase;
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
      if (description.contains('station_uuid=$stationUuid') &&
          description.contains('backup_role=base')) {
        return backup;
      }
    }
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
