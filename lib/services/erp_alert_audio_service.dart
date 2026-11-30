import 'dart:io';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

/// Recorded ERP voice prompts, assembled from the MP3 clips supplied by the user.
class ErpAlertAudioService {
  ErpAlertAudioService._();

  static const MethodChannel _channel = MethodChannel('saqia/erp_alert_voice');
  static Future<bool> Function(List<String> clips)? playerForTesting;
  // Prevent startup and lifecycle-resume callbacks from racing on the first launch.
  static bool _welcomeAttemptInProgress = false;

  static Future<bool> play(List<String> clips, {bool? enabled}) async {
    if ((enabled ?? true) == false || clips.isEmpty) return false;
    try {
      final testPlayer = playerForTesting;
      if (testPlayer != null) return await testPlayer(clips);
      return (await _channel.invokeMethod<bool>('playAlertClips', {'clips': clips})) ?? false;
    } catch (_) {
      // Voice alerts are optional and must never block a form or accounting transaction.
      return false;
    }
  }

  /// MP3 number clips cover 1..99, hundreds, and thousands through 999,999.
  /// Large values use the Android Arabic TTS fallback segment (tts:<digits>).
  static List<String> numberClips(int value) {
    if (value <= 0) return const [];
    if (value > 999999) return ['tts:$value'];
    return _numberSequence(value);
  }

  static List<String> _under1000(int value) {
    if (value <= 0) return const [];
    if (value <= 99) return ['num_$value'];
    final result = <String>['hundred_${value ~/ 100}'];
    final remainder = value % 100;
    if (remainder > 0) result.add('num_$remainder');
    return result;
  }

  static List<String> _numberWithThousands(int value) {
    if (value <= 999) return _under1000(value);
    final thousands = value ~/ 1000;
    final remainder = value % 1000;
    final result = <String>[];
    if (thousands == 1) {
      result.add('thousand_1');
    } else if (thousands == 2) {
      result.add('thousand_2');
    } else {
      result.addAll(_under1000(thousands));
      result.add('thousand_unit');
    }
    if (remainder > 0) result.addAll(_under1000(remainder));
    return result;
  }

  static List<String> _numberSequence(int value) {
    if (value == 0) return const ['tts:0'];
    if (value < 0) return const [];
    return value <= 999 ? _under1000(value) : _numberWithThousands(value);
  }

  static List<String> dieselRemainingSequence(num liters) {
    if (liters <= 0) return const [];
    final number = liters % 1 == 0
        ? _numberSequence(liters.toInt())
        : ['tts:${liters.toStringAsFixed(1)}'];
    return ['diesel_rem_prefix', ...number, 'liter'];
  }

  static List<String> irrigationDurationSequence(int minutes) {
    if (minutes <= 0) return const [];
    final hours = minutes ~/ 60;
    final rest = minutes % 60;
    final clips = <String>['total_duration_prefix'];
    if (hours > 0) clips.addAll([..._numberSequence(hours), 'hour_unit']);
    if (rest > 0) clips.addAll([..._numberSequence(rest), 'minute_unit']);
    return clips;
  }

  static List<String> moneySequence({required bool receipt, required int amount}) {
    if (amount < 0) return const [];
    return [receipt ? 'receipt_prefix' : 'expense_prefix', ..._numberSequence(amount), 'riyal'];
  }

  static Future<bool> announceDieselRemaining(num liters, {bool? enabled}) =>
      play(dieselRemainingSequence(liters), enabled: enabled);

  static Future<bool> announceDuration(int minutes, {bool? enabled}) =>
      play(irrigationDurationSequence(minutes), enabled: enabled);

  static Future<bool> announceReceipt(int amount, {bool? enabled}) =>
      play(moneySequence(receipt: true, amount: amount), enabled: enabled);

  static Future<bool> announceDisbursement(int amount, {bool? enabled}) =>
      play(moneySequence(receipt: false, amount: amount), enabled: enabled);

  static Future<bool> announceExpense(int amount, {bool? enabled}) =>
      announceDisbursement(amount, enabled: enabled);

  static Future<bool> conflictOwner({bool? enabled}) =>
      play(const ['conflict_owner'], enabled: enabled);

  static Future<bool> endBeforeStart({bool? enabled}) =>
      play(const ['end_before_start'], enabled: enabled);

  static Future<bool> workerSalaryRequired({bool? enabled}) =>
      play(const ['worker_salary_required'], enabled: enabled);

  static Future<bool> partnerShareRequired({bool? enabled}) =>
      play(const ['partner_share_required'], enabled: enabled);

  static Future<bool> oilChangeAlert({bool? enabled}) =>
      play(const ['oil_change_alert'], enabled: enabled);

  /// Plays the promotional recording once per installation (not once per station).
  static Future<bool> welcomeOnce({bool? enabled}) async {
    if ((enabled ?? true) == false || _welcomeAttemptInProgress) return false;
    _welcomeAttemptInProgress = true;
    try {
      final marker = await _markerFile('welcome_promo_v2');
      if (await marker.exists()) return false;
      final played = await play(const ['welcome_promo'], enabled: enabled);
      if (played) await marker.writeAsString('played');
      return played;
    } catch (_) {
      return false;
    } finally {
      _welcomeAttemptInProgress = false;
    }
  }

  /// Prevent oil reminders from being repeated more often than every three hours.
  static bool isOilReminderDue(DateTime? last, DateTime current) {
    if (last == null) return true;
    // Clock rollback must not cause repeated reminders before the 3-hour interval.
    if (current.isBefore(last)) return false;
    return current.difference(last) >= const Duration(hours: 3);
  }

  static Future<bool> oilReminderDue({int? stationId, DateTime? now}) async {
    final marker = await _markerFile('oil_change_alert_last_at${stationId == null ? '' : '.$stationId'}');
    final lastText = await marker.exists() ? await marker.readAsString() : '';
    final last = DateTime.tryParse(lastText);
    return isOilReminderDue(last, now ?? DateTime.now());
  }

  static Future<void> markOilReminder({int? stationId, DateTime? now}) async {
    final marker = await _markerFile('oil_change_alert_last_at${stationId == null ? '' : '.$stationId'}');
    await marker.writeAsString((now ?? DateTime.now()).toIso8601String());
  }

  static Future<File> _markerFile(String name) async {
    final directory = await getApplicationSupportDirectory();
    final folder = Directory('${directory.path}/erp_alert_audio_state');
    if (!await folder.exists()) await folder.create(recursive: true);
    return File('${folder.path}/$name');
  }

  static void resetForTesting() {
    playerForTesting = null;
    _welcomeAttemptInProgress = false;
  }
}
