import 'package:flutter_test/flutter_test.dart';
import 'package:saqia_station/features/general_accounts_page.dart';

void main() {
  group('calculateGeneralAccountBalance', () {
    test('receipt reduces receivable balance and payment increases it', () {
      expect(
        calculateGeneralAccountBalance(10000, [
          {'type': 'receipt', 'amount': 3000},
          {'type': 'payment', 'amount': 2000},
          {'type': 'receipt', 'amount': 4000},
        ]),
        5000,
      );
    });

    test('supports payable opening balance and movement across zero', () {
      expect(
        calculateGeneralAccountBalance(-2000, [
          {'type': 'payment', 'amount': 5000},
          {'type': 'receipt', 'amount': 1000},
        ]),
        2000,
      );
    });

    test('empty transactions preserve opening balance', () {
      expect(calculateGeneralAccountBalance(-1250, const <Map<String, Object?>>[]), -1250);
    });
  });

  group('generalAccountPdfMovementAmounts', () {
    test('receipt is shown under له and payment under عليه', () {
      expect(generalAccountPdfMovementAmounts('receipt', 1200), (lah: 1200, alayh: 0));
      expect(generalAccountPdfMovementAmounts('payment', 700), (lah: 0, alayh: 700));
    });

    test('opening balance is mapped by its direction', () {
      expect(generalAccountPdfMovementAmounts('payment', 5000), (lah: 0, alayh: 5000));
      expect(generalAccountPdfMovementAmounts('receipt', 2500), (lah: 2500, alayh: 0));
    });
  });
}
