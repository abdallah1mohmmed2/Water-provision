import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:http/http.dart' as http;

/// Authenticated client for the deployed Apps Script central backup bridge.
/// The bridge stores encrypted .saqia packages as opaque bytes.
class CentralAppsScriptBackupApi {
  CentralAppsScriptBackupApi({http.Client? client})
      : _client = client ?? http.Client();

  static const endpoint =
      'https://script.google.com/macros/s/AKfycbwAcqJ94eFSuJdIGifGwPRD6Gv6PyWJBA6DfkdLGjpO786odj6dYkTaHCNk4O538CiN/exec';
  static const baseSnapshotName = 'base_snapshot.saqia';
  static const maxUploadBytes = 15 * 1024 * 1024;
  static const maxDownloadBytes = 20 * 1024 * 1024;

  final http.Client _client;

  static const _allowedSystemTypes = {
    'diesel',
    'solar',
    'equivalent_hybrid',
  };

  String? _activeToken;

  Future<String> _token(String? supplied, String message) async {
    // Prefer a token refreshed during this API session, then the caller's
    // token, and finally Firebase's SDK-managed cached/automatic token.
    final token = _activeToken ??
        supplied ??
        await FirebaseAuth.instance.currentUser?.getIdToken();
    if (token == null || token.isEmpty) throw StateError(message);
    return token;
  }

