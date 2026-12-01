/// Server-side copy of the proven pure profit allocation algorithm from
/// lib/domain/accounting/calculations.dart.
/// Keep parity tests against the client implementation: the server package
/// must remain deployable independently without importing Flutter's parent dir.
class ProfitDistributionCalculations {
  static int distributableProfit({
    required int totalRevenue,
    required int generalExpenses,
    required int workerEntitlements,
  }) => (totalRevenue - generalExpenses - workerEntitlements).clamp(0, 1 << 62);

  /// يوزع المتبقي دون تجاوز المبلغ المتاح حتى عند خلط النسب والأسهم.
  /// النسب تُحتسب أولاً من المتبقي؛ وحملة الأسهم يقتسمون الرصيد بعد النسب.
  /// إذا تجاوز مجموع نسب الملكية 100% تُرفض البيانات بدل ترحيل توزيع غير صحيح.
  /// Proportionally distributes a required reduction across accrued rows,
  /// independent of chronology. Largest-remainder rounding is deterministic.
  static Map<int, int> proportionalReductions({
    required int target,
    required List<Map<String, Object?>> rows,
  }) {
    final availableRows = rows
        .map((row) => (id: (row['id'] as num).toInt(),
            amount: ((row['amount'] as num?) ?? 0).toInt().clamp(0, 1 << 62).toInt()))
        .where((row) => row.amount > 0)
        .toList();
    final total = availableRows.fold<int>(0, (sum, row) => sum + row.amount);
    if (target < 0 || target > total) {
      throw ArgumentError('مبلغ التسوية خارج نطاق الاستحقاقات المتاحة');
    }
    if (target == 0 || total == 0) return {for (final row in availableRows) row.id: 0};
    final result = <int, int>{};
    final fractions = <({int id, double remainder})>[];
    var allocated = 0;
    for (final row in availableRows) {
      final exact = target * row.amount / total;
      final base = exact.floor();
      result[row.id] = base;
      allocated += base;
      fractions.add((id: row.id, remainder: exact - base));
    }
    fractions.sort((a, b) {
      final order = b.remainder.compareTo(a.remainder);
      return order != 0 ? order : a.id.compareTo(b.id);
    });
    var remaining = target - allocated;
    for (final item in fractions) {
      if (remaining == 0) break;
      final row = availableRows.firstWhere((row) => row.id == item.id);
      if ((result[item.id] ?? 0) < row.amount) {
        result[item.id] = (result[item.id] ?? 0) + 1;
        remaining--;
      }
    }
    if (remaining != 0) throw StateError('تعذر توزيع فرق التقريب في التسوية');
    return result;
  }

  static Map<int, int> partnerDistributionAmounts({
    required int distributable,
    required List<Map<String, Object?>> partners,
  }) {
    if (distributable < 0) {
      throw ArgumentError('المبلغ القابل للتوزيع لا يمكن أن يكون سالبًا');
    }
    final percentagePartners = partners
        .where((p) => '${p['ownership_mode']}' == 'percentage')
        .toList();
    final sharePartners = partners
        .where((p) => '${p['ownership_mode']}' != 'percentage')
        .toList();
    final percentageTotal = percentagePartners.fold<double>(0, (sum, p) {
      final value = (p['ownership_percentage'] as num?)?.toDouble() ?? 0;
      if (value < 0) throw ArgumentError('نسبة ملكية الشريك لا يمكن أن تكون سالبة');
      return sum + value;
    });
    if (percentageTotal > 100.0000001) {
      throw ArgumentError('مجموع نسب ملكية الشركاء يتجاوز 100%');
    }

    final result = <int, int>{};
    // لا نرفع حصص الشركاء بالتقريب ولا نمنح الشريك الأخير باقي الكسور.
    // كل حصة تُقرّب لأسفل، وما يتبقى يظل غير موزع ولا يتجاوز صافي الربح.
    final percentagePool = (distributable * percentageTotal / 100)
        .floor()
        .clamp(0, distributable)
        .toInt();
    var percentageAllocated = 0;
    for (final p in percentagePartners) {
      final id = (p['id'] as num).toInt();
      final percentage = (p['ownership_percentage'] as num?)?.toDouble() ?? 0;
      final amount = percentageTotal <= 0
          ? 0
          : (percentagePool * percentage / percentageTotal)
              .floor()
              .clamp(0, percentagePool - percentageAllocated)
              .toInt();
      result[id] = amount;
      percentageAllocated += amount;
    }

    final sharePool = distributable - percentagePool;
    if (sharePartners.isNotEmpty) {
      final totalShares = sharePartners.fold<double>(0, (sum, p) {
        final value = (p['shares_count'] as num?)?.toDouble() ?? 0;
        if (value < 0) throw ArgumentError('عدد حصص الشريك لا يمكن أن يكون سالبًا');
        return sum + value;
      });
      if (totalShares <= 0) {
        throw ArgumentError('إجمالي حصص الشركاء يجب أن يكون أكبر من صفر');
      }
      var sharesAllocated = 0;
      for (final p in sharePartners) {
        final id = (p['id'] as num).toInt();
        final shares = (p['shares_count'] as num?)?.toDouble() ?? 0;
        final amount = (sharePool * shares / totalShares)
            .floor()
            .clamp(0, sharePool - sharesAllocated)
            .toInt();
        result[id] = amount;
        sharesAllocated += amount;
      }
    }
    return result;
  }
}
