import 'dart:io';
import 'dart:ui' as ui;
import 'package:flutter/widgets.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:workmanager/workmanager.dart';
import '../data/local/database.dart';
import '../domain/accounting/accounting_service.dart';
import 'automatic_backup_policy.dart';
import 'backup_encryption_service.dart';
import 'backup_service.dart';
import 'personal_drive_backup_service.dart';
import 'station_backup_identity.dart';
import 'central_apps_script_backup_service.dart';
import '../firebase/station_firebase_config.dart';

const automaticDriveBackupTask = 'saqia.automatic_personal_drive_backup';
const automaticDriveBackupUniqueName = 'saqia-personal-drive-backup-every-3h';
const _secureStorage = FlutterSecureStorage();
const _enabledKey = 'saqia.auto_drive_backup.enabled';
const _passwordKey = 'saqia.auto_drive_backup.encryption_password';
const _lastSuccessKey = 'saqia.auto_drive_backup.last_success_utc';
const _lastErrorKey = 'saqia.auto_drive_backup.last_error';
const _lastCentralSuccessKey = 'saqia.auto_central_backup.last_success_utc';
const _centralRequestStatusKey = 'saqia.auto_central_backup.request_status';
const _centralRequestErrorKey = 'saqia.auto_central_backup.request_error';

class AutomaticDriveBackupScheduler {
  static Future<void> initializeAndSchedule() async {
    await Workmanager().initialize(automaticDriveBackupDispatcher);
    await register();
  }
  /// Re-queues a due check from the persisted first-dirty time. This one-off
  /// task is unique, survives reboot, and waits for connectivity.
  static Future<void> register() async {
    if (await _secureStorage.read(key: _enabledKey) != 'true') return;
    final rows = await AppDatabase.instance.query(
      'settings', columns: ['key', 'value'],
      where: "key IN ('backup_dirty_since_utc','central_backup_dirty_since_utc')",
    );
    if (rows.isEmpty) return;
    final dirtyDates = rows
        .map((row) => DateTime.tryParse('${row['value'] ?? ''}'))
        .whereType<DateTime>()
        .toList();
    if (dirtyDates.isEmpty) return;
    dirtyDates.sort((a, b) => a.compareTo(b));
    final dirty = dirtyDates.first;
    final elapsed = DateTime.now().toUtc().difference(dirty.toUtc());
    final remaining = const AutomaticBackupPolicy().interval - elapsed;
    await Workmanager().registerOneOffTask(
      automaticDriveBackupUniqueName, automaticDriveBackupTask,
      initialDelay: remaining.isNegative ? Duration.zero : remaining,
      constraints: Constraints(networkType: NetworkType.connected),
      existingWorkPolicy: ExistingWorkPolicy.keep,
      backoffPolicy: BackoffPolicy.exponential,
      backoffPolicyDelay: const Duration(minutes: 1),
    );
  }
  static Future<void> enableWithPassword(String password) async {
    if (password.length < BackupEncryptionService.minimumPasswordLength) {
      throw StateError('كلمة مرور النسخة يجب أن تكون 12 حرفًا على الأقل');
    }
    await _secureStorage.write(key: _passwordKey, value: password);
    await _secureStorage.write(key: _enabledKey, value: 'true');
    // First activation creates a central snapshot even when this station
    // has no pending local dirty marker yet.
    final centralPending = await AppDatabase.instance.query(
      'settings', columns: ['value'], where: 'key=?',
      whereArgs: ['central_backup_dirty_since_utc'], limit: 1,
    );
    if (centralPending.isEmpty) {
      final now = DateTime.now().toUtc().toIso8601String();
      await (await AppDatabase.instance.db).rawInsert(
        'INSERT OR IGNORE INTO settings (key,value,updated_at) VALUES (?,?,?)',
        ['central_backup_dirty_since_utc', now, now],
      );
    }
    await register();
    await Workmanager().registerOneOffTask(
      automaticDriveBackupUniqueName, automaticDriveBackupTask,
      constraints: Constraints(networkType: NetworkType.connected),
      existingWorkPolicy: ExistingWorkPolicy.keep,
      backoffPolicy: BackoffPolicy.exponential,
      backoffPolicyDelay: const Duration(minutes: 1),
    );
  }
  /// Queues an immediate central-only upload for diagnostics/manual verification.
  /// It preserves the existing dirty marker and does not force a personal Drive upload.
  static Future<void> requestCentralBackupNow() async {
    if (await _secureStorage.read(key: _enabledKey) != 'true') {
      throw StateError('فعّل النسخ التلقائي أولًا قبل طلب الرفع المركزي');
    }
    final password = await _secureStorage.read(key: _passwordKey);
    if (password == null || password.length < BackupEncryptionService.minimumPasswordLength) {
      throw StateError('أعد إعداد كلمة مرور النسخ التلقائي من داخل التطبيق');
    }
    final database = AppDatabase.instance;
    final pending = await database.query(
      'settings', columns: ['value'], where: 'key=?',
      whereArgs: ['central_backup_dirty_since_utc'], limit: 1,
    );
    if (pending.isEmpty) {
      final now = DateTime.now().toUtc().toIso8601String();
      await (await database.db).rawInsert(
        'INSERT OR IGNORE INTO settings (key,value,updated_at) VALUES (?,?,?)',
        ['central_backup_dirty_since_utc', now, now],
      );
    }
    await _secureStorage.write(key: _centralRequestStatusKey, value: 'queued');
    await _secureStorage.delete(key: _centralRequestErrorKey);
    try {
      await Workmanager().registerOneOffTask(
        'saqia-central-drive-backup-now',
        automaticDriveBackupTask,
        inputData: const {'forceCentral': true},
        initialDelay: Duration.zero,
        constraints: Constraints(networkType: NetworkType.connected),
        existingWorkPolicy: ExistingWorkPolicy.replace,
        backoffPolicy: BackoffPolicy.exponential,
        backoffPolicyDelay: const Duration(minutes: 1),
      );
    } catch (error) {
      await _secureStorage.write(key: _centralRequestStatusKey, value: 'failed');
      await _secureStorage.write(key: _centralRequestErrorKey, value: error.toString());
      rethrow;
    }
  }

