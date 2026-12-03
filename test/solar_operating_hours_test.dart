import 'package:flutter_test/flutter_test.dart';
import 'package:saqia_station/services/solar_operating_hours.dart';

void main() {
  group('solar source applicability', () {
    test('solar system and hybrid solar are enforced; diesel sources are not', () {
      expect(SolarOperatingHours.shouldEnforce(systemType: 'solar'), isTrue);
      expect(SolarOperatingHours.shouldEnforce(
        systemType: 'equivalent_hybrid', hybridSource: 'solar',
      ), isTrue);
      expect(SolarOperatingHours.shouldEnforce(
        systemType: 'equivalent_hybrid', hybridSource: 'diesel',
      ), isFalse);
      expect(SolarOperatingHours.shouldEnforce(systemType: 'diesel'), isFalse);
    });
  });

  group('solar operating window', () {
    test('defaults are 05:00 to 18:30 and parse valid values', () {
      expect(SolarOperatingHours.defaultSunrise, '05:00');
      expect(SolarOperatingHours.defaultSunset, '18:30');
      expect(SolarOperatingHours.minuteOfDay('05:00'), 300);
      expect(SolarOperatingHours.minuteOfDay('18:30'), 1110);
    });

    test('rejects invalid and reversed setting values', () {
      expect(SolarOperatingHours.validateWindow('05:00', '18:30'), isNull);
      expect(SolarOperatingHours.validateWindow('18:30', '05:00'), isNotNull);
      expect(SolarOperatingHours.validateWindow('25:00', '18:30'), isNotNull);
      expect(SolarOperatingHours.validateWindow('05:00', '05:00'), isNotNull);
    });

    test('allows solar irrigation at the exact configured boundaries', () {
      final start = DateTime(2026, 11, 30, 5);
      final end = DateTime(2026, 11, 30, 18, 30);
      expect(
        SolarOperatingHours.validateIrrigation(
          start: start,
          end: end,
          sunrise: '05:00',
          sunset: '18:30',
        ),
        isNull,
      );
    });

    test('rejects before sunrise and after sunset', () {
      expect(
        SolarOperatingHours.validateIrrigation(
          start: DateTime(2026, 11, 30, 4, 59),
          end: DateTime(2026, 11, 30, 6),
          sunrise: '05:00',
          sunset: '18:30',
        ),
        contains('قبل بداية التشغيل'),
      );
      expect(
        SolarOperatingHours.validateIrrigation(
          start: DateTime(2026, 11, 30, 18),
          end: DateTime(2026, 11, 30, 18, 31),
          sunrise: '05:00',
          sunset: '18:30',
        ),
        contains('بعد نهاية التشغيل'),
      );
    });

    test('rejects solar operations crossing midnight', () {
      expect(
        SolarOperatingHours.validateIrrigation(
          start: DateTime(2026, 11, 30, 17),
          end: DateTime(2026, 12, 1, 6),
          sunrise: '05:00',
          sunset: '18:30',
        ),
        contains('اليوم نفسه'),
      );
    });
  });
}
