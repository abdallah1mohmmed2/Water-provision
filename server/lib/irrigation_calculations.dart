class IrrigationResult {
  final int minutes,
      cloudMinutes,
      chargeableMinutes,
      waterAmount,
      dieselAmount,
      totalAmount;
  final double dieselLiters;
  const IrrigationResult({
    required this.minutes,
    required this.cloudMinutes,
    required this.chargeableMinutes,
    required this.waterAmount,
    required this.dieselAmount,
    required this.totalAmount,
    required this.dieselLiters,
  });
}

class AccountingCalculations {
  static int minutesBetween(
    DateTime start,
    DateTime end, {
    bool allowMidnightCrossing = false,
  }) {
    var effectiveEnd = end;
    if (!effectiveEnd.isAfter(start)) {
      if (!allowMidnightCrossing) {
        throw ArgumentError('وقت النهاية يجب أن يكون بعد وقت البداية');
      }
      effectiveEnd = end.add(const Duration(days: 1));
    }
    final m = effectiveEnd.difference(start).inMinutes;
    if (m <= 0) throw ArgumentError('مدة السقي يجب أن تكون أكبر من صفر');
    return m;
  }

  /// تقريب مبلغ حسب وضع الإعدادات (up/down/nearest).
  static int roundAmount(double value, String mode) => _round(value, mode);

  static int _round(double value, String mode) => switch (mode) {
    'up' => value.ceil(),
    'down' => value.floor(),
    _ => value.round(),
  };

  /// قسمة صحيحة مقرّبة حسب الوضع (دون أي أعداد عشرية) لتفادي أخطاء مثل
  /// 23 دقيقة × 300 = 115.00000000000001 → 116 عند التقريب لأعلى.
  static int divRound(int numerator, int denominator, String mode) {
    if (denominator <= 0) throw ArgumentError('المقام يجب أن يكون موجبًا');
    if (numerator <= 0) return 0;
    return switch (mode) {
      'up' => (numerator + denominator - 1) ~/ denominator,
      'down' => numerator ~/ denominator,
      _ => (2 * numerator + denominator) ~/ (2 * denominator),
    };
  }

  /// مبلغ = دقائق × سعر الساعة / 60 (أو ساعات كاملة مقرّبة لأعلى إن عُطّلت الساعة الجزئية).
  static int amountForMinutes(
    int minutes,
    int hourlyRate,
    String mode,
    bool partialHour,
  ) {
    if (!partialHour) {
      final hours = (minutes + 59) ~/ 60;
      return hours * hourlyRate;
    }
    return divRound(minutes * hourlyRate, 60, mode);
  }

  static IrrigationResult diesel({
    required DateTime start,
    required DateTime end,
    required int hourlyWaterRate,
    required double litersPerHour,
    required int dieselPrice,
    required int cloudMinutes,
    bool allowMidnightCrossing = false,
    String rounding = 'nearest',
    bool partialHour = true,
    int? dieselRuntimeMinutes,
  }) {
    final minutes = minutesBetween(
      start,
      end,
      allowMidnightCrossing: allowMidnightCrossing,
    );
    // محرك الديزل يعمل طوال زمن السقاية: لا خصم للغيم إطلاقًا.
    // dieselPrice/rounding kept as API parameters for historic callers only.
    const cloud = 0;
    final charge = minutes;
    // سياسة محطة المياه: قيمة الماء تُقرّب للأعلى إلى أقرب ريال دائمًا.
    // لا نقرّب سعر الدقيقة منفردًا؛ نحسب من سعر الساعة والدقائق مباشرة.
    final water = amountForMinutes(
      charge,
      hourlyWaterRate,
      'up',
      partialHour,
    );
    // لترات/ساعة بدقة 3 خانات عشرية، والحساب بأعداد صحيحة.
    final lphMilli = (litersPerHour * 1000).round();
    final fuelRuntime = (dieselRuntimeMinutes ?? charge).clamp(0, 100000000);
    final liters = fuelRuntime * lphMilli / 60000;
    // الوقود عهدة عينية باللترات، وليس بند دخل أو مديونية مالية للسقاية.
    const fuel = 0;
    return IrrigationResult(
      minutes: minutes,
      cloudMinutes: cloud,
      chargeableMinutes: charge,
      waterAmount: water,
      dieselAmount: fuel,
      totalAmount: water,
      dieselLiters: liters,
    );
  }

  static IrrigationResult solar({
    required DateTime start,
    required DateTime end,
    required int hourlyRate,
    required int cloudMinutes,
    bool allowMidnightCrossing = false,
    String rounding = 'nearest',
    bool partialHour = true,
  }) {
    final minutes = minutesBetween(
      start,
      end,
      allowMidnightCrossing: allowMidnightCrossing,
    );
    final cloud = cloudMinutes.clamp(0, minutes);
    final charge = minutes - cloud;
    // قيمة سقاية المستفيد تُقرّب للأعلى إلى أقرب ريال عند وجود كسر.
    final total = amountForMinutes(charge, hourlyRate, 'up', partialHour);
    return IrrigationResult(
      minutes: minutes,
      cloudMinutes: cloud,
      chargeableMinutes: charge,
      waterAmount: total,
      dieselAmount: 0,
      totalAmount: total,
      dieselLiters: 0,
    );
  }

