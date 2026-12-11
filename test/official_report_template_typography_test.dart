import 'package:flutter_test/flutter_test.dart';
import 'package:saqia_station/services/official_report_template.dart';

void main() {
  group('Official PDF typography baseline', () {
    test('matches the Global Financial Report table font size', () {
      expect(OfficialReportTemplate.standardTableFontSize, 11.5);
      expect(OfficialReportTemplate.standardTableVerticalPadding, 6.0);
    });

    test('enables the shared large-text style by default', () {
      expect(OfficialReportTemplate.standardLargeText, isTrue);
    });
  });
}
