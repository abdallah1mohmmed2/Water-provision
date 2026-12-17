import 'package:flutter_test/flutter_test.dart';
import 'package:saqia_station/features/global_financial_report.dart';
import 'package:saqia_station/domain/accounting/calculations.dart';

void main() {
  group('Global financial report arithmetic', () {
    test('end date filter is inclusive and converts to next-day exclusive boundary', () {
      expect(GlobalFinancialReportService.inclusiveEndExclusive(DateTime(2026, 11, 28)), DateTime(2026, 11, 29));
      expect(GlobalFinancialReportService.inclusiveEndExclusive(null, now: DateTime(2026, 11, 28, 23, 59)), DateTime(2026, 11, 29));
    });

    test('period debt includes manual debts dated inside the selected period', () {
      expect(GlobalFinancialReportService.periodDebtTotal(
        irrigationDebts: [100000, 50000],
        manualDebts: [25000, 10000],
      ), 185000);
    });

    test('period-only debt excludes the previous balance while combined mode includes it', () {
      expect(GlobalFinancialReportService.debtForMode(periodDebt: 120000, previousDebt: 45000, includePreviousDebt: false), 120000);
      expect(GlobalFinancialReportService.debtForMode(periodDebt: 120000, previousDebt: 45000, includePreviousDebt: true), 165000);
    });

    test('profit after debt can be negative when the allocated debt exceeds profit', () {
      expect(GlobalFinancialReportService.profitAfterDebt(80000, 30000), 50000);
      expect(GlobalFinancialReportService.profitAfterDebt(20000, 35000), -15000);
    });

    test('net is collections minus period expenses, not irrigation revenue', () {
      expect(GlobalFinancialReportService.netDistributable(500000, 50000), 450000);
      expect(GlobalFinancialReportService.netDistributable(10000, 12000), -2000);
    });

    test('receivable total counts only positive beneficiary balances', () {
      expect(GlobalFinancialReportService.totalReceivable([70000, -15000, 0, 23000]), 93000);
    });

    test('partner percentages distribute net collections after expenses', () {
      final partners = [
        {'id': 1, 'ownership_mode': 'percentage', 'ownership_percentage': 50, 'shares_count': 0},
        {'id': 2, 'ownership_mode': 'percentage', 'ownership_percentage': 30, 'shares_count': 0},
        {'id': 3, 'ownership_mode': 'percentage', 'ownership_percentage': 20, 'shares_count': 0},
      ];
      final shares = AccountingCalculations.partnerDistributionAmounts(distributable: 450000, partners: partners);
      expect(shares, {1: 225000, 2: 135000, 3: 90000});
      expect(AccountingCalculations.partnerDistributionAmounts(distributable: 0, partners: partners), {1: 0, 2: 0, 3: 0});
    });


    test('mixed percentages and shares are allocated without exceeding distributable net', () {
      final mixed = [
        {'id': 10, 'ownership_mode': 'percentage', 'ownership_percentage': 60, 'shares_count': 0},
        {'id': 11, 'ownership_mode': 'shares', 'ownership_percentage': 0, 'shares_count': 1},
        {'id': 12, 'ownership_mode': 'shares', 'ownership_percentage': 0, 'shares_count': 1},
      ];
      expect(AccountingCalculations.partnerDistributionAmounts(distributable: 100000, partners: mixed), {10: 60000, 11: 20000, 12: 20000});
      expect(AccountingCalculations.partnerDistributionAmounts(distributable: 0, partners: mixed), {10: 0, 11: 0, 12: 0});
      final deficitAllocations = AccountingCalculations.partnerDistributionAmounts(distributable: 0, partners: mixed);
      expect(deficitAllocations.values.every((value) => value >= 0), isTrue);
      expect(() => AccountingCalculations.partnerDistributionAmounts(distributable: 100, partners: [
        {'id': 1, 'ownership_mode': 'percentage', 'ownership_percentage': 120, 'shares_count': 0},
      ]), throwsArgumentError);
    });

    test('beneficiary closing balance is presented as due or credit, not a signed number', () {
      String money(Object? value) => (value as num).round().toString();
      expect(GlobalFinancialReportService.beneficiaryBalanceLabel(250, money), 'عليه 250 ريال');
      expect(GlobalFinancialReportService.beneficiaryBalanceLabel(-250, money), 'له 250 ريال');
      expect(GlobalFinancialReportService.beneficiaryBalanceLabel(0, money), 'متوازن');
    });

    test('consumed irrigation minutes are displayed as readable hours and minutes', () {
      expect(GlobalFinancialReportService.hoursFromMinutes(60), '1 ساعة');
      expect(GlobalFinancialReportService.hoursFromMinutes(125), '2 ساعة و 5 دقيقة');
      expect(GlobalFinancialReportService.hoursFromMinutes(0), '0 دقيقة');
    });

    test('previous-debt estimate never allocates collections to parties with no prior debt', () {
      expect(GlobalFinancialReportService.estimatePreviousDebtCollected([
        {'prior_debt': 0, 'period_collections': 100000},
        {'prior_debt': 25000, 'period_collections': 40000},
        {'prior_debt': -1000, 'period_collections': 10000},
      ]), 25000);
    });

    test('previous-debt collection estimate caps collections by prior debt per party', () {
      expect(GlobalFinancialReportService.estimatePreviousDebtCollected([
        {'prior_debt': 100000, 'period_collections': 40000},
        {'prior_debt': 0, 'period_collections': 50000},
        {'prior_debt': 20000, 'period_collections': 50000},
      ]), 60000);
    });
  });
}