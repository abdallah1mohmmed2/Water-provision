/// اتجاه حساب طريقة الدفع بصفتها وسيطًا ماليًا بين المحطة والجهة الحافظة للأموال.
class PaymentMethodBalance {
  final int totalLah;
  final int totalAlayh;

  const PaymentMethodBalance({
    required this.totalLah,
    required this.totalAlayh,
  });

  /// القبض عبر الوسيط يجعله مدينًا للمحطة (عليه)، والصرف يجعله دائنًا
  /// للمحطة (له). لذلك لا نعكس اتجاه الصندوق أو الأستاذ العام.
  factory PaymentMethodBalance.fromMovements(
    Iterable<Map<String, Object?>> rows,
  ) {
    var lah = 0;
    var alayh = 0;
    for (final row in rows) {
      final amount = (row['amount'] as num?)?.round() ?? 0;
      final movement = '${row['movement_group'] ?? row['description'] ?? ''}';
      if (movement == 'مقبوضات' || movement == 'قبض' || movement == 'receipt') {
        alayh += amount;
      } else if (movement == 'مسلّمات' || movement == 'صرف' || movement == 'disbursement') {
        lah += amount;
      }
    }
    return PaymentMethodBalance(totalLah: lah, totalAlayh: alayh);
  }

  /// موجب = الوسيط مدين للمحطة، سالب = المحطة مدينة للوسيط.
  int get netOwedToStation => totalAlayh - totalLah;
  int get balanceAmount => netOwedToStation.abs();

  String get directionLabel => netOwedToStation > 0
      ? 'عليه للمنظومة'
      : netOwedToStation < 0
          ? 'له على المنظومة'
          : 'متوازن';
}
