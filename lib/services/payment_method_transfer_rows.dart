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