  /// Retries exactly once with a forced refresh only when the bridge explicitly
  /// rejects the ID token. Network failures never trigger forced refresh.
  Future<Map<String, dynamic>> _postAuthenticatedJson(
    Map<String, Object?> payload, {
    required String operation,
  }) async {
    final decoded = await _postAuthenticatedJson(import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:http/http.dart' as http;

/// Authenticated client for the deployed Apps Script central backup bridge.
/// The bridge stores encrypted .saqia packages as opaque bytes.
class CentralAppsScriptBackupApi {
  CentralAppsScriptBackupApi({http.Client? client})
      : _client = client ?? http.Client();

  static const endpoint =
      'https://script.google.com/macros/s/AKfycbwAcqJ94eFSuJdIGifGwPRD6Gv6PyWJBA6DfkdLGjpO786odj6dYkTaHCNk4O538CiN/exec';
  static const baseSnapshotName = 'base_snapshot.saqia';
  static const maxUploadBytes = 15 * 1024 * 1024;
  static const maxDownloadBytes = 20 * 1024 * 1024;

  final http.Client _client;

  static const _allowedSystemTypes = {
    'diesel',
    'solar',
    'equivalent_hybrid',
  };

  String? _activeToken;

  Future<String> _token(String? supplied, String message) async {
    // Prefer a token refreshed during this API session, then the caller's
    // token, and finally Firebase's SDK-managed cached/automatic token.
    final token = _activeToken ??
        supplied ??
        await FirebaseAuth.instance.currentUser?.getIdToken();
    if (token == null || token.isEmpty) throw StateError(message);
    return token;
  }

  /// Retries exactly once with a forced refresh only when the bridge explicitly
  /// rejects the ID token. Network failures never trigger forced refresh.
  Future<Map<String, dynamic>> _postAuthenticatedJson(
    Map<String, Object?> payload, {
    required String operation,
  }) async {
    final decoded = await _postJson(payload, operation: operation);
    if (decoded['status'] != 'error' ||
        decoded['code'] != 'FIREBASE_TOKEN_REJECTED') {
      return decoded;
    }

    final user = FirebaseAuth.instance.currentUser;
    if (user == null) {
      throw CentralAppsScriptBackupException(
        'FIREBASE_TOKEN_REJECTED',
        'رفض Firebase رمز الجلسة ولا توجد جلسة مستخدم لتحديثها',
      );
    }
    final refreshedToken = await user.getIdToken(true);
    if (refreshedToken == null || refreshedToken.isEmpty) {
      throw StateError('تعذر تحديث رمز جلسة Firebase بعد رفض الرمز السابق');
    }
    _activeToken = refreshedToken;
    return _postJson(
      {...payload, 'idToken': refreshedToken},
      operation: operation,
    );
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
    final decoded = await _postAuthenticatedJson(import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:http/http.dart' as http;

/// Authenticated client for the deployed Apps Script central backup bridge.
/// The bridge stores encrypted .saqia packages as opaque bytes.
class CentralAppsScriptBackupApi {
  CentralAppsScriptBackupApi({http.Client? client})
      : _client = client ?? http.Client();

  static const endpoint =
      'https://script.google.com/macros/s/AKfycbwAcqJ94eFSuJdIGifGwPRD6Gv6PyWJBA6DfkdLGjpO786odj6dYkTaHCNk4O538CiN/exec';
  static const baseSnapshotName = 'base_snapshot.saqia';
  static const maxUploadBytes = 15 * 1024 * 1024;
  static const maxDownloadBytes = 20 * 1024 * 1024;

  final http.Client _client;

  static const _allowedSystemTypes = {
    'diesel',
    'solar',
    'equivalent_hybrid',
  };

  String? _activeToken;

  Future<String> _token(String? supplied, String message) async {
    // Prefer a token refreshed during this API session, then the caller's
    // token, and finally Firebase's SDK-managed cached/automatic token.
    final token = _activeToken ??
        supplied ??
        await FirebaseAuth.instance.currentUser?.getIdToken();
    if (token == null || token.isEmpty) throw StateError(message);
    return token;
  }

  /// Retries exactly once with a forced refresh only when the bridge explicitly
  /// rejects the ID token. Network failures never trigger forced refresh.
  Future<Map<String, dynamic>> _postAuthenticatedJson(
    Map<String, Object?> payload, {
    required String operation,
  }) async {
    final decoded = await _postJson(payload, operation: operation);
    if (decoded['status'] != 'error' ||
        decoded['code'] != 'FIREBASE_TOKEN_REJECTED') {
      return decoded;
    }

    final user = FirebaseAuth.instance.currentUser;
    if (user == null) {
      throw CentralAppsScriptBackupException(
        'FIREBASE_TOKEN_REJECTED',
        'رفض Firebase رمز الجلسة ولا توجد جلسة مستخدم لتحديثها',
      );
    }
    final refreshedToken = await user.getIdToken(true);
    if (refreshedToken == null || refreshedToken.isEmpty) {
      throw StateError('تعذر تحديث رمز جلسة Firebase بعد رفض الرمز السابق');
    }
    _activeToken = refreshedToken;
    return _postJson(
      {...payload, 'idToken': refreshedToken},
      operation: operation,
    );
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
      throw CentralAppsScriptBackupException(
        '${decoded['code'] ?? 'BINDING_LOOKUP_FAILED'}',
        '${decoded['message'] ?? 'تعذر العثور على محطة مرتبطة بهذا الحساب'}',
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
    if (bytes.length > maxUploadBytes) {
      throw StateError('حجم النسخة يتجاوز حد الرفع المركزي 15 ميجابايت');
    }
    final digest = sha256.convert(bytes).toString();
    final token = await _token(
      idToken,
      'يلزم تسجيل الدخول إلى حساب Firebase قبل النسخ المركزي',
    );
    final decoded = await _postAuthenticatedJson(import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:http/http.dart' as http;

/// Authenticated client for the deployed Apps Script central backup bridge.
/// The bridge stores encrypted .saqia packages as opaque bytes.
class CentralAppsScriptBackupApi {
  CentralAppsScriptBackupApi({http.Client? client})
      : _client = client ?? http.Client();

  static const endpoint =
      'https://script.google.com/macros/s/AKfycbwAcqJ94eFSuJdIGifGwPRD6Gv6PyWJBA6DfkdLGjpO786odj6dYkTaHCNk4O538CiN/exec';
  static const baseSnapshotName = 'base_snapshot.saqia';
  static const maxUploadBytes = 15 * 1024 * 1024;
  static const maxDownloadBytes = 20 * 1024 * 1024;

  final http.Client _client;

  static const _allowedSystemTypes = {
    'diesel',
    'solar',
    'equivalent_hybrid',
  };

  String? _activeToken;

  Future<String> _token(String? supplied, String message) async {
    // Prefer a token refreshed during this API session, then the caller's
    // token, and finally Firebase's SDK-managed cached/automatic token.
    final token = _activeToken ??
        supplied ??
        await FirebaseAuth.instance.currentUser?.getIdToken();
    if (token == null || token.isEmpty) throw StateError(message);
    return token;
  }

  /// Retries exactly once with a forced refresh only when the bridge explicitly
  /// rejects the ID token. Network failures never trigger forced refresh.
  Future<Map<String, dynamic>> _postAuthenticatedJson(
    Map<String, Object?> payload, {
    required String operation,
  }) async {
    final decoded = await _postJson(payload, operation: operation);
    if (decoded['status'] != 'error' ||
        decoded['code'] != 'FIREBASE_TOKEN_REJECTED') {
      return decoded;
    }

    final user = FirebaseAuth.instance.currentUser;
    if (user == null) {
      throw CentralAppsScriptBackupException(
        'FIREBASE_TOKEN_REJECTED',
        'رفض Firebase رمز الجلسة ولا توجد جلسة مستخدم لتحديثها',
      );
    }
    final refreshedToken = await user.getIdToken(true);
    if (refreshedToken == null || refreshedToken.isEmpty) {
      throw StateError('تعذر تحديث رمز جلسة Firebase بعد رفض الرمز السابق');
    }
    _activeToken = refreshedToken;
    return _postJson(
      {...payload, 'idToken': refreshedToken},
      operation: operation,
    );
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
      throw CentralAppsScriptBackupException(
        '${decoded['code'] ?? 'BINDING_LOOKUP_FAILED'}',
        '${decoded['message'] ?? 'تعذر العثور على محطة مرتبطة بهذا الحساب'}',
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
    if (bytes.length > maxUploadBytes) {
      throw StateError('حجم النسخة يتجاوز حد الرفع المركزي 15 ميجابايت');
    }
    final digest = sha256.convert(bytes).toString();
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
        'sha256': digest,
      },
      operation: 'رفع النسخة',
    );
    if (decoded['status'] != 'success') {
      throw CentralAppsScriptBackupException(
        '${decoded['code'] ?? 'UPLOAD_FAILED'}',
        'رفض جسر النسخ المركزي الطلب: ${decoded['message'] ?? 'استجابة غير صالحة'}',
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

  /// Downloads the base snapshot and falls back to the newest archive only
  /// when the bridge explicitly reports a stored checksum failure.
  Future<File> downloadEncryptedBackup({
    required String stationUuid,
    required String systemType,
    String? idToken,
  }) async {
    try {
      return await _downloadNamed(
        stationUuid: stationUuid,
        systemType: systemType,
        fileName: baseSnapshotName,
        idToken: idToken,
      );
    } on CentralAppsScriptBackupException catch (error) {
      if (error.code != 'STORED_FILE_CORRUPTED') rethrow;
      return _downloadNamed(
        stationUuid: stationUuid,
        systemType: systemType,
        latestArchive: true,
        idToken: idToken,
      );
    }
  }

  Future<List<Map<String, dynamic>>> listArchives({
    required String stationUuid,
    required String systemType,
    String? idToken,
  }) async {
    final token = await _token(idToken, 'يلزم تسجيل الدخول إلى حساب Firebase أولاً');
    final decoded = await _postAuthenticatedJson(import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:http/http.dart' as http;

/// Authenticated client for the deployed Apps Script central backup bridge.
/// The bridge stores encrypted .saqia packages as opaque bytes.
class CentralAppsScriptBackupApi {
  CentralAppsScriptBackupApi({http.Client? client})
      : _client = client ?? http.Client();

  static const endpoint =
      'https://script.google.com/macros/s/AKfycbwAcqJ94eFSuJdIGifGwPRD6Gv6PyWJBA6DfkdLGjpO786odj6dYkTaHCNk4O538CiN/exec';
  static const baseSnapshotName = 'base_snapshot.saqia';
  static const maxUploadBytes = 15 * 1024 * 1024;
  static const maxDownloadBytes = 20 * 1024 * 1024;

  final http.Client _client;

  static const _allowedSystemTypes = {
    'diesel',
    'solar',
    'equivalent_hybrid',
  };

  String? _activeToken;

  Future<String> _token(String? supplied, String message) async {
    // Prefer a token refreshed during this API session, then the caller's
    // token, and finally Firebase's SDK-managed cached/automatic token.
    final token = _activeToken ??
        supplied ??
        await FirebaseAuth.instance.currentUser?.getIdToken();
    if (token == null || token.isEmpty) throw StateError(message);
    return token;
  }

  /// Retries exactly once with a forced refresh only when the bridge explicitly
  /// rejects the ID token. Network failures never trigger forced refresh.
  Future<Map<String, dynamic>> _postAuthenticatedJson(
    Map<String, Object?> payload, {
    required String operation,
  }) async {
    final decoded = await _postJson(payload, operation: operation);
    if (decoded['status'] != 'error' ||
        decoded['code'] != 'FIREBASE_TOKEN_REJECTED') {
      return decoded;
    }

    final user = FirebaseAuth.instance.currentUser;
    if (user == null) {
      throw CentralAppsScriptBackupException(
        'FIREBASE_TOKEN_REJECTED',
        'رفض Firebase رمز الجلسة ولا توجد جلسة مستخدم لتحديثها',
      );
    }
    final refreshedToken = await user.getIdToken(true);
    if (refreshedToken == null || refreshedToken.isEmpty) {
      throw StateError('تعذر تحديث رمز جلسة Firebase بعد رفض الرمز السابق');
    }
    _activeToken = refreshedToken;
    return _postJson(
      {...payload, 'idToken': refreshedToken},
      operation: operation,
    );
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
      throw CentralAppsScriptBackupException(
        '${decoded['code'] ?? 'BINDING_LOOKUP_FAILED'}',
        '${decoded['message'] ?? 'تعذر العثور على محطة مرتبطة بهذا الحساب'}',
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
    if (bytes.length > maxUploadBytes) {
      throw StateError('حجم النسخة يتجاوز حد الرفع المركزي 15 ميجابايت');
    }
    final digest = sha256.convert(bytes).toString();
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
        'sha256': digest,
      },
      operation: 'رفع النسخة',
    );
    if (decoded['status'] != 'success') {
      throw CentralAppsScriptBackupException(
        '${decoded['code'] ?? 'UPLOAD_FAILED'}',
        'رفض جسر النسخ المركزي الطلب: ${decoded['message'] ?? 'استجابة غير صالحة'}',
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

  /// Downloads the base snapshot and falls back to the newest archive only
  /// when the bridge explicitly reports a stored checksum failure.
  Future<File> downloadEncryptedBackup({
    required String stationUuid,
    required String systemType,
    String? idToken,
  }) async {
    try {
      return await _downloadNamed(
        stationUuid: stationUuid,
        systemType: systemType,
        fileName: baseSnapshotName,
        idToken: idToken,
      );
    } on CentralAppsScriptBackupException catch (error) {
      if (error.code != 'STORED_FILE_CORRUPTED') rethrow;
      return _downloadNamed(
        stationUuid: stationUuid,
        systemType: systemType,
        latestArchive: true,
        idToken: idToken,
      );
    }
  }

  Future<List<Map<String, dynamic>>> listArchives({
    required String stationUuid,
    required String systemType,
    String? idToken,
  }) async {
    final token = await _token(idToken, 'يلزم تسجيل الدخول إلى حساب Firebase أولاً');
    final decoded = await _postJson({
      'action': 'listArchives', 'idToken': token,
      'stationUuid': stationUuid, 'systemType': systemType,
    }, operation: 'عرض أرشيف النسخ');
    if (decoded['status'] != 'success' || decoded['stationUuid'] != stationUuid ||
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
    required String stationUuid,
    required String systemType,
    String? fileName,
    bool latestArchive = false,
    String? idToken,
  }) async {
    if (!_allowedSystemTypes.contains(systemType) || !RegExp(
      r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
    ).hasMatch(stationUuid)) {
      throw StateError('هوية المحطة أو نوع المنظومة غير صالح للتنزيل');
    }
    final token = await _token(idToken, 'يلزم تسجيل الدخول إلى حساب Firebase أولاً');
    final decoded = await _postAuthenticatedJson(
