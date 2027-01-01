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
import 'backup_service.dart';
import 'personal_drive_backup_service.dart';
import 'station_backup_identity.dart';
import 'central_apps_script_backup_service.dart';
import '../firebase/station_firebase_config.dart';
import 'backup_account_scope.dart';

const automaticDriveBackupTask = 'saqia.automatic_personal_drive_backup';
const automaticDriveBackupUniqueName = 'saqia-personal-drive-backup-every-3h';
const automaticDriveBackupPeriodicUniqueName = 'saqia-automatic-backup-periodic-safety-net';
const automaticDriveBackupFollowUpUniqueName = 'saqia-automatic-backup-follow-up';
const _secureStorage = FlutterSecureStorage();
const _enabledKey = 'saqia.auto_drive_backup.enabled';
const _centralEnabledKey = 'saqia.auto_central_backup.enabled';
const _lastSuccessKey = 'saqia.auto_drive_backup.last_success_utc';
const _lastErrorKey = 'saqia.auto_drive_backup.last_error';
const _lastCentralSuccessKey = 'saqia.auto_central_backup.last_success_utc';
const _centralRequestStatusKey = 'saqia.auto_central_backup.request_status';
const _centralRequestErrorKey = 'saqia.auto_central_backup.request_error';

class AutomaticDriveBackupScheduler {
  static Future<void> initializeAndSchedule() async {
    await Workmanager().initialize(automaticDriveBackupDispatcher);
    // Central backup is enabled by default on new and upgraded installs.
    // An explicit user opt-out ('false') is always respected.
    final centralPreference = await _secureStorage.read(key: _centralEnabledKey);
    if (centralPreference == null) {
      await _secureStorage.write(key: _centralEnabledKey, value: 'true');
    }
    await register();
  }

  /// Detects an already-linked Google account without showing an account picker.
  static Future<bool> isPersonalDriveLinked() async {
    try {
      final google = GoogleSignIn.instance;
      await google.initialize(
        serverClientId: PersonalDriveAuthorization.webClientId,
      );
      final lightweight = google.attemptLightweightAuthentication();
      final account = lightweight == null ? null : await lightweight;
      return account != null;
    } catch (_) {
      return false;
    }
  }

  /// A personal dirty marker is relevant at exit only when personal Drive is
  /// enabled or already linked. The central marker always counts because
  /// central backup is the app's default destination.
  static Future<bool> hasPendingBackup() async {
    final rows = await AppDatabase.instance.query(
      'settings',
      columns: ['key'],
      where: "key IN ('backup_dirty_since_utc','central_backup_dirty_since_utc')",
    );
    final centralPending = rows.any(
      (row) => row['key'] == 'central_backup_dirty_since_utc',
    );
    if (centralPending) return true;
    final personalPending = rows.any(
      (row) => row['key'] == 'backup_dirty_since_utc',
    );
    if (!personalPending) return false;
    return await isPersonalEnabled() || await isPersonalDriveLinked();
  }

