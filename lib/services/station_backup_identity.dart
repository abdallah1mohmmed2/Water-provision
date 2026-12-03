import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

/// A stable identity for this station's local database.
///
/// This is a local identity anchor, not yet a server-authenticated ownership
/// claim. It is stored in SQLite so ordinary app restarts keep the same value
/// and a database snapshot carries the same station identity.
class StationBackupIdentity {
  StationBackupIdentity._();

  static const settingKey = 'backup_station_uuid';

  static Future<String> ensure(DatabaseExecutor db) async {
    final rows = await db.query(
      'settings',
      columns: ['value'],
      where: 'key=?',
      whereArgs: [settingKey],
      limit: 1,
    );
    if (rows.isNotEmpty) {
      final value = '${rows.single['value']}'.trim();
      if (value.isEmpty) {
        throw StateError('معرّف المحطة الاحتياطي موجود لكنه فارغ');
      }
      return value;
    }

    final generated = const Uuid().v4();
    await db.insert('settings', {
      'key': settingKey,
      'value': generated,
      'updated_at': DateTime.now().toUtc().toIso8601String(),
    }, conflictAlgorithm: ConflictAlgorithm.ignore);

    final saved = await db.query(
      'settings',
      columns: ['value'],
      where: 'key=?',
      whereArgs: [settingKey],
      limit: 1,
    );
    if (saved.isEmpty || '${saved.single['value']}'.trim().isEmpty) {
      throw StateError('تعذر تثبيت معرّف المحطة الاحتياطي');
    }
    return '${saved.single['value']}';
  }
}
