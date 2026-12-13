import 'package:flutter_test/flutter_test.dart';
import 'package:saqia_station/domain/accounting/party_activity_age.dart';

void main() {
  group('elapsedCalendarDaysSince', () {
    final today = DateTime(2026, 12, 10, 18, 30);

    test('counts calendar days and ignores time of day', () {
      expect(elapsedCalendarDaysSince('2026-12-10T02:00:00', today), 0);
      expect(elapsedCalendarDaysSince('2026-12-08T23:59:00', today), 2);
    });

    test('returns null for missing, invalid, or future dates', () {
      expect(elapsedCalendarDaysSince(null, today), isNull);
      expect(elapsedCalendarDaysSince('', today), isNull);
      expect(elapsedCalendarDaysSince('not-a-date', today), isNull);
      expect(elapsedCalendarDaysSince('2026-12-11', today), isNull);
    });
  });
}
