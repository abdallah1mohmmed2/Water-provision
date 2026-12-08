import 'dart:convert';
import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:sqflite/sqflite.dart';
import 'package:sqlite3/sqlite3.dart' as bundled_sqlite;
import 'package:uuid/uuid.dart';
import '../domain/accounting/accounting_service.dart';
import 'station_backup_identity.dart';

/// Creates a consistent SQLite snapshot without depending on the Android
/// platform SQLite version. Android's bundled SQLite can be older than 3.27
/// and reject VACUUM INTO, even when the same command passes on desktop CI.
///
/// The sqlite3 package is built from the pinned amalgamation for Android.
/// Its Online Backup API reads the live database (including committed WAL
/// content) and creates a consistent snapshot while the sqflite connection
/// remains open. The web implementation keeps using its supported SQL engine.
Future<void> createConsistentSnapshot(Database database, String targetPath) async {
  // Android devices may ship SQLite older than 3.27, so use the pinned
  // sqlite3 amalgamation there. Desktop/iOS and web use their platform SQL
  // engine; this also keeps FFI integration tests on the same VACUUM INTO path
  // that is independently verified by CI instead of opening a second native
  // SQLite connection against the test database.
  if (kIsWeb) {
    throw UnsupportedError('إنشاء نسخة SQLite من هذا المسار غير مدعوم على الويب');
  }
  if (defaultTargetPlatform != TargetPlatform.android) {
    final escapedTargetPath = targetPath.replaceAll("'", "''");
    await database.execute("VACUUM INTO '$escapedTargetPath'");
    return;
  }

  bundled_sqlite.Database? source;
  bundled_sqlite.Database? destination;
  try {
    source = bundled_sqlite.sqlite3.open(
      database.path,
      mode: bundled_sqlite.OpenMode.readOnly,
    );
    destination = bundled_sqlite.sqlite3.open(
      targetPath,
      mode: bundled_sqlite.OpenMode.readWriteCreate,
    );
    await source.backup(destination).drain<void>();
  } finally {
    destination?.close();
    source?.close();
  }
}

class BackupService {
  final AccountingService accounting;
  BackupService([AccountingService? a]) : accounting = a ?? AccountingService();

  Future<String> databasePath() async {
    final dir = await getDatabasesPath();
    return p.join(dir, 'saqia_station_v2.db');
  }

  Future<void> _checkpointWalBeforeFileCopy(Database liveDb) async {
    final result = await liveDb.rawQuery('PRAGMA wal_checkpoint(TRUNCATE)');
    if (result.isNotEmpty && ((result.first['busy'] as num?)?.toInt() ?? 0) != 0) {
      throw StateError('قاعدة البيانات مشغولة؛ تعذر تجهيز نسخة الإنقاذ بأمان');
    }
  }

  String _backupTimestamp(DateTime value) {
    String two(int number) => number.toString().padLeft(2, '0');
    return '${value.year}-${two(value.month)}-${two(value.day)}_'
        '${two(value.hour)}-${two(value.minute)}-${two(value.second)}';
  }

  Future<Directory> _temporaryBackupDirectory() async {
    final temporary = await getTemporaryDirectory();
    final directory = Directory(p.join(temporary.path, 'saqia_backups'));
    await directory.create(recursive: true);
    return directory;
  }

  Future<void> _cleanupStaleBackups() async {
    final dir = await _temporaryBackupDirectory();
    final cutoff = DateTime.now().subtract(const Duration(hours: 1));
    try {
      await for (final entity in dir.list()) {
        if (entity is! File || !p.basename(entity.path).startsWith('نسخة_')) continue;
        try { if ((await entity.lastModified()).isBefore(cutoff)) await entity.delete(); } catch (_) {}
      }
    } catch (_) {}
  }

