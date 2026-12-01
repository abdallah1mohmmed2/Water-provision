import 'dart:async';
import 'package:flutter/foundation.dart';
import '../services/audio_feedback_service.dart';
import 'app_clock.dart';

/// تفضيلات تُقرأ من جدول الإعدادات وتؤثر على الواجهة كلها:
/// اسم التطبيق، تقليل الحركة، النوافذ المنبثقة، التنبيهات الصوتية، ومصدر الوقت.
class AppPrefsData {
  final String appName, themeKey, themeMode;
  final bool reducedMotion, popup, sound;
  final bool irrigationTimeVoice, welcomeVoice, dieselAlertVoice, irrigationDurationVoice;
  final bool conflictOwnerVoice, endBeforeStartVoice, moneyVoice;
  final bool workerSalaryVoice, partnerShareVoice, oilChangeVoice;
  const AppPrefsData({
    this.appName = 'منظومة',
    this.themeKey = 'olive',
    this.themeMode = 'system',
    this.reducedMotion = false,
    this.popup = true,
    this.sound = true,
    this.irrigationTimeVoice = true,
    this.welcomeVoice = true,
    this.dieselAlertVoice = true,
    this.irrigationDurationVoice = true,
    this.conflictOwnerVoice = true,
    this.endBeforeStartVoice = true,
    this.moneyVoice = true,
    this.workerSalaryVoice = true,
    this.partnerShareVoice = true,
    this.oilChangeVoice = true,
  });
}

class AppPrefs {
  AppPrefs._();
  static final ValueNotifier<AppPrefsData> notifier =
      ValueNotifier(const AppPrefsData());
  static AppPrefsData get current => notifier.value;

  /// تُستدعى عند فتح التطبيق وبعد حفظ أي إعداد.
  static Future<void> apply(Map<String, String> s) async {
    final name = (s['app_name'] ?? '').trim();
    notifier.value = AppPrefsData(
      appName: name.isEmpty || name == 'ساقية لإدارة محطة ضخ مياه الري'
          ? const AppPrefsData().appName
          : name,
      themeKey: (s['theme_key'] ?? 'olive').trim(),
      themeMode: (s['theme_mode'] ?? 'system').trim(),
      reducedMotion: s['reduced_motion'] == 'true',
      popup: (s['popup_notifications'] ?? 'true') == 'true',
      sound: (s['sound_notifications'] ?? 'true') == 'true',
      irrigationTimeVoice: (s['irrigation_time_voice'] ?? 'true') == 'true',
      welcomeVoice: (s['welcome_voice'] ?? 'true') == 'true',
      dieselAlertVoice: (s['diesel_alert_voice'] ?? 'true') == 'true',
      irrigationDurationVoice: (s['irrigation_duration_voice'] ?? 'true') == 'true',
      conflictOwnerVoice: (s['conflict_owner_voice'] ?? 'true') == 'true',
      endBeforeStartVoice: (s['end_before_start_voice'] ?? 'true') == 'true',
      moneyVoice: (s['money_voice'] ?? 'true') == 'true',
      workerSalaryVoice: (s['worker_salary_voice'] ?? 'true') == 'true',
      partnerShareVoice: (s['partner_share_voice'] ?? 'true') == 'true',
      oilChangeVoice: (s['oil_change_voice'] ?? 'true') == 'true',
    );
    await AppClock.configure(
      source: s['time_source'] ?? 'device',
      serverUrl: s['server_url'],
    );
  }
}

class AppAlert {
  final String title, body;
  const AppAlert(this.title, this.body);
}

/// ناقل التنبيهات الداخلية: كل إشعار يُنشأ في التطبيق يمر من هنا، فيُشغَّل الصوت
/// (إن كان مفعّلًا) وتعرض الواجهة نافذة منبثقة (إن كانت مفعّلة).
class AppAlerts {
  AppAlerts._();
  static final StreamController<AppAlert> _c = StreamController.broadcast();
  static Stream<AppAlert> get stream => _c.stream;

  static void emit(String title, String body) {
    unawaited(AudioFeedbackService.play(
      AudioFeedbackEvent.notification,
      enabled: AppPrefs.current.sound,
    ));
    if (AppPrefs.current.popup && _c.hasListener) {
      _c.add(AppAlert(title, body));
    }
  }
}
