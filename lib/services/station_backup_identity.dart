import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

/// A stable identity for this station's local database.
///
/// This is a local identity anchor, not proof of server ownership. A clean
/// replacement device must resolve its account binding before generating one.
class StationBackupIdentity {
  StationBackupIdentity._();

  static const settingKey = 'backup_station_uuid';

  /// Reads an existing identity without creating one.
  static Future<String?> read(DatabaseExecutor db) async {
    final rows = await db.query(
      'settings',
      columns: ['value'],
      where: 'key=?',
      whereArgs: [settingKey],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    final value = '${rows.single['value'] ?? ''}'.trim();
    if (value.isEmpty) {
      throw StateError('معرّف المحطة الاحتياطي موجود لكنه فارغ');
    }
    return value;
  }

  static Future<String> ensure(DatabaseExecutor db) async {
    final existing = await read(db);
    if (existing != null) return existing;

    final generated = const Uuid().v4();
    await db.insert('settings', {
      'key': settingKey,
      'value': generated,
      'updated_at': DateTime.now().toUtc().toIso8601String(),
    }, conflictAlgorithm: ConflictAlgorithm.ignore);

    final saved = await read(db);
    if (saved == null) {
      throw StateError('تعذر تثبيت معرّف المحطة الاحتياطي');
    }
    return saved;
  }
}
