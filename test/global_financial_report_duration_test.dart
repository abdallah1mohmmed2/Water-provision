import 'package:flutter_test/flutter_test.dart';
import 'package:saqia_station/features/global_financial_report.dart';

void main() {
  group('GlobalFinancialReportService.hoursFromMinutes', () {
    test('formats fractional decimal hours as hours and minutes', () {
      expect(GlobalFinancialReportService.hoursFromMinutes(113), '1 ساعة و 53 دقيقة');
    });

    test('formats whole hours without a zero-minute suffix', () {
      expect(GlobalFinancialReportService.hoursFromMinutes(120), '2 ساعة و 0 دقيقة');
    });

    test('formats minutes below one hour', () {
      expect(GlobalFinancialReportService.hoursFromMinutes(45), '45 دقيقة');
    });

    test('formats zero duration', () {
      expect(GlobalFinancialReportService.hoursFromMinutes(0), '0 دقيقة');
    });

    test('preserves negative durations', () {
      expect(GlobalFinancialReportService.hoursFromMinutes(-65), '0 ساعة و 0 دقيقة');
    });
  });
}
