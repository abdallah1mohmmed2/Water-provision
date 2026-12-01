/// Returns only real financial movements for the hybrid partner statement PDF.
///
/// Informational/summary rows remain available to the caller for separate
/// display, but must never be folded into movement totals.
List<Map<String, Object?>> hybridPartnerPdfMovementRows(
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
      .toList()
      .reversed
      .toList();
}