  Future<File> createDatabaseBackup() async {
    if (kIsWeb) {
      throw UnsupportedError('النسخ الاحتياطي لقاعدة SQLite غير مدعوم على الويب');
    }
    await _cleanupStaleBackups();
    final source = File(await databasePath());
    if (!await source.exists()) throw StateError('ملف قاعدة البيانات غير موجود');

    // اقرأ هوية المنظومة قبل إغلاق الاتصال؛ القراءة بعد close كانت تجعل إنشاء
    // النسخة يفشل قبل الوصول إلى التحقق الفعلي.
    final stationUuid = await StationBackupIdentity.ensure(await accounting.database.db);
    final typeRows = await accounting.database.query("SELECT value FROM settings WHERE key='system_type' LIMIT 1");
    final currentType = typeRows.isEmpty ? 'diesel' : '${typeRows.first['value']}';
    final stationRows = await accounting.database.query("SELECT value FROM settings WHERE key='station_name' LIMIT 1");
    final rawStationName = stationRows.isEmpty ? '' : '${stationRows.first['value']}';
    final sanitizedStationName = rawStationName
        .trim()
        .replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
    final stationName = sanitizedStationName.isEmpty
        ? 'المنظومة'
        : sanitizedStationName.length > 80
            ? sanitizedStationName.substring(0, 80)
            : sanitizedStationName;

    // Create a transactionally consistent snapshot through SQLite's Online
    // Backup API. Do not close the live sqflite handle: other app/background
    // work may already hold it, and closing it can make a concurrent caller
    // fail with database_closed. SQLite's backup API includes committed WAL
    // content and produces a point-in-time snapshot while the live DB remains
    // available.
    final dir = await _temporaryBackupDirectory();
    final createdAt = DateTime.now();
    final name = 'نسخة_${stationName}_${_backupTimestamp(createdAt)}.db';
    final target = File(p.join(dir.path, name));
    if (await target.exists()) await target.delete();
    var completed = false;
    final targetWal = File('${target.path}-wal');
    final targetShm = File('${target.path}-shm');
    try {
      await accounting.database.runExclusiveMaintenance(() async {
        final liveDb = await accounting.database.maintenanceDb;
        final lockedStationUuid = await StationBackupIdentity.ensure(liveDb);
        final lockedTypeRows = await liveDb.query(
          'settings', columns: ['value'], where: 'key=?', whereArgs: ['system_type'], limit: 1,
        );
        final lockedType = lockedTypeRows.isEmpty ? 'diesel' : '${lockedTypeRows.first['value']}';
        if (lockedStationUuid != stationUuid || lockedType != currentType) {
          throw StateError('تغيرت هوية المحطة أو نوع المنظومة أثناء تجهيز النسخة؛ أعد المحاولة');
        }
        await createConsistentSnapshot(liveDb, target.path);
        if (!await target.exists() || await target.length() < 16) {
          throw StateError('تعذر إنشاء نسخة SQLite متسقة');
        }
      });
      // Store this backup's manifest in the snapshot, not the live database.
      final snapshotDb = await openDatabase(target.path);
      try {
        await snapshotDb.execute('CREATE TABLE IF NOT EXISTS backup_manifest (backup_id TEXT PRIMARY KEY, station_uuid TEXT NOT NULL, system_type TEXT NOT NULL, created_at_utc TEXT NOT NULL, database_user_version INTEGER NOT NULL, manifest_version INTEGER NOT NULL)');
        // A restored snapshot may already carry an older manifest; replace it
        // so each exported snapshot has exactly one current backup identity.
        await snapshotDb.delete('backup_manifest');
        await snapshotDb.insert('backup_manifest', {
          'backup_id': const Uuid().v4(),
          'station_uuid': stationUuid,
          'system_type': currentType,
          'created_at_utc': createdAt.toUtc().toIso8601String(),
          'database_user_version': await snapshotDb.getVersion(),
          'manifest_version': 1,
        });
      } finally {
        await snapshotDb.close();
      }
      final check = await validateDatabaseFile(target.path, expectedSystemType: currentType, expectedStationUuid: stationUuid);
      if (check['valid'] != true) {
        throw StateError('${check['error'] ?? 'النسخة الاحتياطية غير صالحة'}');
      }
      completed = true;
    } finally {
      // Snapshot is discarded unless its manifest and integrity checks pass.
      if (!completed) {
        if (await target.exists()) await target.delete();
        if (await targetWal.exists()) await targetWal.delete();
        if (await targetShm.exists()) await targetShm.delete();
      }
    }
    return target;
  }

  Future<void> _recordBackup(String path, String notes) async {
    // لا نسجل العملية إلا بعد اكتمالها والتحقق من الملف النهائي.
    await accounting.database.db;
    await accounting.database.insert('backup_records', {
      'path': path,
      'created_at': DateTime.now().toIso8601String(),
      'status': 'created',
      'notes': notes,
    });
  }

  /// Ensures the decrypted temporary snapshot carries the authenticated
  /// station UUID from its encrypted envelope before it can be installed.
  /// This only edits the temporary candidate file, never the live database.
  Future<void> ensureBackupIdentityInDatabaseFile(
    String path,
    String authenticatedStationUuid,
  ) async {
    final candidate = await openDatabase(path);
    try {
      final rows = await candidate.query(
        'settings',
        columns: ['value'],
        where: 'key=?',
        whereArgs: [StationBackupIdentity.settingKey],
        limit: 1,
      );
      if (rows.isNotEmpty) {
        final stored = '${rows.single['value'] ?? ''}'.trim();
        if (stored.isNotEmpty && stored != authenticatedStationUuid) {
          throw StateError('معرّف المحطة داخل قاعدة النسخة لا يطابق هوية الحزمة المشفرة');
        }
        if (stored.isNotEmpty) return;
      }
      final columns = await candidate.rawQuery('PRAGMA table_info("settings")');
      final values = <String, Object?>{
        'key': StationBackupIdentity.settingKey,
        'value': authenticatedStationUuid,
      };
      if (columns.any((column) => column['name'] == 'updated_at')) {
        values['updated_at'] = DateTime.now().toUtc().toIso8601String();
      }
      await candidate.insert('settings', values, conflictAlgorithm: ConflictAlgorithm.replace);
    } finally {
      await candidate.close();
    }
  }

