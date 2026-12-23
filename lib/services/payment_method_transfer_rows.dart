import 'package:sqflite/sqflite.dart';

/// Returns both sides of transfers involving one payment method.
///
/// The method ID is the authoritative relationship. In particular, do not
/// filter these rows using cashbox_transfers.station_id: legacy transfer rows
/// may have a stale station snapshot even though their payment-method FKs are
/// valid and belong to this statement.
Future<List<Map<String, Object?>>> paymentMethodTransferMovements(
  DatabaseExecutor db,
  int paymentMethodId,
) {
  return db.rawQuery(
    '''
    SELECT t.id, t.date, t.amount,
           COALESCE(fm.name, 'طريقة غير محددة') || ' ← ' ||
             COALESCE(tm.name, 'طريقة غير محددة') AS party_name,
           CASE
             WHEN t.from_payment_method_id = ?
               THEN 'تحويل إلى ' || COALESCE(tm.name, 'طريقة غير محددة')
             ELSE 'تحويل من ' || COALESCE(fm.name, 'طريقة غير محددة')
           END AS description,
           CASE
             WHEN t.from_payment_method_id = ? THEN 'تحويل صادر'
             ELSE 'تحويل وارد'
           END AS movement_group,
           t.notes
    FROM cashbox_transfers t
    LEFT JOIN payment_methods fm ON fm.id = t.from_payment_method_id
    LEFT JOIN payment_methods tm ON tm.id = t.to_payment_method_id
    WHERE (t.from_payment_method_id = ? OR t.to_payment_method_id = ?)
      AND COALESCE(t.is_opening_transfer, 0) = 0
    ORDER BY t.date ASC, t.id ASC
    ''',
    [paymentMethodId, paymentMethodId, paymentMethodId, paymentMethodId],
  );
}

/// Combines statement query rows and transfer rows in a fresh, growable list.
/// Some database adapters return read-only query results; callers must not
/// mutate those lists directly when adding transfers or sorting the statement.
List<Map<String, Object?>> mergeAndSortPaymentMethodMovements(
  List<Map<String, Object?>> queriedRows,
  List<Map<String, Object?>> transferRows,
) {
  final movements = <Map<String, Object?>>[
    ...queriedRows,
    ...transferRows,
  ];
  movements.sort((a, b) {
    final byDate = '${a['date'] ?? ''}'.compareTo('${b['date'] ?? ''}');
    return byDate != 0
        ? byDate
        : ((a['id'] as num?)?.toInt() ?? 0)
            .compareTo((b['id'] as num?)?.toInt() ?? 0);
  });
  return movements;
}
