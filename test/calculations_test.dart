import 'package:saqia_station/domain/accounting/report_minute_pricing.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:saqia_station/domain/accounting/calculations.dart';

void main() {
  group('حسابات السقي', () {
    test('سعر الدقيقة الخاص للعرض لا يقرب سعر الدقيقة ولا يغيّر الأساس', () {
      expect(ReportMinutePricing.amountAtMinuteRate(1, 120), 120);
      expect(ReportMinutePricing.amountAtMinuteRate(30, 120), 3600);
      expect(ReportMinutePricing.amountAtMinuteRate(60, 120), 7200);
      expect(ReportMinutePricing.amountAtMinuteRate(90, 120), 10800);
      expect(ReportMinutePricing.amountAtMinuteRate(0, 120), 0);
      expect(ReportMinutePricing.amountAtMinuteRate(60, 0), 0);
      // Distinct general hourly basis for worker and partner accounting.
      expect(AccountingCalculations.amountForMinutes(60, 7000, 'up', true), 7000);
    });

    final start = DateTime(2026, 1, 1, 8);

    test('ديزل: دقيقة واحدة = دقيقة محاسبية عند تفعيل المحاسبة الجزئية', () {
      final x = AccountingCalculations.diesel(
        start: start,
        end: start.add(const Duration(minutes: 90)),
        hourlyWaterRate: 6000,
        litersPerHour: 4,
        dieselPrice: 1000,
        cloudMinutes: 0,
      );
      expect(x.minutes, 90);
      expect(x.chargeableMinutes, 90);
      expect(x.waterAmount, 9000);
      expect(x.dieselLiters, 6);
      expect(x.dieselAmount, 0);
      expect(x.totalAmount, 9000);
    });

    test('شمسي: خصم الغيم لا يتجاوز مدة السقي', () {
      final x = AccountingCalculations.solar(
        start: start,
        end: start.add(const Duration(minutes: 60)),
        hourlyRate: 6000,
        cloudMinutes: 90,
      );
      expect(x.minutes, 60);
      expect(x.cloudMinutes, 60);
      expect(x.chargeableMinutes, 0);
      expect(x.totalAmount, 0);
    });

    test('النوع الثالث لا يولد حركة ديزل', () {
      final x = AccountingCalculations.equivalent(
        start: start,
        end: start.add(const Duration(minutes: 30)),
        hourlyRate: 8000,
      );
      expect(x.dieselLiters, 0);
      expect(x.dieselAmount, 0);
      expect(x.totalAmount, 4000);
    });

    test('المحاسبة بالساعة الكاملة عند تعطيل الجزء من الساعة', () {
      final x = AccountingCalculations.solar(
        start: start,
        end: start.add(const Duration(minutes: 61)),
        hourlyRate: 6000,
        cloudMinutes: 0,
        partialHour: false,
      );
      expect(x.totalAmount, 12000);
    });

    test('سعر الساعة 7000: قيمة الدقائق الجزئية تُقرّب للأعلى', () {
      int charge(int minutes) => AccountingCalculations.solar(
            start: start,
            end: start.add(Duration(minutes: minutes)),
            hourlyRate: 7000,
            cloudMinutes: 0,
          ).totalAmount;

      expect(charge(16), 1867);
      expect(charge(32), 3734);
      expect(charge(48), 5600);
      expect(charge(60), 7000);
      expect(charge(1553), 181184); // 25 ساعة و53 دقيقة
    });

    test('حصة الشريك تُقرّب لأسفل دائمًا ولا تتجاوز المبلغ المتاح', () {
      expect(AccountingCalculations.partnerShare(
        distributable: 123459,
        percentage: 10,
      ), 12345);
      expect(AccountingCalculations.partnerShareByMode(
        mode: 'shares',
        distributable: 10000,
        partnerShares: 4.5,
        totalShares: 8.25,
        percentage: 0,
      ), 5454);
    });

    test('منتصف الليل مرفوض افتراضيًا ومسموح بإعداد صريح', () {
      final late = DateTime(2026, 1, 1, 23, 50);
      final early = DateTime(2026, 1, 1, 0, 10);
      expect(() => AccountingCalculations.minutesBetween(late, early), throwsArgumentError);
      expect(AccountingCalculations.minutesBetween(late, early, allowMidnightCrossing: true), 20);
    });

    test('له/عليه وفق صيغة الرصيد', () {
      expect(
        AccountingCalculations.beneficiaryBalance(
          opening: 1000,
          carried: 500,
          irrigationDue: 5000,
          advances: 500,
          paid: 3000,
          financialDieselCredit: 0,
        ),
        4000,
      );
      expect(AccountingCalculations.balanceLabel(4000), 'عليه 4000 ريال');
      expect(AccountingCalculations.balanceLabel(-2500), 'له 2500 ريال');
      expect(AccountingCalculations.balanceLabel(0), 'متوازن');
      // العامل/الشريك: الموجب = له (المحطة مدينة)، السالب = عليه.
      expect(AccountingCalculations.partyDueLabel(2800), 'له 2800 ريال');
      expect(AccountingCalculations.partyDueLabel(-300), 'عليه 300 ريال');
      expect(AccountingCalculations.partyDueLabel(0), 'متوازن');
    });

    test('حصة الشريك بالنسبة والأسهم', () {
      expect(AccountingCalculations.partnerShare(distributable: 100000, percentage: 25), 25000);
      expect(AccountingCalculations.partnerShareByMode(mode: 'shares', distributable: 100000, partnerShares: 2, totalShares: 8, percentage: 0), 25000);
    });
    test('تسوية فائض الاستحقاقات المباشرة توزع تناسبيًا ولا تعتمد على ترتيب القيود', () {
      final rows = [
        {'id': 11, 'amount': 100},
        {'id': 22, 'amount': 300},
        {'id': 33, 'amount': 600},
      ];
      final reductions = AccountingCalculations.proportionalReductions(
        target: 250,
        rows: rows,
      );
      expect(reductions, {11: 25, 22: 75, 33: 150});
      expect(reductions.values.fold<int>(0, (sum, value) => sum + value), 250);
      final reordered = AccountingCalculations.proportionalReductions(
        target: 250,
        rows: [rows[2], rows[0], rows[1]],
      );
      expect(reordered, reductions);
    });

    test('تسوية التناسب تضبط فرق التقريب وتمنع الخصم الزائد', () {
      final rows = [
        {'id': 9, 'amount': 1},
        {'id': 4, 'amount': 1},
        {'id': 7, 'amount': 1},
      ];
      final reductions = AccountingCalculations.proportionalReductions(
        target: 2,
        rows: rows,
      );
      expect(reductions, {9: 0, 4: 1, 7: 1});
      expect(reductions.values.fold<int>(0, (sum, value) => sum + value), 2);
      expect(
        () => AccountingCalculations.proportionalReductions(target: 4, rows: rows),
        throwsArgumentError,
      );
    });

    test('توزيع النسب والأسهم لا يتجاوز الربح المتاح ويرفض نسبًا فوق 100%', () {
      final amounts = AccountingCalculations.partnerDistributionAmounts(
        distributable: 100000,
        partners: [
          {'id': 1, 'ownership_mode': 'percentage', 'ownership_percentage': 20, 'shares_count': 0},
          {'id': 2, 'ownership_mode': 'percentage', 'ownership_percentage': 30, 'shares_count': 0},
          {'id': 3, 'ownership_mode': 'shares', 'ownership_percentage': 0, 'shares_count': 1},
          {'id': 4, 'ownership_mode': 'shares', 'ownership_percentage': 0, 'shares_count': 3},
        ],
      );
      expect(amounts[1], 20000);
      expect(amounts[2], 30000);
      expect(amounts[3], 12500);
      expect(amounts[4], 37500);
      expect(amounts.values.fold<int>(0, (sum, value) => sum + value), 100000);
      expect(
        () => AccountingCalculations.partnerDistributionAmounts(
          distributable: 100000,
          partners: [
            {'id': 1, 'ownership_mode': 'percentage', 'ownership_percentage': 70, 'shares_count': 0},
            {'id': 2, 'ownership_mode': 'percentage', 'ownership_percentage': 40, 'shares_count': 0},
          ],
        ),
        throwsArgumentError,
      );
    });
    test('توزيع أرباح الشركاء يدعم الحصص الكسرية مثل 1.5 و2.25 و4.5', () {
      expect(
        AccountingCalculations.partnerShareByMode(
          mode: 'shares',
          distributable: 10000,
          partnerShares: 1.5,
          totalShares: 8.25,
          percentage: 0,
        ),
        1818,
      );
      final amounts = AccountingCalculations.partnerDistributionAmounts(
        distributable: 10000,
        partners: [
          {'id': 1, 'ownership_mode': 'shares', 'ownership_percentage': 0, 'shares_count': 1.5},
          {'id': 2, 'ownership_mode': 'shares', 'ownership_percentage': 0, 'shares_count': 2.25},
          {'id': 3, 'ownership_mode': 'shares', 'ownership_percentage': 0, 'shares_count': 4.5},
        ],
      );
      expect(amounts[1], 1818);
      expect(amounts[2], 2727);
      expect(amounts[3], 5454);
      // التقريب لأسفل لكل شريك؛ لا يُمنح باقي التقريب تلقائيًا للشريك الأخير.
      expect(amounts.values.fold<int>(0, (sum, value) => sum + value), 9999);
    });

    test('التقريب بالأعداد الصحيحة: 23 دقيقة × 300 لأعلى = 115 وليس 116', () {
      final x = AccountingCalculations.equivalent(
        start: start,
        end: start.add(const Duration(minutes: 23)),
        hourlyRate: 300,
        rounding: 'up',
      );
      expect(x.totalAmount, 115);
    });

    test('خصم 5 دقائق يقلل المحاسبة إلى 55 دقيقة مع بقاء استهلاك الديزل 60 دقيقة', () {
      final x = AccountingCalculations.diesel(
        start: start,
        end: start.add(const Duration(minutes: 55)),
        hourlyWaterRate: 7000,
        litersPerHour: 2.5,
        dieselPrice: 0,
        cloudMinutes: 0,
        dieselRuntimeMinutes: 60,
      );
      expect(x.minutes, 55);
      expect(x.chargeableMinutes, 55);
      expect(x.waterAmount, 6417);
      expect(x.dieselLiters, closeTo(2.5, 1e-9));
    });

    test('divRound يطابق التقريب الكسري الدقيق', () {
      for (var m = 1; m < 600; m++) {
        for (final r in [100, 250, 300, 350, 450, 1200]) {
          final n = m * r;
          expect(AccountingCalculations.divRound(n, 60, 'up'), (n + 59) ~/ 60);
          expect(AccountingCalculations.divRound(n, 60, 'down'), n ~/ 60);
          expect(AccountingCalculations.divRound(n, 60, 'nearest'), (2 * n + 60) ~/ 120);
        }
      }
    });

    test('ديزل: الاستهلاك باللترات فقط دون أي تسعير أو خصم غيم', () {
      final x = AccountingCalculations.diesel(
        start: start,
        end: start.add(const Duration(minutes: 45)),
        hourlyWaterRate: 0,
        litersPerHour: 2.5,
        dieselPrice: 1000,
        cloudMinutes: 20,
      );
      expect(x.cloudMinutes, 0);
      expect(x.chargeableMinutes, 45);
      expect(x.dieselLiters, closeTo(1.875, 1e-9));
      expect(x.dieselAmount, 0);
      expect(x.totalAmount, 0);
    });
  });

  test('hybrid source pay combinations compute hour and percent components', () {
    expect(AccountingCalculations.workerIrrigationEntitlement(payType:'hourly',irrigationAmount:10000,hours:2,hourlyRate:500,percentageRate:5),1000);
    expect(AccountingCalculations.workerIrrigationEntitlement(payType:'percentage',irrigationAmount:10000,hours:2,hourlyRate:500,percentageRate:5),500);
    expect(AccountingCalculations.workerIrrigationEntitlement(payType:'hourly_percentage',irrigationAmount:10000,hours:2,hourlyRate:500,percentageRate:5),1500);
    expect(AccountingCalculations.workerIrrigationEntitlement(payType:'hourly_fixed',irrigationAmount:10000,hours:2,hourlyRate:500,percentageRate:5),1000);
    expect(AccountingCalculations.workerIrrigationEntitlement(payType:'percentage_fixed',irrigationAmount:10000,hours:2,hourlyRate:500,percentageRate:5),500);
    expect(AccountingCalculations.workerIrrigationEntitlement(payType:'hybrid_fixed',irrigationAmount:10000,hours:2,hourlyRate:500,percentageRate:5),0);
  });
}
