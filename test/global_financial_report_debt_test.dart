import 'package:flutter_test/flutter_test.dart';
import '../lib/features/global_financial_report.dart';

void main() {
  group('Global financial report debt allocation', () {
    test('does not deduct debt until one of the options is selected', () {
      expect(
        GlobalFinancialReportService.totalDebtToDeduct(
          deductDebt: false,
          generalPeriodDebt: 100,
          generalPreviousDebt: 50,
          partnerPeriodDebt: 40,
          partnerPreviousDebt: 20,
          includePreviousDebt: true,
        ),
        0,
      );
    });

    test('period-only and previous-plus-period include the correct balances', () {
      expect(
        GlobalFinancialReportService.totalDebtToDeduct(
          deductDebt: true,
          generalPeriodDebt: 100,
          generalPreviousDebt: 50,
          partnerPeriodDebt: 40,
          partnerPreviousDebt: 20,
          includePreviousDebt: false,
        ),
        140,
      );
      expect(
        GlobalFinancialReportService.totalDebtToDeduct(
          deductDebt: true,
          generalPeriodDebt: 100,
          generalPreviousDebt: 50,
          partnerPeriodDebt: 40,
          partnerPreviousDebt: 20,
          includePreviousDebt: true,
        ),
        210,
      );
    });

    test('general debt share is combined only with that partner own debt', () {
      expect(
        GlobalFinancialReportService.partnerDebtShare(
          generalDebtShare: 25000,
          ownDebt: 40000,
        ),
        65000,
      );
    });

    test('period debt counts debt-originating movements, not ordinary payments', () {
      final rows = <Map<String, Object?>>[
        {'date': '2035-03-01', 'type': 'previous_receivable', 'signed_amount': -100},
        {'date': '2035-03-02', 'type': 'payment', 'signed_amount': -500},
        {'date': '2035-03-03', 'type': 'accrual', 'signed_amount': 700},
        {'date': '2035-03-04', 'type': 'irrigation', 'notes': 'خصم قيمة سقاية', 'signed_amount': -200},
        {'date': '2035-04-01', 'type': 'previous_receivable', 'signed_amount': -300},
      ];

      expect(
        GlobalFinancialReportService.partyDebtInPeriod(
          rows,
          from: DateTime(2035, 3, 1),
          to: DateTime(2035, 3, 31),
          partyType: 'worker',
        ),
        100,
      );
    });

    test('partner irrigation charges are private debt but share adjustments are not', () {
      final rows = <Map<String, Object?>>[
        {'date': '2035-03-01', 'type': 'irrigation', 'signed_amount': -800},
        {'date': '2035-03-02', 'type': 'share_adjustment', 'signed_amount': -200},
        {'date': '2035-03-03', 'type': 'previous_receivable', 'signed_amount': -300},
      ];

      expect(
        GlobalFinancialReportService.partyDebtInPeriod(
          rows,
          from: DateTime(2035, 3, 1),
          to: DateTime(2035, 3, 31),
          partyType: 'partner',
        ),
        1300,
      );
    });

    test('previous debt uses only the party balance before the period', () {
      final rows = <Map<String, Object?>>[
        {'date': '2035-01-01', 'signed_amount': -1000},
        {'date': '2035-02-01', 'signed_amount': 400},
        {'date': '2035-03-01', 'signed_amount': -900},
      ];

      expect(
        GlobalFinancialReportService.partyDebtBeforePeriod(
          rows,
          DateTime(2035, 3, 1),
        ),
        600,
      );
    });
  });
}
