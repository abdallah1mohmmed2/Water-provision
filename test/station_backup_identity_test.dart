import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:saqia_station/services/station_backup_identity.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory directory;
  late Database database;

  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    directory = await Directory.systemTemp.createTemp('station_identity_');
    database = await openDatabase(
      '${directory.path}/identity.db',
      version: 1,
      onCreate: (db, version) async {
        await db.execute(
          'CREATE TABLE settings (key TEXT PRIMARY KEY, value TEXT NOT NULL, updated_at TEXT NOT NULL)',
        );
      },
    );
  });

  tearDown(() async {
    await database.close();
    await directory.delete(recursive: true);
  });

  test('read does not create an identity on a clean replacement device', () async {
    expect(await StationBackupIdentity.read(database), isNull);
    expect(
      await database.query(
        'settings',
        where: 'key=?',
        whereArgs: [StationBackupIdentity.settingKey],
      ),
      isEmpty,
    );
  });

  test('ensure creates once and read returns the same identity', () async {
    final created = await StationBackupIdentity.ensure(database);
    expect(created, isNotEmpty);
    expect(await StationBackupIdentity.read(database), created);
    expect(await StationBackupIdentity.ensure(database), created);
  });
}
