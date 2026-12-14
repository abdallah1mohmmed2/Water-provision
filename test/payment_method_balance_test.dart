import 'package:flutter_test/flutter_test.dart';
import 'package:saqia_station/services/payment_method_balance.dart';

void main() {
  group('PaymentMethodBalance', () {
    test('receipt is عليه للمنظومة and payout is له على المنظومة', () {
      const balance = PaymentMethodBalance(totalLah: 30000, totalAlayh: 100000);

      expect(balance.totalLah, 30000);
      expect(balance.totalAlayh, 100000);
      expect(balance.netOwedToStation, 70000);
      expect(balance.balanceAmount, 70000);
      expect(balance.directionLabel, 'عليه للمنظومة');
    });

    test('a larger payout means the station owes the payment intermediary', () {
      const balance = PaymentMethodBalance(totalLah: 120000, totalAlayh: 40000);

      expect(balance.netOwedToStation, -80000);
      expect(balance.balanceAmount, 80000);
      expect(balance.directionLabel, 'له على المنظومة');
    });

    test('raw payment rows classify beneficiary receipts as عليه and worker/partner payouts as له', () {
      final balance = PaymentMethodBalance.fromMovements([
        {'beneficiary_id': 8, 'amount': 100000},
        {'worker_id': 4, 'amount': 20000},
        {'partner_id': 3, 'amount': 10000},
      ]);

      expect(balance.totalAlayh, 100000);
      expect(balance.totalLah, 30000);
      expect(balance.netOwedToStation, 70000);
      expect(balance.directionLabel, 'عليه للمنظومة');
    });

    test('outgoing method transfer is له and incoming method transfer is عليه', () {
      final balance = PaymentMethodBalance.fromMovements([
        {'movement_group': 'تحويل صادر', 'amount': 100000},
        {'movement_group': 'تحويل وارد', 'amount': 80000},
      ]);

      expect(balance.totalLah, 100000);
      expect(balance.totalAlayh, 80000);
      expect(balance.netOwedToStation, -20000);
      expect(balance.directionLabel, 'له على المنظومة');
    });

    test('equal totals are balanced', () {
      const balance = PaymentMethodBalance(totalLah: 50000, totalAlayh: 50000);

      expect(balance.netOwedToStation, 0);
      expect(balance.balanceAmount, 0);
      expect(balance.directionLabel, 'متوازن');
    });

    test('movement rows map receipt to alayh and disbursement to lah', () {
      final balance = PaymentMethodBalance.fromMovements([
        {'movement_group': 'مقبوضات', 'amount': 100000},
        {'movement_group': 'مسلّمات', 'amount': 30000},
      ]);

      expect(balance.totalAlayh, 100000);
      expect(balance.totalLah, 30000);
      expect(balance.directionLabel, 'عليه للمنظومة');
    });
  });
}
