import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:saqia_station/services/payment_method_balance.dart';
import 'package:saqia_station/services/payment_method_transfer_rows.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Database db;

  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    db = await databaseFactory.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        version: 1,
        onCreate: (database, version) async {
          await database.execute('''
            CREATE TABLE payment_methods (
              id INTEGER PRIMARY KEY,
              name TEXT NOT NULL,
              station_id INTEGER
            )
          ''');
          await database.execute('''
            CREATE TABLE cashbox_transfers (
              id INTEGER PRIMARY KEY,
              date TEXT NOT NULL,
              amount INTEGER NOT NULL,
              from_payment_method_id INTEGER,
              to_payment_method_id INTEGER,
              is_opening_transfer INTEGER DEFAULT 0,
              station_id INTEGER,
              notes TEXT
            )
          ''');
        },
      ),
    );
    await db.insert('payment_methods', {
      'id': 10, 'name': 'محفظة المصدر', 'station_id': 1,
    });
    await db.insert('payment_methods', {
      'id': 20, 'name': 'محفظة الوجهة', 'station_id': 1,
    });
    // Simulate a legacy row whose redundant station snapshot is stale.
    await db.insert('cashbox_transfers', {
      'id': 50,
      'date': '2026-12-23',
      'amount': 75000,
      'from_payment_method_id': 10,
      'to_payment_method_id': 20,
      'is_opening_transfer': 0,
      'station_id': 99,
      'notes': 'اختبار تحويل بين محفظتين',
    });
  });

  tearDown(() async {
    await db.close();
  });

  test('PDF movement query includes the transfer in both source and destination statements', () async {
    final sourceRows = await paymentMethodTransferMovements(db, 10);
    final destinationRows = await paymentMethodTransferMovements(db, 20);

    expect(sourceRows, hasLength(1));
    expect(sourceRows.single['movement_group'], 'تحويل صادر');
    expect(sourceRows.single['description'], 'تحويل إلى محفظة الوجهة');

    expect(destinationRows, hasLength(1));
    expect(destinationRows.single['movement_group'], 'تحويل وارد');
    expect(destinationRows.single['description'], 'تحويل من محفظة المصدر');
    expect(destinationRows.single['amount'], 75000);

    final sourceBalance = PaymentMethodBalance.fromMovements(sourceRows);
    final destinationBalance = PaymentMethodBalance.fromMovements(destinationRows);
    expect(sourceBalance.totalLah, 75000);
    expect(sourceBalance.totalAlayh, 0);
    expect(destinationBalance.totalLah, 0);
    expect(destinationBalance.totalAlayh, 75000);
  });

  test('statement merging copies read-only query results before adding and sorting transfers', () {
    final queriedRows = List<Map<String, Object?>>.unmodifiable([
      {'id': 2, 'date': '2026-12-24', 'amount': 100, 'movement_group': 'مقبوضات'},
      {'id': 1, 'date': '2026-12-22', 'amount': 50, 'movement_group': 'مسلّمات'},
    ]);
    final transferRows = List<Map<String, Object?>>.unmodifiable([
      {'id': 3, 'date': '2026-12-23', 'amount': 25, 'movement_group': 'تحويل صادر'},
    ]);

    final movements = mergeAndSortPaymentMethodMovements(
      queriedRows,
      transferRows,
    );

    expect(movements, hasLength(3));
    expect(movements.map((row) => row['id']), [1, 3, 2]);
    expect(movements.map((row) => row['date']), [
      '2026-12-22',
      '2026-12-23',
      '2026-12-24',
    ]);
    expect(() => movements.add({'id': 4}), returnsNormally);
  });

  test('opening transfers remain excluded from ordinary payment method statements', () async {
    await db.insert('cashbox_transfers', {
      'id': 51,
      'date': '2026-12-23',
      'amount': 12000,
      'from_payment_method_id': 10,
      'to_payment_method_id': 20,
      'is_opening_transfer': 1,
      'station_id': 1,
    });

    final rows = await paymentMethodTransferMovements(db, 20);
    expect(rows, hasLength(1));
    expect(rows.single['id'], 50);
  });
}
