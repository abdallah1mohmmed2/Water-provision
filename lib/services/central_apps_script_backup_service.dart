import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

/// UID-namespaced client for the deployed Apps Script central backup bridge.
/// New .saqia files contain plain SQLite bytes; SHA-256 verifies integrity only.
class CentralAppsScriptBackupApi {
  CentralAppsScriptBackupApi({http.Client? client})
      : _client = client ?? http.Client();

  static const endpoint =
      'https://script.google.com/macros/s/AKfycbzyZ8JfkwG4yzCglOJaEOK0CzTG47hDf9X-bEHXUu2iHqZShVWjvCq7hEneT1lhReBf/exec';
  static const baseSnapshotName = 'base_snapshot.saqia';

  static String baseSnapshotNameForStation(String stationName) {
    final normalized = stationName.trim().replaceAll(RegExp(r'\s+'), '_')
        .replaceAll(RegExp(r'[^\u0600-\u06FF\u0750-\u077F\u08A0-\u08FFA-Za-z0-9._-]'), '_')
        .replaceAll(RegExp(r'_+'), '_');
    final safeName = normalized.isEmpty ? 'المحطة' : normalized;
    return 'base_${String.fromCharCodes(safeName.runes.take(64))}.saqia';
  }

  static bool isValidBaseSnapshotName(String name) => name == baseSnapshotName ||
      RegExp(r'^base_.+\.saqia$').hasMatch(name);
  static const maxUploadBytes = 15 * 1024 * 1024;
  static const maxDownloadBytes = 20 * 1024 * 1024;

  final http.Client _client;

  static const _allowedSystemTypes = {
    'diesel',
    'solar',
    'equivalent_hybrid',
  };

  /// Posts JSON without automatically following Google's POST redirect.
  /// Apps Script ContentService redirects the response body to a
  /// script.googleusercontent.com URL; only that host family is trusted.
  Future<Map<String, dynamic>> _postJson(
    Map<String, Object?> payload, {
    required String operation,
  }) async {
    final request = http.Request('POST', Uri.parse(endpoint))
      ..followRedirects = false
      ..headers['Content-Type'] = 'application/json; charset=utf-8'
      ..headers['Accept'] = 'application/json'
      ..body = jsonEncode(payload);

    var response = await http.Response.fromStream(await _client.send(request));
    if (response.statusCode == 301 ||
        response.statusCode == 302 ||
        response.statusCode == 303) {
      final location = response.headers['location'];
      if (location == null || location.isEmpty) {
        throw StateError('أعاد جسر Apps Script تحويلاً دون عنوان الاستجابة');
      }
      final redirectUri = Uri.parse(location).hasScheme
          ? Uri.parse(location)
          : Uri.parse(endpoint).resolveUri(Uri.parse(location));
      if (redirectUri.host != 'script.googleusercontent.com' &&
          !redirectUri.host.endsWith('.googleusercontent.com')) {
        throw StateError('عنوان تحويل غير موثوق من جسر النسخ المركزي');
      }
      response = await _client.get(redirectUri);
    }

    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw StateError(
        '$operation فشل الاتصال بجسر النسخ المركزي (HTTP ${response.statusCode})',
      );
    }
    final responseText = utf8.decode(response.bodyBytes, allowMalformed: true).trimLeft();
    final contentType = (response.headers['content-type'] ?? '').toLowerCase();
    if (contentType.contains('text/html') ||
        responseText.toLowerCase().startsWith('<!doctype html') ||
        responseText.toLowerCase().startsWith('<html')) {
      throw StateError(
        '$operation: أعاد رابط جسر النسخ المركزي صفحة HTML بدل JSON. '
        'تحقق من نشر Apps Script كـ Web App، وأن خيار التنفيذ هو Me '
        'وأن الوصول Anyone، ثم أعد نشر إصدار جديد. '
        'لا يمكن اعتبار هذه الاستجابة رفعًا ناجحًا.',
      );
    }