  static Future<String?> centralRequestStatus() =>
      _secureStorage.read(key: _centralRequestStatusKey);
  static Future<String?> centralRequestError() =>
      _secureStorage.read(key: _centralRequestErrorKey);

  static Future<void> disable() async => _secureStorage.write(key: _enabledKey, value: 'false');
  static Future<bool> isEnabled() async => await _secureStorage.read(key: _enabledKey) == 'true';
  static Future<String?> lastSuccess() => _secureStorage.read(key: _lastSuccessKey);
  static Future<String?> lastCentralSuccess() => _secureStorage.read(key: _lastCentralSuccessKey);
  static Future<String?> lastError() => _secureStorage.read(key: _lastErrorKey);
}

@pragma('vm:entry-point')
void automaticDriveBackupDispatcher() {
  Workmanager().executeTask((taskName, inputData) async {
    WidgetsFlutterBinding.ensureInitialized();
    ui.DartPluginRegistrant.ensureInitialized();
    try {
      if (taskName != automaticDriveBackupTask) return true;
      final forceCentral = inputData?['forceCentral'] == true;
      if (forceCentral) {
        await _secureStorage.write(key: _centralRequestStatusKey, value: 'running');
        await _secureStorage.delete(key: _centralRequestErrorKey);
      }
      final previousCentralSuccess = await _secureStorage.read(key: _lastCentralSuccessKey);
      final completed = await _runAutomaticDriveBackup(forceCentral: forceCentral);
      if (forceCentral) {
        final latestCentralSuccess = await _secureStorage.read(key: _lastCentralSuccessKey);
        if (latestCentralSuccess != null && latestCentralSuccess != previousCentralSuccess) {
          await _secureStorage.write(key: _centralRequestStatusKey, value: 'success');
          await _secureStorage.delete(key: _centralRequestErrorKey);
        } else if (!completed) {
          await _secureStorage.write(key: _centralRequestStatusKey, value: 'retrying');
          await _secureStorage.write(
            key: _centralRequestErrorKey,
            value: await _secureStorage.read(key: _lastErrorKey) ?? 'تعذر التنفيذ مؤقتًا؛ ستتم إعادة المحاولة.',
          );
        } else {
          await _secureStorage.write(key: _centralRequestStatusKey, value: 'failed');
          await _secureStorage.write(
            key: _centralRequestErrorKey,
            value: await _secureStorage.read(key: _lastErrorKey) ?? 'انتهت المهمة دون تسجيل نجاح الرفع المركزي.',
          );
        }
      }
      return completed;
    } catch (error) {
      await _secureStorage.write(key: _lastErrorKey, value: error.toString());
      if (inputData?['forceCentral'] == true) {
        await _secureStorage.write(key: _centralRequestStatusKey, value: 'retrying');
        await _secureStorage.write(key: _centralRequestErrorKey, value: error.toString());
      }
      return false;
    }
  });
}

