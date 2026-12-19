import 'package:flutter_test/flutter_test.dart';
import '../lib/features/global_financial_report.dart';

void main() {
  group('Global financial report debt allocation', () {
    test('partner private debt sums only opening and manual debt entries owed by partner', () {
      final rows=<Map<String,Object?>>[
        {'date':'2035-03-01','type':'opening_balance','signed_amount':-100},
        {'date':'2035-03-02','type':'previous_receivable','signed_amount':-250},
        {'date':'2035-03-03','type':'opening_balance','signed_amount':300},
        {'date':'2035-03-04','type':'irrigation','signed_amount':-900},
        {'date':'2035-04-01','type':'previous_receivable','signed_amount':-400},
      ];
      expect(GlobalFinancialReportService.partnerOpeningManualAmount(
        rows,from:DateTime(2035,3,1),to:DateTime(2035,3,31),owedByPartner:true,
      ),350);
      expect(GlobalFinancialReportService.partnerOpeningManualAmountBefore(
        rows,DateTime(2035,3,1),owedByPartner:true,
      ),0);
    });

    test('previous partner debt and entitlements follow the selected date range and direction', () {
      final rows=<Map<String,Object?>>[
        {'date':'2035-02-01','type':'opening_balance','signed_amount':-1000},
        {'date':'2035-02-02','type':'previous_receivable','signed_amount':700},
        {'date':'2035-03-01','type':'opening_balance','signed_amount':-200},
        {'date':'2035-03-02','type':'previous_receivable','signed_amount':500},
        {'date':'2035-03-03','type':'payment','signed_amount':-900},
      ];
      expect(GlobalFinancialReportService.partnerOpeningManualAmountBefore(
        rows,DateTime(2035,3,1),owedByPartner:true,
      ),1000);
      expect(GlobalFinancialReportService.partnerOpeningManualAmountBefore(
        rows,DateTime(2035,3,1),owedByPartner:false,
      ),700);
      expect(GlobalFinancialReportService.partnerOpeningManualAmount(
        rows,from:DateTime(2035,3,1),to:DateTime(2035,3,31),owedByPartner:true,
      ),200);
      expect(GlobalFinancialReportService.partnerOpeningManualAmount(
        rows,from:DateTime(2035,3,1),to:DateTime(2035,3,31),owedByPartner:false,
      ),500);
    });

    test('reversed opening and manual debt vouchers are excluded from both totals', () {
      final rows = <Map<String, Object?>>[
        {'date': '2035-03-01', 'type': 'opening_balance', 'signed_amount': -1000},
        {'date': '2035-03-02', 'type': 'previous_receivable', 'signed_amount': -500},
        {'date': '2035-03-03', 'type': 'opening_balance', 'signed_amount': 700},
        {'date': '2035-03-04', 'type': 'previous_receivable', 'signed_amount': 900},
        {'date': '2035-03-05', 'type': 'previous_receivable', 'signed_amount': -300, 'is_reversed': 1},
        {'date': '2035-03-06', 'type': 'opening_balance', 'signed_amount': 400, 'is_reversed': true},
        {'date': '2035-03-07', 'type': 'irrigation', 'signed_amount': -2000},
        {'date': '2035-03-08', 'type': 'payment', 'signed_amount': 600},
      ];

      expect(
        GlobalFinancialReportService.partnerOpeningManualAmount(
          rows,
          from: DateTime(2035, 3, 1),
          to: DateTime(2035, 3, 31),
          owedByPartner: true,
        ),
        1500,
      );
      expect(
        GlobalFinancialReportService.partnerOpeningManualAmount(
          rows,
          from: DateTime(2035, 3, 1),
          to: DateTime(2035, 3, 31),
          owedByPartner: false,
        ),
        1600,
      );
    });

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

    test('private partner debt is excluded from the general debt pool', () {
      final breakdown = GlobalFinancialReportService.partnerDebtBreakdown(
        generalDebt: 100000,
        partners: [
          {'id': 1, 'active': 1, 'ownership_mode': 'shares', 'shares_count': 10},
          {'id': 2, 'active': 1, 'ownership_mode': 'shares', 'shares_count': 6},
          {'id': 3, 'active': 1, 'ownership_mode': 'shares', 'shares_count': 4},
        ],
        ownDebtByPartner: {1: 100000},
      );

      expect(breakdown[1]!['general_debt_share'], 50000);
      expect(breakdown[2]!['general_debt_share'], 30000);
      expect(breakdown[3]!['general_debt_share'], 20000);
      expect(breakdown.values.fold<int>(0, (sum, row) => sum + row['general_debt_share']!), 100000);
      expect(breakdown[1]!['own_debt'], 100000);
      expect(breakdown[1]!['debt_share'], 150000);
      expect(breakdown[2]!['debt_share'], 30000);
      expect(breakdown[3]!['debt_share'], 20000);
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

    test('period debt is the increase in party debt after all period movements', () {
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
        ),
        100,
      );
    });

    test("partner private debt includes the net increase in that partner's own balance", () {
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

    test('worker period debt counts debt-originating movements before settlements', () {
      final rows = <Map<String, Object?>>[
        {'date':'2035-02-28','type':'previous_receivable','signed_amount':-900},
        {'date':'2035-03-01','type':'previous_receivable','signed_amount':-100},
        {'date':'2035-03-02','type':'irrigation','signed_amount':-200},
        {'date':'2035-03-03','type':'payment','signed_amount':-500},
        {'date':'2035-03-04','type':'accrual','signed_amount':700},
        {'date':'2035-03-05','type':'irrigation_reversal','signed_amount':50,'notes':'عكس حركة سقاية'},
        {'date':'2035-03-06','type':'previous_receivable','signed_amount':-1000,'is_reversed':1},
        {'date':'2035-04-01','type':'previous_receivable','signed_amount':-300},
      ];

      expect(
        GlobalFinancialReportService.workerDebtAccruedInPeriod(
          rows,
          from: DateTime(2035, 3, 1),
          to: DateTime(2035, 3, 31),
        ),
        250,
      );
    });

    test('worker period debt does not count worker wage accruals or payments as debt', () {
      final rows = <Map<String, Object?>>[
        {'date':'2035-03-01','type':'accrual','signed_amount':-500},
        {'date':'2035-03-02','type':'payment','signed_amount':-300},
        {'date':'2035-03-03','type':'worker_entitlement','signed_amount':-200},
      ];

      expect(
        GlobalFinancialReportService.workerDebtAccruedInPeriod(
          rows,
          from: DateTime(2035, 3, 1),
          to: DateTime(2035, 3, 31),
        ),
        0,
      );
    });

  });
}
