import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:saqia_station/data/local/database.dart';

/// Regression coverage for reopening a station database whose SQLite
/// user_version is 43. The fixture is generated locally by this test; no
/// production station database or personal data is committed to the repo.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase database;
  late Directory directory;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    directory = await Directory.systemTemp.createTemp('saqia_v43_upgrade_');
    await databaseFactory.setDatabasesPath(directory.path);
    database = AppDatabase.instance;
  });

  tearDownAll(() async {
    await database.close();
    await directory.delete(recursive: true);
  });

  test('reopens version 43 database at current schema without losing station data',
      () async {
    final opened = await database.db;
    final now = DateTime.utc(2026, 12, 5).toIso8601String();

    final stationId = (await database.query('SELECT id FROM stations ORDER BY id LIMIT 1'))
        .single['id'] as int;
    final beneficiaryId = await database.insert('beneficiaries', {
      'station_id': stationId,
      'name': 'مستفيد اختبار ترقية 43',
      'status': 'active',
      'created_at': now,
      'updated_at': now,
    });

    await opened.execute('PRAGMA wal_checkpoint(TRUNCATE)');
    await opened.execute('PRAGMA user_version=43');
    await database.close();

    final upgraded = await database.db;
    final version = await upgraded.rawQuery('PRAGMA user_version');
    expect((version.single.values.single as num).toInt(), 46);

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
      'jerba_number',
      'diesel_liters_per_hour',
    }));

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
}
