/// Returns elapsed calendar days since an activity date.
/// Future/invalid/missing dates are treated as unavailable, not negative ages.
int? elapsedCalendarDaysSince(Object? rawDate, DateTime today) {
  if (rawDate == null) return null;
  final parsed = rawDate is DateTime ? rawDate : DateTime.tryParse('$rawDate');
  if (parsed == null) return null;
  final activityDay = DateTime(parsed.year, parsed.month, parsed.day);
  final todayDay = DateTime(today.year, today.month, today.day);
  final difference = todayDay.difference(activityDay).inDays;
  return difference < 0 ? null : difference;
}