  static IrrigationResult equivalent({
    required DateTime start,
    required DateTime end,
    required int hourlyRate,
    bool allowMidnightCrossing = false,
    String rounding = 'nearest',
    bool partialHour = true,
  }) {
    final minutes = minutesBetween(
      start,
      end,
      allowMidnightCrossing: allowMidnightCrossing,
    );
    // قيمة سقاية المستفيد تُقرّب للأعلى إلى أقرب ريال عند وجود كسر.
    final total = amountForMinutes(minutes, hourlyRate, 'up', partialHour);
    return IrrigationResult(
      minutes: minutes,
      cloudMinutes: 0,
      chargeableMinutes: minutes,
      waterAmount: total,
      dieselAmount: 0,
      totalAmount: total,
      dieselLiters: 0,
    );
  }

  static int beneficiaryBalance({
    required int opening,
    required int carried,
    required int irrigationDue,
    required int advances,
    required int paid,
    required int financialDieselCredit,
  }) =>
      opening +
      carried +
      irrigationDue +
      advances -
      paid -
      financialDieselCredit;
  static String balanceLabel(int balance) => balance > 0
      ? 'عليه ${balance.abs()} ريال'
      : balance < 0
      ? 'له ${balance.abs()} ريال'
      : 'متوازن';

  /// اتجاه رصيد العامل/الشريك (عكس المستفيد): الموجب = مستحق له على المحطة (له)،
  /// والسالب = عليه للمحطة (سقاية/سلفة تجاوزت مستحقاته).
  static String partyDueLabel(int balance) => balance > 0
      ? 'له ${balance.abs()} ريال'
      : balance < 0
      ? 'عليه ${balance.abs()} ريال'
      : 'متوازن';

  /// أسماء عربية لأنواع حركات العامل والشريك بدل عرض الرمز الخام.
  static String partyTransactionTypeName(String type) => switch (type) {
    'accrual' => 'استحقاق',
    'salary' => 'راتب',
    'share_accrual' => 'حصة أرباح',
    'share_adjustment' => 'تسوية حصة أرباح',
    'share_adjustment_reversal' => 'عكس تسوية حصة أرباح',
    'contribution' => 'مساهمة',
    'irrigation' => 'سقاية (خصم من المستحق)',
    'payment' => 'دفعة',
    'irrigation_reversal' => 'عكس سقاية',
    'payment_reversal' => 'عكس دفعة',
    _ => type,
  };
  static int workerDue({
    required int fixed,
    required double hours,
    required int hourly,
    required double percentage,
    required int baseAmount,
  }) =>
      fixed +
      (hours * hourly).round() +
      (baseAmount * percentage / 100).round();
  static int workerIrrigationEntitlement({
    required String payType, required int irrigationAmount,
    required double hours, required int hourlyRate, required double percentageRate,
  }) => workerEntitlement(
    payType: payType == 'fixed' ? 'hourly' : payType, fixedSalary: 0,
    hours: hours, hourlyRate: hourlyRate, percentageRate: percentageRate,
    percentageBase: irrigationAmount,
  );

  static int distributableProfit({
    required int totalRevenue, required int generalExpenses, required int workerEntitlements,
  }) => (totalRevenue - generalExpenses - workerEntitlements).clamp(0, 1 << 62);

  static int partnerShare({
    required int distributable,
    required double percentage,
  }) => (distributable * percentage / 100).floor();

  static int workerEntitlement({
    required String payType,
    required int fixedSalary,
    required double hours,
    required int hourlyRate,
    required double percentageRate,
    required int percentageBase,
  }) {
    switch (payType) {
      case 'fixed':
        return fixedSalary;
      case 'hourly':
        return (hours * hourlyRate).round();
      case 'percentage':
        return (percentageBase * percentageRate / 100).round();
      case 'hourly_percentage':
        return (hours * hourlyRate).round() + (percentageBase * percentageRate / 100).round();
      case 'hourly_fixed':
        return (hours * hourlyRate).round();
      case 'percentage_fixed':
        return (percentageBase * percentageRate / 100).round();
      case 'hybrid_fixed':
        return 0;
      default:
        throw ArgumentError('نوع أجر العامل غير معروف');
    }
  }

  static int partnerShareByMode({
    required String mode,
    required int distributable,
    required double partnerShares,
    required double totalShares,
    required double percentage,
  }) {
    if (distributable < 0) {
      throw ArgumentError('المبلغ القابل للتوزيع لا يمكن أن يكون سالبًا');
    }
    if (mode == 'percentage') {
      return partnerShare(distributable: distributable, percentage: percentage);
    }
    if (totalShares <= 0 || partnerShares < 0) {
      throw ArgumentError('بيانات الأسهم غير صالحة');
    }
    return (distributable * partnerShares / totalShares).floor();
  }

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

  /// Scale partner amounts proportionally to a capped pool without depending on
  /// transaction chronology. Integer division rounds every partner down, so the
  /// result never exceeds the target and equal amounts remain exactly equal.
  static Map<int, int> scaleAmountsToTotal({
    required Map<int, int> amounts,
    required int target,
  }) {
    if (target < 0) throw ArgumentError('المبلغ المستهدف لا يمكن أن يكون سالبًا');
    final positive = <int, int>{
      for (final entry in amounts.entries)
        entry.key: entry.value.clamp(0, 1 << 62).toInt(),
    };
    final total = positive.values.fold<BigInt>(
      BigInt.zero,
      (sum, amount) => sum + BigInt.from(amount),
    );
    if (total == BigInt.zero || total <= BigInt.from(target)) return positive;
    final targetBig = BigInt.from(target);
    return {
      for (final entry in positive.entries)
        entry.key: ((BigInt.from(entry.value) * targetBig) ~/ total).toInt(),
    };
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
