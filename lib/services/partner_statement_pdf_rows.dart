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
  };
  return rows
      .where((row) => !excludedTypes.contains(row['type']))
      .toList();
}
