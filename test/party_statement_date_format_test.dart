import 'package:flutter_test/flutter_test.dart';
import 'package:saqia_station/services/party_statement_date_format.dart';

void main() {
  group('PartyStatementDateFormat', () {
    test('removes clock time and keeps the complete date', () {
      expect(PartyStatementDateFormat.format('2026-12-10T17:31:42.000'), '2026/12/10');
      expect(PartyStatementDateFormat.format('2026-12-10 08:05:00'), '2026/12/10');
    });

    test('normalizes date-only values and pads month and day', () {
      expect(PartyStatementDateFormat.format('2026-2-3'), '2026/02/03');
      expect(PartyStatementDateFormat.format('2026/12/10'), '2026/12/10');
    });

    test('handles missing or malformed dates without showing a clock', () {
      expect(PartyStatementDateFormat.format(null), '—');
      expect(PartyStatementDateFormat.format(''), '—');
      expect(PartyStatementDateFormat.format('2026/12/10 17:30'), '2026/12/10');
    });
  });
}
