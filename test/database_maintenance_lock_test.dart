import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:saqia_station/data/local/database.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final appDatabase = AppDatabase.instance;
  late Directory tempDirectory;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    tempDirectory =
        await Directory.systemTemp.createTemp('saqia_database_maintenance_');
    await databaseFactory.setDatabasesPath(tempDirectory.path);
  });

  tearDownAll(() async {
    await appDatabase.close();
    await tempDirectory.delete(recursive: true);
  });

  test('normal database opens wait until exclusive restore finishes', () async {
    final original = await appDatabase.db;
    expect(original.isOpen, isTrue);

    final enteredMaintenance = Completer<void>();
    final releaseMaintenance = Completer<void>();

    final maintenance = appDatabase.runExclusiveMaintenance(() async {
      // Model the file replacement lifecycle: close the old handle and reopen
      // the installed database while normal callers are held at the gate.
      await appDatabase.close();
      final installed = await appDatabase.maintenanceDb;
      expect(installed.isOpen, isTrue);
      await installed.rawQuery('SELECT 1');

      enteredMaintenance.complete();
      await releaseMaintenance.future;
    });

    await enteredMaintenance.future;

    var normalOpenCompleted = false;
    final normalOpen = appDatabase.db.then((database) {
      normalOpenCompleted = true;
      return database;
    });

    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(
      normalOpenCompleted,
      isFalse,
      reason: 'A screen/background task must not acquire SQLite during file replacement.',
    );

    releaseMaintenance.complete();
    final reopened = await normalOpen;
    await maintenance;

    expect(reopened.isOpen, isTrue);
    expect(await reopened.rawQuery('SELECT 1'), isNotEmpty);
  });

  test('concurrent database access shares one handle and reopens after close',
      () async {
    final handles = await Future.wait(
      List.generate(12, (_) => appDatabase.db),
    );
    final first = handles.first;
    expect(first.isOpen, isTrue);
    for (final handle in handles) {
      expect(identical(handle, first), isTrue);
    }

    // Multiple lifecycle callers may request shutdown at the same time.
    await Future.wait([
      appDatabase.close(),
      appDatabase.close(),
      appDatabase.close(),
    ]);
    expect(first.isOpen, isFalse);

    final reopened = await appDatabase.db;
    expect(reopened.isOpen, isTrue);
    expect(identical(reopened, first), isFalse);
    expect(await reopened.rawQuery('SELECT 1'), isNotEmpty);
  });

}
