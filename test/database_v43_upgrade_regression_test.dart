import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:saqia_station/data/local/database.dart';

/// Builds a privacy-safe v43 fixture from the current schema by removing the
/// columns introduced by the v44+ compatibility migrations, then verifies
/// the real AppDatabase open/upgrade path. No production station data is used.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase database;
  late Directory directory;
  late String databasePath;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    directory = await Directory.systemTemp.createTemp('saqia_v43_upgrade_');
    await databaseFactory.setDatabasesPath(directory.path);
    databasePath = '${directory.path}/saqia_station_v2.db';
    database = AppDatabase.instance;
  });

  tearDownAll(() async {
    await database.close();
    await directory.delete(recursive: true);
  });

  Future<void> removeColumn(Database db, String table, String column) async {
    final columns = await db.rawQuery('PRAGMA table_info($table)');
    if (columns.any((row) => row['name'] == column)) {
      await db.execute('ALTER TABLE $table DROP COLUMN $column');
    }
  }

  test('upgrades a genuine pre-v44 schema at user_version 43 and preserves data',
      () async {
    final current = await database.db;
    final now = DateTime.utc(2026, 12, 5).toIso8601String();
    final stationRows = await current.query(
      'stations',
      columns: ['id'],
      orderBy: 'id',
      limit: 1,
    );
    final stationId = (stationRows.single['id'] as num).toInt();
    final beneficiaryId = await database.insert('beneficiaries', {
      'station_id': stationId,
      'name': 'مستفيد اختبار ترقية 43',
      'status': 'active',
      'created_at': now,
      'updated_at': now,
    });

    await current.execute('PRAGMA wal_checkpoint(TRUNCATE)');
    await database.close();

    // Recreate the schema boundary that a v43 installation had before the
    // v44+ additions. These are the exact columns added by the current
    // _ensureSyncSchema / _ensureBeneficiarySourcePriceSchema repair path.
    final legacy = await databaseFactory.openDatabase(databasePath);
    for (final item in const [
      ['beneficiaries', 'custom_solar_hourly_rate'],
      ['beneficiaries', 'custom_diesel_hourly_rate'],
      ['beneficiaries', 'custom_irrigation_price'],
      ['beneficiaries', 'custom_hourly_rate'],
      ['partners', 'jerba_number'],
      ['workers', 'jerba_number'],
      ['irrigations', 'beneficiary_price_mode_snapshot'],
      ['irrigations', 'beneficiary_price_value_snapshot'],
      ['irrigations', 'partner_calculation_amount_snapshot'],
      ['irrigations', 'custom_price_profit_margin_snapshot'],
    ]) {
      await removeColumn(legacy, item[0], item[1]);
    }
    await legacy.setVersion(43);
    await legacy.close();

    // Prove the fixture is actually missing the columns before asking the
    // production opener to upgrade it.
    final beforeUpgrade = await databaseFactory.openDatabase(databasePath);
    final oldBeneficiaryColumns = (await beforeUpgrade.rawQuery(
      'PRAGMA table_info(beneficiaries)',
    )).map((row) => row['name']).toSet();
    expect(oldBeneficiaryColumns, isNot(contains('custom_solar_hourly_rate')));
    expect(oldBeneficiaryColumns, isNot(contains('custom_irrigation_price')));
    await beforeUpgrade.close();

    final upgraded = await database.db;
    expect(await upgraded.getVersion(), 46);

    final beneficiary = await upgraded.query(
      'beneficiaries',
      where: 'id=?',
      whereArgs: [beneficiaryId],
    );
    expect(beneficiary, hasLength(1));
    expect(beneficiary.single['name'], 'مستفيد اختبار ترقية 43');

    final beneficiaryColumns = (await upgraded.rawQuery(
      'PRAGMA table_info(beneficiaries)',
    )).map((row) => row['name']).toSet();
    expect(beneficiaryColumns, containsAll({
      'custom_solar_hourly_rate',
      'custom_diesel_hourly_rate',
      'custom_irrigation_price',
      'custom_hourly_rate',
    }));

    final partnerColumns = (await upgraded.rawQuery(
      'PRAGMA table_info(partners)',
    )).map((row) => row['name']).toSet();
    expect(partnerColumns, contains('jerba_number'));

    final workerColumns = (await upgraded.rawQuery(
      'PRAGMA table_info(workers)',
    )).map((row) => row['name']).toSet();
    expect(workerColumns, contains('jerba_number'));

    final irrigationColumns = (await upgraded.rawQuery(
      'PRAGMA table_info(irrigations)',
    )).map((row) => row['name']).toSet();
    expect(irrigationColumns, containsAll({
      'partner_calculation_amount_snapshot',
      'custom_price_profit_margin_snapshot',
      'beneficiary_price_mode_snapshot',
      'beneficiary_price_value_snapshot',
    }));

    expect(
      (await upgraded.rawQuery('PRAGMA integrity_check')).single.values.single,
      'ok',
    );
    expect(await upgraded.rawQuery('PRAGMA foreign_key_check'), isEmpty);
  });

  test('concurrent open requests share one live connection after close',
      () async {
    await database.close();

    final handles = await Future.wait(
      List.generate(8, (_) => database.db),
    );
    expect(handles.every((handle) => identical(handle, handles.first)), isTrue);
    expect(handles.first.isOpen, isTrue);

    final closeFuture = database.close();
    final reopenFuture = database.db;
    await Future.wait<Object?>([
      closeFuture.then<Object?>((_) => null),
      reopenFuture.then<Object?>((handle) => handle),
    ]);
    final reopened = await database.db;
    expect(reopened.isOpen, isTrue);
    expect((await reopened.rawQuery('PRAGMA integrity_check')).single.values.single,
        'ok');
  });
}
