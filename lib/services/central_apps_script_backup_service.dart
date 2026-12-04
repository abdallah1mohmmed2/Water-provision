import 'dart:convert';
import 'dart:io';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:http/http.dart' as http;

/// Authenticated client for the deployed Apps Script central backup bridge.
/// The bridge stores the encrypted .saqia payload as opaque bytes.
class CentralAppsScriptBackupApi {
  CentralAppsScriptBackupApi({http.Client? client}) : _client = client ?? http.Client();

  static const endpoint =
      'https://script.google.com/macros/s/AKfycbxR7U0JnlKC2voqcoFMBwpvhW0iQTV7GJHT2tpsoi6eUIxvHssykgv2MF-JNAOSAk4s/exec';
  static const baseSnapshotName = 'base_snapshot.saqia';
  final http.Client _client;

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

    final response = await _client.post(
      Uri.parse(endpoint),
      headers: const {'Content-Type': 'application/json; charset=utf-8'},
      body: jsonEncode({
        'action': 'upload',
        'idToken': token,
        'stationUuid': stationUuid,
        'systemType': systemType,
        'fileName': baseSnapshotName,
        'fileBase64': base64Encode(bytes),
      }),
    );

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
