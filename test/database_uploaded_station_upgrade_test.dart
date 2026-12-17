import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart' show Sqflite;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:saqia_station/data/local/database.dart';

/// Exercises the production migration against a copy of the exact SQLite
/// backup uploaded for this regression. The repository fixture is never
/// opened for writing; only a temporary copy is upgraded by AppDatabase.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const fixturePath =
      'نسخة_محطة محمد عبدالرزاق_2026-12-05_15-24-29.db';
  late Directory tempDirectory;
  late String livePath;
  final appDatabase = AppDatabase.instance;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    tempDirectory =
        await Directory.systemTemp.createTemp('saqia_uploaded_db_upgrade_');
    await databaseFactory.setDatabasesPath(tempDirectory.path);
    livePath = '${tempDirectory.path}/saqia_station_v2.db';
    final fixture = File(fixturePath);
    expect(
      await fixture.exists(),
      isTrue,
      reason: 'The uploaded station database fixture must be present in CI.',
    );
    await fixture.copy(livePath);
  });

  tearDownAll(() async {
    await appDatabase.close();
    await tempDirectory.delete(recursive: true);
  });

  test('uploaded station database upgrades without losing station records',
      () async {
    final before = await databaseFactory.openDatabase(
      livePath,
      options: OpenDatabaseOptions(readOnly: true, singleInstance: false),
    );
    final oldVersion = await before.getVersion();
    final beforeCounts = <String, int>{};
    for (final table in const [
      'stations',
      'beneficiaries',
      'irrigations',
      'payments',
      'partners',
      'workers',
    ]) {
      beforeCounts[table] = Sqflite.firstIntValue(
            await before.rawQuery('SELECT COUNT(*) FROM $table'),
          ) ??
          0;
    }
    await before.close();

    expect(oldVersion, 43, reason: 'Fixture should represent the reported v43 database.');

    final upgraded = await appDatabase.db;
    expect(await upgraded.getVersion(), 52);

    for (final entry in beforeCounts.entries) {
      final afterCount = Sqflite.firstIntValue(
            await upgraded.rawQuery('SELECT COUNT(*) FROM ${entry.key}'),
          ) ??
          0;
      expect(
        afterCount,
        entry.value,
        reason: 'Upgrade must preserve every existing ${entry.key} row.',
      );
    }

    final requiredColumns = <String, Set<String>>{
      'beneficiaries': {
        'custom_solar_hourly_rate',
        'custom_diesel_hourly_rate',
        'custom_irrigation_price',
        'custom_hourly_rate',
        'partner_hourly_rate',
      },
      'partners': {'jerba_number', 'entitlement_start_date', 'partner_hourly_rate'},
      'workers': {'jerba_number', 'entitlement_start_date', 'partner_hourly_rate'},
      'irrigations': {
        'beneficiary_price_mode_snapshot',
        'beneficiary_price_value_snapshot',
        'partner_calculation_amount_snapshot',
        'partner_hourly_rate_snapshot',
        'custom_price_profit_margin_snapshot',
        'is_quick',
        'agreed_hourly_rate_snapshot',
      },
    };
    for (final entry in requiredColumns.entries) {
      final columns = (await upgraded.rawQuery(
        'PRAGMA table_info(${entry.key})',
      )).map((row) => '${row['name']}').toSet();
      expect(
        columns,
        containsAll(entry.value),
        reason: 'Missing migrated columns in ${entry.key}.',
      );
    }

    final categoryColumns = (await upgraded.rawQuery(
      'PRAGMA table_info(expense_categories)',
    )).map((row) => '${row['name']}').toSet();
    expect(
      categoryColumns,
      containsAll({
        'station_id',
        'name',
        'input_type',
        'hourly_rate',
        'daily_rule',
        'expense_account_code',
        'active',
      }),
    );
    final expenseColumns = (await upgraded.rawQuery(
      'PRAGMA table_info(expenses)',
    )).map((row) => '${row['name']}').toSet();
    expect(
      expenseColumns,
      containsAll({
        'category_id',
        'category_name_snapshot',
        'calculation_type_snapshot',
        'unit_rate_snapshot',
        'quantity_hours_snapshot',
        'quantity_minutes_snapshot',
        'accrual_date',
        'accrual_rule_snapshot',
        'accrual_irrigation_id',
      }),
    );
    final accrualIndexes = await upgraded.rawQuery(
      "PRAGMA index_list('expenses')",
    );
    expect(
      accrualIndexes.any((row) =>
          row['name'] == 'idx_expense_daily_accrual_unique' &&
          (row['unique'] as num).toInt() == 1),
      isTrue,
      reason: 'Daily accruals must be unique for an active station/category/day.',
    );

    final integrity = await upgraded.rawQuery('PRAGMA integrity_check');
    expect(integrity.single.values.single, 'ok');
    expect(await upgraded.rawQuery('PRAGMA foreign_key_check'), isEmpty);
  });
}