  /// Runs the central backup and, when Google Drive is already linked, the
  /// personal backup after the user confirms. No account picker is shown.
  static Future<bool> backupNow() async {
    final personalEnabled = await isPersonalEnabled();
    final personalLinked = await isPersonalDriveLinked();
    return _runAutomaticDriveBackup(
      forceCentral: true,
      forcePersonal: personalEnabled || personalLinked,
    );
  }
  /// Re-queues a due check from the persisted first-dirty time. This one-off
  /// task is unique, survives reboot, and waits for connectivity.
  static Future<void> register() async {
    final personalEnabled = await _secureStorage.read(key: _enabledKey) == 'true';
    final centralEnabled = await _secureStorage.read(key: _centralEnabledKey) == 'true';
    if (!personalEnabled && !centralEnabled) return;

    // Durable periodic safety net: a completed one-off task cannot strand a
    // dirty marker if another edit arrives while its snapshot is uploading.
    // The worker still checks the first-dirty timestamp, so this does NOT
    // upload every three hours when there are no changes.
    await Workmanager().registerPeriodicTask(
      automaticDriveBackupPeriodicUniqueName,
      automaticDriveBackupTask,
      frequency: const Duration(hours: 3),
      initialDelay: const Duration(hours: 3),
      constraints: Constraints(networkType: NetworkType.connected),
      existingWorkPolicy: ExistingPeriodicWorkPolicy.update,
      backoffPolicy: BackoffPolicy.exponential,
      backoffPolicyDelay: const Duration(minutes: 1),
    );

    final rows = await AppDatabase.instance.query(
      'settings', columns: ['key', 'value'],
      where: "key IN ('backup_dirty_since_utc','central_backup_dirty_since_utc')",
    );
    if (rows.isEmpty) return;
    final dirtyDates = rows
        .where((row) =>
            (personalEnabled && row['key'] == 'backup_dirty_since_utc') ||
            (centralEnabled && row['key'] == 'central_backup_dirty_since_utc'))
        .map((row) => DateTime.tryParse('${row['value'] ?? ''}'))
        .whereType<DateTime>()
        .toList();
    if (dirtyDates.isEmpty) return;
    dirtyDates.sort((a, b) => a.compareTo(b));
    final dirty = dirtyDates.first;
    final elapsed = DateTime.now().toUtc().difference(dirty.toUtc());
    final remaining = const AutomaticBackupPolicy().interval - elapsed;
    final firebaseUid = FirebaseAuth.instance.currentUser?.uid;
    await Workmanager().registerOneOffTask(
      automaticDriveBackupUniqueName, automaticDriveBackupTask,
      inputData: firebaseUid == null ? null : {'firebaseUid': firebaseUid},
      initialDelay: remaining.isNegative ? Duration.zero : remaining,
      constraints: Constraints(networkType: NetworkType.connected),
      existingWorkPolicy: ExistingWorkPolicy.keep,
      backoffPolicy: BackoffPolicy.exponential,
      backoffPolicyDelay: const Duration(minutes: 1),
    );
  }
  /// Schedules a follow-up check after a worker finishes. A distinct
  /// unique chain avoids WorkManager KEEP ignoring a task registered by the
  /// currently-running one-off task. APPEND serializes repeated follow-ups.
  static Future<void> schedulePendingFollowUp() async {
    final personalEnabled = await _secureStorage.read(key: _enabledKey) == 'true';
    final centralEnabled = await _secureStorage.read(key: _centralEnabledKey) == 'true';
    if (!personalEnabled && !centralEnabled) return;
    final rows = await AppDatabase.instance.query(
      'settings', columns: ['key', 'value'],
      where: "key IN ('backup_dirty_since_utc','central_backup_dirty_since_utc')",
    );
    final dates = rows
        .where((row) =>
            (personalEnabled && row['key'] == 'backup_dirty_since_utc') ||
            (centralEnabled && row['key'] == 'central_backup_dirty_since_utc'))
        .map((row) => DateTime.tryParse('${row['value'] ?? ''}'))
        .whereType<DateTime>()
        .toList();
    if (dates.isEmpty) return;
    dates.sort((a, b) => a.compareTo(b));
    final remaining = const AutomaticBackupPolicy().interval -
        DateTime.now().toUtc().difference(dates.first.toUtc());
    // If a revision changed during upload, retry shortly. If authorization
    // needs user interaction, the connected periodic safety net remains.
    final delay = remaining.isNegative
        ? const Duration(minutes: 15)
        : remaining;
    final uid = FirebaseAuth.instance.currentUser?.uid;
    await Workmanager().registerOneOffTask(
      automaticDriveBackupFollowUpUniqueName,
      automaticDriveBackupTask,
      inputData: uid == null ? null : {'firebaseUid': uid},
      initialDelay: delay,
      constraints: Constraints(networkType: NetworkType.connected),
      existingWorkPolicy: ExistingWorkPolicy.append,
      backoffPolicy: BackoffPolicy.exponential,
      backoffPolicyDelay: const Duration(minutes: 1),
    );
  }

