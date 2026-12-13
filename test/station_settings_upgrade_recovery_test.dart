import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:saqia_station/data/local/database.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Database database;

  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    database = await databaseFactory.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(),
    );
    await database.execute(
      "CREATE TABLE stations (id INTEGER PRIMARY KEY, name TEXT NOT NULL)",
    );
    await database.insert('stations', {'id': 1, 'name': 'محطة الاختبار'});
    await database.execute(
      'CREATE TABLE settings (key TEXT PRIMARY KEY, value TEXT NOT NULL, updated_at TEXT NOT NULL)',
    );
    await database.insert('settings', {
      'key': 'station_name',
      'value': 'اسم محفوظ',
      'updated_at': '2026-12-01T10:00:00',
    });
  });

  tearDown(() async {
    await database.close();
  });

  test('repairs missing station_settings before v40 migration writes', () async {
    // This reproduces the relevant v35 backup shape: legacy settings exist,
    // station_settings is absent, and the next migration writes to that table.
    await AppDatabase.repairStationSettingsSchemaForTest(database);

    final copied = await database.query(
      'station_settings',
      where: 'station_id=? AND key=?',
      whereArgs: [1, 'station_name'],
    );
    expect(copied, hasLength(1));
    expect(copied.single['value'], 'اسم محفوظ');

    // The operation that previously failed in _upgrade(oldV: 35, newV: 42).
    await database.insert('station_settings', {
      'station_id': 1,
      'key': 'solar_operating_sunrise',
      'value': '05:00',
      'updated_at': '2026-12-01T10:01:00',
    });

    final index = await database.rawQuery(
      "SELECT name FROM sqlite_master WHERE type='index' AND name='idx_station_settings_station'",
    );
    expect(index, hasLength(1));
  });

  test('repair is idempotent and preserves station-specific values', () async {
    await AppDatabase.repairStationSettingsSchemaForTest(database);
    await database.insert('station_settings', {
      'station_id': 1,
      'key': 'station_name',
      'value': 'قيمة المحطة الحالية',
      'updated_at': '2026-12-01T10:02:00',
    }, conflictAlgorithm: ConflictAlgorithm.replace);

    await AppDatabase.repairStationSettingsSchemaForTest(database);

    final rows = await database.query(
      'station_settings',
      where: 'station_id=? AND key=?',
      whereArgs: [1, 'station_name'],
    );
    expect(rows.single['value'], 'قيمة المحطة الحالية');

    final legacy = await database.query(
      'settings',
      where: 'key=?',
      whereArgs: ['station_name'],
    );
    expect(legacy.single['value'], 'اسم محفوظ');
  });
}
