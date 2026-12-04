import 'dart:io';
import 'dart:ui' as ui;
import 'package:flutter/widgets.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:workmanager/workmanager.dart';
import '../data/local/database.dart';
import '../domain/accounting/accounting_service.dart';
import 'automatic_backup_policy.dart';
import 'backup_encryption_service.dart';
import 'backup_service.dart';
import 'personal_drive_backup_service.dart';
import 'station_backup_identity.dart';

const automaticDriveBackupTask = 'saqia.automatic_personal_drive_backup';
const automaticDriveBackupUniqueName = 'saqia-personal-drive-backup-every-3h';
const _secureStorage = FlutterSecureStorage();
const _enabledKey = 'saqia.auto_drive_backup.enabled';
const _passwordKey = 'saqia.auto_drive_backup.encryption_password';
const _lastSuccessKey = 'saqia.auto_drive_backup.last_success_utc';
const _lastErrorKey = 'saqia.auto_drive_backup.last_error';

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
      'settings', columns: ['value'], where: 'key=?',
      whereArgs: ['backup_dirty_since_utc'], limit: 1,
    );
    if (rows.isEmpty) return;
    final dirty = DateTime.tryParse('${rows.first['value'] ?? ''}');
    final elapsed = dirty == null ? Duration.zero : DateTime.now().toUtc().difference(dirty.toUtc());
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
    await register();
    await Workmanager().registerOneOffTask(
      automaticDriveBackupUniqueName, automaticDriveBackupTask,
      constraints: Constraints(networkType: NetworkType.connected),
      existingWorkPolicy: ExistingWorkPolicy.keep,
      backoffPolicy: BackoffPolicy.exponential,
      backoffPolicyDelay: const Duration(minutes: 1),
    );
  }
  static Future<void> disable() async => _secureStorage.write(key: _enabledKey, value: 'false');
  static Future<bool> isEnabled() async => await _secureStorage.read(key: _enabledKey) == 'true';
  static Future<String?> lastSuccess() => _secureStorage.read(key: _lastSuccessKey);
  static Future<String?> lastError() => _secureStorage.read(key: _lastErrorKey);
}

@pragma('vm:entry-point')
void automaticDriveBackupDispatcher() {
  Workmanager().executeTask((taskName, inputData) async {
    WidgetsFlutterBinding.ensureInitialized();
    ui.DartPluginRegistrant.ensureInitialized();
    try {
      if (taskName != automaticDriveBackupTask) return true;
      return await _runAutomaticDriveBackup();
    } catch (error) {
      await _secureStorage.write(key: _lastErrorKey, value: error.toString());
      return false;
    }
  });
}

Future<bool> _runAutomaticDriveBackup() async {
  if (!Platform.isAndroid) return true;
  if (await _secureStorage.read(key: _enabledKey) != 'true') return true;
  final password = await _secureStorage.read(key: _passwordKey);
  if (password == null || password.length < BackupEncryptionService.minimumPasswordLength) {
    await _secureStorage.write(key: _lastErrorKey, value: 'يلزم إعادة إعداد كلمة مرور النسخ التلقائي من داخل التطبيق');
    return true;
  }
  final database = AppDatabase.instance;
  final dirtyRows = await database.query('settings', columns: ['value'], where: 'key=?', whereArgs: ['backup_dirty_since_utc'], limit: 1);
  if (dirtyRows.isEmpty) {
    if ((await _secureStorage.read(key: _lastErrorKey)) == null) {
      await _secureStorage.delete(key: _lastErrorKey);
    }
    return true;
  }
  final capturedDirty = '${dirtyRows.first['value'] ?? ''}';
  final dirtySince = DateTime.tryParse(capturedDirty);
  if (!const AutomaticBackupPolicy().isDue(dirtySinceUtc: dirtySince, nowUtc: DateTime.now().toUtc())) return true;

  final google = GoogleSignIn.instance;
  await google.initialize(serverClientId: PersonalDriveAuthorization.webClientId);
  final lightweight = google.attemptLightweightAuthentication();
  if (lightweight == null) {
    await _secureStorage.write(key: _lastErrorKey, value: 'تعذر استعادة جلسة Google في الخلفية؛ افتح التطبيق وأعد ربط Drive');
    return true;
  }
  final account = await lightweight;
  if (account == null) {
    await _secureStorage.write(key: _lastErrorKey, value: 'جلسة Google غير متاحة؛ افتح التطبيق وأعد ربط Drive');
    return true;
  }
  final authorization = await account.authorizationClient.authorizationForScopes(const [PersonalDriveAuthorization.driveFileScope]);
  if (authorization == null || authorization.accessToken.isEmpty) {
    await _secureStorage.write(key: _lastErrorKey, value: 'انتهت صلاحية Drive؛ افتح التطبيق وأعد منح الصلاحية');
    return true;
  }

  final accounting = AccountingService(database);
  final backup = BackupService(accounting);
  final drive = PersonalDriveApi();
  File? snapshot;
  File? encrypted;
  try {
    final stationUuid = await StationBackupIdentity.ensure(await database.db);
    final configRows = await database.query('settings', columns: ['key', 'value'], where: "key IN ('system_type','station_name')");
    final config = <String, String>{for (final row in configRows) '${row['key']}': '${row['value'] ?? ''}'};
    final systemType = config['system_type'] ?? 'diesel';
    final stationName = config['station_name'] ?? 'المحطة';
    snapshot = await backup.createDatabaseBackup();
    encrypted = File('${snapshot.path}.saqia');
    await BackupEncryptionService().encryptDatabase(source: snapshot, destination: encrypted, password: password, stationUuid: stationUuid, systemType: systemType);
    final uploaded = await drive.uploadBackup(token: authorization.accessToken, file: encrypted, systemType: systemType, stationName: stationName, stationUuid: stationUuid);
    await database.clearBackupDirtyIfUnchanged(capturedDirty);
    try {
      await drive.retainNewestBackups(authorization.accessToken, keep: 10);
    } catch (retentionError) {
      await _secureStorage.write(key: _lastErrorKey, value: 'تم رفع النسخة، لكن تعذر تنظيف النسخ القديمة: $retentionError');
    }
    await database.insert('backup_records', {
      'path': 'Google Drive personal: ${uploaded['id']}',
      'created_at': DateTime.now().toUtc().toIso8601String(),
      'status': 'drive_uploaded',
      'notes': 'رفع تلقائي إلى Drive؛ اسم النسخة: ${uploaded['name'] ?? 'نسخة السقيا'}',
    });
    await _secureStorage.write(key: _lastSuccessKey, value: DateTime.now().toUtc().toIso8601String());
    await _secureStorage.delete(key: _lastErrorKey);
    return true;
  } finally {
    drive.close();
    if (encrypted != null && await encrypted.exists()) { try { await encrypted.delete(); } catch (_) {} }
    if (snapshot != null && await snapshot.exists()) { try { await snapshot.delete(); } catch (_) {} }
  }
}