  Future<String?> saveBackupToLocation() async {
    final file = await createDatabaseBackup();
    try {
      final bytes = await file.readAsBytes();
      if (bytes.isEmpty) throw StateError('ملف النسخة الاحتياطية فارغ');
      final path = await FilePicker.platform.saveFile(
        dialogTitle: 'حفظ النسخة الاحتياطية',
        fileName: p.basename(file.path),
        type: FileType.custom,
        allowedExtensions: ['db'],
        bytes: bytes,
      );
      if (path == null || path.trim().isEmpty) return null;
      if (!kIsWeb && defaultTargetPlatform != TargetPlatform.android &&
          defaultTargetPlatform != TargetPlatform.iOS) {
        await File(path).writeAsBytes(bytes, flush: true);
      }
      try {
        await _recordBackup(
          path,
          'نسخة المنظومة: ${p.basename(path)}. نسخة SQLite حُفظت عبر نافذة الحفظ الأصلية بعد التحقق من محتواها قبل الحفظ',
        );
      } catch (_) {}
      return path;
    } finally {
      if (await file.exists()) await file.delete();
    }
  }

  Future<void> createAndShare() async {
    final file = await createDatabaseBackup();
    // Keep the source file available while recipient apps open/read its URI.
    // Stale shared backups are removed by _cleanupStaleBackups after one hour.
    await Share.shareXFiles([
      XFile(file.path, name: p.basename(file.path), mimeType: 'application/octet-stream'),
    ], text: 'نسخة احتياطية للمنظومة: ${p.basename(file.path)}');
  }

  Future<Uint8List> buildPortableJsonBackup() async {
    await StationBackupIdentity.ensure(await accounting.database.db);
    return Uint8List.fromList(utf8.encode(await accounting.exportStateJson()));
  }

  Future<Map<String, dynamic>> validateDatabaseFile(
    String path, {
    String? expectedSystemType,
    String? expectedStationUuid,
    bool allowMissingStationIdentity = false,
  }) async {
    Database? openedDb;
    try {
      final f = File(path);
      if (!await f.exists()) {
        return {'valid': false, 'error': 'الملف غير موجود'};
      }
      final bytes = await f.openRead(0, 16).first;
      final header = utf8.decode(bytes, allowMalformed: true);
      if (!header.startsWith('SQLite format 3')) {
        return {'valid': false, 'error': 'الملف ليس قاعدة SQLite صحيحة'};
      }
      openedDb = await openReadOnlyDatabase(path);
      final db = openedDb;
      final required = [
        'stations',
        'pumps',
        'beneficiaries',
        'irrigations',
        'payments',
        'cashboxes',
        'journal_entries',
        'journal_lines',
        'settings',
      ];
      final missing = <String>[];
      for (final t in required) {
        final r = await db.rawQuery(
          "SELECT name FROM sqlite_master WHERE type='table' AND name=?",
          [t],
        );
        if (r.isEmpty) missing.add(t);
      }
      if (missing.isNotEmpty) {
        return {'valid': false, 'error': 'النسخة ناقصة: ${missing.join(', ')}'};
      }
      final settingRows = await db.query('settings', where: 'key=?', whereArgs: ['system_type'], limit: 1);
      final backupType = settingRows.isEmpty ? null : '${settingRows.first['value']}';
      const allowed = {'diesel', 'solar', 'equivalent_hybrid'};
      if (backupType == null || !allowed.contains(backupType)) {
        return {'valid': false, 'error': 'النسخة لا تحتوي نوع منظومة صالحاً'};
      }
      if (expectedSystemType != null && backupType != expectedSystemType) {
        return {'valid': false, 'error': 'النسخة تخص منظومة $backupType بينما هذه المحطة تعمل على $expectedSystemType'};
      }
      final manifestTable = await db.rawQuery("SELECT name FROM sqlite_master WHERE type='table' AND name='backup_manifest'");
      String? backupStationUuid;
      if (manifestTable.isNotEmpty) {
        final manifests = await db.query('backup_manifest', limit: 2);
        if (manifests.length != 1) {
            return {
            'valid': false,
            'error': 'بيانات هوية النسخة الاحتياطية أو إصدار قاعدة البيانات غير مكتملة',
          };
        }
        final manifest = manifests.first;
        final actualDatabaseVersion = await db.getVersion();
        final manifestDatabaseVersion =
            (manifest['database_user_version'] as num?)?.toInt() ?? 0;
        if ((manifest['backup_id'] as String? ?? '').trim().isEmpty ||
            (manifest['station_uuid'] as String? ?? '').trim().isEmpty ||
            manifest['system_type'] != backupType ||
            (manifest['manifest_version'] as num?)?.toInt() != 1 ||
            manifestDatabaseVersion < 1 ||
            manifestDatabaseVersion != actualDatabaseVersion) {
            return {'valid': false, 'error': 'بيانات هوية النسخة الاحتياطية أو إصدار قاعدة البيانات غير مكتملة'};
        }
        backupStationUuid = '${manifest['station_uuid']}';
        final identityRows = await db.query(
          'settings',
          columns: ['value'],
          where: 'key=?',
          whereArgs: [StationBackupIdentity.settingKey],
          limit: 1,
        );
        if (identityRows.isEmpty ||
            '${identityRows.single['value'] ?? ''}'.trim() != backupStationUuid) {
            return {'valid': false, 'error': 'هوية المحطة داخل الإعدادات لا تطابق بيان النسخة'};
        }
      } else {
        // Compatibility for older unencrypted DB backups: accept only when the
        // station identity is embedded in settings and can be checked.
        final identityRows = await db.query(
          'settings',
          columns: ['value'],
          where: 'key=?',
          whereArgs: [StationBackupIdentity.settingKey],
          limit: 1,
        );
        if (identityRows.isNotEmpty) {
          final value = '${identityRows.single['value'] ?? ''}'.trim();
          if (value.isNotEmpty) backupStationUuid = value;
        }
      }
      if ((!allowMissingStationIdentity &&
              (backupStationUuid == null || backupStationUuid.isEmpty)) ||
          (expectedStationUuid != null && backupStationUuid != expectedStationUuid)) {
        return {'valid': false, 'error': 'هوية المحطة غير موجودة أو لا تطابق المحطة المستهدفة'};
      }
      final integrity = await db.rawQuery('PRAGMA integrity_check');
      if (integrity.isEmpty || integrity.first.values.first != 'ok') {
        return {'valid': false, 'error': 'قاعدة SQLite داخل النسخة غير سليمة'};
      }
      final foreignKeyIssues = await db.rawQuery('PRAGMA foreign_key_check');
      if (foreignKeyIssues.isNotEmpty) {
        return {'valid': false, 'error': 'النسخة تحتوي مراجع غير مرتبطة بين الجداول'};
      }
      return {'valid': true, 'system_type': backupType};
    } catch (e) {
      return {'valid': false, 'error': 'تعذر فحص قاعدة البيانات: $e'};
    } finally {
      await openedDb?.close();
    }
  }

