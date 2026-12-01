import 'package:flutter_test/flutter_test.dart';
import 'package:saqia_station/services/partner_statement_pdf_rows.dart';

void main() {
  group('hybrid partner statement PDF movement rows', () {
    test('does not count the partner profit summary as a movement', () {
      final rows = <Map<String, Object?>>[
        {'type': 'share_accrual', 'lah': 1200, 'alayh': 0},
        {'type': 'partner_profit_total', 'lah': 1200, 'alayh': 0},
        {'type': 'payment', 'lah': 0, 'alayh': 300},
        {'type': 'partner_irrigation_info', 'lah': 0, 'alayh': 0},
        {'type': 'opening_balance', 'lah': 500, 'alayh': 0},
      ];

      final movements = hybridPartnerPdfMovementRows(rows);

      expect(movements.map((row) => row['type']).toList(), [
        'payment',
        'share_accrual',
      ]);
      expect(
        movements.fold<int>(
          0,
          (sum, row) => sum + ((row['lah'] as num?)?.round() ?? 0),
        ),
        1200,
      );
      expect(
        movements.fold<int>(
          0,
          (sum, row) => sum + ((row['alayh'] as num?)?.round() ?? 0),
        ),
        300,
      );
      // The summary row is deliberately retained in the original data so the
      // PDF can continue to show it as the period closing/profit summary.
      expect(rows.any((row) => row['type'] == 'partner_profit_total'), isTrue);
    });
  });
}