Future<bool> _runAutomaticDriveBackup({bool forceCentral = false}) async {
  if (!Platform.isAndroid) return true;
  if (await _secureStorage.read(key: _enabledKey) != 'true') return true;
  final password = await _secureStorage.read(key: _passwordKey);
  if (password == null || password.length < BackupEncryptionService.minimumPasswordLength) {
    await _secureStorage.write(key: _lastErrorKey, value: 'يلزم إعادة إعداد كلمة مرور النسخ التلقائي من داخل التطبيق');
    return true;
  }

  final database = AppDatabase.instance;
  final personalRows = await database.query(
    'settings', columns: ['value'], where: 'key=?',
    whereArgs: ['backup_dirty_since_utc'], limit: 1,
  );
  final centralRows = await database.query(
    'settings', columns: ['value'], where: 'key=?',
    whereArgs: ['central_backup_dirty_since_utc'], limit: 1,
  );
  final capturedPersonal = personalRows.isEmpty ? null : '${personalRows.first['value'] ?? ''}';
  // Backfill the central queue for a pending pre-integration personal backup.
  if (capturedPersonal != null && centralRows.isEmpty) {
    await (await database.db).rawInsert(
      'INSERT OR IGNORE INTO settings (key,value,updated_at) VALUES (?,?,?)',
      [
        'central_backup_dirty_since_utc',
        capturedPersonal,
        DateTime.now().toUtc().toIso8601String(),
      ],
    );
  }
  final refreshedCentralRows = centralRows.isEmpty && capturedPersonal != null
      ? await database.query(
          'settings', columns: ['value'], where: 'key=?',
          whereArgs: ['central_backup_dirty_since_utc'], limit: 1,
        )
      : centralRows;
  final capturedCentral = refreshedCentralRows.isEmpty
      ? null
      : '${refreshedCentralRows.first['value'] ?? ''}';
  final nowUtc = DateTime.now().toUtc();
  final personalDue = !forceCentral && capturedPersonal != null &&
      const AutomaticBackupPolicy().isDue(
        dirtySinceUtc: DateTime.tryParse(capturedPersonal), nowUtc: nowUtc,
      );
  final centralDue = capturedCentral != null &&
      (forceCentral || const AutomaticBackupPolicy().isDue(
        dirtySinceUtc: DateTime.tryParse(capturedCentral), nowUtc: nowUtc,
      ));
  if (!personalDue && !centralDue) return true;

  String? driveToken;
  if (personalDue) {
    try {
      final google = GoogleSignIn.instance;
      await google.initialize(serverClientId: PersonalDriveAuthorization.webClientId);
      final lightweight = google.attemptLightweightAuthentication();
      final account = lightweight == null ? null : await lightweight;
      final authorization = account == null
          ? null
          : await account.authorizationClient.authorizationForScopes(
              const [PersonalDriveAuthorization.driveFileScope],
            );
      if (authorization != null && authorization.accessToken.isNotEmpty) {
        driveToken = authorization.accessToken;
      } else {
        await _secureStorage.write(
          key: _lastErrorKey,
          value: 'نسخة Drive الشخصية معلّقة: افتح التطبيق وأعد ربط حساب Google',
        );
      }
    } catch (error) {
      await _secureStorage.write(
        key: _lastErrorKey,
        value: 'تعذر تجهيز Drive الشخصي في الخلفية: $error',
      );
    }
  }

  String? firebaseToken;
  if (centralDue) {
    try {
      if (Firebase.apps.isEmpty) {
        final options = StationFirebaseConfig.androidOptions;
        if (options == null) throw StateError('إعداد Firebase للمحطة غير متوفر');
        await Firebase.initializeApp(options: options);
      }
      firebaseToken = await FirebaseAuth.instance.currentUser?.getIdToken();
      if (firebaseToken == null || firebaseToken.isEmpty) {
        throw StateError('جلسة Firebase غير متاحة؛ سجّل الدخول ثم أعد المحاولة');
      }
    } catch (error) {
      await _secureStorage.write(
        key: _lastErrorKey,
        value: 'النسخة المركزية معلّقة: $error',
      );
      // Personal Drive can still finish; the central marker is retained.
    }
  }

  // A central backup with no usable Firebase token must remain queued.
  // Returning false asks WorkManager to retry with exponential backoff; the
  // dirty marker is deliberately left untouched. A personal Drive upload may
  // still proceed when its own authorization is available.
  if (centralDue && firebaseToken == null &&
      (!personalDue || driveToken == null)) {
    return false;
  }

  // Do not create/upload a snapshot unless at least one destination can run.
  if (!personalDue || driveToken == null) {
    if (!centralDue || firebaseToken == null) return true;
  }
  if (personalDue && driveToken == null && (!centralDue || firebaseToken == null)) {
    return true;
  }

  final accounting = AccountingService(database);
  final backup = BackupService(accounting);
  final drive = driveToken == null ? null : PersonalDriveApi();
  final central = CentralAppsScriptBackupApi();
  File? snapshot;
  File? encrypted;
  try {
    // Existing accounts resolve the immutable station UUID/type from the
    // central registry before this device is allowed to mint a local UUID.
    Map<String, String>? serverBinding;
    if (centralDue && firebaseToken != null) {
      try {
        serverBinding = await central.getStationBinding(idToken: firebaseToken);
      } on CentralAppsScriptBackupException catch (error) {
        // A missing binding is the first-device claim path. The bridge's
        // ALLOWED_UIDS allowlist decides whether this manually provisioned
        // Firebase account may create its one station binding on upload.
        if (error.code != 'STATION_BINDING_NOT_FOUND') rethrow;
      }
      final binding = serverBinding;
      if (binding != null) {
        await database.transaction((tx) async {
          await backup.adoptCentralStationBinding(
            tx,
            stationUuid: binding['stationUuid']!,
            systemType: binding['systemType']!,
          );
        });
      }
    }
    final stationUuid = await StationBackupIdentity.ensure(await database.db);
    final configRows = await database.query(
      'settings', columns: ['key', 'value'],
      where: "key IN ('system_type','station_name')",
    );
    final config = <String, String>{
      for (final row in configRows) '${row['key']}': '${row['value'] ?? ''}',
    };
    final systemType = config['system_type'] ?? 'diesel';
    final stationName = config['station_name'] ?? 'المحطة';
    if (serverBinding != null &&
        (stationUuid != serverBinding['stationUuid'] ||
            systemType != serverBinding['systemType'])) {
      throw StateError('لم يتم اعتماد هوية المحطة المركزية بأمان؛ أُوقف الرفع');
    }
    snapshot = await backup.createDatabaseBackup();
    encrypted = File('${snapshot.path}.saqia');
    await BackupEncryptionService().encryptDatabase(
      source: snapshot,
      destination: encrypted,
      password: password,
      stationUuid: stationUuid,
      systemType: systemType,
    );

    if (personalDue && driveToken != null && drive != null) {
      final uploaded = await drive.uploadBackup(
        token: driveToken, file: encrypted, systemType: systemType,
        stationName: stationName, stationUuid: stationUuid,
      );
      await database.clearBackupDirtyIfUnchanged(capturedPersonal);
      try {
        await drive.retainNewestBackups(driveToken, keep: 10, stationUuid: stationUuid);
      } catch (retentionError) {
        await _secureStorage.write(
          key: _lastErrorKey,
          value: 'تم رفع النسخة الشخصية، لكن تعذر تنظيف النسخ القديمة: $retentionError',
        );
      }
      await database.insert('backup_records', {
        'path': 'Google Drive personal: ${uploaded['id']}',
        'created_at': DateTime.now().toUtc().toIso8601String(),
        'status': 'drive_uploaded',
        'notes': 'رفع تلقائي إلى Drive الشخصي؛ اسم النسخة: ${uploaded['name'] ?? 'نسخة السقيا'}',
      });
      await _secureStorage.write(
        key: _lastSuccessKey,
        value: DateTime.now().toUtc().toIso8601String(),
      );
    }

    if (centralDue && firebaseToken != null) {
      final uploaded = await central.uploadEncryptedBackup(
        file: encrypted,
        stationUuid: stationUuid,
        systemType: systemType,
        idToken: firebaseToken,
      );
      await database.clearCentralBackupDirtyIfUnchanged(capturedCentral);
      await database.insert('backup_records', {
        'path': 'Google Drive central Apps Script: ${uploaded['fileId']}',
        'created_at': DateTime.now().toUtc().toIso8601String(),
        'status': 'central_drive_uploaded',
        'notes': 'رفع تلقائي مركزي؛ station_uuid=$stationUuid؛ system_type=$systemType؛ اسم الملف: ${uploaded['fileName'] ?? CentralAppsScriptBackupApi.baseSnapshotName}',
      });
      await _secureStorage.write(
        key: _lastCentralSuccessKey,
        value: DateTime.now().toUtc().toIso8601String(),
      );
    }

    if (personalDue && driveToken == null) {
      // Keep personal dirty state to retry when the user reconnects Drive.
      return true;
    }
    if (centralDue && firebaseToken == null) {
      // Keep central dirty state; a later WorkManager retry/app resume will
      // attempt again without requiring the personal marker to still exist.
      return false;
    }
    await _secureStorage.delete(key: _lastErrorKey);
    return true;
  } finally {
    drive?.close();
    central.close();
    if (encrypted != null && await encrypted.exists()) {
      try { await encrypted.delete(); } catch (_) {}
    }
    if (snapshot != null && await snapshot.exists()) {
      try { await snapshot.delete(); } catch (_) {}
    }
  }
}
