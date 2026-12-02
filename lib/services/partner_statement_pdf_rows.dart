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

/// Computes the net partner profit for the statement's profit-summary row.
///
/// Profit reversals are included only when they explicitly reverse the
/// partner's irrigation share. Other irrigation reversals (for example,
/// reversing an irrigation charge) must not be counted as profit adjustments.
int partnerStatementNetProfit(Iterable<Map<String, Object?>> rows) {
  const profitTypes = {
    'share_accrual',
    'irrigation_profit',
    'partner_profit_adjustment',
    'share_adjustment',
  };
  return rows.fold<int>(0, (total, row) {
    final type = row['type'];
    final signed = (row['signed_amount'] as num?)?.round() ?? 0;
    if (profitTypes.contains(type)) return total + signed;
    if (type == 'irrigation_reversal') {
      final notes = '${row['notes'] ?? row['description'] ?? ''}'.trim();
      if (notes.startsWith('عكس نصيب الشريك')) return total + signed;
    }
    return total;
  });
}

/// Returns a display-ready net profit summary, recalculating from profit
/// movements when those movements are present. The summary row is only a
/// fallback for older reports that do not include detailed profit entries.
Map<String, Object?>? partnerStatementPdfNetProfitSummary(
  Iterable<Map<String, Object?>> rows,
) {
  final source = rows.toList();
  const profitTypes = {
    'share_accrual',
    'irrigation_profit',
    'partner_profit_adjustment',
    'share_adjustment',
  };
  final hasProfitMovements = source.any((row) {
    if (profitTypes.contains(row['type'])) return true;
    if (row['type'] != 'irrigation_reversal') return false;
    final notes = '${row['notes'] ?? row['description'] ?? ''}'.trim();
    return notes.startsWith('عكس نصيب الشريك');
  });
  if (!hasProfitMovements) return partnerStatementPdfProfitSummary(source);

  final net = partnerStatementNetProfit(source);
  return {
    'type': 'partner_profit_total',
    'lah': net > 0 ? net : 0,
    'alayh': net < 0 ? net.abs() : 0,
    'signed_amount': net,
  };
}
