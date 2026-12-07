import 'dart:convert';
import 'dart:io';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:http/http.dart' as http;

/// Authenticated client for the deployed Apps Script central backup bridge.
/// The bridge stores the encrypted .saqia payload as opaque bytes.
class CentralAppsScriptBackupApi {
  CentralAppsScriptBackupApi({http.Client? client}) : _client = client ?? http.Client();

  static const endpoint =
      'https://script.google.com/macros/s/AKfycbyHgXWhE6xqPtV9T19hhTh2nLrv03ErD0n9WgIMMou7V00dd9hkkZT5IXo7uoKCm154/exec';
  static const baseSnapshotName = 'base_snapshot.saqia';
  final http.Client _client;

  /// Returns the immutable station identity assigned to the signed-in account.
  /// Must run before a clean device generates a local station UUID.
  Future<Map<String, String>> getStationBinding({String? idToken}) async {
    final token = idToken ??
        await FirebaseAuth.instance.currentUser?.getIdToken(true);
    if (token == null || token.isEmpty) {
      throw StateError('يلزم تسجيل الدخول إلى حساب Firebase أولاً');
    }
    final request = http.Request('POST', Uri.parse(endpoint))
      ..followRedirects = false
      ..headers['Content-Type'] = 'application/json; charset=utf-8'
      ..body = jsonEncode({
        'action': 'getStationBinding',
        'idToken': token,
      });
    var response = await http.Response.fromStream(await _client.send(request));
    if (response.statusCode == 301 || response.statusCode == 302 ||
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
      throw StateError('فشل الاتصال بخدمة هوية المحطة (HTTP ${response.statusCode})');
    }
    final decoded = jsonDecode(utf8.decode(response.bodyBytes));
    if (decoded is! Map<String, dynamic> || decoded['status'] != 'success') {
      final message = decoded is Map ? decoded['message'] : null;
      throw StateError('تعذر العثور على محطة مرتبطة بهذا الحساب: ${message ?? 'استجابة غير صالحة'}');
    }
    final stationUuid = '${decoded['stationUuid'] ?? ''}'.trim().toLowerCase();
    final systemType = '${decoded['systemType'] ?? ''}'.trim();
    const allowed = {'diesel', 'solar', 'equivalent_hybrid'};
    if (!RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}
    required File file,
    required String stationUuid,
    required String systemType,
    String? idToken,
  }) async {
    const allowed = {'diesel', 'solar', 'equivalent_hybrid'};
    if (!allowed.contains(systemType)) {
      throw StateError('نوع المنظومة غير صالح للنسخ المركزي');
    }
    if (stationUuid.trim().isEmpty) {
      throw StateError('معرّف المحطة غير موجود');
    }
    if (!await file.exists()) throw StateError('ملف النسخة المشفرة غير موجود');
    final bytes = await file.readAsBytes();
    if (bytes.isEmpty) throw StateError('ملف النسخة المشفرة فارغ');

    final token = idToken ??
        await FirebaseAuth.instance.currentUser?.getIdToken(true);
    if (token == null || token.isEmpty) {
      throw StateError('يلزم تسجيل الدخول إلى حساب Firebase قبل النسخ المركزي');
    }

    // Apps Script ContentService redirects successful web-app POSTs (302)
    // to script.googleusercontent.com. Disable automatic redirect on the POST
    // so the JSON body is not silently converted/lost, then follow the
    // expected content-host redirect with GET to read the actual JSON result.
    final request = http.Request('POST', Uri.parse(endpoint))
      ..followRedirects = false
      ..headers['Content-Type'] = 'application/json; charset=utf-8'
      ..body = jsonEncode({
        'action': 'upload',
        'idToken': token,
        'stationUuid': stationUuid,
        'systemType': systemType,
        'fileName': baseSnapshotName,
        'fileBase64': base64Encode(bytes),
      });
    var response = await http.Response.fromStream(await _client.send(request));
    if (response.statusCode == 301 || response.statusCode == 302 ||
        response.statusCode == 303) {
      final location = response.headers['location'];
      if (location == null || location.isEmpty) {
        throw StateError('أعاد جسر Apps Script تحويلًا دون عنوان الاستجابة');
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
      throw StateError('فشل الاتصال بجسر النسخ المركزي (HTTP ${response.statusCode})');
    }
    final decoded = jsonDecode(utf8.decode(response.bodyBytes));
    if (decoded is! Map<String, dynamic> || decoded['status'] != 'success') {
      final message = decoded is Map ? decoded['message'] : null;
      throw StateError('رفض جسر النسخ المركزي الطلب: ${message ?? 'استجابة غير صالحة'}');
    }
    final fileId = decoded['fileId'];
    final storedSize = decoded['sizeBytes'];
    if (fileId is! String || fileId.isEmpty ||
        (storedSize is num && storedSize != bytes.length)) {
      throw StateError('لم يجتز الملف تحقق الحفظ المركزي');
    }
    return decoded;
  }

  /// Downloads the account's current base snapshot after resolving its server-owned identity.
  Future<File> downloadEncryptedBackup({
    required String stationUuid,
    required String systemType,
    String? idToken,
  }) async {
    final token = idToken ??
        await FirebaseAuth.instance.currentUser?.getIdToken(true);
    if (token == null || token.isEmpty) {
      throw StateError('يلزم تسجيل الدخول إلى حساب Firebase أولاً');
    }
    final request = http.Request('POST', Uri.parse(endpoint))
      ..followRedirects = false
      ..headers['Content-Type'] = 'application/json; charset=utf-8'
      ..body = jsonEncode({
        'action': 'download',
        'idToken': token,
        'stationUuid': stationUuid,
        'systemType': systemType,
        'fileName': baseSnapshotName,
      });
    var response = await http.Response.fromStream(await _client.send(request));
    if (response.statusCode == 301 || response.statusCode == 302 ||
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
      throw StateError('فشل تنزيل النسخة المركزية (HTTP ${response.statusCode})');
    }
    final decoded = jsonDecode(utf8.decode(response.bodyBytes));
    if (decoded is! Map<String, dynamic>) {
      throw StateError('استجابة تنزيل النسخة المركزية غير صالحة');
    }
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
    final bytes = base64Decode(encoded);
    final size = decoded['sizeBytes'];
    if (size is num && size.toInt() != bytes.length) {
      throw StateError('حجم النسخة المنزلة لا يطابق الحجم المسجل بالخادم');
    }
    final file = File('${Directory.systemTemp.path}/saqia-central-${DateTime.now().microsecondsSinceEpoch}.saqia');
    await file.writeAsBytes(bytes, flush: true);
    return file;
  }

  void close() => _client.close();
}
)
            .hasMatch(stationUuid) ||
        !allowed.contains(systemType)) {
      throw StateError('أعاد الخادم هوية محطة أو نوع منظومة غير صالح');
    }
    return {'stationUuid': stationUuid, 'systemType': systemType};
  }

  Future<Map<String, dynamic>> uploadEncryptedBackup({
    required File file,
    required String stationUuid,
    required String systemType,
    String? idToken,
  }) async {
    const allowed = {'diesel', 'solar', 'equivalent_hybrid'};
    if (!allowed.contains(systemType)) {
      throw StateError('نوع المنظومة غير صالح للنسخ المركزي');
    }
    if (stationUuid.trim().isEmpty) {
      throw StateError('معرّف المحطة غير موجود');
    }
    if (!await file.exists()) throw StateError('ملف النسخة المشفرة غير موجود');
    final bytes = await file.readAsBytes();
    if (bytes.isEmpty) throw StateError('ملف النسخة المشفرة فارغ');

    final token = idToken ??
        await FirebaseAuth.instance.currentUser?.getIdToken(true);
    if (token == null || token.isEmpty) {
      throw StateError('يلزم تسجيل الدخول إلى حساب Firebase قبل النسخ المركزي');
    }

    // Apps Script ContentService redirects successful web-app POSTs (302)
    // to script.googleusercontent.com. Disable automatic redirect on the POST
    // so the JSON body is not silently converted/lost, then follow the
    // expected content-host redirect with GET to read the actual JSON result.
    final request = http.Request('POST', Uri.parse(endpoint))
      ..followRedirects = false
      ..headers['Content-Type'] = 'application/json; charset=utf-8'
      ..body = jsonEncode({
        'action': 'upload',
        'idToken': token,
        'stationUuid': stationUuid,
        'systemType': systemType,
        'fileName': baseSnapshotName,
        'fileBase64': base64Encode(bytes),
      });
    var response = await http.Response.fromStream(await _client.send(request));
    if (response.statusCode == 301 || response.statusCode == 302 ||
        response.statusCode == 303) {
      final location = response.headers['location'];
      if (location == null || location.isEmpty) {
        throw StateError('أعاد جسر Apps Script تحويلًا دون عنوان الاستجابة');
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
      throw StateError('فشل الاتصال بجسر النسخ المركزي (HTTP ${response.statusCode})');
    }
    final decoded = jsonDecode(utf8.decode(response.bodyBytes));
    if (decoded is! Map<String, dynamic> || decoded['status'] != 'success') {
      final message = decoded is Map ? decoded['message'] : null;
      throw StateError('رفض جسر النسخ المركزي الطلب: ${message ?? 'استجابة غير صالحة'}');
    }
    final fileId = decoded['fileId'];
    final storedSize = decoded['sizeBytes'];
    if (fileId is! String || fileId.isEmpty ||
        (storedSize is num && storedSize != bytes.length)) {
      throw StateError('لم يجتز الملف تحقق الحفظ المركزي');
    }
    return decoded;
  }

  void close() => _client.close();
}
