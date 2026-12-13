import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:saqia_station/services/backup_service.dart';
import 'package:sqflite/sqflite.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  test('SQLite3 Online Backup API preserves all tables and committed WAL data', () async {
    final root = await Directory.systemTemp.createTemp('saqia_android_backup_');
    final sourcePath = '${root.path}/live.db';
    final snapshotPath = '${root.path}/snapshot.db';
    Database? source;

    try {
      source = await openDatabase(
        sourcePath,
        version: 1,
        onCreate: (db, version) async {
          await db.execute('CREATE TABLE stations (id INTEGER PRIMARY KEY, name TEXT NOT NULL)');
          await db.execute('CREATE TABLE settings (key TEXT PRIMARY KEY, value TEXT)');
          await db.execute('CREATE TABLE journal_entries (id INTEGER PRIMARY KEY, note TEXT)');
        },
      );
      await source.execute('PRAGMA journal_mode=WAL');
      await source.insert('stations', {'name': 'محطة اختبار'});
      await source.insert('settings', {'key': 'system_type', 'value': 'diesel'});
      await source.insert('journal_entries', {'note': 'بيانات محفوظة في WAL'});

      await createSqlite3ConsistentSnapshot(source, snapshotPath);

      final snapshot = await openDatabase(snapshotPath, readOnly: true);
      try {
        for (final table in ['stations', 'settings', 'journal_entries']) {
          expect(await snapshot.rawQuery(
            "SELECT name FROM sqlite_master WHERE type='table' AND name=?",
            [table],
          ), isNotEmpty, reason: 'Snapshot must contain $table');
        }
        expect((await snapshot.query('stations')).single['name'], 'محطة اختبار');
        expect((await snapshot.query('settings')).single['value'], 'diesel');
        expect((await snapshot.query('journal_entries')).single['note'], 'بيانات محفوظة في WAL');
        expect((await snapshot.rawQuery('PRAGMA integrity_check')).single.values.single, 'ok');
      } finally {
        await snapshot.close();
      }
    } finally {
      await source?.close();
      await root.delete(recursive: true);
    }
  });
}