    dynamic decoded;
    try {
      decoded = jsonDecode(responseText);
    } on FormatException {
      throw StateError(
        'استجابة $operation من جسر النسخ المركزي ليست JSON صالحًا '
        '(HTTP ${response.statusCode}). تحقق من رابط النشر وإعداداته.',
      );
    }
    if (decoded is! Map<String, dynamic>) {
      throw StateError('استجابة $operation من جسر النسخ المركزي غير صالحة');
    }
    return decoded;
  }

  Future<Map<String, dynamic>> uploadBackup({
    required File file,
    required String uid,
    required String systemType,
    String stationName = 'المحطة',
  }) async {
    if (!_allowedSystemTypes.contains(systemType)) {
      throw StateError('نوع المنظومة غير صالح للنسخ المركزي');
    }
    if (!await file.exists()) {
      throw StateError('ملف النسخة الاحتياطية غير موجود');
    }
    final bytes = await file.readAsBytes();
    if (bytes.isEmpty) throw StateError('ملف النسخة الاحتياطية فارغ');
    if (bytes.length > maxUploadBytes) {
      throw StateError('حجم النسخة يتجاوز حد الرفع المركزي 15 ميجابايت');
    }
    final digest = sha256.convert(bytes).toString();
    final accountUid = _validateUid(uid);
    final decoded = await _postJson(
      {
        'action': 'upload',
        'uid': accountUid,
        'systemType': systemType,
        'fileName': baseSnapshotNameForStation(stationName),
        'fileBase64': base64Encode(bytes),
        'sha256': digest,
      },
      operation: 'رفع النسخة',
    );
    if (decoded['status'] != 'success') {
      final stage = decoded['stage'] is String ? decoded['stage'] as String : null;
      final requestId = decoded['requestId'] is String ? decoded['requestId'] as String : null;
      final diagnostic = [
        if (stage != null && stage.isNotEmpty) 'المرحلة: $stage',
        if (requestId != null && requestId.isNotEmpty) 'رقم التشخيص: $requestId',
      ].join(' — ');
      throw CentralAppsScriptBackupException(
        '${decoded['code'] ?? 'UPLOAD_FAILED'}',
        'رفض جسر النسخ المركزي الطلب: ${decoded['message'] ?? 'استجابة غير صالحة'}'
            '${diagnostic.isEmpty ? '' : ' ($diagnostic)'}',
      );
    }
    final fileId = decoded['fileId'];
    final storedSize = decoded['sizeBytes'];
    if (fileId is! String ||
        fileId.isEmpty ||
        storedSize is! num ||
        storedSize.toInt() != bytes.length ||
        decoded['sha256'] != digest ||
        decoded['verified'] != true) {
      throw StateError('لم يجتز الملف تحقق الحفظ المركزي من الحجم وSHA-256');
    }
    return decoded;
  }

  /// Downloads the latest station-named base snapshot, falling back to an archive
  /// only when the bridge reports a stored checksum failure.
  Future<File> downloadBackup({
    required String uid,
    required String systemType,
  }) async {
    try {
      return await _downloadLatestBase(uid: uid, systemType: systemType);
    } on CentralAppsScriptBackupException catch (error) {
      if (error.code != 'STORED_FILE_CORRUPTED') rethrow;
      return _downloadNamed(uid: uid, systemType: systemType, latestArchive: true);
    }
  }

  Future<File> _downloadLatestBase({required String uid, required String systemType}) async {
    final decoded = await _postJson({'action': 'downloadLatestBase', 'uid': _validateUid(uid), 'systemType': systemType}, operation: 'تنزيل أحدث نسخة للمحطة');
    if (decoded['status'] == 'error') throw CentralAppsScriptBackupException('${decoded['code'] ?? 'DOWNLOAD_FAILED'}', '${decoded['message'] ?? 'رفض الخادم تنزيل النسخة'}');
    if (decoded['status'] == 'not_found') throw StateError('لا توجد نسخة احتياطية مركزية لهذا الحساب ونوع المنظومة');
    final returnedName = '${decoded['fileName'] ?? ''}';
    if (decoded['status'] != 'success' || decoded['systemType'] != systemType || !isValidBaseSnapshotName(returnedName)) throw StateError('رفض الخادم النسخة الأساسية أو لم يطابق نوع المنظومة');
    return _writeDownloadedResponse(decoded);
  }

  /// Compatibility aliases for older callers. These methods transport bytes as-is.
  @Deprecated('Use uploadBackup for plain SQLite backups')
  Future<Map<String, dynamic>> uploadEncryptedBackup({required File file, required String uid, required String systemType}) =>
      uploadBackup(file: file, uid: uid, systemType: systemType);

  @Deprecated('Use downloadBackup and inspect the header for legacy encrypted files')
  Future<File> downloadEncryptedBackup({required String uid, required String systemType}) =>
      downloadBackup(uid: uid, systemType: systemType);

  Future<List<Map<String, dynamic>>> listArchives({
    required String uid,
    required String systemType,
  }) async {
    final decoded = await _postJson({
      'action': 'listArchives',
      'uid': _validateUid(uid),
      'systemType': systemType,
    }, operation: 'عرض أرشيف النسخ');
    if (decoded['status'] != 'success' ||
        decoded['systemType'] != systemType || decoded['archives'] is! List) {
      throw CentralAppsScriptBackupException(
        '${decoded['code'] ?? 'ARCHIVE_LIST_FAILED'}',
        '${decoded['message'] ?? 'تعذر قراءة أرشيف النسخ المركزي'}',
      );
    }
    return (decoded['archives'] as List)
        .whereType<Map>()
        .map((item) => Map<String, dynamic>.from(item))
        .toList();
  }

  Future<File> _downloadNamed({
    required String uid,
    required String systemType,
    String? fileName,
    bool latestArchive = false,
  }) async {
    if (!_allowedSystemTypes.contains(systemType)) {
      throw StateError('نوع المنظومة غير صالح للتنزيل');
    }
    final decoded = await _postJson({
      'action': latestArchive ? 'downloadLatestArchive' : 'download',
      'uid': _validateUid(uid), 'systemType': systemType,
      if (!latestArchive) 'fileName': fileName,
    }, operation: latestArchive ? 'تنزيل أحدث أرشيف' : 'تنزيل النسخة');

    if (decoded['status'] == 'error') {
      throw CentralAppsScriptBackupException(
        '${decoded['code'] ?? 'DOWNLOAD_FAILED'}',
        '${decoded['message'] ?? 'رفض الخادم تنزيل النسخة'}',
      );
    }
    if (decoded['status'] == 'not_found') {
      throw StateError(latestArchive
          ? 'لا يوجد أرشيف مركزي متاح لاستعادة النسخة'
          : 'لا توجد نسخة احتياطية مركزية لهذه المحطة حتى الآن');
    }
    final returnedName = '${decoded['fileName'] ?? ''}';
    final validName = latestArchive
        ? RegExp(r'^archive_.+\.saqia$').hasMatch(returnedName)
        : returnedName == fileName;
    if (decoded['status'] != 'success' ||
        decoded['systemType'] != systemType || !validName) {
      throw StateError('رفض الخادم النسخة أو لم يطابق نوع المنظومة المطلوب');
    }
    return _writeDownloadedResponse(decoded);
  }

  Future<File> _writeDownloadedResponse(Map<String, dynamic> decoded) async {
    final encoded = decoded['fileBase64'];
    if (encoded is! String || encoded.isEmpty) throw StateError('ملف النسخة المركزية فارغ');
    late final List<int> bytes;
    try { bytes = base64Decode(encoded); }
    on FormatException { throw StateError('محتوى النسخة المركزية ليس Base64 صالحاً'); }
    final size = decoded['sizeBytes'];
    if (bytes.isEmpty || bytes.length > maxDownloadBytes || size is! num ||
        size.toInt() != bytes.length) {
      throw StateError('حجم النسخة المنزلة لا يطابق الحجم المسجل بالخادم');
    }
    final digest = sha256.convert(bytes).toString();
    if (decoded['sha256'] != digest) {
      throw CentralAppsScriptBackupException('STORED_FILE_CORRUPTED', 'فشل التحقق من SHA-256 للنسخة المنزلة');
    }
    final file = File('${Directory.systemTemp.path}/saqia-central-${DateTime.now().microsecondsSinceEpoch}.saqia');
    try {
      await file.writeAsBytes(bytes, flush: true);
      return file;
    } catch (_) {
      if (await file.exists()) await file.delete();
      rethrow;
    }
  }

  String _validateUid(String value) {
    final uid = value.trim();
    if (!RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(uid)) {
      throw StateError('معرّف حساب Firebase غير صالح');
    }
    return uid;
  }

  void close() => _client.close();
}

/// Preserves the machine-readable Apps Script error code for safe fallback logic.
class CentralAppsScriptBackupException extends StateError {
  CentralAppsScriptBackupException(this.code, String message) : super(message);
  final String code;
}
