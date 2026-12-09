import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:saqia_station/data/local/database.dart';
import 'package:saqia_station/domain/accounting/accounting_service.dart';
import 'package:saqia_station/services/backup_service.dart';
import 'package:saqia_station/services/station_backup_identity.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final database = AppDatabase.instance;
  late Directory root;
  late Directory rollback;
  late File snapshot;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    root = await Directory.systemTemp.createTemp('saqia_restore_race_');
    rollback = await Directory('${root.path}/rollback').create();
    await Directory('${root.path}/live').create();
    await databaseFactory.setDatabasesPath('${root.path}/live');
    await database.db;
    // The snapshot used by restore tests must carry the same stable station
    // identity that production backups require.
    await StationBackupIdentity.ensure(await database.db);
    await database.transaction((tx) async {
      await tx.execute('CREATE TABLE restore_concurrency_probe (id INTEGER PRIMARY KEY AUTOINCREMENT, value TEXT NOT NULL)');
      await tx.insert('restore_concurrency_probe', {'value': 'snapshot'});
    }, captureSync: false);
    final service = BackupService(AccountingService(database));
    final path = await service.databasePath();
    await database.query('PRAGMA wal_checkpoint(TRUNCATE)');
    await database.close();
    snapshot = await File(path).copy('${root.path}/restore-source.db');
    await database.db;
  });

  tearDownAll(() async {
    await database.close();
    await root.delete(recursive: true);
  });

  test('database backup manifest version must match SQLite user_version', () async {
    final candidateFile = File('${root.path}/manifest-version-mismatch.db');
    await snapshot.copy(candidateFile.path);
    final candidate = await databaseFactory.openDatabase(candidateFile.path);
    late String stationUuid;
    late String systemType;
    try {
      final identity = await candidate.query(
        'settings',
        columns: ['value'],
        where: 'key=?',
        whereArgs: [StationBackupIdentity.settingKey],
        limit: 1,
      );
      stationUuid = '${identity.single['value']}';
      final typeRows = await candidate.query(
        'settings',
        columns: ['value'],
        where: 'key=?',
        whereArgs: ['system_type'],
        limit: 1,
      );
      systemType = '${typeRows.single['value']}';
      final actualVersion = await candidate.getVersion();
      await candidate.execute(
        'CREATE TABLE backup_manifest (backup_id TEXT PRIMARY KEY, station_uuid TEXT NOT NULL, system_type TEXT NOT NULL, created_at_utc TEXT NOT NULL, database_user_version INTEGER NOT NULL, manifest_version INTEGER NOT NULL)',
      );
      await candidate.insert('backup_manifest', {
        'backup_id': 'manifest-version-test',
        'station_uuid': stationUuid,
        'system_type': systemType,
        'created_at_utc': DateTime.now().toUtc().toIso8601String(),
        'database_user_version': actualVersion + 1,
        'manifest_version': 1,
      });
    } finally {
      await candidate.close();
    }

    final service = BackupService(AccountingService(database));
    final result = await service.validateDatabaseFile(
      candidateFile.path,
      expectedSystemType: systemType,
      expectedStationUuid: stationUuid,
    );
    expect(result['valid'], isFalse);
    expect(result['error'], contains('بيانات هوية النسخة'));
  });

  test('local restore adopts another backup station UUID without matching the current device', () async {
    final otherStationCopy = File('${root.path}/other-station.db');
    await snapshot.copy(otherStationCopy.path);
    final otherDb = await databaseFactory.openDatabase(otherStationCopy.path);
    try {
      await otherDb.update(
        'settings',
        {'value': 'different-station-uuid'},
        where: 'key=?',
        whereArgs: [StationBackupIdentity.settingKey],
      );
    } finally {
      await otherDb.close();
    }

    final service = BackupService(AccountingService(database));
    final result = await service.restoreDatabaseFromFile(
      otherStationCopy.path,
      rollbackDirectory: rollback,
    );
    expect(result['restored'], isTrue, reason: '${result['error']}');
    expect(
      await StationBackupIdentity.read(await database.db),
      'different-station-uuid',
    );
    expect(await File(await service.databasePath()).exists(), isTrue);
  });

  test('local restore accepts a backup without a station UUID', () async {
    final legacyCopy = File('${root.path}/legacy-without-station-uuid.db');
    await snapshot.copy(legacyCopy.path);
    final legacyDb = await databaseFactory.openDatabase(legacyCopy.path);
    try {
      await legacyDb.delete(
        'settings',
        where: 'key=?',
        whereArgs: [StationBackupIdentity.settingKey],
      );
    } finally {
      await legacyDb.close();
    }

    final service = BackupService(AccountingService(database));
    final result = await service.restoreDatabaseFromFile(
      legacyCopy.path,
      rollbackDirectory: rollback,
    );
    expect(result['restored'], isTrue, reason: '${result['error']}');
    expect(await StationBackupIdentity.read(await database.db), isNull);
  });

  test('restore reports rollback only after the original database is verified and reopened', () async {
    await database.transaction((tx) async {
      await tx.insert('restore_concurrency_probe', {
        'value': 'must-survive-restore-setup-failure',
      });
    }, captureSync: false);
    final rollbackPathAsFile = File('${root.path}/not-a-directory');
    await rollbackPathAsFile.writeAsString('block directory creation');
    final service = BackupService(AccountingService(database));
    final result = await service.restoreDatabaseFromFile(
      snapshot.path,
      rollbackDirectory: Directory(rollbackPathAsFile.path),
    );
    expect(result['restored'], isFalse);
    expect(result['rollback_succeeded'], isTrue);
    expect(result['error'], contains('تمت استعادة قاعدة البيانات السابقة'));
    final integrity = await database.query('PRAGMA integrity_check');
    expect(integrity.single.values.single, 'ok');
    expect(
      await database.query(
        "SELECT * FROM restore_concurrency_probe WHERE value='must-survive-restore-setup-failure'",
      ),
      hasLength(1),
    );
  });

  test('restore gates concurrent reads and writes without database_closed', () async {
    final service = BackupService(AccountingService(database));
    final errors = <Object>[];
    var readCount = 0;
    var writeCount = 0;
    Future<void> reader(int id) async {
      try {
        for (var i = 0; i < 35; i++) {
          await database.query('SELECT COUNT(*) AS n FROM restore_concurrency_probe');
          readCount++;
          await Future<void>.delayed(Duration(microseconds: (id % 4) * 150));
        }
      } catch (error) { errors.add(error); }
    }
    Future<void> writer(int id) async {
      try {
        for (var i = 0; i < 20; i++) {
          await database.transaction((tx) => tx.insert('restore_concurrency_probe',
            {'value': 'concurrent-$id-$i'}), captureSync: false);
          writeCount++;
          await Future<void>.delayed(Duration(microseconds: (id % 3) * 200));
        }
      } catch (error) { errors.add(error); }
    }
    final activity = <Future<void>>[
      for (var i = 0; i < 5; i++) reader(i),
      for (var i = 0; i < 5; i++) writer(i),
    ];
    final restoring = service.restoreDatabaseFromFile(snapshot.path, rollbackDirectory: rollback);
    await Future.wait([...activity, restoring.then((_) {})]);
    final result = await restoring;
    expect(result['restored'], isTrue, reason: '${result['error']}');
    expect(errors, isEmpty, reason: 'Concurrent SQLite operations must not fail: $errors');
    expect(readCount, 175);
    expect(writeCount, 100);
    await database.transaction((tx) async {
      for (var i = 0; i < 10; i++) {
        await tx.insert('restore_concurrency_probe', {'value': 'after-restore-$i'});
      }
    }, captureSync: false);
    final rows = await database.query("SELECT COUNT(*) AS n FROM restore_concurrency_probe WHERE value LIKE 'after-restore-%'");
    expect((rows.single['n'] as num).toInt(), 10);
    expect((await database.query('PRAGMA integrity_check')).single.values.single, 'ok');
    expect(await database.query('PRAGMA foreign_key_check'), isEmpty);
    expect(await File(await service.databasePath()).exists(), isTrue);
  });
  test('trusted encrypted station identity can be adopted on a replacement device', () async {
    final replacementSource = File('${root.path}/replacement-device.db');
    await snapshot.copy(replacementSource.path);
    final candidate = await databaseFactory.openDatabase(replacementSource.path);
    try {
      await candidate.delete(
        'settings',
        where: 'key=?',
        whereArgs: [StationBackupIdentity.settingKey],
      );
    } finally {
      await candidate.close();
    }

    // Simulate a genuinely clean second device: no UUID and no station
    // business records. The restore must not mint a competing local UUID.
    await database.db.then((db) async {
      await db.delete(
        'settings',
        where: 'key=?',
        whereArgs: [StationBackupIdentity.settingKey],
      );
      // Simulate a previous local setup/backup attempt that minted a throwaway
      // UUID while the device still has no station business records.
      await db.insert('settings', {
        'key': StationBackupIdentity.settingKey,
        'value': 'temporary-empty-device-uuid',
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      });
    });

    const authenticatedUuid = 'authenticated-station-from-envelope';
    final service = BackupService(AccountingService(database));
    final result = await service.restoreDatabaseFromFile(
      replacementSource.path,
      rollbackDirectory: rollback,
      trustedStationUuid: authenticatedUuid,
    );
    expect(result['restored'], isTrue, reason: '${result['error']}');
    final restoredUuid = await StationBackupIdentity.read(await database.db);
    expect(restoredUuid, authenticatedUuid);
  });

  test('restore preserves recovery file when rollback installation itself fails', () async {
    final service = BackupService(AccountingService(database));
    final livePath = await service.databasePath();
    await database.transaction((tx) async {
      await tx.insert('restore_concurrency_probe', {
        'value': 'must-survive-failed-rollback',
      });
    }, captureSync: false);

    // A preceding replacement-device test intentionally adopts a new
    // authenticated station UUID. Keep this candidate valid for the current
    // live station so the test reaches the replacement/rollback phase.
    final currentStationUuid =
        await StationBackupIdentity.ensure(await database.db);
    final sourceForFailure = File('${root.path}/source-install-failure.db');
    await snapshot.copy(sourceForFailure.path);
    final sourceDb = await databaseFactory.openDatabase(sourceForFailure.path);
    try {
      await sourceDb.update(
        'settings',
        {'value': currentStationUuid},
        where: 'key=?',
        whereArgs: [StationBackupIdentity.settingKey],
      );
    } finally {
      await sourceDb.close();
    }

    final result = await service.restoreDatabaseFromFile(
      sourceForFailure.path,
      rollbackDirectory: rollback,
      beforeSourceInstall: () async {
        throw StateError('simulated source installation failure');
      },
      beforeRollbackRestore: () async {
        throw StateError('simulated rollback installation failure');
      },
    );

    expect(result['restored'], isFalse);
    expect(result['rollback_succeeded'], isFalse);
    expect(result['error'], contains('فشل الاسترجاع والتراجع التلقائي'));
    expect(result['error'], contains('احتُفظ بنسخة الإنقاذ'));
    expect(result['technical_error'], contains('simulated source installation failure'));
    final recoveryPath = result['rollback_path'] as String;
    final recoveryFile = File(recoveryPath);
    expect(await recoveryFile.exists(), isTrue);
    expect(await recoveryFile.length(), greaterThan(0));

    final recoveryDb = await databaseFactory.openDatabase(recoveryPath);
    try {
      expect(
        (await recoveryDb.rawQuery('PRAGMA integrity_check')).single.values.single,
        'ok',
      );
      expect(
        await recoveryDb.rawQuery(
          "SELECT * FROM restore_concurrency_probe WHERE value='must-survive-failed-rollback'",
        ),
        hasLength(1),
      );
    } finally {
      await recoveryDb.close();
    }

    // Complete the recovery in the test so subsequent tests retain a usable DB.
    await recoveryFile.copy(livePath);
    await database.db;
    expect(
      (await database.query('PRAGMA integrity_check')).single.values.single,
      'ok',
    );
  });

  test('restore rolls back when installing source fails after replacement begins', () async {
    final service = BackupService(AccountingService(database));
    final livePath = await service.databasePath();
    // The live DB is a valid candidate during preflight, but copying a file
    // onto itself fails after checkpoint/close and rollback snapshot creation.
    final result = await service.restoreDatabaseFromFile(
      livePath,
      rollbackDirectory: rollback,
    );
    expect(result['restored'], isFalse);
    expect(result['rollback_succeeded'], isTrue);
    expect(result['error'], contains('تمت استعادة قاعدة البيانات السابقة'));
    expect((await database.query('PRAGMA integrity_check')).single.values.single, 'ok');
    expect(
      await database.query('SELECT COUNT(*) AS n FROM restore_concurrency_probe'),
      isNotEmpty,
    );
  });

  test('central restore refuses a populated database without a trusted local UUID', () async {
    final db = await database.db;
    final originalUuid = await StationBackupIdentity.read(db);
    expect(originalUuid, isNotNull);

    await db.delete(
      'settings',
      where: 'key=?',
      whereArgs: [StationBackupIdentity.settingKey],
    );
    final now = DateTime.now().toIso8601String();
    final beneficiaryId = await db.insert('beneficiaries', {
      'station_id': 1,
      'name': 'بيانات محلية يجب حمايتها',
      'created_at': now,
      'updated_at': now,
    });

    final service = BackupService(AccountingService(database));
    try {
      await expectLater(
        service.restoreDatabaseFromFile(
          snapshot.path,
          rollbackDirectory: rollback,
          trustedStationUuid: 'trusted-server-station',
          trustedSystemType: 'diesel',
        ),
        throwsA(isA<StateError>().having(
          (error) => error.message,
          'message',
          contains('تحتوي بيانات محطة'),
        )),
      );
      expect(
        await db.query('beneficiaries', where: 'id=?', whereArgs: [beneficiaryId]),
        hasLength(1),
      );
    } finally {
      await db.delete('beneficiaries', where: 'id=?', whereArgs: [beneficiaryId]);
      await db.insert('settings', {
        'key': StationBackupIdentity.settingKey,
        'value': originalUuid!,
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      });
    }
  });

  test('portable JSON restore validates the real foreign-key order', () async {
    final service = BackupService(AccountingService(database));
    final json = await AccountingService(database).exportStateJson();
    await service.restorePortableJson(Uint8List.fromList(utf8.encode(json)));
    expect((await database.query('PRAGMA integrity_check')).single.values.single, 'ok');
    expect(await database.query('PRAGMA foreign_key_check'), isEmpty);
  });

  test('portable JSON validates text primary keys and integer values before deleting live data', () async {
    final service = BackupService(AccountingService(database));
    final exported = jsonDecode(await AccountingService(database).exportStateJson()) as Map<String, dynamic>;
    final settings = exported['settings'] as List;
    final invalidSettings = Map<String, dynamic>.from(settings.first as Map)..remove('key');
    settings[0] = invalidSettings;
    final before = await database.query('SELECT COUNT(*) AS n FROM stations');
    await expectLater(
      service.restorePortableJson(Uint8List.fromList(utf8.encode(jsonEncode(exported)))),
      throwsA(isA<StateError>().having(
        (error) => error.message,
        'message',
        contains('الحقل الإلزامي "key" مفقود'),
      )),
    );

    final fractional = jsonDecode(await AccountingService(database).exportStateJson()) as Map<String, dynamic>;
    final stations = fractional['stations'] as List;
    final firstStation = Map<String, dynamic>.from(stations.first as Map);
    firstStation['id'] = 1.5;
    stations[0] = firstStation;
    await expectLater(
      service.restorePortableJson(Uint8List.fromList(utf8.encode(jsonEncode(fractional)))),
      throwsA(isA<StateError>().having(
        (error) => error.message,
        'message',
        contains('القيمة العشرية غير متوافقة'),
      )),
    );
    expect(
      (await database.query('SELECT COUNT(*) AS n FROM stations')).single['n'],
      before.single['n'],
    );
  });

  test('portable JSON rejects unknown columns before deleting live data', () async {
    final service = BackupService(AccountingService(database));
    final exported = jsonDecode(await AccountingService(database).exportStateJson()) as Map<String, dynamic>;
    final stations = exported['stations'] as List;
    final first = Map<String, dynamic>.from(stations.first as Map);
    first['column_from_future_version'] = 'unsupported';
    stations[0] = first;
    final before = await database.query('SELECT COUNT(*) AS n FROM stations');
    await expectLater(
      service.restorePortableJson(Uint8List.fromList(utf8.encode(jsonEncode(exported)))),
      throwsA(isA<StateError>().having((error) => error.message, 'message', contains('column_from_future_version'))),
    );
    final invalidValue = jsonDecode(await AccountingService(database).exportStateJson()) as Map<String, dynamic>;
    final invalidStations = invalidValue['stations'] as List;
    final invalidFirst = Map<String, dynamic>.from(invalidStations.first as Map);
    invalidFirst['name'] = {'unexpected': 'object'};
    invalidStations[0] = invalidFirst;
    await expectLater(
      service.restorePortableJson(Uint8List.fromList(utf8.encode(jsonEncode(invalidValue)))),
      throwsA(isA<StateError>().having((error) => error.message, 'message', contains('نوع قيمة غير مدعوم'))),
    );
    final after = await database.query('SELECT COUNT(*) AS n FROM stations');
    expect(after.single['n'], before.single['n']);
  });

}