  static Future<void> enablePersonal() async {
    await _secureStorage.delete(key: 'saqia.auto_drive_backup.encryption_password');
    await _secureStorage.write(key: _enabledKey, value: 'true');
    await register();
    await Workmanager().registerOneOffTask(
      automaticDriveBackupUniqueName, automaticDriveBackupTask,
      inputData: FirebaseAuth.instance.currentUser?.uid == null
          ? null
          : {'firebaseUid': FirebaseAuth.instance.currentUser!.uid},
      constraints: Constraints(networkType: NetworkType.connected),
      existingWorkPolicy: ExistingWorkPolicy.keep,
      backoffPolicy: BackoffPolicy.exponential,
      backoffPolicyDelay: const Duration(minutes: 1),
    );
  }
  static Future<void> enableCentral() async {
    await _secureStorage.write(key: _centralEnabledKey, value: 'true');
    final pending = await AppDatabase.instance.query(
      'settings', columns: ['value'], where: 'key=?',
      whereArgs: ['central_backup_dirty_since_utc'], limit: 1,
    );
    if (pending.isEmpty) {
      final now = DateTime.now().toUtc().toIso8601String();
      await (await AppDatabase.instance.db).rawInsert(
        'INSERT OR IGNORE INTO settings (key,value,updated_at) VALUES (?,?,?)',
        ['central_backup_dirty_since_utc', now, now],
      );
    }
    await register();
    await Workmanager().registerOneOffTask(
      'saqia-central-drive-backup-initial', automaticDriveBackupTask,
      inputData: {
        'forceCentral': true,
        if (FirebaseAuth.instance.currentUser?.uid case final uid?) 'firebaseUid': uid,
      },
      constraints: Constraints(networkType: NetworkType.connected),
      existingWorkPolicy: ExistingWorkPolicy.replace,
      backoffPolicy: BackoffPolicy.exponential,
      backoffPolicyDelay: const Duration(minutes: 1),
    );
  }
  /// Queues an immediate central-only upload for diagnostics/manual verification.
  /// It preserves the existing dirty marker and does not force a personal Drive upload.
  static Future<void> requestCentralBackupNow() async {
    if (await _secureStorage.read(key: _centralEnabledKey) != 'true') {
      throw StateError('فعّل النسخ المركزي التلقائي أولًا قبل طلب الرفع المركزي');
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
        inputData: {
          'forceCentral': true,
          if (FirebaseAuth.instance.currentUser?.uid case final uid?) 'firebaseUid': uid,
        },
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

  static Future<void> disablePersonal() async => _secureStorage.write(key: _enabledKey, value: 'false');
  static Future<void> disableCentral() async => _secureStorage.write(key: _centralEnabledKey, value: 'false');
  static Future<bool> isPersonalEnabled() async => await _secureStorage.read(key: _enabledKey) == 'true';
  static Future<bool> isCentralEnabled() async => await _secureStorage.read(key: _centralEnabledKey) == 'true';
  // Backward-compatible aliases for older call sites.
  static Future<void> enable() => enablePersonal();
  static Future<void> disable() => disablePersonal();
  static Future<bool> isEnabled() => isPersonalEnabled();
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
      final queuedFirebaseUid = inputData?['firebaseUid'] as String?;
      final completed = await _runAutomaticDriveBackup(
        forceCentral: forceCentral,
        firebaseUidOverride: queuedFirebaseUid,
      );
      if (completed) {
        try {
          await AutomaticDriveBackupScheduler.schedulePendingFollowUp();
        } catch (_) {
          // The durable dirty marker and periodic safety net remain available.
        }
      }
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

Future<String?> _captureBackupRevision(
  AppDatabase database, {
  required String? dirtySinceUtc,
  required String revisionKey,
}) async {
  if (dirtySinceUtc == null) return null;
  var rows = await database.query(
    'settings',
    columns: ['value'],
    where: 'key=?',
    whereArgs: [revisionKey],
    limit: 1,
  );
  if (rows.isEmpty) {
    final now = DateTime.now().toUtc().toIso8601String();
    await (await database.db).rawInsert(
      'INSERT OR IGNORE INTO settings (key,value,updated_at) VALUES (?,?,?)',
      [revisionKey, dirtySinceUtc, now],
    );
    rows = await database.query(
      'settings',
      columns: ['value'],
      where: 'key=?',
      whereArgs: [revisionKey],
      limit: 1,
    );
  }
  return rows.isEmpty ? null : '${rows.first['value'] ?? ''}';
}

Future<bool> _runAutomaticDriveBackup({
  bool forceCentral = false,
  bool forcePersonal = false,
  String? firebaseUidOverride,
}) async {
  if (!Platform.isAndroid) return true;
  final personalEnabled = await _secureStorage.read(key: _enabledKey) == 'true';
  final centralEnabled = await _secureStorage.read(key: _centralEnabledKey) == 'true';
  if (!personalEnabled && !centralEnabled && !forceCentral) return true;
  await _secureStorage.delete(key: 'saqia.auto_drive_backup.encryption_password');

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

  // Backfill revision markers for installations upgraded with an older
  // pending dirty marker. Future mutations advance the revision every time.
  final capturedPersonalRevision = await _captureBackupRevision(
    database,
    dirtySinceUtc: capturedPersonal,
    revisionKey: 'backup_dirty_revision_utc',
  );
  final capturedCentralRevision = await _captureBackupRevision(
    database,
    dirtySinceUtc: capturedCentral,
    revisionKey: 'central_backup_revision_utc',
  );
  final nowUtc = DateTime.now().toUtc();
  final personalDue = (personalEnabled || forcePersonal) &&
      capturedPersonal != null &&
      (forcePersonal || (!forceCentral &&
          const AutomaticBackupPolicy().isDue(
            dirtySinceUtc: DateTime.tryParse(capturedPersonal), nowUtc: nowUtc,
          )));
  final centralDue = (centralEnabled || forceCentral) && capturedCentral != null &&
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

  String? firebaseUid;
  if (centralDue) {
    try {
      if (Firebase.apps.isEmpty) {
        final options = StationFirebaseConfig.androidOptions;
        if (options == null) throw StateError('إعداد Firebase للمحطة غير متوفر');
        await Firebase.initializeApp(options: options);
      }
      firebaseUid = resolveFirebaseBackupUid(
        currentUid: FirebaseAuth.instance.currentUser?.uid,
        queuedUid: firebaseUidOverride,
      );
      if (firebaseUid == null || firebaseUid.isEmpty) {
        throw StateError('لا يوجد حساب Firebase مسجل الدخول؛ سجّل الدخول ثم أعد المحاولة');
      }
    } catch (error) {
      await _secureStorage.write(
        key: _lastErrorKey,
        value: 'النسخة المركزية معلّقة: $error',
      );
      // Personal Drive can still finish; the central marker is retained.
    }
  }

  // Central backup is independent of GoogleSignIn and personal Drive OAuth.
  // Its only client-side account context is the Firebase UID captured when
  // the central job was queued (with the current Firebase session as fallback).
  // Keep the central dirty marker and retry if no Firebase account is available.
  if (centralDue && firebaseUid == null && !(personalDue && driveToken != null)) {
    return false;
  }

  // Do not create a snapshot unless at least one destination can run.
  final canUploadPersonal = personalDue && driveToken != null;
  final canUploadCentral = centralDue && firebaseUid != null;
  if (!canUploadPersonal && !canUploadCentral) return true;

  final accounting = AccountingService(database);
  final backup = BackupService(accounting);
  final drive = driveToken == null ? null : PersonalDriveApi();
  final central = CentralAppsScriptBackupApi();
  File? snapshot;
  try {
    // Station UUID remains local backup metadata only. It is not sent to the
    // central bridge and does not determine which account folder is accessed.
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
    snapshot = await backup.createDatabaseBackup();

    if (personalDue && driveToken != null && drive != null) {
      final uploaded = await drive.uploadBackup(
        token: driveToken, file: snapshot, systemType: systemType,
        stationName: stationName, stationUuid: stationUuid,
      );
      await database.clearBackupDirtyIfUnchanged(
        capturedPersonal,
        capturedRevisionUtc: capturedPersonalRevision,
      );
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

    if (centralDue && firebaseUid != null) {
      final uploaded = await central.uploadBackup(
        file: snapshot,
        uid: firebaseUid,
        systemType: systemType,
        stationName: stationName,
      );
      await database.clearCentralBackupDirtyIfUnchanged(
        capturedCentral,
        capturedRevisionUtc: capturedCentralRevision,
      );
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
      // Keep personal dirty state. An exit-confirmed save must not report
      // completion while a previously linked personal destination is pending.
      return !forcePersonal;
    }
    if (centralDue && firebaseUid == null) {
      // Keep central dirty state; a later WorkManager retry/app resume will
      // attempt again without requiring the personal marker to still exist.
      return false;
    }
    await _secureStorage.delete(key: _lastErrorKey);
    return true;
  } finally {
    drive?.close();
    central.close();
    if (snapshot != null && await snapshot.exists()) {
      try { await snapshot.delete(); } catch (_) {}
    }
  }
}
