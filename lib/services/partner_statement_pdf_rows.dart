/// Returns only real financial movements for partner statement PDFs across
/// every station system type.
///
/// Summary, informational, and balance-marker rows are not transactions and
/// must never be folded into the PDF's movement totals.
List<Map<String, Object?>> partnerStatementPdfFinancialMovements(
  Iterable<Map<String, Object?>> rows,
) {
  const excludedTypes = {
    'partner_profit_total',
    'partner_irrigation_info',
    'opening_balance',
    'carried_balance',
    'current_balance',
    'payment_reversal',
    'irrigation_reversal',
    'share_adjustment_reversal',
    'manual_debt_reversal',
  };
  return rows
      .where((row) => !excludedTypes.contains(row['type']))
      .toList();
}

/// Returns the partner profit summary as a separate statement item.
///
/// Its profit amount and the closing balance have different meanings:
/// profit is the net of recorded profit accruals/adjustments, while balance
/// also reflects payments and other partner account movements.
Map<String, Object?>? partnerStatementPdfProfitSummary(
  Iterable<Map<String, Object?>> rows,
) {
  for (final row in rows) {
    if (row['type'] == 'partner_profit_total') return row;
  }
  return null;
}