  Future<Map<String, dynamic>> pickAndRestoreDatabase() async {
    final result = await FilePicker.platform.pickFiles(type: FileType.any, withData: false);
    if (result == null || result.files.isEmpty || result.files.single.path == null) {
      return {'restored': false, 'cancelled': true};
    }
    final source = result.files.single.path!;
    if (!const {'.db', '.sqlite'}.contains(p.extension(source).toLowerCase())) {
      return {'restored': false, 'error': 'يرجى اختيار ملف قاعدة بيانات بامتداد DB أو SQLite'};
    }
    final temporaryDirectory = await getTemporaryDirectory();
    final isPickerCacheCopy = p.isWithin(temporaryDirectory.path, p.normalize(source));
    try {
      return await restoreDatabaseFromFile(source);
    } finally {
      if (isPickerCacheCopy) {
        try { await File(source).delete(); } catch (_) {}
      }
    }
  }

  /// A database without a station UUID may only adopt a server-owned
  /// identity when it is genuinely empty of station/business records.
  Future<bool> hasStationBusinessData(DatabaseExecutor db) async {
    const businessTables = [
      'beneficiaries',
      'partners',
      'workers',
      'queue_entries',
      'booking_requests',
      'irrigation_sessions',
      'irrigations',
      'diesel_movements',
      'payments',
      'expenses',
      'worker_transactions',
      'partner_transactions',
      'cashbox_transfers',
      'general_accounts',
      'general_account_transactions',
      'journal_entries',
      'journal_lines',
      'downtime_records',
      'period_closures',
      'cash_reconciliations',
      'beneficiary_manual_debts',
      'accountant_reconciliation_months',
      'beneficiary_auth_codes',
      'beneficiary_sessions',
    ];
    for (final table in businessTables) {
      final exists = await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='table' AND name=?",
        [table],
      );
      if (exists.isEmpty) continue;
      final rows = await db.rawQuery(
        'SELECT COUNT(*) AS count FROM "$table"',
      );
      if (((rows.first['count'] as num?)?.toInt() ?? 0) > 0) return true;
    }
    return false;
  }

  /// Applies the Firebase account's server-owned station binding only to a
  /// clean local installation. Existing station data is never reassigned.
  /// Call inside the caller's SQLite transaction before creating a snapshot.
  Future<void> adoptCentralStationBinding(
    DatabaseExecutor db, {
    required String stationUuid,
    required String systemType,
  }) async {
    if (!RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$')
        .hasMatch(stationUuid) ||
        !const {'diesel', 'solar', 'equivalent_hybrid'}.contains(systemType)) {
      throw StateError('ربط المحطة المركزي غير صالح');
    }
    final localUuid = await StationBackupIdentity.read(db);
    final typeRows = await db.query(
      'settings', columns: ['value'], where: 'key=?',
      whereArgs: ['system_type'], limit: 1,
    );
    final localType = typeRows.isEmpty ? 'diesel' : '${typeRows.first['value'] ?? ''}'.trim();
    final hasBusinessData = await this.hasStationBusinessData(db);
    if (hasBusinessData && (localUuid != stationUuid || localType != systemType)) {
      throw StateError('بيانات الجهاز تخص محطة أو نوع منظومة مختلفًا؛ لن يتم تغيير هويتها');
    }
    final now = DateTime.now().toUtc().toIso8601String();
    await db.insert('settings', {
      'key': StationBackupIdentity.settingKey,
      'value': stationUuid,
      'updated_at': now,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    await db.insert('settings', {
      'key': 'system_type', 'value': systemType, 'updated_at': now,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<Map<String, dynamic>> restoreDatabaseFromFile(
    String source, {
    Directory? rollbackDirectory,
    /// Supply only after authenticating the encrypted backup envelope. Plain
    /// file-picker restores must leave this null.
    String? trustedStationUuid,
    /// The authenticated central binding is authoritative on a clean device.
    /// When omitted, the current local database type remains authoritative.
    String? trustedSystemType,
    /// Test seam for deterministically exercising a failed rollback install.
    Future<void> Function()? beforeRollbackRestore,
    /// Test seam for deterministically failing installation after replacement starts.
    Future<void> Function()? beforeSourceInstall,
  }) async {
    return accounting.database.runExclusiveMaintenance(() async {
      // The exclusive gate blocks new UI/background DB acquisitions until the
      // replacement, validation, and final reopen have all completed.
      final liveDb = await accounting.database.maintenanceDb;
      final currentSettings = await liveDb.query(
        'settings',
        columns: ['value'],
        where: 'key=?',
        whereArgs: ['system_type'],
        limit: 1,
      );
      final originalSystemType = currentSettings.isEmpty
          ? 'diesel'
          : '${currentSettings.first['value']}';
      final expectedSystemType = trustedSystemType ?? originalSystemType;
      const allowedSystemTypes = {'diesel', 'solar', 'equivalent_hybrid'};
      if (!allowedSystemTypes.contains(expectedSystemType)) {
        throw StateError('نوع المنظومة الموثوق للاستعادة غير صالح');
      }
      // A clean replacement device must not mint a random UUID before the
      // authenticated account binding is applied to the restored database.
      final originalStationUuid = trustedStationUuid == null
          ? await StationBackupIdentity.ensure(liveDb)
          : await StationBackupIdentity.read(liveDb);
      if (trustedStationUuid != null) {
        final hasBusinessData = await hasStationBusinessData(liveDb);
        // An empty installation may already have generated a throwaway local
        // UUID (for example, by an earlier backup attempt). It can safely adopt
        // the server identity only while it contains no station/business data.
        if (hasBusinessData &&
            (originalStationUuid == null ||
                originalStationUuid != trustedStationUuid)) {
          throw StateError('قاعدة هذا الجهاز تحتوي بيانات محطة بهوية مختلفة أو بلا هوية موثوقة؛ أُوقفت الاستعادة لمنع استبدال بيانات محطة أخرى');
        }
        if (hasBusinessData && originalSystemType != expectedSystemType) {
          throw StateError('نوع المنظومة المحلية لا يطابق نوع المحطة المرتبطة بحساب Firebase');
        }
      }
      final restoreStationUuid = trustedStationUuid ?? originalStationUuid;
      if (restoreStationUuid == null || restoreStationUuid.isEmpty) {
        throw StateError('تعذر تحديد هوية المحطة المستهدفة للاستعادة');
      }
      if (trustedStationUuid != null) {
        // This only modifies the temporary candidate; the caller must have
        // authenticated the envelope before supplying this identity.
        await ensureBackupIdentityInDatabaseFile(source, trustedStationUuid);
      }
      final candidateCheck = await validateDatabaseFile(
        source,
        expectedSystemType: expectedSystemType,
        expectedStationUuid: restoreStationUuid,
      );
      if (candidateCheck['valid'] != true) {
        return {'restored': false, ...candidateCheck};
      }
      if (candidateCheck['system_type'] != expectedSystemType) {
        return {
          'restored': false,
          'valid': false,
          'error': 'النسخة تخص منظومة ${candidateCheck['system_type']} بينما هذه المحطة تعمل على $expectedSystemType',
        };
      }

      final dbPath = await databasePath();
      final current = File(dbPath);
      final wal = File('$dbPath-wal');
      final shm = File('$dbPath-shm');
      final dir = rollbackDirectory ?? await getApplicationDocumentsDirectory();
      final rollback = File(
        p.join(
          dir.path,
          'ساقية_قبل_الاستعادة_${DateTime.now().millisecondsSinceEpoch}.db',
        ),
      );

      var rollbackReady = false;
      var replacementStarted = false;
      // Never delete the only recovery copy when restoring the old database
      // itself could not be completed and verified.
      var preserveRollbackForManualRecovery = false;
      try {
        await dir.create(recursive: true);
        await liveDb.execute('DROP TABLE IF EXISTS backup_manifest');
        await _checkpointWalBeforeFileCopy(liveDb);
        await accounting.database.close();
        if (!await current.exists()) {
          throw StateError('قاعدة البيانات الحالية غير موجودة لإنشاء نقطة التراجع');
        }
        await current.copy(rollback.path);
        rollbackReady = await rollback.exists() && await rollback.length() > 0;
        if (!rollbackReady) throw StateError('تعذر إنشاء نسخة التراجع والتحقق منها');
        replacementStarted = true;
        await beforeSourceInstall?.call();

        final staged = File('$dbPath.restore_tmp');
        if (await staged.exists()) await staged.delete();
        await File(source).copy(staged.path);
        final stagedCheck = await validateDatabaseFile(staged.path,
          expectedSystemType: expectedSystemType, expectedStationUuid: restoreStationUuid);
        if (stagedCheck['valid'] != true) {
          throw StateError('${stagedCheck['error'] ?? 'النسخة المستعادة غير صالحة'}');
        }
        if (await wal.exists()) await wal.delete();
        if (await shm.exists()) await shm.delete();
        await staged.rename(dbPath);
        // Validate raw installed bytes before AccountingService runs migrations.
        final installedCheck = await validateDatabaseFile(dbPath,
          expectedSystemType: expectedSystemType, expectedStationUuid: restoreStationUuid);
        if (installedCheck['valid'] != true) {
          throw StateError('${installedCheck['error'] ?? 'النسخة المستعادة غير صالحة'}');
        }
        final installed = await accounting.database.maintenanceDb;
        await installed.execute('DROP TABLE IF EXISTS backup_manifest');
        await installed.rawQuery('PRAGMA wal_checkpoint(TRUNCATE)');
        await accounting.database.close();
        final reopened = await accounting.database.maintenanceDb;
        await reopened.insert('backup_records', {
          'path': source,
          'created_at': DateTime.now().toIso8601String(),
          'status': 'restored',
          'notes': 'تم استعادة قاعدة SQLite والتحقق منها؛ نوع المنظومة: $expectedSystemType',
        });
        return {
          'restored': true,
          'path': source,
          'system_type': expectedSystemType,
        };
      } catch (e) {
        var rollbackSucceeded = false;
        String? rollbackError;
        try {
          await accounting.database.close();
          if (replacementStarted) {
            final stagedRollback = File('$dbPath.rollback_tmp');
            if (await stagedRollback.exists()) await stagedRollback.delete();
            if (!rollbackReady || !await rollback.exists() || await rollback.length() == 0) {
              throw StateError('ملف التراجع غير متاح أو فارغ');
            }
            await beforeRollbackRestore?.call();
            await rollback.copy(stagedRollback.path);
            if (await wal.exists()) await wal.delete();
            if (await shm.exists()) await shm.delete();
            await stagedRollback.rename(dbPath);
          }
          final restoredCheck = await validateDatabaseFile(
            dbPath,
            expectedSystemType: originalSystemType,
            expectedStationUuid: originalStationUuid,
            allowMissingStationIdentity: originalStationUuid == null,
          );
          if (restoredCheck['valid'] != true) {
            throw StateError('فشل التحقق من قاعدة البيانات السابقة: ${restoredCheck['error']}');
          }
          final recoveredDb = await accounting.database.maintenanceDb;
          await recoveredDb.execute('DROP TABLE IF EXISTS backup_manifest');
          rollbackSucceeded = true;
        } catch (restoreError) {
          rollbackError = '$restoreError';
          try { await accounting.database.close(); } catch (_) {}
        }
        preserveRollbackForManualRecovery =
            !rollbackSucceeded &&
            rollbackReady &&
            await rollback.exists() &&
            await rollback.length() > 0;
        return {
          'restored': false,
          'rollback_succeeded': rollbackSucceeded,
          if (preserveRollbackForManualRecovery) 'rollback_path': rollback.path,
          'error': rollbackSucceeded
              ? 'فشل الاسترجاع، وتمت استعادة قاعدة البيانات السابقة والتحقق منها.'
              : preserveRollbackForManualRecovery
                  ? 'فشل الاسترجاع والتراجع التلقائي. احتُفظ بنسخة الإنقاذ؛ لا تحذفها واطلب الدعم الفني.'
                  : 'فشل الاسترجاع وتعذر تأكيد سلامة قاعدة البيانات السابقة. أوقف استخدام التطبيق واطلب الدعم الفني.',
          'technical_error': 'سبب الاسترجاع: $e؛ سبب فشل التراجع: ${rollbackError ?? 'غير متاح'}',
        };
      } finally {
        final staged = File('$dbPath.restore_tmp');
        final stagedRollback = File('$dbPath.rollback_tmp');
        try { if (await staged.exists()) await staged.delete(); } catch (_) {}
        try { if (await stagedRollback.exists()) await stagedRollback.delete(); } catch (_) {}
        if (!preserveRollbackForManualRecovery && await rollback.exists()) {
          try { await rollback.delete(); } catch (_) {}
        }
      }
    });
  }

  Future<List<Map<String, Object?>>> history() => accounting.database.query(
    'SELECT * FROM backup_records ORDER BY created_at DESC',
  );

  Future<void> _validatePortableRows(DatabaseExecutor db, Map<String, dynamic> decoded) async {
    for (final table in AccountingService.portableTables) {
      final rows = decoded[table];
      if (rows == null) continue;
      final schema = await db.rawQuery('PRAGMA table_info("$table")');
      if (schema.isEmpty) throw StateError('جدول النسخة غير موجود في قاعدة هذا الإصدار: $table');
      final columns = <String, Map<String, Object?>>{
        for (final column in schema) '${column['name']}': Map<String, Object?>.from(column),
      };
      final tableSqlRows = await db.rawQuery(
        "SELECT sql FROM sqlite_master WHERE type='table' AND name=?",
        [table],
      );
      final withoutRowId = tableSqlRows.isNotEmpty &&
          RegExp(r'\bWITHOUT\s+ROWID\b', caseSensitive: false)
              .hasMatch('${tableSqlRows.first['sql'] ?? ''}');
      final primaryKeyColumns = columns.values
          .where((column) => (column['pk'] as num?)?.toInt() != 0)
          .toList();
      // Only a single INTEGER PRIMARY KEY on a rowid table aliases rowid
      // and may be omitted/null for SQLite to generate it. TEXT/UUID and
      // composite keys must be present in every exported row.
      final hasGeneratedRowId = !withoutRowId &&
          primaryKeyColumns.length == 1 &&
          '${primaryKeyColumns.single['type'] ?? ''}'.trim().toUpperCase() == 'INTEGER';
      for (var index = 0; index < (rows as List).length; index++) {
        final raw = rows[index];
        if (raw is! Map) throw StateError('السجل رقم ${index + 1} في جدول $table ليس كائنًا صالحًا');
        final row = <String, Object?>{};
        for (final entry in raw.entries) {
          if (entry.key is! String) throw StateError('اسم عمود غير صالح في جدول $table');
          final name = entry.key as String;
          if (!columns.containsKey(name)) throw StateError('العمود "$name" غير موجود في جدول $table');
          final value = entry.value;
          if (value != null && value is! num && value is! String && value is! Uint8List) {
            throw StateError('نوع قيمة غير مدعوم في الحقل "$name" بجدول $table');
          }
          row[name] = value;
        }
        for (final entry in columns.entries) {
          final name = entry.key;
          final info = entry.value;
          final primaryKey = (info['pk'] as num?)?.toInt() != 0;
          final generatedRowId = hasGeneratedRowId && primaryKey;
          final required = (info['notnull'] as num?)?.toInt() == 1 ||
              (primaryKey && !generatedRowId);
          final hasDefault = info['dflt_value'] != null;
          if (required && !hasDefault && !row.containsKey(name)) {
            throw StateError('الحقل الإلزامي "$name" مفقود من جدول $table');
          }
          if (required && row.containsKey(name) && row[name] == null) {
            throw StateError('الحقل الإلزامي "$name" فارغ من جدول $table');
          }
          final value = row[name];
          final declaredType = '${info['type'] ?? ''}'.trim().toUpperCase();
          if (value is num && declaredType.contains('INT') &&
              value is double && value != value.truncateToDouble()) {
            throw StateError('القيمة العشرية غير متوافقة مع الحقل الصحيح "$name" في جدول $table');
          }
        }
      }
    }
  }

  Future<void> _validatePortableForeignKeyOrder(DatabaseExecutor db) async {
    const tables = AccountingService.portableTables;
    final order = <String, int>{for (var i = 0; i < tables.length; i++) tables[i]: i};
    for (final child in tables) {
      final references = await db.rawQuery('PRAGMA foreign_key_list("$child")');
      for (final reference in references) {
        final parent = '${reference['table'] ?? ''}';
        // Self-referencing tables (accounts, payments, diesel movements) are
        // ordered by their exported primary-key order and are validated by SQLite.
        if (parent != child && order.containsKey(parent) && order[parent]! >= order[child]!) {
          throw StateError('ترتيب الجداول غير آمن: $child يعتمد على $parent');
        }
      }
    }
  }
  Future<void> restorePortableJson(Uint8List bytes) async {
    final decoded = await compute(_decodePortableJsonBytes, bytes);
    await StationBackupIdentity.ensure(await accounting.database.db);
    const tables = AccountingService.portableTables;
    const optional = AccountingService.optionalPortableTables;
    // الجداول الأساسية إلزامية. الجداول المضافة لاحقًا اختيارية في الملفات القديمة،
    // لكن إن وُجد مفتاحها يجب أن يكون قائمة.
    for (final table in tables) {
      final v = decoded[table];
      if (v == null && optional.contains(table)) continue;
      if (v is! List) throw StateError('النسخة ناقصة: $table');
    }
    await accounting.database.transaction((tx) async {
      await _validatePortableIdentity(decoded, executor: tx);
      await tx.execute('PRAGMA defer_foreign_keys = ON');
      await _validatePortableRows(tx, decoded);
      await _validatePortableForeignKeyOrder(tx);
      for (final table in tables.reversed) {
        // An omitted optional table belongs to an older format: preserve it.
        if (decoded[table] == null && optional.contains(table)) continue;
        await tx.delete(table);
      }
      for (final table in tables) {
        final rows = decoded[table];
        if (rows == null) continue;
        for (final row in (rows as List)) {
          await tx.insert(table, Map<String, Object?>.from(row as Map));
        }
      }
      // ملفات JSON القديمة لم تكن تحفظ محطة قيد اليومية. في تثبيت أحادي المحطة
      // يكون الإسناد حتميًا؛ أما تعدد المحطات فيبقى غير مصنف ويمنع الإقفال الآمن.
      final stations = await tx.rawQuery('SELECT id FROM stations ORDER BY id');
      if (stations.length == 1) {
        await tx.rawUpdate('UPDATE journal_entries SET station_id=? WHERE station_id IS NULL', [stations.first['id']]);
      }
      final foreignKeyIssues = await tx.rawQuery('PRAGMA foreign_key_check');
      if (foreignKeyIssues.isNotEmpty) {
        throw StateError('استعادة JSON ستترك سجلات يتيمة؛ أُلغيت العملية لحماية العلاقات');
      }
    });
  }

  Future<void> _validatePortableIdentity(
    Map<String, dynamic> decoded, {
    DatabaseExecutor? executor,
  }) async {
    final incomingSettings = decoded['settings'];
    if (incomingSettings is! List) throw StateError('إعدادات المحطة غير موجودة في النسخة');
    String? incomingValue(String key) {
      for (final row in incomingSettings) {
        if (row is Map && row['key'] == key) return '${row['value'] ?? ''}'.trim();
      }
      return null;
    }
    final incomingType = incomingValue('system_type');
    final incomingUuid = incomingValue(StationBackupIdentity.settingKey);
    final liveDb = executor ?? await accounting.database.db;
    final liveTypeRows = await liveDb.query('settings', columns: ['value'], where: 'key=?', whereArgs: ['system_type'], limit: 1);
    final liveType = liveTypeRows.isEmpty ? null : '${liveTypeRows.single['value'] ?? ''}'.trim();
    final liveUuid = executor == null
        ? await StationBackupIdentity.ensure(liveDb)
        : await StationBackupIdentity.read(liveDb);
    if (incomingType == null || incomingType != liveType) {
      throw StateError('نوع المنظومة داخل ملف JSON لا يطابق نوع هذه المحطة');
    }
    if (incomingUuid == null || incomingUuid.isEmpty || incomingUuid != liveUuid) {
      throw StateError('هوية المحطة داخل ملف JSON غير موجودة أو لا تطابق هذه المحطة');
    }
  }

  Future<Map<String, dynamic>> validatePortableJson(Uint8List bytes) async {
    try {
      final x = await compute(_decodePortableJsonBytes, bytes);
      await _validatePortableIdentity(x);
      for (final k in AccountingService.portableTables) {
        final v = x[k];
        if (v == null && AccountingService.optionalPortableTables.contains(k)) continue;
        if (v is! List) return {'valid': false, 'error': 'النسخة ناقصة: $k'};
      }
      await accounting.database.transaction((tx) async {
        await tx.execute('PRAGMA defer_foreign_keys = ON');
        await _validatePortableRows(tx, x);
        await _validatePortableForeignKeyOrder(tx);
      });
      final missingOptional = [for (final k in AccountingService.optionalPortableTables) if (x[k] == null) k];
      return {
        'valid': true,
        'tables': x.keys.where((k) => !k.toString().startsWith('_')).length,
        'missing_optional': missingOptional,
      };
    } catch (e) {
      return {'valid': false, 'error': 'ملف النسخة غير صالح: $e'};
    }
  }
}

Map<String, dynamic> _decodePortableJsonBytes(Uint8List bytes) {
  final decoded = jsonDecode(utf8.decode(bytes));
  if (decoded is! Map) throw StateError('ملف النسخة ليس JSON صالحًا');
  return Map<String, dynamic>.from(decoded);
}
