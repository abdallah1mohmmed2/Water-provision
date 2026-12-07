import 'dart:convert';
import 'dart:io';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:http/http.dart' as http;

/// Authenticated client for the deployed Apps Script central backup bridge.
/// The bridge stores encrypted .saqia packages as opaque bytes.
class CentralAppsScriptBackupApi {
  CentralAppsScriptBackupApi({http.Client? client})
      : _client = client ?? http.Client();

  static const endpoint =
      'https://script.google.com/macros/s/AKfycbyHgXWhE6xqPtV9T19hhTh2nLrv03ErD0n9WgIMMou7V00dd9hkkZT5IXo7uoKCm154/exec';
  static const baseSnapshotName = 'base_snapshot.saqia';
  static const maxBackupBytes = 20 * 1024 * 1024;

  final http.Client _client;

  static const _allowedSystemTypes = {
    'diesel',
    'solar',
    'equivalent_hybrid',
  };

  Future<String> _token(String? supplied, String message) async {
    final token = supplied ??
        await FirebaseAuth.instance.currentUser?.getIdToken(true);
    if (token == null || token.isEmpty) throw StateError(message);
    return token;
  }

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
    final decoded = jsonDecode(utf8.decode(response.bodyBytes));
    if (decoded is! Map<String, dynamic>) {
      throw StateError('استجابة $operation من جسر النسخ المركزي غير صالحة');
    }
    return decoded;
  }

  /// Resolves the account's immutable server-owned station identity.
  /// Call this before generating any local station UUID on a clean device.
  Future<Map<String, String>> getStationBinding({String? idToken}) async {
    final token = await _token(
      idToken,
      'يلزم تسجيل الدخول إلى حساب Firebase أولاً',
    );
    final decoded = await _postJson(
      {'action': 'getStationBinding', 'idToken': token},
      operation: 'التحقق من هوية المحطة',
    );
    if (decoded['status'] != 'success') {
      final message = decoded['message'];
      throw StateError(
        'تعذر العثور على محطة مرتبطة بهذا الحساب: ${message ?? 'استجابة غير صالحة'}',
      );
    }

    final stationUuid =
        '${decoded['stationUuid'] ?? ''}'.trim().toLowerCase();
    final systemType = '${decoded['systemType'] ?? ''}'.trim();
    final validUuid = RegExp(
      r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
    ).hasMatch(stationUuid);
    if (!validUuid || !_allowedSystemTypes.contains(systemType)) {
      throw StateError('أعاد الخادم هوية محطة أو نوع منظومة غير صالح');
    }
    return {
      'stationUuid': stationUuid,
      'systemType': systemType,
    };
  }

  Future<Map<String, dynamic>> uploadEncryptedBackup({
    required File file,
    required String stationUuid,
    required String systemType,
    String? idToken,
  }) async {
    if (!_allowedSystemTypes.contains(systemType)) {
      throw StateError('نوع المنظومة غير صالح للنسخ المركزي');
    }
    if (!RegExp(
      r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
    ).hasMatch(stationUuid)) {
      throw StateError('معرّف المحطة غير صالح');
    }
    if (!await file.exists()) {
      throw StateError('ملف النسخة المشفرة غير موجود');
    }
    final bytes = await file.readAsBytes();
    if (bytes.isEmpty) throw StateError('ملف النسخة المشفرة فارغ');
    if (bytes.length > maxBackupBytes) {
      throw StateError('حجم النسخة يتجاوز الحد المسموح به 20 ميجابايت');
    }
    final token = await _token(
      idToken,
      'يلزم تسجيل الدخول إلى حساب Firebase قبل النسخ المركزي',
    );
    final decoded = await _postJson(
      {
        'action': 'upload',
        'idToken': token,
        'stationUuid': stationUuid,
        'systemType': systemType,
        'fileName': baseSnapshotName,
        'fileBase64': base64Encode(bytes),
      },
      operation: 'رفع النسخة',
    );
    if (decoded['status'] != 'success') {
      throw StateError(
        'رفض جسر النسخ المركزي الطلب: ${decoded['message'] ?? 'استجابة غير صالحة'}',
      );
    }
    final fileId = decoded['fileId'];
    final storedSize = decoded['sizeBytes'];
    if (fileId is! String ||
        fileId.isEmpty ||
        storedSize is! num ||
        storedSize.toInt() != bytes.length) {
      throw StateError('لم يجتز الملف تحقق الحفظ المركزي');
    }
    return decoded;
  }

  /// Downloads only the base snapshot for the identity returned by the server.
  Future<File> downloadEncryptedBackup({
    required String stationUuid,
    required String systemType,
    String? idToken,
  }) async {
    if (!_allowedSystemTypes.contains(systemType) ||
        !RegExp(
          r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
        ).hasMatch(stationUuid)) {
      throw StateError('هوية المحطة أو نوع المنظومة غير صالح للتنزيل');
    }
    final token = await _token(
      idToken,
      'يلزم تسجيل الدخول إلى حساب Firebase أولاً',
    );
    final decoded = await _postJson(
      {
        'action': 'download',
        'idToken': token,
        'stationUuid': stationUuid,
        'systemType': systemType,
        'fileName': baseSnapshotName,
      },
      operation: 'تنزيل النسخة',
    );

    if (decoded['status'] == 'not_found') {
      throw StateError('لا توجد نسخة احتياطية مركزية لهذه المحطة حتى الآن');
    }
    if (decoded['status'] != 'success' ||
        decoded['stationUuid'] != stationUuid ||
        decoded['systemType'] != systemType ||
        decoded['fileName'] != baseSnapshotName) {
      throw StateError('رفض الخادم النسخة أو لم تتطابق هويتها مع الحساب');
    }

    final encoded = decoded['fileBase64'];
    if (encoded is! String || encoded.isEmpty) {
      throw StateError('ملف النسخة المركزية فارغ');
    }
    late final List<int> bytes;
    try {
      bytes = base64Decode(encoded);
    } on FormatException {
      throw StateError('محتوى النسخة المركزية ليس Base64 صالحاً');
    }
    final size = decoded['sizeBytes'];
    if (bytes.isEmpty ||
        bytes.length > maxBackupBytes ||
        size is! num ||
        size.toInt() != bytes.length) {
      throw StateError('حجم النسخة المنزلة لا يطابق الحجم المسجل بالخادم');
    }

    final file = File(
      '${Directory.systemTemp.path}/saqia-central-${DateTime.now().microsecondsSinceEpoch}.saqia',
    );
    try {
      await file.writeAsBytes(bytes, flush: true);
      return file;
    } catch (_) {
      if (await file.exists()) await file.delete();
      rethrow;
    }
  }

  void close() => _client.close();
}
