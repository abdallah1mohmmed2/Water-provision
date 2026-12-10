import 'package:intl/intl.dart';

/// Formats personal-account statement dates without exposing stored clock time.
class PartyStatementDateFormat {
  static String format(Object? value) {
    final raw = '${value ?? ''}'.trim();
    if (raw.isEmpty) return '—';
    final parsed = DateTime.tryParse(raw) ?? DateTime.tryParse(raw.replaceFirst(' ', 'T'));
    if (parsed != null) return DateFormat('yyyy/MM/dd').format(parsed);
    final match = RegExp(r'^(\d{4})[-/](\d{1,2})[-/](\d{1,2})').firstMatch(raw);
    if (match != null) {
      final year = match.group(1)!;
      final month = match.group(2)!.padLeft(2, '0');
      final day = match.group(3)!.padLeft(2, '0');
      return '$year/$month/$day';
    }
    return raw.split(RegExp(r'[T ]')).first;
  }
}
