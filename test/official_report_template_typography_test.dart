import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:saqia_station/services/official_report_template.dart';

void main() {
  group('Official PDF typography baseline', () {
    test('decodes the station signature from portable SQLite setting data', () {
      final pngHeader = <int>[0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a];
      final encoded = base64Encode(pngHeader);
      expect(
        OfficialReportTemplate.decodeStoredManagerSignature(encoded),
        Uint8List.fromList(pngHeader),
      );
    });

    test('rejects corrupt embedded signature data instead of silently hiding it', () {
      expect(
        () => OfficialReportTemplate.decodeStoredManagerSignature(base64Encode([1, 2, 3])),
        throwsFormatException,
      );
    });

    test('matches the Global Financial Report table font size', () {
      expect(OfficialReportTemplate.standardTableFontSize, 11.5);
      expect(OfficialReportTemplate.standardTableVerticalPadding, 6.0);
    });

    test('enables the shared large-text style by default', () {
      expect(OfficialReportTemplate.standardLargeText, isTrue);
    });

    test('exposes compact partner statement card dimensions', () {
      expect(OfficialReportTemplate.compactSummaryCardHeight, 42.0);
      expect(OfficialReportTemplate.compactLargeSummaryCardHeight, 48.0);
      expect(OfficialReportTemplate.compactSummaryCardHeight, lessThan(60.0));
      expect(OfficialReportTemplate.compactLargeSummaryCardHeight, lessThan(76.0));
    });
  });
}
