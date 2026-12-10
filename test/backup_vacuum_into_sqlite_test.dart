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

  test('SQLite Online Backup API creates a valid restorable snapshot with quoted path', () async {
    final root = await Directory.systemTemp.createTemp("saqia_backup_'quoted_");
    final sourcePath = '${root.path}/live.db';
    final snapshotPath = '${root.path}/snapshot_station\'s_محطة.db';
    Database? source;

    try {
      source = await openDatabase(
        sourcePath,
        version: 1,
        onCreate: (db, version) async {
          await db.execute('CREATE TABLE records (id INTEGER PRIMARY KEY, value TEXT NOT NULL)');
        },
      );
      await source.execute('PRAGMA journal_mode=WAL');
      await source.insert('records', {'value': 'before-backup'});

      await createConsistentSnapshot(source, snapshotPath);

      final snapshot = await openDatabase(snapshotPath, readOnly: true);
      try {
        expect(await snapshot.query('records'), hasLength(1));
        expect((await snapshot.query('records')).single['value'], 'before-backup');
        final integrity = await snapshot.rawQuery('PRAGMA integrity_check');
        expect(integrity.single.values.single, 'ok');
      } finally {
        await snapshot.close();
      }

      await source.update('records', {'value': 'after-backup'});
      await source.close();
      source = null;

      // Simulate local restore by installing the verified snapshot over live DB.
      await File(snapshotPath).copy(sourcePath);
      final restored = await openDatabase(sourcePath, readOnly: true);
      try {
        final rows = await restored.query('records');
        expect(rows.single['value'], 'before-backup');
        final integrity = await restored.rawQuery('PRAGMA integrity_check');
        expect(integrity.single.values.single, 'ok');
      } finally {
        await restored.close();
      }
    } finally {
      await source?.close();
      await root.delete(recursive: true);
    }
  });
}
