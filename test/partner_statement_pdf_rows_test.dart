import 'package:flutter_test/flutter_test.dart';
import 'package:saqia_station/services/partner_statement_pdf_rows.dart';

void main() {
  group('partner statement PDF financial movements', () {
    test('excludes summary, informational, and balance marker rows for all types', () {
      final rows = <Map<String, Object?>>[
        {'type': 'share_accrual', 'lah': 1200, 'alayh': 0},
        {'type': 'partner_profit_total', 'lah': 1200, 'alayh': 0},
        {'type': 'payment', 'lah': 0, 'alayh': 300},
        {'type': 'payment_reversal', 'lah': 300, 'alayh': 0},
        {'type': 'irrigation_reversal', 'lah': 0, 'alayh': 500},
        {'type': 'share_adjustment_reversal', 'lah': 200, 'alayh': 0},
        {'type': 'manual_debt_reversal', 'lah': 0, 'alayh': 100},
        {'type': 'partner_irrigation_info', 'lah': 0, 'alayh': 0},
        {'type': 'opening_balance', 'lah': 500, 'alayh': 0},
        {'type': 'carried_balance', 'lah': 75, 'alayh': 0},
        {'type': 'current_balance', 'lah': 9000, 'alayh': 0},
      ];

      final movements = partnerStatementPdfFinancialMovements(rows);

      expect(movements.map((row) => row['type']).toList(), [
        'share_accrual',
        'payment',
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
      // Summary rows remain in the source data for separate PDF display.
      expect(rows.any((row) => row['type'] == 'partner_profit_total'), isTrue);
    });
  });

  test('keeps partner profit summary separate from movements and closing balance', () {
    final rows = <Map<String, Object?>>[
      {'type': 'share_accrual', 'lah': 60000, 'alayh': 0},
      {'type': 'partner_profit_adjustment', 'lah': 0, 'alayh': 7500},
      {
        'type': 'partner_profit_total',
        'lah': 52500,
        'alayh': 0,
        'signed_amount': 52500,
        'balance': 45500,
      },
      {'type': 'payment', 'lah': 0, 'alayh': 7000},
    ];

    final summary = partnerStatementPdfProfitSummary(rows);
    final movements = partnerStatementPdfFinancialMovements(rows);

    expect(summary?['signed_amount'], 52500);
    expect(summary?['lah'], 52500);
    expect(summary?['balance'], 45500);
    expect(movements.any((row) => row['type'] == 'partner_profit_total'), isFalse);
    expect(
      movements.fold<int>(0, (sum, row) => sum + ((row['lah'] as num?)?.round() ?? 0)),
      60000,
    );
    expect(
      movements.fold<int>(0, (sum, row) => sum + ((row['alayh'] as num?)?.round() ?? 0)),
      14500,
    );
  });
  test('nets cancelled partner irrigation profit shares in PDF summary', () {
    final rows = <Map<String, Object?>>[
      {'type': 'share_accrual', 'signed_amount': 360773},
      {'type': 'share_accrual', 'signed_amount': 19273},
      {
        'type': 'irrigation_reversal',
        'signed_amount': -73957,
        'notes': 'عكس نصيب الشريك من سقاية ملغاة',
      },
      // A reversal of a partner's irrigation charge is not a profit reversal.
      {
        'type': 'irrigation_reversal',
        'signed_amount': 15000,
        'notes': 'عكس سقاية الشريك',
      },
    ];

    expect(partnerStatementNetProfit(rows), 306089);
  });

}

  test('PDF profit summary applies cancellation reversals to detailed profit', () {
    final rows = <Map<String, Object?>>[
      {'type': 'share_accrual', 'signed_amount': 360773},
      {'type': 'share_accrual', 'signed_amount': 19273},
      {
        'type': 'irrigation_reversal',
        'signed_amount': -73957,
        'notes': 'عكس نصيب الشريك من سقاية ملغاة',
      },
      {
        'type': 'irrigation_reversal',
        'signed_amount': 15000,
        'notes': 'عكس سقاية الشريك',
      },
      // Stale summary deliberately carries the pre-cancellation amount.
      {'type': 'partner_profit_total', 'lah': 380046, 'alayh': 0},
    ];

    final summary = partnerStatementPdfNetProfitSummary(rows)!;
    expect(summary['lah'], 306089);
    expect(summary['alayh'], 0);
    expect(summary['signed_amount'], 306089);
  });

  test('PDF profit summary falls back when detailed profit is absent', () {
    final summary = partnerStatementPdfNetProfitSummary([
      {'type': 'partner_profit_total', 'lah': 42000, 'alayh': 3000},
    ]);
    expect(summary?['lah'], 42000);
    expect(summary?['alayh'], 3000);
  });
