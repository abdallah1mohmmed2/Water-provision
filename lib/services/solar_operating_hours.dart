/// Rules for the station's manually configured solar operating window.
class SolarOperatingHours {
  static const sunriseKey = 'solar_operating_sunrise';
  static const sunsetKey = 'solar_operating_sunset';
  static const defaultSunrise = '05:00';
  static const defaultSunset = '18:30';

  static DateTime parseTime(String value) {
    final match = RegExp(r'^(\d{2}):(d{2}).firstMatch(value.trim());
    if (match == null) throw FormatException('وقت التشغيل يجب أن يكون بصيغة HH:mm');
    final hour = int.parse(match.group(1)!);
    final minute = int.parse(match.group(2)!);
    if (hour > 23 || minute > 59) {
      throw FormatException('وقت التشغيل غير صالح');
    }
    return DateTime(2000, 1, 1, hour, minute);
  }

  static bool shouldEnforce({required String systemType, String? hybridSource}) =>
      systemType == 'solar' ||
      (systemType == 'equivalent_hybrid' && hybridSource == 'solar');

  static String formatTime(int hour, int minute) =>
      '${hour.toString().padLeft(2, '0')}:${minute.toString().padLeft(2, '0')}';

  static int minuteOfDay(String value) {
    final time = parseTime(value);
    return time.hour * 60 + time.minute;
  }

  /// Sunrise must precede sunset on the same calendar day.
  static String? validateWindow(String sunrise, String sunset) {
    try {
      if (minuteOfDay(sunrise) >= minuteOfDay(sunset)) {
        return 'وقت بداية التشغيل يجب أن يكون قبل وقت نهاية التشغيل في اليوم نفسه';
      }
    } on FormatException {
      return 'أدخل وقتًا صحيحًا بصيغة الساعة والدقيقة';
    }
    return null;
  }

  /// Both the irrigation start and its actual end must fit within the window.
  /// The billing minute discount is intentionally excluded from the end time.
  static String? validateIrrigation({
    required DateTime start,
    required DateTime end,
    required String sunrise,
    required String sunset,
  }) {
    final windowError = validateWindow(sunrise, sunset);
    if (windowError != null) return windowError;
    if (!end.isAfter(start)) return 'وقت نهاية السقاية يجب أن يكون بعد بدايتها';
    if (start.year != end.year || start.month != end.month || start.day != end.day) {
      return 'السقاية الشمسية يجب أن تنتهي في اليوم نفسه؛ لا يمكن تشغيل الشمس بعد الغروب';
    }
    final startMinute = start.hour * 60 + start.minute;
    final endMinute = end.hour * 60 + end.minute;
    if (startMinute < minuteOfDay(sunrise)) {
      return 'لا يمكن تسجيل سقاية شمسية قبل بداية التشغيل المحددة ($sunrise)';
    }
    if (endMinute > minuteOfDay(sunset)) {
      return 'لا يمكن تسجيل سقاية شمسية بعد نهاية التشغيل المحددة ($sunset)';
    }
    return null;
  }
}
).firstMatch(value.trim());
    if (match == null) throw FormatException('وقت التشغيل يجب أن يكون بصيغة HH:mm');
    final hour = int.parse(match.group(1)!);
    final minute = int.parse(match.group(2)!);
    if (hour > 23 || minute > 59) {
      throw FormatException('وقت التشغيل غير صالح');
    }
    return DateTime(2000, 1, 1, hour, minute);
  }

  static String formatTime(int hour, int minute) =>
      '${hour.toString().padLeft(2, '0')}:${minute.toString().padLeft(2, '0')}';

  static int minuteOfDay(String value) {
    final time = parseTime(value);
    return time.hour * 60 + time.minute;
  }

  /// Sunrise must precede sunset on the same calendar day.
  static String? validateWindow(String sunrise, String sunset) {
    try {
      if (minuteOfDay(sunrise) >= minuteOfDay(sunset)) {
        return 'وقت بداية التشغيل يجب أن يكون قبل وقت نهاية التشغيل في اليوم نفسه';
      }
    } on FormatException {
      return 'أدخل وقتًا صحيحًا بصيغة الساعة والدقيقة';
    }
    return null;
  }

  /// Both the irrigation start and its actual end must fit within the window.
  /// The billing minute discount is intentionally excluded from the end time.
  static String? validateIrrigation({
    required DateTime start,
    required DateTime end,
    required String sunrise,
    required String sunset,
  }) {
    final windowError = validateWindow(sunrise, sunset);
    if (windowError != null) return windowError;
    if (!end.isAfter(start)) return 'وقت نهاية السقاية يجب أن يكون بعد بدايتها';
    if (start.year != end.year || start.month != end.month || start.day != end.day) {
      return 'السقاية الشمسية يجب أن تنتهي في اليوم نفسه؛ لا يمكن تشغيل الشمس بعد الغروب';
    }
    final startMinute = start.hour * 60 + start.minute;
    final endMinute = end.hour * 60 + end.minute;
    if (startMinute < minuteOfDay(sunrise)) {
      return 'لا يمكن تسجيل سقاية شمسية قبل بداية التشغيل المحددة ($sunrise)';
    }
    if (endMinute > minuteOfDay(sunset)) {
      return 'لا يمكن تسجيل سقاية شمسية بعد نهاية التشغيل المحددة ($sunset)';
    }
    return null;
  }
}
