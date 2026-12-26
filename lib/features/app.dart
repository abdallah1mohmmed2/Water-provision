import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:path_provider/path_provider.dart';
import '../services/beneficiary_irrigation_message_service.dart';
import 'party_quick_actions.dart';
import 'jerba_list_editor.dart';
import '../core/message_time.dart';
import '../services/irrigation_message_fuel_service.dart';
import '../core/party_diesel_rate.dart';
import 'party_diesel_rate_field.dart';
import '../services/diesel_report_columns.dart';
import 'party_diesel_balance.dart';
import 'party_list_summary_card.dart';
import '../core/diesel_quantity.dart';
import 'beneficiary_irrigation_menu.dart';
import '../domain/accounting/beneficiary_irrigation_actions.dart';
import 'diesel_delivery_page.dart';
import 'diesel_oil_page.dart';
import '../domain/maintenance/diesel_oil_service.dart';
import '../domain/maintenance/diesel_delivery_service.dart';
import 'beneficiary_statement_card.dart';
import '../services/party_statement_balance_display.dart';
import '../services/payment_method_balance.dart';
import '../domain/accounting/beneficiary_statement_totals.dart';
import '../domain/accounting/opening_balance_direction.dart';
import '../domain/accounting/party_activity_age.dart';
import '../domain/accounting/debt_report_totals.dart';
import '../domain/accounting/report_minute_pricing.dart';
import 'dart:async';
import 'auth/firebase_access_gate.dart';
import '../core/app_clock.dart';
import '../core/app_prefs.dart';
import '../services/audio_feedback_service.dart';
import '../services/erp_alert_audio_service.dart';
import '../services/irrigation_time_voice_service.dart';
import '../core/period_ranges.dart';
import 'package:flutter/services.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:pdf/pdf.dart';
import 'package:intl/intl.dart' hide TextDirection;
import 'package:flutter/material.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import '../core/theme.dart';
import '../core/permissions.dart';
import '../core/system_config.dart';
import '../data/repositories/repositories.dart';
import '../domain/accounting/calculations.dart';
import '../services/admin_service.dart';
import '../services/local_security_service.dart';
import '../services/backup_service.dart';
import '../services/personal_drive_backup_service.dart';
import '../services/automatic_drive_backup.dart';
import '../services/backup_encryption_service.dart';
import '../services/central_apps_script_backup_service.dart';
import '../services/station_backup_identity.dart';
import '../services/report_service.dart';
import '../services/partner_statement_pdf_rows.dart';
import 'global_financial_report.dart';
import '../services/automatic_irrigation_period.dart';
import '../services/solar_operating_hours.dart';
import '../services/report_file_name_service.dart';
import '../services/report_pdf_preview_service.dart';
import '../services/official_report_template.dart';
import '../services/device_notification_settings.dart';
import '../services/manual_message_service.dart';
import 'contact_phone_field.dart';
import '../services/sync_coordinator.dart';
import 'sync_connection_panel.dart';
import '../services/message_template_service.dart';
import 'general_accounts_page.dart';
import 'smart_queue_page.dart';
import 'reconciliation_page.dart';

const MethodChannel _floatingBubbleChannel = MethodChannel('saqia/floating_bubble');
const MethodChannel _appShortcutChannel = MethodChannel('saqia/app_shortcut');

Color get _blue => SaqiaTheme.accent(AppPrefs.current.themeKey);
Color get _cyan => SaqiaTheme.secondary(AppPrefs.current.themeKey);
Color get _purple => SaqiaTheme.secondary(AppPrefs.current.themeKey);
Color get _green => SaqiaTheme.reportPositive;

String money(Object? v) =>
    '${(v is num ? v : num.tryParse('$v') ?? 0).round()} ريال';

Widget _partyActivityAge(BuildContext context, String label, Object? rawDate) {
  final days = elapsedCalendarDaysSince(rawDate, AppClock.now());
  final isReceipt = label.contains('قبض');
  final value = days == null ? 'لا يوجد' : '$days يوم';
  final foreground = isReceipt
      ? const Color(0xFF075B3C)
      : const Color(0xFF124B7A);
  final background = isReceipt
      ? const Color(0xFFF0FBF5)
      : const Color(0xFFF1F8FF);
  final border = isReceipt
      ? const Color(0xFF8CCFA9)
      : const Color(0xFF9BCBF0);
  return Container(
    height: 28,
    padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
    decoration: BoxDecoration(
      color: background,
      border: Border.all(color: border, width: 0.9),
      borderRadius: BorderRadius.circular(8),
    ),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(
          isReceipt ? Icons.receipt_long_rounded : Icons.water_drop_rounded,
          size: 14,
          color: foreground,
        ),
        const SizedBox(width: 4),
        Text(
          '${isReceipt ? 'آخر قبض' : 'آخر سقاية'}: $value',
          style: TextStyle(
            fontSize: 11,
            height: 1,
            fontWeight: FontWeight.w700,
            color: foreground,
          ),
        ),
      ],
    ),
  );
}
Future<int> _messageBalanceForParty(
  StationRepository repository,
  String partyType,
  int id,
) async {
  final balance = switch (partyType) {
    'beneficiary' => await repository.accounting.beneficiaryBalance(id),
    'worker' => await repository.accounting.workerBalance(id),
    'partner' => await repository.accounting.partnerBalance(id),
    _ => const <String, int>{'balance': 0},
  };
  return (balance['balance'] as num?)?.round() ?? 0;
}

String _messageBalanceLabel(
  Object? raw, {
  required String partyType,
}) {
  final value = (raw as num?)?.round() ?? 0;
  if (value == 0) return 'متوازن (0 ريال)';
  final beneficiary = partyType == 'beneficiary';
  if (value > 0) {
    return beneficiary ? 'عليه $value ريال' : 'له $value ريال';
  }
  return beneficiary
      ? 'له ${value.abs()} ريال'
      : 'عليه ${value.abs()} ريال';
}

Future<String> _renderSavedMessageTemplate(
  StationRepository repository,
  String key,
  Map<String, Object?> values, {
  bool? dieselSourceSelected,
  String? partyType,
}) async {
  final savedSettings = await repository.settings();
  return MessageTemplateService.render(
    savedSettings[key],
    key,
    values,
    systemType: savedSettings['system_type'],
    dieselSourceSelected: dieselSourceSelected,
    partyType: partyType,
  );
}

String friendlyError(Object e) {
  if (e is ArgumentError && e.message != null) return '${e.message}';
  if (e is StateError) return e.message;
  final x = '$e';
  if (x.contains('carried_diesel_liters')) {
    return 'نسخة قاعدة البيانات قديمة. أعد فتح التطبيق ليتم تحديث قاعدة البيانات تلقائيًا.';
  }
  if (x.contains('UNIQUE')) return 'القيمة موجودة مسبقًا.';
  if (x.contains('FOREIGN KEY')) {
    return 'لا يمكن حفظ العملية لأن البيانات المرتبطة غير صحيحة.';
  }
  return x.replaceAll('DatabaseException', 'خطأ في قاعدة البيانات');
}

/// ينفّذ عملية كتابة ويعرض للمستخدم رسالة مفهومة عند الفشل بدل تمرير الاستثناء.
///هنا الخطا

Future<bool> runGuarded(
  BuildContext context,
  Future<void> Function() action,
) async {
  try {
    await action();
    await AudioFeedbackService.play(
      AudioFeedbackEvent.success,
      enabled: AppPrefs.current.sound,
    );
    return true;
  } catch (e) {
    await AudioFeedbackService.play(
      AudioFeedbackEvent.error,
      enabled: AppPrefs.current.sound,
    );
    if (context.mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(friendlyError(e))));
    }
    return false;
  }
}

/// نافذة تطلب سببًا (إلزاميًا) قبل عملية حساسة كالإلغاء أو الحذف. تعيد النص أو null عند التراجع.
Future<String?> askReason(
  BuildContext context,
  String title, {
  String? message,
  String confirmLabel = 'تأكيد',
}) async {
  final c = TextEditingController();
  final ok = await showDialog<bool>(
    context: context,
    builder: (_) => StatefulBuilder(
      builder: (d, s) => AlertDialog(
        title: Text(title),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (message != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: Text(message),
              ),
            TextField(
              controller: c,
              autofocus: true,
              onChanged: (_) => s(() {}),
              decoration: const InputDecoration(labelText: 'السبب *'),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(d, false),
            child: const Text('تراجع'),
          ),
          FilledButton(
            onPressed: c.text.trim().isEmpty
                ? null
                : () => Navigator.pop(d, true),
            child: Text(confirmLabel),
          ),
        ],
      ),
    ),
  );
  return ok == true ? c.text.trim() : null;
}

/// الصندوق تابع لطريقة الدفع: إن كان للطريقة صندوق مرتبط فهو المختار دائمًا.
int? cashboxForMethod(
  List<Map<String, Object?>> methods,
  List<Map<String, Object?>> cash,
  int? methodId,
  int? current,
) {
  for (final m in methods) {
    if (m['id'] == methodId && m['cashbox_id'] != null) {
      return (m['cashbox_id'] as num).toInt();
    }
  }
  if (current != null && cash.any((c) => c['id'] == current)) return current;
  return cash.isEmpty ? null : cash.first['id'] as int;
}

/// حقلا «طريقة الدفع» و«الصندوق» كقائمة واحدة متسقة: لا تُعرض قائمة صندوق مستقلة إن كان
/// للطريقة صندوق مرتبط (يظهر اسمه للقراءة فقط)، فلا يتباعد الصندوق عن حساب القيد.
List<Widget> methodCashboxFields({
  required List<Map<String, Object?>> methods,
  required List<Map<String, Object?>> cash,
  required int? method,
  required int? cb,
  required void Function(int? method, int? cashbox) onChanged,
}) {
  Map<String, Object?>? sel;
  for (final m in methods) {
    if (m['id'] == method) sel = m;
  }
  final linked = sel?['cashbox_id'] != null;
  return [
    DropdownButtonFormField<int>(
      initialValue: method,
      items: [
        for (final x in methods)
          DropdownMenuItem(value: x['id'] as int, child: Text('${x['name']}')),
      ],
      onChanged: (v) => onChanged(v, cashboxForMethod(methods, cash, v, cb)),
      decoration: const InputDecoration(labelText: 'طريقة الدفع'),
    ),
    if (linked)
      Padding(
        padding: const EdgeInsets.only(top: 8),
        child: InputDecorator(
          decoration: const InputDecoration(
            labelText: 'الصندوق (مرتبط بطريقة الدفع)',
          ),
          child: Text('${sel?['cashbox_name'] ?? cb}'),
        ),
      )
    else
      DropdownButtonFormField<int>(
        initialValue: cb,
        items: [
          for (final x in cash)
            DropdownMenuItem(
              value: x['id'] as int,
              child: Text('${x['name']}'),
            ),
        ],
        onChanged: (v) => onChanged(method, v),
        decoration: const InputDecoration(labelText: 'الصندوق'),
      ),
  ];
}

String ledgerAccountName(Object? code) => switch ('$code') {
  '1100' => 'بنك',
  '1120' => 'محفظة إلكترونية',
  _ => 'نقدي',
};

String systemName(String? v) => switch (v) {
  'diesel' => 'ديزل',
  'solar' => 'شمسي',
  'equivalent_hybrid' => 'النوع الثالث',
  _ => 'غير محدد',
};
String statusName(Object? v) => switch ('$v') {
  'waiting' => 'منتظر',
  'postponed' => 'مؤجل',
  'running' => 'قيد التشغيل',
  'completed' => 'مكتمل',
  'new' => 'جديد',
  'under_review' => 'قيد المراجعة',
  'scheduled' => 'مجدول',
  'accepted' => 'مقبول',
  'notified' => 'تم الإبلاغ',
  'cancelled' => 'ملغى',
  'posted' => 'مرحل',
  _ => movementName('$v'),
};
String movementName(String v) =>
    {
      'receipt': 'شراء/إضافة',
      'delivery': 'تسليم',
      'advance': 'سلفة',
      'consumption': 'استهلاك',
      'correction': 'تصحيح جرد',
      'opening_balance': 'رصيد افتتاحي',
    }[v] ??
    v;
String paymentTypeName(String v) =>
    {
      'cash': 'نقدي',
      'check': 'شيك',
      'bank_transfer': 'تحويل بنكي',
      'wallet': 'محفظة',
      'other': 'أخرى',
    }[v] ??
    v;
String settingDisplay(String k, String v) => switch (k) {
  'system_type' => systemName(v),
  'queue_type' =>
    v == 'circular'
        ? 'طابور دائري'
        : v == 'booking'
        ? 'نظام حجز'
        : v,
  'time_source' =>
    v == 'server'
        ? 'وقت الخادم'
        : v == 'device'
        ? 'وقت الجهاز'
        : v,
  'partial_hour' => v == 'true' ? 'نعم' : 'لا',
  'rounding' => switch (v) {
    'nearest' => 'التقريب إلى أقرب عدد صحيح',
    'up' => 'التقريب لأعلى',
    'down' => 'التقريب لأسفل',
    _ => v,
  },
  'manager_override_required' => v == 'true' ? 'نعم' : 'لا',
  'allow_midnight_crossing' => v == 'true' ? 'نعم' : 'لا',
  'sound_notifications' => v == 'true' ? 'نعم' : 'لا',
  'popup_notifications' => v == 'true' ? 'نعم' : 'لا',
  'reduced_motion' => v == 'true' ? 'نعم' : 'لا',
  'diesel_delivery_financial_credit' => v == 'true' ? 'نعم' : 'لا',
  'absence_policy' => switch (v) {
    'postpone' => 'نقل لآخر الدور',
    'cancel' => 'إزالة من الدور',
    'keep' || 'keep_order' => 'إبقاء الدور',
    _ => v,
  },
  'week_start' =>
    {
          'saturday': 'السبت',
          'sunday': 'الأحد',
          'monday': 'الاثنين',
          'tuesday': 'الثلاثاء',
          'wednesday': 'الأربعاء',
          'thursday': 'الخميس',
          'friday': 'الجمعة',
        }[v] ??
        v,
  _ => v,
};
String categoryName(String v) =>
    {
      'workers': 'عمال',
      'partners': 'شركاء',
      'fuel': 'وقود',
      'oil': 'زيت',
      'grease': 'شحم',
      'maintenance': 'صيانة',
      'parts': 'قطع غيار',
      'transport': 'نقل',
      'admin': 'إدارية',
      'other': 'أخرى',
    }[v] ??
    v;
String payTypeName(String v) =>
    {'fixed': 'راتب ثابت', 'hourly': 'بالساعة', 'percentage': 'نسبة'}[v] ?? v;
String _normalizeSearchText(Object? value) => '${value ?? ''}'
    .toLowerCase()
    .replaceAll(RegExp(r'[\u064B-\u065F\u0670\u0640]'), '')
    .replaceAll(RegExp(r'[أإآٱ]'), 'ا')
    .replaceAll('ى', 'ي')
    .replaceAll(RegExp(r'\s+'), ' ')
    .trim();

bool _matchesSearch(Object? value, String query) {
  final q = _normalizeSearchText(query);
  return q.isEmpty || _normalizeSearchText(value).contains(q);
}

String targetName(String v) =>
    {'beneficiary': 'مستفيد', 'worker': 'عامل', 'partner': 'شريك'}[v] ?? v;

class _NoTransitionBuilder extends PageTransitionsBuilder {
  const _NoTransitionBuilder();
  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) => child;
}

ThemeData _withMotion(ThemeData t, bool reduced) => reduced
    ? t.copyWith(
        pageTransitionsTheme: const PageTransitionsTheme(
          builders: {
            TargetPlatform.android: _NoTransitionBuilder(),
            TargetPlatform.iOS: _NoTransitionBuilder(),
            TargetPlatform.linux: _NoTransitionBuilder(),
            TargetPlatform.macOS: _NoTransitionBuilder(),
            TargetPlatform.windows: _NoTransitionBuilder(),
            TargetPlatform.fuchsia: _NoTransitionBuilder(),
          },
        ),
      )
    : t;

class SaqiaApp extends StatefulWidget {
  const SaqiaApp({super.key});
  @override
  State<SaqiaApp> createState() => _SaqiaAppState();
}

class _SaqiaAppState extends State<SaqiaApp> with WidgetsBindingObserver {
  Timer? _oilReminderTimer;
  bool _oilReminderCheckInProgress = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _loadPrefs();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _oilReminderTimer?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(ErpAlertAudioService.welcomeOnce(enabled: AppPrefs.current.sound && AppPrefs.current.welcomeVoice));
      unawaited(_checkOilReminder());
    }
  }

  /// يقرأ الإعدادات ثم يشغل الإعلان الترويجي مرة واحدة على الجهاز،
  /// ويتحقق من تنبيه الزيت أثناء وجود التطبيق نشطاً.
  Future<void> _loadPrefs() async {
    try {
      await AppPrefs.apply(await StationRepository().settings());
    } catch (_) {}
    if (!mounted) return;
    unawaited(ErpAlertAudioService.welcomeOnce(enabled: AppPrefs.current.sound && AppPrefs.current.welcomeVoice));
    unawaited(_checkOilReminder());
    _oilReminderTimer ??= Timer.periodic(
      const Duration(minutes: 15),
      (_) => unawaited(_checkOilReminder()),
    );
  }

  Future<void> _checkOilReminder() async {
    if (!AppPrefs.current.sound || !AppPrefs.current.oilChangeVoice || _oilReminderCheckInProgress) return;
    _oilReminderCheckInProgress = true;
    try {
      final repository = StationRepository();
      final settings = await repository.settings();
      final systemType = settings['system_type'] ?? 'diesel';
      if (systemType != 'diesel' && systemType != 'equivalent_hybrid') return;
      final stationId = await repository.accounting.currentStationId();
      final oil = await DieselOilService(repository.db).load(stationId);
      if (oil.state != 'warning' && oil.state != 'due') return;
      if (!await ErpAlertAudioService.oilReminderDue(stationId: stationId)) return;
      if (await ErpAlertAudioService.oilChangeAlert(enabled: AppPrefs.current.sound && AppPrefs.current.oilChangeVoice)) {
        await ErpAlertAudioService.markOilReminder(stationId: stationId);
      }
    } catch (_) {
      // Oil reminder remains optional; never block app startup or business screens.
    } finally {
      _oilReminderCheckInProgress = false;
    }
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<AppPrefsData>(
    valueListenable: AppPrefs.notifier,
    builder: (_, p, __) => MaterialApp(
      navigatorKey: ReportFileNameService.navigatorKey,
      debugShowCheckedModeBanner: false,
      locale: const Locale('ar'),
      supportedLocales: const [Locale('ar')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      title: p.appName,
      theme: _withMotion(SaqiaTheme.light(themeKey: p.themeKey), p.reducedMotion),
      darkTheme: _withMotion(SaqiaTheme.dark(themeKey: p.themeKey), p.reducedMotion),
      themeMode: switch (p.themeMode) {
        'light' => ThemeMode.light,
        'dark' => ThemeMode.dark,
        _ => ThemeMode.system,
      },
      builder: (ctx, child) => MediaQuery(
        data: MediaQuery.of(ctx).copyWith(disableAnimations: p.reducedMotion),
        child: FirebaseAccessGate(child: child ?? const SizedBox.shrink()),
      ),
      home: const AdminLoginPage(),
    ),
  );
}

/// شاشة القفل المحلية: لا تطلب كلمة مرور الحساب، بل رمز الجهاز أو البصمة.
class AdminLoginPage extends StatefulWidget {
  const AdminLoginPage({super.key});
  @override
  State<AdminLoginPage> createState() => _LocalSecurityGateState();
}

class _LocalSecurityGateState extends State<AdminLoginPage> {
  final pin = TextEditingController();
  bool loading = true;
  bool busy = false;
  bool needsSetup = false;
  bool biometric = false;
  bool biometricAvailable = false;
  String? error;
  Map<String, Object?>? user;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    pin.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final security = LocalSecurityService.instance;
      final configured = await security.hasPin();
      final bio = await security.biometricEnabled();
      final bioAvailable = await security.biometricAvailable();
      final allUsers = await AdminService().users();
      final activeUsers = allUsers.where((x) => (x['active'] as num?)?.toInt() == 1).toList();
      activeUsers.sort((a, b) {
        final aManager = a['role'] == 'manager' ? 0 : 1;
        final bManager = b['role'] == 'manager' ? 0 : 1;
        return aManager.compareTo(bManager);
      });
      if (!mounted) return;
      setState(() {
        needsSetup = !configured;
        biometric = bio && bioAvailable;
        biometricAvailable = bioAvailable;
        user = activeUsers.isEmpty ? null : activeUsers.first;
        loading = false;
        if (activeUsers.isEmpty) error = 'لا يوجد مستخدم نشط. فعّل حسابًا من قاعدة بيانات المحطة أولاً.';
      });

      // اعرض مطالبة البصمة تلقائيًا عند فتح التطبيق إذا كانت مفعّلة ومهيأة.
      // لا تبدأ المصادقة أثناء الإعداد الأولي أو عند عدم توفر البصمة.
      if (configured && bio && bioAvailable && activeUsers.isNotEmpty && mounted) {
        await Future<void>.delayed(const Duration(milliseconds: 300));
        if (mounted) await _verifyBiometric();
      }
    } catch (e) {
      if (mounted) setState(() { loading = false; error = friendlyError(e); });
    }
  }

  Future<void> _unlocked() async {
    try {
      await SyncCoordinator.instance.resume();
    } catch (_) {
      // A sync outage must never block local station access.
    }
    if (user == null) {
      setState(() => error = 'تعذر تحديد مستخدم نشط لفتح المحطة.');
      return;
    }
    setState(() => busy = true);
    try {
      final settings = await StationRepository().settings();
      final destination = settings['initial_setup_completed'] == 'true'
          ? AdminShell(role: '${user!['role']}', userName: '${user!['name']}', userId: (user!['id'] as num).toInt())
          : InitialSetupPage(role: '${user!['role']}', userName: '${user!['name']}', userId: (user!['id'] as num).toInt());
      if (!mounted) return;
      Navigator.pushReplacement(context, MaterialPageRoute(builder: (_) => destination));
    } catch (e) {
      if (mounted) setState(() => error = friendlyError(e));
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _verifyPin() async {
    if (busy) return;
    setState(() { busy = true; error = null; });
    try {
      if (await LocalSecurityService.instance.verifyPin(pin.text)) {
        await _unlocked();
      } else if (mounted) {
        setState(() => error = 'رمز التأمين غير صحيح');
      }
    } catch (e) {
      if (mounted) setState(() => error = friendlyError(e));
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _verifyBiometric() async {
    if (busy) return;
    setState(() { busy = true; error = null; });
    final ok = await LocalSecurityService.instance.authenticateBiometric();
    if (!mounted) return;
    if (ok) {
      await _unlocked();
    } else {
      setState(() => error = 'لم يتم التحقق بالبصمة. استخدم رمز التأمين.');
    }
    if (mounted) setState(() => busy = false);
  }

  @override
  Widget build(BuildContext c) {
    if (loading) return const Scaffold(body: Center(child: CircularProgressIndicator()));
    if (needsSetup) {
      return SecuritySettingsPage(firstTime: true, onSaved: _load);
    }
    return Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(
        body: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 440),
              child: Card(
                child: Padding(
                  padding: const EdgeInsets.all(28),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 82, height: 82,
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(26),
                          gradient: LinearGradient(colors: [SaqiaTheme.accent(AppPrefs.current.themeKey), SaqiaTheme.accent(AppPrefs.current.themeKey).withValues(alpha: .72)]),
                        ),
                        child: const Icon(Icons.shield_rounded, size: 44, color: Colors.white),
                      ),
                      const SizedBox(height: 18),
                      Text(AppPrefs.current.appName, textAlign: TextAlign.center,
                        style: const TextStyle(fontSize: 24, fontWeight: FontWeight.w800)),
                      const SizedBox(height: 8),
                      const Text('تأمين محلي للجهاز', style: TextStyle(fontWeight: FontWeight.w700)),
                      const SizedBox(height: 22),
                      TextField(
                        controller: pin,
                        keyboardType: TextInputType.number,
                        obscureText: true,
                        maxLength: 8,
                        onSubmitted: (_) => _verifyPin(),
                        decoration: const InputDecoration(
                          labelText: 'رمز التأمين الرقمي',
                          prefixIcon: Icon(Icons.pin_outlined),
                          border: OutlineInputBorder(),
                          counterText: '',
                        ),
                      ),
                      if (error != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 12),
                          child: Text(error!, style: TextStyle(color: Theme.of(c).colorScheme.error)),
                        ),
                      const SizedBox(height: 16),
                      SizedBox(
                        width: double.infinity,
                        child: FilledButton.icon(
                          onPressed: busy ? null : _verifyPin,
                          icon: const Icon(Icons.lock_open_rounded),
                          label: Text(busy ? 'جارٍ التحقق…' : 'فتح التطبيق'),
                        ),
                      ),
                      if (biometric && biometricAvailable) ...[
                        const SizedBox(height: 10),
                        SizedBox(
                          width: double.infinity,
                          child: OutlinedButton.icon(
                            onPressed: busy ? null : _verifyBiometric,
                            icon: const Icon(Icons.fingerprint_rounded),
                            label: const Text('فتح بالبصمة'),
                          ),
                        ),
                      ],
                      const SizedBox(height: 8),
                      TextButton.icon(
                        onPressed: () => Navigator.push(c, MaterialPageRoute(
                          builder: (_) => const SecuritySettingsPage(firstTime: false),
                        )).then((_) => _load()),
                        icon: const Icon(Icons.settings_outlined),
                        label: const Text('إعدادات التأمين'),
                      ),
                      const SizedBox(height: 4),
                      Text('يُحفظ رمز التأمين محليًا على هذا الجهاز ولا يُرسل إلى الخادم.',
                        textAlign: TextAlign.center,
                        style: TextStyle(fontSize: 11, color: Theme.of(c).colorScheme.onSurfaceVariant)),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// إعداد رمز PIN والبصمة محليًا. يتطلب رمز PIN كوسيلة احتياطية حتى عند تفعيل البصمة.
class SecuritySettingsPage extends StatefulWidget {
  final bool firstTime;
  final Future<void> Function()? onSaved;
  const SecuritySettingsPage({super.key, required this.firstTime, this.onSaved});
  @override
  State<SecuritySettingsPage> createState() => _SecuritySettingsPageState();
}

class _SecuritySettingsPageState extends State<SecuritySettingsPage> {
  final currentPin = TextEditingController();
  final newPin = TextEditingController();
  final confirmPin = TextEditingController();
  bool bioAvailable = false;
  bool bioEnabled = false;
  bool loading = true;
  bool saving = false;
  String? error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    currentPin.dispose();
    newPin.dispose();
    confirmPin.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final service = LocalSecurityService.instance;
    final available = await service.biometricAvailable();
    final enabled = await service.biometricEnabled();
    if (mounted) setState(() { bioAvailable = available; bioEnabled = enabled && available; loading = false; });
  }

  Future<void> _save() async {
    if (saving) return;
    final changingPin = newPin.text.isNotEmpty || confirmPin.text.isNotEmpty;
    if (widget.firstTime && newPin.text.isEmpty) {
      setState(() => error = 'أنشئ رمز تأمين رقميًا أولاً، ويمكنك تفعيل البصمة كخيار إضافي.');
      return;
    }
    if (changingPin) {
      if (!RegExp(r'^\d{4,8}$').hasMatch(newPin.text)) {
        setState(() => error = 'رمز التأمين يجب أن يتكون من 4 إلى 8 أرقام.');
        return;
      }
      if (newPin.text != confirmPin.text) {
        setState(() => error = 'رمزا التأمين غير متطابقين.');
        return;
      }
    }
    setState(() { saving = true; error = null; });
    try {
      final service = LocalSecurityService.instance;
      if (!widget.firstTime) {
        if (currentPin.text.isEmpty || !await service.verifyPin(currentPin.text)) {
          setState(() => error = 'أدخل رمز التأمين الحالي الصحيح لإجراء التغييرات.');
          return;
        }
      }
      if (changingPin) await service.setPin(newPin.text);
      if (bioEnabled && !bioAvailable) {
        throw StateError('البصمة غير متاحة على هذا الجهاز. استخدم رمز التأمين.');
      }
      await service.setBiometricEnabled(bioEnabled);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('تم حفظ إعدادات التأمين محليًا على الجهاز.')),
      );
      if (widget.onSaved != null) {
        await widget.onSaved!();
      } else {
        Navigator.pop(context, true);
      }
    } catch (e) {
      if (mounted) setState(() => error = friendlyError(e));
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    if (loading) return const Scaffold(body: Center(child: CircularProgressIndicator()));
    return Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(
        appBar: AppBar(title: const Text('شاشة تأمين التطبيق')),
        body: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(20),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 520),
              child: Card(
                child: Padding(
                  padding: const EdgeInsets.all(22),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      const Icon(Icons.security_rounded, size: 48),
                      const SizedBox(height: 10),
                      Text(widget.firstTime ? 'إنشاء تأمين محلي' : 'إدارة التأمين المحلي',
                        textAlign: TextAlign.center,
                        style: const TextStyle(fontSize: 21, fontWeight: FontWeight.w800)),
                      const SizedBox(height: 8),
                      const Text('كلمة مرور الحساب لم تعد مطلوبة. أنشئ رمزًا رقميًا من 4 إلى 8 أرقام، ويمكنك استخدام البصمة بدلًا منه عند توفرها.',
                        textAlign: TextAlign.center),
                      if (!widget.firstTime) ...[
                        const SizedBox(height: 20),
                        TextField(
                          controller: currentPin,
                          keyboardType: TextInputType.number,
                          obscureText: true,
                          decoration: const InputDecoration(labelText: 'رمز التأمين الحالي', prefixIcon: Icon(Icons.lock_outline), border: OutlineInputBorder()),
                        ),
                      ],
                      const SizedBox(height: 14),
                      TextField(
                        controller: newPin,
                        keyboardType: TextInputType.number,
                        obscureText: true,
                        maxLength: 8,
                        decoration: InputDecoration(
                          labelText: widget.firstTime ? 'رمز التأمين الجديد (4–8 أرقام)' : 'رمز جديد (اتركه فارغًا للإبقاء على الحالي)',
                          prefixIcon: const Icon(Icons.pin_outlined),
                          border: const OutlineInputBorder(),
                          counterText: '',
                        ),
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        controller: confirmPin,
                        keyboardType: TextInputType.number,
                        obscureText: true,
                        maxLength: 8,
                        decoration: const InputDecoration(labelText: 'تأكيد الرمز الجديد', prefixIcon: Icon(Icons.check_circle_outline), border: OutlineInputBorder(), counterText: ''),
                      ),
                      const SizedBox(height: 12),
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        value: bioEnabled && bioAvailable,
                        onChanged: bioAvailable ? (v) => setState(() => bioEnabled = v) : null,
                        secondary: const Icon(Icons.fingerprint_rounded),
                        title: const Text('السماح بفتح التطبيق بالبصمة'),
                        subtitle: Text(bioAvailable
                          ? 'ستبقى أرقام PIN متاحة كوسيلة احتياطية.'
                          : 'لا تتوفر بصمة مدعومة أو لم تُسجّل بصمة في إعدادات الجهاز.'),
                      ),
                      if (error != null) ...[
                        const SizedBox(height: 10),
                        Text(error!, style: TextStyle(color: theme.colorScheme.error)),
                      ],
                      const SizedBox(height: 18),
                      FilledButton.icon(
                        onPressed: saving ? null : _save,
                        icon: saving ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)) : const Icon(Icons.save_rounded),
                        label: Text(saving ? 'جارٍ الحفظ…' : 'حفظ إعدادات التأمين'),
                      ),
                      const SizedBox(height: 8),
                      Text('التأمين محلي على هذا الجهاز. لا يحمي نسخة قاعدة البيانات إذا نُسخت خارج الجهاز، ولا يغني عن قفل الهاتف.',
                        textAlign: TextAlign.center,
                        style: TextStyle(fontSize: 11, color: theme.colorScheme.onSurfaceVariant)),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class InitialSetupPage extends StatefulWidget {
  final String role,userName; final int userId;
  const InitialSetupPage({required this.role,required this.userName,required this.userId,super.key});
  @override State<InitialSetupPage> createState()=>_InitialSetupState();
}
class _InitialSetupState extends State<InitialSetupPage>{
  final repo=StationRepository();
  late final TextEditingController stationName,currency;
  final solarRate=TextEditingController();
  final dieselRate=TextEditingController();
  final dieselConsumption=TextEditingController();
  final oilInterval=TextEditingController();
  final oilWarning=TextEditingController();
  final oilElapsed=TextEditingController(text:'0');
  List<Map<String,Object?>> pumps=[];
  String type='diesel',timeSource='device';
  int? pumpId;
  bool loading=true,saving=false;
  String? error;
  bool get needsOil=>type=='diesel'||type=='equivalent_hybrid';
  @override void initState(){super.initState();stationName=TextEditingController();currency=TextEditingController(text:'YER');_load();}
  @override void dispose(){for(final c in [stationName,currency,solarRate,dieselRate,dieselConsumption,oilInterval,oilWarning,oilElapsed]){c.dispose();}super.dispose();}
  Future<void> _load()async{try{final set=await repo.settings();final ps=await repo.db.query('pumps',where:'active=1',orderBy:'id');if(mounted)setState((){stationName.text=set['station_name']??'';currency.text=set['currency']??'YER';type=set['system_type']??'diesel';timeSource=set['time_source']??'device';solarRate.text=set['solar_hourly_rate']??'0';dieselRate.text=set[type=='diesel'?'diesel_hourly_water_rate':'hybrid_diesel_hourly_rate']??'0';dieselConsumption.text=set['diesel_liters_per_hour']??'0';pumps=ps;loading=false;});}catch(e){if(mounted)setState((){error=friendlyError(e);loading=false;});}}
  List<Map<String,Object?>> get compatiblePumps=>pumps.where((p)=>'${p['system_type']}'==type).toList();
  int _minutesFromHours(TextEditingController c,String label,{bool allowZero=true}){final n=double.tryParse(c.text.trim());if(n==null||!n.isFinite||n<0||(!allowZero&&n==0)||n>1000000)throw ArgumentError('أدخل $label صحيحاً بالساعات');return (n*60).round();}
  int _rate(TextEditingController c,String label){final v=int.tryParse(c.text.trim());if(v==null||v<0||v>1000000)throw ArgumentError('أدخل $label صحيحاً بين صفر ومليون');return v;}
  double _liters(){final v=double.tryParse(dieselConsumption.text.trim());if(v==null||!v.isFinite||v<0||v>1000000)throw ArgumentError('أدخل استهلاك الديزل لكل ساعة صحيحاً');return v;}
  Future<void> _finish()async{
    if(stationName.text.trim().isEmpty){setState(()=>error='اكتب اسم المحطة أولاً');return;}
    if(currency.text.trim().isEmpty){setState(()=>error='حدد العملة المستخدمة');return;}
    if(compatiblePumps.isNotEmpty&&pumpId==null){setState(()=>error='اختر المضخة الأساسية للمنظومة');return;}
    setState(()=>saving=true);
    try{
      final solar=_rate(solarRate,'سعر الساعة الشمسي');
      final diesel=_rate(dieselRate,'سعر الساعة ديزل');
      final liters=_liters();
      final interval=needsOil?_minutesFromHours(oilInterval,'مدة تغيير الزيت',allowZero:false):0;
      final warning=needsOil?_minutesFromHours(oilWarning,'التنبيه قبل تغيير الزيت'):0;
      final elapsed=needsOil?_minutesFromHours(oilElapsed,'الساعات منذ آخر تغيير زيت'):0;
      if(needsOil&&warning>=interval)throw ArgumentError('يجب أن يكون التنبيه قبل الموعد أقل من مدة تغيير الزيت');
      await repo.setSetting('station_name',stationName.text.trim());
      await repo.setSetting('currency',currency.text.trim().toUpperCase());
      await repo.setSetting('time_source',timeSource);
      await repo.setSystemType(type);
      if(type=='solar'||type=='equivalent_hybrid')await repo.setSetting('solar_hourly_rate','$solar');
      if(type=='diesel')await repo.setSetting('diesel_hourly_water_rate','$diesel');
      if(type=='equivalent_hybrid')await repo.setSetting('hybrid_diesel_hourly_rate','$diesel');
      if(type=='diesel'||type=='equivalent_hybrid')await repo.setSetting('diesel_liters_per_hour','$liters');
      if(pumpId!=null)await repo.selectPump(pumpId!);
      if(needsOil){
        final station=await repo.accounting.currentStationId();
        await DieselOilService(repo.db).configure(station:station,user:widget.userId,interval:interval,warning:warning,initial:elapsed);
      }
      await repo.setSetting('initial_setup_completed','true');
      await AppPrefs.apply(await repo.settings());
      if(!mounted)return;
      Navigator.pushReplacement(context,MaterialPageRoute(builder:(_)=>AdminShell(role:widget.role,userName:widget.userName,userId:widget.userId)));
    }catch(e){if(mounted)setState(()=>error=friendlyError(e));}
    finally{if(mounted)setState(()=>saving=false);}
  }
  Widget _typeCard(String value,String title,String subtitle,IconData icon,Color color){
    final selected=type==value;
    return InkWell(
      onTap:()=>setState((){type=value;pumpId=null;}),
      borderRadius:BorderRadius.circular(20),
      child:AnimatedContainer(
        duration:const Duration(milliseconds:180),
        padding:const EdgeInsets.all(15),
        decoration:BoxDecoration(
          color:selected?color.withValues(alpha:.1):_reportSurface,
          borderRadius:BorderRadius.circular(20),
          border:Border.all(color:selected?color:_reportLine,width:selected?2:1),
        ),
        child:Row(children:[
          Container(
            width:45,height:45,
            decoration:BoxDecoration(color:selected?color:color.withValues(alpha:.1),borderRadius:BorderRadius.circular(14)),
            child:Icon(icon,color:selected?Colors.white:color),
          ),
          const SizedBox(width:11),
          Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
            Text(title,style:TextStyle(color:_reportInk,fontWeight:FontWeight.w900,fontSize:15)),
            const SizedBox(height:4),
            Text(subtitle,style:TextStyle(color:_reportInk.withValues(alpha:.58),fontSize:10)),
          ])),
          Icon(selected?Icons.radio_button_checked_rounded:Icons.radio_button_unchecked_rounded,color:selected?color:_reportInk.withValues(alpha:.28)),
        ]),
      ),
    );
  }
  Widget _sectionTitle(String title,String sub,IconData icon)=>Padding(padding:EdgeInsets.only(bottom:10),child:Row(children:[Container(width:36,height:36,decoration:BoxDecoration(color:_reportCream,borderRadius:BorderRadius.circular(11)),child:Icon(icon,color:_reportOliveDark,size:19)),SizedBox(width:9),Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text(title,style:TextStyle(color:_reportInk,fontWeight:FontWeight.w900,fontSize:16)),Text(sub,style:TextStyle(color:_reportInk.withValues(alpha:.55),fontSize:10))])]));
  Widget _field(TextEditingController c,String label,{IconData? icon,String suffix=' ريال',bool decimal=false})=>TextField(controller:c,keyboardType:TextInputType.numberWithOptions(decimal:decimal),decoration:InputDecoration(labelText:label,prefixIcon:icon==null?null:Icon(icon),suffixText:suffix,border:OutlineInputBorder()));
  @override Widget build(BuildContext context){
    final ps=compatiblePumps;
    return Directionality(textDirection:TextDirection.rtl,child:Scaffold(backgroundColor:_reportCream,body:loading?Center(child:CircularProgressIndicator()):SafeArea(child:ListView(padding:EdgeInsets.fromLTRB(20,18,20,28),children:[
      Container(padding:EdgeInsets.all(22),decoration:BoxDecoration(gradient:LinearGradient(colors:[_reportOliveDark,_reportOlive]),borderRadius:BorderRadius.circular(29),boxShadow:[BoxShadow(color:_reportOlive.withValues(alpha:.18),blurRadius:18,offset:Offset(0,8))]),child:Row(children:[Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text('مرحباً ${widget.userName}',style:TextStyle(color:Colors.white.withValues(alpha:.75),fontSize:12)),SizedBox(height:7),Text('لنجهّز محطتك معاً',style:TextStyle(color:Colors.white,fontSize:25,fontWeight:FontWeight.w900)),SizedBox(height:8),Text('اختر المنظومة والإعدادات الأساسية مرة واحدة، وسنخصّص لك التطبيق تلقائياً.',style:TextStyle(color:Colors.white.withValues(alpha:.84),fontSize:11,height:1.5))])),Container(width:62,height:62,decoration:BoxDecoration(color:_reportSurface.withValues(alpha:.14),borderRadius:BorderRadius.circular(21)),child:Icon(Icons.water_drop_rounded,color:Colors.white,size:34))])),
      SizedBox(height:18),
      Container(padding:EdgeInsets.all(17),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(23),border:Border.all(color:_reportLine)),child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[_sectionTitle('اختر منظومة المحطة','ستظهر لك الواجهات والتقارير المناسبة فقط',Icons.tune_rounded),_typeCard('diesel','منظومة الديزل','خزان ووقود وتنبيهات استهلاك',Icons.local_gas_station_rounded,_reportOrange),SizedBox(height:9),_typeCard('solar','المنظومة الشمسية','سقي شمسي وتسعير وتشغيل',Icons.wb_sunny_rounded,_reportGreen),SizedBox(height:9),_typeCard('equivalent_hybrid','النوع الثالث','منظومة مخصصة بإعداداتها الخاصة',Icons.bolt_rounded,_reportOliveDark)])),
      SizedBox(height:14),
      Container(padding:EdgeInsets.all(17),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(23),border:Border.all(color:_reportLine)),child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
        _sectionTitle('بيانات المحطة','معلومات تظهر في الواجهات والتقارير',Icons.storefront_rounded),
        TextField(controller:stationName,decoration:InputDecoration(labelText:'اسم المحطة',prefixIcon:Icon(Icons.storefront_outlined),border:OutlineInputBorder())),
        SizedBox(height:10),TextField(controller:currency,decoration:InputDecoration(labelText:'العملة',prefixIcon:Icon(Icons.currency_exchange_rounded),border:OutlineInputBorder()),textCapitalization:TextCapitalization.characters),
        SizedBox(height:10),DropdownButtonFormField<String>(initialValue:timeSource,items:const[DropdownMenuItem(value:'device',child:Text('وقت الجهاز')),DropdownMenuItem(value:'server',child:Text('وقت الخادم'))],onChanged:(v)=>setState(()=>timeSource=v??'device'),decoration:InputDecoration(labelText:'مصدر الوقت',prefixIcon:Icon(Icons.access_time_rounded),border:OutlineInputBorder()))
      ])),
      SizedBox(height:14),
      Container(padding:EdgeInsets.all(17),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(23),border:Border.all(color:_reportLine)),child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
        _sectionTitle('التسعير واستهلاك الديزل','تظهر الحقول حسب نوع المنظومة المحدد',Icons.price_change_rounded),
        if(type=='solar'||type=='equivalent_hybrid')_field(solarRate,'سعر الساعة الشمسي',icon:Icons.wb_sunny_rounded),
        if(type=='diesel'||type=='equivalent_hybrid')_field(dieselRate,'سعر الساعة ديزل',icon:Icons.local_gas_station_rounded),
        if(type=='diesel'||type=='equivalent_hybrid')Padding(padding:EdgeInsets.only(top:10),child:_field(dieselConsumption,'استهلاك الديزل لكل ساعة',icon:Icons.oil_barrel_rounded,suffix:' لتر/ساعة',decimal:true))
      ])),
      if(needsOil)SizedBox(height:14),
      if(needsOil)Container(padding:EdgeInsets.all(17),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(23),border:Border.all(color:_reportLine)),child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
        _sectionTitle('إعداد موعد تغيير الزيت','يتم ضبطه مرة واحدة عند إعداد المحطة',Icons.oil_barrel_rounded),
        _field(oilInterval,'تغيير الزيت كل مدة',icon:Icons.schedule_rounded,suffix:' ساعة'),
        SizedBox(height:10),_field(oilWarning,'التنبيه قبل الموعد ب',icon:Icons.notifications_active_rounded,suffix:' ساعة'),
        SizedBox(height:10),_field(oilElapsed,'الساعات التي مرت منذ آخر تغيير زيت',icon:Icons.history_rounded,suffix:' ساعة')
      ])),
      SizedBox(height:14),
      Container(padding:EdgeInsets.all(17),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(23),border:Border.all(color:_reportLine)),child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
        _sectionTitle('المضخة الأساسية','تطابق نوع المنظومة المختار',Icons.settings_input_component_rounded),
        if(ps.isEmpty)Container(padding:EdgeInsets.all(13),decoration:BoxDecoration(color:_reportCream,borderRadius:BorderRadius.circular(13)),child:Row(children:[Icon(Icons.info_outline_rounded,color:_reportOliveDark),SizedBox(width:8),Expanded(child:Text('لا توجد مضخات متوافقة حالياً. يمكنك إكمال الإعداد وإضافتها لاحقاً من إدارة المضخات.',style:TextStyle(fontSize:11,fontWeight:FontWeight.w700)))]))
        else DropdownButtonFormField<int>(initialValue:pumpId,items:[for(final p in ps)DropdownMenuItem(value:p['id'] as int,child:Text('${p['name']}'))],onChanged:(v)=>setState(()=>pumpId=v),decoration:InputDecoration(labelText:'اختر المضخة',prefixIcon:Icon(Icons.water_rounded),border:OutlineInputBorder()))
      ])),
      if(error!=null)Padding(padding:EdgeInsets.only(top:14),child:Container(padding:EdgeInsets.all(12),decoration:BoxDecoration(color:_reportOrange.withValues(alpha:.1),borderRadius:BorderRadius.circular(12)),child:Row(children:[Icon(Icons.warning_amber_rounded,color:_reportOrange),SizedBox(width:8),Expanded(child:Text(error!,style:TextStyle(color:_reportOrange,fontWeight:FontWeight.w800,fontSize:11)))]))),
      SizedBox(height:18),FilledButton.icon(onPressed:saving?null:_finish,style:FilledButton.styleFrom(backgroundColor:_reportOliveDark,foregroundColor:Colors.white,padding:EdgeInsets.symmetric(vertical:16),shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(16))),icon:saving?SizedBox(width:19,height:19,child:CircularProgressIndicator(strokeWidth:2,color:Colors.white)):Icon(Icons.check_circle_outline_rounded),label:Text(saving?'جارٍ حفظ الإعدادات…':'حفظ وفتح لوحة التحكم',style:TextStyle(fontWeight:FontWeight.w900))),SizedBox(height:10),Text('يمكن للمدير تعديل هذه الإعدادات لاحقاً من صفحة الإعدادات.',textAlign:TextAlign.center,style:TextStyle(color:_reportInk.withValues(alpha:.52),fontSize:10))
    ]))));
  }
}
class AdminShell extends StatefulWidget {
  final String role, userName;
  final int userId;
  const AdminShell({
    required this.role,
    required this.userName,
    required this.userId,
    super.key,
  });
  @override
  State<AdminShell> createState() => _ShellState();
}

class _ShellState extends State<AdminShell> with WidgetsBindingObserver {
  final repo = StationRepository();
  final GlobalKey<ScaffoldState> _shellScaffoldKey = GlobalKey<ScaffoldState>();
  final GlobalKey<_BeneficiariesState> _beneficiariesKey =
      GlobalKey<_BeneficiariesState>();
  final GlobalKey<_NewIrrigationState> _newIrrigationKey =
      GlobalKey<_NewIrrigationState>();
  final GlobalKey<_ExpensesState> _expensesKey = GlobalKey<_ExpensesState>();
  int index = 0;
  bool collapsed = false;
  Map<String, Object?> counts = {};
  String systemType = 'diesel';
  final menuSearch = TextEditingController();
  final pages = const [
    'لوحة التحكم',
    'المستفيدون',
    'سقاية جديدة',
    'السقايات',
    'جلسات السقي',
    'الطابور والحجوزات',
    'الديزل',
    'المدفوعات',
    'الصناديق والتحويلات',
    'المصروفات',
    'العمال',
    'الشركاء',
    'دفتر اليومية',
    'الأستاذ العام',
    'التقارير',
    'الإشعارات',
    'الإعدادات',
    'النسخ الاحتياطي',
    'قياس الأداء',
    'الحسابات العامة',
    'التسوية الشهرية',
  ];
  AppRole get role => AppRole.values.firstWhere(
    (x) => x.name == widget.role,
    orElse: () => AppRole.operations,
  );
  Set<int> get visible {
    final s = <int>{0, 2, 4, 5, 15};
    if (systemType == 'diesel' || systemType == 'equivalent_hybrid') s.add(6);
    if (role == AppRole.manager || role == AppRole.accountant) {
      s.addAll({1, 3, 7, 8, 9, 10, 11, 12, 13, 14, 19, 20});
    }
    if (role == AppRole.manager) {
      s.addAll({16, 17, 18});
    }
    return s;
  }

  StreamSubscription<AppAlert>? _alertSub;
  StreamSubscription<void>? _oilSub;
  OverlayEntry? _alertOverlay;
  Timer? _alertTimer;
  bool _exitBackupInProgress = false;
  bool _dailyExpenseCheckInProgress = false;
  DateTime? _lastBackPressAt;

  void _handleSystemBack() {
    // أي قسم داخل لوحة التحكم يعيد المستخدم أولاً إلى الشاشة الرئيسية.
    if (index != 0) {
      setState(() {
        index = 0;
        _lastBackPressAt = null;
      });
      return;
    }

    // لا نغلق التطبيق من الرئيسية إلا بعد ضغطتين خلال ثانيتين.
    final now = DateTime.now();
    final previous = _lastBackPressAt;
    if (previous != null && now.difference(previous) <= const Duration(seconds: 2)) {
      _lastBackPressAt = null;
      unawaited(_requestExitWithBackup());
      return;
    }
    _lastBackPressAt = now;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        const SnackBar(
          content: Text('اضغط مرة أخرى خلال ثانيتين للخروج من التطبيق'),
          duration: Duration(seconds: 2),
        ),
      );
  }

  Future<void> _requestExitWithBackup() async {
    if (_exitBackupInProgress || !mounted) return;
    _exitBackupInProgress = true;
    try {
      final hasPendingBackup =
          await AutomaticDriveBackupScheduler.hasPendingBackup();
      if (!mounted) return;
      if (!hasPendingBackup) {
        SystemNavigator.pop();
        return;
      }
      final save = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (dialogContext) => AlertDialog(
          title: const Text('حفظ التعديلات قبل الخروج؟'),
          content: const Text(
            'تم تسجيل تغييرات منذ آخر نسخة احتياطية. هل تريد حفظها ورفع نسخة من قاعدة البيانات إلى النسخ المركزي وGoogle Drive الشخصي إذا كان مرتبطًا؟',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('لا، خروج'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('نعم، احفظ واخرج'),
            ),
          ],
        ),
      );
      if (!mounted || save == null) return;
      if (!save) {
        SystemNavigator.pop();
        return;
      }

      showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (_) => const PopScope(
          canPop: false,
          child: AlertDialog(
            content: Row(
              children: [
                SizedBox(width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 2)),
                SizedBox(width: 16),
                Expanded(child: Text('جارٍ تجهيز قاعدة البيانات ورفع النسخ الاحتياطية…')),
              ],
            ),
          ),
        ),
      );
      bool uploaded;
      try {
        uploaded = await AutomaticDriveBackupScheduler.backupNow();
      } finally {
        if (mounted) Navigator.of(context, rootNavigator: true).pop();
      }
      if (!mounted) return;
      if (uploaded) {
        SystemNavigator.pop();
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('لم يكتمل رفع النسخة الاحتياطية. بقيت التعديلات محفوظة داخل الهاتف؛ أعد المحاولة قبل الخروج.'),
            duration: Duration(seconds: 6),
          ),
        );
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('تعذر حفظ النسخة الاحتياطية؛ لم يتم إغلاق التطبيق: ${friendlyError(error)}'),
            duration: const Duration(seconds: 7),
          ),
        );
      }
    } finally {
      _exitBackupInProgress = false;
    }
  }

  void _showAlertOverlay(AppAlert alert) {
    if (!mounted) return;
    _alertTimer?.cancel();
    _alertOverlay?.remove();
    _alertOverlay = null;
    final overlay = Overlay.of(context, rootOverlay: true);
    late final OverlayEntry entry;
    entry = OverlayEntry(builder: (overlayContext) {
      return Positioned(
        top: 0,
        left: 0,
        right: 0,
        child: SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 0),
            child: Material(
              color: Colors.transparent,
              child: Container(
                decoration: BoxDecoration(
                  color: const Color(0xFFB3261E),
                  borderRadius: BorderRadius.circular(16),
                  boxShadow: const [BoxShadow(color: Colors.black38, blurRadius: 18, offset: Offset(0, 6))],
                  border: Border.all(color: Colors.white.withValues(alpha: .65), width: 1.2),
                ),
                child: ListTile(
                  leading: const Icon(Icons.notifications_active_rounded, color: Colors.white, size: 30),
                  title: Text(alert.title, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w900)),
                  subtitle: Text(alert.body, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w700)),
                  trailing: IconButton(
                    tooltip: 'إغلاق التنبيه',
                    icon: const Icon(Icons.close_rounded, color: Colors.white),
                    onPressed: () {
                      _alertTimer?.cancel();
                      if (entry.mounted) entry.remove();
                      if (identical(_alertOverlay, entry)) _alertOverlay = null;
                    },
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    });
    _alertOverlay = entry;
    overlay.insert(entry);
    _alertTimer = Timer(const Duration(seconds: 6), () {
      if (entry.mounted) entry.remove();
      if (identical(_alertOverlay, entry)) _alertOverlay = null;
    });
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_checkDailyExpenseAccruals());
    _floatingBubbleChannel.setMethodCallHandler((call) async {
      if (call.method == 'quickAction' && call.arguments is String) {
        _handleFloatingAction(call.arguments as String);
        return true;
      }
      return null;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _consumePendingFloatingAction();
    });
    refreshCounts();
    _oilSub = watchDieselOilAlerts(repo);
    // النافذة المنبثقة (إن كان إعدادها مفعّلًا؛ الصوت يُشغَّل داخل AppAlerts نفسه).
    _alertSub = AppAlerts.stream.listen(_showAlertOverlay);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _alertSub?.cancel();
    _alertTimer?.cancel();
    _alertOverlay?.remove();
    _alertOverlay = null;
    _oilSub?.cancel();
    _floatingBubbleChannel.setMethodCallHandler(null);
    menuSearch.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_checkDailyExpenseAccruals());
    }
  }

  Future<void> _checkDailyExpenseAccruals() async {
    if (role != AppRole.manager && role != AppRole.accountant) return;
    if (_dailyExpenseCheckInProgress) return;
    _dailyExpenseCheckInProgress = true;
    try {
      await repo.accounting.processDailyExpenseAccruals(userId: widget.userId);
    } catch (_) {
      // The expenses screen surfaces pending posting errors and retries safely.
    } finally {
      _dailyExpenseCheckInProgress = false;
    }
  }

  Future<void> _consumePendingFloatingAction() async {
    try {
      final action = await _floatingBubbleChannel.invokeMethod<String>('consumePendingQuickAction');
      if (action != null && mounted) _handleFloatingAction(action);
    } on PlatformException {
      // The native bridge is available only on Android.
    } catch (_) {}
  }

  void _handleFloatingAction(String action) {
    if (!mounted) return;
    switch (action) {
      case 'irrigation':
        if (!visible.contains(2)) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('ليس لديك صلاحية فتح نموذج السقاية الجديدة')),
          );
          return;
        }
        // استخدم نفس نموذج السقاية السريع الذي تفتحه الفقاعة داخل التطبيق.
        final quickKey = GlobalKey<_NewIrrigationState>();
        Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (routeContext) {
              WidgetsBinding.instance.addPostFrameCallback((_) async {
                await quickKey.currentState?.openQuickForm();
                if (routeContext.mounted) Navigator.of(routeContext).maybePop();
              });
              return Scaffold(
                backgroundColor: Theme.of(routeContext).scaffoldBackgroundColor,
                body: Stack(
                  children: [
                    Center(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 460),
                          child: Card(
                            child: Padding(
                              padding: const EdgeInsets.all(28),
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    Icons.water_drop_rounded,
                                    size: 46,
                                    color: Theme.of(routeContext).colorScheme.primary,
                                  ),
                                  const SizedBox(height: 12),
                                  const Text(
                                    'سقاية جديدة',
                                    style: TextStyle(fontSize: 22, fontWeight: FontWeight.w900),
                                    textAlign: TextAlign.center,
                                  ),
                                  const SizedBox(height: 8),
                                  Text(
                                    'نموذج السقاية السريع',
                                    style: TextStyle(color: Theme.of(routeContext).colorScheme.onSurfaceVariant),
                                    textAlign: TextAlign.center,
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                    Offstage(
                      offstage: true,
                      child: NewIrrigationPage(
                        repo,
                        key: quickKey,
                        manager: role == AppRole.manager,
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        ).then((_) => refreshCounts());
        break;
      case 'cash':
        if (!visible.contains(7)) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('ليس لديك صلاحية الصرف والقبض')),
          );
          return;
        }
        // نموذج صرف/قبض سريع موحّد مع الفقاعة داخل التطبيق.
        Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) => PaymentsPage(repo, userId: widget.userId, compactOnly: true),
          ),
        ).then((_) => refreshCounts());
        break;
      case 'queue':
        if (!visible.contains(5)) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('ليس لديك صلاحية طلب حجز دور')),
          );
          return;
        }
        // افتح نموذج طلب الحجز نفسه دون عرض شاشة إدارة الدور.
        Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) => QueueBookingPage(
              repo,
              userId: widget.userId,
              manager: role == AppRole.manager,
              quickRequest: true,
            ),
          ),
        ).then((_) => refreshCounts());
        break;
      case 'beneficiary':
        if (!visible.contains(1)) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('ليس لديك صلاحية إضافة مستفيد')),
          );
          return;
        }
        Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) => BeneficiariesPage(
              repo, userId: widget.userId, manager: role == AppRole.manager, compactOnly: true,
            ),
          ),
        ).then((_) => refreshCounts());
        break;
      case 'expense':
        if (!visible.contains(9)) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('ليس لديك صلاحية إضافة مصروف')),
          );
          return;
        }
        Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) => ExpensesPage(repo, userId: widget.userId, compactOnly: true),
          ),
        ).then((_) => refreshCounts());
        break;
      default:
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('اختصار عائم غير معروف: $action')),
        );
    }
  }

  Future<void> refreshCounts() async {
    try {
      final x = await repo.dashboard();
      final cfg = await SystemConfig.load(repo);
      if (mounted) {
        setState(() {
          counts = x;
          systemType = cfg.type;
        });
      }
    } catch (_) {}
  }

  void go(int i) {
    if (visible.contains(i)) {
      setState(() => index = i);
      refreshCounts();
    }
  }

  @override
  Widget build(BuildContext c) {
    if (!visible.contains(index)) index = visible.first;
    final filter = menuSearch.text.trim();
    final menu = visible.where((i) => pages[i].contains(filter)).toList();

    return PopScope<Object?>(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop) _handleSystemBack();
      },
      child: Directionality(
        textDirection: TextDirection.rtl,
        child: Scaffold(
          key: _shellScaffoldKey,
        appBar: AppBar(
          backgroundColor: index == 0 ? SaqiaTheme.accent(AppPrefs.current.themeKey) : null,
          foregroundColor: index == 0 ? Colors.white : null,
          elevation: index == 0 ? 0 : null,
          title: Text(
            pages[index],
            style: const TextStyle(fontWeight: FontWeight.w800),
          ),
          actions: [
            if (role == AppRole.manager)
              IconButton(
                tooltip: 'تأمين التطبيق',
                onPressed: () => Navigator.push(
                  c,
                  MaterialPageRoute(builder: (_) => const SecuritySettingsPage(firstTime: false)),
                ),
                icon: const Icon(Icons.security_rounded),
              ),
            IconButton(
              tooltip: 'تحديث',
              onPressed: refreshCounts,
              icon: const Icon(Icons.refresh),
            ),
            Builder(
              builder: (bc) => IconButton(
                tooltip: 'القائمة',
                onPressed: () => Scaffold.of(bc).openDrawer(),
                icon: const Icon(Icons.menu_open),
              ),
            ),
          ],
        ),
        drawer: Drawer(
          child: SafeArea(
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 18, 16, 10),
                  child: Row(
                    children: [
                      Container(
                        width: 52,
                        height: 52,
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(17),
                          gradient: LinearGradient(
                            colors: [SaqiaTheme.accent(AppPrefs.current.themeKey), SaqiaTheme.accent(AppPrefs.current.themeKey).withValues(alpha: .72)],
                          ),
                        ),
                        child: const Icon(
                          Icons.water_drop,
                          color: Colors.white,
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              AppPrefs.current.appName.split(' ').first,
                              style: const TextStyle(
                                fontSize: 23,
                                fontWeight: FontWeight.w900,
                              ),
                            ),
                            Text(
                              widget.userName,
                              style: const TextStyle(fontSize: 12),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 6,
                  ),
                  child: TextField(
                    controller: menuSearch,
                    onChanged: (_) => setState(() {}),
                    decoration: const InputDecoration(
                      prefixIcon: Icon(Icons.search),
                      labelText: 'بحث سريع في القائمة',
                      isDense: true,
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 6,
                  ),
                  child: Wrap(
                    spacing: 6,
                    children: [
                      _badge('الطابور', '${counts['queue'] ?? 0}', _purple),
                      _badge(
                        'التنبيهات',
                        '${counts['unread_notifications'] ?? 0}',
                        _cyan,
                      ),
                      _badge(
                        'حالة الرصيد',
                        AccountingCalculations.balanceLabel(
                          (counts['remaining'] as num?)?.round() ?? 0,
                        ),
                        _green,
                      ),
                    ],
                  ),
                ),
                const Divider(height: 1),
                Expanded(
                  child: ListView(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    children: [
                      for (final i in menu)
                        ListTile(
                          selected: i == index,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(14),
                          ),
                          leading: Icon(_icon(i)),
                          title: Text(pages[i]),
                          trailing: i == 5
                              ? Text('${counts['queue'] ?? 0}')
                              : i == 15
                              ? Text('${counts['unread_notifications'] ?? 0}')
                              : null,
                          onTap: () {
                            Navigator.pop(c);
                            go(i);
                          },
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
        bottomNavigationBar: _NeonBottomBar(
          currentIndex: index,
          isManager: role == AppRole.manager,
          canFinance: visible.contains(8),
          onSelect: (target) {
            if (target == -1) {
              _shellScaffoldKey.currentState?.openDrawer();
            } else {
              go(target);
            }
          },
        ),
        body: Stack(
          children: [
            Positioned.fill(
              child: AnimatedSwitcher(
                duration: const Duration(milliseconds: 180),
                child: _page(index, key: ValueKey(index)),
              ),
            ),
            QuickActionOrb(
              onIrrigation: () {
                // نموذج مستقل للإجراء العائم: لا ننتقل إلى شاشة السقايات الثابتة
                // ولا نعتمد على حالة نموذج السقاية الموجود في قائمة التنقل.
                final floatingIrrigationKey = GlobalKey<_NewIrrigationState>();
                Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (routeContext) {
                      WidgetsBinding.instance.addPostFrameCallback((_) async {
                        await floatingIrrigationKey.currentState?.openQuickForm();
                        if (routeContext.mounted) {
                          Navigator.of(routeContext).maybePop();
                        }
                      });
                      return Scaffold(
                        backgroundColor: Theme.of(routeContext).scaffoldBackgroundColor,
                        body: SafeArea(
                          child: NewIrrigationPage(
                            repo,
                            key: floatingIrrigationKey,
                            manager: role == AppRole.manager,
                          ),
                        ),
                      );
                    },
                  ),
                ).then((_) => refreshCounts());
              },
              onCash: () {
                // فورم مستقل لتسجيل الدفعة من الزر العائم؛ لا ننتقل إلى
                // شاشة المدفوعات الثابتة ولا نعرض جدولها.
                Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => PaymentsPage(
                      repo,
                      userId: widget.userId,
                      compactOnly: true,
                    ),
                  ),
                ).then((_) => refreshCounts());
              },
              onQueue: () {
                if (!visible.contains(5)) return;
                // نفس نموذج طلب الحجز المستخدم في الفقاعة الخارجية.
                Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => QueueBookingPage(
                      repo,
                      userId: widget.userId,
                      manager: role == AppRole.manager,
                      quickRequest: true,
                    ),
                  ),
                ).then((_) => refreshCounts());
              },
              onAddBeneficiary: () {
                if (!visible.contains(1)) return;
                // افتح نموذج الإضافة فقط دون الانتقال إلى شاشة المستفيدين الثابتة.
                Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => BeneficiariesPage(
                      repo,
                      userId: widget.userId,
                      manager: role == AppRole.manager,
                      compactOnly: true,
                    ),
                  ),
                ).then((_) => refreshCounts());
              },
              onAddExpense: () {
                if (!visible.contains(9)) return;
                // افتح نموذج المصروف فقط دون عرض شاشة المصروفات الثابتة.
                Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => ExpensesPage(
                      repo,
                      userId: widget.userId,
                      compactOnly: true,
                    ),
                  ),
                ).then((_) => refreshCounts());
              },
              canCash: visible.contains(7),
              canAddBeneficiary: visible.contains(1),
              canAddExpense: visible.contains(9),
            ),
          ],
        ),
      ),
    ),
  );
  }

  Widget _badge(String a, String b, Color color) => Chip(
    avatar: CircleAvatar(
      backgroundColor: color,
      child: const SizedBox.shrink(),
    ),
    label: Text('$a: $b'),
  );
  IconData _icon(int i) => [
    Icons.dashboard_rounded,
    Icons.people_alt_rounded,
    Icons.add_circle_rounded,
    Icons.water_drop_rounded,
    Icons.timer_rounded,
    Icons.format_list_numbered_rounded,
    Icons.local_gas_station_rounded,
    Icons.payments_rounded,
    Icons.account_balance_rounded,
    Icons.receipt_long_rounded,
    Icons.engineering_rounded,
    Icons.groups_rounded,
    Icons.menu_book_rounded,
    Icons.account_tree_rounded,
    Icons.picture_as_pdf_rounded,
    Icons.notifications_rounded,
    Icons.settings_rounded,
    Icons.backup_rounded,
    Icons.speed_rounded,
    Icons.account_balance_wallet_rounded,
    Icons.assessment_rounded,
  ][i];
  Widget _page(int i, {Key? key}) {
    final w = switch (i) {
      0 => DashboardPage(repo, userId: widget.userId, role: widget.role, onOpen: go, availableMenu: visible.toList()),
      1 => BeneficiariesPage(
        repo,
        key: _beneficiariesKey,
        userId: widget.userId,
        manager: role == AppRole.manager,
      ),
      2 => NewIrrigationPage(repo, key: _newIrrigationKey, manager: role == AppRole.manager),
      3 => IrrigationsPage(
        repo,
        manager: role == AppRole.manager,
        userId: widget.userId,
        onNewIrrigation: () {
          // زر شاشة السقايات يفتح الفورم العائم نفسه، دون إنشاء مسار حفظ مختلف.
          final floatingIrrigationKey = GlobalKey<_NewIrrigationState>();
          Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (routeContext) {
                WidgetsBinding.instance.addPostFrameCallback((_) async {
                  await floatingIrrigationKey.currentState?.openQuickForm();
                  if (routeContext.mounted) {
                    Navigator.of(routeContext).maybePop();
                  }
                });
                return Scaffold(
                  backgroundColor: Theme.of(routeContext).scaffoldBackgroundColor,
                  body: SafeArea(
                    child: NewIrrigationPage(
                      repo,
                      key: floatingIrrigationKey,
                      manager: role == AppRole.manager,
                    ),
                  ),
                );
              },
            ),
          ).then((_) => refreshCounts());
        },
      ),
      4 => SessionsPage(repo, userId: widget.userId),
      5 => QueueBookingPage(
        repo,
        userId: widget.userId,
        manager: role == AppRole.manager,
      ),
      6 => DieselPage(repo, userId: widget.userId),
      7 => PaymentsPage(repo, userId: widget.userId),
      8 => CashboxesPage(repo, userId: widget.userId),
      9 => ExpensesPage(repo, key: _expensesKey, userId: widget.userId),
      10 => WorkersPage(
        repo,
        userId: widget.userId,
        manager: role == AppRole.manager,
      ),
      11 => PartnersPage(
        repo,
        userId: widget.userId,
        manager: role == AppRole.manager,
      ),
      12 => JournalPage(repo),
      13 => LedgerPage(repo),
      14 => ReportsPage(repo),
      15 => NotificationsPage(repo),
      16 => SettingsPage(
        repo,
        userId: widget.userId,
        manager: role == AppRole.manager,
        onSystemTypeChanged: (v) => refreshCounts(),
      ),
      17 => BackupPage(repo),
      18 => PerformancePage(repo),
      19 => GeneralAccountsPage(repo, userId: widget.userId),
      20 => ReconciliationPage(repo, userId: widget.userId),
      _ => DashboardPage(repo, userId: widget.userId, role: widget.role, onOpen: go, availableMenu: visible.toList()),
    };
    return KeyedSubtree(key: key, child: w);
  }
}

class _DashboardCircularMenu extends StatelessWidget {
  final List<int> availableMenu;
  final ValueChanged<int> onOpen;
  const _DashboardCircularMenu({required this.availableMenu, required this.onOpen});

  // ألوان الاختصارات مشتقة من الثيم ولا تفرض لوحة نيون مستقلة.
  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final items = <(int, String, IconData, Color)>[
      (1, 'المستفيدون', Icons.people_alt_rounded, scheme.primary),
      (10, 'العمال', Icons.engineering_rounded, scheme.secondary),
      (11, 'الشركاء', Icons.handshake_rounded, scheme.primary),
      (7, 'المدفوعات', Icons.payments_rounded, scheme.secondary),
      (8, 'الصناديق', Icons.account_balance_rounded, scheme.primary),
      (14, 'التقارير', Icons.analytics_rounded, scheme.secondary),
      (17, 'النسخ الاحتياطي', Icons.backup_rounded, scheme.primary),
      (12, 'دفتر اليومية', Icons.menu_book_rounded, scheme.secondary),
      (13, 'دفتر الأستاذ', Icons.account_tree_rounded, scheme.primary),
    ].where((item) => availableMenu.contains(item.$1)).toList();
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 16, 12, 14),
      decoration: BoxDecoration(
        color: scheme.surface,
        borderRadius: BorderRadius.circular(28),
        border: Border.all(color: scheme.primary.withValues(alpha: .30)),
        boxShadow: [
          BoxShadow(color: scheme.primary.withValues(alpha: .08), blurRadius: 26, spreadRadius: 1),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(children: [
            Icon(Icons.bolt_rounded, color: scheme.primary),
            const SizedBox(width: 8),
            Expanded(child: Text('العمليات السريعة', style: TextStyle(color: scheme.onSurface, fontWeight: FontWeight.w900, fontSize: 17))),
          ]),
          const SizedBox(height: 14),
          GridView.builder(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            itemCount: items.length,
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 3,
              crossAxisSpacing: 10,
              mainAxisSpacing: 10,
              childAspectRatio: 1.02,
            ),
            itemBuilder: (context, index) {
              final item = items[index];
              return Material(
                color: scheme.surfaceContainerHighest,
                borderRadius: BorderRadius.circular(18),
                child: InkWell(
                  borderRadius: BorderRadius.circular(18),
                  onTap: () => onOpen(item.$1),
                  child: Container(
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(18),
                      border: Border.all(color: item.$4.withValues(alpha: .68)),
                      boxShadow: [BoxShadow(color: item.$4.withValues(alpha: .08), blurRadius: 10)],
                    ),
                    padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(item.$3, color: item.$4, size: 27),
                        const SizedBox(height: 7),
                        Text(
                          item.$2,
                          textAlign: TextAlign.center,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(color: scheme.onSurface, fontSize: 10, fontWeight: FontWeight.w700),
                        ),
                      ],
                    ),
                  ),
                ),
              );
            },
          ),
        ],
      ),
    );
  }
}

class _NeonBottomBar extends StatelessWidget {
  final int currentIndex;
  final bool isManager, canFinance;
  final ValueChanged<int> onSelect;
  const _NeonBottomBar({required this.currentIndex, required this.isManager, required this.canFinance, required this.onSelect});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final destinations = <(int, String, IconData)>[
      (0, 'الرئيسية', Icons.home_rounded),
      if (isManager || canFinance) (14, 'التقارير', Icons.analytics_rounded),
      if (canFinance) (8, 'المالية', Icons.account_balance_wallet_rounded),
      if (isManager) (16, 'الإعدادات', Icons.settings_rounded),
      (-1, 'المزيد', Icons.menu_rounded),
    ];
    return Container(
      decoration: BoxDecoration(
        color: scheme.surface,
        border: Border(top: BorderSide(color: scheme.outlineVariant)),
        boxShadow: [BoxShadow(color: scheme.primary.withValues(alpha: .07), blurRadius: 18, offset: const Offset(0, -4))],
      ),
      child: SafeArea(
        top: false,
        child: Row(
          children: [
            for (final item in destinations)
              Expanded(
                child: InkWell(
                  onTap: () => onSelect(item.$1),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 2),
                    child: Column(mainAxisSize: MainAxisSize.min, children: [
                      Icon(item.$3, color: currentIndex == item.$1 ? scheme.primary : scheme.onSurfaceVariant, size: 22),
                      const SizedBox(height: 3),
                      Text(item.$2, maxLines: 1, overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: currentIndex == item.$1 ? scheme.primary : scheme.onSurfaceVariant, fontSize: 10, fontWeight: currentIndex == item.$1 ? FontWeight.w900 : FontWeight.w600)),
                    ]),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// زر إجراءات سريع قابل للسحب، مع قائمة دائرية وحركة متدرجة حول الزر.
class QuickActionOrb extends StatefulWidget {
  final VoidCallback onIrrigation, onCash, onQueue;
  final VoidCallback onAddBeneficiary, onAddExpense;
  final bool canCash, canAddBeneficiary, canAddExpense;
  const QuickActionOrb({
    required this.onIrrigation,
    required this.onCash,
    required this.onQueue,
    required this.onAddBeneficiary,
    required this.onAddExpense,
    required this.canCash,
    required this.canAddBeneficiary,
    required this.canAddExpense,
    super.key,
  });

  @override
  State<QuickActionOrb> createState() => _QuickActionOrbState();
}

class _QuickActionOrbState extends State<QuickActionOrb>
    with SingleTickerProviderStateMixin {
  Offset position = const Offset(18, 110);
  bool expanded = false;
  late final AnimationController controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 300),
    reverseDuration: const Duration(milliseconds: 200),
  );
  late final Animation<double> progress = CurvedAnimation(
    parent: controller,
    curve: Curves.easeOutCubic,
    reverseCurve: Curves.easeInCubic,
  );

  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }

  void toggle() {
    setState(() => expanded = !expanded);
    if (expanded) {
      controller.forward();
    } else {
      controller.reverse();
    }
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final scheme = Theme.of(context).colorScheme;
      final maxX = (constraints.maxWidth - 66).clamp(0.0, double.infinity).toDouble();
      final maxY = (constraints.maxHeight - 66).clamp(0.0, double.infinity).toDouble();
      final menuMaxX = (constraints.maxWidth - 158).clamp(8.0, double.infinity).toDouble();
      final menuMaxY = (constraints.maxHeight - 56).clamp(8.0, double.infinity).toDouble();
      position = Offset(position.dx.clamp(8.0, maxX).toDouble(), position.dy.clamp(8.0, maxY).toDouble());
      final actions = <({IconData icon, String label, Color color, VoidCallback run})>[
        (icon: Icons.water_drop_rounded, label: 'سقاية جديدة', color: scheme.primary, run: widget.onIrrigation),
        if (widget.canCash) (icon: Icons.account_balance_wallet_rounded, label: 'صرف وقبض', color: scheme.secondary, run: widget.onCash),
        (icon: Icons.format_list_numbered_rounded, label: 'حجز دور', color: scheme.tertiary, run: widget.onQueue),
        if (widget.canAddBeneficiary) (icon: Icons.person_add_alt_1_rounded, label: 'إضافة مستفيد', color: scheme.secondary, run: widget.onAddBeneficiary),
        if (widget.canAddExpense) (icon: Icons.receipt_long_rounded, label: 'إضافة مصروف', color: scheme.error, run: widget.onAddExpense),
      ];
      final menuLeft = position.dx > constraints.maxWidth / 2
          ? (position.dx - 158).clamp(8.0, menuMaxX).toDouble()
          : (position.dx + 68).clamp(8.0, menuMaxX).toDouble();
      final menuAbove = position.dy + actions.length * 56 > constraints.maxHeight - 8;
      return AnimatedBuilder(
        animation: progress,
        builder: (context, _) => Stack(
          clipBehavior: Clip.none,
          children: [
            if (expanded)
              Positioned.fill(
                child: GestureDetector(
                  behavior: HitTestBehavior.translucent,
                  onTap: toggle,
                  child: const SizedBox.expand(),
                ),
              ),
            for (var i = 0; i < actions.length; i++)
              Positioned(
                left: menuLeft,
                top: ((menuAbove
                            ? position.dy - actions.length * 56 + 54
                            : position.dy + 7) +
                        i * 56)
                    .clamp(8.0, menuMaxY)
                    .toDouble(),
                child: IgnorePointer(
                  ignoring: !expanded || progress.value < 0.75,
                  child: Opacity(
                    opacity: progress.value.clamp(0.0, 1.0),
                    child: Transform.translate(
                      offset: Offset(expanded ? 0 : (position.dx > constraints.maxWidth / 2 ? 18 : -18), 0),
                      child: SizedBox(
                        width: 150,
                        height: 48,
                        child: Material(
                          color: actions[i].color,
                          elevation: 8,
                          borderRadius: BorderRadius.circular(24),
                          child: InkWell(
                            borderRadius: BorderRadius.circular(24),
                            onTap: () {
                              toggle();
                              actions[i].run();
                            },
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 12),
                              child: Row(
                                children: [
                                  Icon(actions[i].icon, color: Colors.white, size: 22),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Text(
                                      actions[i].label,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        color: Colors.white,
                                        fontWeight: FontWeight.w600,
                                        fontSize: 12,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            Positioned(
              left: position.dx,
              top: position.dy,
              child: GestureDetector(
                onPanUpdate: (details) {
                  setState(() {
                    position = Offset(
                      (position.dx + details.delta.dx).clamp(8.0, maxX).toDouble(),
                      (position.dy + details.delta.dy).clamp(8.0, maxY).toDouble(),
                    );
                  });
                },
                child: Material(
                  color: scheme.primaryContainer,
                  elevation: 12,
                  shadowColor: scheme.primary.withValues(alpha: .35),
                  shape: const CircleBorder(),
                  child: InkWell(
                    customBorder: const CircleBorder(),
                    onTap: toggle,
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 220),
                      width: 62,
                      height: 62,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        gradient: LinearGradient(
                          begin: Alignment.topLeft,
                          end: Alignment.bottomRight,
                          colors: expanded
                              ? [scheme.secondary, scheme.tertiary]
                              : [scheme.primary, scheme.secondary],
                        ),
                        border: Border.all(color: Colors.white.withValues(alpha: 0.8), width: 2),
                      ),
                      child: AnimatedRotation(
                        turns: expanded ? 0.125 : 0,
                        duration: const Duration(milliseconds: 260),
                        child: Icon(
                          expanded ? Icons.close_rounded : Icons.add_rounded,
                          color: Colors.white,
                          size: 32,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      );
    },
  );
}

class PageFrame extends StatelessWidget {
  final String title, subtitle;
  final List<Widget> actions;
  final Widget child;
  const PageFrame({
    required this.title,
    required this.subtitle,
    required this.child,
    this.actions = const [],
    super.key,
  });
  @override
  Widget build(BuildContext c) => Padding(
    padding: const EdgeInsets.fromLTRB(18, 14, 18, 18),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: const TextStyle(
                      fontSize: 26,
                      fontWeight: FontWeight.w900,
                    ),
                  ),
                  Text(
                    subtitle,
                    style: TextStyle(
                      color: Theme.of(c).colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
            if (actions.isNotEmpty)
              Flexible(
                child: Wrap(
                  alignment: WrapAlignment.end,
                  spacing: 8,
                  runSpacing: 8,
                  children: actions,
                ),
              ),
          ],
        ),
        const SizedBox(height: 14),
        Expanded(child: child),
      ],
    ),
  );
}

class EmptyView extends StatelessWidget {
  final String text;
  const EmptyView(this.text, {super.key});
  @override
  Widget build(BuildContext c) => Center(
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(
          Icons.inbox_outlined,
          size: 52,
          color: Theme.of(c).colorScheme.outline,
        ),
        const SizedBox(height: 8),
        Text(text),
      ],
    ),
  );
}

class LoadingView extends StatelessWidget {
  const LoadingView({super.key});
  @override
  Widget build(BuildContext c) =>
      const Center(child: CircularProgressIndicator());
}

class ErrorBox extends StatelessWidget {
  final String text;
  const ErrorBox(this.text, {super.key});
  @override
  Widget build(BuildContext c) => Center(
    child: Card(
      child: Padding(padding: const EdgeInsets.all(22), child: Text(text)),
    ),
  );
}

class DashboardPage extends StatefulWidget {
  final int userId;
  final String role;
  final StationRepository r;
  final void Function(int) onOpen;
  final List<int> availableMenu;
  const DashboardPage(this.r, {this.userId = 0, this.role = 'operations', required this.onOpen, this.availableMenu = const [1, 2, 3, 5, 7, 9, 10, 11, 8, 14, 16, 17], super.key});
  @override
  State<DashboardPage> createState() => _DashboardState();
}

class _DashboardState extends State<DashboardPage> {
  Map<String, Object?>? d;
  Map<String, Object?> session = {};
  double diesel = 0;
  Map<String, Object?>? warning;
  String systemType = 'diesel';
  String stationName = '';
  bool loading = true;
  late final PageController _statsController = PageController(viewportFraction: .78);
  late final PageController _menuReportsController = PageController();
  int _menuReportsPage = 0;
  Future<void> load() async {
    try {
      final a = await widget.r.dashboard(),
          c = await widget.r.currentSession(),
          cfg = await SystemConfig.load(widget.r),
          settings = await widget.r.settings();
      final b = cfg.isDiesel ? await widget.r.dieselStock() : 0.0;
      final w = cfg.isDiesel
          ? await widget.r.dieselWarning(stock: b)
          : <String, Object?>{};
      if (mounted) {
        setState(() {
          d = a;
          diesel = b;
          session = c;
          warning = w;
          systemType = cfg.type;
          stationName = (settings['station_name'] ?? '').trim();
          loading = false;
        });
      }
    } catch (e) {
      if (mounted) setState(() => loading = false);
    }
  }

  @override
  void initState() {
    super.initState();
    load();
  }

  @override
  void dispose() {
    _statsController.dispose();
    _menuReportsController.dispose();
    super.dispose();
  }

  Future<void> _openDashboardReport(String key) async {
    final cfg=await widget.r.settings();
    if(cfg['system_type']=='equivalent_hybrid'&&key=='partner_profit_distribution'){if(!mounted)return;Navigator.push(context,MaterialPageRoute(builder:(_)=>HybridPartnersOverviewReportPage(widget.r)));return;}
    // افتح شاشة التقرير التفاعلية المقصودة، وليس شاشة الإدارة العامة أو PDF.
    switch (key) {
      case 'partner_accounts':
        // هذا الزر يفتح شاشة معاينة تفاصيل كشف حساب كل شريك،
        // وليس تقرير القائمة العامة للشركاء أو معاينة PDF.
        Navigator.push(
          context,
          MaterialPageRoute(
            builder: (_) => PartnerAccountsReportPage(
              widget.r,
              initialPartnerId: null,
              initialFrom: null,
              initialTo: null,
              userId: null,
            ),
          ),
        );
        return;
      case 'partner_profit_distribution':
        Navigator.push(
          context,
          MaterialPageRoute(
            builder: (_) => PartnerProfitDistributionPage(widget.r),
          ),
        );
        return;
      case 'worker_transactions':
        Navigator.push(
          context,
          MaterialPageRoute(
            builder: (_) => WorkerTransactionsOverviewPage(widget.r),
          ),
        );
        return;
      case 'invoices':
        Navigator.push(
          context,
          MaterialPageRoute(
            builder: (_) => InvoicesReportPage(widget.r),
          ),
        );
        return;
      case 'debts':
        Navigator.push(
          context,
          MaterialPageRoute(builder: (_) => DebtsReportPage(widget.r)),
        );
        return;
      case 'beneficiary_statement':
        try {
          final rows = await widget.r.report('beneficiary_statement');
          if (!mounted) return;
          Navigator.push(
            context,
            MaterialPageRoute(
              builder: (_) => ReportPreviewPage(
                widget.r,
                keyName: 'beneficiary_statement',
                rows: rows,
                filters: '',
              ),
            ),
          );
        } catch (e) {
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text('تعذر فتح معاينة كشف حساب المستفيد: ${friendlyError(e)}')),
            );
          }
        }
        return;
    }
  }

  Widget _menuReportsIndicator({
    required String label,
    required bool selected,
    required VoidCallback onTap,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final cyan = scheme.secondary;
    final neon = scheme.primary;
    return AnimatedContainer(
      duration: const Duration(milliseconds: 180),
      decoration: BoxDecoration(
        color: selected ? scheme.primaryContainer : scheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: (selected ? neon : cyan).withValues(alpha: selected ? .8 : .3)),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(18),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 8),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Icon(
              selected ? Icons.radio_button_checked_rounded : Icons.circle_outlined,
              size: 13,
              color: selected ? neon : cyan,
            ),
            const SizedBox(width: 7),
            Text(label, style: TextStyle(
              color: scheme.onSurface,
              fontSize: 11,
              fontWeight: selected ? FontWeight.w900 : FontWeight.w600,
            )),
          ]),
        ),
      ),
    );
  }

  Widget _dashboardReportsCard() {
    const items = <(String, String, IconData)>[
      ('تقرير الشركاء الخاص', 'partner_accounts', Icons.person_pin_circle_rounded),
      ('تقرير الشركاء العام', 'partner_profit_distribution', Icons.groups_rounded),
      ('تقرير العمال', 'worker_transactions', Icons.engineering_rounded),
      ('تقرير الفواتير', 'invoices', Icons.receipt_long_rounded),
      ('تقرير المديونيات', 'debts', Icons.account_balance_wallet_rounded),
    ];
    final scheme = Theme.of(context).colorScheme;
    final cyan = scheme.secondary;
    final neon = scheme.primary;
    return Container(
      constraints: const BoxConstraints(minHeight: 320),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(24),
        border: Border.all(color: cyan.withValues(alpha: .30)),
        boxShadow: [
          BoxShadow(color: cyan.withValues(alpha: .06), blurRadius: 20),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(children: [
            Icon(Icons.assessment_rounded, color: neon),
            const SizedBox(width: 8),
            Expanded(
              key: null,
              child: Text(
                'التقارير المهمة',
                style: TextStyle(color: scheme.onSurface, fontSize: 17, fontWeight: FontWeight.w900),
              ),
            ),
            Text('5 تقارير', style: TextStyle(color: cyan.withValues(alpha: .8), fontSize: 10)),
          ]),
          const SizedBox(height: 8),
          Text(
            'افتح التقرير المطلوب مباشرة أو اطبعه بصيغة PDF.',
            style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 11),
          ),
          const SizedBox(height: 10),
          for (final item in items)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Material(
                color: scheme.surface,
                borderRadius: BorderRadius.circular(14),
                child: InkWell(
                  borderRadius: BorderRadius.circular(14),
                  onTap: () => _openDashboardReport(item.$2),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 10),
                    child: Row(children: [
                      Icon(item.$3, color: item.$2 == 'partner_profit_distribution' ? neon : cyan, size: 20),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          item.$1,
                          style: TextStyle(color: scheme.onSurface, fontWeight: FontWeight.w700, fontSize: 12),
                        ),
                      ),
                      Icon(Icons.arrow_forward_ios_rounded, color: scheme.onSurfaceVariant.withValues(alpha: .75), size: 15),
                    ]),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget card(String title, String value, IconData icon, Color color) =>
      Container(
        width: 205,
        height: 116,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(22),
          gradient: LinearGradient(
            colors: [color.withValues(alpha: .16), color.withValues(alpha: .04)],
          ),
          border: Border.all(color: color.withValues(alpha: .18)),
        ),
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(icon, color: color),
            const Spacer(),
            Text(title),
            Text(
              value,
              style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w900),
            ),
          ],
        ),
      );
  @override
  Widget build(BuildContext c) {
    final scheme = Theme.of(c).colorScheme;
    if (loading) {
      return ColoredBox(
        color: scheme.surface,
        child: Center(child: CircularProgressIndicator(color: scheme.primary)),
      );
    }
    final remaining = (d?['remaining'] as num?)?.round() ?? 0;
    final bg = scheme.surface;
    final panel = scheme.surfaceContainerHighest;
    final cyan = scheme.secondary;
    final neon = scheme.primary;
    final muted = scheme.onSurfaceVariant;

    Widget statCard(String title, String value, IconData icon, Color color) {
      return Container(
        width: 190,
        height: 116,
        padding: const EdgeInsets.all(15),
        decoration: BoxDecoration(
          color: panel,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: color.withValues(alpha: .32)),
          boxShadow: [
            BoxShadow(color: color.withValues(alpha: .07), blurRadius: 18, spreadRadius: 1),
          ],
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(icon, color: color, size: 23),
            const Spacer(),
            Text(title, maxLines: 1, overflow: TextOverflow.ellipsis,
              style: TextStyle(color: muted, fontSize: 11, fontWeight: FontWeight.w600)),
            const SizedBox(height: 4),
            Text(value, maxLines: 1, overflow: TextOverflow.ellipsis,
              style: TextStyle(color: scheme.onSurface, fontSize: 19, fontWeight: FontWeight.w900)),
          ],
        ),
      );
    }

    Widget statusPanel({required IconData icon, required Color color, required String title,
      required String subtitle, Widget? trailing}) {
      return Container(
        padding: const EdgeInsets.all(15),
        decoration: BoxDecoration(
          color: panel,
          borderRadius: BorderRadius.circular(19),
          border: Border.all(color: color.withValues(alpha: .22)),
          boxShadow: [BoxShadow(color: color.withValues(alpha: .045), blurRadius: 16)],
        ),
        child: Row(children: [
          Container(width: 43, height: 43,
            decoration: BoxDecoration(color: color.withValues(alpha: .11), borderRadius: BorderRadius.circular(14),
              border: Border.all(color: color.withValues(alpha: .25))),
            child: Icon(icon, color: color)),
          const SizedBox(width: 12),
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(title, style: TextStyle(color: scheme.onSurface, fontWeight: FontWeight.w900)),
            const SizedBox(height: 5),
            Text(subtitle, style: TextStyle(color: muted, fontSize: 11, height: 1.45)),
          ])),
          if (trailing != null) ...[const SizedBox(width: 8), trailing],
        ]),
      );
    }

    return Directionality(
      textDirection: TextDirection.rtl,
      child: ColoredBox(
        color: bg,
        child: SafeArea(
          child: RefreshIndicator(
            color: neon,
            backgroundColor: panel,
            onRefresh: load,
            child: ListView(
              physics: const AlwaysScrollableScrollPhysics(),
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 24),
              children: [
                if (const {'diesel', 'equivalent_hybrid'}.contains(systemType)) DieselOilCard(widget.r, userId: widget.userId, role: widget.role),
                Container(
                  padding: const EdgeInsets.all(19),
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: AlignmentDirectional.topStart,
                      end: AlignmentDirectional.bottomEnd,
                      colors: [scheme.primaryContainer, scheme.surfaceContainerHighest, scheme.surface],
                    ),
                    borderRadius: BorderRadius.circular(25),
                    border: Border.all(color: cyan.withValues(alpha: .38)),
                    boxShadow: [
                      BoxShadow(color: cyan.withValues(alpha: .09), blurRadius: 25, spreadRadius: 1),
                      BoxShadow(color: neon.withValues(alpha: .05), blurRadius: 35),
                    ],
                  ),
                  child: Row(children: [
                    Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text('لوحة التحكم', style: TextStyle(color: neon, fontSize: 12, fontWeight: FontWeight.w800)),
                      const SizedBox(height: 7),
                      Text('مرحباً بك في منظومة', style: TextStyle(color: scheme.onSurface, fontSize: 23, fontWeight: FontWeight.w900)),
                      const SizedBox(height: 7),
                      Text(
                        stationName.isNotEmpty ? stationName : SystemConfig.displayNameFor(systemType),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: neon, fontSize: 16, fontWeight: FontWeight.w800),
                      ),
                      const SizedBox(height: 7),
                      Text('ملخص التشغيل والعمليات اليومية في مكان واحد',
                        style: TextStyle(color: Colors.white.withValues(alpha: .72), fontSize: 11, height: 1.5)),
                    ])),
                    Container(width: 57, height: 57,
                      decoration: BoxDecoration(shape: BoxShape.circle,
                        color: cyan.withValues(alpha: .08),
                        border: Border.all(color: neon.withValues(alpha: .7)),
                        boxShadow: [BoxShadow(color: neon.withValues(alpha: .12), blurRadius: 18)]),
                      child: Icon(Icons.water_drop_rounded, color: neon, size: 30)),
                  ]),
                ),
                const SizedBox(height: 20),
                Row(children: [
                  Expanded(child: Text('ملخص التشغيل', style: TextStyle(color: scheme.onSurface, fontSize: 17, fontWeight: FontWeight.w900))),
                  Icon(Icons.swipe_rounded, color: cyan, size: 18),
                  SizedBox(width: 5),
                  Text('اسحب', style: TextStyle(color: muted, fontSize: 10)),
                ]),
                const SizedBox(height: 11),
                SizedBox(
                  height: 120,
                  child: PageView(
                    controller: _statsController,
                    scrollDirection: Axis.horizontal,
                    physics: const PageScrollPhysics(),
                    children: [
                      statCard('المستفيدون', '${d?['beneficiaries'] ?? 0}', Icons.people_alt_rounded, cyan),
                      statCard('المنتظرون', '${d?['queue'] ?? 0}', Icons.format_list_numbered_rounded, neon),
                      statCard('طلبات جديدة', '${d?['bookings'] ?? 0}', Icons.event_note_rounded, cyan),
                      statCard('جلسات فعالة', '${d?['running_sessions'] ?? 0}', Icons.timer_rounded, neon),
                      statCard('المستحق', money(d?['due']), Icons.request_quote_rounded, cyan),
                      statCard('المدفوع', money(d?['paid']), Icons.payments_rounded, neon),
                      statCard('حالة الأرصدة', AccountingCalculations.balanceLabel(remaining), Icons.account_balance_wallet_rounded, cyan),
                      statCard('المصروفات', money(d?['expenses']), Icons.receipt_long_rounded, neon),
                      if (systemType == 'diesel')
                        statCard('رصيد الديزل', '${diesel.toStringAsFixed(2)} لتر', Icons.local_gas_station_rounded, cyan),
                      if (systemType != 'diesel')
                        statCard('تشغيل المنظومة', '${d?['running_sessions'] ?? 0} جلسة',
                          systemType == 'solar' ? Icons.wb_sunny_rounded : Icons.bolt_rounded, neon),
                      if (systemType == 'equivalent_hybrid') ...[
                        statCard('إجمالي دخل المنظومة الشمسية', money(d?['solar_revenue']), Icons.wb_sunny_rounded, cyan),
                        statCard('إجمالي دخل منظومة الديزل', money(d?['diesel_revenue']), Icons.local_gas_station_rounded, neon),
                      ],
                    ].map((item) => Padding(
                      padding: const EdgeInsetsDirectional.only(end: 10),
                      child: item,
                    )).toList(),
                  ),
                ),
                const SizedBox(height: 23),
                Column(
                  children: [
                    SizedBox(
                      height: 410,
                      child: PageView(
                        controller: _menuReportsController,
                        physics: const PageScrollPhysics(),
                        onPageChanged: (page) => setState(() => _menuReportsPage = page),
                        children: [
                          Center(
                            child: _DashboardCircularMenu(
                              availableMenu: widget.availableMenu,
                              onOpen: widget.onOpen,
                            ),
                          ),
                          SingleChildScrollView(
                            padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 4),
                            child: _dashboardReportsCard(),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 10),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        _menuReportsIndicator(
                          label: 'الاختصارات',
                          selected: _menuReportsPage == 0,
                          onTap: () => _menuReportsController.animateToPage(
                            0,
                            duration: const Duration(milliseconds: 280),
                            curve: Curves.easeOutCubic,
                          ),
                        ),
                        const SizedBox(width: 10),
                        _menuReportsIndicator(
                          label: 'التقارير',
                          selected: _menuReportsPage == 1,
                          onTap: () => _menuReportsController.animateToPage(
                            1,
                            duration: const Duration(milliseconds: 280),
                            curve: Curves.easeOutCubic,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 3),
                    Text(
                      'اسحب يمينًا أو يسارًا للتبديل بين القائمة والتقارير',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: Colors.white.withValues(alpha: .55), fontSize: 10),
                    ),
                  ],
                ),
                const SizedBox(height: 22),
                Row(children: [
                  Container(width: 4, height: 22, decoration: BoxDecoration(color: neon, borderRadius: BorderRadius.circular(4))),
                  const SizedBox(width: 9),
                  Text('حالة التشغيل', style: TextStyle(color: scheme.onSurface, fontSize: 17, fontWeight: FontWeight.w900)),
                ]),
                const SizedBox(height: 11),
                statusPanel(
                  icon: session.isNotEmpty ? Icons.timer_rounded : Icons.timer_off_rounded,
                  color: session.isNotEmpty ? neon : cyan,
                  title: session.isEmpty ? 'لا توجد جلسة سقي حالية' : 'جلسة السقي الحالية: ${session['beneficiary_name']}',
                  subtitle: session.isEmpty ? 'المضخة متاحة لبدء عملية جديدة' : '${session['pump_name']} • بدأت ${session['actual_start']}',
                  trailing: session.isEmpty ? null : FilledButton(
                    onPressed: () => widget.onOpen(4),
                    style: FilledButton.styleFrom(backgroundColor: neon, foregroundColor: bg),
                    child: const Text('فتح الجلسة'),
                  ),
                ),
                if (systemType == 'diesel') ...[
                  const SizedBox(height: 10),
                  statusPanel(
                    icon: warning?['warning'] == true ? Icons.warning_amber_rounded : Icons.check_circle_rounded,
                    color: warning?['warning'] == true ? scheme.error : neon,
                    title: 'تنبيه الديزل',
                    subtitle: '${diesel.toStringAsFixed(2)} لتر متاح من ${warning?['capacity'] ?? 0} لتر',
                    trailing: Text(warning?['warning'] == true ? 'قريب من الحد' : 'طبيعي',
                      style: TextStyle(color: warning?['warning'] == true ? scheme.error : neon, fontSize: 10, fontWeight: FontWeight.w900)),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class QuickButton extends StatelessWidget {
  final String text;
  final IconData icon;
  final Color color;
  final VoidCallback onTap;
  const QuickButton(this.text, this.icon, this.color, this.onTap, {super.key});
  @override
  Widget build(BuildContext c) => SizedBox(
    width: 190,
    child: FilledButton.tonalIcon(
      onPressed: onTap,
      icon: Icon(icon, color: color),
      label: Text(text),
    ),
  );
}

class RecordDetailsPage extends StatefulWidget {
  final StationRepository r;
  final String kind;
  final int id;
  final String title;
  final int? userId;
  const RecordDetailsPage(
    this.r, {
    required this.kind,
    required this.id,
    required this.title,
    this.userId,
    super.key,
  });
  @override
  State<RecordDetailsPage> createState() => _RecordDetailsState();
}

class _RecordDetailsState extends State<RecordDetailsPage> {
  Map<String, Object?> data = {};
  List<Map<String, Object?>> history = [];
  List<Map<String, Object?>> irrigations = [];
  Map<String, Object?> financial = {};
  bool loading = true;
  bool canManageIrrigations = false;
  bool _irrigationActionBusy = false;
  String? loadError;
  DateTime? filterFrom, filterTo;
  String paymentMovementFilter = 'all';
  DateTime? paymentFrom, paymentTo;
  List<Map<String, Object?>> paymentReceipts = [], paymentDisbursements = [];
  final PageController _financialSummaryController = PageController(viewportFraction: .84);

  @override
  void initState() {
    super.initState();
    // Start with the complete history. Date filters are optional refinements,
    // not an automatically selected recent irrigation period.
    load();
  }

  @override
  void dispose() {
    _financialSummaryController.dispose();
    super.dispose();
  }

  List<Map<String, Object?>> _paymentRows() {
    final all = [
      ...paymentReceipts.map((x) => {...x}),
      ...paymentDisbursements.map((x) => {...x}),
    ];
    return all.where((x) {
      final group = '${x['movement_group']}';
      if (paymentMovementFilter == 'تحويلات' && !group.startsWith('تحويل')) return false;
      if (!const {'all','تحويلات'}.contains(paymentMovementFilter) && group != paymentMovementFilter) {
        return false;
      }
      final d = DateTime.tryParse('${x['date'] ?? ''}');
      if (paymentFrom != null &&
          (d == null ||
              d.isBefore(
                DateTime(
                  paymentFrom!.year,
                  paymentFrom!.month,
                  paymentFrom!.day,
                ),
              ))) {
        return false;
      }
      if (paymentTo != null &&
          (d == null ||
              d.isAfter(
                DateTime(
                  paymentTo!.year,
                  paymentTo!.month,
                  paymentTo!.day,
                  23,
                  59,
                  59,
                ),
              ))) {
        return false;
      }
      return true;
    }).toList()..sort((a, b) => '${b['date']}'.compareTo('${a['date']}'));
  }

  Future<void> pickPaymentDate(bool fromDate) async {
    final picked = await showDatePicker(
      context: context,
      firstDate: DateTime(2020),
      lastDate: DateTime(2100),
      initialDate: fromDate
          ? (paymentFrom ?? AppClock.now())
          : (paymentTo ?? AppClock.now()),
      locale: const Locale('ar'),
    );
    if (picked == null || !mounted) return;
    setState(() {
      if (fromDate) {
        paymentFrom = picked;
      } else {
        paymentTo = picked;
      }
    });
  }

  Future<void> printPaymentMethodStatement() async {
    try {
      await ReportService(widget.r).printPaymentMethodStatement(widget.id);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(friendlyError(e))),
        );
      }
    }
  }

  Widget paymentMethodMovements(BuildContext c) {
    if (widget.kind != 'payment_method') return const SizedBox.shrink();
    final rows = _paymentRows();
    final balance = PaymentMethodBalance.fromMovements(rows);
    final scheme = Theme.of(c).colorScheme;
    Widget movementCard(Map<String, Object?> x) {
      final incoming = x['movement_group'] == 'مقبوضات' || x['movement_group'] == 'تحويل وارد';
      return Container(
        margin: const EdgeInsets.only(bottom: 8),
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHighest.withValues(alpha: .38),
          borderRadius: BorderRadius.circular(18),
          border: Border.all(
            color: (incoming ? _green : _purple).withValues(alpha: .16),
          ),
        ),
        child: Row(
          children: [
            Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                color: (incoming ? _green : _purple).withValues(alpha: .12),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Icon(
                incoming ? Icons.south_west_rounded : Icons.north_east_rounded,
                color: incoming ? _green : _purple,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '${x['party_name'] ?? x['description'] ?? 'حركة'}',
                    style: const TextStyle(fontWeight: FontWeight.w900),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    '${x['date'] ?? '-'} • ${x['notes'] ?? ''}',
                    style: TextStyle(
                      fontSize: 12,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
            Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Text(
                  money(x['amount']),
                  style: const TextStyle(fontWeight: FontWeight.w900),
                ),
                const SizedBox(height: 3),
                Text(
                  x['movement_group'] == 'تحويل صادر' || x['movement_group'] == 'تحويل وارد' ? 'تحويل' : incoming ? 'مقبوضات' : 'مسلّمات',
                  style: TextStyle(
                    fontSize: 12,
                    color: incoming ? _green : _purple,
                  ),
                ),
              ],
            ),
          ],
        ),
      );
    }

    return Container(
      margin: const EdgeInsets.only(bottom: 16),
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: scheme.surface,
        borderRadius: BorderRadius.circular(26),
        border: Border.all(color: scheme.outlineVariant.withValues(alpha: .35)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.swap_vert_rounded, color: scheme.primary),
              const SizedBox(width: 10),
              const Expanded(
                child: Text(
                  'كشف حركة طريقة الدفع',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.w900),
                ),
              ),
              OutlinedButton.icon(
                onPressed: printPaymentMethodStatement,
                icon: const Icon(Icons.picture_as_pdf_rounded),
                label: const Text('PDF'),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 10,
            runSpacing: 10,
            children: [
              metric(
                c,
                'إجمالي له',
                money(balance.totalLah),
                Icons.north_east_rounded,
                _purple,
              ),
              metric(
                c,
                'إجمالي عليه',
                money(balance.totalAlayh),
                Icons.south_west_rounded,
                _green,
              ),
              metric(
                c,
                'الرصيد ${balance.directionLabel}',
                money(balance.balanceAmount),
                Icons.account_balance_wallet_rounded,
                _blue,
              ),
            ],
          ),
          const SizedBox(height: 14),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              ChoiceChip(
                label: const Text('الكل'),
                selected: paymentMovementFilter == 'all',
                onSelected: (_) =>
                    setState(() => paymentMovementFilter = 'all'),
              ),
              ChoiceChip(
                label: const Text('المقبوضات'),
                selected: paymentMovementFilter == 'مقبوضات',
                onSelected: (_) =>
                    setState(() => paymentMovementFilter = 'مقبوضات'),
              ),
              ChoiceChip(
                label: const Text('المسلّمات'),
                selected: paymentMovementFilter == 'مسلّمات',
                onSelected: (_) =>
                    setState(() => paymentMovementFilter = 'مسلّمات'),
              ),
              ChoiceChip(
                label: const Text('التحويلات'),
                selected: paymentMovementFilter == 'تحويلات',
                onSelected: (_) => setState(() => paymentMovementFilter = 'تحويلات'),
              ),
              OutlinedButton.icon(
                onPressed: () => pickPaymentDate(true),
                icon: const Icon(Icons.date_range),
                label: Text(
                  paymentFrom == null
                      ? 'من تاريخ'
                      : 'من ${DateFormat('yyyy/MM/dd').format(paymentFrom!)}',
                ),
              ),
              OutlinedButton.icon(
                onPressed: () => pickPaymentDate(false),
                icon: const Icon(Icons.event),
                label: Text(
                  paymentTo == null
                      ? 'إلى تاريخ'
                      : 'إلى ${DateFormat('yyyy/MM/dd').format(paymentTo!)}',
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          if (rows.isEmpty)
            const EmptyView('لا توجد حركة مطابقة للفلاتر')
          else
            Column(children: [for (final x in rows.take(200)) movementCard(x)]),
        ],
      ),
    );
  }

  Future<bool> _mayManagePartyIrrigations() async {
    const tables = {'beneficiary': 'beneficiaries', 'worker': 'workers', 'partner': 'partners'};
    final table = tables[widget.kind];
    if (table == null || widget.userId == null) return false;
    final rows = await widget.r.db.rawQuery(
      "SELECT 1 FROM app_users u JOIN $table party ON party.station_id=u.station_id "
      "WHERE u.id=? AND party.id=? AND u.active=1 "
      "AND u.role IN ('manager','accountant') LIMIT 1",
      [widget.userId, widget.id],
    );
    return rows.isNotEmpty;
  }

  Future<void> load() async {
    if (loadError != null && mounted) setState(() => loadError = null);
    try {
      late Map<String, Object?> d;
      List<Map<String, Object?>> h = [];
      canManageIrrigations = await _mayManagePartyIrrigations();
      switch (widget.kind) {
        case 'beneficiary':
          d = await widget.r.beneficiaryDetails(widget.id);
          // الكشف تصاعدي لحساب الرصيد الجاري؛ نعرضه الأحدث أولًا.
          h = (await widget.r.beneficiaryStatement(widget.id)).reversed.toList();
          financial = await widget.r.partyFinancialSummary(
            'beneficiary',
            widget.id,
          );
          // Match the beneficiary's always-special-rate statement in this
          // screen only; do not change the accounting/settlement balance.
          if (h.isNotEmpty) {
            final shownIrrigationTotal = h.where((row) => row['type'] == 's')
                .fold<int>(0, (sum, row) =>
                    sum + ((row['alayh'] as num?)?.round() ?? 0));
            financial = {
              ...financial,
              'irrigation_total': shownIrrigationTotal,
              'balance': h.first['balance'] ?? financial['balance'],
            };
          }
          irrigations = await widget.r.partyIrrigations(
            'beneficiary',
            widget.id,
          );
          break;
        case 'worker':
          d = (await widget.r.db.query(
            'workers',
            where: 'id=?',
            whereArgs: [widget.id],
            limit: 1,
          )).first;
          h = await widget.r.workerTransactions(widget.id);
          financial = await widget.r.partyFinancialSummary('worker', widget.id);
          irrigations = await widget.r.partyIrrigations('worker', widget.id);
          break;
        case 'partner':
          d = (await widget.r.db.query(
            'partners',
            where: 'id=?',
            whereArgs: [widget.id],
            limit: 1,
          )).first;
          h = (await widget.r.partnerTransactions(widget.id))
              .where((row) =>
                  row['reference_type'] != 'expense' &&
                  row['reference_type'] != 'petty_expense')
              .toList();
          financial = await widget.r.partyFinancialSummary(
            'partner',
            widget.id,
          );
          // Partner detail must show the same net share as the existing
          // distributable-profit report, not the gross personal accrual ledger.
          // That report already deducts station expenses and worker costs
          // (including fixed-salary accruals) before allocating partner shares.
          final profitPeriodFrom = filterFrom ?? DateTime(2020, 1, 1);
          final profitPeriodTo = filterTo ?? AppClock.now();
          final partnerProfitRows = await widget.r.report(
            'partner_profit_distribution',
            from: profitPeriodFrom,
            to: profitPeriodTo,
          );
          final partnerProfitRow = partnerProfitRows
              .where((row) => (row['id'] as num?)?.toInt() == widget.id)
              .firstOrNull;
          financial = {
            ...financial,
            'earnings': (partnerProfitRow?['net_amount'] as num?)?.round() ?? 0,
          };
          irrigations = await widget.r.partyIrrigations('partner', widget.id);
          break;
        case 'cashbox':
          d = (await widget.r.db.query(
            'cashboxes',
            where: 'id=?',
            whereArgs: [widget.id],
            limit: 1,
          )).first;
          h = await widget.r.db.query(
            'cashbox_transfers',
            where: '(from_cashbox_id=? OR to_cashbox_id=?) AND NOT (from_payment_method_id IS NOT NULL AND to_payment_method_id IS NOT NULL AND from_cashbox_id=to_cashbox_id)',
            whereArgs: [widget.id, widget.id],
            orderBy: 'date DESC',
          );
          break;
        case 'payment_method':
          d = (await widget.r.db.query(
            'payment_methods',
            where: 'id=?',
            whereArgs: [widget.id],
            limit: 1,
          )).first;
          final receipts = (await widget.r.db.rawQuery(
            '''SELECT p.id,p.date,p.amount,p.reference_number,p.notes,
                      COALESCE(b.name,w.name,pt.name,'غير محدد') party_name,
                      CASE
                        WHEN p.beneficiary_id IS NOT NULL THEN 'مقبوضات'
                        WHEN p.worker_id IS NOT NULL OR p.partner_id IS NOT NULL THEN 'مسلّمات'
                        ELSE 'غير مصنف'
                      END movement_group
               FROM payments p
               LEFT JOIN beneficiaries b ON b.id=p.beneficiary_id
               LEFT JOIN workers w ON w.id=p.worker_id
               LEFT JOIN partners pt ON pt.id=p.partner_id
               WHERE p.payment_method_id=? AND p.status='posted'
               ORDER BY p.date DESC,p.id DESC''',
            [widget.id],
          )).toList();
          final disbursements = (await widget.r.db.rawQuery(
            '''SELECT e.id,e.date,e.amount,e.title description,e.notes,
                      COALESCE(NULLIF(TRIM(b.name),''),NULLIF(TRIM(w.name),''),
                               NULLIF(TRIM(pt.name),''),NULLIF(TRIM(e.title),''),'مصروف') party_name,
                      'مسلّمات' movement_group
               FROM expenses e
               LEFT JOIN beneficiaries b ON b.id=e.beneficiary_id
               LEFT JOIN workers w ON w.id=e.worker_id
               LEFT JOIN partners pt ON pt.id=e.partner_id
               WHERE e.payment_method_id=? AND e.status='posted'
               ORDER BY e.date DESC,e.id DESC''',
            [widget.id],
          )).toList();
          final methodTransfersOut = await widget.r.db.rawQuery(
            '''SELECT t.id,t.date,t.amount,t.notes,
                      fm.name || ' ← ' || tm.name party_name,
                      'تحويل إلى ' || tm.name description,
                      'تحويل صادر' movement_group
               FROM cashbox_transfers t
               JOIN payment_methods fm ON fm.id=t.from_payment_method_id
               JOIN payment_methods tm ON tm.id=t.to_payment_method_id
               WHERE t.from_payment_method_id=? AND t.is_opening_transfer=0
               ORDER BY t.date DESC,t.id DESC''',
            [widget.id],
          );
          final methodTransfersIn = await widget.r.db.rawQuery(
            '''SELECT t.id,t.date,t.amount,t.notes,
                      fm.name || ' ← ' || tm.name party_name,
                      'تحويل من ' || fm.name description,
                      'تحويل وارد' movement_group
               FROM cashbox_transfers t
               JOIN payment_methods fm ON fm.id=t.from_payment_method_id
               JOIN payment_methods tm ON tm.id=t.to_payment_method_id
               WHERE t.to_payment_method_id=? AND t.is_opening_transfer=0
               ORDER BY t.date DESC,t.id DESC''',
            [widget.id],
          );
          receipts.addAll(methodTransfersIn);
          disbursements.addAll(methodTransfersOut);
          paymentReceipts = receipts;
          paymentDisbursements = disbursements;
          h = [
            ...receipts.map((x) => <String, Object?>{...x}),
            ...disbursements.map((x) => <String, Object?>{...x}),
          ]..sort((a, b) => '${b['date']}'.compareTo('${a['date']}'));
          break;
        case 'queue':
          d = (await widget.r.db.query(
            "SELECT q.*, b.name beneficiary_name FROM queue_entries q JOIN beneficiaries b ON b.id=q.beneficiary_id WHERE q.id=?",
            args: [widget.id],
          )).first;
          h = await widget.r.db.query(
            'audit_logs',
            where: "record_id=? AND table_name='queue_entries'",
            whereArgs: [widget.id],
            orderBy: 'created_at DESC',
          );
          break;
        case 'booking':
          d = (await widget.r.db.query(
            "SELECT b.*, x.name beneficiary_name FROM booking_requests b JOIN beneficiaries x ON x.id=b.beneficiary_id WHERE b.id=?",
            args: [widget.id],
          )).first;
          h = await widget.r.db.query(
            'audit_logs',
            where: "record_id=? AND table_name='booking_requests'",
            whereArgs: [widget.id],
            orderBy: 'created_at DESC',
          );
          break;
        case 'journal':
          d = (await widget.r.db.query(
            'journal_entries',
            where: 'id=?',
            whereArgs: [widget.id],
            limit: 1,
          )).first;
          d = {
            ...d,
            'reference_number': _refLabel(d['reference_type'], d['reference_id']),
          };
          h = await widget.r.db.query(
            "SELECT jl.*,a.name description,"
            "CASE WHEN jl.debit>0 THEN 'عليه' ELSE 'له' END"
            "||COALESCE(' • '||COALESCE(b.name,w.name,p.name),'')"
            "||COALESCE(' • '||jl.memo,'') notes "
            'FROM journal_lines jl JOIN accounts a ON a.id=jl.account_id '
            'LEFT JOIN beneficiaries b ON b.id=jl.beneficiary_id '
            'LEFT JOIN workers w ON w.id=jl.worker_id '
            'LEFT JOIN partners p ON p.id=jl.partner_id '
            'WHERE jl.journal_entry_id=? ORDER BY jl.id',
            args: [widget.id],
          );
          break;
        default:
          d = {};
      }
      if (const ['beneficiary', 'worker', 'partner'].contains(widget.kind)) {
        d = (await PartyDieselBalance.loadRows(widget.r, widget.kind, [d])).first;
      }
      if (mounted) {
        setState(() {
          data = d;
          history = h;
          if (financial.isEmpty) financial = {};
          irrigations = irrigations;
          loadError = null;
          loading = false;
        });
      }
    } catch (e, st) {
      debugPrint('RecordDetailsPage.load(${widget.kind}#${widget.id}) failed: $e\n$st');
      if (mounted) {
        setState(() {
          loadError = '$e';
          loading = false;
        });
      }
    }
  }

  String label(String k) =>
      {
        'name': 'الاسم',
        'phone': 'الهاتف',
        'jerba_number': 'رقم الجربة',
        'address': 'العنوان',
        'location': 'الموقع',
        'opening_balance': 'الرصيد الافتتاحي',
        'carried_balance': 'الرصيد المرحل',
        'pay_type': 'طريقة الاستحقاق',
        'fixed_salary': 'الراتب الثابت',
        'hourly_rate': 'أجر الساعة',
        'percentage_rate': 'النسبة',
        'ownership_mode': 'طريقة الملكية',
        'ownership_percentage': 'نسبة الملكية',
        'shares_count': 'عدد الحصص',
        'current_balance': 'الرصيد الحالي',
        'account_number': 'رقم الحساب',
        'bank_name': 'اسم البنك',
        'type': 'النوع',
        'position': 'الترتيب',
        'status': 'الحالة',
        'created_at': 'تاريخ الإنشاء',
        'date': 'التاريخ',
        'amount': 'المبلغ',
        'notes': 'الملاحظات',
        'description': 'البيان',
        'reference_number': 'المرجع',
        'debit': 'عليه',
        'credit': 'له',
        'memo': 'المذكرة',
        'beneficiary_name': 'المستفيد',
        'scheduled_start': 'بداية الموعد',
        'scheduled_end': 'نهاية الموعد',
        'cancel_reason': 'سبب الإلغاء',
        'postponed_count': 'مرات التأجيل',
        'created_by': 'أنشأ بواسطة',
      }[k] ??
      k.replaceAll('_', ' ');

  String displayValue(String k, Object? v) {
    if (v == null || v.toString().trim().isEmpty) return '-';
    if (k == 'ownership_percentage' || k == 'percentage_rate') return '$v%';
    if (k == 'shares_count' || k == 'position' || k == 'postponed_count') {
      return '$v';
    }
    if ([
      'opening_balance',
      'carried_balance',
      'fixed_salary',
      'hourly_rate',
      'current_balance',
      'amount',
      'debit',
      'credit',
    ].contains(k)) {
      return money(v);
    }
    if (k == 'pay_type') return payTypeName('$v');
    if (k == 'ownership_mode') {
      return '$v' == 'percentage' ? 'نسبة ملكية' : 'عدد حصص';
    }
    if (k == 'type') return statusName(v);
    if (k == 'status') return statusName(v);
    return '$v';
  }

  String primaryName() =>
      '${data['name'] ?? data['beneficiary_name'] ?? data['description'] ?? widget.title}';

  String kindCaption() =>
      {
        'beneficiary': 'ملف المستفيد وكشف الحساب',
        'worker': 'ملف العامل وحركات الاستحقاق والدفع',
        'partner': 'ملف الشريك وحركات حصته',
        'cashbox': 'الرصيد وحركة التحويلات',
        'payment_method': 'بيانات طريقة الدفع وحركاتها',
        'queue': 'حالة الدور وسجل الإجراءات',
        'booking': 'تفاصيل الطلب وسجل المراجعة',
        'journal': 'القيد المحاسبي وقيوده التفصيلية',
      }[widget.kind] ??
      'تفاصيل السجل';

  IconData kindIcon() =>
      {
        'beneficiary': Icons.agriculture_rounded,
        'worker': Icons.engineering_rounded,
        'partner': Icons.handshake_rounded,
        'cashbox': Icons.account_balance_wallet_rounded,
        'payment_method': Icons.payments_rounded,
        'queue': Icons.format_list_numbered_rounded,
        'booking': Icons.event_available_rounded,
        'journal': Icons.receipt_long_rounded,
      }[widget.kind] ??
      Icons.description_rounded;

  List<MapEntry<String, Object?>> fieldsFor(List<String> keys) => keys
      .where((k) => data[k] != null && data[k].toString().trim().isNotEmpty)
      .map((k) => MapEntry(k, data[k]))
      .toList();

  Widget fieldTile(BuildContext c, String k, Object? v) {
    final scheme = Theme.of(c).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 13),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: .48),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: scheme.outlineVariant.withValues(alpha: .28)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label(k),
            style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
          ),
          const SizedBox(height: 4),
          Text(
            displayValue(k, v),
            style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w800),
          ),
        ],
      ),
    );
  }

  Widget section(
    BuildContext c,
    String title,
    IconData icon,
    List<MapEntry<String, Object?>> fields,
  ) {
    if (fields.isEmpty) return const SizedBox.shrink();
    return Container(
      margin: const EdgeInsets.only(bottom: 16),
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: Theme.of(c).colorScheme.surface,
        borderRadius: BorderRadius.circular(24),
        border: Border.all(
          color: Theme.of(c).colorScheme.outlineVariant.withValues(alpha: .35),
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: .045),
            blurRadius: 24,
            offset: const Offset(0, 8),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  color: Theme.of(c).colorScheme.primaryContainer,
                  borderRadius: BorderRadius.circular(13),
                ),
                child: Icon(icon, color: Theme.of(c).colorScheme.primary),
              ),
              const SizedBox(width: 12),
              Text(
                title,
                style: const TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w900,
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          LayoutBuilder(
            builder: (_, box) {
              final columns = box.maxWidth >= 1050
                  ? 4
                  : box.maxWidth >= 700
                  ? 3
                  : box.maxWidth >= 430
                  ? 2
                  : 1;
              const gap = 10.0;
              final width = (box.maxWidth - gap * (columns - 1)) / columns;
              return Wrap(
                spacing: gap,
                runSpacing: gap,
                children: [
                  for (final f in fields)
                    SizedBox(width: width, child: fieldTile(c, f.key, f.value)),
                ],
              );
            },
          ),
        ],
      ),
    );
  }

  Widget metric(
    BuildContext c,
    String title,
    String value,
    IconData icon,
    Color color,
  ) => Container(
    constraints: const BoxConstraints(minWidth: 170),
    padding: const EdgeInsets.all(18),
    decoration: BoxDecoration(
      gradient: LinearGradient(
        begin: Alignment.topRight,
        end: Alignment.bottomLeft,
        colors: [color.withValues(alpha: .18), color.withValues(alpha: .055)],
      ),
      borderRadius: BorderRadius.circular(22),
      border: Border.all(color: color.withValues(alpha: .18)),
    ),
    child: Row(
      children: [
        Icon(icon, color: color, size: 28),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: TextStyle(
                  color: Theme.of(c).colorScheme.onSurfaceVariant,
                  fontSize: 12,
                ),
              ),
              const SizedBox(height: 3),
              Text(
                value,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w900,
                ),
              ),
            ],
          ),
        ),
      ],
    ),
  );

  Future<void> cancelManualDebt(Map<String, Object?> row) async {
    final reason = await askReason(
      context,
      'إلغاء المديونية السابقة',
      message: 'سيُعكس القيد المحاسبي ويُزال أثر المديونية من رصيد المستفيد. ${money(row['debit'])}',
    );
    if (reason == null || !mounted) return;
    final id = (row['id'] as num?)?.toInt();
    if (id == null) return;
    if (!await runGuarded(
      context,
      () => widget.r.accounting.cancelBeneficiaryDebt(id, null, reason),
    )) {
      return;
    }
    await load();
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('تم إلغاء المديونية وعكس قيدها')),
      );
    }
  }


  /// Editing posts an audited reversal plus a new balanced journal entry.
  /// The party and original date stay immutable; use cancellation and a new
  /// voucher to correct a mistaken party selection.
  Future<void> editPriorDebt(Map<String,Object?> row) async {
    final beneficiary = widget.kind == 'beneficiary';
    final voucherId = (beneficiary
        ? row['id'] : row['previous_debt_transaction_id']) as num?;
    if (voucherId == null) return;
    final oldAmount = (beneficiary
        ? row['debit'] : row['previous_debt_amount']) as num?;
    final oldNotes = beneficiary ? row['notes'] : row['previous_debt_notes'];
    final amount = TextEditingController(text: (oldAmount ?? 0).toInt().toString());
    final notes = TextEditingController(text: '${oldNotes ?? ''}');
    final ok = await showDialog<bool>(
      context:context,
      builder:(dialogContext)=>FormDialog(
        title:'تعديل المديونية السابقة',
        children:[
          const Text('سيُعكس القيد السابق ويُنشأ قيد مصحح. لا يمكن تغيير الطرف أو التاريخ؛ لإصلاح طرف خاطئ ألغِ السند ثم أضف سنداً جديداً للطرف الصحيح.'),
          TextField(
            controller:amount,keyboardType:TextInputType.number,
            decoration:const InputDecoration(labelText:'مبلغ المديونية الجديد *'),
          ),
          TextField(
            controller:notes,minLines:2,maxLines:3,
            decoration:const InputDecoration(labelText:'البيان الجديد *'),
          ),
        ],
        onSave:()=>Navigator.pop(dialogContext,
          (int.tryParse(amount.text) ?? 0)>0 && notes.text.trim().isNotEmpty),
      ),
    );
    if(ok!=true || !mounted) return;
    final success = await runGuarded(context,()=>beneficiary
      ? widget.r.accounting.reviseBeneficiaryDebt(
          debtId:voucherId.toInt(),amount:int.parse(amount.text),
          notes:notes.text.trim())
      : widget.r.accounting.revisePreviousPartyDebt(
          partyType:widget.kind,transactionId:voucherId.toInt(),
          amount:int.parse(amount.text),notes:notes.text.trim()));
    if(!success || !mounted) return;
    await load();
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('تم تصحيح المديونية بقيد عكسي وقيد جديد')),
      );
    }
  }

  Future<void> cancelPriorDebt(Map<String,Object?> row) async {
    if(widget.kind=='beneficiary') {
      await cancelManualDebt(row);
      return;
    }
    final voucherId=(row['previous_debt_transaction_id'] as num?)?.toInt();
    if(voucherId==null) return;
    final reason=await askReason(context,'إلغاء مديونية سابقة',
      message:'سيُعكس القيد المالي، ويبقى السند في سجل التدقيق. لا تُمس حركة الصندوق.');
    if(reason==null || !mounted) return;
    final success=await runGuarded(context,()=>widget.r.accounting.revisePreviousPartyDebt(
      partyType:widget.kind,transactionId:voucherId,
      cancellationReason:reason));
    if(!success || !mounted) return;
    await load();
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('تم إلغاء المديونية بقيد عكسي موثق')),
      );
    }
  }

  bool _canOpenIrrigationActions(Map<String, Object?> irrigation) =>
      canManageIrrigations &&
      widget.userId != null &&
      !_irrigationActionBusy &&
      irrigation['status'] == 'posted' &&
      irrigation['party_type'] == widget.kind;

  int? _ownedHistoryIrrigationId(Map<String, Object?> row) {
    Object? candidate;
    if (widget.kind == 'beneficiary' && row['type'] == 's' &&
        row['status'] == 'posted') {
      candidate = row['id'];
    } else if (widget.kind == 'worker' &&
        row['type'] == 'worker_irrigation_info') {
      candidate = row['irrigation_id'];
    } else if (widget.kind == 'partner' &&
        row['type'] == 'partner_irrigation_info') {
      candidate = row['reference_id'];
    } else if ((widget.kind == 'worker' || widget.kind == 'partner') &&
        row['reference_type'] == 'irrigation') {
      candidate = row['reference_id'];
    }
    final id = (candidate as num?)?.toInt();
    if (id == null) return null;
    return irrigations.any((irr) =>
      (irr['id'] as num?)?.toInt() == id && _canOpenIrrigationActions(irr))
      ? id : null;
  }

  Future<void> irrigationActions(int id) async {
    if (_irrigationActionBusy || !canManageIrrigations || widget.userId == null) return;
    setState(() => _irrigationActionBusy = true);
    try {
      final actions = PartyIrrigationActions(widget.r.db,
        userId: widget.userId!, partyType: widget.kind, partyId: widget.id, irrigationId: id);
      final changed = await showBeneficiaryIrrigationMenu(context, actions,
        onResend: () async {
          final message = await BeneficiaryIrrigationMessageService(widget.r).prepareForParty(
            userId: widget.userId!, partyType: widget.kind,
            partyId: widget.id, irrigationId: id);
          if (!mounted) return;
          await ManualMessageService.offerChoices(context,
            title: 'إعادة إرسال رسالة السقاية', recipientName: message.name,
            phone: message.phone, message: message.text,
            notice: 'البيانات من السقاية المحفوظة، والرصيد الحالي وقت التجهيز. الرصيد السابق مستعاد حسابيًا من أثر السقاية.',
          );
        },
      );
      if (changed && mounted) await load();
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(friendlyError(e))));
    } finally { if (mounted) setState(() => _irrigationActionBusy = false); }
  }

  Widget historyView(BuildContext c) {
    if (history.isEmpty) {
      return Container(
        padding: const EdgeInsets.all(28),
        decoration: BoxDecoration(
          color: Theme.of(c).colorScheme.surfaceContainerLowest,
          borderRadius: BorderRadius.circular(20),
        ),
        child: const Column(
          children: [
            Icon(Icons.timeline_rounded, size: 42),
            SizedBox(height: 8),
            Text('لا توجد حركات مرتبطة بهذا السجل'),
          ],
        ),
      );
    }
    const maxItems = 100;
    final shown = history.length < maxItems ? history.length : maxItems;
    return Column(
      children: [
        for (int i = 0; i < shown; i++)
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Expanded(
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  key: ValueKey('beneficiary-irrigation-history-${history[i]['type']}-${history[i]['id']}'),
                  onLongPress: _ownedHistoryIrrigationId(history[i]) == null
                      ? null
                      : () => irrigationActions(_ownedHistoryIrrigationId(history[i])!),
                  child: _TimelineItem(
                  first: i == 0,
                  last: i == shown - 1,
                  title: _historyTitle(history[i]),
                  subtitle: _historySub(history[i]),
                  amount: _historyAmount(history[i]),
                  ),
                ),
              ),
              if (_ownedHistoryIrrigationId(history[i]) != null)
                IconButton(
                  tooltip: 'إجراءات السقاية',
                  onPressed: _irrigationActionBusy
                      ? null
                      : () => irrigationActions(_ownedHistoryIrrigationId(history[i])!),
                  icon: const Icon(Icons.edit_note_rounded),
                ),
              if ((widget.kind == 'beneficiary' &&
                  history[i]['type'] == 'manual_debt' &&
                  history[i]['status'] == 'posted') ||
                  ((widget.kind == 'worker' || widget.kind == 'partner') &&
                   history[i]['previous_debt_transaction_id'] != null)) ...[
                IconButton(
                  tooltip: 'تعديل المديونية بقيد تصحيحي',
                  onPressed: () => editPriorDebt(history[i]),
                  icon: const Icon(Icons.edit_outlined),
                ),
                IconButton(
                  tooltip: 'إلغاء المديونية بعكس القيد',
                  onPressed: () => cancelPriorDebt(history[i]),
                  icon: Icon(Icons.undo_rounded, color: SaqiaTheme.reportError),
                ),
              ],
            ],
          ),
        if (history.length > maxItems)
          Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Text(
              'عرض أحدث $maxItems حركة من ${history.length}. استخدم «تصدير التقرير» لكامل الحركات.',
              style: TextStyle(
                color: Theme.of(c).colorScheme.onSurfaceVariant,
                fontSize: 12,
              ),
            ),
          ),
      ],
    );
  }

  /// المستفيد: الموجب = عليه. العامل/الشريك: الموجب = له (مستحق على المحطة).
  String balanceText(Object? v) {
    final n = (v as num?)?.round() ?? 0;
    return widget.kind == 'beneficiary'
        ? AccountingCalculations.balanceLabel(n)
        : AccountingCalculations.partyDueLabel(n);
  }

  Color balanceColor(int b) => widget.kind == 'beneficiary'
      ? (b > 0 ? SaqiaTheme.reportError : _green)
      : (b > 0 ? SaqiaTheme.reportWarning : (b < 0 ? SaqiaTheme.reportError : _green));

  Future<void> pickDetailDate(bool fromDate) async {
    final picked = await showDatePicker(
      context: context,
      firstDate: DateTime(2020),
      lastDate: DateTime(2100),
      initialDate: fromDate
          ? (filterFrom ?? AppClock.now())
          : (filterTo ?? AppClock.now()),
      locale: const Locale('ar'),
    );
    if (!mounted || picked == null) return;
    setState(() {
      if (fromDate) {
        filterFrom = picked;
      } else {
        filterTo = picked;
      }
    });
  }

  List<Map<String, Object?>> filteredIrrigations() => irrigations.where((x) {
    final d = DateTime.tryParse('${x['date'] ?? x['start_datetime'] ?? ''}');
    if (d == null) return true;
    if (filterFrom != null &&
        d.isBefore(
          DateTime(filterFrom!.year, filterFrom!.month, filterFrom!.day),
        )) {
      return false;
    }
    if (filterTo != null &&
        d.isAfter(
          DateTime(filterTo!.year, filterTo!.month, filterTo!.day, 23, 59, 59),
        )) {
      return false;
    }
    return true;
  }).toList();

  Future<void> printPersonReport({DateTime? from, DateTime? to}) async {
    final selectedFrom = from;
    final selectedTo = to;
    final key = widget.kind == 'worker'
        ? 'worker_transactions'
        : widget.kind == 'partner'
        ? 'partner_accounts'
        : 'beneficiary_detailed';
    try {
      // For beneficiary details, print the same statement rows already loaded
      // for this screen, keeping opening/carried balances visible with date filters.
      final sourceRows = widget.kind == 'beneficiary'
          ? history.reversed.where((row) {
              if (const ['opening_balance', 'carried_balance'].contains(row['type'])) {
                return true;
              }
              final rawDate = DateTime.tryParse('${row['date'] ?? ''}');
              if (rawDate == null) return selectedFrom == null && selectedTo == null;
              if (selectedFrom != null &&
                  rawDate.isBefore(DateTime(selectedFrom.year, selectedFrom.month, selectedFrom.day))) {
                return false;
              }
              if (selectedTo != null &&
                  rawDate.isAfter(DateTime(selectedTo.year, selectedTo.month, selectedTo.day, 23, 59, 59))) {
                return false;
              }
              return true;
            }).toList()
          : null;
      await ReportService(widget.r).printPdf(
        key,
        from: selectedFrom,
        to: selectedTo,
        beneficiaryId: widget.kind == 'beneficiary' ? widget.id : null,
        workerId: widget.kind == 'worker' ? widget.id : null,
        partnerId: widget.kind == 'partner' ? widget.id : null,
        sourceRows: sourceRows,
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('تعذر تصدير التقرير: $e')));
      }
    }
  }

  Widget financialPanel(BuildContext c) {
    if (!['beneficiary', 'worker', 'partner'].contains(widget.kind)) {
      return const SizedBox.shrink();
    }
    final minutes = (financial['irrigation_minutes'] as num?)?.round() ?? 0;
    final total = (financial['irrigation_total'] as num?)?.round() ?? 0;
    final earnings = (financial['earnings'] as num?)?.round() ?? 0;
    final paid = (financial['paid'] as num?)?.round() ?? 0;
    final balance = (financial['balance'] as num?)?.round() ?? 0;
    return Container(
      margin: const EdgeInsets.only(bottom: 16),
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topRight,
          end: Alignment.bottomLeft,
          colors: [
            Theme.of(c).colorScheme.primaryContainer.withValues(alpha: .7),
            Theme.of(c).colorScheme.surface,
          ],
        ),
        borderRadius: BorderRadius.circular(26),
        border: Border.all(
          color: Theme.of(c).colorScheme.outlineVariant.withValues(alpha: .35),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                Icons.insights_rounded,
                color: Theme.of(c).colorScheme.primary,
              ),
              const SizedBox(width: 10),
              const Text(
                'الملخص المالي والإحصائي',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.w900),
              ),
            ],
          ),
          const SizedBox(height: 14),
          Builder(
            builder: (context) {
              final items = <Widget>[
                metric(
                  c,
                  'استهلاك السقايات',
                  '$minutes دقيقة',
                  Icons.timer_outlined,
                  _cyan,
                ),
                metric(
                  c,
                  'إجمالي السقايات',
                  money(total),
                  Icons.water_drop_outlined,
                  _blue,
                ),
                if (widget.kind != 'beneficiary')
                  metric(
                    c,
                    'الاستحقاقات/الأرباح',
                    money(earnings),
                    Icons.trending_up_rounded,
                    _purple,
                  ),
                metric(
                  c,
                  'الدفعات المسددة',
                  money(paid),
                  Icons.payments_outlined,
                  _green,
                ),
                metric(
                  c,
                  'حالة الرصيد',
                  balanceText(balance),
                  Icons.account_balance_wallet_outlined,
                  balanceColor(balance),
                ),
              ];
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SizedBox(
                    height: 126,
                    child: PageView.builder(
                      scrollDirection: Axis.horizontal,
                      physics: const PageScrollPhysics(),
                      padEnds: false,
                      itemCount: items.length,
                      controller: _financialSummaryController,
                      itemBuilder: (_, index) => Padding(
                        padding: const EdgeInsetsDirectional.only(end: 10),
                        child: items[index],
                      ),
                    ),
                  ),
                  if (items.length > 1)
                    Padding(
                      padding: const EdgeInsets.only(top: 7),
                      child: Center(
                        child: Text(
                          'اسحب أفقيًا لاستعراض بطاقات الملخص • ${items.length} بطاقات',
                          style: TextStyle(
                            color: Theme.of(context)
                                .colorScheme
                                .onSurfaceVariant,
                            fontSize: 11,
                          ),
                        ),
                      ),
                    ),
                ],
              );
            },
          ),
        ],
      ),
    );
  }

  Widget irrigationTable(BuildContext c) {
    final rows = filteredIrrigations();
    return Container(
      margin: const EdgeInsets.only(bottom: 16),
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: Theme.of(c).colorScheme.surface,
        borderRadius: BorderRadius.circular(26),
        border: Border.all(
          color: Theme.of(c).colorScheme.outlineVariant.withValues(alpha: .35),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            key: null,
            children: [
              Icon(Icons.water_drop_rounded, color: _cyan),
              SizedBox(width: 10),
              Expanded(
                child: Text(
                  'السقايات المرتبطة',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.w900),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              OutlinedButton.icon(
                onPressed: () => pickDetailDate(true),
                icon: const Icon(Icons.date_range),
                label: Text(
                  filterFrom == null
                      ? 'من تاريخ'
                      : '${filterFrom!.day}/${filterFrom!.month}/${filterFrom!.year}',
                ),
              ),
              OutlinedButton.icon(
                onPressed: () => pickDetailDate(false),
                icon: const Icon(Icons.event),
                label: Text(
                  filterTo == null
                      ? 'إلى تاريخ'
                      : '${filterTo!.day}/${filterTo!.month}/${filterTo!.year}',
                ),
              ),
              if (filterFrom != null || filterTo != null)
                TextButton(
                  onPressed: () => setState(() {
                    filterFrom = null;
                    filterTo = null;
                  }),
                  child: const Text('مسح الفلاتر'),
                ),
            ],
          ),
          const SizedBox(height: 12),
          if (rows.isEmpty)
            const Padding(
              padding: EdgeInsets.all(20),
              child: Center(child: Text('لا توجد سقايات ضمن الفلتر الحالي')),
            )
          else
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: DataTable(
                columns: const [
                  DataColumn(label: Text('اليوم')),
                  DataColumn(label: Text('التاريخ')),
                  DataColumn(label: Text('التفاصيل')),
                  DataColumn(label: Text('المدة')),
                  DataColumn(label: Text('المستحق')),
                  DataColumn(label: Text('المدفوع')),
                  DataColumn(label: Text('إجراء')),
                ],
                rows: [
                  for (final x in rows)
                    DataRow(
                      key: ValueKey('beneficiary-irrigation-${x['id']}'),
                      onLongPress: _canOpenIrrigationActions(x)
                          ? () => irrigationActions((x['id'] as num).toInt())
                          : null,
                      cells: [
                        DataCell(
                          Text(
                            DateFormat('EEEE', 'ar').format(
                              DateTime.tryParse('${x['date']}') ??
                                  AppClock.now(),
                            ),
                          ),
                        ),
                        DataCell(Text('${x['date'] ?? '-'}'.split('T').first)),
                        DataCell(
                          Text(
                            '${x['system_type'] == 'equivalent_hybrid' ? (x['hybrid_source'] == 'diesel' ? 'ديزل' : x['hybrid_source'] == 'solar' ? 'شمسي' : 'النوع الثالث') : systemName('${x['system_type']}')} • ${x['notes'] ?? 'جلسة سقي'}',
                            key: ValueKey('beneficiary-irrigation-table-${x['id']}'),
                          ),
                        ),
                        DataCell(Text('${x['minutes'] ?? 0} دقيقة')),
                        DataCell(Text(money(x['total_amount']))),
                        DataCell(Text(money(x['paid_amount']))),
                        DataCell(
                          IconButton(
                            tooltip: 'تعديل السقاية وإجراءاتها',
                            onPressed: _canOpenIrrigationActions(x)
                                ? () => irrigationActions((x['id'] as num).toInt())
                                : null,
                            icon: const Icon(Icons.edit_note_rounded),
                          ),
                        ),
                      ],
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  /// Keep the existing worker/partner irrigation PDF action at the top
  /// of the record details, rather than buried below the timeline.
  Widget _irrigationPdfShortcut() {
    final worker = widget.kind == 'worker';
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Align(
        alignment: AlignmentDirectional.centerStart,
        child: ReportPdfLongPress(
  enabled: true,
  onLongPress: () => ReportPdfPreviewService.shareOnLongPress(() =>
  ReportService(widget.r).printPdf(
    'irrigations',
    workerId: widget.kind == 'worker' ? widget.id : null,
    partnerId: widget.kind == 'partner' ? widget.id : null,
    from: filterFrom,
    to: filterTo,
    systemType: 'all',
  )),
  child: OutlinedButton.icon(
          icon: const Icon(Icons.picture_as_pdf_rounded),
          label: Text(
            worker
                ? 'PDF التسقيات المرتبطة بالعامل'
                : 'PDF التسقيات المرتبطة بالشريك',
          ),
          onPressed: () async {
            try {
              await ReportService(widget.r).printPdf(
                'irrigations',
                workerId: worker ? widget.id : null,
                partnerId: worker ? null : widget.id,
                from: filterFrom,
                to: filterTo,
                systemType: 'all',
              );
            } catch (e) {
              if (mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text(friendlyError(e))),
                );
              }
            }
          },
        ),
),
      ),
    );
  }

  @override
  Widget build(BuildContext c) {
    if (loading) return const LoadingView();
    if (loadError != null) {
      return Directionality(
        textDirection: TextDirection.rtl,
        child: Scaffold(
          appBar: AppBar(title: Text(widget.title)),
          body: Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                ErrorBox('تعذر تحميل بيانات هذا السجل:\n$loadError'),
                const SizedBox(height: 12),
                FilledButton.icon(
                  onPressed: () {
                    setState(() => loading = true);
                    load();
                  },
                  icon: const Icon(Icons.refresh_rounded),
                  label: const Text('إعادة المحاولة'),
                ),
              ],
            ),
          ),
        ),
      );
    }
    if (data.isEmpty) {
      return Scaffold(
        appBar: AppBar(title: Text(widget.title)),
        body: const ErrorBox('تعذر العثور على السجل'),
      );
    }

    final name = primaryName();
    final balance = (data['balance'] is Map)
        ? ((data['balance'] as Map)['balance'] as num?)?.round()
        : null;
    final current = (data['current_balance'] as num?)?.round();
    final debit = (data['debit'] as num?)?.round();
    final credit = (data['credit'] as num?)?.round();

    final basic = fieldsFor([
      'name',
      'phone',
      'jerba_number',
      'address',
      'location',
      'beneficiary_name',
      'account_number',
      'bank_name',
      'type',
      'status',
    ]);
    final accounting = fieldsFor([
      'opening_balance',
      'carried_balance',
      'fixed_salary',
      'hourly_rate',
      'percentage_rate',
      'ownership_mode',
      'ownership_percentage',
      'shares_count',
      'current_balance',
      'position',
      'postponed_count',
    ]);
    final meta = fieldsFor([
      'date',
      'created_at',
      'scheduled_start',
      'scheduled_end',
      'reference_number',
      'description',
      'memo',
      'notes',
      'cancel_reason',
    ]);

    return Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(
        backgroundColor: Theme.of(c).scaffoldBackgroundColor,
        appBar: AppBar(
          title: Text(
            widget.kind == 'beneficiary'
                ? '$name • ${statusName(data['status'] ?? 'active')} • ${data['phone'] ?? 'لا يوجد هاتف'}'
                : widget.title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontWeight: FontWeight.w900),
          ),
          actions: [
            if (['beneficiary', 'worker', 'partner'].contains(widget.kind))
              IconButton(
                tooltip: 'تقارير PDF',
                onPressed: () async {
                  final currentSettings = await widget.r.settings();
                  if (!context.mounted) return;
                  await showPartyPdfChoices(
                    context,
                    name: widget.title,
                    dieselEnabled: const {'diesel', 'equivalent_hybrid'}
                        .contains(currentSettings['system_type'] ?? 'diesel'),
                    hybridSystem: currentSettings['system_type'] == 'equivalent_hybrid',
                    generate: (report, from, to) => report == 'cash_movements'
                      ? ReportService(widget.r).printPartyCashMovementsPdf(
                          partyType: widget.kind, partyId: widget.id,
                          from: from, to: to)
                      : report == 'diesel'
                      ? ReportService(widget.r).printPartyDieselPdf(
                          partyType: widget.kind, partyId: widget.id,
                          from: from, to: to)
                      : report == 'solar_irrigations' || report == 'diesel_irrigations'
                        ? ReportService(widget.r).printHybridPartyIrrigationsPdf(
                            partyType: widget.kind, partyId: widget.id,
                            source: report == 'solar_irrigations' ? 'solar' : 'diesel',
                            from: from, to: to)
                      : report == 'irrigations'
                        ? ReportService(widget.r).printPdf('irrigations',
                            beneficiaryId: widget.kind == 'beneficiary' ? widget.id : null,
                            workerId: widget.kind == 'worker' ? widget.id : null,
                            partnerId: widget.kind == 'partner' ? widget.id : null,
                            from: from, to: to, systemType: 'all')
                        : printPersonReport(from: from, to: to),
                  );
                },
                icon: const Icon(Icons.picture_as_pdf_rounded),
              ),
            IconButton(
              onPressed: load,
              tooltip: 'تحديث',
              icon: const Icon(Icons.refresh_rounded),
            ),
          ],
        ),
        body: ListView(
          padding: const EdgeInsets.fromLTRB(22, 12, 22, 32),
          children: [
            // Primary irrigation export action stays visible without scrolling
            // through the financial metrics and the timeline.
            if (widget.kind == 'worker' || widget.kind == 'partner')
              _irrigationPdfShortcut(),
            financialPanel(c),
            if (['beneficiary', 'worker', 'partner'].contains(widget.kind))
              irrigationTable(c),
            const SizedBox(height: 14),
            if (balance != null ||
                current != null ||
                debit != null ||
                credit != null)
              LayoutBuilder(
                builder: (_, box) {
                  final items = <Widget>[];
                  if (balance != null) {
                    items.add(
                      metric(
                        c,
                        'الرصيد',
                        AccountingCalculations.balanceLabel(balance),
                        Icons.account_balance_rounded,
                        balance > 0 ? SaqiaTheme.reportError : _green,
                      ),
                    );
                  }
                  if (current != null) {
                    items.add(
                      metric(
                        c,
                        'الرصيد الحالي',
                        money(current),
                        Icons.account_balance_wallet_rounded,
                        _blue,
                      ),
                    );
                  }
                  if (debit != null) {
                    items.add(
                      metric(
                        c,
                        'عليه',
                        money(debit),
                        Icons.arrow_downward_rounded,
                        _purple,
                      ),
                    );
                  }
                  if (credit != null) {
                    items.add(
                      metric(
                        c,
                        'له',
                        money(credit),
                        Icons.arrow_upward_rounded,
                        _green,
                      ),
                    );
                  }
                  if (items.isEmpty) return const SizedBox.shrink();
                  if (box.maxWidth < 700) {
                    return Wrap(
                      spacing: 10,
                      runSpacing: 10,
                      children: items
                          .map((x) => SizedBox(width: box.maxWidth, child: x))
                          .toList(),
                    );
                  }
                  return Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      for (int i = 0; i < items.length; i++) ...[
                        if (i > 0) const SizedBox(width: 10),
                        Expanded(child: items[i]),
                      ],
                    ],
                  );
                },
              ),
            const SizedBox(height: 16),
            if (widget.kind != 'beneficiary') ...[
              section(c, 'البيانات الأساسية', Icons.badge_rounded, basic),
              section(c, 'الأرصدة والاستحقاقات', Icons.account_balance_rounded, accounting),
              section(c, 'معلومات السجل', Icons.info_outline_rounded, meta),
            ],
            if (data['party_diesel_balance'] is num)
              PartyDieselBalance(data['party_diesel_balance'] as num),
            paymentMethodMovements(c),
            Container(
              padding: const EdgeInsets.all(20),
              decoration: BoxDecoration(
                color: Theme.of(c).colorScheme.surface,
                borderRadius: BorderRadius.circular(24),
                border: Border.all(
                  color: Theme.of(
                    c,
                  ).colorScheme.outlineVariant.withValues(alpha: .35),
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Container(
                        width: 40,
                        height: 40,
                        decoration: BoxDecoration(
                          color: Theme.of(c).colorScheme.secondaryContainer,
                          borderRadius: BorderRadius.circular(13),
                        ),
                        child: Icon(
                          Icons.timeline_rounded,
                          color: Theme.of(c).colorScheme.secondary,
                        ),
                      ),
                      const SizedBox(width: 12),
                      const Text(
                        'السجل الزمني',
                        style: TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.w900,
                        ),
                      ),
                    ],
                  ),
                  if (widget.kind == 'beneficiary') ...[
                    const SizedBox(height: 12),
                                            ReportPdfLongPress(
  enabled: true,
  onLongPress: () => ReportPdfPreviewService.shareOnLongPress(() =>
  ReportService(widget.r).printPdf('beneficiary_statement', beneficiaryId: widget.id)),
  child: OutlinedButton.icon(
                                              onPressed: () async {
                                                try {
                                                  final beneficiaryId = widget.id;
                                                  final rows = await widget.r.report(
                                                    'beneficiary_statement',
                                                    beneficiaryId: beneficiaryId,
                                                  );
                                                  if (!mounted) return;
                                                  await Navigator.push(
                                                    context,
                                                    MaterialPageRoute(
                                                      builder: (_) => ReportPreviewPage(
                                                        widget.r,
                                                        keyName: 'beneficiary_statement',
                                                        rows: rows,
                                                        filters: 'المستفيد: ${primaryName()}',
                                                        beneficiaryId: beneficiaryId,
                                                      ),
                                                    ),
                                                  );
                                                } catch (e) {
                                                  if (mounted) {
                                                    ScaffoldMessenger.of(context).showSnackBar(
                                                      SnackBar(content: Text(friendlyError(e))),
                                                    );
                                                  }
                                                }
                                              },
                                              icon: const Icon(Icons.picture_as_pdf_rounded),
                                              label: const Text('كشف الحساب'),
                                            ),
),

                  ],
                  const SizedBox(height: 16),
                  historyView(c),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  String _historyTitle(Map<String, Object?> x) =>
      '${x['description'] ?? x['type'] ?? x['title'] ?? 'حركة'}';
  String _historyDate(Object? raw) {
    final text = '${raw ?? ''}';
    final d = DateTime.tryParse(text);
    if (d == null) return text.isEmpty ? '-' : text;
    return text.length > 10
        ? DateFormat('yyyy/MM/dd HH:mm').format(d)
        : DateFormat('yyyy/MM/dd').format(d);
  }

  bool get _hasRunningBalance =>
      const ['beneficiary', 'worker', 'partner'].contains(widget.kind);

  String _historySub(Map<String, Object?> x) {
    final note = '${x['notes'] ?? x['memo'] ?? x['status'] ?? ''}'.trim();
    final rawDate = x['date'] ?? x['created_at'];
    final parts = <String>[
      if (rawDate != null && '$rawDate'.isNotEmpty) _historyDate(rawDate),
      if (note.isNotEmpty) note,
      if (_hasRunningBalance && x['balance'] is num)
        'الرصيد بعدها: ${balanceText(x['balance'])}',
    ];
    return parts.join(' • ');
  }

  String _historyAmount(Map<String, Object?> x) {
    // عامل/شريك: مبلغ موقّع (+ يزيد المستحق له، − ينقصه).
    final signed = x['signed_amount'];
    if (signed is num) {
      return '${signed >= 0 ? '+' : '−'} ${money(signed.abs())}';
    }
    // كشف المستفيد: مدين يزيد ما عليه، دائن ينقصه.
    if (x.containsKey('debit') && x.containsKey('credit') && x.containsKey('balance')) {
      final d = (x['debit'] as num?)?.round() ?? 0;
      final cr = (x['credit'] as num?)?.round() ?? 0;
      if (d > 0) return '+ ${money(d)}';
      if (cr > 0) return '− ${money(cr)}';
      return money(0);
    }
    if (x['amount'] != null) return money(x['amount']);
    final d = (x['debit'] as num?)?.round();
    final cr = (x['credit'] as num?)?.round();
    if (d == null && cr == null) return '';
    return money((d ?? 0) > 0 ? d : (cr ?? 0));
  }
}

class _TimelineItem extends StatelessWidget {
  final bool first, last;
  final String title, subtitle, amount;
  const _TimelineItem({
    required this.first,
    required this.last,
    required this.title,
    required this.subtitle,
    required this.amount,
  });
  @override
  Widget build(BuildContext c) => IntrinsicHeight(
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SizedBox(
          width: 30,
          child: Column(
            children: [
              if (!first)
                Expanded(
                  child: Container(
                    width: 2,
                    color: Theme.of(c).colorScheme.outlineVariant,
                  ),
                ),
              Container(
                width: 12,
                height: 12,
                decoration: BoxDecoration(
                  color: Theme.of(c).colorScheme.primary,
                  shape: BoxShape.circle,
                  boxShadow: [
                    BoxShadow(
                      color: Theme.of(c).colorScheme.primary.withValues(alpha: .25),
                      blurRadius: 8,
                    ),
                  ],
                ),
              ),
              if (!last)
                Expanded(
                  child: Container(
                    width: 2,
                    color: Theme.of(c).colorScheme.outlineVariant,
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Container(
            margin: const EdgeInsets.only(bottom: 12),
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: Theme.of(
                c,
              ).colorScheme.surfaceContainerHighest.withValues(alpha: .38),
              borderRadius: BorderRadius.circular(17),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: const TextStyle(fontWeight: FontWeight.w800),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        subtitle,
                        style: TextStyle(
                          fontSize: 12,
                          color: Theme.of(c).colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                if (amount.isNotEmpty)
                  Text(
                    amount,
                    style: const TextStyle(fontWeight: FontWeight.w900),
                  ),
              ],
            ),
          ),
        ),
      ],
    ),
  );
}

class BeneficiariesPage extends StatefulWidget {
  final StationRepository r;
  final int userId;
  final bool manager;
  final bool compactOnly;
  const BeneficiariesPage(
    this.r, {
    required this.userId,
    required this.manager,
    this.compactOnly = false,
    super.key,
  });
  @override
  State<BeneficiariesPage> createState() => _BeneficiariesState();
}

class _BeneficiariesState extends State<BeneficiariesPage> {
  final q = TextEditingController();
  List<Map<String, Object?>> rows = [];
  bool loading = true;
  bool sourceFromServer = false;
  bool dieselSystem = false;
  bool dieselDeliveryEnabled = false;
  bool hybridSystem = false;
  String? loadError;
  Timer? _debounce;
  int _seq = 0;
  Future<void> load() async {
    // رقم تسلسلي: نتيجة استعلام أقدم لا تكتب فوق نتيجة أحدث.
    final seq = ++_seq;
    setState(() {
      loading = true;
      loadError = null;
    });
    try {
      final x = await PartyDieselBalance.loadRows(widget.r, 'beneficiary',
          await widget.r.beneficiaries(q.text.trim()));
      final settings = await widget.r.settings();
      if (mounted && seq == _seq) {
        setState(() {
          rows = x;
          dieselSystem = settings['system_type'] == 'diesel';
          hybridSystem = settings['system_type'] == 'equivalent_hybrid';
          dieselDeliveryEnabled = const ['diesel', 'equivalent_hybrid'].contains(settings['system_type']);
          sourceFromServer = widget.r.beneficiariesFromServer;
        });
      }
    } catch (error) {
      if (mounted && seq == _seq) {
        setState(() => loadError = friendlyError(error));
      }
    } finally {
      if (mounted && seq == _seq) setState(() => loading = false);
    }
  }

  /// تأخير البحث حتى يتوقف المستخدم عن الكتابة بدل استعلام لكل حرف.
  void _onSearchChanged(String _) {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 300), load);
  }

  @override
  void dispose() {
    _debounce?.cancel();
    q.dispose();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    if (widget.compactOnly) {
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        if (!mounted) return;
        await load();
        if (!mounted) return;
        await add();
        if (mounted) Navigator.of(context).maybePop();
      });
    } else {
      load();
    }
  }


  Future<void> add() async {
    final stationType = '${(await widget.r.settings())['system_type'] ?? ''}';
    final hybridEnabled = stationType == 'equivalent_hybrid';
    final dieselEnabled = PartyDieselRate.enabledForSystemType(stationType);
    if (!mounted) {
      return;
    }
    final fuelRate = TextEditingController(text: '');
    final partnerHourlyRate = TextEditingController();
    final customHourly = TextEditingController();
    final customSolarHourly = TextEditingController();
    final customDieselHourly = TextEditingController();
    final n = TextEditingController(),
        p = TextEditingController(),
        j = TextEditingController(),
        a = TextEditingController(),
        l = TextEditingController(),
        o = TextEditingController(text: '0'),
        c = TextEditingController(text: '0');
    bool needy = false;
    String openingDirection = 'عليه';
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => FormDialog(
        title: 'إضافة مستفيد',
        children: [
          TextField(
            controller: n,
            decoration: const InputDecoration(
              labelText: 'اسم المستفيد *',
              hintText: 'الاسم الكامل',
            ),
          ),
          ContactPhoneField(
            controller: p,
            labelText: 'رقم الهاتف',
            hintText: 'رقم التواصل',
          ),
              if (dieselEnabled) PartyDieselRateField(fuelRate),
          TextField(controller: partnerHourlyRate, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'سعر الساعة الخاص بالشركاء (ريال)', helperText: 'يستبدل السعر العام في أساس احتساب الإيراد واستحقاقات العمال والشركاء لهذا الشخص، دون تغيير مبلغ السقاية عليه')),
          const ListTile(title: Text('السعر الخاص بالمستفيد (اختياري)')),
          if (hybridEnabled) ...[
            TextField(controller: customSolarHourly, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'سعر الساعة الخاص — شمسي (ريال)')),
            TextField(controller: customDieselHourly, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'سعر الساعة الخاص — ديزل (ريال)')),
          ] else
            TextField(controller: customHourly, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'سعر الساعة الخاص (ريال)', helperText: 'يُحسب بحسب مدة السقاية الفعلية')), 
          JerbaListEditor(initialValue: j.text, onChanged: (value) => j.text = value),
          TextField(
            controller: a,
            decoration: const InputDecoration(labelText: 'المنطقة'),
          ),
          TextField(
            controller: l,
            decoration: const InputDecoration(labelText: 'الموقع'),
          ),
          TextField(
            controller: o,
            keyboardType: TextInputType.number,
            decoration: const InputDecoration(labelText: 'مبلغ الرصيد الافتتاحي'),
          ),
          StatefulBuilder(
            builder: (c, s) => DropdownButtonFormField<String>(
              initialValue: openingDirection,
              decoration: const InputDecoration(labelText: 'طبيعة الرصيد الافتتاحي'),
              items: const [
                DropdownMenuItem(value: 'له', child: Text('له')),
                DropdownMenuItem(value: 'عليه', child: Text('عليه')),
              ],
              onChanged: (value) => s(() => openingDirection = value ?? 'عليه'),
            ),
          ),
          TextField(
            controller: c,
            keyboardType: TextInputType.number,
            decoration: const InputDecoration(labelText: 'الرصيد المرحل'),
          ),
          StatefulBuilder(
            builder: (c, s) => CheckboxListTile(
              value: needy,
              onChanged: (v) => s(() => needy = v ?? false),
              title: const Text('مستفيد من فئة المحتاجين'),
            ),
          ),
        ],
        onSave: () => Navigator.pop(context, n.text.trim().isNotEmpty),
      ),
    );
    if (ok == true) {
      if (!mounted) return;
      if (!await runGuarded(
        context,
        () => widget.r.createBeneficiary(
          dieselLitersPerHour: dieselEnabled ? PartyDieselRate.parseOptional(fuelRate.text) : null,
          customHourlyRate: hybridEnabled ? null : int.tryParse(customHourly.text.trim()),
          customSolarHourlyRate: hybridEnabled ? int.tryParse(customSolarHourly.text.trim()) : null,
          customDieselHourlyRate: hybridEnabled ? int.tryParse(customDieselHourly.text.trim()) : null,
          partnerHourlyRate: int.tryParse(partnerHourlyRate.text.trim()),
          name: n.text,
          phone: p.text,
          jerba: j.text,
          address: a.text,
          location: l.text,
          needy: needy,
          opening: signedOpeningBalanceForParty(
            partyKind: 'beneficiary',
            amount: int.tryParse(o.text.trim()) ?? 0,
            direction: openingDirection,
          ),
          carried: int.tryParse(c.text) ?? 0,
          userId: widget.userId,
        ),
      )) {
        return;
      }
      await load();
    }
  }

  Future<void> edit(Map<String, Object?> x) async {
    final stationType = '${(await widget.r.settings())['system_type'] ?? ''}';
    final hybridEnabled = stationType == 'equivalent_hybrid';
    final dieselEnabled = PartyDieselRate.enabledForSystemType(stationType);
    if (!mounted) {
      return;
    }
    final fuelRate = TextEditingController(text: x['diesel_liters_per_hour'] == null ? '' : DieselQuantity.format(x['diesel_liters_per_hour'] as num));
    final customHourly = TextEditingController(text: x['custom_hourly_rate'] == null ? '' : '${x['custom_hourly_rate']}');
    final legacyRate = x['custom_hourly_rate'];
    final customSolarHourly = TextEditingController(text: x['custom_solar_hourly_rate'] == null ? '${legacyRate ?? ''}' : '${x['custom_solar_hourly_rate']}');
    final customDieselHourly = TextEditingController(text: x['custom_diesel_hourly_rate'] == null ? '${legacyRate ?? ''}' : '${x['custom_diesel_hourly_rate']}');
    final partnerHourlyRate = TextEditingController(text: x['partner_hourly_rate'] == null ? '' : '${x['partner_hourly_rate']}');
    final n = TextEditingController(text: '${x['name']}'),
        p = TextEditingController(text: '${x['phone'] ?? ''}'),
        j = TextEditingController(text: '${x['jerba_number'] ?? ''}'),
        a = TextEditingController(text: '${x['address'] ?? ''}'),
        l = TextEditingController(text: '${x['location'] ?? ''}'),
        o = TextEditingController(text: '${x['opening_balance'] ?? 0}'),
        c = TextEditingController(text: '${x['carried_balance'] ?? 0}');
    bool needy = (x['is_needy'] as num?)?.toInt() == 1;
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => FormDialog(
        title: 'تعديل بيانات المستفيد',
        children: [
          TextField(
            controller: n,
            decoration: const InputDecoration(labelText: 'الاسم'),
          ),
          ContactPhoneField(controller: p, labelText: 'الهاتف'),
              if (dieselEnabled) PartyDieselRateField(fuelRate),
          TextField(controller: partnerHourlyRate, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'سعر الساعة الخاص بالشركاء (ريال)', helperText: 'يستبدل السعر العام في أساس احتساب الإيراد واستحقاقات العمال والشركاء لهذا الشخص، دون تغيير مبلغ السقاية عليه')),
          const ListTile(title: Text('أسعار خاصة بالمستفيد (اختياري)')),
          if (hybridEnabled) ...[
            TextField(controller: customSolarHourly, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'سعر الساعة الخاص — شمسي (ريال)')),
            TextField(controller: customDieselHourly, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'سعر الساعة الخاص — ديزل (ريال)')),
          ] else
            TextField(controller: customHourly, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'سعر الساعة الخاص (ريال)')),
          JerbaListEditor(initialValue: j.text, onChanged: (value) => j.text = value),
          TextField(
            controller: a,
            decoration: const InputDecoration(labelText: 'المنطقة'),
          ),
          TextField(
            controller: l,
            decoration: const InputDecoration(labelText: 'الموقع'),
          ),
          TextField(
            controller: o,
            keyboardType: TextInputType.number,
            decoration: const InputDecoration(labelText: 'الرصيد الافتتاحي'),
          ),
          TextField(
            controller: c,
            keyboardType: TextInputType.number,
            decoration: const InputDecoration(labelText: 'الرصيد المرحل'),
          ),
          StatefulBuilder(
            builder: (c, s) => CheckboxListTile(
              value: needy,
              onChanged: (v) => s(() => needy = v ?? false),
              title: const Text('مستفيد من فئة المحتاجين'),
            ),
          ),
        ],
        onSave: () => Navigator.pop(context, n.text.trim().isNotEmpty),
      ),
    );
    if (ok == true) {
      if (!mounted) return;
      if (!await runGuarded(
        context,
        () => widget.r.updateBeneficiary(x['id'] as int, {
          if (dieselEnabled) 'diesel_liters_per_hour': PartyDieselRate.parseOptional(fuelRate.text),
          'custom_hourly_rate': hybridEnabled ? null : int.tryParse(customHourly.text.trim()),
          'custom_solar_hourly_rate': hybridEnabled ? int.tryParse(customSolarHourly.text.trim()) : null,
          'custom_diesel_hourly_rate': hybridEnabled ? int.tryParse(customDieselHourly.text.trim()) : null,
          'partner_hourly_rate': int.tryParse(partnerHourlyRate.text.trim()),
          'name': n.text.trim(),
          'phone': p.text,
          'jerba_number': j.text,
          'address': a.text,
          'location': l.text,
          'is_needy': needy ? 1 : 0,
          'opening_balance': int.tryParse(o.text) ?? 0,
          'carried_balance': int.tryParse(c.text) ?? 0,
        }, widget.userId),
      )) {
        return;
      }
      await load();
    }
  }

  Future<void> remove(Map<String, Object?> x) async {
    if (!widget.manager) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('حذف السجلات متاح للمدير فقط')),
      );
      return;
    }
    final r = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => FormDialog(
        title: 'حذف منطقي للمستفيد',
        children: [
          const Text(
            'لن تُحذف السجلات المحاسبية، وسيتم إخفاء المستفيد من القوائم النشطة.',
          ),
          TextField(
            controller: r,
            decoration: const InputDecoration(labelText: 'سبب الحذف *'),
          ),
        ],
        onSave: () => Navigator.pop(context, r.text.trim().isNotEmpty),
      ),
    );
    if (ok == true) {
      if (!mounted) return;
      if (!await runGuarded(
        context,
        () => widget.r.deleteBeneficiary(x['id'] as int, widget.userId, r.text),
      )) {
        return;
      }
      await load();
    }
  }

  Future<void> details(Map<String, Object?> x) async {
    final loaded = await widget.r.beneficiaryDetails(x['id'] as int);
    if (loaded.isEmpty || !mounted) return;
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => RecordDetailsPage(
          widget.r,
          kind: 'beneficiary',
          userId: widget.userId,
          id: x['id'] as int,
          title: 'تفاصيل المستفيد',
        ),
      ),
    );
  }

  Future<void> sendAccountSummary(Map<String, Object?> x) async {
    try {
      final id = x['id'] as int;
      final balanceData = await widget.r.accounting.beneficiaryBalance(id);
      if (!mounted) return;
      final recipientName = x['name']?.toString() ?? 'المستفيد';
      final balance = balanceData['balance'] ?? 0;
      final asOf = AppClock.now();
      await ManualMessageService.offerChoices(
        context,
        title: 'إرسال كشف حساب مختصر',
        recipientName: recipientName,
        phone: x['phone']?.toString() ?? '',
        message: ManualMessageService.accountSummaryMessage(
          recipientName: recipientName,
          partyLabel: 'المستفيد',
          balanceLabel: AccountingCalculations.balanceLabel(balance),
          asOf: asOf,
        ),
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(friendlyError(e))),
        );
      }
    }
  }

  @override
  Widget build(c) => widget.compactOnly
      ? Scaffold(
          backgroundColor: Theme.of(c).scaffoldBackgroundColor,
          body: const SizedBox.shrink(),
        )
      : PageFrame(
    title: 'المستفيدون',
    subtitle: 'بحث سريع وإدارة البيانات والأرصدة وكشف الحساب',
    actions: [
      FilledButton.icon(
        onPressed: add,
        icon: const Icon(Icons.person_add),
        label: const Text('إضافة مستفيد'),
      ),
    ],
    child: Column(
      children: [
        TextField(
          controller: q,
          onChanged: _onSearchChanged,
          decoration: const InputDecoration(
            prefixIcon: Icon(Icons.search),
            labelText: 'بحث بالاسم أو الهاتف أو رقم الجربة أو الموقع',
            hintText: 'اكتب جزءًا من الاسم أو الرقم',
          ),
        ),
        const SizedBox(height: 8),
        if (sourceFromServer)
          Align(
            alignment: Alignment.centerRight,
            child: Text(
              'القائمة والرصيد من خادم Shelf؛ التفاصيل وكشوف الحركات ما زالت تعتمد على بيانات الجهاز حتى ترحيلها.',
              style: TextStyle(fontSize: 12, color: SaqiaTheme.reportPositive),
            ),
          )
        else if (widget.r.serverSessionActive)
          Align(
            alignment: Alignment.centerRight,
            child: Text(
              'الخادم غير متاح حالياً؛ تُعرض آخر بيانات محلية محفوظة. قد لا تشمل تغييرات الأجهزة الأخرى.',
              style: TextStyle(fontSize: 12, color: SaqiaTheme.reportWarning),
            ),
          ),
        if (loadError != null)
          Align(
            alignment: Alignment.centerRight,
            child: Text(loadError!, style: TextStyle(color: SaqiaTheme.reportError)),
          ),
        const SizedBox(height: 10),
        if (loading) const LinearProgressIndicator(),
        Expanded(
          child: rows.isEmpty && !loading
              ? const EmptyView('لا توجد بيانات مطابقة')
              : LayoutBuilder(
                  builder: (_, box) {
                    // Build cards lazily. The previous Wrap eagerly created
                    // every beneficiary card, even when it was far below the
                    // visible viewport.
                    return ListView.builder(
                      padding: const EdgeInsets.only(bottom: 12),
                      itemCount: rows.length,
                      itemBuilder: (context, index) {
                        final x = rows[index];
                          final b = (x['balance'] as num?)?.round() ?? 0;
                          return SizedBox(
                            width: box.maxWidth,
                            child: InkWell(
                              borderRadius: BorderRadius.circular(24),
                              onTap: () => details(x),
                              onLongPress: () => showModalBottomSheet(
                                context: context,
                                showDragHandle: true,
                                builder: (bc) => SafeArea(
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      ListTile(
                                        leading: const Icon(
                                          Icons.edit_outlined,
                                        ),
                                        title: const Text(
                                          'تعديل بيانات المستفيد',
                                        ),
                                        onTap: () {
                                          Navigator.pop(bc);
                                          edit(x);
                                        },
                                      ),
                                      if (widget.manager)
                                        ListTile(
                                          leading: Icon(
                                            Icons.delete_outline,
                                            color: SaqiaTheme.reportError,
                                          ),
                                          title: const Text('حذف'),
                                          onTap: () {
                                            Navigator.pop(bc);
                                            remove(x);
                                          },
                                        ),
                                    ],
                                  ),
                                ),
                              ),
                              child: Card(
                                margin: EdgeInsets.zero,
                                child: Padding(
                                  padding: const EdgeInsets.all(18),
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      PartyQuickActions(
                                        repository: widget.r,
                                        partyType: 'beneficiary',
                                        partyId: x['id'] as int,
                                        name: '${x['name']}',
                                        dieselEnabled: dieselDeliveryEnabled,
                                        hybridSystem: hybridSystem,
                                        onPayments: () async {
                                          await Navigator.of(context).push(MaterialPageRoute<void>(
                                            builder: (_) => PaymentsPage(widget.r, userId: widget.userId, initialTarget: 'beneficiary', initialPartyId: x['id'] as int, partyOnly: true),
                                          ));
                                          if (mounted) await load();
                                        },
                                        onDieselDelivery: () async {
                                          await Navigator.of(context).push(
                                            MaterialPageRoute<void>(
                                              builder: (_) => DieselDeliveryPage(
                                                widget.r,
                                                userId: widget.userId,
                                                initialPartyType: 'beneficiary',
                                                initialPartyId: x['id'] as int,
                                              ),
                                            ),
                                          );
                                          if (mounted) await load();
                                        },
                                        onNewIrrigation: () async {
                                          await Navigator.push(context, MaterialPageRoute<void>(
                                            builder: (_) => NewIrrigationPage(widget.r,
                                              manager: widget.manager,
                                              initialPartyType: 'beneficiary',
                                              initialPartyId: x['id'] as int,
                                              compactOnly: true,
                                            ),
                                          ));
                                          if (mounted) await load();
                                        },
                                      ),
                                      Row(
                                        children: [
                                          const CircleAvatar(
                                            child: Icon(
                                              Icons.agriculture_rounded,
                                            ),
                                          ),
                                          const SizedBox(width: 12),
                                          Expanded(
                                            child: Text(
                                              '${x['name']}',
                                              style: const TextStyle(
                                                fontSize: 17,
                                                fontWeight: FontWeight.w900,
                                              ),
                                            ),
                                          ),
                                        ],
                                      ),
                                      const SizedBox(height: 10),
                                      Text(
                                        '${x['phone'] ?? 'بدون هاتف'} • ${x['jerba_number'] ?? 'بدون رقم جربة'}',
                                        style: TextStyle(
                                          color: Theme.of(
                                            c,
                                          ).colorScheme.onSurfaceVariant,
                                        ),
                                      ),
                                      const SizedBox(height: 10),
                                      Text(
                                        AccountingCalculations.balanceLabel(b),
                                        style: TextStyle(
                                          fontWeight: FontWeight.w900,
                                          color: b > 0 ? SaqiaTheme.reportError : _green,
                                        ),
                                      ),
                                      Padding(
                                        padding: const EdgeInsets.only(top: 8),
                                        child: Wrap(
                                          spacing: 8,
                                          runSpacing: 6,
                                          children: [
                                            if (b > 0)
                                              _partyActivityAge(context, 'قبض', x['last_cash_receipt_date']),
                                            _partyActivityAge(context, 'سقاية', x['last_irrigation_date']),
                                          ],
                                        ),
                                      ),
                                      const SizedBox(height: 10),
                                      if (x['party_diesel_balance'] is num)
                                        PartyDieselBalance(x['party_diesel_balance'] as num),
                                      PartyPaymentActions(
                                        repository: widget.r,
                                        userId: widget.userId,
                                        partyType: 'beneficiary',
                                        partyId: x['id'] as int,
                                        onChanged: load,
                                      ),
                                      const SizedBox(height: 8),
                                      Align(
                                        alignment: Alignment.centerLeft,
                                        child: Wrap(
                                          spacing: 8,
                                          runSpacing: 8,
                                          children: [
                                            OutlinedButton.icon(
                                              onPressed: () => sendAccountSummary(x),
                                              icon: const Icon(Icons.send_rounded),
                                              label: const Text('إرسال الحساب المختصر'),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          );
                      },
                    );
                  },
                ),
        ),
        PartyListSummaryCard(rows: rows, partyType: 'beneficiary', title: 'ملخص المستفيدين', showDiesel: dieselDeliveryEnabled),
      ],
    ),
  );
}

enum _QuickIrrigationTimeTone { start, end, cloud }

class NewIrrigationPage extends StatefulWidget {
  final StationRepository r;
  final bool manager;
  final String? initialPartyType;
  final int? initialPartyId;
  final bool compactOnly;
  const NewIrrigationPage(this.r, {
    required this.manager,
    this.initialPartyType,
    this.initialPartyId,
    this.compactOnly = false,
    super.key,
  });
  @override
  State<NewIrrigationPage> createState() => _NewIrrigationState();
}

class _NewIrrigationState extends State<NewIrrigationPage> {
  // فتح النموذج من بطاقة شخص يعني تثبيت الطرف وإخفاء أدوات البحث فقط.
  bool get _hasLockedPartySelection =>
      widget.initialPartyType != null && widget.initialPartyId != null;
  List<Map<String, Object?>> beneficiaries = [],
      workers = [],
      partners = [],
      pumps = [],
      queue = [],
      bookings = [],
      sessions = [],
      history = [];
  int? bid, workerId, operatorWorkerId, partnerId, pumpId, queueId, bookingId, sessionId;
  String? selectedJerba;
  String partyType = 'beneficiary',
      type = 'diesel',
      queueType = 'circular',
      search = '';
  // ثابت طوال فتح نموذج السقاية الحالي، ويُعاد عند فتح نموذج سريع جديد.
  String? hybridSource;
  DateTime start = AppClock.now(),
      end = AppClock.now().add(const Duration(hours: 1));
  // يحتفظ بنهاية آخر سقاية ناجحة أثناء البقاء في شاشة السقاية فقط.
  DateTime? nextStartFromPreviousEnd;
  final paid = TextEditingController(text: '0'),
      reason = TextEditingController();
  final beneficiaryAmountOverride = TextEditingController();
  final searchController = TextEditingController();
  final searchFocusNode = FocusNode();
  final quickFormSearchFocusNode = FocusNode();
  final startTimeController = TextEditingController();
  final endTimeController = TextEditingController();
  final List<Map<String, DateTime>> cloudPeriods = [];
  final cloudQuickController = TextEditingController();
  bool quickCloudMode = false;
  DateTime selectedDate = DateTime(AppClock.now().year, AppClock.now().month, AppClock.now().day);
  String? startPeriod;
  String? endPeriod;
  // لا يُحدَّد زر فترة البداية عند فتح الشاشة؛ يبقى الاختيار محفوظاً حتى dispose.
  bool isStartSelected = false;
  int timeStep = 0;
  int minuteDiscount = 0;
  bool managerOverride = false,
      loading = true,
      saved = false,
      useSession = false;
  double partyDieselBalance = 0;
  // رصيد صاحب الحساب الحالي (مستفيد: الموجب عليه، عامل/شريك: الموجب له).
  int partyBalance = 0;
  Map<String, String> settings = {};

  /// إعداد «اشتراط تجاوز المدير»: مفعّل = المدير وحده يتجاوز مدة الانتظار.
  bool get overrideManagerOnly =>
      (settings['manager_override_required'] ?? 'true') == 'true';
  List<Map<String, Object?>> methods = [];
  int? payMethod;
  late Future<void> _initialLoadFuture;
  String? _initialPartyError;

  Future<String?> _requireHybridSource() async {
    if (type != 'equivalent_hybrid' || !mounted) return null;
    return showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => AlertDialog(
        title: const Text('مصدر تشغيل السقاية'),
        content: const Text('اختر مصدر تشغيل هذه السقاية. لا يمكن حفظها دون تحديد المصدر.'),
        actions: [
          TextButton(onPressed: () => Navigator.of(dialogContext).pop(), child: const Text('إلغاء')),
          FilledButton.icon(onPressed: () => Navigator.of(dialogContext).pop('solar'), icon: const Icon(Icons.wb_sunny_outlined), label: const Text('شمسي')),
          FilledButton.icon(onPressed: () => Navigator.of(dialogContext).pop('diesel'), icon: const Icon(Icons.local_gas_station_outlined), label: const Text('ديزل')),
        ],
      ),
    );
  }

  Future<void> _loadInitialParty() async {
    await load();
    if (!mounted) return;
    if (!widget.compactOnly && type == 'equivalent_hybrid') {
      hybridSource = await _requireHybridSource();
      if (!mounted) return;
    }
    final kind = widget.initialPartyType;
    final id = widget.initialPartyId;
    if (kind == null && id == null) return;
    final people = switch (kind) {
      'beneficiary' => beneficiaries,
      'worker' => workers,
      'partner' => partners,
      _ => <Map<String, Object?>>[],
    };
    if (id == null || !people.any((x) => x['id'] == id)) {
      setState(() => _initialPartyError = 'هذا الشخص غير متاح للسقاية في المنظومة الحالية. ارجع إلى قائمته وحدّث البيانات.');
      return;
    }
    await selectParty(kind!, id);
  }

  @override
  void initState() {
    super.initState();
    final now = AppClock.now();
    selectedDate = DateTime(now.year, now.month, now.day);
    start = DateTime(selectedDate.year, selectedDate.month, selectedDate.day, now.hour, now.minute);
    end = start.add(const Duration(hours: 1));
    startTimeController.text = _hm12(start);
    endTimeController.text = _hm12(end);
    // احتفظ بمهمة التحميل الأولى حتى ينتظرها النموذج السريع قبل فتح الحوار.
    _initialLoadFuture = _loadInitialParty();
    if (widget.compactOnly) {
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        await openQuickForm();
        if (mounted && _initialPartyError == null) {
          Navigator.of(context).pop();
        }
      });
    }
  }

  @override
  void dispose() {
    searchController.dispose();
    searchFocusNode.dispose();
    quickFormSearchFocusNode.dispose();
    startTimeController.dispose();
    endTimeController.dispose();
    paid.dispose();
    reason.dispose();
    cloudQuickController.dispose();
    super.dispose();
  }

  Future<void> load() async {
    final b = await widget.r.beneficiaries(),
        w = await widget.r.workers(),
        pt = await widget.r.partners(),
        p = await widget.r.db.query('pumps', where: 'active=1', orderBy: 'id'),
        q = await widget.r.queue(),
        bk = await widget.r.bookings(),
        ss = await widget.r.sessions(),
        st = await widget.r.settings(),
        pm = await widget.r.paymentMethods();
    if (mounted) {
      setState(() {
        methods = pm;
        // «تحديث» لا يكتب فوق اختيار المستخدم: الافتراضي فقط إن لم يوجد اختيار صالح.
        if (payMethod == null || !pm.any((x) => x['id'] == payMethod)) {
          final cashM = pm.where((x) => x['type'] == 'cash').toList();
          payMethod =
              (cashM.isNotEmpty
                      ? cashM.first
                      : (pm.isNotEmpty ? pm.first : null))?['id']
                  as int?;
        }
        beneficiaries = b;
        workers = w;
        partners = pt;
        pumps = p;
        queue = q;
        bookings = bk;
        sessions = ss;
        settings = st;
        queueType = st['queue_type'] ?? 'circular';
        if (bid != null && !b.any((x) => x['id'] == bid)) {
          bid = null;
        }
        final configured = int.tryParse(st['selected_pump_id'] ?? '');
        final chosen = p.where((x) => x['id'] == configured).toList();
        if (chosen.isNotEmpty) pumpId = chosen.first['id'] as int;
        type = st['system_type'] ?? 'diesel';
        _dropStaleLinks();
        loading = false;
      });
    }
    await _reloadParty();
  }

  /// يعيد تحميل بيانات صاحب الحساب المختار (سجل، ديزل، رصيد) دون تغيير اختياره.
  Future<void> _reloadParty() async {
    if (partyType == 'beneficiary' && bid != null) {
      await selectBeneficiary(bid!);
      return;
    }
    await _loadPartyBalance();
  }

  Future<void> _loadPartyBalance() async {
    var v = 0;
    if (partyType == 'beneficiary' && bid != null) {
      v = (await widget.r.accounting.beneficiaryBalance(bid!))['balance'] ?? 0;
    } else if (partyType == 'worker' && workerId != null) {
      v = (await widget.r.accounting.workerBalance(workerId!))['balance'] ?? 0;
    } else if (partyType == 'partner' && partnerId != null) {
      v = (await widget.r.accounting.partnerBalance(partnerId!))['balance'] ?? 0;
    }
    if (mounted) setState(() => partyBalance = v);
  }

  Future<void> _announceSelectedPartyDieselIfNeeded() async {
    final dieselSelected = type == 'diesel' ||
        (type == 'equivalent_hybrid' && hybridSource == 'diesel');
    if (!dieselSelected || !AppPrefs.current.sound) return;
    final selectedId = partyType == 'beneficiary'
        ? bid
        : partyType == 'worker'
            ? workerId
            : partyType == 'partner'
                ? partnerId
                : null;
    if (selectedId == null) return;
    final station = await widget.r.accounting.currentStationId();
    final balance = await DieselDeliveryService(widget.r.db).balance(
      station, partyType, selectedId,
    );
    if (!mounted) return;
    setState(() => partyDieselBalance = balance);
    if (balance > 0) {
      unawaited(ErpAlertAudioService.announceDieselRemaining(
        balance, enabled: AppPrefs.current.sound && AppPrefs.current.dieselAlertVoice,
      ));
    }
  }

  Future<void> selectBeneficiary(int id) async {
    final h = await widget.r.irrigations(beneficiaryId: id);
    final station = await widget.r.accounting.currentStationId();
    final dieselBalance = await DieselDeliveryService(widget.r.db).balance(
      station, 'beneficiary', id,
    );
    final bal = await widget.r.accounting.beneficiaryBalance(id);
    if (!mounted) return;
    setState(() {
      partyType = 'beneficiary';
      bid = id;
      selectedJerba = null;
      workerId = null;
      partnerId = null;
      partyBalance = bal['balance'] ?? 0;
      history = h;
      partyDieselBalance = dieselBalance;
      _dropStaleLinks();
    });
    // توحيد مسار تنبيه الديزل؛ يتحقق من النوع/المصدر الحالي ويحدّث الرصيد
    // ثم يشغّل الصوت عند وجود رصيد، بدلاً من الاعتماد على قيمة قديمة.
    unawaited(_announceSelectedPartyDieselIfNeeded());
  }

  /// اختيار صاحب الحساب من نتائج البحث الموحد دون مطالبة المستخدم بتحديد الفئة.
  Future<void> selectParty(String selectedType, int id) async {
    if (selectedType == 'beneficiary') {
      await selectBeneficiary(id);
      return;
    }
    if (selectedType == 'worker') {
      setState(() {
        partyType = 'worker';
        bid = null;
        workerId = id;
        selectedJerba = null;
        partnerId = null;
        history = [];
        partyDieselBalance = 0;
        _dropStaleLinks();
      });
    } else if (selectedType == 'partner') {
      setState(() {
        partyType = 'partner';
        bid = null;
        workerId = null;
        partnerId = id;
        selectedJerba = null;
        history = [];
        partyDieselBalance = 0;
        _dropStaleLinks();
      });
    } else {
      return;
    }
    await _loadPartyBalance();
    final station = await widget.r.accounting.currentStationId();
    final dieselBalance = await DieselDeliveryService(widget.r.db).balance(
      station, selectedType, id,
    );
    if (!mounted) return;
    setState(() => partyDieselBalance = dieselBalance);
    // بعد اختيار عامل/شريك نستخدم المسار الموحد حتى لا يفوت التنبيه
    // عند اختلاف ترتيب اختيار الشخص ومصدر التشغيل.
    unawaited(_announceSelectedPartyDieselIfNeeded());
  }

  // ---- الدور/الحجز/الجلسة: تخص المستفيد المختار فقط ----
  bool get canLink => partyType == 'beneficiary' && bid != null;
  static const _openBookingStatuses = ['scheduled', 'accepted', 'notified'];
  List<Map<String, Object?>> get linkQueue => !canLink
      ? const []
      : queue.where((x) => x['beneficiary_id'] == bid).toList();
  List<Map<String, Object?>> get linkBookings => !canLink
      ? const []
      : bookings
            .where(
              (x) =>
                  x['beneficiary_id'] == bid &&
                  _openBookingStatuses.contains('${x['status']}'),
            )
            .toList();
  List<Map<String, Object?>> get linkSessions => !canLink
      ? const []
      : sessions
            .where((x) => x['beneficiary_id'] == bid && x['status'] == 'running')
            .toList();

  /// يصفّر أي رابط (دور/حجز/جلسة) لم يعد ضمن القوائم المتاحة للطرف الحالي،
  /// فلا يبقى معرّف مختار خارج عناصر القائمة المنسدلة ولا يُرسَل لمستفيد آخر.
  void _dropStaleLinks() {
    if (queueId != null && !linkQueue.any((x) => x['id'] == queueId)) {
      queueId = null;
    }
    if (bookingId != null && !linkBookings.any((x) => x['id'] == bookingId)) {
      bookingId = null;
    }
    if (sessionId != null && !linkSessions.any((x) => x['id'] == sessionId)) {
      sessionId = null;
    }
    if (sessionId == null && !canLink) useSession = false;
  }

  /// إعادة تحميل الأدوار والحجوزات والجلسات والسجل بعد الحفظ كي لا تبقى عناصر مستهلكة.
  Future<void> _refreshAfterSave() async {
    final q = await widget.r.queue(),
        bk = await widget.r.bookings(),
        ss = await widget.r.sessions();
    if (!mounted) return;
    setState(() {
      queue = q;
      bookings = bk;
      sessions = ss;
      _dropStaleLinks();
    });
    await _reloadParty();
  }

  int get runtimeMinutes => end.difference(start).inMinutes;
  int get minutes => (runtimeMinutes - minuteDiscount).clamp(0, runtimeMinutes).toInt();
  DateTime get discountedEnd => end.subtract(Duration(minutes: minuteDiscount));
  int get cloudMin => quickCloudMode
      ? (int.tryParse(cloudQuickController.text.trim()) ?? 0)
      : cloudPeriods.fold<int>(
          0,
          (sum, p) => sum + p['end']!.difference(p['start']!).inMinutes,
        );
  int get waterRate =>
      int.tryParse(settings['diesel_hourly_water_rate'] ?? '0') ?? 0;
  double get liters {
    final list = partyType == 'beneficiary' ? beneficiaries : partyType == 'worker' ? workers : partners;
    final id = partyType == 'beneficiary' ? bid : partyType == 'worker' ? workerId : partnerId;
    final owner = list.where((row) => row['id'] == id);
    return PartyDieselRate.resolve(owner.isEmpty ? null : owner.first['diesel_liters_per_hour'],
        double.tryParse(settings['diesel_liters_per_hour'] ?? '0') ?? 0);
  }
  int get dieselPrice =>
      int.tryParse(settings['diesel_price_per_liter'] ?? '0') ?? 0;
  int get solarRate => int.tryParse(settings['solar_hourly_rate'] ?? '0') ?? 0;
  int get hybridDieselRate => int.tryParse(settings['hybrid_diesel_hourly_rate'] ?? '0') ?? 0;
  int get thirdRate => int.tryParse(settings['third_type_hourly_rate'] ?? '0') ?? 0;
  String _balLabel(int v) => partyType == 'beneficiary'
      ? AccountingCalculations.balanceLabel(v)
      : AccountingCalculations.partyDueLabel(v);

  /// هل رصيد ما بعد العملية في غير صالح المحطة/الطرف (مدين للمحطة)؟
  bool _balanceOwed(int v) => partyType == 'beneficiary' ? v > 0 : v < 0;

  Map<String, num> preview() {
    if (minutes <= 0) {
      return {
        'الإجمالي': 0,
        'المياه': 0,
        'الديزل': 0,
        'ديزل مستهلك': 0,
        'ديزل من الرصيد': 0,
        'ديزل سلفة': 0,
        'القابل للمحاسبة': 0,
        'المدفوع': 0,
        'الرصيد الحالي': partyBalance,
        'حالة الرصيد': partyBalance,
      };
    }
    final c = type == 'diesel'
        ? AccountingCalculations.diesel(
            start: start,
            end: discountedEnd,
            hourlyWaterRate: waterRate,
            litersPerHour: liters,
            dieselPrice: dieselPrice,
            cloudMinutes: 0,
            allowMidnightCrossing:
                (settings['allow_midnight_crossing'] ?? 'true') == 'true',
            rounding: settings['rounding'] ?? 'nearest',
            partialHour: settings['partial_hour'] != 'false',
            dieselRuntimeMinutes: runtimeMinutes,
          )
        : type == 'solar'
        ? AccountingCalculations.solar(
            start: start,
            end: discountedEnd,
            hourlyRate: solarRate,
            cloudMinutes: cloudMin,
            allowMidnightCrossing:
                (settings['allow_midnight_crossing'] ?? 'true') == 'true',
            rounding: settings['rounding'] ?? 'nearest',
            partialHour: settings['partial_hour'] != 'false',
          )
        : hybridSource == 'solar'
        ? AccountingCalculations.solar(
            start: start, end: discountedEnd, hourlyRate: solarRate, cloudMinutes: cloudMin,
            allowMidnightCrossing: (settings['allow_midnight_crossing'] ?? 'true') == 'true',
            rounding: settings['rounding'] ?? 'nearest', partialHour: settings['partial_hour'] != 'false',
          )
        : type == 'equivalent_hybrid' && hybridSource == 'diesel'
        ? AccountingCalculations.diesel(start: start, end: discountedEnd, hourlyWaterRate: hybridDieselRate, litersPerHour: liters, dieselPrice: 0, cloudMinutes: 0,
            allowMidnightCrossing: (settings['allow_midnight_crossing'] ?? 'true') == 'true', rounding: settings['rounding'] ?? 'nearest', partialHour: settings['partial_hour'] != 'false', dieselRuntimeMinutes: runtimeMinutes)
        : AccountingCalculations.equivalent(
            start: start,
            end: discountedEnd,
            hourlyRate: type == 'equivalent_hybrid' ? hybridDieselRate : thirdRate,
            allowMidnightCrossing:
                (settings['allow_midnight_crossing'] ?? 'true') == 'true',
            rounding: settings['rounding'] ?? 'nearest',
            partialHour: settings['partial_hour'] != 'false',
          );
    final isBeneficiary = partyType == 'beneficiary';
    final usedFuel = (type == 'diesel' || (type == 'equivalent_hybrid' && hybridSource == 'diesel')) ? c.dieselLiters : 0.0;
    final coveredFuel = isBeneficiary && (type == 'diesel' || (type == 'equivalent_hybrid' && hybridSource == 'diesel'))
        ? partyDieselBalance.clamp(0.0, usedFuel).toDouble()
        : 0.0;
    final borrowedFuel = isBeneficiary && (type == 'diesel' || (type == 'equivalent_hybrid' && hybridSource == 'diesel'))
        ? usedFuel - coveredFuel : 0.0;
    // Match recordIrrigation's active work-minute tariff in the preview.
    // Only the beneficiary sees the special price; worker and partner
    // accruals continue using the ordinary hourly basis.
    final selectedPartyRows = partyType == 'beneficiary'
        ? beneficiaries
        : partyType == 'worker' ? workers : partners;
    final selectedPartyId = partyType == 'beneficiary'
        ? bid : partyType == 'worker' ? workerId : partnerId;
    final selectedParty = selectedPartyRows.where((row) => row['id'] == selectedPartyId);
    final customHourly = isBeneficiary && selectedParty.isNotEmpty
        ? (selectedParty.first['custom_hourly_rate'] as num?)?.toInt()
        : null;
    final specialPricing = isBeneficiary &&
        settings['work_price_difference_enabled'] == 'true';
    final workMinuteRate = int.tryParse(settings['work_minute_rate'] ?? '0') ?? 0;
    int hourlyCustomAmount(int rate) {
      final hrs = settings['partial_hour'] == 'false'
          ? (c.chargeableMinutes ~/ 60).toDouble()
          : c.chargeableMinutes / 60.0;
      final raw = hrs * rate;
      return switch (settings['rounding'] ?? 'nearest') {
        'up' => raw.ceil(),
        'down' => raw.floor(),
        _ => raw.round(),
      };
    }
    final enteredBeneficiaryAmount = int.tryParse(beneficiaryAmountOverride.text.trim());
    final billedWater = enteredBeneficiaryAmount ?? (customHourly != null
        ? hourlyCustomAmount(customHourly)
        : specialPricing && workMinuteRate > 0
            ? c.chargeableMinutes * workMinuteRate
            : c.waterAmount);
    final total = billedWater;
    // الدفعة المرافقة للمستفيد فقط (الخدمة ترفضها لغيره).
    final paidValue = isBeneficiary && settings['quick_irrigation_paid_enabled'] == 'true' ? (int.tryParse(paid.text) ?? 0) : 0;
    // المستفيد: رصيده + المستحق − المدفوع (الموجب عليه).
    // العامل/الشريك: رصيده − قيمة السقاية (الموجب له).
    final after = isBeneficiary
        ? partyBalance + total - paidValue
        : partyBalance - total;
    return {
      'الإجمالي': total,
      'المياه': billedWater,
      'الديزل': 0,
      'ديزل مستهلك': usedFuel,
      'ديزل من الرصيد': coveredFuel,
      'ديزل سلفة': borrowedFuel,
      'القابل للمحاسبة': c.chargeableMinutes,
      'المدفوع': paidValue,
      'الرصيد الحالي': partyBalance,
      'حالة الرصيد': after,
    };
  }

  bool _cloudPeriodValid(
    DateTime cloudStart,
    DateTime cloudEnd, {
    int? editingIndex,
  }) {
    if (!cloudEnd.isAfter(cloudStart)) {
      msg('وقت نهاية الغيم يجب أن يكون بعد وقت بدايته');
      return false;
    }
    if (cloudStart.isBefore(start) || cloudEnd.isAfter(discountedEnd)) {
      msg('فترة الغيم يجب أن تكون داخل وقت السقاية');
      return false;
    }
    for (var i = 0; i < cloudPeriods.length; i++) {
      if (editingIndex != null && i == editingIndex) continue;
      final a = cloudPeriods[i]['start']!;
      final b = cloudPeriods[i]['end']!;
      if (cloudStart.isBefore(b) && cloudEnd.isAfter(a)) {
        msg('فترة الغيم تتداخل مع فترة غيم أخرى');
        return false;
      }
    }
    final existingTotal = cloudPeriods.fold<int>(
      0,
      (sum, period) =>
          sum + period['end']!.difference(period['start']!).inMinutes,
    );
    final replacedTotal = editingIndex == null
        ? 0
        : cloudPeriods[editingIndex]['end']!
            .difference(cloudPeriods[editingIndex]['start']!)
            .inMinutes;
    final total = existingTotal - replacedTotal +
        cloudEnd.difference(cloudStart).inMinutes;
    if (total > minutes) {
      msg('إجمالي خصم الغيم لا يمكن أن يتجاوز مدة السقاية');
      return false;
    }
    return true;
  }

  Future<void> addCloudPeriod({int? editingIndex}) async {
    if (type == 'diesel') return;
    final existing = editingIndex == null ? null : cloudPeriods[editingIndex];
    final initialStart = existing?['start'] ?? start;
    final initialEnd =
        existing?['end'] ?? start.add(const Duration(minutes: 15));
    final startController = TextEditingController(text: _hm(initialStart));
    final endController = TextEditingController(text: _hm(initialEnd));
    final quickController = TextEditingController(
      text: quickCloudMode ? cloudQuickController.text : '',
    );
    var dialogQuickMode = quickCloudMode;
    final result = await showDialog<Map<String, Object?>>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, dialogSetState) => AlertDialog(
          backgroundColor: Theme.of(context).colorScheme.tertiaryContainer,
          title: Text('إضافة غيم / حساب وقت التوقف', key: null,
              style: TextStyle(color: Theme.of(context).colorScheme.onTertiaryContainer, fontWeight: FontWeight.w900)),
          content: SingleChildScrollView(
            child: SizedBox(
              width: 380,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Text(
                    'اختر طريقة واحدة فقط لحساب خصم الغيم.',
                    style: TextStyle(fontWeight: FontWeight.w700),
                  ),
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 8,
                    children: [
                      ChoiceChip(
                        label: const Text('من البداية إلى النهاية'),
                        selected: !dialogQuickMode,
                        onSelected: (selected) {
                          if (!selected) return;
                          dialogSetState(() => dialogQuickMode = false);
                        },
                      ),
                      ChoiceChip(
                        label: const Text('الغيم السريع'),
                        selected: dialogQuickMode,
                        onSelected: (selected) {
                          if (!selected) return;
                          dialogSetState(() => dialogQuickMode = true);
                        },
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  if (dialogQuickMode)
                    TextField(
                      controller: quickController,
                      autofocus: true,
                      keyboardType: const TextInputType.numberWithOptions(
                        decimal: false,
                        signed: false,
                      ),
                      decoration: const InputDecoration(
                        labelText: 'الغيم السريع (بالدقائق)',
                        hintText: 'مثال: 10',
                        suffixText: 'دقيقة',
                      ),
                    )
                  else ...[
                    Row(children: [
                      Expanded(child: TextField(controller: startController, keyboardType: TextInputType.datetime, decoration: const InputDecoration(labelText: 'بداية الغيم (ساعة:دقيقة)', hintText: '13:10'))),
                      IconButton(tooltip: 'لاقط وقت هجين لبداية الغيم', icon: const Icon(Icons.schedule), onPressed: () async {
                        final initial = _parseCloudClock(startController.text) ?? start;
                        final selected = await _showHybridTimePicker(initial: initial, title: 'اختيار بداية الغيم', use24Hour: true, tone: _QuickIrrigationTimeTone.cloud);
                        if (selected != null) { startController.text = '${selected.hour.toString().padLeft(2, '0')}:${selected.minute.toString().padLeft(2, '0')}'; dialogSetState(() {}); }
                      }),
                    ]),
                    const SizedBox(height: 10),
                    Row(children: [
                      Expanded(child: TextField(controller: endController, keyboardType: TextInputType.datetime, decoration: const InputDecoration(labelText: 'نهاية الغيم (ساعة:دقيقة)', hintText: '13:20'))),
                      IconButton(tooltip: 'لاقط وقت هجين لنهاية الغيم', icon: const Icon(Icons.schedule), onPressed: () async {
                        final initial = _parseCloudClock(endController.text) ?? start.add(const Duration(minutes: 15));
                        final selected = await _showHybridTimePicker(initial: initial, title: 'اختيار نهاية الغيم', use24Hour: true, tone: _QuickIrrigationTimeTone.cloud);
                        if (selected != null) { endController.text = '${selected.hour.toString().padLeft(2, '0')}:${selected.minute.toString().padLeft(2, '0')}'; dialogSetState(() {}); }
                      }),
                    ]),
                    const SizedBox(height: 6),
                    const Text(
                      'استخدم صيغة 24 ساعة، مثل 13:10 إلى 13:20.',
                      style: TextStyle(fontSize: 12),
                    ),
                  ],
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('إلغاء'),
            ),
            FilledButton.icon(
              onPressed: () {
                if (dialogQuickMode) {
                  final raw = quickController.text.trim();
                  final value = int.tryParse(raw);
                  if (raw.isEmpty || value == null || value < 0 || value > minutes) {
                    ScaffoldMessenger.of(dialogContext).showSnackBar(
                      SnackBar(
                        content: Text('أدخل دقائق صحيحة من 0 إلى $minutes'),
                      ),
                    );
                    return;
                  }
                  Navigator.pop(dialogContext, {
                    'mode': 'quick',
                    'minutes': value,
                  });
                  return;
                }
int? parseClock(String raw) {
                  final match = RegExp(
                    r'^\s*(\d{1,2})\s*:\s*(\d{1,2})\s*$',
                  ).firstMatch(raw.trim());
                  if (match == null) return null;
                  final hour = int.tryParse(match.group(1)!);
                  final minute = int.tryParse(match.group(2)!);
                  if (hour == null || hour < 0 || hour > 23 ||
                      minute == null || minute < 0 || minute > 59) {
                    return null;
                  }
                  return hour * 60 + minute;
                }
                final a = parseClock(startController.text);
                final b = parseClock(endController.text);
                if (a == null || b == null || a == b) {
                  ScaffoldMessenger.of(dialogContext).showSnackBar(
                    const SnackBar(
                      content: Text('أدخل وقتي بداية ونهاية صحيحين ومختلفين'),
                    ),
                  );
                  return;
                }
                final cs = DateTime(
                  start.year, start.month, start.day, a ~/ 60, a % 60,
                );
                final ce = DateTime(
                  start.year,
                  start.month,
                  start.day + (b <= a ? 1 : 0),
                  b ~/ 60,
                  b % 60,
                );
                final duration = ce.difference(cs).inMinutes;
                if (duration <= 0 || duration > minutes) {
                  ScaffoldMessenger.of(dialogContext).showSnackBar(
                    SnackBar(
                      content: Text('مدة الغيم يجب ألا تتجاوز $minutes دقيقة'),
                    ),
                  );
                  return;
                }
                Navigator.pop(dialogContext, {
                  'mode': 'range',
                  'start': cs,
                  'end': ce,
                });
              },
              icon: const Icon(Icons.check),
              label: const Text('احتساب الغيم'),
            ),
          ],
        ),
      ),
    );
    startController.dispose();
    endController.dispose();
    quickController.dispose();
    if (!mounted || result == null) return;

    if (result['mode'] == 'quick') {
      final value = result['minutes'] as int;
      if (value > minutes) {
        msg('دقائق الغيم لا يمكن أن تتجاوز مدة السقاية');
        return;
      }
      setState(() {
        quickCloudMode = true;
        cloudPeriods.clear();
        cloudQuickController.text = '$value';
      });
      return;
    }

    final cs = result['start'] as DateTime;
    final ce = result['end'] as DateTime;
    if (!_cloudPeriodValid(cs, ce, editingIndex: editingIndex)) return;
    setState(() {
      quickCloudMode = false;
      cloudQuickController.clear();
      final item = {'start': cs, 'end': ce};
      if (editingIndex == null) {
        cloudPeriods.add(item);
      } else {
        cloudPeriods[editingIndex] = item;
      }
      cloudPeriods.sort((a, b) => a['start']!.compareTo(b['start']!));
    });
  }

  Future<TimeOfDay?> _showHybridTimePicker({
    required DateTime initial,
    required String title,
    bool use24Hour = false,
    bool confirmPeriod = false,
    String? initialPeriod,
    _QuickIrrigationTimeTone? tone,
    VoidCallback? onCloudConfirmed,
  }) async {
    final dialogBackground = switch (tone) {
      _QuickIrrigationTimeTone.start => Theme.of(context).colorScheme.primaryContainer,
      _QuickIrrigationTimeTone.end => Theme.of(context).colorScheme.secondaryContainer,
      _QuickIrrigationTimeTone.cloud => Theme.of(context).colorScheme.tertiaryContainer,
      null => null,
    };
    final headingColor = switch (tone) {
      _QuickIrrigationTimeTone.start => Theme.of(context).colorScheme.onPrimaryContainer,
      _QuickIrrigationTimeTone.end => Theme.of(context).colorScheme.onSecondaryContainer,
      _QuickIrrigationTimeTone.cloud => Theme.of(context).colorScheme.onTertiaryContainer,
      null => null,
    };
    var hour = use24Hour ? initial.hour : (initial.hour % 12 == 0 ? 12 : initial.hour % 12);
    var minute = initial.minute;
    String? period = confirmPeriod ? initialPeriod : (initial.hour < 12 ? 'am' : 'pm');
    var inputMode = false;
    final hc = TextEditingController(text: hour.toString().padLeft(2, '0'));
    final mc = TextEditingController(text: minute.toString().padLeft(2, '0'));
    final hw = FixedExtentScrollController(initialItem: hour - (use24Hour ? 0 : 1));
    final mw = FixedExtentScrollController(initialItem: minute);
    void confirmTime({bool openCloud = false}) {
      if (confirmPeriod && period == null) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('اختر صباحاً أو مساءً أولاً')));
        return;
      }
      if (inputMode) {
        final ih = int.tryParse(hc.text.trim());
        final im = int.tryParse(mc.text.trim());
        if (ih == null || ih < (use24Hour ? 0 : 1) ||
            ih > (use24Hour ? 23 : 12) || im == null || im < 0 || im > 59) {
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(
            use24Hour ? 'أدخل ساعة 00–23 ودقيقة 00–59'
                      : 'أدخل ساعة 01–12 ودقيقة 00–59')));
          return;
        }
        hour = ih;
        minute = im;
      }
      if (openCloud) onCloudConfirmed?.call();
      Navigator.of(context).pop(TimeOfDay(
        hour: use24Hour ? hour : (hour % 12) + (period == 'pm' ? 12 : 0),
        minute: minute));
    }
    final result = await showDialog<TimeOfDay>(context: context, builder: (dc) =>
      StatefulBuilder(builder: (context, ds) => AlertDialog(
        key: tone == null ? null : ValueKey('quick-time-picker-${tone.name}'),
        backgroundColor: dialogBackground,
        title: Text(title, style: TextStyle(
          color: headingColor, fontWeight: FontWeight.w900)),
        content: SizedBox(width: 340, child: Column(mainAxisSize: MainAxisSize.min, children: [
          SegmentedButton<bool>(
            segments: const [
              ButtonSegment(value: false, label: Text('التدوير'), icon: Icon(Icons.swap_vert)),
              ButtonSegment(value: true, label: Text('الكتابة'), icon: Icon(Icons.keyboard)),
            ],
            selected: {inputMode},
            onSelectionChanged: (s) => ds(() {
              inputMode = s.first;
              hc.text = hour.toString().padLeft(2, '0');
              mc.text = minute.toString().padLeft(2, '0');
            }),
          ),
          const SizedBox(height: 12),
          if (inputMode)
            Row(children: [
              Expanded(child: TextField(controller: hc, keyboardType: TextInputType.number, textAlign: TextAlign.center, maxLength: 2, decoration: const InputDecoration(labelText: 'الساعة', counterText: ''))),
              const Text(':', style: TextStyle(fontSize: 24)),
              Expanded(child: TextField(controller: mc, keyboardType: TextInputType.number, textAlign: TextAlign.center, maxLength: 2, decoration: const InputDecoration(labelText: 'الدقيقة', counterText: ''))),
            ])
          else
            SizedBox(height: 145, child: Row(children: [
              Expanded(child: Column(children: [
                const Text('الساعة'),
                Expanded(child: ListWheelScrollView.useDelegate(controller: hw, itemExtent: 40, physics: const FixedExtentScrollPhysics(),
                  onSelectedItemChanged: (i) => ds(() {
                    final previousHour = hour;
                    final nextHour = i + (use24Hour ? 0 : 1);
                    // في نظام 12 ساعة، عبور الحد بين 11 و12 يبدّل الفترة تلقائياً.
                    // بقية تغييرات الساعة لا تغيّر صباحاً/مساءً.
                    if (confirmPeriod && !use24Hour &&
                        ((previousHour == 11 && nextHour == 12) ||
                         (previousHour == 12 && nextHour == 11))) {
                      // إذا لم تُحدد الفترة بعد، اخترها تلقائياً عند عبور حد 12.
                      // بعد تحديدها، اعكسها عند كل عبور تالٍ بين 11 و12.
                      period = period == null
                          ? (nextHour == 12 ? 'pm' : 'am')
                          : (period == 'pm' ? 'am' : 'pm');
                    }
                    hour = nextHour;
                    hc.text = hour.toString().padLeft(2, '0');
                  }),
                  childDelegate: ListWheelChildBuilderDelegate(childCount: use24Hour ? 24 : 12,
                    builder: (context, i) { final v = i + (use24Hour ? 0 : 1); return Center(child: Text(v.toString().padLeft(2, '0'), style: TextStyle(fontSize: v == hour ? 24 : 18, fontWeight: v == hour ? FontWeight.bold : FontWeight.normal))); }),
                )),
              ])),
              const Text(':', style: TextStyle(fontSize: 24)),
              Expanded(child: Column(children: [
                const Text('الدقيقة'),
                Expanded(child: ListWheelScrollView.useDelegate(controller: mw, itemExtent: 40, physics: const FixedExtentScrollPhysics(),
                  onSelectedItemChanged: (v) => ds(() { minute = v; mc.text = minute.toString().padLeft(2, '0'); }),
                  childDelegate: ListWheelChildBuilderDelegate(childCount: 60,
                    builder: (context, v) => Center(child: Text(v.toString().padLeft(2, '0'), style: TextStyle(fontSize: v == minute ? 24 : 18, fontWeight: v == minute ? FontWeight.bold : FontWeight.normal))),
                ))),
              ])),
            ])),
          if (!use24Hour && confirmPeriod) ...[
            const SizedBox(height: 10),
            Wrap(spacing: 8, children: [
              ChoiceChip(label: const Text('صباحاً'), selected: period == 'am', onSelected: (_) => ds(() => period = 'am')),
              ChoiceChip(label: const Text('مساءً'), selected: period == 'pm', onSelected: (_) => ds(() => period = 'pm')),
            ]),
            const Text('يجب اختيار صباحاً أو مساءً قبل التأكيد.', style: TextStyle(fontSize: 12)),
          ],
        ])),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dc), child: const Text('إلغاء')),
          if (onCloudConfirmed != null)
            OutlinedButton.icon(
              key: const ValueKey('quick-end-cloud-button'),
              onPressed: () => confirmTime(openCloud: true),
              icon: const Icon(Icons.cloud_outlined),
              label: const Text('الغيم'),
            ),
          FilledButton.icon(
            onPressed: confirmTime,
            icon: const Icon(Icons.check),
            label: const Text('تأكيد الوقت'),
          ),
        ],
      )),
    );
    hc.dispose(); mc.dispose(); hw.dispose(); mw.dispose();
    return result;
  }

  DateTime? _parseCloudClock(String raw) {
    final match = RegExp(r'^\s*(\d{1,2})\s*:\s*(\d{1,2})\s*$').firstMatch(raw.trim());
    if (match == null) return null;
    final hour = int.tryParse(match.group(1)!);
    final minute = int.tryParse(match.group(2)!);
    if (hour == null || hour < 0 || hour > 23 || minute == null || minute < 0 || minute > 59) return null;
    return DateTime(start.year, start.month, start.day, hour, minute);
  }

  String _hm(DateTime d) =>
      '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';

  String _hm12(DateTime d) {
    final h = d.hour % 12 == 0 ? 12 : d.hour % 12;
    return '${h.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';
  }

  String _hm12Label(DateTime d) => '${_hm12(d)} ${d.hour < 12 ? 'ص' : 'م'}';

  int? _parseTimeMinutes(String raw) {
    final match = RegExp(r'^\s*(\d{1,2})\s*[:.]\s*(\d{1,2})\s*$').firstMatch(raw);
    if (match == null) return null;
    final h = int.tryParse(match.group(1)!);
    final m = int.tryParse(match.group(2)!);
    if (h == null || h < 1 || h > 12 || m == null || m < 0 || m > 59) return null;
    return h * 60 + m;
  }

  int _to24Hour(int minutes, String period) => ((minutes ~/ 60) % 12) + (period == 'pm' ? 12 : 0);
  String _oppositePeriod(String period) => period == 'am' ? 'pm' : 'am';

  void _ensureStartPeriodSelected() {
    // يختار الفترة تلقائياً عند أول تفاعل فقط، ولا يُصفّرها setState أو build.
    startPeriod ??= start.hour < 12 ? 'am' : 'pm';
    isStartSelected = true;
  }

  /// يختار وقت البداية ثم يفتح لاقط وقت النهاية مباشرةً دون الرجوع للشاشة.
  Future<void> pickStartAndThenEnd() async {
    final previousEnd = nextStartFromPreviousEnd;
    final initialStart = previousEnd ?? start;
    final pickedStart = await _showHybridTimePicker(
      initial: initialStart,
      title: 'اختيار وقت البداية',
      confirmPeriod: true,
      initialPeriod: startPeriod ?? (initialStart.hour < 12 ? 'am' : 'pm'),
    );
    if (!mounted || pickedStart == null) return;

    final chosenStart = DateTime(
      selectedDate.year, selectedDate.month, selectedDate.day,
      pickedStart.hour, pickedStart.minute,
    );
    final defaultEnd = chosenStart.add(const Duration(hours: 1));
    setState(() {
      start = chosenStart;
      startTimeController.text = _hm12(chosenStart);
      startPeriod = chosenStart.hour < 12 ? 'am' : 'pm';
      isStartSelected = true;
      end = defaultEnd;
      endTimeController.text = _hm12(defaultEnd);
      endPeriod = defaultEnd.hour < 12 ? 'am' : 'pm';
      timeStep = 1;
    });

    final pickedEnd = await _showHybridTimePicker(
      initial: defaultEnd,
      title: 'اختيار وقت النهاية',
      confirmPeriod: true,
      initialPeriod: endPeriod,
    );
    if (!mounted || pickedEnd == null) return;

    setState(() {
      end = DateTime(
        start.year, start.month, start.day,
        pickedEnd.hour, pickedEnd.minute,
      );
      if (!end.isAfter(start)) {
        end = DateTime(
          start.year, start.month, start.day + 1,
          pickedEnd.hour, pickedEnd.minute,
        );
      }
      endTimeController.text = _hm12(end);
      endPeriod = end.hour < 12 ? 'am' : 'pm';
      cloudPeriods.removeWhere(
        (p) => p['start']!.isBefore(start) || p['end']!.isAfter(end),
      );
    });
  }

  void _updateEndPeriodFromTime() {
    final a = _parseTimeMinutes(startTimeController.text);
    final b = _parseTimeMinutes(endTimeController.text);
    if (a == null || b == null || startPeriod == null) return;
    final startHour = (a ~/ 60) % 12;
    final endHour = (b ~/ 60) % 12;
    // بدّل صباحاً/مساءً فقط عند عبور حد 11 إلى 12.
    // كون وقت النهاية أصغر رقمياً من البداية لا يعني تبديل الفترة؛
    // فمثلاً 12:00 صباحاً إلى 01:00 صباحاً مدة ساعة واحدة، لا 13 ساعة.
    final crossesTwelve = startHour == 11 && endHour == 0;
    endPeriod = crossesTwelve ? _oppositePeriod(startPeriod!) : startPeriod;
  }

  void _applyManualEndTime() {
    final value = _parseTimeMinutes(endTimeController.text);
    if (value == null || endPeriod == null) {
      msg('أدخل وقت نهاية صحيحاً');
      return;
    }
    _updateEndPeriodFromTime();
    final hour = _to24Hour(value, endPeriod!);
    final endClock = hour * 60 + value % 60;
    final startClock = start.hour * 60 + start.minute;
    final dayOffset = endClock <= startClock ? 1 : 0;
    end = DateTime(selectedDate.year, selectedDate.month, selectedDate.day + dayOffset, hour, value % 60);
    cloudPeriods.removeWhere((p) => p['start']!.isBefore(start) || p['end']!.isAfter(end));
  }

  Future<void> nextTimeStep() async {
    if (timeStep == 0) {
      setState(_ensureStartPeriodSelected);
      final value = _parseTimeMinutes(startTimeController.text);
      if (value == null) {
        msg('أدخل وقت بداية صحيحاً مثل 08:30');
        return;
      }

      final hour = _to24Hour(value, startPeriod!);
      final chosenStart = DateTime(
        selectedDate.year, selectedDate.month, selectedDate.day, hour, value % 60,
      );
      final defaultEnd = chosenStart.add(const Duration(hours: 1));
      setState(() {
        start = chosenStart;
        // التالي ينقل مباشرةً إلى لاقط الساعة الدوارة لوقت النهاية.
        end = defaultEnd;
        endTimeController.text = _hm12(defaultEnd);
        endPeriod = defaultEnd.hour < 12 ? 'am' : 'pm';
        timeStep = 1;
        minuteDiscount = 0;
      });

      final picked = await _showHybridTimePicker(
        initial: end,
        title: 'اختيار وقت النهاية',
        confirmPeriod: true,
        // يبدأ صباحاً/مساءً بما يتوافق مع نهاية الساعة الافتراضية،
        // ويتبدل تلقائياً عند تدوير الساعة عبر 11 ↔ 12.
        initialPeriod: endPeriod,
      );
      if (picked != null && mounted) {
        setState(() {
          end = DateTime(
            start.year, start.month, start.day, picked.hour, picked.minute,
          );
          if (!end.isAfter(start)) {
            end = DateTime(
              start.year, start.month, start.day + 1, picked.hour, picked.minute,
            );
          }
          endTimeController.text = _hm12(end);
          endPeriod = end.hour < 12 ? 'am' : 'pm';
          cloudPeriods.removeWhere(
            (p) => p['start']!.isBefore(start) || p['end']!.isAfter(end),
          );
        });
      }
    } else if (timeStep == 1) {
      final value = _parseTimeMinutes(endTimeController.text);
      if (value == null) {
        msg('أدخل وقت نهاية صحيحاً مثل 09:30');
        return;
      }
      setState(() {
        _applyManualEndTime();
        minuteDiscount = 0;
        if (minutes > 0) timeStep = 2;
      });
      if (minutes <= 0) {
        msg('وقت النهاية يجب أن يكون بعد وقت البداية');
        unawaited(ErpAlertAudioService.endBeforeStart(enabled: AppPrefs.current.sound && AppPrefs.current.endBeforeStartVoice));
      }
    } else {
      setState(() => timeStep = 0);
    }
  }

  Future<void> pickDate(bool isStart) async {
    final d = await showDatePicker(
      context: context,
      firstDate: DateTime(2020),
      lastDate: DateTime(2100),
      initialDate: selectedDate,
      locale: const Locale('ar'),
      helpText: 'اختيار تاريخ السقاية',
    );
    if (d == null) return;
    setState(() {
      selectedDate = DateTime(d.year, d.month, d.day);
      minuteDiscount = 0;
      start = DateTime(selectedDate.year, selectedDate.month, selectedDate.day, start.hour, start.minute);
      final startClock = start.hour * 60 + start.minute;
      final endClock = end.hour * 60 + end.minute;
      final dayOffset = endClock <= startClock ? 1 : 0;
      end = DateTime(selectedDate.year, selectedDate.month, selectedDate.day + dayOffset, end.hour, end.minute);
      cloudPeriods.clear();
    });
  }

  /// يفتح نموذجاً مختصراً من الفقاعة العائمة داخل نفس حالة السقاية؛
  /// الحفظ يستدعي save() نفسها حتى تبقى قاعدة البيانات والقيود المحاسبية موحدة.
  Future<void> openQuickForm() async {
    if (!mounted || saved) return;
    hybridSource = null;

    // كل مرة يفتح فيها النموذج العائم يبدأ بتاريخ اليوم؛ ويظل التاريخ
    // الذي يختاره المستخدم ثابتاً طوال عمر هذا الفورم فقط.
    final today = AppClock.now();
    selectedDate = DateTime(today.year, today.month, today.day);
    start = DateTime(selectedDate.year, selectedDate.month, selectedDate.day, start.hour, start.minute);
    if (!end.isAfter(start)) end = start.add(const Duration(hours: 1));

    // كانت الفقاعة تستدعي هذه الدالة بعد أول إطار، وغالباً كان load()
    // ما يزال يجلب البيانات؛ شرط loading السابق كان ينهي الدالة بصمت.
    // انتظر التحميل الأول بدلاً من إسقاط طلب فتح النموذج.
    try {
      await _initialLoadFuture;
    } catch (e) {
      if (mounted) msg('تعذر تحميل بيانات السقاية: ${friendlyError(e)}');
      return;
    }
    if (!mounted || loading || saved || _initialPartyError != null) return;
    if (type == 'equivalent_hybrid') {
      hybridSource = await _requireHybridSource();
      if (!mounted || hybridSource == null) return;
      await _announceSelectedPartyDieselIfNeeded();
    }

    var quickMode = 'irrigation';
    final quickHoursController = TextEditingController(text: '1');
    final quickMinutesController = TextEditingController(text: '0');
    final quickRateController = TextEditingController();
    var downtimeStart = start;
    var downtimeEnd = end;
    final downtimeNotesController = TextEditingController();
    Future<DateTime?> pickDowntimeDateTime(DateTime current, String label) async {
      final date = await showDatePicker(context: context, firstDate: DateTime(2020),
        lastDate: DateTime(2100), initialDate: current, locale: const Locale('ar'),
        helpText: 'تاريخ $label');
      if (date == null || !mounted) return null;
      final time = await showTimePicker(context: context, initialTime: TimeOfDay.fromDateTime(current),
        helpText: 'وقت $label');
      if (time == null || !mounted) return null;
      return DateTime(date.year,date.month,date.day,time.hour,time.minute);
    }
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, dialogSetState) {
          final matches = <Map<String, Object?>>[
            ...beneficiaries.map((x) => <String, Object?>{'type': 'beneficiary', 'row': x}),
            ...workers.map((x) => <String, Object?>{'type': 'worker', 'row': x}),
            ...partners.map((x) => <String, Object?>{'type': 'partner', 'row': x}),
          ].where((item) {
            final row = item['row'] as Map<String, Object?>;
            return _matchesSearch(row['name'], search);
          }).toList();
          Future<void> chooseTime(bool isStart) async {
            var openCloudAfterEnd = false;
            final picked = await _showHybridTimePicker(
              initial: isStart ? start : end,
              title: isStart ? 'اختيار وقت البداية' : 'اختيار وقت النهاية',
              confirmPeriod: true,
              tone: isStart
                  ? _QuickIrrigationTimeTone.start
                  : _QuickIrrigationTimeTone.end,
              initialPeriod: (isStart ? start.hour : end.hour) < 12 ? 'am' : 'pm',
              onCloudConfirmed: !isStart && type != 'diesel' && (type != 'equivalent_hybrid' || hybridSource == 'solar')
                  ? () => openCloudAfterEnd = true
                  : null,
            );
            if (picked == null || !mounted || !dialogContext.mounted) return;
            setState(() {
              if (isStart) {
                start = DateTime(selectedDate.year, selectedDate.month, selectedDate.day, picked.hour, picked.minute);
                startTimeController.text = _hm12(start);
                if (!end.isAfter(start)) end = start.add(const Duration(hours: 1));
                endTimeController.text = _hm12(end);
              } else {
                end = DateTime(start.year, start.month, start.day, picked.hour, picked.minute);
                if (!end.isAfter(start)) end = DateTime(start.year, start.month, start.day + 1, picked.hour, picked.minute);
                endTimeController.text = _hm12(end);
              }
              timeStep = 2;
              minuteDiscount = 0; // تغيير أوقات التشغيل يلغي خصم الدقائق السابق.
              cloudPeriods.removeWhere((p) => p['start']!.isBefore(start) || p['end']!.isAfter(end));
            });
                        dialogSetState(() {});
            // Voice confirmation is queued in the background so it never delays
            // the transition from the start picker to the end picker.
            IrrigationTimeVoiceService.announce(
              isStart ? start : end,
              isStart: isStart,
              enabled: AppPrefs.current.sound && AppPrefs.current.irrigationTimeVoice,
            );
            if (isStart) {
              // Keep the quick form open and continue immediately to its existing end picker.
              await chooseTime(false);
            } else if (openCloudAfterEnd && mounted && dialogContext.mounted) {
              // Open the same cloud form, after accepting the selected end time.
              await addCloudPeriod();
              if (mounted && dialogContext.mounted) dialogSetState(() {});
            }
          }
          return AlertDialog(
            title: const Text('إضافة سجل'),
            content: SizedBox(
              width: 420,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Wrap(spacing: 8, children: [
                      ChoiceChip(label: const Text('سقاية'), selected: quickMode == 'irrigation',
                        onSelected: (_) { quickMode='irrigation'; dialogSetState(() {}); }),
                      ChoiceChip(label: const Text('طفّي'), selected: quickMode == 'downtime',
                        onSelected: (_) { quickMode='downtime'; dialogSetState(() {}); }),
                      ChoiceChip(label: const Text('سقاية سريعة'), selected: quickMode == 'quick_irrigation',
                        onSelected: (_) { quickMode='quick_irrigation'; dialogSetState(() {}); }),
                    ]),
                    const SizedBox(height: 10),
                    if (quickMode == 'quick_irrigation') ...[
                      const Text('مدة السقاية السريعة', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 17)),
                      Row(children: [
                        Expanded(child: TextField(controller: quickHoursController, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'عدد الساعات', border: OutlineInputBorder()), onChanged: (_) => dialogSetState(() {}))),
                        const SizedBox(width: 8),
                        Expanded(child: TextField(controller: quickMinutesController, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'عدد الدقائق', border: OutlineInputBorder()), onChanged: (_) => dialogSetState(() {}))),
                      ]),
                      const SizedBox(height: 8),
                      TextField(controller: quickRateController, keyboardType: TextInputType.number,
                        decoration: const InputDecoration(labelText: 'سعر الساعة المتفق عليه (اختياري)', helperText: 'اتركه فارغًا لاستخدام سعر الساعة المسجل في إعدادات النظام', border: OutlineInputBorder())),

                    ],
                    if (quickMode == 'downtime') ...[
                      const Text('تسجيل فترة طافية', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 17)),
                      OutlinedButton.icon(onPressed: () async {
                        final value=await pickDowntimeDateTime(downtimeStart,'بداية الطفّي');
                        if(value==null||!dialogContext.mounted)return;
                        downtimeStart=value;
                        if(!downtimeEnd.isAfter(downtimeStart))downtimeEnd=downtimeStart.add(const Duration(hours:1));
                        dialogSetState(() {});
                      }, icon: const Icon(Icons.schedule), label: Text('من: ${DateFormat('yyyy/MM/dd').format(downtimeStart)} • ${_hm12Label(downtimeStart)}')),
                      OutlinedButton.icon(onPressed: () async {
                        final value=await pickDowntimeDateTime(downtimeEnd,'نهاية الطفّي');
                        if(value==null||!dialogContext.mounted)return;
                        downtimeEnd=value;
                        dialogSetState(() {});
                      }, icon: const Icon(Icons.av_timer), label: Text('إلى: ${DateFormat('yyyy/MM/dd').format(downtimeEnd)} • ${_hm12Label(downtimeEnd)}')),
                      TextField(controller: downtimeNotesController, maxLines: 2,
                        decoration: const InputDecoration(labelText: 'ملاحظات (اختياري)', border: OutlineInputBorder())),
                    ] else ...[
                    const Text('بطاقة وقت التشغيل', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 17)),
                    if (type == 'equivalent_hybrid') ...[
                      const SizedBox(height: 10),
                      DropdownButtonFormField<String>(
                        value: hybridSource,
                        decoration: const InputDecoration(labelText: 'مصدر تشغيل هذه السقاية', border: OutlineInputBorder()),
                        items: const [DropdownMenuItem(value: 'diesel', child: Text('ديزل')), DropdownMenuItem(value: 'solar', child: Text('طاقة شمسية'))],
                        onChanged: hybridSource == null ? (value) { setState(() { hybridSource = value; if (value == 'diesel') { cloudPeriods.clear(); cloudQuickController.clear(); quickCloudMode = false; } }); dialogSetState(() {}); } : null,
                      ),
                      if (settings['third_type_cross_source_overlap_enabled'] == 'true') const Padding(padding: EdgeInsets.only(top: 6), child: Text('تداخل الديزل والشمس مسموح فقط عند اختلاف المصدر. السقايات من المصدر نفسه لا تتداخل.', style: TextStyle(fontSize: 12))),
                    ],
                    const SizedBox(height: 10),
                    OutlinedButton.icon(
                      onPressed: () async {
                        final pickedDate = await showDatePicker(
                          context: context,
                          initialDate: selectedDate,
                          firstDate: DateTime(2020),
                          lastDate: DateTime(2100),
                          locale: const Locale('ar'),
                          helpText: 'اختيار تاريخ السقاية',
                        );
                        if (pickedDate == null || !mounted) return;
                        setState(() {
                          selectedDate = DateTime(pickedDate.year, pickedDate.month, pickedDate.day);
                          start = DateTime(selectedDate.year, selectedDate.month, selectedDate.day, start.hour, start.minute);
                          final startClock = start.hour * 60 + start.minute;
                          final endClock = end.hour * 60 + end.minute;
                          final dayOffset = endClock <= startClock ? 1 : 0;
                          end = DateTime(selectedDate.year, selectedDate.month, selectedDate.day + dayOffset, end.hour, end.minute);
                          cloudPeriods.clear();
                        });
                        dialogSetState(() {});
                      },
                      icon: const Icon(Icons.calendar_month_rounded),
                      label: Text('تاريخ السقاية: ${DateFormat('yyyy/MM/dd', 'ar').format(selectedDate)}'),
                    ),
                    const SizedBox(height: 8),
                    if (!_hasLockedPartySelection)
                    TextField(
                      controller: searchController,
                      focusNode: quickFormSearchFocusNode,
                      autofocus: true,
                      onChanged: (v) {
                        setState(() => search = v);
                        dialogSetState(() {});
                      },
                      decoration: const InputDecoration(
                        prefixIcon: Icon(Icons.search),
                        labelText: 'ابحث عن مستفيد أو عامل أو شريك',
                        hintText: 'اكتب الاسم لعرض جميع الأنواع',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    if (!_hasLockedPartySelection && matches.isNotEmpty)
                      Container(
                        constraints: const BoxConstraints(maxHeight: 150),
                        margin: const EdgeInsets.only(top: 6),
                        decoration: BoxDecoration(border: Border.all(color: Theme.of(context).dividerColor), borderRadius: BorderRadius.circular(10)),
                        child: ListView.builder(
                          shrinkWrap: true,
                          itemCount: matches.length,
                          itemBuilder: (context, i) {
                            final result = matches[i];
                            final item = result['row'] as Map<String, Object?>;
                            final itemType = result['type'] as String;
                            final id = item['id'] as int?;
                            final typeLabel = itemType == 'beneficiary'
                                ? 'مستفيد'
                                : itemType == 'worker' ? 'عامل' : 'شريك';
                            final selected = itemType == partyType &&
                                (itemType == 'beneficiary' ? bid == id
                                    : itemType == 'worker' ? workerId == id
                                    : partnerId == id);
                            return ListTile(
                              dense: true,
                              leading: Icon(itemType == 'beneficiary'
                                  ? Icons.person_outline_rounded
                                  : itemType == 'worker'
                                      ? Icons.engineering_rounded
                                      : Icons.groups_rounded),
                              title: Text('${item['name'] ?? 'غير معروف'}'),
                              subtitle: Text(typeLabel),
                              selected: selected,
                              trailing: selected ? const Icon(Icons.check_circle_rounded) : null,
                              onTap: () async {
                                if (id == null) return;
                                await selectParty(itemType, id);
                                if (!mounted) return;
                                searchController.text = '${item['name'] ?? ''}';
                                setState(() => search = searchController.text);
                                dialogSetState(() {});
                              },
                            );
                          },
                        ),
                      ),
                    if ((partyType == 'beneficiary' && bid != null) ||
                        (partyType == 'worker' && workerId != null) ||
                        (partyType == 'partner' && partnerId != null))
                      Padding(
                        padding: const EdgeInsets.only(top: 6),
                        child: Text(() {
                          final list = partyType == 'beneficiary'
                              ? beneficiaries
                              : partyType == 'worker' ? workers : partners;
                          final id = partyType == 'beneficiary'
                              ? bid : partyType == 'worker' ? workerId : partnerId;
                          final selected = list.firstWhere(
                            (x) => x['id'] == id,
                            orElse: () => <String, Object?>{},
                          );
                          final label = partyType == 'beneficiary'
                              ? 'مستفيد' : partyType == 'worker' ? 'عامل' : 'شريك';
                          final prefix = _hasLockedPartySelection ? 'الشخص' : 'المحدد';
                          return '$prefix: ${selected['name'] ?? 'غير معروف'} • $label';
                        }()),
                      ),
                    if ((settings['quick_irrigation_paid_enabled'] == 'true' || quickMode == 'quick_irrigation') && partyType == 'beneficiary') ...[
                      const SizedBox(height: 10),
                      TextField(controller: paid, keyboardType: TextInputType.number,
                        decoration: const InputDecoration(labelText: 'المدفوع مع السقاية (ريال)', border: OutlineInputBorder(), helperText: 'يُسجّل قبضًا محاسبيًا مرتبطًا بهذه السقاية')),
                    ],
                    if (settings['irrigation_custom_amount_fields_enabled'] == 'true' && partyType == 'beneficiary') ...[
                      const SizedBox(height: 10),
                      TextField(controller: beneficiaryAmountOverride, keyboardType: TextInputType.number,
                        decoration: const InputDecoration(labelText: 'كم سيُحسب على الرعوي؟ (اختياري)', helperText: 'يستبدل مبلغ هذه السقاية فقط، ولا يغيّر سعر الساعة الخاص بالمستفيد', border: OutlineInputBorder())),
                    ],
                    if (settings['irrigation_jerba_picker_enabled'] == 'true' && (partyType == 'beneficiary' || partyType == 'worker' || partyType == 'partner')) ...[
                      Builder(builder: (_) {
                        final list = partyType == 'beneficiary' ? beneficiaries : partyType == 'worker' ? workers : partners;
                        final id = partyType == 'beneficiary' ? bid : partyType == 'worker' ? workerId : partnerId;
                        final row = list.where((x) => x['id'] == id);
                        final options = row.isEmpty ? <String>[] : JerbaListEditor.decode('${row.first['jerba_number']}');
                        if (options.isEmpty) return const SizedBox.shrink();
                        final current = options.contains(selectedJerba) ? selectedJerba : null;
                        return DropdownButtonFormField<String>(
                          initialValue: current,
                          decoration: const InputDecoration(labelText: 'الجِربة المرتبطة بالسقاية', border: OutlineInputBorder()),
                          items: options.map((value) => DropdownMenuItem(value: value, child: Text(value))).toList(),
                          onChanged: (value) { selectedJerba = value; dialogSetState(() {}); },
                        );
                      }),
                    ],
                    const SizedBox(height: 12),
                    if (quickMode != 'quick_irrigation') ...[
                    OutlinedButton.icon(
                      onPressed: () => chooseTime(true),
                      icon: const Icon(Icons.access_time),
                      label: Text('بداية التشغيل: ${_hm12Label(start)}'),
                    ),
                    const SizedBox(height: 6),
                    OutlinedButton.icon(
                      onPressed: () => chooseTime(false),
                      icon: const Icon(Icons.av_timer),
                      label: Text('نهاية السقاية: ${_hm12Label(discountedEnd)}'),
                    ),
                    if (settings['irrigation_minute_discount_enabled'] == 'true') ...[
                      const SizedBox(height: 8),
                      OutlinedButton.icon(onPressed: _setMinuteDiscount, icon: const Icon(Icons.remove_circle_outline),
                        label: Text(minuteDiscount > 0 ? 'خصم دقائق ($minuteDiscount) • النهاية ${_hm12Label(discountedEnd)}' : 'خصم دقائق')),
                    ],
                    ],
                    if (type != 'diesel' && (type != 'equivalent_hybrid' || hybridSource == 'solar')) ...[
                      const SizedBox(height: 8),
                      OutlinedButton.icon(
                        onPressed: () async {
                          timeStep = 2;
                          await addCloudPeriod();
                          if (mounted) dialogSetState(() {});
                        },
                        icon: const Icon(Icons.cloud_outlined),
                        label: Text(quickCloudMode ? 'تعديل الغيم' : 'إضافة غيم'),
                      ),
                      if (quickCloudMode)
                        Text('الغيم: ${cloudQuickController.text} دقيقة'),
                      if (!quickCloudMode && cloudPeriods.isNotEmpty)
                        ...cloudPeriods.map((p) => Text('الغيم: ${_hm12Label(p['start']!)} – ${_hm12Label(p['end']!)}')),
                    ],
                    ],
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(),
                child: const Text('إغلاق'),
              ),
              if (quickMode == 'downtime')
                FilledButton.icon(onPressed: loading ? null : () async {
                  if(!downtimeEnd.isAfter(downtimeStart)){msg('وقت النهاية يجب أن يكون بعد وقت البداية');return;}
                  try {
                    final pump=int.tryParse(settings['selected_pump_id']??'');
                    final pumpRows=pump==null? <Map<String,Object?>>[]:await widget.r.db.rawQuery('SELECT station_id FROM pumps WHERE id=? AND active=1 LIMIT 1',[pump]);
                    final stationId=pumpRows.isEmpty?1:((pumpRows.first['station_id'] as num?)?.toInt()??1);
                    await widget.r.db.insert('downtime_records',{
                      'station_id':stationId,'start_datetime':downtimeStart.toIso8601String(),
                      'end_datetime':downtimeEnd.toIso8601String(),
                      'notes':downtimeNotesController.text.trim().isEmpty?null:downtimeNotesController.text.trim(),
                      'created_at':AppClock.now().toIso8601String(),'updated_at':AppClock.now().toIso8601String(),
                    });
                    if(dialogContext.mounted)Navigator.of(dialogContext).pop();
                    msg('تم حفظ فترة الطفّي');
                  } catch(e) {msg('تعذر حفظ الطفّي: ${friendlyError(e)}');}
                }, icon: const Icon(Icons.save_rounded), label: const Text('حفظ الطفّي')),
              if (quickMode == 'irrigation' || quickMode == 'quick_irrigation')
              FilledButton.icon(
                onPressed: loading ? null : () async {
                  if (quickMode == 'quick_irrigation') {
                    final hours = int.tryParse(quickHoursController.text.trim());
                    final mins = int.tryParse(quickMinutesController.text.trim());
                    final rateText = quickRateController.text.trim();
                    final rate = rateText.isEmpty ? null : int.tryParse(rateText);
                    if (hours == null || mins == null || hours < 0 || mins < 0 || mins > 59 || hours * 60 + mins <= 0) {
                      msg('أدخل مدة صحيحة: ساعات صحيحة ودقائق من 0 إلى 59'); return;
                    }
                    if (rateText.isNotEmpty && (rate == null || rate < 0)) { msg('سعر الساعة يجب أن يكون عددًا صحيحًا غير سالب'); return; }
                    final duration = hours * 60 + mins;
                    final cloudText = cloudQuickController.text.trim();
                    final cloudValue = cloudText.isEmpty ? 0 : int.tryParse(cloudText);
                    if (type != 'diesel' && (type != 'equivalent_hybrid' || hybridSource == 'solar') &&
                        (cloudValue == null || cloudValue < 0 || cloudValue > duration)) {
                      msg('أدخل دقائق غيم صحيحة لا تتجاوز مدة السقاية'); return;
                    }
                    setState(() {
                      final quickNow = AppClock.now();
                      start = DateTime(selectedDate.year, selectedDate.month, selectedDate.day, quickNow.hour, quickNow.minute);
                      end = start.add(Duration(minutes: duration));
                      minuteDiscount = 0;
                      timeStep = 2;
                      cloudPeriods.clear();
                      if (cloudQuickController.text.trim().isEmpty) cloudQuickController.text = '0';
                      quickCloudMode = true;
                    });
                    await save(keepQuickForm: true, isQuick: true, agreedHourlyRate: rate);
                    if (!mounted || !saved || !dialogContext.mounted) return;
                    setState(() {
                      quickHoursController.text = '1';
                      quickMinutesController.text = '0';
                      quickRateController.clear();
                      paid.text = '0';
                      cloudQuickController.clear();
                      quickCloudMode = false;
                      cloudPeriods.clear();
                      minuteDiscount = 0;
                      saved = false;
                    });
                    dialogSetState(() {});
                    return;
                  }
                  final savedEnd = discountedEnd;
                  final hasSelectedParty =
                      (partyType == 'beneficiary' && bid != null) ||
                      (partyType == 'worker' && workerId != null) ||
                      (partyType == 'partner' && partnerId != null);
                  if (!hasSelectedParty) {
                    msg('اختر مستفيداً أو عاملاً أو شريكاً من مربع البحث أولاً');
                    return;
                  }
                  if (!end.isAfter(start)) {
                    msg('وقت النهاية يجب أن يكون بعد وقت البداية');
                    unawaited(ErpAlertAudioService.endBeforeStart(enabled: AppPrefs.current.sound && AppPrefs.current.endBeforeStartVoice));
                    return;
                  }
                  setState(() => timeStep = 2);
                  await save(keepQuickForm: true);
                  if (!mounted || !saved || !dialogContext.mounted) return;
                  // بعد نجاح الحفظ نجهز الفورم لسقاية تالية، ونبدأ من نهاية
                  // السقاية المحفوظة دون إغلاق الفورم.
                  final previousEnd = savedEnd;
                  setState(() {
                    selectedDate = DateTime(previousEnd.year, previousEnd.month, previousEnd.day);
                    start = previousEnd;
                    end = start.add(const Duration(hours: 1));
                    minuteDiscount = 0;
                    startTimeController.text = _hm12(start);
                    endTimeController.text = _hm12(end);
                    if (!_hasLockedPartySelection) {
                      bid = null;
                      workerId = null;
                      partnerId = null;
                      partyType = 'beneficiary';
                    }
                    operatorWorkerId = null;
                    queueId = null;
                    bookingId = null;
                    sessionId = null;
                    search = '';
                    searchController.clear();
                    paid.text = '0';
                    selectedJerba = null;
                    minuteDiscount = 0;
                    reason.clear();
                    cloudPeriods.clear();
                    cloudQuickController.clear();
                    quickCloudMode = false;
                    managerOverride = false;
                    useSession = false;
                    timeStep = 0;
                    startPeriod = start.hour < 12 ? 'am' : 'pm';
                    endPeriod = end.hour < 12 ? 'am' : 'pm';
                    saved = false;
                  });
                  dialogSetState(() {});
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    if (mounted && dialogContext.mounted) {
                      quickFormSearchFocusNode.requestFocus();
                    }
                  });
                },
                icon: const Icon(Icons.save_rounded),
                label: const Text('حفظ سقاية'),
              ),
            ],
          );
        },
      ),
    );
    downtimeNotesController.dispose();
    quickHoursController.dispose();
    quickMinutesController.dispose();
    quickRateController.dispose();
  }

  Future<void> _setMinuteDiscount() async {
    if (settings['irrigation_minute_discount_enabled'] != 'true') return;
    final controller = TextEditingController(text: '$minuteDiscount');
    final value = await showDialog<int>(
      context: context,
      builder: (d) => AlertDialog(
        title: const Text('خصم دقائق من السقاية'),
        content: TextField(controller: controller, autofocus: true, keyboardType: TextInputType.number,
          decoration: const InputDecoration(labelText: 'إجمالي دقائق الخصم', hintText: 'مثال: 5')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(d), child: const Text('إلغاء')),
          FilledButton(onPressed: () => Navigator.pop(d, int.tryParse(controller.text.trim())), child: const Text('اعتماد الخصم')),
        ],
      ),
    );
    controller.dispose();
    if (!mounted || value == null) return;
    if (value < 0 || value >= runtimeMinutes) { msg('الخصم يجب أن يكون صفرًا أو أكبر وأقل من مدة التشغيل'); return; }
    final candidateEnd = end.subtract(Duration(minutes: value));
    if ((type == 'solar' || (type == 'equivalent_hybrid' && hybridSource == 'solar')) &&
        (cloudMin > runtimeMinutes - value || cloudPeriods.any((p) => p['end']!.isAfter(candidateEnd)))) {
      msg('خصم الدقائق يتعارض مع فترات الغيم؛ عدّل فترات الغيم أولاً');
      return;
    }
    setState(() => minuteDiscount = value);
  }

  Future<void> save({bool keepQuickForm = false, bool isQuick = false, int? agreedHourlyRate}) async {
    if (_initialPartyError != null) {
      msg(_initialPartyError!);
      return;
    }
    if (!isQuick && timeStep != 2) {
      msg('أكمل تحديد وقت البداية والنهاية بالضغط على التالي أولاً');
      return;
    }
    if ((partyType == 'beneficiary' && bid == null) ||
        (partyType == 'worker' && workerId == null) ||
        (partyType == 'partner' && partnerId == null) ||
        pumpId == null) {
      msg('يجب اختيار صاحب الحساب والمضخة');
      return;
    }
    if (runtimeMinutes <= 0 || minutes <= 0) {
      msg('وقت النهاية يجب أن يكون بعد وقت البداية، والخصم لا يجوز أن يلغي المدة');
      unawaited(ErpAlertAudioService.endBeforeStart(enabled: AppPrefs.current.sound && AppPrefs.current.endBeforeStartVoice));
      return;
    }
    if (type == 'equivalent_hybrid' && hybridSource == null) {
      msg('حدد مصدر التشغيل لهذه السقاية: ديزل أو طاقة شمسية');
      return;
    }
    if (type != 'diesel' && (type != 'equivalent_hybrid' || hybridSource == 'solar') &&
        (cloudMin < 0 || cloudMin > minutes ||
            (quickCloudMode && cloudQuickController.text.trim().isEmpty))) {
      msg('أدخل دقائق غيم صحيحة لا تتجاوز مدة السقاية');
      return;
    }
    if (useSession && sessionId == null) {
      msg('اختر جلسة سقي عند تفعيل استخدام وقت الجلسة');
      return;
    }
    _dropStaleLinks();
    if (managerOverride && overrideManagerOnly && !widget.manager) {
      msg('تجاوز مدة الانتظار متاح للمدير فقط');
      return;
    }
    if (managerOverride && reason.text.trim().isEmpty) {
      msg('أدخل سبب تجاوز مدة الانتظار');
      return;
    }
    final currentSettings = await widget.r.settings();
    type = currentSettings['system_type'] ?? type;
    if (!isQuick && SolarOperatingHours.shouldEnforce(
      systemType: type,
      hybridSource: hybridSource,
    )) {
      final sunrise = currentSettings[SolarOperatingHours.sunriseKey] ??
          SolarOperatingHours.defaultSunrise;
      final sunset = currentSettings[SolarOperatingHours.sunsetKey] ??
          SolarOperatingHours.defaultSunset;
      final solarError = SolarOperatingHours.validateIrrigation(
        start: start,
        end: end,
        sunrise: sunrise,
        sunset: sunset,
      );
      if (solarError != null) {
        msg(solarError);
        return;
      }
    }
    if (type == 'solar') cloudPeriods.removeWhere((p) => p['end']!.isAfter(end));
    setState(() => loading = true);
    try {
      // المحطة = محطة المضخة المختارة (لا رقم ثابت).
      final pumpRow = pumps.where((x) => x['id'] == pumpId).toList();
      final stationId =
          (pumpRow.isEmpty ? null : (pumpRow.first['station_id'] as num?))
              ?.toInt() ??
          await widget.r.accounting.currentStationId();
      final recipientId = partyType == 'beneficiary'
          ? bid
          : partyType == 'worker'
          ? workerId
          : partnerId;
      final recipientRows = partyType == 'beneficiary'
          ? beneficiaries
          : partyType == 'worker'
          ? workers
          : partners;
      Map<String, Object?>? recipient;
      for (final row in recipientRows) {
        if (row['id'] == recipientId) {
          recipient = row;
          break;
        }
      }
      final previousBalance = await _messageBalanceForParty(
        widget.r,
        partyType,
        recipientId!,
      );
      final effectiveEnd = discountedEnd;
      if (settings['irrigation_custom_amount_fields_enabled'] == 'true' && partyType == 'beneficiary') {
        final value = beneficiaryAmountOverride.text.trim();
        if (value.isNotEmpty && int.tryParse(value) == null) {
          msg('مبلغ الرعوي يجب أن يكون عددًا صحيحًا غير سالب');
          return;
        }
        final amount = int.tryParse(value);
        if (amount != null && amount < 0) {
          msg('مبلغ الرعوي لا يمكن أن يكون سالبًا');
          return;
        }
      }
      final irrigationId = await widget.r.accounting.recordIrrigation(
        stationId: stationId,
        pumpId: pumpId!,
        beneficiaryId: partyType == 'beneficiary' ? bid : null,
        workerId: partyType == 'worker' ? workerId : null,
        operatorWorkerId: partyType == 'beneficiary' ? operatorWorkerId : null,
        partnerId: partyType == 'partner' ? partnerId : null,
        partyType: partyType,
        start: start,
        end: effectiveEnd,
        actualRuntimeMinutes: runtimeMinutes,
        systemType: type,
        waterRate: waterRate,
        litersPerHour: liters,
        dieselPrice: dieselPrice,
        solarRate: solarRate,
        thirdRate: thirdRate,
        hybridSource: type == 'equivalent_hybrid' ? hybridSource : null,
        cloudMinutes: cloudMin,
        isQuick: isQuick,
        agreedHourlyRate: agreedHourlyRate,
        minuteDiscount: minuteDiscount,
        cloudPeriods: cloudPeriods
            .map(
              (p) => {
                'start': p['start']!.toIso8601String(),
                'end': p['end']!.toIso8601String(),
              },
            )
            .toList(),
        paidAmount: partyType == 'beneficiary' && (isQuick || settings['quick_irrigation_paid_enabled'] == 'true')
            ? (int.tryParse(paid.text) ?? 0)
            : 0,
        beneficiaryAmountOverride: settings['irrigation_custom_amount_fields_enabled'] == 'true' && partyType == 'beneficiary'
            ? int.tryParse(beneficiaryAmountOverride.text.trim()) : null,
        paymentMethodId: payMethod,
        bookingId: canLink ? bookingId : null,
        queueId: canLink ? queueId : null,
        sessionId: canLink ? sessionId : null,
        overrideWaitingPeriod: managerOverride,
        overrideReason: reason.text,
        notes: selectedJerba == null ? null : 'الجِربة: $selectedJerba',
      );
      // لا ننقل الوقت إلا بعد نجاح حفظ السقاية والقيد المحاسبي.
      nextStartFromPreviousEnd = effectiveEnd;
      if (mounted) setState(() => saved = true);
      // Speak actual elapsed operation time; minute discounts/cloud billing
      // adjustments affect the charge, not the real irrigation duration.
      unawaited(ErpAlertAudioService.announceDuration(
        runtimeMinutes,
        enabled: AppPrefs.current.sound && AppPrefs.current.irrigationDurationVoice,
      ));
      final irrigationReceipt = partyType == 'beneficiary' && (isQuick || settings['quick_irrigation_paid_enabled'] == 'true') ? (int.tryParse(paid.text) ?? 0) : 0;
      if (irrigationReceipt > 0) {
        unawaited(ErpAlertAudioService.announceReceipt(irrigationReceipt, enabled: AppPrefs.current.sound && AppPrefs.current.moneyVoice));
      }
      msg('تم حفظ السقاية والقيد المحاسبي بنجاح');
      await _refreshAfterSave();
      if (partyType == 'beneficiary') {
        try {
          final irrigationRows = await widget.r.db.rawQuery(
            'SELECT i.*,b.name beneficiary_name,p.name pump_name FROM irrigations i '
            'LEFT JOIN beneficiaries b ON b.id=i.beneficiary_id '
            'LEFT JOIN pumps p ON p.id=i.pump_id WHERE i.id=?',
            [irrigationId],
          );
          final row = irrigationRows.isEmpty ? <String, Object?>{} : irrigationRows.first;
          final messageStart = DateTime.tryParse('${row['start_datetime']}') ?? start;
          final messageEnd = DateTime.tryParse('${row['end_datetime']}') ?? end;
          final currentBalance = (await widget.r.accounting.beneficiaryBalance(bid!))['balance'] ?? 0;
          String balanceText(int value) => value > 0
              ? 'عليه $value ريال'
              : value < 0
                  ? 'له ${value.abs()} ريال'
                  : 'متوازن (0 ريال)';
          final systemName = switch ('${row['system_type'] ?? type}') {
            'diesel' => 'ديزل',
            'solar' => 'شمسي',
            'equivalent_hybrid' => 'النوع الثالث',
            _ => 'غير محدد',
          };
          final total = (row['total_amount'] as num?)?.round() ?? 0;
          final water = (row['water_amount'] as num?)?.round() ?? 0;
          final dieselMovements = await widget.r.db.rawQuery(
            "SELECT kind,COALESCE(SUM(liters),0) liters FROM diesel_movements WHERE irrigation_id=? AND kind IN ('consumption','advance') GROUP BY kind", [irrigationId],
          );
          double dieselLiters(String kind) => dieselMovements
              .where((movement) => movement['kind'] == kind)
              .fold<double>(0, (sum, movement) => sum + ((movement['liters'] as num?)?.toDouble() ?? 0));
          final paidAmount = (row['paid_amount'] as num?)?.round() ?? 0;
          final cloud = (row['cloud_minutes'] as num?)?.round() ?? 0;
          await widget.r.notify(
            beneficiaryId: bid,
            type: 'irrigation',
            title: 'تفاصيل السقاية والرصيد',
            body: [
              'المستفيد: ${row['beneficiary_name'] ?? recipient?['name'] ?? 'غير محدد'}',
              'المضخة: ${row['pump_name'] ?? 'غير محددة'}',
              'نوع المنظومة: $systemName',
              if (!isQuick) 'وقت السقاية: ${MessageTime.dateTime(messageStart)} إلى ${MessageTime.dateTime(messageEnd)}',
              if (systemName == 'شمسي')
                'مدة السقاية: $minutes دقيقة (خصم الغيم: $cloud دقيقة)'
              else
                'مدة السقاية: $minutes دقيقة',
              'قيمة المياه: $water ريال',
              if (systemName == 'ديزل') ...[
                'الديزل المستهلك: ${DieselQuantity.format(dieselLiters('consumption'))} لتر',
                'سلفة ديزل عينية: ${DieselQuantity.format(dieselLiters('advance'))} لتر',
              ],
              'الرصيد السابق: ${balanceText(previousBalance)}',
              'قيمة السقاية الحالية: $total ريال',
              'المدفوع: $paidAmount ريال',
              'الرصيد بعد السقاية: ${balanceText(currentBalance)}',
            ].join('\n'),
          );
        } catch (_) {
          // لا نعتبر حفظ السقاية فاشلًا إذا تعذر تسجيل الإشعار.
        }
      }
      if (mounted) {
        final recipientName = recipient?['name']?.toString() ?? 'الطرف';
        final irrigationRows = await widget.r.db.rawQuery(
          'SELECT i.*, b.name beneficiary_name, p.name pump_name '
          'FROM irrigations i '
          'LEFT JOIN beneficiaries b ON b.id=i.beneficiary_id '
          'LEFT JOIN pumps p ON p.id=i.pump_id WHERE i.id=?',
          [irrigationId],
        );
        final irrigationRow = irrigationRows.isEmpty
            ? <String, Object?>{}
            : irrigationRows.first;
        final messageStart = DateTime.tryParse('${irrigationRow['start_datetime']}') ?? start;
        final messageEnd = DateTime.tryParse('${irrigationRow['end_datetime']}') ?? end;
        final currentBalance = await _messageBalanceForParty(
          widget.r,
          partyType,
          recipientId,
        );
        final totalAmount =
            (irrigationRow['total_amount'] as num?)?.round() ?? 0;
        final paidAmount =
            (irrigationRow['paid_amount'] as num?)?.round() ?? 0;
        final cloudMinutes =
            (irrigationRow['cloud_minutes'] as num?)?.round() ?? 0;
        final fuelFields = await IrrigationMessageFuelService(widget.r).forIrrigation(irrigationId);
        final message = await _renderSavedMessageTemplate(
          widget.r,
          isQuick ? MessageTemplateService.quickIrrigationKey : MessageTemplateService.irrigationKey,
          {
            'اسم العميل': recipientName,
            'تاريخ السقاية': DateFormat('yyyy/MM/dd').format(messageStart),
            'مدة السقاية': '${runtimeMinutes ~/ 60} ساعة و${runtimeMinutes % 60} دقيقة',
            'سعر الساعة': money((irrigationRow['agreed_hourly_rate_snapshot'] as num?)?.round() ?? 0),
            if (!isQuick) 'وقت البداية': MessageTime.time(messageStart),
            if (!isQuick) 'وقت النهاية': MessageTime.time(messageEnd),
            'إجمالي الدقائق': '${irrigationRow['minutes'] ?? minutes}',
            'مدة خصم الغيم': cloudMinutes > 0 ? '$cloudMinutes دقيقة' : 'لا يوجد خصم',
            'قيمة السقاية': money(totalAmount),
            'المبلغ المدفوع': money(paidAmount),
            'المتبقي من السقاية': money(totalAmount - paidAmount),
            'الرصيد السابق': _messageBalanceLabel(previousBalance, partyType: partyType),
            'الرصيد الحالي': _messageBalanceLabel(currentBalance, partyType: partyType),
            'رقم العملية': '$irrigationId',
            ...fuelFields,
          },
          partyType: partyType,
          dieselSourceSelected: irrigationRow['system_type'] == 'diesel' ||
              (irrigationRow['system_type'] == 'equivalent_hybrid' &&
                  irrigationRow['hybrid_source'] == 'diesel'),
        );
        if (!mounted) return;
        await ManualMessageService.offerChoices(
          context,
          title: 'تم تسجيل السقاية',
          recipientName: recipientName,
          phone: recipient?['phone']?.toString() ?? '',
          message: message,
        );
      }
      // الشاشة الكاملة تجهّز العملية التالية تلقائياً؛ النموذج السريع
      // يعيد تهيئة حقوله داخل الحوار حتى لا يغيّر وقت النهاية المحفوظة.
      if (mounted && !keepQuickForm) await newOperation();
    } catch (e) {
      final errorText = friendlyError(e);
      if (errorText.contains('تعارض') || errorText.contains('يتعارض') ||
          errorText.contains('متداخل') || errorText.contains('تداخل') ||
          errorText.toLowerCase().contains('overlap')) {
        unawaited(ErpAlertAudioService.conflictOwner(enabled: AppPrefs.current.sound && AppPrefs.current.conflictOwnerVoice));
      } else if (errorText.contains('وقت النهاية') || errorText.contains('منتصف الليل')) {
        unawaited(ErpAlertAudioService.endBeforeStart(enabled: AppPrefs.current.sound && AppPrefs.current.endBeforeStartVoice));
      }
      msg(errorText);
    } finally {
      if (mounted) setState(() => loading = false);
    }
  }

  Future<void> newOperation() async {
    searchController.clear();
    setState(() {
      search = '';
      saved = false;
      hybridSource = null;
      // تبدأ السقاية التالية من نهاية السقاية السابقة، بالتاريخ والوقت نفسيهما.
      // إن لم توجد سقاية سابقة محفوظة، استخدم الوقت الحالي.
      final clock = nextStartFromPreviousEnd ?? AppClock.now();
      selectedDate = DateTime(clock.year, clock.month, clock.day);
      start = DateTime(clock.year, clock.month, clock.day, clock.hour, clock.minute);
      end = start.add(const Duration(hours: 1));
      startTimeController.text = _hm12(start);
      endTimeController.text = _hm12(end);
      // لا تُصفّر isStartSelected أو startPeriod أثناء عمر الشاشة.
      // تُهيّأ فترة النهاية فقط، ويظل زر البداية على حالته السابقة حتى dispose.
      endPeriod = end.hour < 12 ? 'am' : 'pm';
      timeStep = 0;
      minuteDiscount = 0;
      paid.text = '0';
      cloudPeriods.clear();
      quickCloudMode = false;
      cloudQuickController.clear();
      reason.clear();
      managerOverride = false;
      queueId = null;
      bookingId = null;
      sessionId = null;
    });
    // أعد تحميل رصيد الديزل والسجل والأدوار والجلسات والرصيد بدل عرض بيانات ما قبل الحفظ.
    await load();
    if (mounted && type == 'equivalent_hybrid') {
      hybridSource = await _requireHybridSource();
    }
    if (mounted) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          searchFocusNode.requestFocus();
        }
      });
    }
  }

  void msg(String x) {
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(x)));
    }
  }

  @override
  Widget build(c) {
    if (_initialPartyError != null) {
      return Scaffold(
        appBar: AppBar(title: const Text('سقاية جديدة')),
        body: Center(child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(_initialPartyError!),
        )),
      );
    }
    if (widget.compactOnly) {
      return Scaffold(
        appBar: AppBar(title: const Text('سقاية جديدة')),
        body: loading ? const LoadingView() : const SizedBox.shrink(),
      );
    }
    if (loading && beneficiaries.isEmpty) return const LoadingView();
    final p = preview();
    bool keepSelected(Map<String, Object?> x, int? selected) =>
        x['id'] == selected;
    final query = _normalizeSearchText(search);
    final matchingParties = <Map<String, Object?>>[
      ...beneficiaries
          .where((x) => keepSelected(x, bid) || (query.isNotEmpty && _matchesSearch(x['name'], query)))
          .map((x) => <String, Object?>{'type': 'beneficiary', 'row': x}),
      ...workers
          .where((x) => keepSelected(x, workerId) || (query.isNotEmpty && _matchesSearch(x['name'], query)))
          .map((x) => <String, Object?>{'type': 'worker', 'row': x}),
      ...partners
          .where((x) => keepSelected(x, partnerId) || (query.isNotEmpty && _matchesSearch(x['name'], query)))
          .map((x) => <String, Object?>{'type': 'partner', 'row': x}),
    ];
    return PageFrame(
      title: 'سقاية جديدة • ${systemName(type)}',
      subtitle: 'عملية مخصصة للمنظومة الحالية مرتبطة بالحساب والقيد المحاسبي',
      actions: [
        if (saved)
          OutlinedButton.icon(
            onPressed: newOperation,
            icon: const Icon(Icons.add),
            label: const Text('عملية جديدة'),
          ),
      ],
      child: ListView(
        children: [
          SectionCard(
            title: '3. الدور وطريقة الوقت',
            icon: Icons.alt_route_rounded,
            child: Wrap(
              spacing: 12,
              runSpacing: 12,
              children: [
                if (!canLink)
                  const Chip(
                    avatar: Icon(Icons.info_outline),
                    label: Text(
                      'الربط بالدور والحجز والجلسة متاح عند اختيار مستفيد فقط',
                    ),
                  ),
                Container(
                  constraints: const BoxConstraints(
                    minWidth: 280,
                    maxWidth: 520,
                  ),
                  child: fieldSelect<int>(
                    queueType == 'booking' ? 'الدور المحجوز' : 'الدور الحالي',
                    queueType == 'booking' ? bookingId : queueId,
                    [
                      const DropdownMenuItem(
                        value: null,
                        child: Text('بدون ربط بالدور'),
                      ),
                      if (queueType == 'booking')
                        for (final x in linkBookings)
                          DropdownMenuItem(
                            value: x['id'] as int,
                            child: Text(
                              'الدور • ${x['beneficiary_name']} • ${x['scheduled_start'] ?? 'الموعد غير محدد'}',
                            ),
                          )
                      else
                        for (final x in linkQueue)
                          DropdownMenuItem(
                            value: x['id'] as int,
                            child: Text(
                              'الدور ${x['position']} • ${x['beneficiary_name']}',
                            ),
                          ),
                    ],
                    (v) => setState(() {
                      queueId = queueType == 'circular' ? v : null;
                      bookingId = queueType == 'booking' ? v : null;
                    }),
                  ),
                ),
                fieldSelect<int>('جلسة سقي محفوظة', sessionId, [
                  const DropdownMenuItem(value: null, child: Text('بدون جلسة')),
                  for (final x in linkSessions)
                    DropdownMenuItem(
                      value: x['id'] as int,
                      child: Text(
                        '${statusName(x['status'])} • ${x['actual_start'] ?? x['planned_start'] ?? ''}',
                      ),
                    ),
                ], (v) => setState(() => sessionId = v)),
                SizedBox(
                  width: 220,
                  child: SwitchListTile(
                    value: useSession,
                    onChanged: canLink
                        ? (v) => setState(() => useSession = v)
                        : null,
                    title: const Text('استخدام وقت جلسة السقي'),
                    contentPadding: EdgeInsets.zero,
                  ),
                ),
              ],
            ),
          ),
          SectionCard(
            title: 'بيانات التشغيل',
            icon: Icons.settings_input_component,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Align(alignment: AlignmentDirectional.centerStart, child: Text('البحث واختيار صاحب الحساب', style: TextStyle(fontWeight: FontWeight.w900, fontSize: 16))),
                const SizedBox(height: 10),
                TextField(
                  controller: searchController,
                  focusNode: searchFocusNode,
                  onChanged: (v) => setState(() => search = v),
                  decoration: const InputDecoration(
                    prefixIcon: Icon(Icons.search),
                    labelText: 'ابحث بالاسم بين المستفيدين والعمال والشركاء',
                    hintText: 'اكتب أي جزء من الاسم',
                  ),
                ),
                const SizedBox(height: 10),
                if (partyType == 'beneficiary' && bid != null)
                  Chip(
                    avatar: const Icon(Icons.person),
                    label: Text('المحدد: ${beneficiaries.firstWhere((x) => x['id'] == bid, orElse: () => <String, Object?>{})['name'] ?? '-'} • مستفيد'),
                  )
                else if (partyType == 'worker' && workerId != null)
                  Chip(
                    avatar: const Icon(Icons.engineering),
                    label: Text('المحدد: ${workers.firstWhere((x) => x['id'] == workerId, orElse: () => <String, Object?>{})['name'] ?? '-'} • عامل'),
                  )
                else if (partyType == 'partner' && partnerId != null)
                  Chip(
                    avatar: const Icon(Icons.handshake),
                    label: Text('المحدد: ${partners.firstWhere((x) => x['id'] == partnerId, orElse: () => <String, Object?>{})['name'] ?? '-'} • شريك'),
                  ),
                if (query.isNotEmpty)
                  ...matchingParties.take(12).map((entry) {
                    final x = entry['row'] as Map<String, Object?>;
                    final selectedType = entry['type'] as String;
                    final category = selectedType == 'beneficiary'
                        ? 'مستفيد'
                        : selectedType == 'worker'
                            ? 'عامل'
                            : 'شريك';
                    return ListTile(
                      dense: true,
                      leading: Icon(selectedType == 'beneficiary'
                          ? Icons.person
                          : selectedType == 'worker'
                              ? Icons.engineering
                              : Icons.handshake),
                      title: Text('${x['name'] ?? '-'}'),
                      subtitle: Text(category),
                      trailing: const Icon(Icons.north_west, size: 18),
                      onTap: () async {
                        final id = (x['id'] as num?)?.toInt();
                        if (id == null) return;
                        searchController.clear();
                        setState(() => search = '');
                        await selectParty(selectedType, id);
                      },
                    );
                  }),
                const SizedBox(height: 18),
                if (type == 'equivalent_hybrid') ...[
                  const Align(alignment: AlignmentDirectional.centerStart, child: Text('مصدر تشغيل السقاية', style: TextStyle(fontWeight: FontWeight.w900, fontSize: 16))),
                  const SizedBox(height: 8),
                  DropdownButtonFormField<String>(value: hybridSource, decoration: const InputDecoration(labelText: 'اختر مرة واحدة لهذه السقاية', border: OutlineInputBorder()), items: const [DropdownMenuItem(value: 'diesel', child: Text('ديزل')), DropdownMenuItem(value: 'solar', child: Text('طاقة شمسية'))], onChanged: hybridSource == null ? (value) => setState(() { hybridSource = value; if (value == 'diesel') cloudPeriods.clear(); }) : null),
                  if (settings['third_type_cross_source_overlap_enabled'] == 'true') const Padding(padding: EdgeInsets.only(top: 6), child: Text('تداخل الوقت مسموح عند اختيار مصدر مختلف فقط؛ لا يسمح بتداخل سقايتين من المصدر نفسه.', style: TextStyle(fontSize: 12))),
                  const SizedBox(height: 12),
                ],
                Align(alignment: AlignmentDirectional.centerStart, child: Text(type == 'solar' || (type == 'equivalent_hybrid' && hybridSource == 'solar') ? 'وقت السقاية وفترات الغيم' : 'وقت السقاية', style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 16))),
                const SizedBox(height: 10),

                OutlinedButton.icon(
                  onPressed: () => pickDate(true),
                  icon: const Icon(Icons.event),
                  label: Text('تاريخ جديد: ${selectedDate.year}/${selectedDate.month.toString().padLeft(2, '0')}/${selectedDate.day.toString().padLeft(2, '0')}'),
                ),
                const SizedBox(height: 8),
                if (timeStep == 0) ...[
                  const Align(alignment: AlignmentDirectional.centerStart, child: Text('وقت البداية', style: TextStyle(fontWeight: FontWeight.w800))),
                  Row(children: [
                    SizedBox(width: 240, child: TextField(controller: startTimeController, keyboardType: TextInputType.datetime, onTap: () { if (startPeriod == null) setState(_ensureStartPeriodSelected); }, onChanged: (_) { if (startPeriod == null) setState(_ensureStartPeriodSelected); }, decoration: const InputDecoration(labelText: 'الساعة والدقيقة', hintText: '08:30'))),
                    IconButton(tooltip: 'لاقط وقت هجين للبداية', icon: const Icon(Icons.schedule), onPressed: () async {
                      await pickStartAndThenEnd();
                    }),
                  ]),
                  Wrap(spacing: 8, children: [
                    ChoiceChip(label: const Text('ص'), selected: isStartSelected && startPeriod == 'am', onSelected: (_) => setState(() { isStartSelected = true; startPeriod = 'am'; _updateEndPeriodFromTime(); })),
                    ChoiceChip(label: const Text('م'), selected: isStartSelected && startPeriod == 'pm', onSelected: (_) => setState(() { isStartSelected = true; startPeriod = 'pm'; _updateEndPeriodFromTime(); })),
                  ]),
                  const SizedBox(height: 10),
                  Align(
                    alignment: AlignmentDirectional.centerEnd,
                    child: FilledButton.icon(
                      onPressed: nextTimeStep,
                      icon: const Icon(Icons.arrow_forward),
                      label: const Text('التالي'),
                    ),
                  ),
                ] else if (timeStep == 1) ...[
                  const Align(alignment: AlignmentDirectional.centerStart, child: Text('وقت النهاية', style: TextStyle(fontWeight: FontWeight.w800))),
                  Row(children: [
                    SizedBox(width: 240, child: TextField(controller: endTimeController, keyboardType: TextInputType.datetime, decoration: const InputDecoration(labelText: 'الساعة والدقيقة', hintText: '09:30'), onChanged: (_) => setState(_updateEndPeriodFromTime))),
                    IconButton(tooltip: 'لاقط وقت هجين للنهاية', icon: const Icon(Icons.schedule), onPressed: () async {
                      final value = _parseTimeMinutes(endTimeController.text);
                      final hour24 = value == null ? end.hour : _to24Hour(value, endPeriod ?? (end.hour < 12 ? 'am' : 'pm'));
                      final picked = await _showHybridTimePicker(initial: DateTime(selectedDate.year, selectedDate.month, selectedDate.day, hour24, value == null ? end.minute : value % 60), title: 'اختيار وقت النهاية');
                      if (picked != null) {
                        setState(() {
                        endTimeController.text = '${(picked.hour % 12 == 0 ? 12 : picked.hour % 12).toString().padLeft(2, '0')}:${picked.minute.toString().padLeft(2, '0')}';
                        _updateEndPeriodFromTime();
                      });
                      }
                    }),
                  ]),
                  Chip(avatar: const Icon(Icons.schedule), label: Text('الفترة تلقائياً: ${endPeriod == 'am' ? 'ص' : 'م'}')), 
                  TextButton.icon(onPressed: () => setState(() => timeStep = 0), icon: const Icon(Icons.arrow_back), label: const Text('تعديل وقت البداية')),
                  const SizedBox(height: 10),
                  Align(
                    alignment: AlignmentDirectional.centerEnd,
                    child: FilledButton.icon(
                      onPressed: nextTimeStep,
                      icon: const Icon(Icons.check_circle_outline),
                      label: const Text('تأكيد وقت النهاية'),
                    ),
                  ),
                ] else ...[
                  Text('البداية: ${_hm12Label(start)}'),
                  Text('النهاية: ${_hm12Label(discountedEnd)}'),
                  if (settings['irrigation_minute_discount_enabled'] == 'true')
                    OutlinedButton.icon(onPressed: _setMinuteDiscount, icon: const Icon(Icons.remove_circle_outline),
                      label: Text(minuteDiscount > 0 ? 'خصم دقائق ($minuteDiscount)' : 'خصم دقائق')),
                  TextButton.icon(onPressed: () => setState(() { timeStep = 0; minuteDiscount = 0; }), icon: const Icon(Icons.edit), label: const Text('تعديل الوقت')),
                ],
                if (end.year != start.year || end.month != start.month || end.day != start.day)
                  const Chip(avatar: Icon(Icons.nights_stay_outlined), label: Text('وقت النهاية في اليوم التالي')),
                Chip(label: Text('المدة: $minutes دقيقة'), avatar: const Icon(Icons.timelapse)),
                if (type == 'solar' || (type == 'equivalent_hybrid' && hybridSource == 'solar')) ...[
                  const SizedBox(width: 8),
                  OutlinedButton.icon(
                    onPressed: minutes > 0 ? () => addCloudPeriod() : null,
                    icon: const Icon(Icons.cloud_outlined),
                    label: Text(quickCloudMode ? 'تعديل الغيم السريع' : 'إضافة غيم'),
                  ),
                  if (quickCloudMode)
                    Chip(
                      avatar: const Icon(Icons.bolt, size: 18),
                      label: Text('الغيم السريع: $cloudMin دقيقة'),
                    ),
                  if (!quickCloudMode && cloudPeriods.isNotEmpty)
                    ...cloudPeriods.asMap().entries.map((entry) {
                      final i = entry.key;
                      final p = entry.value;
                      final m = p['end']!.difference(p['start']!).inMinutes;
                      return InputChip(
                        avatar: const Icon(Icons.cloud, size: 18),
                        label: Text(
                          'غيم ${i + 1}: ${_hm(p['start']!)} → ${_hm(p['end']!)} • $m دقيقة',
                        ),
                        onPressed: () => addCloudPeriod(editingIndex: i),
                        onDeleted: () =>
                            setState(() => cloudPeriods.removeAt(i)),
                      );
                    }),
                  if (cloudMin > 0)
                    Chip(
                      avatar: const Icon(Icons.remove_circle_outline),
                      label: Text(
                        'خصم الغيم: $cloudMin دقيقة • المحاسبة: ${minutes - cloudMin} دقيقة',
                      ),
                    ),
                ],





              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(top: 4, bottom: 16),
            child: SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: loading || saved ? null : save,
                icon: const Icon(Icons.save_rounded),
                label: const Text('حفظ سقاية جديدة'),
              ),
            ),
          ),
          SectionCard(
            title: '5. المعاينة قبل الحفظ',
            icon: Icons.receipt_long,
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                Metric(
                  'القابل للمحاسبة',
                  '${p['القابل للمحاسبة']} دقيقة',
                  _cyan,
                ),
                Metric(type == 'diesel' ? 'قيمة المياه' : 'قيمة السقي', money(p['المياه']), _blue),
                if (type == 'diesel') ...[
                  Metric('الديزل المستهلك', "${DieselQuantity.format(p['ديزل مستهلك']!)} لتر", _purple),
                  if (partyType == 'beneficiary') ...[
                    Metric('من رصيد المستفيد', "${DieselQuantity.format(p['ديزل من الرصيد']!)} لتر", _cyan),
                    Metric('سلفة ديزل عينية', "${DieselQuantity.format(p['ديزل سلفة']!)} لتر", SaqiaTheme.reportWarning),
                  ],
                ],
                if ((type == 'solar' || (type == 'equivalent_hybrid' && hybridSource == 'solar')) && cloudMin > 0) Metric('خصم الغيم', '$cloudMin دقيقة', _cyan),
                Metric('الإجمالي المستحق', money(p['الإجمالي']), _green),
                if (partyType == 'beneficiary')
                  Metric('المدفوع', money(p['المدفوع']), _blue),
                Metric(
                  'الرصيد الحالي',
                  _balLabel(p['الرصيد الحالي']!.round()),
                  _purple,
                ),
                Metric(
                  'حالة الرصيد بعد العملية',
                  _balLabel(p['حالة الرصيد']!.round()),
                  _balanceOwed(p['حالة الرصيد']!.round())
                      ? SaqiaTheme.reportWarning
                      : _green,
                ),
                ],
              ),
            ),
          ),
          if (saved)
            Card(
              color: _green.withValues(alpha: .08),
              child: ListTile(
                key: null,
                leading: Icon(Icons.check_circle, color: _green),
                title: Text('تم الحفظ بنجاح'),
                subtitle: Text(
                  'تم إنشاء السقاية والقيد المحاسبي وتحديث الرصيد. يمكنك بدء عملية جديدة.',
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget fieldSelect<T>(
    String label,
    T? value,
    List<DropdownMenuItem<T>> items,
    ValueChanged<T?> f,
  ) => SizedBox(
    width: 270,
    child: DropdownButtonFormField<T>(
      isExpanded: true,
      selectedItemBuilder: (context) => items.map((item) => Align(
        alignment: AlignmentDirectional.centerStart,
        child: DefaultTextStyle.merge(
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          child: item.child,
        ),
      )).toList(),
      // Flutter يرمي assertion إن لم تطابق القيمة عنصرًا واحدًا بالضبط.
      initialValue: items.where((i) => i.value == value).length == 1 ? value : null,
      items: items,
      onChanged: f,
      decoration: InputDecoration(labelText: label, hintText: 'اختر $label'),
    ),
  );
}

class DateButton extends StatelessWidget {
  final String label;
  final DateTime value;
  final VoidCallback onTap;
  const DateButton(this.label, this.value, this.onTap, {super.key});
  @override
  Widget build(BuildContext c) => OutlinedButton.icon(
    onPressed: onTap,
    icon: const Icon(Icons.event),
    label: Text(
      '$label: ${value.year}/${value.month.toString().padLeft(2, '0')}/${value.day.toString().padLeft(2, '0')} ${value.hour.toString().padLeft(2, '0')}:${value.minute.toString().padLeft(2, '0')}',
    ),
  );
}

class Metric extends StatelessWidget {
  final String a, b;
  final Color color;
  const Metric(this.a, this.b, this.color, {super.key});
  @override
  Widget build(BuildContext c) => Container(
    width: 190,
    padding: const EdgeInsets.all(15),
    decoration: BoxDecoration(
      borderRadius: BorderRadius.circular(18),
      color: color.withValues(alpha: .08),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(a),
        Text(
          b,
          style: TextStyle(
            fontSize: 18,
            fontWeight: FontWeight.w900,
            color: color,
          ),
        ),
      ],
    ),
  );
}

class SectionCard extends StatelessWidget {
  final String title;
  final IconData icon;
  final Widget child;
  const SectionCard({
    required this.title,
    required this.icon,
    required this.child,
    super.key,
  });
  @override
  Widget build(BuildContext c) => Card(
    margin: const EdgeInsets.only(bottom: 12),
    child: Padding(
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, color: Theme.of(c).colorScheme.primary),
              const SizedBox(width: 8),
              Text(
                title,
                style: const TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w900,
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          child,
        ],
      ),
    ),
  );
}

class FormDialog extends StatelessWidget {
  final String title;
  final List<Widget> children;
  final VoidCallback onSave;
  const FormDialog({
    required this.title,
    required this.children,
    required this.onSave,
    super.key,
  });
  @override
  Widget build(BuildContext c) => AlertDialog(
    title: Text(title),
    content: SizedBox(
      width: 500,
      child: SingleChildScrollView(child: Column(children: children)),
    ),
    actions: [
      TextButton(onPressed: () => Navigator.pop(c), child: const Text('إلغاء')),
      FilledButton(onPressed: onSave, child: const Text('حفظ')),
    ],
  );
}

class IrrigationsPage extends StatefulWidget {
  final StationRepository r;
  final bool manager;
  final int userId;
  final VoidCallback? onNewIrrigation;
  const IrrigationsPage(
    this.r, {
    required this.manager,
    required this.userId,
    this.onNewIrrigation,
    super.key,
  });
  @override
  State<IrrigationsPage> createState() => _IrrigationsState();
}

class _IrrigationsState extends State<IrrigationsPage> {
  List<Map<String, Object?>> rows = [];
  List<Map<String, Object?>> bs = [];
  String q = '';
  int? bid;
  bool loading = true;
  String systemTypeFilter = 'current';
  DateTimeRange? customRange;
  DateTimeRange? _automaticRange;
  bool _dateFilterEdited = false;
  String _weekStartSetting = 'saturday';
  int _loadGeneration = 0;
  final TextEditingController reportPeriodController =
      TextEditingController(text: 'كل الفترة');

  @override
  void dispose() {
    reportPeriodController.dispose();
    super.dispose();
  }

  DateTime? _reportStart(String raw, DateTime now) {
    final value = raw.trim().toLowerCase();
    final today = DateTime(now.year, now.month, now.day);
    if (const {'كل الفترة', 'كل السجلات', 'الكل', 'تاريخ كامل'}.contains(value)) return null;
    if (const {'يوم', 'اليوم', '1 يوم', 'يوم واحد'}.contains(value)) return today;
    if (const {'هذا الأسبوع', 'هذا الاسبوع'}.contains(value)) {
      return PeriodRanges.weekStart(today, _weekStartSetting);
    }
    if (value == 'هذا الشهر') return DateTime(today.year, today.month, 1);
    if (const {'يومان', 'يومين', 'آخر يومين', '2 يوم', '2 أيام'}.contains(value)) {
      return today.subtract(const Duration(days: 1));
    }
    if (const {'أسبوع', 'اسبوع', 'أسبوع واحد', 'آخر أسبوع', '7 أيام'}.contains(value)) {
      return today.subtract(const Duration(days: 6));
    }
    if (const {'شهر', 'شهر واحد', 'آخر شهر', '30 يوم', '30 أيام'}.contains(value)) {
      return today.subtract(const Duration(days: 29));
    }
    final match = RegExp(r'^(\d{1,3})\s*(?:يوم|أيام|ايام|يومان|يومين)$').firstMatch(value);
    if (match != null) {
      final count = int.tryParse(match.group(1) ?? '');
      if (count != null && count >= 1 && count <= 365) {
        return today.subtract(Duration(days: count - 1));
      }
    }
    return null;
  }

  Future<void> printIrrigationsReport() async {
    final now = AppClock.now();
    final allPeriod = const {'كل الفترة', 'كل السجلات', 'الكل', 'تاريخ كامل'}
        .contains(reportPeriodController.text.trim().toLowerCase());
    final from = _activeFrom;
    final to = _activeTo ?? DateTime(now.year, now.month, now.day);
    if (!allPeriod && from == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'اختر يومًا أو يومين أو أسبوعًا أو شهرًا، أو اكتب مدة مثل 3 أيام (حتى 365 يومًا).',
          ),
        ),
      );
      return;
    }

    try {
      // اجلب بيانات التقرير من قاعدة البيانات مباشرة، لا من القائمة المعروضة
      // التي قد تكون محدودة بفلتر الشاشة أو لم تُحمّل بعد.
      final reportRows = await widget.r.report(
        'irrigations',
        from: from,
        to: to,
        beneficiaryId: bid,
        systemType: _activeSystemType,
      );

      final outputRows = reportRows.where((x) => filteredRows.any((v) => v['id'] == (x['irrigation_id'] ?? x['id']))).toList();
      // الطباعة تتبع البحث الحالي أيضاً، وليس فقط مرشحات قاعدة البيانات.
      if (outputRows.isEmpty) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            duration: Duration(seconds: 6),
            content: Text(
              'استعلام تقرير السقايات أعاد 0 سجلًا قبل إنشاء PDF. راجع الفترة وفلتر المنظومة والمستفيد؛ لم يتم حذف أو تعديل أي بيانات.',
            ),
          ),
        );
        return;
      }
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            duration: const Duration(seconds: 3),
            content: Text(
              'تم جلب ${outputRows.length} سجلًا وفق فلاتر الشاشة. جارٍ إنشاء PDF…',
            ),
          ),
        );
      }

      await ReportService(widget.r).printPdf(
        'irrigations',
        from: from,
        to: to,
        beneficiaryId: bid,
        systemType: _activeSystemType,
        sourceRows: outputRows,
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('تعذر إنشاء تقرير السقايات: ${friendlyError(e)}'),
        ),
      );
    }
  }

  Future<void> createIrrigationsPdf() async {
    final now = AppClock.now();
    final allPeriod = const {'كل الفترة', 'كل السجلات', 'الكل', 'تاريخ كامل'}
        .contains(reportPeriodController.text.trim().toLowerCase());
    final from = _activeFrom;
    final to = _activeTo ?? DateTime(now.year, now.month, now.day);
    if (!allPeriod && from == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('حدد فترة صحيحة قبل إنشاء ملف PDF.')),
      );
      return;
    }
    try {
      final reportRows = await widget.r.report(
        'irrigations',
        from: from,
        to: to,
        beneficiaryId: bid,
        systemType: _activeSystemType,
      );
      final outputRows = reportRows.where((x) => filteredRows.any((v) => v['id'] == (x['irrigation_id'] ?? x['id']))).toList();
      if (outputRows.isEmpty) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('لا توجد بيانات مطابقة للفلاتر لإنشاء PDF.')),
        );
        return;
      }
      final bytes = await ReportService(widget.r).pdf(
        'irrigations',
        from: from,
        to: to,
        beneficiaryId: bid,
        systemType: _activeSystemType,
        sourceRows: outputRows,
      );
      if (bytes.isEmpty) throw StateError('ملف PDF الناتج فارغ.');
      await ReportPdfPreviewService.open(
        bytes: bytes,
        suggestedName: 'تقرير السقايات التفصيلي ${DateFormat('yyyyMMdd_HHmm').format(now)}',
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('تم تجهيز PDF من ${outputRows.length} سجلًا وفق الفلاتر المحددة.')),
        );
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('تعذر إنشاء/مشاركة PDF السقايات: ${friendlyError(e)}')),
      );
    }
  }

  DateTime? get _activeFrom {
    if (customRange != null) return DateTime(customRange!.start.year, customRange!.start.month, customRange!.start.day);
    if (_automaticRange != null) return _automaticRange!.start;
    final now = AppClock.now();
    final all = const {'كل الفترة', 'كل السجلات', 'الكل', 'تاريخ كامل'}.contains(reportPeriodController.text.trim().toLowerCase());
    return all ? null : _reportStart(reportPeriodController.text, now);
  }
  DateTime? get _activeTo {
    if (customRange != null) return DateTime(customRange!.end.year, customRange!.end.month, customRange!.end.day);
    if (_automaticRange != null) return _automaticRange!.end;
    final now = AppClock.now();
    return DateTime(now.year, now.month, now.day);
  }
  String? get _activeSystemType => systemTypeFilter == 'current' ? null : systemTypeFilter;
  List<Map<String, Object?>> get filteredRows => rows.where((x) {
    final query = q.trim().toLowerCase();
    if (query.isEmpty) return true;
    return [x['beneficiary_name'], x['party_name'], x['phone'], x['beneficiary_phone'], x['id'], x['invoice_number'], x['notes'], x['pump_name']]
        .any((value) => '$value'.toLowerCase().contains(query));
  }).toList();
  Future<void> chooseCustomRange() async {
    final now = AppClock.now();
    final picked = await showDateRangePicker(context: context, firstDate: DateTime(2000), lastDate: DateTime(now.year, now.month, now.day), initialDateRange: customRange, helpText: 'اختر فترة السقايات', saveText: 'تطبيق');
    if (picked == null || !mounted) return;
    setState(() {
      _dateFilterEdited = true;
      _automaticRange = null;
      customRange = picked;
      reportPeriodController.text = 'فترة مخصصة';
    });
    await load();
  }
  Future<void> load() async {
    final generation = ++_loadGeneration;
    if (mounted) setState(() => loading = true);
    try {
      final x = await widget.r.irrigations(from: _activeFrom, to: _activeTo, beneficiaryId: bid, systemType: _activeSystemType);
      if (!mounted || generation != _loadGeneration) return;
      setState(() { rows = x; loading = false; });
    } catch (_) {
      if (mounted && generation == _loadGeneration) setState(() => loading = false);
    }
  }
  /// Set the initial period only once. Manual date choices must win if
  /// the database lookup completes after a user edits the dropdown.
  Future<void> _loadInitialAutomaticPeriod() async {
    try {
      final selection = await AutomaticIrrigationPeriod.forRepository(
        widget.r,
        systemType: _activeSystemType,
      );
      final config = await widget.r.settings();
      if (!mounted) return;
      if (!_dateFilterEdited) {
        setState(() {
          _weekStartSetting = config['week_start'] ?? 'saturday';
          _automaticRange = DateTimeRange(
            start: selection.from,
            end: selection.to,
          );
          reportPeriodController.text = switch (selection.key) {
            'today' => 'يوم',
            'week' => 'هذا الأسبوع',
            _ => 'هذا الشهر',
          };
        });
      }
    } catch (_) {
      // Preserve the old readable list if the new optional lookup fails.
    }
    if (mounted) await load();
  }

  @override
  void initState() {
    super.initState();
    widget.r.beneficiaries().then((x) {
      if (mounted) setState(() => bs = x);
    });
    _loadInitialAutomaticPeriod();
  }

  String _timeOf(Object? value) {
    final d = DateTime.tryParse('$value');
    if (d == null) return '-';
    final hour = d.hour % 12 == 0 ? 12 : d.hour % 12;
    final period = d.hour < 12 ? 'ص' : 'م';
    return '${hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')} $period';
  }

  Future<void> cancelIrrigationRow(Map<String, Object?> x) async {
    final reason = await askReason(
      context,
      'إلغاء السقاية',
      message:
          'سيُعكس القيد المحاسبي وتُلغى الدفعة المرافقة (إن وُجدت) ويُعاد أثرها على الصندوق. المبلغ: ${money(x['total_amount'])}',
    );
    if (reason == null || !mounted) return;
    if (!await runGuarded(
      context,
      () => widget.r.accounting.cancelIrrigation(
        x['id'] as int,
        widget.userId,
        reason,
      ),
    )) {
      return;
    }
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('تم إلغاء السقاية وعكس أثرها')),
      );
    }
    await load();
  }

  @override
  Widget build(BuildContext c) {
    final filtered = filteredRows;
    return PageFrame(
      title: 'السقايات',
      subtitle: 'سجل السقايات مع البحث والتصفية ومراجعة الحالة',
      actions: [
        FilledButton.icon(
          onPressed: widget.onNewIrrigation ?? () => Navigator.push(
            c,
            MaterialPageRoute(
              builder: (_) =>
                  NewIrrigationPage(widget.r, manager: widget.manager),
            ),
          ).then((_) => load()),
          icon: const Icon(Icons.add),
          label: const Text('سقاية جديدة'),
        ),
      ],
      child: Column(
        children: [
          Wrap(
            spacing: 10,
            runSpacing: 10,
            children: [
              SizedBox(
                width: 280,
                child: DebouncedSearchField(
                  onChanged: (v) => setState(() => q = v),
                  decoration: const InputDecoration(
                    prefixIcon: Icon(Icons.search),
                    labelText: 'بحث بالاسم أو الهاتف أو رقم السقاية أو الملاحظة',
                  ),
                ),
              ),
              SizedBox(
                width: 240,
                child: DropdownButtonFormField<int>(
                  initialValue: bid,
                  items: [
                    const DropdownMenuItem<int>(
                      value: null,
                      child: Text('كل المستفيدين'),
                    ),
                    for (final b in bs)
                      DropdownMenuItem(
                        value: b['id'] as int,
                        child: Text('${b['name']}'),
                      ),
                  ],
                  onChanged: (v) {
                    setState(() => bid = v);
                    load();
                  },
                  decoration: const InputDecoration(labelText: 'المستفيد'),
                ),
              ),
              SizedBox(
                width: 250,
                child: DropdownMenu<String>(
                  controller: reportPeriodController,
                  label: const Text('فترة السقايات'),
                  enableFilter: true,
                  enableSearch: true,
                  expandedInsets: EdgeInsets.zero,
                  onSelected: (value) {
                    if (value != null) {
                      setState(() {
                        _dateFilterEdited = true;
                        customRange = null;
                        _automaticRange = null;
                      });
                      load();
                    }
                  },
                  dropdownMenuEntries: const [
                    DropdownMenuEntry(value: 'كل الفترة', label: 'كل الفترة'),
                    DropdownMenuEntry(value: 'يوم', label: 'اليوم'),
                    DropdownMenuEntry(value: 'يومان', label: 'آخر يومين'),
                    DropdownMenuEntry(value: 'هذا الأسبوع', label: 'هذا الأسبوع'),
                    DropdownMenuEntry(value: 'هذا الشهر', label: 'هذا الشهر'),
                    DropdownMenuEntry(value: 'أسبوع', label: 'آخر أسبوع'),
                    DropdownMenuEntry(value: 'شهر', label: 'آخر شهر'),
                  ],
                ),
              ),
              SizedBox(width: 210, child: DropdownButtonFormField<String>(
                initialValue: systemTypeFilter,
                decoration: const InputDecoration(labelText: 'نوع المنظومة'),
                items: const [
                  DropdownMenuItem(value: 'current', child: Text('منظومة المحطة الحالية')),
                  DropdownMenuItem(value: 'all', child: Text('كل المنظومات')),
                  DropdownMenuItem(value: 'diesel', child: Text('ديزل')),
                  DropdownMenuItem(value: 'solar', child: Text('شمسي')),
                  DropdownMenuItem(value: 'equivalent_hybrid', child: Text('النوع الثالث')),
                ],
                onChanged: (value) { if (value != null) { setState(() => systemTypeFilter = value); load(); } },
              )),
              OutlinedButton.icon(onPressed: loading ? null : chooseCustomRange, icon: const Icon(Icons.date_range), label: const Text('فترة مخصصة')),
              ReportPdfLongPress(
  enabled: !loading,
  onLongPress: () => ReportPdfPreviewService.shareOnLongPress(printIrrigationsReport),
  child: FilledButton.icon(
                onPressed: loading ? null : printIrrigationsReport,
                icon: const Icon(Icons.print_rounded),
                label: const Text('طباعة تقرير السقايات'),
              ),
),
              ReportPdfLongPress(
  enabled: !loading,
  onLongPress: () => ReportPdfPreviewService.shareOnLongPress(createIrrigationsPdf),
  child: OutlinedButton.icon(
                onPressed: loading ? null : createIrrigationsPdf,
                icon: const Icon(Icons.picture_as_pdf_rounded),
                label: const Text('إنشاء PDF'),
              ),
),
            ],
          ),
          const SizedBox(height: 10),
          if (loading) const LinearProgressIndicator(),
          const SizedBox(height: 8),
          Expanded(
            child: filtered.isEmpty && !loading
                ? const EmptyView('لا توجد سقايات مطابقة')
                : Card(
                    margin: EdgeInsets.zero,
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: SingleChildScrollView(
                        child: DataTable(
                          headingRowHeight: 52,
                          dataRowMinHeight: 62,
                          columns: const [
                            DataColumn(label: Text('الجهة')),
                            DataColumn(label: Text('من')),
                            DataColumn(label: Text('إلى')),
                            DataColumn(label: Text('المدة')),
                            DataColumn(label: Text('المدفوع')),
                            DataColumn(label: Text('المبلغ')),
                            DataColumn(label: Text('الغيم')),
                            DataColumn(label: Text('حالة الخصم')),
                            DataColumn(label: Text('إجراء')),
                          ],
                          rows: [
                            for (final x in filtered)
                              DataRow(
                                cells: [
                                  DataCell(
                                    Text(
                                      '${x['beneficiary_name'] ?? '-'}',
                                      style: const TextStyle(
                                        fontWeight: FontWeight.w800,
                                      ),
                                    ),
                                  ),
                                  DataCell(Text((x['is_quick'] as num?)?.toInt() == 1 ? '—' : _timeOf(x['start_datetime']))),
                                  DataCell(Text((x['is_quick'] as num?)?.toInt() == 1 ? '—' : _timeOf(x['end_datetime']))),
                                  DataCell(Text('${x['minutes'] ?? 0} دقيقة')),
                                  DataCell(Text(money(x['paid_amount']))),
                                  DataCell(Text(money(x['total_amount']))),
                                  DataCell(
                                    Text('${x['cloud_minutes'] ?? 0} دقيقة'),
                                  ),
                                  DataCell(
                                    Chip(
                                      avatar: Icon(
                                        ((x['cloud_minutes'] as num?)
                                                        ?.round() ??
                                                    0) >
                                                0
                                            ? Icons.cloud
                                            : Icons.cloud_off,
                                        size: 16,
                                      ),
                                      label: Text(
                                        ((x['cloud_minutes'] as num?)
                                                        ?.round() ??
                                                    0) >
                                                0
                                            ? 'تم الخصم'
                                            : 'لا يوجد خصم',
                                      ),
                                    ),
                                  ),
                                  DataCell(
                                    IconButton(
                                      tooltip: 'إلغاء السقاية',
                                      onPressed: () => cancelIrrigationRow(x),
                                      icon: Icon(
                                        Icons.cancel_outlined,
                                        color: SaqiaTheme.reportError,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                          ],
                        ),
                      ),
                    ),
                  ),
          ),
        ],
      ),
    );
  }
}

class SessionsPage extends StatefulWidget {
  final StationRepository r;
  final int userId;
  const SessionsPage(this.r, {required this.userId, super.key});
  @override
  State<SessionsPage> createState() => _SessionsState();
}

class _SessionsState extends State<SessionsPage> {
  List<Map<String, Object?>> rows = [];
  Timer? _searchDebounce;
  int _searchGeneration = 0;
  List<Map<String, Object?>> bs = [], qs = [], ps = [], bookings = [], ws = [];
  String q = '';
  String queueType = 'circular';
  Timer? ticker;
  DateTime now = AppClock.now();

  Future<void> load() async {
    try {
      final generation = ++_searchGeneration;
      final a = await widget.r.sessions(search: q);
      if (!mounted || generation != _searchGeneration) return;
      final b = await widget.r.beneficiaries();
      final workers = await widget.r.workers();
      final st = await widget.r.settings();
      final queueTypeValue = st['queue_type'] ?? 'circular';
      final queue = queueTypeValue == 'booking'
          ? <Map<String, Object?>>[]
          : await widget.r.queue();
      final bookingsValue = queueTypeValue == 'booking'
          ? await widget.r.bookings('scheduled')
          : <Map<String, Object?>>[];
      final selectedId = int.tryParse(st['selected_pump_id'] ?? '');
      final pumps = selectedId == null
          ? <Map<String, Object?>>[]
          : await widget.r.db.query(
              'pumps',
              where: 'id=? AND active=1',
              whereArgs: [selectedId],
            );
      if (mounted && generation == _searchGeneration) {
        setState(() {
          rows = a;
          bs = b;
          ws = workers;
          qs = queue;
          bookings = bookingsValue;
          queueType = queueTypeValue;
          ps = pumps;
        });
      }
    } catch (e) {
      msg(friendlyError(e));
    }
  }

  @override
  void initState() {
    super.initState();
    load();
    ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() => now = AppClock.now());
    });
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _searchGeneration++;
    ticker?.cancel();
    super.dispose();
  }

  Future<void> start() async {
    int? b = bs.isEmpty ? null : bs.first['id'] as int;
    int? p = ps.isEmpty ? null : ps.first['id'] as int;
    int? queueId;
    int? bookId;
    final bookings = await widget.r.bookings('scheduled');
    if (!mounted) return;

    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => StatefulBuilder(
        builder: (c, s) => AlertDialog(
          title: const Text('بدء جلسة سقي'),
          content: SizedBox(
            width: 480,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                DropdownButtonFormField<int>(
                  initialValue: b,
                  items: [
                    for (final x in bs)
                      DropdownMenuItem(
                        value: x['id'] as int,
                        child: Text('${x['name']}'),
                      ),
                  ],
                  onChanged: (v) => s(() => b = v),
                  decoration: const InputDecoration(labelText: 'المستفيد'),
                ),
                DropdownButtonFormField<int>(
                  initialValue: queueType == 'booking' ? bookId : queueId,
                  items: [
                    const DropdownMenuItem<int>(
                      value: null,
                      child: Text('بدون ربط بالدور'),
                    ),
                    if (queueType == 'booking')
                      for (final x in bookings.where(
                        (x) => b == null || x['beneficiary_id'] == b,
                      ))
                        DropdownMenuItem(
                          value: x['id'] as int,
                          child: Text(
                            'الدور • ${x['beneficiary_name']} • ${x['scheduled_start'] ?? 'الموعد غير محدد'}',
                          ),
                        )
                    else
                      for (final x in qs.where(
                        (x) => b == null || x['beneficiary_id'] == b,
                      ))
                        DropdownMenuItem(
                          value: x['id'] as int,
                          child: Text(
                            'الدور ${x['position']} • ${x['beneficiary_name']}',
                          ),
                        ),
                  ],
                  onChanged: (v) => s(() {
                    queueId = queueType == 'circular' ? v : null;
                    bookId = queueType == 'booking' ? v : null;
                  }),
                  decoration: InputDecoration(
                    labelText: queueType == 'booking'
                        ? 'الدور المحجوز'
                        : 'الدور الحالي',
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c),
              child: const Text('إلغاء'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(c, b != null && p != null),
              child: const Text('بدء'),
            ),
          ],
        ),
      ),
    );

    if (ok == true) {
      try {
        await widget.r.startSession(
          beneficiaryId: b!,
          pumpId: p!,
          queueId: queueId,
          bookingId: bookId,
        );
        await load();
      } catch (e) {
        msg(friendlyError(e));
      }
    }
  }

  Future<void> stop(int id) async {
    int? operatorWorkerId;
    final selected = await showDialog<int?>(
      context: context,
      builder: (_) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: const Text('إنهاء جلسة السقي'),
          content: DropdownButtonFormField<int>(
            initialValue: operatorWorkerId,
            items: [
              const DropdownMenuItem<int>(value: null, child: Text('بدون عامل منفذ')),
              ...ws.map((w) => DropdownMenuItem<int>(
                value: w['id'] as int,
                child: Text('${w['name']} • ${w['pay_type'] == 'hourly' ? 'بالساعة' : w['pay_type'] == 'percentage' ? 'نسبة' : 'راتب شهري'}'),
              )),
            ],
            onChanged: (v) => setDialogState(() => operatorWorkerId = v),
            decoration: const InputDecoration(labelText: 'العامل المنفذ (اختياري)'),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context), child: const Text('إلغاء')),
            FilledButton(onPressed: () => Navigator.pop(context, operatorWorkerId), child: const Text('إنهاء وترحيل')),
          ],
        ),
      ),
    );
    if (!mounted) return;
    // القيمة null قد تعني «بدون عامل» أو إلغاء الحوار؛ نتحقق من الإغلاق عبر زر
    // مستقل حتى لا نوقف الجلسة عند الضغط خارج النافذة.
    if (selected == null && ws.isNotEmpty) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (_) => AlertDialog(
          title: const Text('إنهاء بدون عامل؟'),
          content: const Text('سيتم ترحيل كامل قيمة السقاية دون خصم استحقاق عامل.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('إلغاء')),
            FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('متابعة')),
          ],
        ),
      );
      if (confirmed != true) return;
    }
    String? hybridSource;
    final currentSettings = await widget.r.settings();
    if ((currentSettings['system_type'] ?? 'diesel') == 'equivalent_hybrid') {
      hybridSource = await showDialog<String>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('مصدر تشغيل الجلسة'),
          content: const Text('حدد مصدر التشغيل الذي استُخدم في هذه الجلسة.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialogContext, 'diesel'), child: const Text('ديزل')),
            TextButton(onPressed: () => Navigator.pop(dialogContext, 'solar'), child: const Text('طاقة شمسية')),
          ],
        ),
      );
      if (hybridSource == null) return;
    }
    try {
      await widget.r.stopSession(id, operatorWorkerId: selected, userId: widget.userId, hybridSource: hybridSource);
      await load();
      msg('تم إنهاء الجلسة وإنشاء السقاية المحاسبية');
    } catch (e) {
      msg(friendlyError(e));
    }
  }

  Future<void> postpone(int id) async {
    final c = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => FormDialog(
        title: 'تأجيل جلسة',
        children: [
          TextField(
            controller: c,
            decoration: const InputDecoration(
              labelText: 'سبب التأجيل *',
              hintText: 'سيظهر في سجل التدقيق',
            ),
          ),
        ],
        onSave: () => Navigator.pop(context, c.text.trim().isNotEmpty),
      ),
    );
    if (ok == true) {
      if (!mounted) return;
      if (!await runGuarded(
        context,
        () => widget.r.postponeSession(id, c.text, userId: widget.userId),
      )) {
        return;
      }
      await load();
    }
  }

  String elapsed(Object? start) {
    if (start == null) return '00:00:00';
    final d = now.difference(DateTime.tryParse('$start') ?? now);
    final h = d.inHours.toString().padLeft(2, '0');
    final m = (d.inMinutes % 60).toString().padLeft(2, '0');
    final sec = (d.inSeconds % 60).toString().padLeft(2, '0');
    return '$h:$m:$sec';
  }

  void msg(String x) {
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(x)));
    }
  }

  @override
  Widget build(BuildContext c) {
    final filtered = rows;
    return PageFrame(
      title: 'جلسات السقي',
      subtitle: 'مؤقت حقيقي محفوظ في قاعدة البيانات مع بدء وإيقاف وتأجيل',
      actions: [
        FilledButton.icon(
          onPressed: start,
          icon: const Icon(Icons.play_arrow),
          label: const Text('بدء جلسة'),
        ),
      ],
      child: Column(
        children: [
          DebouncedSearchField(
            onChanged: (v) {
              _searchGeneration++;
              setState(() => q = v);
              _searchDebounce?.cancel();
              _searchDebounce = Timer(const Duration(milliseconds: 300), load);
            },
            decoration: const InputDecoration(
              prefixIcon: Icon(Icons.search),
              labelText: 'بحث باسم المستفيد أو المضخة',
              hintText: 'ابحث داخل الجلسات',
            ),
          ),
          const SizedBox(height: 10),
          Expanded(
            child: filtered.isEmpty
                ? const EmptyView('لا توجد جلسات مطابقة')
                : ListView.separated(
                    itemCount: filtered.length,
                    separatorBuilder: (_, __) => const SizedBox(height: 7),
                    itemBuilder: (_, i) {
                      final x = filtered[i];
                      final running = x['status'] == 'running';
                      return Card(
                        child: ListTile(
                          leading: Icon(
                            running ? Icons.timer : Icons.check_circle,
                            color: running ? _green : _blue,
                          ),
                          title: Text(
                            '${x['beneficiary_name']} • ${x['pump_name']}',
                          ),
                          subtitle: Text(
                            '${statusName(x['status'])} • البداية: ${x['actual_start'] ?? x['planned_start'] ?? '-'}',
                          ),
                          trailing: Wrap(
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              if (running)
                                Padding(
                                  padding: const EdgeInsets.all(8),
                                  child: Text(
                                    elapsed(x['actual_start']),
                                    style: TextStyle(
                                      fontFamily: null,
                                      fontSize: 18,
                                      fontWeight: FontWeight.w900,
                                      color: _cyan,
                                    ),
                                  ),
                                ),
                              if (running)
                                IconButton(
                                  tooltip: 'إنهاء الجلسة',
                                  onPressed: () => stop(x['id'] as int),
                                  icon: Icon(
                                    Icons.stop_circle,
                                    color: SaqiaTheme.reportError,
                                  ),
                                ),
                              if (running)
                                IconButton(
                                  tooltip: 'تأجيل',
                                  onPressed: () => postpone(x['id'] as int),
                                  icon: const Icon(Icons.pause_circle),
                                ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

class QueueBookingPage extends StatefulWidget {
  final StationRepository r;
  final int userId;
  final bool manager;
  final bool quickRequest;
  const QueueBookingPage(
    this.r, {
    required this.userId,
    required this.manager,
    this.quickRequest = false,
    super.key,
  });
  @override
  State<QueueBookingPage> createState() => _QueueState();
}

class _QueueState extends State<QueueBookingPage> {
  List<Map<String, Object?>> q = [], b = [], bs = [];
  String? status;
  String queueType = 'circular';

  bool get isBookingMode => queueType == 'booking';

  Future<void> load() async {
    final settings = await widget.r.settings();
    final mode = settings['queue_type'] ?? 'circular';
    final allBeneficiaries = await widget.r.beneficiaries();
    final queue = mode == 'booking'
        ? <Map<String, Object?>>[]
        : await widget.r.queue();
    final bookings = mode == 'booking'
        ? await widget.r.bookings(status)
        : <Map<String, Object?>>[];
    if (mounted) {
      setState(() {
        queueType = mode;
        q = queue;
        b = bookings;
        bs = allBeneficiaries;
      });
    }
  }

  @override
  void initState() {
    super.initState();
    if (widget.quickRequest) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _openQuickRequest());
    } else {
      load();
    }
  }

  Future<void> _openQuickRequest() async {
    await load();
    if (!mounted) return;
    await book();
    if (mounted) Navigator.of(context).maybePop();
  }

  Future<void> addQueue() async {
    int? id = bs.isEmpty ? null : bs.first['id'] as int;
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => StatefulBuilder(
        builder: (c, s) => AlertDialog(
          title: const Text('إضافة إلى الدور'),
          content: DropdownButtonFormField<int>(
            initialValue: id,
            items: [
              for (final x in bs)
                DropdownMenuItem(
                  value: x['id'] as int,
                  child: Text('${x['name']}'),
                ),
            ],
            onChanged: (v) => s(() => id = v),
            decoration: const InputDecoration(labelText: 'المستفيد'),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c),
              child: const Text('إلغاء'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(c, id != null),
              child: const Text('إضافة'),
            ),
          ],
        ),
      ),
    );
    if (ok == true && id != null) {
      await widget.r.enqueue(id!, userId: widget.userId);
      await load();
    }
  }

  Future<void> book() async {
    int? id = bs.isEmpty ? null : bs.first['id'] as int;
    final n = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => StatefulBuilder(
        builder: (c, s) => AlertDialog(
          title: const Text('إضافة طلب إلى الدور'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              DropdownButtonFormField<int>(
                initialValue: id,
                items: [
                  for (final x in bs)
                    DropdownMenuItem(
                      value: x['id'] as int,
                      child: Text('${x['name']}'),
                    ),
                ],
                onChanged: (v) => s(() => id = v),
                decoration: const InputDecoration(labelText: 'المستفيد'),
              ),
              TextField(
                controller: n,
                decoration: const InputDecoration(labelText: 'ملاحظات'),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c),
              child: const Text('إلغاء'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(c, id != null),
              child: const Text('إرسال الطلب'),
            ),
          ],
        ),
      ),
    );
    if (ok == true && id != null) {
      if (!mounted) return;
      if (!await runGuarded(
        context,
        () => widget.r.createBooking(id!, n.text, userId: widget.userId),
      )) {
        return;
      }
      await load();
    }
  }

  Future<void> review(Map<String, Object?> x) async {
    String st = 'scheduled';
    final reason = TextEditingController();
    DateTime? start;
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => StatefulBuilder(
        builder: (c, s) => AlertDialog(
          title: Text('إدارة دور ${x['beneficiary_name']}'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              DropdownButtonFormField<String>(
                initialValue: st,
                items: const [
                  DropdownMenuItem(
                    value: 'scheduled',
                    child: Text('محدد الموعد'),
                  ),
                  DropdownMenuItem(value: 'accepted', child: Text('مقبول')),
                  DropdownMenuItem(value: 'cancelled', child: Text('ملغى')),
                ],
                onChanged: (v) => s(() => st = v!),
                decoration: const InputDecoration(labelText: 'الحالة'),
              ),
              TextField(
                controller: reason,
                decoration: const InputDecoration(
                  labelText: 'السبب أو الملاحظة',
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c),
              child: const Text('إلغاء'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(c, true),
              child: const Text('حفظ'),
            ),
          ],
        ),
      ),
    );
    if (ok != true) return;
    if (st == 'scheduled' || st == 'accepted') {
      if (!mounted) return;
      final d = await showDatePicker(
        context: context,
        firstDate: AppClock.now(),
        lastDate: DateTime(2100),
        initialDate: AppClock.now(),
        locale: const Locale('ar'),
      );
      if (d != null) {
        if (!mounted) return;
        final t = await showTimePicker(
          context: context,
          initialTime: TimeOfDay.now(),
          helpText: 'اختيار وقت الموعد',
        );
        if (t != null) {
          start = DateTime(d.year, d.month, d.day, t.hour, t.minute);
        }
      }
    }
    if (st == 'cancelled' && reason.text.trim().isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('سبب الإلغاء مطلوب')));
      }
      return;
    }
    if (!mounted) return;
    if (!await runGuarded(
      context,
      () => widget.r.reviewBooking(
        x['id'] as int,
        status: st,
        reviewer: widget.userId,
        reason: reason.text,
        start: start,
        end: start?.add(const Duration(hours: 1)),
      ),
    )) {
      return;
    }
    await load();
  }

  Future<void> cancelBooking(Map<String, Object?> x) async {
    final reason = await askReason(
      context,
      'إلغاء حجز ${x['beneficiary_name']}',
    );
    if (reason == null || !mounted) return;
    if (!await runGuarded(
      context,
      () => widget.r.reviewBooking(
        x['id'] as int,
        status: 'cancelled',
        reviewer: widget.userId,
        reason: reason,
      ),
    )) {
      return;
    }
    await load();
  }

  Future<void> editBookingNotes(Map<String, Object?> x) async {
    final c = TextEditingController(text: '${x['notes'] ?? ''}');
    final ok = await showDialog<bool>(
      context: context,
      builder: (d) => FormDialog(
        title: 'تعديل ملاحظات الحجز',
        children: [
          TextField(
            controller: c,
            decoration: const InputDecoration(labelText: 'ملاحظات'),
          ),
        ],
        onSave: () => Navigator.pop(d, true),
      ),
    );
    if (ok == true) {
      if (!mounted) return;
      if (!await runGuarded(
        context,
        () => widget.r.updateBookingNotes(
          x['id'] as int,
          c.text,
          userId: widget.userId,
        ),
      )) {
        return;
      }
      await load();
    }
  }

  Future<void> postpone(int id) async {
    final c = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => FormDialog(
        title: 'تأجيل الدور',
        children: [
          TextField(
            controller: c,
            decoration: const InputDecoration(labelText: 'سبب التأجيل *'),
          ),
        ],
        onSave: () => Navigator.pop(context, c.text.trim().isNotEmpty),
      ),
    );
    if (ok == true) {
      if (!mounted) return;
      if (!await runGuarded(
        context,
        () => widget.r.postponeQueue(id, c.text, userId: widget.userId),
      )) {
        return;
      }
      await load();
    }
  }

  Future<void> completeEntry(int id) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        title: const Text('تمت الخدمة'),
        content: const Text(
          'تسجيل أن هذا المستفيد خُدم دون سقاية في النظام؟ في الطابور الدائري يعود إلى آخر الدور.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(d, false),
            child: const Text('إلغاء'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(d, true),
            child: const Text('تأكيد'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    if (!await runGuarded(
      context,
      () => widget.r.completeQueue(id, userId: widget.userId),
    )) {
      return;
    }
    await load();
  }

  Future<void> overrideQ(int id) async {
    if (!widget.manager) return;
    final c = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => FormDialog(
        title: 'تجاوز الدور',
        children: [
          TextField(
            controller: c,
            decoration: const InputDecoration(labelText: 'سبب التجاوز *'),
          ),
        ],
        onSave: () => Navigator.pop(context, c.text.trim().isNotEmpty),
      ),
    );
    if (ok == true) {
      if (!mounted) return;
      if (!await runGuarded(
        context,
        () => widget.r.serveSpecific(id, widget.userId, c.text),
      )) {
        return;
      }
      await load();
    }
  }

  Future<void> exportQueueBookingHistoryPdf() async {
    final stationId = await widget.r.accounting.currentStationId();
    final history = await widget.r.db.query(
      'smart_queue_dispatch_history',
      where: 'station_id=?',
      whereArgs: [stationId],
      orderBy: 'occurred_at DESC,id DESC',
    );
    final latestByDispatch = <String, Map<String,Object?>>{};
    for (final event in history.reversed) {
      latestByDispatch['${event['dispatch_key']}'] = event;
    }
    final latest = latestByDispatch.values.toList();
    int total(String status) => latest.where((x) => x['status'] == status).length;
    final currentRows = <List<String>>[
      for (var i = 0; i < (isBookingMode ? b : q).length; i++)
        [
          '${(isBookingMode ? b : q)[i]['beneficiary_name'] ?? ''}',
          isBookingMode ? 'حجز' : 'طابور',
          '${i + 1}',
          switch ('${(isBookingMode ? b : q)[i]['status'] ?? ''}') {
            'new' => 'جديد',
            'under_review' => 'قيد المراجعة',
            'scheduled' => 'محدد الموعد',
            'accepted' => 'مقبول',
            'notified' => 'تم الإشعار',
            'waiting' => 'منتظر',
            'postponed' => 'مؤجل',
            'completed' || 'served' => 'تمت السقاية',
            'cancelled' => 'ملغي',
            _ => '${(isBookingMode ? b : q)[i]['status'] ?? '-'}',
          },
          '${(isBookingMode ? b : q)[i]['created_at'] ?? '-'}',
        ],
    ];
    final historyRows = history.reversed.map((event) => <String>[
      '${event['party_name_snapshot']}',
      event['dispatch_mode'] == 'booking' ? 'حجز' : 'طابور',
      '${event['original_position']}',
      switch ('${event['action']}') {
        'dispatched' => 'نقل',
        'served' => 'تمت السقاية',
        'returned' => 'لم تتم السقاية - عودة',
        'cancelled' => 'ملغي',
        'reactivated' => 'إعادة تفعيل',
        _ => '${event['action']}',
      },
      '${event['occurred_at']}',
    ]).toList();
    await OfficialReportTemplate.preview(
      reportTitle: 'كشف تاريخي للطوابير والحجوزات',
      summaryBoxes: [
        StatBoxData(number: '1', title: 'تمت السقاية', value: '${total('served')}'),
        StatBoxData(number: '2', title: 'لم تتم السقاية', value: '${total('not_served')}'),
        StatBoxData(number: '3', title: 'الملغون', value: '${total('cancelled')}'),
        StatBoxData(number: '4', title: 'الطلبات الحالية', value: '${currentRows.length}'),
      ],
      columns: const ['المستفيد', 'المسار', 'الترتيب', 'الحالة / العملية', 'التاريخ'],
      rows: currentRows,
      additionalSections: [
        OfficialReportTableSection(
          title: 'السجل التاريخي لعمليات النقل والعودة',
          columns: const ['المستفيد', 'المسار', 'الترتيب الأصلي', 'العملية', 'التاريخ'],
          rows: historyRows,
        ),
      ],
      printAfterGenerate: true,
      fileName: 'queue_booking_historical_report',
    );
  }

  @override
  Widget build(BuildContext c) {
    // في وضع الاختصار نعرض خلفية ثابتة فقط أثناء ظهور نموذج الحجز،
    // ولا نكشف شاشة إدارة الدور تحت النموذج.
    if (widget.quickRequest) {
      return Scaffold(
        backgroundColor: Theme.of(c).scaffoldBackgroundColor,
        body: const SizedBox.shrink(),
      );
    }
    final modeTitle = isBookingMode ? 'حجز' : 'دور دائري';
    final entries = isBookingMode ? b : q;
    return PageFrame(
      title: 'إدارة الدور',
      subtitle: 'مسار واحد للدور، يتغير أسلوبه حسب إعداد المحطة: $modeTitle',
      actions: [
        OutlinedButton.icon(
          onPressed: exportQueueBookingHistoryPdf,
          icon: const Icon(Icons.picture_as_pdf_rounded),
          label: const Text('كشف PDF تاريخي'),
        ),
        OutlinedButton.icon(
          onPressed: load,
          icon: const Icon(Icons.refresh_rounded),
          label: const Text('تحديث'),
        ),
        if (!isBookingMode)
          OutlinedButton.icon(
            onPressed: () => Navigator.push(
              c,
              MaterialPageRoute(builder: (_) => SmartQueuePage(widget.r, manager: widget.manager)),
            ),
            icon: const Icon(Icons.auto_awesome_motion_rounded),
            label: const Text('الدور الذكي'),
          ),
        if (isBookingMode)
          FilledButton.icon(
            onPressed: book,
            icon: const Icon(Icons.add_rounded),
            label: const Text('إضافة طلب للدور'),
          )
        else
          FilledButton.icon(
            onPressed: addQueue,
            icon: const Icon(Icons.add_rounded),
            label: const Text('إضافة إلى الدور'),
          ),
      ],
      child: ListView(
        children: [
          if (isBookingMode) ...[
            Wrap(
              spacing: 7,
              runSpacing: 7,
              children: [
                _statusChip('كل الطلبات', null),
                _statusChip('جديد', 'new'),
                _statusChip('قيد المراجعة', 'under_review'),
                _statusChip('محدد الموعد', 'scheduled'),
                _statusChip('مكتمل', 'completed'),
                _statusChip('ملغى', 'cancelled'),
              ],
            ),
            const SizedBox(height: 14),
          ],
          SectionCard(
            title: isBookingMode ? 'الدور الحالي' : 'ترتيب الدور الحالي',
            icon: Icons.format_list_numbered_rounded,
            child: entries.isEmpty
                ? EmptyView(
                    isBookingMode ? 'لا توجد طلبات في الدور' : 'الدور فارغ',
                  )
                : Column(
                    children: [
                      for (var i = 0; i < entries.length; i++)
                        Card(
                          clipBehavior: Clip.antiAlias,
                          child: Padding(
                            padding: const EdgeInsets.all(12),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                Row(
                                  crossAxisAlignment: CrossAxisAlignment.center,
                                  children: [
                                    CircleAvatar(
                                      child: Text(
                                        isBookingMode
                                            ? '${i + 1}'
                                            : '${entries[i]['position']}',
                                      ),
                                    ),
                                    const SizedBox(width: 12),
                                    Expanded(
                                      child: Row(
                                        children: [
                                          Expanded(
                                            flex: 2,
                                            child: Text(
                                              '${entries[i]['beneficiary_name']}',
                                              style: Theme.of(c).textTheme.titleMedium,
                                              maxLines: 2,
                                              overflow: TextOverflow.ellipsis,
                                            ),
                                          ),
                                          const SizedBox(width: 10),
                                          Expanded(
                                            flex: 3,
                                            child: Text(
                                              isBookingMode
                                                  ? '${statusName(entries[i]['status'])} • ${entries[i]['created_at']} • ${entries[i]['scheduled_start'] ?? 'الموعد غير محدد'}'
                                                  : '${statusName(entries[i]['status'])} • مرات التأجيل: ${entries[i]['postponed_count'] ?? 0}',
                                              style: Theme.of(c).textTheme.bodySmall,
                                              maxLines: 2,
                                              overflow: TextOverflow.ellipsis,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 8),
                                Align(
                                  alignment: AlignmentDirectional.centerEnd,
                                  child: Wrap(
                                    spacing: 4,
                                    runSpacing: 4,
                                    children: [
                                      IconButton(
                                        tooltip: 'التفاصيل',
                                        onPressed: () => Navigator.push(
                                          c,
                                          MaterialPageRoute(
                                            builder: (_) => RecordDetailsPage(
                                              widget.r,
                                              kind: isBookingMode ? 'booking' : 'queue',
                                              id: entries[i]['id'] as int,
                                              title: 'تفاصيل الدور',
                                            ),
                                          ),
                                        ),
                                        icon: const Icon(Icons.info_outline_rounded),
                                      ),
                                      if (isBookingMode) ...[
                                        if (!const {'completed', 'cancelled'}
                                            .contains('${entries[i]['status']}')) ...[
                                          IconButton(
                                            tooltip: 'إدارة الدور',
                                            onPressed: () => review(entries[i]),
                                            icon: const Icon(Icons.edit_calendar_rounded),
                                          ),
                                          IconButton(
                                            tooltip: 'تعديل الملاحظات',
                                            onPressed: () => editBookingNotes(entries[i]),
                                            icon: const Icon(Icons.edit_note_rounded),
                                          ),
                                          IconButton(
                                            tooltip: 'إلغاء الحجز',
                                            onPressed: () => cancelBooking(entries[i]),
                                            icon: Icon(Icons.cancel_outlined, color: SaqiaTheme.reportError),
                                          ),
                                        ],
                                      ] else ...[
                                        IconButton(
                                          tooltip: 'غياب / تأجيل (حسب سياسة الغياب)',
                                          onPressed: () => postpone(entries[i]['id'] as int),
                                          icon: const Icon(Icons.pause_rounded),
                                        ),
                                        IconButton(
                                          tooltip: 'تمت الخدمة',
                                          onPressed: () => completeEntry(entries[i]['id'] as int),
                                          icon: const Icon(Icons.check_circle_outline_rounded),
                                        ),
                                        if (widget.manager)
                                          IconButton(
                                            tooltip: 'تجاوز',
                                            onPressed: () => overrideQ(entries[i]['id'] as int),
                                            icon: const Icon(Icons.flash_on_rounded),
                                          ),
                                      ],
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                    ],
                  ),
          ),
          if (isBookingMode)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Text(
                'طلبات الحجز هنا هي مرحلة طلب الدور نفسها، وعند قبولها/تحديد موعدها تبقى في نفس المسار دون إنشاء قائمة طابور ثانية للمستخدم.',
                style: Theme.of(c).textTheme.bodySmall,
              ),
            ),
        ],
      ),
    );
  }

  Widget _statusChip(String label, String? value) => ChoiceChip(
    label: Text(label),
    selected: status == value,
    onSelected: (_) {
      setState(() => status = value);
      load();
    },
  );
}

class DieselPage extends StatefulWidget {
  final StationRepository r;
  final int userId;
  const DieselPage(this.r, {required this.userId, super.key});
  @override
  State<DieselPage> createState() => _DieselState();
}

class _DieselState extends State<DieselPage> {
  List<Map<String, Object?>> rows = [];
  Timer? _searchDebounce;
  int _searchGeneration = 0;
  List<Map<String, Object?>> bs = [], cs = [];
  double stock = 0;
  Map<String, Object?>? warning;
  String q = '';
  Future<void> load() async {
    // Invalidate older requests before the first await; otherwise a slower
    // configuration read could let an older search overwrite newer results.
    final generation = ++_searchGeneration;
    final cfg = await SystemConfig.load(widget.r);
    if (!mounted || generation != _searchGeneration) return;
    if (!cfg.isDiesel && !cfg.isThird) {
      if (mounted) setState(() => enabled = false);
      return;
    }
    final a = await widget.r.diesel(search: q);
    if (!mounted || generation != _searchGeneration) return;
    final b = await widget.r.beneficiaries(),
        c = await widget.r.cashboxes(),
        s = await widget.r.dieselStock(),
        w = await widget.r.dieselWarning();
    if (mounted && generation == _searchGeneration) {
      setState(() {
        rows = a;
        bs = b;
        cs = c;
        stock = s;
        warning = w;
      });
    }
  }

  @override
  void initState() {
    super.initState();
    load();
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _searchGeneration++;
    super.dispose();
  }

  Future<void> add() async {
    String kind = 'receipt';
    int? bid, cb = cs.isEmpty ? null : cs.first['id'] as int;
    final liters = TextEditingController(),
        price = TextEditingController(text: '0'),
        notes = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => StatefulBuilder(
        builder: (c, s) => AlertDialog(
          title: const Text('حركة ديزل'),
          content: SizedBox(
            width: 480,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                DropdownButtonFormField<String>(
                  initialValue: kind,
                  items: const [
                    DropdownMenuItem(
                      value: 'receipt',
                      child: Text('شراء وإضافة للمخزون'),
                    ),
                    DropdownMenuItem(
                      value: 'advance',
                      child: Text('سلفة ديزل'),
                    ),
                    DropdownMenuItem(
                      value: 'correction',
                      child: Text('تصحيح مخزون'),
                    ),
                  ],
                  onChanged: (v) => s(() => kind = v!),
                  decoration: const InputDecoration(labelText: 'نوع الحركة'),
                ),
                if (kind == 'delivery' || kind == 'advance')
                  DropdownButtonFormField<int>(
                    initialValue: bid,
                    items: [
                      for (final x in bs)
                        DropdownMenuItem(
                          value: x['id'] as int,
                          child: Text('${x['name']}'),
                        ),
                    ],
                    onChanged: (v) => s(() => bid = v),
                    decoration: const InputDecoration(labelText: 'المستفيد'),
                  ),
                if (kind == 'receipt')
                  DropdownButtonFormField<int>(
                    initialValue: cb,
                    items: [
                      for (final x in cs)
                        DropdownMenuItem(
                          value: x['id'] as int,
                          child: Text('${x['name']}'),
                        ),
                    ],
                    onChanged: (v) => s(() => cb = v),
                    decoration: const InputDecoration(labelText: 'الصندوق'),
                  ),
                TextField(
                  controller: liters,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(labelText: 'الكمية باللتر'),
                ),
                TextField(
                  controller: price,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(labelText: 'سعر اللتر'),
                ),
                TextField(
                  controller: notes,
                  decoration: const InputDecoration(labelText: 'ملاحظات'),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c),
              child: const Text('إلغاء'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(c, true),
              child: const Text('حفظ'),
            ),
          ],
        ),
      ),
    );
    if (ok == true) {
      try {
        await widget.r.accounting.addDieselMovement(
          beneficiaryId: bid,
          kind: kind,
          liters: double.tryParse(liters.text) ?? 0,
          unitPrice: int.tryParse(price.text) ?? 0,
          date: AppClock.now(),
          cashboxId: cb,
          userId: widget.userId,
          notes: notes.text,
        );
        await load();
      } catch (e) {
        msg(friendlyError(e));
      }
    }
  }

  void msg(String x) {
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(x)));
    }
  }

  Future<void> cancelMove(Map<String, Object?> x) async {
    final reason = await askReason(
      context,
      'إلغاء حركة الديزل',
      message:
          'ستُعكس قيودها ويُردّ أثرها على المخزون والصندوق. ${x['party_receipt'] == 1 ? ((x['liters'] as num) < 0 ? 'عكس تسليم ديزل' : (x['cancelled'] == 1 ? 'تسليم ديزل ملغى' : 'تسليم ديزل للمنظومة')) : statusName(x['kind'])} — ${x['liters']} لتر',
    );
    if (reason == null || !mounted) return;
    if (!await runGuarded(
      context,
      () => widget.r.accounting.cancelDieselMovement(
        x['id'] as int,
        widget.userId,
        reason,
      ),
    )) {
      return;
    }
    await load();
  }

  Future<void> editMoveNotes(Map<String, Object?> x) async {
    final c = TextEditingController(text: '${x['notes'] ?? ''}');
    final ok = await showDialog<bool>(
      context: context,
      builder: (d) => FormDialog(
        title: 'تعديل ملاحظات الحركة',
        children: [
          TextField(
            controller: c,
            decoration: const InputDecoration(labelText: 'ملاحظات'),
          ),
          const Text(
            'الكمية والسعر والنوع تُصحَّح بإلغاء الحركة وإعادة إدخالها.',
          ),
        ],
        onSave: () => Navigator.pop(d, true),
      ),
    );
    if (ok == true) {
      if (!mounted) return;
      if (!await runGuarded(
        context,
        () => widget.r.accounting.updateDieselNotes(
          x['id'] as int,
          c.text,
          widget.userId,
        ),
      )) {
        return;
      }
      await load();
    }
  }

  bool enabled = true;

  @override
  Widget build(c) => enabled
      ? PageFrame(
          title: 'الديزل',
          subtitle: 'المخزون والحركات والتنبيه والسلف والتسليم',
          actions: [
            FilledButton.icon(onPressed: () async { await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => DieselDeliveryPage(widget.r, userId: widget.userId))); await load(); }, icon: const Icon(Icons.add), label: const Text('إضافة تسليم ديزل')),
            if (warning?['warning'] == true)
              OutlinedButton.icon(
                onPressed: () async {
                  final m =
                      double.tryParse(
                        (await widget.r.settings())['diesel_snooze_minutes'] ??
                            '10',
                      ) ??
                      10;
                  if (!mounted) return;
                  if (!await runGuarded(
                    context,
                    () => widget.r.setSetting(
                      'diesel_warning_snoozed_until',
                      AppClock.now()
                          .add(Duration(minutes: m.round()))
                          .toIso8601String(),
                    ),
                  )) {
                    return;
                  }
                  await load();
                },
                icon: const Icon(Icons.snooze),
                label: const Text('تأجيل التنبيه 10 دقائق'),
              ),
            FilledButton.icon(
              onPressed: add,
              icon: const Icon(Icons.local_gas_station),
              label: const Text('حركة ديزل'),
            ),
          ],
          child: Column(
            children: [
              Card(
                child: ListTile(
                  leading: Icon(Icons.oil_barrel, color: _cyan),
                  title: const Text('المخزون الحالي'),
                  subtitle: Text('${stock.toStringAsFixed(2)} لتر'),
                  trailing: warning?['warning'] == true
                      ? Icon(Icons.warning_amber, color: SaqiaTheme.reportWarning)
                      : Icon(Icons.check_circle, color: _green),
                ),
              ),
              const SizedBox(height: 10),
              DebouncedSearchField(
                onChanged: (v) {
                  setState(() => q = v);
                  _searchDebounce?.cancel();
                  _searchDebounce = Timer(const Duration(milliseconds: 300), load);
                },
                decoration: const InputDecoration(
                  prefixIcon: Icon(Icons.search),
                  labelText: 'بحث في حركات الديزل',
                ),
              ),
              const SizedBox(height: 8),
              Expanded(
                child: ListView.builder(
                  itemCount: rows.length,
                  itemBuilder: (context, index) {
                    final x = rows[index];
                    return Card(
                      child: ListTile(
                        title: Text(
                          '${x['beneficiary_name'] ?? 'المخزون'} • ${x['party_receipt'] == 1 ? ((x['liters'] as num) < 0 ? 'عكس تسليم ديزل' : (x['cancelled'] == 1 ? 'تسليم ديزل ملغى' : 'تسليم ديزل للمنظومة')) : statusName(x['kind'])}',
                        ),
                        subtitle: Text(
                          '${x['liters']} لتر • ${x['date']}${(x['notes'] ?? '').toString().isEmpty ? '' : ' • ${x['notes']}'}',
                        ),
                        trailing: Wrap(
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Text(money(x['amount'])),
                            if (x['irrigation_id'] == null) ...[
                              IconButton(
                                tooltip: 'تعديل الملاحظات',
                                onPressed: () => editMoveNotes(x),
                                icon: const Icon(Icons.edit_note_rounded),
                              ),
                              IconButton(
                                tooltip: 'إلغاء الحركة',
                                onPressed: () => cancelMove(x),
                                icon: Icon(Icons.cancel_outlined, color: SaqiaTheme.reportError),
                              ),
                            ],
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),
            ],
          ),
        )
      : const Center(child: Text('عناصر الديزل غير متاحة في المنظومة الشمسية.'));
}

class PartyPaymentActions extends StatelessWidget {
  final StationRepository repository;
  final int userId;
  final String partyType;
  final int partyId;
  final Future<void> Function() onChanged;
  const PartyPaymentActions({
    required this.repository,
    required this.userId,
    required this.partyType,
    required this.partyId,
    required this.onChanged,
    super.key,
  });

  Future<void> _open(BuildContext context, {required bool debt}) async {
    await Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => PaymentsPage(
        repository,
        userId: userId,
        compactOnly: true,
        initialTarget: partyType,
        initialPartyId: partyId,
        openDebt: debt,
      ),
    ));
    if (context.mounted) await onChanged();
  }

  @override
  Widget build(BuildContext context) => Wrap(
    spacing: 8,
    runSpacing: 8,
    children: [
      OutlinedButton.icon(
        onPressed: () => _open(context, debt: true),
        icon: const Icon(Icons.note_add_outlined),
        label: const Text('إضافة دين سابق'),
      ),
      FilledButton.icon(
        onPressed: () => _open(context, debt: false),
        icon: const Icon(Icons.add_card),
        label: Text(partyType == 'beneficiary' ? 'قبض نقود' : 'صرف نقود'),
      ),
    ],
  );
}

class PaymentsPage extends StatefulWidget {
  final StationRepository r;
  final int userId;
  final bool compactOnly;
  final String initialTarget;
  final int? initialPartyId;
  final bool openDebt;
  final bool partyOnly;
  const PaymentsPage(
    this.r, {
    required this.userId,
    this.compactOnly = false,
    this.initialTarget = 'beneficiary',
    this.initialPartyId,
    this.openDebt = false,
    this.partyOnly = false,
    super.key,
  });
  @override
  State<PaymentsPage> createState() => _PaymentsState();
}

class _PaymentsState extends State<PaymentsPage> {
  List<Map<String, Object?>> rows = [],
      bs = [],
      ws = [],
      ps = [],
      methods = [],
      cash = [];
  String target = 'beneficiary', q = '';
  Timer? _searchDebounce;
  Future<void> load() async {
    final a = await widget.r.payments(),
        b = await widget.r.beneficiaries(),
        w = await widget.r.workers(),
        p = await widget.r.partners(),
        m = await widget.r.paymentMethods(),
        c = await widget.r.cashboxes();
    if (mounted) {
      setState(() {
        rows = a;
        bs = b;
        ws = w;
        ps = p;
        methods = m;
        cash = c;
      });
    }
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    target = widget.initialTarget;
    if (widget.compactOnly) {
      // حمّل خيارات المستفيدين والعمال والشركاء والصناديق قبل فتح نموذج الدفع.
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        if (!mounted) return;
        try {
          await load();
          if (!mounted) return;
          final parties = target == 'beneficiary' ? bs : target == 'worker' ? ws : ps;
          if (widget.initialPartyId != null &&
              !parties.any((p) => p['id'] == widget.initialPartyId)) {
            msg('الطرف المحدد غير متاح؛ لم تُسجّل أي حركة.');
          } else if (widget.openDebt) {
            await addPreviousDebt();
          } else {
            await add();
          }
        } catch (error) {
          msg(friendlyError(error));
        }
        if (mounted) Navigator.of(context).maybePop();
      });
    } else {
      load();
    }
  }

  Future<void> add([Map<String, Object?>? existing]) async {
    if (existing != null) {
      target = existing['beneficiary_id'] != null
          ? 'beneficiary'
          : existing['worker_id'] != null
          ? 'worker'
          : 'partner';
    }
    final list = target == 'beneficiary'
        ? bs
        : target == 'worker'
        ? ws
        : ps;
    final initialPartyId = existing == null
        ? widget.initialPartyId
        : (existing['beneficiary_id'] ?? existing['worker_id'] ?? existing['partner_id']) as int?;
    if (existing != null && initialPartyId != null &&
        !list.any((x) => x['id'] == initialPartyId)) {
      msg('لا يمكن تعديل السند لأن الطرف الأصلي غير متاح ضمن قائمة الأطراف النشطة. فعّل الطرف أولًا ثم أعد المحاولة.');
      return;
    }
    int? party = initialPartyId != null && list.any((x) => x['id'] == initialPartyId)
        ? initialPartyId
        : list.isEmpty ? null : list.first['id'] as int;
    int? method = existing?['payment_method_id'] as int? ??
        (methods.isEmpty ? null : methods.first['id'] as int);
    int? cb = cashboxForMethod(methods, cash, method, existing?['cashbox_id'] as int?);
    final amount = TextEditingController(text: existing?['amount']?.toString() ?? ''),
        note = TextEditingController(text: existing?['notes']?.toString() ?? ''),
        reference = TextEditingController(text: existing?['reference_number']?.toString() ?? '');
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => StatefulBuilder(
        builder: (c, s) => AlertDialog(
          scrollable: true,
          title: Text(existing == null ? 'تسجيل دفعة' : 'تعديل سند قبض/صرف'),
          content: SizedBox(
            width: 480,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                DropdownButtonFormField<String>(
                  initialValue: target,
                  items: const [
                    DropdownMenuItem(
                      value: 'beneficiary',
                      child: Text('مستفيد'),
                    ),
                    DropdownMenuItem(value: 'worker', child: Text('عامل')),
                    DropdownMenuItem(value: 'partner', child: Text('شريك')),
                  ],
                  onChanged: (v) {
                    if (v != null) {
                      s(() {
                        target = v;
                        final l = target == 'beneficiary'
                            ? bs
                            : target == 'worker'
                            ? ws
                            : ps;
                        party = l.isEmpty ? null : l.first['id'] as int;
                      });
                    }
                  },
                  decoration: const InputDecoration(labelText: 'الطرف'),
                ),
                DropdownButtonFormField<int>(
                  key: ValueKey(target),
                  initialValue: party,
                  items: [
                    for (final x
                        in (target == 'beneficiary'
                            ? bs
                            : target == 'worker'
                            ? ws
                            : ps))
                      DropdownMenuItem(
                        value: x['id'] as int,
                        child: Text('${x['name']}'),
                      ),
                  ],
                  onChanged: (v) => s(() => party = v),
                  decoration: InputDecoration(
                    labelText: targetName(target),
                  ),
                ),
                TextField(
                  controller: amount,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(labelText: 'المبلغ'),
                ),
                ...methodCashboxFields(
                  methods: methods,
                  cash: cash,
                  method: method,
                  cb: cb,
                  onChanged: (m, b) => s(() {
                    method = m;
                    cb = b;
                  }),
                ),
                TextField(
                  controller: reference,
                  decoration: const InputDecoration(labelText: 'رقم مرجعي'),
                ),
                TextField(
                  controller: note,
                  decoration: const InputDecoration(labelText: 'ملاحظات'),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c),
              child: const Text('إلغاء'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(
                c,
                party != null &&
                    method != null &&
                    cb != null &&
                    int.tryParse(amount.text) != null,
              ),
              child: const Text('حفظ'),
            ),
          ],
        ),
      ),
    );
    if (ok == true) {
      if (!mounted) return;
      try {
        final descriptionOnly = existing != null &&
            (existing['amount'] as num?)?.toInt() == int.tryParse(amount.text) &&
            existing['${target}_id'] == party &&
            existing['payment_method_id'] == method && existing['cashbox_id'] == cb;
        String? editReason;
        if (existing != null && !descriptionOnly) {
          // Recheck immediately before using State.context after the dialog await.
          if (!mounted) return;
          editReason = await askReason(
            context,
            'تعديل سند قبض/صرف',
            message: 'سيُعكس أثر السند السابق ويُنشأ السند المعدّل داخل معاملة واحدة. أدخل سبب التعديل.',
          );
          if (editReason == null || !mounted) return;
        }
        final a = int.parse(amount.text);
        final transactionAt = AppClock.now();
        final previousBalance = await _messageBalanceForParty(
          widget.r,
          target,
          party!,
        );
        final recipientRows = target == 'beneficiary'
            ? bs
            : target == 'worker'
            ? ws
            : ps;
        Map<String, Object?>? recipient;
        for (final row in recipientRows) {
          if (row['id'] == party) {
            recipient = row;
            break;
          }
        }
        int paymentId;
        if (existing != null && descriptionOnly) {
          paymentId = existing['id'] as int;
          await widget.r.accounting.updatePaymentDetails(id: paymentId,
            userId: widget.userId, referenceNumber: reference.text, notes: note.text);
        } else if (existing != null) {
          paymentId = await widget.r.accounting.replacePayment(
            id: existing['id'] as int,
            userId: widget.userId,
            reason: editReason!,
            beneficiaryId: target == 'beneficiary' ? party : null,
            workerId: target == 'worker' ? party : null,
            partnerId: target == 'partner' ? party : null,
            amount: a,
            paymentMethodId: method!,
            cashboxId: cb!,
            referenceNumber: reference.text,
            notes: note.text,
          );
        } else if (target == 'beneficiary') {
          paymentId = await widget.r.accounting.receivePayment(
            beneficiaryId: party!,
            amount: a,
            paymentMethodId: method!,
            cashboxId: cb!,
            userId: widget.userId,
            referenceNumber: reference.text,
            notes: note.text,
          );
        } else if (target == 'worker') {
          paymentId = await widget.r.accounting.payWorker(
            workerId: party!,
            amount: a,
            paymentMethodId: method!,
            cashboxId: cb!,
            userId: widget.userId,
            referenceNumber: reference.text,
            notes: note.text,
          );
        } else {
          paymentId = await widget.r.accounting.payPartner(
            partnerId: party!,
            amount: a,
            paymentMethodId: method!,
            cashboxId: cb!,
            userId: widget.userId,
            referenceNumber: reference.text,
            notes: note.text,
          );
        }
        await load();
        if (!mounted) return;
        if (existing == null) {
          if (target == 'beneficiary') {
            unawaited(ErpAlertAudioService.announceReceipt(a, enabled: AppPrefs.current.sound && AppPrefs.current.moneyVoice));
          } else {
            unawaited(ErpAlertAudioService.announceDisbursement(a, enabled: AppPrefs.current.sound && AppPrefs.current.moneyVoice));
          }
        }
        if (existing != null) {
          msg('تم تعديل السند بنجاح. رقم السند الجديد: $paymentId');
          return;
        }
        final recipientName =
            recipient?['name']?.toString() ?? targetName(target);
        final currentBalance = await _messageBalanceForParty(
          widget.r,
          target,
          party!,
        );
        final methodRows = await widget.r.db.rawQuery(
          'SELECT name FROM payment_methods WHERE id=? LIMIT 1',
          [method],
        );
        final paymentMethodName = methodRows.isEmpty
            ? '—'
            : '${methodRows.first['name'] ?? '—'}';
        final templateKey = target == 'beneficiary'
            ? MessageTemplateService.receiptKey
            : MessageTemplateService.paymentKey;
        final message = await _renderSavedMessageTemplate(
          widget.r,
          templateKey,
          {
            'اسم العميل': recipientName,
            'التاريخ': MessageTime.dateTime(transactionAt),
            'رقم السند': reference.text.trim().isNotEmpty
                ? reference.text.trim()
                : '$paymentId',
            'المبلغ': money(a),
            'طريقة الدفع': paymentMethodName,
            'البيان': note.text.trim().isEmpty ? '—' : note.text.trim(),
            'الرصيد السابق': _messageBalanceLabel(
              target == 'beneficiary' ? previousBalance : -previousBalance,
              partyType: target,
            ),
            'الرصيد الحالي': _messageBalanceLabel(
              target == 'beneficiary' ? currentBalance : -currentBalance,
              partyType: target,
            ),
          },
          partyType: target,
        );
        if (!mounted) return;
        await ManualMessageService.offerChoices(
          context,
          title: 'تمت العملية',
          recipientName: recipientName,
          phone: recipient?['phone']?.toString() ?? '',
          message: message,
        );
      } catch (e) {
        msg(friendlyError(e));
      }
    }
  }

  void msg(String x) {
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(x)));
    }
  }

  Future<void> addPreviousDebt() async {
    final parties = target == 'beneficiary'
        ? bs
        : target == 'worker'
            ? ws
            : ps;
    if (parties.isEmpty) {
      msg('لا يوجد ${targetName(target)} متاحون لإضافة مديونية سابقة');
      return;
    }
    // A list-card action is an explicit selection; the general form stays unselected.
    int? partyId = widget.initialPartyId;
    final amount = TextEditingController();
    final notes = TextEditingController();
    var debtDate = AppClock.now();
    var partyDebtDirection = 'party_owes';
    final partyLabel = target == 'beneficiary'
        ? 'المستفيد'
        : target == 'worker'
            ? 'العامل'
            : 'الشريك';
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => StatefulBuilder(
        builder: (d, setDialogState) => FormDialog(
          title: 'إضافة مديونية سابقة',
          children: [
            DropdownButtonFormField<int>(
              initialValue: partyId,
              items: [
                for (final p in parties)
                  DropdownMenuItem(
                    value: p['id'] as int,
                    child: Text('${p['name']}'),
                  ),
              ],
              onChanged: (v) => setDialogState(() => partyId = v),
              decoration: InputDecoration(labelText: 'اختر $partyLabel *'),
            ),
            DropdownButtonFormField<String>(
                initialValue: partyDebtDirection,
                decoration: const InputDecoration(
                  labelText: 'اتجاه الرصيد *',
                ),
                items: [
                  DropdownMenuItem(
                    value: 'party_owes',
                    child: Text('عليه للمحطة — $partyLabel مدين'),
                  ),
                  DropdownMenuItem(
                    value: 'station_owes',
                    child: Text('له على المحطة — المحطة مدينة'),
                  ),
                ],
                onChanged: (value) {
                  if (value != null) {
                    setDialogState(() => partyDebtDirection = value);
                  }
                },
              ),
            OutlinedButton.icon(
                onPressed: () async {
                  final picked = await showDatePicker(
                    context: d,
                    firstDate: DateTime(2000),
                    lastDate: AppClock.now(),
                    initialDate: debtDate,
                    locale: const Locale('ar'),
                    helpText: 'اختيار تاريخ الدين السابق',
                  );
                  if (picked != null) {
                    setDialogState(() {
                      debtDate = DateTime(picked.year, picked.month, picked.day);
                    });
                  }
                },
                icon: const Icon(Icons.calendar_month_outlined),
                label: Text(
                  'تاريخ المديونية: ${debtDate.year}-${debtDate.month.toString().padLeft(2, '0')}-${debtDate.day.toString().padLeft(2, '0')}',
                ),
              ),
            TextField(
              controller: amount,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(
                labelText: 'مبلغ المديونية *',
                hintText: 'أدخل المبلغ بالريال',
              ),
            ),
            TextField(
              controller: notes,
              minLines: 2,
              maxLines: 3,
              decoration: const InputDecoration(
                labelText: 'البيان / سبب المديونية *',
                hintText: 'مثال: دين سابق على الطرف لصالح المحطة',
              ),
            ),
            Text(
              partyDebtDirection == 'party_owes'
                  ? 'سيُضاف المبلغ إلى ما على $partyLabel للمحطة.'
                  : 'سيُضاف المبلغ إلى مستحقات $partyLabel على المحطة.',
            ),
            const Text('لا تُسجّل العملية قبضًا أو صرفًا، ولا تؤثر على الصندوق.'),
          ],
          onSave: () => Navigator.pop(
            d,
            partyId != null &&
                (int.tryParse(amount.text) ?? 0) > 0 &&
                notes.text.trim().isNotEmpty,
          ),
        ),
      ),
    );
    if (ok != true || !mounted) return;
    if (!await runGuarded(
      context,
      () => widget.r.accounting.addPreviousPartyDebt(
        partyType: target,
        partyId: partyId!,
        amount: int.parse(amount.text),
        date: debtDate,
        partyOwesStation: partyDebtDirection == 'party_owes',
        notes: notes.text.trim(),
        userId: widget.userId,
      ),
    )) {
      return;
    }
    msg('تمت إضافة المديونية السابقة إلى حساب $partyLabel دون حركة نقدية');
    await load();
  }

  Future<void> cancelPay(Map<String, Object?> x) async {
    final reason = await askReason(
      context,
      'إلغاء الدفعة',
      message:
          'سيُعكس القيد المحاسبي ويُعدَّل رصيد الصندوق. ${x['party_name']} — ${money(x['amount'])}',
    );
    if (reason == null || !mounted) return;
    if (!await runGuarded(
      context,
      () => widget.r.accounting.cancelPayment(
        x['id'] as int,
        widget.userId,
        reason,
      ),
    )) {
      return;
    }
    msg('تم إلغاء الدفعة وعكس أثرها');
    await load();
  }

  @override
  Widget build(c) => widget.compactOnly
      ? Scaffold(
          backgroundColor: Theme.of(c).scaffoldBackgroundColor,
          body: const SizedBox.shrink(),
        )
      : PageFrame(
    title: widget.partyOnly ? 'سندات ${targetName(target)}' : 'المدفوعات',
    subtitle: widget.partyOnly ? 'قبض وصرف هذا الطرف فقط' : 'قبض المستفيدين ودفع مستحقات العمال والشركاء',
    actions: [
      OutlinedButton.icon(
        onPressed: addPreviousDebt,
        icon: const Icon(Icons.note_add_outlined),
        label: const Text('إضافة دين سابق'),
      ),
      FilledButton.icon(
        onPressed: add,
        icon: const Icon(Icons.add_card),
        label: const Text('تسجيل دفعة'),
      ),
    ],
    child: Column(
      children: [
        Wrap(
          spacing: 8,
          children: [
            for (final x in const [
              ('beneficiary', 'المستفيدون'),
              ('worker', 'العمال'),
              ('partner', 'الشركاء'),
            ])
              ChoiceChip(
                selected: target == x.$1,
                label: Text(x.$2),
                onSelected: widget.partyOnly ? null : (_) => setState(() => target = x.$1),
              ),
          ],
        ),
        const SizedBox(height: 10),
        DebouncedSearchField(
          onChanged: (v) {
            _searchDebounce?.cancel();
            _searchDebounce = Timer(const Duration(milliseconds: 300), () {
              if (mounted) setState(() => q = v);
            });
          },
          decoration: const InputDecoration(
            prefixIcon: Icon(Icons.search),
            labelText: 'بحث بالطرف أو المرجع أو المبلغ أو التاريخ أو الملاحظات',
            hintText: 'اكتب الاسم أو رقم المرجع أو المبلغ أو جزءاً من التاريخ',
          ),
        ),
        Expanded(
          child: ListView(
            children: [
              for (final x in rows.where((x) {
                final partyId = x[switch (target) {
                  'worker' => 'worker_id',
                  'partner' => 'partner_id',
                  _ => 'beneficiary_id',
                }];
                final searchText = [
                  x['party_name'],
                  x['method_name'],
                  x['cashbox_name'],
                  x['reference_number'],
                  x['amount'],
                  money(x['amount']),
                  x['date'],
                  x['notes'],
                  statusName(x['status']),
                ].map((value) => value?.toString() ?? '').join(' ').toLowerCase();
                return partyId != null &&
                    (!widget.partyOnly || partyId == widget.initialPartyId) &&
                    searchText.contains(q.trim().toLowerCase());
              }))
                Card(
                  child: ListTile(
                    title: Text('${x['party_name']}'),
                    subtitle: Text(
                      '${x['date']} • ${x['method_name']} • ${x['cashbox_name']} • ${statusName(x['status'])}',
                    ),
                    trailing: Wrap(
                      children: [
                        Text(
                          money(x['amount']),
                          style: TextStyle(
                            fontWeight: FontWeight.bold,
                            decoration: x['status'] == 'cancelled'
                                ? TextDecoration.lineThrough
                                : null,
                          ),
                        ),
                        if (x['status'] == 'posted' &&
                            !'${x['reference_number'] ?? ''}'.startsWith('IRR-'))
                          IconButton(
                            tooltip: 'تعديل سند القبض/الصرف',
                            onPressed: () => add(x),
                            icon: const Icon(Icons.edit_outlined),
                          ),
                        if (x['status'] == 'posted')
                          IconButton(
                            tooltip: 'إلغاء الدفعة',
                            onPressed: () => cancelPay(x),
                            icon: Icon(
                              Icons.cancel_outlined,
                              color: SaqiaTheme.reportError,
                            ),
                          ),
                        ReportPdfLongPress(
  enabled: true,
  onLongPress: () => ReportPdfPreviewService.shareOnLongPress(() =>
  ReportService(widget.r).printPaymentReceipt(x['id'] as int)),
  child: IconButton(
                          onPressed: () async {
                            try {
                              await ReportService(
                                widget.r,
                              ).printPaymentReceipt(x['id'] as int);
                            } catch (e) {
                              msg(friendlyError(e));
                            }
                          },
                          icon: const Icon(Icons.receipt_long),
                        ),
),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
      ],
    ),
  );
}

class CashboxesPage extends StatefulWidget {
  final StationRepository r;
  final int userId;
  const CashboxesPage(this.r, {required this.userId, super.key});
  @override
  State<CashboxesPage> createState() => _CashboxesState();
}

class _CashboxesState extends State<CashboxesPage> {
  List<Map<String, Object?>> boxes = [], methods = [], transfers = [];

  Future<void> load() async {
    final a = await widget.r.cashboxes();
    final b = await widget.r.paymentMethods();
    final t = await widget.r.transfers();
    if (mounted) {
      setState(() {
        boxes = a;
        methods = b;
        transfers = t;
      });
    }
  }

  @override
  void initState() {
    super.initState();
    load();
  }

  Future<void> addBox() async {
    final n = TextEditingController();
    final o = TextEditingController(text: '0');
    String ledger = 'cash';
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => StatefulBuilder(
        builder: (c, st) => FormDialog(
          title: 'إضافة صندوق',
          children: [
            TextField(
              controller: n,
              decoration: const InputDecoration(labelText: 'اسم الصندوق *'),
            ),
            DropdownButtonFormField<String>(
              initialValue: ledger,
              items: const [
                DropdownMenuItem(
                  value: 'cash',
                  child: Text('نقدي (حساب الصندوق 1000)'),
                ),
                DropdownMenuItem(value: 'bank', child: Text('بنك (حساب 1100)')),
                DropdownMenuItem(
                  value: 'wallet',
                  child: Text('محفظة إلكترونية (حساب 1120)'),
                ),
              ],
              onChanged: (v) => st(() => ledger = v!),
              decoration: const InputDecoration(labelText: 'نوع الصندوق'),
            ),
            TextField(
              controller: o,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(
                labelText: 'الرصيد الافتتاحي',
                helperText:
                    'يُقيَّد تلقائيًا في الأستاذ مقابل الأرصدة الافتتاحية',
              ),
            ),
          ],
          onSave: () => Navigator.pop(c, n.text.trim().isNotEmpty),
        ),
      ),
    );
    if (ok == true) {
      if (!mounted) return;
      if (!await runGuarded(
        context,
        () => widget.r.createCashbox(
          name: n.text.trim(),
          openingBalance: int.tryParse(o.text) ?? 0,
          currency: 'YER',
          ledgerAccountCode: switch (ledger) {
            'bank' => '1100',
            'wallet' => '1120',
            _ => '1000',
          },
          userId: widget.userId,
        ),
      )) {
        return;
      }
      await load();
    }
  }

  Future<void> editBox(Map<String, Object?> x) async {
    final n = TextEditingController(text: '${x['name']}');
    final ok = await showDialog<bool>(
      context: context,
      builder: (d) => FormDialog(
        title: 'تعديل الصندوق',
        children: [
          TextField(
            controller: n,
            decoration: const InputDecoration(labelText: 'اسم الصندوق *'),
          ),
          const Text(
            'الرصيد الافتتاحي وحساب الصندوق لا يُعدَّلان بعد الإنشاء؛ يُصحَّح الرصيد بتحويل.',
          ),
        ],
        onSave: () => Navigator.pop(d, n.text.trim().isNotEmpty),
      ),
    );
    if (ok == true) {
      if (!mounted) return;
      if (!await runGuarded(
        context,
        () => widget.r.updateCashbox(
          x['id'] as int,
          name: n.text,
          userId: widget.userId,
        ),
      )) {
        return;
      }
      await load();
    }
  }

  Future<void> deleteBox(Map<String, Object?> x) async {
    final reason = await askReason(
      context,
      'حذف الصندوق «${x['name']}»',
      message: 'يُرفض الحذف إن كان رصيده غير صفر أو مرتبطًا بطرق دفع مفعّلة.',
    );
    if (reason == null || !mounted) return;
    if (!await runGuarded(
      context,
      () => widget.r.deleteCashbox(x['id'] as int, widget.userId, reason),
    )) {
      return;
    }
    await load();
  }

  Future<void> editMethod(Map<String, Object?> x) async {
    final n = TextEditingController(text: '${x['name']}'),
        a = TextEditingController(text: '${x['account_number'] ?? ''}'),
        b = TextEditingController(text: '${x['bank_name'] ?? ''}');
    String type = '${x['type']}';
    int? cb = (x['cashbox_id'] as num?)?.toInt();
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => StatefulBuilder(
        builder: (c, st) => FormDialog(
          title: 'تعديل طريقة الدفع',
          children: [
            TextField(
              controller: n,
              decoration: const InputDecoration(labelText: 'اسم طريقة الدفع *'),
            ),
            DropdownButtonFormField<String>(
              initialValue: type,
              items: [
                for (final t in [
                  'cash',
                  'check',
                  'bank_transfer',
                  'wallet',
                  'other',
                ])
                  DropdownMenuItem(value: t, child: Text(paymentTypeName(t))),
              ],
              onChanged: (v) => st(() => type = v!),
              decoration: const InputDecoration(labelText: 'نوع الطريقة'),
            ),
            TextField(
              controller: a,
              decoration: const InputDecoration(labelText: 'رقم الحساب'),
            ),
            TextField(
              controller: b,
              decoration: const InputDecoration(labelText: 'اسم البنك'),
            ),
            DropdownButtonFormField<int>(
              initialValue: boxes.any((e) => e['id'] == cb) ? cb : null,
              items: [
                for (final e in boxes)
                  DropdownMenuItem(
                    value: e['id'] as int,
                    child: Text('${e['name']}'),
                  ),
              ],
              onChanged: (v) => st(() => cb = v),
              decoration: const InputDecoration(labelText: 'الصندوق المرتبط'),
            ),
          ],
          onSave: () => Navigator.pop(c, n.text.trim().isNotEmpty),
        ),
      ),
    );
    if (ok == true) {
      if (!mounted) return;
      if (!await runGuarded(
        context,
        () => widget.r.updatePaymentMethod(
          x['id'] as int,
          name: n.text,
          type: type,
          cashboxId: cb,
          accountNumber: a.text,
          bankName: b.text,
          userId: widget.userId,
        ),
      )) {
        return;
      }
      await load();
    }
  }

  Future<void> deleteMethod(Map<String, Object?> x) async {
    final reason = await askReason(
      context,
      'حذف طريقة الدفع «${x['name']}»',
      message:
          'تبقى الدفعات السابقة مرتبطة بها، ولا تظهر في الاختيارات الجديدة.',
    );
    if (reason == null || !mounted) return;
    if (!await runGuarded(
      context,
      () => widget.r.deletePaymentMethod(x['id'] as int, widget.userId, reason),
    )) {
      return;
    }
    await load();
  }

  Future<void> addMethod() async {
    final n = TextEditingController(),
        a = TextEditingController(),
        b = TextEditingController();
    String type = 'cash';
    int? cb = boxes.isEmpty ? null : boxes.first['id'] as int;
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => StatefulBuilder(
        builder: (c, s) => FormDialog(
          title: 'إضافة طريقة دفع',
          children: [
            TextField(
              controller: n,
              decoration: const InputDecoration(labelText: 'اسم طريقة الدفع *'),
            ),
            DropdownButtonFormField<String>(
              initialValue: type,
              items: const [
                DropdownMenuItem(value: 'cash', child: Text('نقدي')),
                DropdownMenuItem(value: 'check', child: Text('شيك')),
                DropdownMenuItem(
                  value: 'bank_transfer',
                  child: Text('تحويل بنكي'),
                ),
                DropdownMenuItem(value: 'wallet', child: Text('محفظة')),
                DropdownMenuItem(value: 'other', child: Text('أخرى')),
              ],
              onChanged: (v) => s(() => type = v!),
              decoration: const InputDecoration(labelText: 'نوع الطريقة'),
            ),
            TextField(
              controller: a,
              decoration: const InputDecoration(labelText: 'رقم الحساب'),
            ),
            TextField(
              controller: b,
              decoration: const InputDecoration(labelText: 'اسم البنك'),
            ),
            DropdownButtonFormField<int>(
              initialValue: cb,
              items: [
                for (final x in boxes)
                  DropdownMenuItem(
                    value: x['id'] as int,
                    child: Text('${x['name']}'),
                  ),
              ],
              onChanged: (v) => s(() => cb = v),
              decoration: const InputDecoration(labelText: 'الصندوق المرتبط'),
            ),
          ],
          onSave: () => Navigator.pop(c, n.text.trim().isNotEmpty),
        ),
      ),
    );
    if (ok == true) {
      if (!mounted) return;
      if (!await runGuarded(
        context,
        () => widget.r.createPaymentMethod(
          name: n.text.trim(),
          type: type,
          cashboxId: cb,
          accountNumber: a.text,
          bankName: b.text,
          userId: widget.userId,
        ),
      )) {
        return;
      }
      await load();
    }
  }

  Future<void> transfer() async {
    if (boxes.length < 2) {
      msg('يجب إنشاء صندوقين على الأقل');
      return;
    }
    int f = boxes.first['id'] as int;
    int t = boxes[1]['id'] as int;
    final a = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => StatefulBuilder(
        builder: (c, s) => AlertDialog(
          title: const Text('تحويل بين الصناديق'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              DropdownButtonFormField<int>(
                initialValue: f,
                items: [
                  for (final x in boxes)
                    DropdownMenuItem(
                      value: x['id'] as int,
                      child: Text('${x['name']}'),
                    ),
                ],
                onChanged: (v) => s(() => f = v!),
                decoration: const InputDecoration(labelText: 'من صندوق'),
              ),
              DropdownButtonFormField<int>(
                initialValue: t,
                items: [
                  for (final x in boxes)
                    DropdownMenuItem(
                      value: x['id'] as int,
                      child: Text('${x['name']}'),
                    ),
                ],
                onChanged: (v) => s(() => t = v!),
                decoration: const InputDecoration(labelText: 'إلى صندوق'),
              ),
              TextField(
                controller: a,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(labelText: 'المبلغ'),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c),
              child: const Text('إلغاء'),
            ),
            FilledButton(
              onPressed: () =>
                  Navigator.pop(c, f != t && int.tryParse(a.text) != null),
              child: const Text('تحويل'),
            ),
          ],
        ),
      ),
    );
    if (ok == true) {
      try {
        await widget.r.accounting.transferCash(
          from: f,
          to: t,
          amount: int.parse(a.text),
          date: AppClock.now(),
          userId: widget.userId,
        );
        await load();
      } catch (e) {
        msg(friendlyError(e));
      }
    }
  }

  Future<void> transferPaymentMethod() async {
    if (methods.length < 2) {
      msg('يجب إنشاء طريقتي دفع على الأقل');
      return;
    }
    int from = methods.first['id'] as int;
    int to = methods.firstWhere((item) => item['id'] != from)['id'] as int;
    final amount = TextEditingController();
    final notes = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => StatefulBuilder(
        builder: (dialogContext, setDialogState) => AlertDialog(
          title: const Text('تحويل بين طرق الدفع'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              DropdownButtonFormField<int>(
                initialValue: from,
                items: [
                  for (final item in methods)
                    DropdownMenuItem(value: item['id'] as int, child: Text('${item['name']}')),
                ],
                onChanged: (value) {
                  if (value == null) return;
                  setDialogState(() {
                    from = value;
                    if (to == from) to = methods.firstWhere((item) => item['id'] != from)['id'] as int;
                  });
                },
                decoration: const InputDecoration(labelText: 'من طريقة الدفع'),
              ),
              const SizedBox(height: 10),
              DropdownButtonFormField<int>(
                initialValue: to,
                items: [
                  for (final item in methods.where((item) => item['id'] != from))
                    DropdownMenuItem(value: item['id'] as int, child: Text('${item['name']}')),
                ],
                onChanged: (value) { if (value != null) setDialogState(() => to = value); },
                decoration: const InputDecoration(labelText: 'إلى طريقة الدفع'),
              ),
              const SizedBox(height: 10),
              TextField(controller: amount, keyboardType: TextInputType.number,
                onChanged: (_) => setDialogState(() {}),
                decoration: const InputDecoration(labelText: 'المبلغ *')),
              const SizedBox(height: 10),
              TextField(controller: notes, decoration: const InputDecoration(labelText: 'البيان (اختياري)')),
            ],
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('إلغاء')),
            FilledButton(
              onPressed: from != to && (int.tryParse(amount.text) ?? 0) > 0
                  ? () => Navigator.pop(dialogContext, true) : null,
              child: const Text('تنفيذ التحويل'),
            ),
          ],
        ),
      ),
    );
    if (ok != true || !mounted) return;
    if (!await runGuarded(context, () => widget.r.accounting.transferBetweenPaymentMethods(
      fromPaymentMethodId: from, toPaymentMethodId: to,
      amount: int.parse(amount.text), date: AppClock.now(), userId: widget.userId,
      notes: notes.text.trim().isEmpty ? null : notes.text.trim(),
    ))) return;
    await load();
    msg('تم التحويل بين طريقتي الدفع دون تسجيل قبض أو صرف جديد');
  }

  void msg(String x) {
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(x)));
    }
  }

  @override
  Widget build(BuildContext c) {
    return PageFrame(
      title: 'الصناديق والتحويلات',
      subtitle: 'الأرصدة والتحويلات بين الصناديق وطرق الدفع',
      actions: [
        OutlinedButton.icon(
          onPressed: transfer,
          icon: const Icon(Icons.swap_horiz),
          label: const Text('تحويل صناديق'),
        ),
        OutlinedButton.icon(
          onPressed: transferPaymentMethod,
          icon: const Icon(Icons.swap_horizontal_circle_outlined),
          label: const Text('تحويل طرق الدفع'),
        ),
        OutlinedButton.icon(
          onPressed: addMethod,
          icon: const Icon(Icons.payments),
          label: const Text('طريقة دفع'),
        ),
        FilledButton.icon(
          onPressed: addBox,
          icon: const Icon(Icons.account_balance),
          label: const Text('صندوق جديد'),
        ),
      ],
      child: ListView(
        children: [
          Wrap(
            spacing: 10,
            runSpacing: 10,
            children: [
              for (final x in boxes)
                Metric('${x['name']}', money(x['current_balance']), _blue),
            ],
          ),
          const SizedBox(height: 8),
          for (final x in boxes)
            ListTile(
              onTap: () => Navigator.push(
                c,
                MaterialPageRoute(
                  builder: (_) => RecordDetailsPage(
                    widget.r,
                    kind: 'cashbox',
                    id: x['id'] as int,
                    title: 'تفاصيل الصندوق',
                  ),
                ),
              ),
              title: Text('${x['name']}'),
              subtitle: Text(
                'الرصيد الحالي: ${money(x['current_balance'])} • ${ledgerAccountName(x['ledger_account_code'])}',
              ),
              trailing: Wrap(
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  IconButton(
                    tooltip: 'تعديل',
                    onPressed: () => editBox(x),
                    icon: const Icon(Icons.edit_outlined),
                  ),
                  IconButton(
                    tooltip: 'حذف',
                    onPressed: () => deleteBox(x),
                    icon: Icon(Icons.delete_outline, color: SaqiaTheme.reportError),
                  ),
                  const Icon(Icons.open_in_new),
                ],
              ),
            ),
          const SizedBox(height: 15),
          const Text(
            'طرق الدفع',
            style: TextStyle(fontSize: 19, fontWeight: FontWeight.bold),
          ),
          for (final x in methods)
            ListTile(
              onTap: () => Navigator.push(
                c,
                MaterialPageRoute(
                  builder: (_) => RecordDetailsPage(
                    widget.r,
                    kind: 'payment_method',
                    id: x['id'] as int,
                    title: 'تفاصيل طريقة الدفع',
                  ),
                ),
              ),
              title: Text('${x['name']}'),
              subtitle: Text(
                '${paymentTypeName('${x['type']}')} • ${x['account_number'] ?? ''} • الصندوق: ${x['cashbox_name'] ?? 'غير مرتبط'}',
              ),
              trailing: Wrap(
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  IconButton(
                    tooltip: 'تعديل',
                    onPressed: () => editMethod(x),
                    icon: const Icon(Icons.edit_outlined),
                  ),
                  IconButton(
                    tooltip: 'حذف',
                    onPressed: () => deleteMethod(x),
                    icon: Icon(Icons.delete_outline, color: SaqiaTheme.reportError),
                  ),
                  const Icon(Icons.open_in_new),
                ],
              ),
            ),
          const Divider(),
          const Text(
            'التحويلات',
            style: TextStyle(fontSize: 19, fontWeight: FontWeight.bold),
          ),
          for (final x in transfers)
            ListTile(
              title: Text('${x['from_cashbox']} ← ${x['to_cashbox']}'),
              subtitle: Text('${x['date']}'),
              trailing: Text(money(x['amount'])),
            ),
        ],
      ),
    );
  }
}

class ExpensesPage extends StatefulWidget {
  final StationRepository r;
  final int userId;
  final bool compactOnly;
  const ExpensesPage(
    this.r, {
    required this.userId,
    this.compactOnly = false,
    super.key,
  });
  @override
  State<ExpensesPage> createState() => _ExpensesState();
}

class _ExpensesState extends State<ExpensesPage> {
  List<Map<String, Object?>> rows = [];
  Timer? _searchDebounce;
  int _searchGeneration = 0;
  List<Map<String, Object?>> cash = [], methods = [], partners = [], categories = [];
  bool hybridSystem = false;
  String q = '';
  Future<void> load() async {
    final generation = ++_searchGeneration;
    try {
      await widget.r.accounting.processDailyExpenseAccruals(userId: widget.userId);
    } catch (error) {
      if (mounted) msg('تعذر ترحيل الاستحقاق اليومي: ${friendlyError(error)}');
    }
    if (!mounted || generation != _searchGeneration) return;
    final a = await widget.r.expenses(search: q);
    if (!mounted || generation != _searchGeneration) return;
    final b = await widget.r.cashboxes(),
        m = await widget.r.paymentMethods(),
        p = await widget.r.partners(),
        customCategories = await widget.r.expenseCategories(includeInactive: false);
    if (mounted && generation == _searchGeneration) {
      setState(() {
        rows = a;
        cash = b;
        methods = m;
        partners = p;
        categories = customCategories;
      });
    }
  }

  @override
  void initState() {
    super.initState();
    _loadHybridStationType();
    if (widget.compactOnly) {
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        if (!mounted) return;
        await load();
        if (!mounted) return;
        await add();
        if (mounted) Navigator.of(context).maybePop();
      });
    } else {
      load();
    }
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _searchGeneration++;
    super.dispose();
  }

  String _expenseSystemName(Object? value) => switch (value) { 'solar' => 'شمسي مباشر', 'diesel' => 'ديزل مباشر', _ => 'مشترك' };

  Future<void> _loadHybridStationType() async {
    final settings = await widget.r.settings();
    if (mounted) setState(() => hybridSystem = settings['system_type'] == 'equivalent_hybrid');
  }

  Future<void> _editExpenseCategory({Map<String, Object?>? existing}) async {
    final name = TextEditingController(text: '${existing?['name'] ?? ''}');
    final rate = TextEditingController(text: existing?['hourly_rate']?.toString() ?? '');
    final dailyAmount = TextEditingController(text: existing?['daily_amount']?.toString() ?? '');
    int? selectedMethodId = (existing?['payment_method_id'] as num?)?.toInt() ?? (methods.isEmpty ? null : (methods.first['id'] as num).toInt());
    int? selectedCashboxId = (existing?['cashbox_id'] as num?)?.toInt() ?? cashboxForMethod(methods, cash, selectedMethodId, null);
    String type = '${existing?['input_type'] ?? 'manual'}';
    String rule = '${existing?['daily_rule'] ?? 'always'}';
    final storedStartDate = DateTime.tryParse(
      '${existing?['accrual_start_date'] ?? existing?['created_at'] ?? ''}',
    );
    DateTime accrualStartDate = storedStartDate == null
        ? DateTime.now()
        : DateTime(storedStartDate.year, storedStartDate.month, storedStartDate.day);
    final result = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, refresh) => AlertDialog(
          title: Text(existing == null ? 'إضافة فئة مصروف' : 'تعديل فئة المصروف'),
          content: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, children: [
            TextField(controller: name, decoration: const InputDecoration(labelText: 'اسم الفئة')),
            const SizedBox(height: 8),
            DropdownButtonFormField<String>(
              value: type,
              decoration: const InputDecoration(labelText: 'طريقة الاحتساب'),
              items: const [
                DropdownMenuItem(value: 'manual', child: Text('مبلغ يدوي')),
                DropdownMenuItem(value: 'hourly', child: Text('بالساعة')),
                DropdownMenuItem(value: 'daily', child: Text('استحقاق يومي')),
              ],
              onChanged: (value) => refresh(() => type = value ?? 'manual'),
            ),
            if (type == 'hourly')
              TextField(controller: rate, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'سعر الساعة')),
            if (type == 'daily') ...[
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('تاريخ بداية الاستحقاق'),
                subtitle: Text(DateFormat('yyyy/MM/dd').format(accrualStartDate)),
                trailing: const Icon(Icons.calendar_month_rounded),
                onTap: () async {
                  final picked = await showDatePicker(
                    context: context,
                    initialDate: accrualStartDate,
                    firstDate: DateTime(2000),
                    lastDate: DateTime.now(),
                  );
                  if (picked != null) {
                    refresh(() => accrualStartDate =
                        DateTime(picked.year, picked.month, picked.day));
                  }
                },
              ),
              TextField(controller: dailyAmount, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'المبلغ اليومي')),
              DropdownButtonFormField<int>(
                value: selectedMethodId,
                decoration: const InputDecoration(labelText: 'طريقة الدفع للاستحقاق'),
                items: [for (final method in methods) DropdownMenuItem(value: (method['id'] as num).toInt(), child: Text('${method['name']}'))],
                onChanged: (value) => refresh(() {
                  selectedMethodId = value;
                  selectedCashboxId = cashboxForMethod(methods, cash, value, null);
                }),
              ),
              DropdownButtonFormField<int>(
                value: selectedCashboxId,
                decoration: const InputDecoration(labelText: 'الصندوق الذي يُخصم منه'),
                items: [for (final box in cash) DropdownMenuItem(value: (box['id'] as num).toInt(), child: Text('${box['name']}'))],
                onChanged: (value) => refresh(() => selectedCashboxId = value),
              ),
              DropdownButtonFormField<String>(
                value: rule,
                decoration: const InputDecoration(labelText: 'متى يستحق؟'),
                items: const [
                  DropdownMenuItem(value: 'always', child: Text('كل يوم')),
                  DropdownMenuItem(value: 'if_irrigation', child: Text('فقط عند وجود سقاية')),
                ],
                onChanged: (value) => refresh(() => rule = value ?? 'always'),
              ),
            ],
            const SizedBox(height: 6),
            const Text('سيُحفظ إعداد الفئة لكل محطة، وتبقى بيانات المصروفات السابقة محفوظة كلقطة مستقلة.'),
          ])),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('إلغاء')),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext,
                name.text.trim().isNotEmpty &&
                (type != 'hourly' || (int.tryParse(rate.text) ?? -1) >= 0) &&
                (type != 'daily' || ((int.tryParse(dailyAmount.text) ?? 0) > 0 && selectedMethodId != null && selectedCashboxId != null))),
              child: const Text('حفظ'),
            ),
          ],
        ),
      ),
    );
    if (result == true) {
      try {
        if (existing == null) {
          await widget.r.createExpenseCategory(
            name: name.text, inputType: type,
            hourlyRate: type == 'hourly' ? int.parse(rate.text) : null,
            dailyRule: type == 'daily' ? rule : null,
            dailyAmount: type == 'daily' ? int.parse(dailyAmount.text) : null,
            paymentMethodId: type == 'daily' ? selectedMethodId : null,
            cashboxId: type == 'daily' ? selectedCashboxId : null,
            accrualStartDate: type == 'daily' ? accrualStartDate : null,
          );
        } else {
          await widget.r.updateExpenseCategory(
            (existing['id'] as num).toInt(),
            name: name.text, inputType: type,
            hourlyRate: type == 'hourly' ? int.parse(rate.text) : null,
            dailyRule: type == 'daily' ? rule : null,
            dailyAmount: type == 'daily' ? int.parse(dailyAmount.text) : null,
            paymentMethodId: type == 'daily' ? selectedMethodId : null,
            cashboxId: type == 'daily' ? selectedCashboxId : null,
            accrualStartDate: type == 'daily' ? accrualStartDate : null,
            expenseAccountCode: '${existing['expense_account_code'] ?? '5030'}',
            active: (existing['active'] as num?)?.toInt() == 1,
          );
        }
        await load();
      } catch (error) {
        msg(friendlyError(error));
      }
    }
    name.dispose();
    rate.dispose();
    dailyAmount.dispose();
  }

  Future<void> manageExpenseCategories() async {
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, refresh) => AlertDialog(
          title: const Text('إدارة فئات المصروفات'),
          content: SizedBox(
            width: 420,
            child: categories.isEmpty
              ? const Text('لا توجد فئات مخصصة بعد')
              : ListView(shrinkWrap: true, children: [
                  for (final item in categories)
                    ListTile(
                      title: Text('${item['name']}'),
                      subtitle: Text(switch (item['input_type']) {
                        'hourly' => 'بالساعة • ${item['hourly_rate'] ?? 0} ريال',
                        'daily' => item['daily_rule'] == 'if_irrigation' ? 'يومي عند وجود سقاية' : 'يومي دائم',
                        _ => 'مبلغ يدوي',
                      }),
                      trailing: IconButton(
                        icon: const Icon(Icons.edit_outlined),
                        onPressed: () async {
                          Navigator.pop(dialogContext);
                          await _editExpenseCategory(existing: item);
                          if (mounted) manageExpenseCategories();
                        },
                      ),
                    ),
                ]),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('إغلاق')),
            FilledButton.icon(
              onPressed: () async {
                Navigator.pop(dialogContext);
                await _editExpenseCategory();
                if (mounted) manageExpenseCategories();
              },
              icon: const Icon(Icons.add),
              label: const Text('إضافة فئة'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> add() async {
    final settings = await widget.r.settings();
    if (!mounted) return;
    hybridSystem = settings['system_type'] == 'equivalent_hybrid';
    String cat = 'other';
    String scope = 'general';
    String expenseSystemType = 'shared';
    int? selectedPartnerId;
    Map<String, Object?>? selectedCustomCategory;
    final hours = TextEditingController(text: '0');
    final minutes = TextEditingController(text: '0');
    int hourlyExpenseAmount() {
      final rate = (selectedCustomCategory?['hourly_rate'] as num?)?.toInt() ?? 0;
      final totalMinutes = (int.tryParse(hours.text) ?? 0) * 60 + (int.tryParse(minutes.text) ?? 0);
      return (rate * totalMinutes / 60).round();
    }
    int? pm = methods.isEmpty ? null : methods.first['id'] as int;
    int? cb = cashboxForMethod(methods, cash, pm, null);
    final title = TextEditingController(),
        amount = TextEditingController(),
        note = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => StatefulBuilder(
        builder: (c, s) => AlertDialog(
          scrollable: true,
          title: const Text('إضافة مصروف'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (hybridSystem)
                DropdownButtonFormField<String>(
                  initialValue: expenseSystemType,
                  decoration: const InputDecoration(labelText: 'النظام الذي يتحمل المصروف'),
                  items: const [
                    DropdownMenuItem(value: 'solar', child: Text('شمسي مباشر')),
                    DropdownMenuItem(value: 'diesel', child: Text('ديزل مباشر')),
                    DropdownMenuItem(value: 'shared', child: Text('مشترك — يوزع حسب الإيرادات الشهرية')),
                  ],
                  onChanged: (v) => s(() => expenseSystemType = v ?? 'shared'),
                ),
              DropdownButtonFormField<String>(
                initialValue: scope,
                decoration: const InputDecoration(labelText: 'نوع المصروف'),
                items: const [
                  DropdownMenuItem(value: 'general', child: Text('مصروف عام — يُخصم قبل توزيع الأرباح')),
                  DropdownMenuItem(value: 'partner', child: Text('مصروف خاص بشريك — يُخصم من حصته')),
                ],
                onChanged: (v) => s(() {
                  scope = v ?? 'general';
                  if (scope == 'general') {
                    selectedPartnerId = null;
                    if (cat == 'workers') cat = 'other';
                  }
                }),
              ),
              if (scope == 'partner')
                DropdownButtonFormField<int>(
                  // ignore: deprecated_member_use
                  value: selectedPartnerId,
                  decoration: const InputDecoration(labelText: 'الشريك الذي يتحمل المصروف'),
                  items: [
                    for (final p in partners)
                      DropdownMenuItem<int>(
                        value: (p['id'] as num).toInt(),
                        child: Text('${p['name']}'),
                      ),
                  ],
                  onChanged: (v) => s(() => selectedPartnerId = v),
                ),
              DropdownButtonFormField<String>(
                initialValue: cat,
                items: [
                  for (final x in [
                    if (scope == 'partner') 'workers',
                    'partners',
                    'fuel',
                    'oil',
                    'grease',
                    'maintenance',
                    'parts',
                    'transport',
                    'admin',
                    'other',
                  ])
                    DropdownMenuItem(value: x, child: Text(categoryName(x))),
                ],
                onChanged: (v) => s(() => cat = v!),
                decoration: const InputDecoration(labelText: 'التصنيف'),
              ),
              if (categories.any((item) => item['input_type'] != 'daily'))
                DropdownButtonFormField<int>(
                  initialValue: (selectedCustomCategory?['id'] as num?)?.toInt(),
                  decoration: const InputDecoration(labelText: 'فئة مخصصة (اختياري)'),
                  items: [
                    for (final item in categories.where((x) => x['input_type'] != 'daily'))
                      DropdownMenuItem(value: (item['id'] as num).toInt(), child: Text('${item['name']}')),
                  ],
                  onChanged: (value) => s(() {
                    selectedCustomCategory = value == null ? null : categories.firstWhere((x) => (x['id'] as num).toInt() == value);
                    cat = 'other';
                  }),
                ),
              TextField(controller: title, decoration: const InputDecoration(labelText: 'بيان المصروف')),
              if (selectedCustomCategory?['input_type'] == 'hourly') ...[
                TextField(controller: hours, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'الساعات')),
                TextField(controller: minutes, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'الدقائق (0–59)')),
                Align(alignment: Alignment.centerRight, child: Text('سعر الساعة: ${selectedCustomCategory?['hourly_rate'] ?? 0} • الإجمالي: ${money(hourlyExpenseAmount())}')),
              ] else
                TextField(controller: amount, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'المبلغ')),
              ...methodCashboxFields(
                methods: methods,
                cash: cash,
                method: pm,
                cb: cb,
                onChanged: (m, b) => s(() {
                  pm = m;
                  cb = b;
                }),
              ),
              TextField(
                controller: note,
                decoration: const InputDecoration(labelText: 'ملاحظات'),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c),
              child: const Text('إلغاء'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(
                c,
                title.text.trim().isNotEmpty &&
                    (selectedCustomCategory?['input_type'] == 'hourly'
                      ? (int.tryParse(hours.text) ?? -1) >= 0 && (int.tryParse(minutes.text) ?? -1) >= 0 && (int.tryParse(minutes.text) ?? 60) < 60 && hourlyExpenseAmount() > 0
                      : (int.tryParse(amount.text) ?? 0) > 0) &&
                    pm != null &&
                    cb != null &&
                    (scope == 'general' || selectedPartnerId != null),
              ),
              child: const Text('حفظ'),
            ),
          ],
        ),
      ),
    );
    if (ok == true) {
      try {
        // Hourly expenses calculate their amount from the saved rate and
        // duration; the manual amount field is intentionally hidden/empty.
        // Reuse the exact posted amount for the audio announcement as well.
        final savedAmount = selectedCustomCategory?['input_type'] == 'hourly'
            ? hourlyExpenseAmount()
            : int.parse(amount.text);
        await widget.r.accounting.addExpense(
          category: cat,
          title: title.text,
          amount: savedAmount,
          date: AppClock.now(),
          paymentMethodId: pm!,
          cashboxId: cb!,
          partnerId: scope == 'partner' ? selectedPartnerId : null,
          userId: widget.userId,
          notes: note.text,
          expenseSystemType: hybridSystem ? expenseSystemType : 'shared',
          categoryId: (selectedCustomCategory?['id'] as num?)?.toInt(),
          categoryNameSnapshot: selectedCustomCategory?['name']?.toString(),
          calculationTypeSnapshot: selectedCustomCategory?['input_type']?.toString(),
          unitRateSnapshot: (selectedCustomCategory?['hourly_rate'] as num?)?.toInt(),
          quantityHoursSnapshot: selectedCustomCategory?['input_type'] == 'hourly' ? int.parse(hours.text) : null,
          quantityMinutesSnapshot: selectedCustomCategory?['input_type'] == 'hourly' ? int.parse(minutes.text) : null,
        );
        unawaited(ErpAlertAudioService.announceExpense(savedAmount, enabled: AppPrefs.current.sound && AppPrefs.current.moneyVoice));
        await load();
      } catch (e) {
        msg(friendlyError(e));
      }
    }
  }

  void msg(String x) {
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(x)));
    }
  }

  Future<void> printExpense(Map<String, Object?> expense) async {
    try {
      final date = DateTime.tryParse('${expense['date'] ?? ''}') ?? AppClock.now();
      final amount = (expense['amount'] as num?)?.round() ?? 0;
      final customName = expense['category_name_snapshot']?.toString();
      final calculation = expense['calculation_type_snapshot']?.toString();
      final quantity = calculation == 'hourly'
          ? '${expense['quantity_hours_snapshot'] ?? 0} ساعة و${expense['quantity_minutes_snapshot'] ?? 0} دقيقة'
          : calculation == 'daily' ? 'استحقاق يومي' : 'مبلغ يدوي';
      await OfficialReportTemplate.preview(
        rightHeader1: 'منظومة السقيا',
        rightHeader2: 'الإدارة المالية',
        rightHeader3: 'سند مصروف',
        date: DateFormat('yyyy/MM/dd').format(date),
        refNumber: 'EXP-${expense['id']}',
        attachments: 'رقم العملية: ${expense['id']}',
        reportTitle: 'تفاصيل عملية المصروف',
        summaryBoxes: [
          StatBoxData(number: '1', title: 'المبلغ', value: '${money(amount)} ريال'),
          StatBoxData(number: '2', title: 'الحالة', value: statusName(expense['status'])),
        ],
        columns: const ['البيان', 'الفئة', 'طريقة الاحتساب', 'الكمية/المدة', 'النظام', 'المبلغ', 'التاريخ', 'الحالة'],
        rows: [[
          '${expense['title'] ?? ''}',
          customName ?? categoryName('${expense['category'] ?? 'other'}'),
          calculation == null ? 'تقليدي' : calculation == 'hourly' ? 'بالساعة' : calculation == 'daily' ? 'يومي' : 'يدوي',
          quantity,
          _expenseSystemName(expense['expense_system_type']),
          money(amount),
          DateFormat('yyyy/MM/dd').format(date),
          statusName(expense['status']),
        ]],
        footerTotalRow: ['الإجمالي', '', '', '', '', money(amount), '', ''],
        pageFormat: PdfPageFormat.a4.landscape,
        minTableRows: 1,
      );
    } catch (error) {
      msg(friendlyError(error));
    }
  }

  Future<void> cancelExp(Map<String, Object?> x) async {
    final reason = await askReason(
      context,
      'إلغاء المصروف',
      message:
          'سيُعكس القيد ويُعاد المبلغ إلى الصندوق. ${x['title']} — ${money(x['amount'])}',
    );
    if (reason == null || !mounted) return;
    if (!await runGuarded(
      context,
      () => widget.r.accounting.cancelExpense(
        x['id'] as int,
        widget.userId,
        reason,
      ),
    )) {
      return;
    }
    msg('تم إلغاء المصروف وعكس أثره');
    await load();
  }

  @override
  Widget build(c) => widget.compactOnly
      ? Scaffold(
          backgroundColor: Theme.of(c).scaffoldBackgroundColor,
          body: const SizedBox.shrink(),
        )
      : PageFrame(
    title: 'المصروفات',
    subtitle: 'تسجيل المصروفات مع التصنيف والصندوق والقيد المحاسبي',
    actions: [
      OutlinedButton.icon(onPressed: manageExpenseCategories, icon: const Icon(Icons.category_outlined), label: const Text('إدارة الفئات')),
      FilledButton.icon(
        onPressed: add,
        icon: const Icon(Icons.add),
        label: const Text('مصروف جديد'),
      ),
    ],
    child: Column(
      children: [
        DebouncedSearchField(
          onChanged: (v) {
            setState(() => q = v);
            _searchDebounce?.cancel();
            _searchDebounce = Timer(const Duration(milliseconds: 300), load);
          },
          decoration: const InputDecoration(
            prefixIcon: Icon(Icons.search),
            labelText: 'بحث ببيان المصروف أو التصنيف',
          ),
        ),
        Expanded(
          child: ListView.builder(
            itemCount: rows.length,
            itemBuilder: (context, index) {
              final x = rows[index];
              final partnerId = (x['partner_id'] as num?)?.toInt();
              final partner = partnerId == null
                  ? null
                  : partners.cast<Map<String, Object?>>().firstWhere(
                      (p) => (p['id'] as num?)?.toInt() == partnerId,
                      orElse: () => <String, Object?>{},
                    );
              final partnerName = partner?['name'] ?? 'غير معروف';
              return Card(
                child: ListTile(
                  title: Text('${x['title']}'),
                  subtitle: Text(
                    '${(x['category_name_snapshot']?.toString().trim().isNotEmpty ?? false) ? x['category_name_snapshot'] : categoryName('${x['category']}')} • ${x['date']} • ${hybridSystem ? '${_expenseSystemName(x['expense_system_type'])} • ' : ''}'
                    '${partnerId == null ? 'عام' : 'خاص بالشريك: $partnerName'} • '
                    '${statusName(x['status'])}',
                  ),
                  trailing: Wrap(
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        money(x['amount']),
                        style: TextStyle(
                          decoration: x['status'] == 'cancelled'
                              ? TextDecoration.lineThrough
                              : null,
                        ),
                      ),
                      IconButton(
                        tooltip: 'PDF العملية',
                        onPressed: () => printExpense(x),
                        icon: const Icon(Icons.picture_as_pdf_outlined),
                      ),
                      if (x['status'] == 'posted')
                        IconButton(
                          tooltip: 'إلغاء المصروف',
                          onPressed: () => cancelExp(x),
                          icon: Icon(Icons.cancel_outlined, color: SaqiaTheme.reportError),
                        ),
                    ],
                  ),
                ),
              );
            },
          ),
        ),
      ],
    ),
  );
}

class WorkersPage extends StatefulWidget {
  final StationRepository r;
  final int userId;
  final bool manager;
  const WorkersPage(
    this.r, {
    required this.userId,
    required this.manager,
    super.key,
  });
  @override
  State<WorkersPage> createState() => _WorkersState();
}

class _WorkersState extends State<WorkersPage> {
  List<Map<String, Object?>> rows = [];
  String q = '';
  Timer? _searchDebounce;
  int _searchGeneration = 0;
  bool dieselSystem = false;
  bool dieselDeliveryEnabled = false;
  bool hybridSystem = false;

  Future<void> load() async {
    final generation = ++_searchGeneration;
    final x = await PartyDieselBalance.loadRows(widget.r, 'worker',
        await widget.r.workers(search: q));
    if (mounted && generation == _searchGeneration) setState(() => rows = x);
  }

  @override
  void initState() {
    super.initState();
    _loadDieselSystem();
    load();
  }

  Future<void> _loadDieselSystem() async {
    final settings = await widget.r.settings();
    if (!mounted) return;
    setState(() {
      dieselSystem = settings['system_type'] == 'diesel';
      hybridSystem = settings['system_type'] == 'equivalent_hybrid';
      dieselDeliveryEnabled = const ['diesel', 'equivalent_hybrid'].contains(settings['system_type']);
    });
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _searchGeneration++;
    super.dispose();
  }

  Future<void> add() async {
    final dieselEnabled = PartyDieselRate.enabledForSystemType((await widget.r.settings())['system_type']);
    if (!mounted) {
      return;
    }
    final fuelRate = TextEditingController(text: '');
    final partnerHourlyRate = TextEditingController();
    final n = TextEditingController(), phone = TextEditingController(), j = TextEditingController();
    final open = TextEditingController(text: '0');
    final rate = TextEditingController(),
        salary = TextEditingController(),
        percent = TextEditingController();
    String type = 'hourly', solarType = 'hourly', dieselType = 'hourly';
    DateTime entitlementStartDate = DateTime.now();
    String openingDirection = 'له';
    final solarRate=TextEditingController(), solarSalary=TextEditingController(), solarPercent=TextEditingController();
    final dieselRate=TextEditingController(), dieselSalary=TextEditingController(), dieselPercent=TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => StatefulBuilder(
        builder: (c, s) => AlertDialog(
          scrollable: true,
          title: const Text('إضافة عامل'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: n,
                decoration: const InputDecoration(labelText: 'اسم العامل'),
              ),
              ContactPhoneField(controller: phone, labelText: 'الهاتف'),
              JerbaListEditor(initialValue: j.text, onChanged: (value) => j.text = value),
              if ((!hybridSystem && type != 'fixed') || (hybridSystem && (solarType.contains('hourly') || solarType.contains('percentage') || dieselType.contains('hourly') || dieselType.contains('percentage'))))
                Row(children: [
                  const Expanded(child: Text('تاريخ بدء الاستحقاق')),
                  Text(DateFormat('yyyy/MM/dd').format(entitlementStartDate)),
                  IconButton(tooltip: 'اختيار تاريخ بدء الاستحقاق', icon: const Icon(Icons.calendar_month), onPressed: () async {
                    final picked = await showDatePicker(context: c, initialDate: entitlementStartDate, firstDate: DateTime(2000), lastDate: DateTime(2100));
                    if (picked != null) s(() => entitlementStartDate = picked);
                  }),
                ]),
              if (dieselEnabled) PartyDieselRateField(fuelRate),
              TextField(controller: partnerHourlyRate, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'سعر الساعة الخاص بالشركاء (ريال)', helperText: 'يستبدل السعر العام في أساس احتساب الإيراد واستحقاقات العمال والشركاء لهذا الشخص، دون تغيير مبلغ السقاية عليه')),
              if (hybridSystem) ...[
                const ListTile(title:Text('أجر العامل — الشمس')),
                DropdownButtonFormField<String>(initialValue:solarType,items:const [DropdownMenuItem(value:'fixed',child:Text('راتب ثابت')),DropdownMenuItem(value:'hourly',child:Text('بالساعة')),DropdownMenuItem(value:'percentage',child:Text('بالنسبة')),DropdownMenuItem(value:'hourly_percentage',child:Text('ساعة + نسبة')),DropdownMenuItem(value:'hourly_fixed',child:Text('ساعة + ثابت')),DropdownMenuItem(value:'percentage_fixed',child:Text('نسبة + ثابت'))],onChanged:(v)=>s(()=>solarType=v??'hourly'),decoration:const InputDecoration(labelText:'طريقة أجر الشمس')),
                if(solarType.contains('hourly')) TextField(controller:solarRate,keyboardType:TextInputType.number,decoration:const InputDecoration(labelText:'سعر الساعة الشمسية')),
                if(solarType.contains('percentage')) TextField(controller:solarPercent,keyboardType:TextInputType.number,decoration:const InputDecoration(labelText:'نسبة الشمس %')),
                if(solarType.contains('fixed')) TextField(controller:solarSalary,keyboardType:TextInputType.number,decoration:const InputDecoration(labelText:'الراتب الثابت الشمسي')),
                const ListTile(title:Text('أجر العامل — الديزل')),
                DropdownButtonFormField<String>(initialValue:dieselType,items:const [DropdownMenuItem(value:'fixed',child:Text('راتب ثابت')),DropdownMenuItem(value:'hourly',child:Text('بالساعة')),DropdownMenuItem(value:'percentage',child:Text('بالنسبة')),DropdownMenuItem(value:'hourly_percentage',child:Text('ساعة + نسبة')),DropdownMenuItem(value:'hourly_fixed',child:Text('ساعة + ثابت')),DropdownMenuItem(value:'percentage_fixed',child:Text('نسبة + ثابت'))],onChanged:(v)=>s(()=>dieselType=v??'hourly'),decoration:const InputDecoration(labelText:'طريقة أجر الديزل')),
                if(dieselType.contains('hourly')) TextField(controller:dieselRate,keyboardType:TextInputType.number,decoration:const InputDecoration(labelText:'سعر ساعة الديزل')),
                if(dieselType.contains('percentage')) TextField(controller:dieselPercent,keyboardType:TextInputType.number,decoration:const InputDecoration(labelText:'نسبة الديزل %')),
                if(dieselType.contains('fixed')) TextField(controller:dieselSalary,keyboardType:TextInputType.number,decoration:const InputDecoration(labelText:'الراتب الثابت للديزل')),
              ],
              TextField(
                controller: open,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(labelText: 'مبلغ الرصيد الافتتاحي'),
              ),
              DropdownButtonFormField<String>(
                initialValue: openingDirection,
                decoration: const InputDecoration(labelText: 'طبيعة الرصيد الافتتاحي'),
                items: const [
                  DropdownMenuItem(value: 'له', child: Text('له')),
                  DropdownMenuItem(value: 'عليه', child: Text('عليه')),
                ],
                onChanged: (v) => s(() => openingDirection = v ?? 'له'),
              ),
              if (!hybridSystem) ...[
              DropdownButtonFormField<String>(
                initialValue: type,
                items: const [
                  DropdownMenuItem(value: 'fixed', child: Text('راتب ثابت')),
                  DropdownMenuItem(value: 'hourly', child: Text('بالساعة')),
                  DropdownMenuItem(value: 'percentage', child: Text('نسبة')),
                ],
                onChanged: (v) => s(() => type = v!),
                decoration: const InputDecoration(labelText: 'طريقة الاستحقاق'),
              ),
              if (type == 'fixed')
                TextField(
                  controller: salary,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(labelText: 'الراتب'),
                ),
              if (type == 'hourly')
                TextField(
                  controller: rate,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(labelText: 'أجر الساعة'),
                ),
              if (type == 'percentage') TextField(controller:percent,keyboardType:TextInputType.number,decoration:const InputDecoration(labelText:'النسبة %')),
              ],
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c),
              child: const Text('إلغاء'),
            ),
            FilledButton(
              onPressed: () {
                final openingOk = open.text.trim().isEmpty || int.tryParse(open.text.trim()) != null;
                final percentage = double.tryParse(percent.text.trim()) ?? 0;
                final methodOk = hybridSystem ? true : type == 'percentage'
                    ? percentage > 0 && percentage <= 100
                    : type == 'fixed'
                        ? (int.tryParse(salary.text.trim()) ?? 0) > 0
                        : (double.tryParse(rate.text.trim()) ?? 0) > 0;
                if (!methodOk) {
                  unawaited(ErpAlertAudioService.workerSalaryRequired(enabled: AppPrefs.current.sound && AppPrefs.current.workerSalaryVoice));
                  return;
                }
                Navigator.pop(c, n.text.trim().isNotEmpty && openingOk);
              },
              child: const Text('حفظ'),
            ),
          ],
        ),
      ),
    );
    if (ok == true) {
      if (!mounted) return;
      if (!await runGuarded(
        context,
        () => widget.r.createWorker(
          dieselLitersPerHour: dieselEnabled ? PartyDieselRate.parseOptional(fuelRate.text) : null,
          partnerHourlyRate: int.tryParse(partnerHourlyRate.text.trim()),
          name: n.text,
          phone: phone.text,
          jerba: j.text,
          opening: signedOpeningBalanceForParty(
            partyKind: 'worker',
            amount: int.tryParse(open.text.trim()) ?? 0,
            direction: openingDirection,
          ),
          payType: type,
          fixedSalary: int.tryParse(salary.text) ?? 0,
          hourlyRate: int.tryParse(rate.text) ?? 0,
          percentageRate: double.tryParse(percent.text) ?? 0,
          sourceAffiliation: 'shared',
          solarPayType: hybridSystem ? solarType : null, solarHourlyRate: hybridSystem ? (int.tryParse(solarRate.text) ?? 0) : null, solarFixedSalary: hybridSystem ? (int.tryParse(solarSalary.text) ?? 0) : null, solarPercentageRate: hybridSystem ? (double.tryParse(solarPercent.text) ?? 0) : null,
          dieselPayType: hybridSystem ? dieselType : null, dieselHourlyRate: hybridSystem ? (int.tryParse(dieselRate.text) ?? 0) : null, dieselFixedSalary: hybridSystem ? (int.tryParse(dieselSalary.text) ?? 0) : null, dieselPercentageRate: hybridSystem ? (double.tryParse(dieselPercent.text) ?? 0) : null,
          entitlementStartDate: ((!hybridSystem && type != 'fixed') || (hybridSystem && (solarType.contains('hourly') || solarType.contains('percentage') || dieselType.contains('hourly') || dieselType.contains('percentage')))) ? entitlementStartDate : null,
          userId: widget.userId,
        ),
      )) {
        return;
      }
      await load();
    }
  }

  Future<void> editWorker(Map<String, Object?> x) async {
    final dieselEnabled = PartyDieselRate.enabledForSystemType((await widget.r.settings())['system_type']);
    if (!mounted) {
      return;
    }
    final fuelRate = TextEditingController(text: x['diesel_liters_per_hour'] == null ? '' : DieselQuantity.format(x['diesel_liters_per_hour'] as num));
    final partnerHourlyRate = TextEditingController(text: x['partner_hourly_rate'] == null ? '' : '${x['partner_hourly_rate']}');
    final n = TextEditingController(text: '${x['name'] ?? ''}'),
        phone = TextEditingController(text: '${x['phone'] ?? ''}'),
        j = TextEditingController(text: '${x['jerba_number'] ?? ''}');
    String type = '${x['pay_type'] ?? 'hourly'}';
    String sourceAffiliation = '${x['source_affiliation'] ?? 'shared'}';
    String solarType='${x['solar_pay_type'] ?? x['pay_type'] ?? 'hourly'}',dieselType='${x['diesel_pay_type'] ?? x['pay_type'] ?? 'hourly'}';
    final solarRate=TextEditingController(text:'${x['solar_hourly_rate'] ?? x['hourly_rate'] ?? 0}'),solarSalary=TextEditingController(text:'${x['solar_fixed_salary'] ?? x['fixed_salary'] ?? 0}'),solarPercent=TextEditingController(text:'${x['solar_percentage_rate'] ?? x['percentage_rate'] ?? 0}');
    final dieselRate=TextEditingController(text:'${x['diesel_hourly_rate'] ?? x['hourly_rate'] ?? 0}'),dieselSalary=TextEditingController(text:'${x['diesel_fixed_salary'] ?? x['fixed_salary'] ?? 0}'),dieselPercent=TextEditingController(text:'${x['diesel_percentage_rate'] ?? x['percentage_rate'] ?? 0}');
    final rate = TextEditingController(text: '${x['hourly_rate'] ?? 0}'),
        salary = TextEditingController(text: '${x['fixed_salary'] ?? 0}'),
        pct = TextEditingController(text: '${x['percentage_rate'] ?? 0}');
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => StatefulBuilder(
        builder: (c, s) => AlertDialog(
          scrollable: true,
          title: const Text('تعديل معلومات العامل'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: n,
                decoration: const InputDecoration(labelText: 'الاسم'),
              ),
              ContactPhoneField(controller: phone, labelText: 'الهاتف'),
              TextField(controller: partnerHourlyRate, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'سعر الساعة الخاص بالشركاء (ريال)', helperText: 'يستبدل السعر العام في أساس احتساب الإيراد واستحقاقات العمال والشركاء لهذا الشخص، دون تغيير مبلغ السقاية عليه')),
              JerbaListEditor(initialValue: j.text, onChanged: (value) => j.text = value),
              if (dieselEnabled) PartyDieselRateField(fuelRate),
              if (hybridSystem) ...[
                const ListTile(title:Text('أجر العامل — الشمس')),
                DropdownButtonFormField<String>(initialValue:solarType,items:const [DropdownMenuItem(value:'fixed',child:Text('راتب ثابت')),DropdownMenuItem(value:'hourly',child:Text('بالساعة')),DropdownMenuItem(value:'percentage',child:Text('بالنسبة')),DropdownMenuItem(value:'hourly_percentage',child:Text('ساعة + نسبة')),DropdownMenuItem(value:'hourly_fixed',child:Text('ساعة + ثابت')),DropdownMenuItem(value:'percentage_fixed',child:Text('نسبة + ثابت'))],onChanged:(v)=>s(()=>solarType=v??'hourly'),decoration:const InputDecoration(labelText:'طريقة أجر الشمس')),
                if(solarType.contains('hourly')) TextField(controller:solarRate,keyboardType:TextInputType.number,decoration:const InputDecoration(labelText:'سعر الساعة الشمسية')),
                if(solarType.contains('percentage')) TextField(controller:solarPercent,keyboardType:TextInputType.number,decoration:const InputDecoration(labelText:'نسبة الشمس %')),
                if(solarType.contains('fixed')) TextField(controller:solarSalary,keyboardType:TextInputType.number,decoration:const InputDecoration(labelText:'الراتب الثابت الشمسي')),
                const ListTile(title:Text('أجر العامل — الديزل')),
                DropdownButtonFormField<String>(initialValue:dieselType,items:const [DropdownMenuItem(value:'fixed',child:Text('راتب ثابت')),DropdownMenuItem(value:'hourly',child:Text('بالساعة')),DropdownMenuItem(value:'percentage',child:Text('بالنسبة')),DropdownMenuItem(value:'hourly_percentage',child:Text('ساعة + نسبة')),DropdownMenuItem(value:'hourly_fixed',child:Text('ساعة + ثابت')),DropdownMenuItem(value:'percentage_fixed',child:Text('نسبة + ثابت'))],onChanged:(v)=>s(()=>dieselType=v??'hourly'),decoration:const InputDecoration(labelText:'طريقة أجر الديزل')),
                if(dieselType.contains('hourly')) TextField(controller:dieselRate,keyboardType:TextInputType.number,decoration:const InputDecoration(labelText:'سعر ساعة الديزل')),
                if(dieselType.contains('percentage')) TextField(controller:dieselPercent,keyboardType:TextInputType.number,decoration:const InputDecoration(labelText:'نسبة الديزل %')),
                if(dieselType.contains('fixed')) TextField(controller:dieselSalary,keyboardType:TextInputType.number,decoration:const InputDecoration(labelText:'الراتب الثابت للديزل')),
              ],
              if (!hybridSystem) ...[
              DropdownButtonFormField<String>(
                initialValue: type,
                items: const [
                  DropdownMenuItem(value: 'fixed', child: Text('راتب ثابت')),
                  DropdownMenuItem(value: 'hourly', child: Text('بالساعة')),
                  DropdownMenuItem(value: 'percentage', child: Text('نسبة')),
                ],
                onChanged: (v) => s(() => type = v!),
                decoration: const InputDecoration(labelText: 'طريقة الاستحقاق'),
              ),
              if (type == 'fixed')
                TextField(
                  controller: salary,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(labelText: 'الراتب الثابت'),
                ),
              if (type == 'hourly')
                TextField(
                  controller: rate,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(labelText: 'أجر الساعة'),
                ),
              if (type == 'percentage') TextField(controller:pct,keyboardType:TextInputType.number,decoration:const InputDecoration(labelText:'النسبة %')),
              ],
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c),
              child: const Text('إلغاء'),
            ),
            FilledButton(
              onPressed: () {
                final percentage = double.tryParse(pct.text.trim()) ?? -1;
                final methodOk = type == 'percentage'
                    ? percentage >= 0 && percentage <= 100
                    : type == 'fixed'
                        ? (int.tryParse(salary.text.trim()) ?? 0) > 0
                        : (double.tryParse(rate.text.trim()) ?? 0) > 0;
                Navigator.pop(c, n.text.trim().isNotEmpty && methodOk);
              },
              child: const Text('حفظ'),
            ),
          ],
        ),
      ),
    );
    if (ok == true) {
      if (!mounted) return;
      if (!await runGuarded(context, () => widget.r.updateWorker(x['id'] as int, {
        if (dieselEnabled) 'diesel_liters_per_hour': PartyDieselRate.parseOptional(fuelRate.text),
        'partner_hourly_rate': int.tryParse(partnerHourlyRate.text.trim()),
        'name': n.text.trim(),
        'phone': phone.text,
        'jerba_number': j.text,
        'pay_type': type,
        'fixed_salary': int.tryParse(salary.text) ?? 0,
        'hourly_rate': int.tryParse(rate.text) ?? 0,
        'percentage_rate': double.tryParse(pct.text) ?? 0,
        if (hybridSystem) 'source_affiliation': sourceAffiliation,
        if (hybridSystem) 'solar_pay_type': solarType, if (hybridSystem) 'solar_hourly_rate': int.tryParse(solarRate.text) ?? 0, if (hybridSystem) 'solar_fixed_salary': int.tryParse(solarSalary.text) ?? 0, if (hybridSystem) 'solar_percentage_rate': double.tryParse(solarPercent.text) ?? 0,
        if (hybridSystem) 'diesel_pay_type': dieselType, if (hybridSystem) 'diesel_hourly_rate': int.tryParse(dieselRate.text) ?? 0, if (hybridSystem) 'diesel_fixed_salary': int.tryParse(dieselSalary.text) ?? 0, if (hybridSystem) 'diesel_percentage_rate': double.tryParse(dieselPercent.text) ?? 0,
      }, widget.userId))) {
        return;
      }
      await load();
    }
  }

  Future<void> deleteWorker(Map<String, Object?> x) async {
    if (!widget.manager) {
      msg('حذف السجلات متاح للمدير فقط');
      return;
    }
    final r = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => FormDialog(
        title: 'حذف العامل',
        children: [
          const Text('سيتم إخفاؤه من القوائم دون حذف حركاته المحاسبية.'),
          TextField(
            controller: r,
            decoration: const InputDecoration(labelText: 'سبب الحذف *'),
          ),
        ],
        onSave: () => Navigator.pop(context, r.text.trim().isNotEmpty),
      ),
    );
    if (ok == true) {
      if (!mounted) return;
      if (!await runGuarded(
        context,
        () => widget.r.deleteWorker(x['id'] as int, widget.userId, r.text),
      )) {
        return;
      }
      await load();
    }
  }

  void workerActions(Map<String, Object?> x) {
    showModalBottomSheet(
      context: context,
      showDragHandle: true,
      builder: (c) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.edit_outlined),
              title: const Text('تعديل معلومات العامل'),
              onTap: () {
                Navigator.pop(c);
                editWorker(x);
              },
            ),
            if (widget.manager)
              ListTile(
              leading: Icon(Icons.delete_outline, color: SaqiaTheme.reportError),
              title: const Text('حذف'),
              onTap: () {
                Navigator.pop(c);
                deleteWorker(x);
              },
            ),
          ],
        ),
      ),
    );
  }

  Future<void> accrueMonthlySalary() async {
    if (!widget.manager) {
      msg('ترحيل الرواتب متاح للمدير فقط');
      return;
    }

    final now = AppClock.now();
    var from = DateTime(now.year, now.month, 1);
    var to = DateTime(now.year, now.month, now.day);
    final warning = await showDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        title: const Text('تنبيه قبل ترحيل استحقاقات العمال'),
        content: const Text(
          'راجع الفترة قبل المتابعة. سيُطلب إدخال المبلغ لكل عامل نشط ذي راتب ثابت فقط. '
          'استحقاقات عمال الساعة والنسبة تُسجّل من حركات العمل والسقايات، ولن تُدخل يدويًا هنا. '
          'سيمنع النظام تكرار استحقاق العامل في الفترة نفسها، وسيُسجل الترحيل المحاسبي دفعة واحدة.',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(d, false), child: const Text('إلغاء')),
          FilledButton(onPressed: () => Navigator.pop(d, true), child: const Text('تحديد الفترة')),
        ],
      ),
    ) ?? false;
    if (!warning || !mounted) return;

    final pickedFrom = await showDatePicker(
      context: context,
      initialDate: from,
      firstDate: DateTime(2020),
      lastDate: DateTime(2100),
      locale: const Locale('ar'),
      helpText: 'اختر بداية فترة الترحيل',
    );
    if (pickedFrom == null || !mounted) return;
    from = DateTime(pickedFrom.year, pickedFrom.month, pickedFrom.day);

    final pickedTo = await showDatePicker(
      context: context,
      initialDate: to.isBefore(from) ? from : to,
      firstDate: from,
      lastDate: DateTime(2100),
      locale: const Locale('ar'),
      helpText: 'اختر نهاية فترة الترحيل',
    );
    if (pickedTo == null || !mounted) return;
    to = DateTime(pickedTo.year, pickedTo.month, pickedTo.day);
    if (from.isAfter(to)) {
      msg('تاريخ بداية الفترة يجب ألا يتجاوز تاريخ نهايتها');
      return;
    }

    final controllers = <int, TextEditingController>{};
    try {
      final allWorkers = await widget.r.workers();
      final fixedWorkers = allWorkers.where((w) =>
        '${w['pay_type'] ?? ''}' == 'fixed' &&
        (w['active'] as num?)?.toInt() != 0
      ).toList();
      for (final worker in fixedWorkers) {
        controllers[(worker['id'] as num).toInt()] = TextEditingController();
      }
      if (!mounted) return;

      final amounts = await showDialog<Map<int, int>>(
        context: context,
        barrierDismissible: false,
        builder: (d) => AlertDialog(
          title: const Text('مبالغ استحقاقات العمال'),
          content: SizedBox(
            width: 420,
            child: fixedWorkers.isEmpty
              ? const Text('لا يوجد عمال نشطون بنظام الراتب الثابت.')
              : SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text('الفترة: ${DateFormat('yyyy/MM/dd').format(from)} إلى ${DateFormat('yyyy/MM/dd').format(to)}'),
                      const SizedBox(height: 8),
                      const Text('أدخل المبلغ المستحق لكل عامل. اترك الحقل فارغًا أو أدخل صفرًا إذا لم يوجد استحقاق.'),
                      const SizedBox(height: 12),
                      for (final worker in fixedWorkers)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 10),
                          child: TextField(
                            controller: controllers[(worker['id'] as num).toInt()],
                            keyboardType: const TextInputType.numberWithOptions(decimal: false),
                            decoration: InputDecoration(
                              labelText: '${worker['name'] ?? 'عامل'} — المبلغ',
                              suffixText: 'ريال',
                              border: const OutlineInputBorder(),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(d), child: const Text('إلغاء')),
            FilledButton(
              onPressed: () {
                final result = <int, int>{};
                for (final entry in controllers.entries) {
                  final raw = entry.value.text.trim();
                  final value = raw.isEmpty ? 0 : int.tryParse(raw);
                  if (value == null || value < 0) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(content: Text('أدخل مبالغ صحيحة غير سالبة')),
                    );
                    return;
                  }
                  if (value > 0) result[entry.key] = value;
                }
                Navigator.pop(d, result);
              },
              child: const Text('مراجعة المبالغ'),
            ),
          ],
        ),
      );
      if (amounts == null || !mounted) return;

      final periodKey = 'manual_fixed_salary_period:${from.year}-${from.month.toString().padLeft(2, '0')}-${from.day.toString().padLeft(2, '0')}_${to.year}-${to.month.toString().padLeft(2, '0')}-${to.day.toString().padLeft(2, '0')}';
      final periodLabel = '${DateFormat('yyyy/MM/dd').format(from)} إلى ${DateFormat('yyyy/MM/dd').format(to)}';
      final total = amounts.values.fold<int>(0, (sum, amount) => sum + amount);
      final details = <String>[];
      for (final entry in amounts.entries) {
        final worker = fixedWorkers.firstWhere((w) => (w['id'] as num).toInt() == entry.key);
        details.add('${worker['name'] ?? 'عامل'}: ${money(entry.value)}');
      }
      final finalConfirm = await showDialog<bool>(
        context: context,
        builder: (d) => AlertDialog(
          title: const Text('تأكيد ترحيل استحقاقات العمال'),
          content: Text(
            'الفترة: $periodLabel\n'
            'عدد العمال ذوي المبالغ المدخلة: ${amounts.length}\n'
            'إجمالي الاستحقاقات: ${money(total)}\n\n'
            '${details.isEmpty ? 'لم تُدخل أي مبالغ موجبة.' : details.join('\n')}\n\n'
            'لن تُرحّل استحقاقات عمال الساعة أو النسبة يدويًا، ولن يتم توزيع أرباح الشركاء من هذه الشاشة.',
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(d, false), child: const Text('إلغاء')),
            FilledButton(onPressed: () => Navigator.pop(d, true), child: const Text('تأكيد الترحيل')),
          ],
        ),
      ) ?? false;
      if (!finalConfirm || !mounted) return;

      final count = await widget.r.accounting.createWorkerAccrualBatch(
        amounts: amounts,
        from: from,
        to: to,
        date: to,
        periodKey: periodKey,
        periodLabel: periodLabel,
        userId: widget.userId,
      );
      await load();
      msg('تم ترحيل استحقاقات $count عامل للفترة المحددة');
    } catch (e) {
      msg(friendlyError(e));
    } finally {
      for (final controller in controllers.values) {
        controller.dispose();
      }
    }
  }
  void msg(String x) {
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(x)));
    }
  }

  Future<void> sendAccountSummary(Map<String, Object?> x) async {
    try {
      final id = x['id'] as int;
      final balanceData = await widget.r.accounting.workerBalance(id);
      if (!mounted) return;
      final recipientName = x['name']?.toString() ?? 'العامل';
      final balance = balanceData['balance'] ?? 0;
      final asOf = AppClock.now();
      await ManualMessageService.offerChoices(
        context,
        title: 'إرسال كشف حساب مختصر',
        recipientName: recipientName,
        phone: x['phone']?.toString() ?? '',
        message: ManualMessageService.accountSummaryMessage(
          recipientName: recipientName,
          partyLabel: 'العامل',
          balanceLabel: AccountingCalculations.partyDueLabel(balance),
          asOf: asOf,
        ),
      );
    } catch (e) {
      msg(friendlyError(e));
    }
  }

  @override
  Widget build(BuildContext c) {
    final filtered = rows;
    return PageFrame(
      title: 'العمال',
      subtitle: 'الأجر بالساعة أو النسبة أو الراتب الثابت مع الاستحقاق والدفع',
      actions: [
        ReportPdfLongPress(
  enabled: true,
  onLongPress: () => ReportPdfPreviewService.shareOnLongPress(() =>
  ReportService(widget.r).printPdf('worker_transactions')),
  child: OutlinedButton.icon(
          onPressed: () =>
              ReportService(widget.r).printPdf('worker_transactions'),
          icon: const Icon(Icons.picture_as_pdf_rounded),
          label: const Text('تقرير العمال'),
        ),
),
        if (widget.manager)
          OutlinedButton.icon(
            onPressed: accrueMonthlySalary,
            icon: const Icon(Icons.event_available_rounded),
            label: const Text('ترحيل استحقاقات العمال'),
          ),
        FilledButton.icon(
          onPressed: add,
          icon: const Icon(Icons.person_add_alt),
          label: const Text('عامل جديد'),
        ),
      ],
      child: Column(
        children: [
          DebouncedSearchField(
            onChanged: (v) {
              _searchGeneration++;
              setState(() => q = v);
              _searchDebounce?.cancel();
              _searchDebounce = Timer(const Duration(milliseconds: 300), load);
            },
            decoration: const InputDecoration(
              prefixIcon: Icon(Icons.search),
              labelText: 'بحث باسم العامل أو الهاتف',
            ),
          ),
          const SizedBox(height: 10),
          Expanded(
            child: filtered.isEmpty
                ? const EmptyView('لا يوجد عمال مطابقون')
                : LayoutBuilder(
                    builder: (_, box) {
                      final w = box.maxWidth;
                      return ListView.separated(
                        padding: EdgeInsets.zero,
                        separatorBuilder: (_, index) => const SizedBox(height: 12),
                        itemCount: filtered.length,
                        itemBuilder: (context, index) {
                          final x = filtered[index];
                          return SizedBox(
                                width: w,
                                child: InkWell(
                                  borderRadius: BorderRadius.circular(24),
                                  onTap: () => Navigator.push(
                                    c,
                                    MaterialPageRoute(
                                      builder: (_) => RecordDetailsPage(
                                        widget.r,
                                        kind: 'worker',
                                        id: x['id'] as int,
                                        userId: widget.userId,
                                        title: 'تفاصيل العامل',
                                      ),
                                    ),
                                  ),
                                  onLongPress: () => workerActions(x),
                                  child: Card(
                                    margin: EdgeInsets.zero,
                                    child: Padding(
                                      padding: const EdgeInsets.all(18),
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          PartyQuickActions(
                                            repository: widget.r,
                                            partyType: 'worker',
                                            partyId: x['id'] as int,
                                            name: '${x['name']}',
                                             dieselEnabled: dieselDeliveryEnabled,
                                             hybridSystem: hybridSystem,
                                        onPayments: () async {
                                          await Navigator.of(context).push(MaterialPageRoute<void>(
                                            builder: (_) => PaymentsPage(widget.r, userId: widget.userId, initialTarget: 'worker', initialPartyId: x['id'] as int, partyOnly: true),
                                          ));
                                          if (mounted) await load();
                                        },
                                             onDieselDelivery: () async {
                                               await Navigator.of(context).push(
                                                 MaterialPageRoute<void>(
                                                   builder: (_) => DieselDeliveryPage(
                                                     widget.r,
                                                     userId: widget.userId,
                                                     initialPartyType: 'worker',
                                                     initialPartyId: x['id'] as int,
                                                   ),
                                                 ),
                                               );
                                               if (mounted) await load();
                                             },
                                            onNewIrrigation: () async {
                                              await Navigator.push(context, MaterialPageRoute<void>(
                                                builder: (_) => NewIrrigationPage(widget.r,
                                                  manager: widget.manager,
                                                  initialPartyType: 'worker',
                                                  initialPartyId: x['id'] as int,
                                                  compactOnly: true,
                                                ),
                                              ));
                                              if (mounted) await load();
                                            },
                                          ),
                                          Row(
                                            children: [
                                              const CircleAvatar(
                                                child: Icon(
                                                  Icons.engineering_rounded,
                                                ),
                                              ),
                                              const SizedBox(width: 12),
                                              Expanded(
                                                child: Text(
                                                  '${x['name']}',
                                                  style: const TextStyle(
                                                    fontSize: 17,
                                                    fontWeight: FontWeight.w900,
                                                  ),
                                                ),
                                              ),
                                            ],
                                          ),
                                          const SizedBox(height: 12),
                                          Text(
                                            payTypeName('${x['pay_type']}'),
                                            style: TextStyle(
                                              color: Theme.of(
                                                c,
                                              ).colorScheme.onSurfaceVariant,
                                            ),
                                          ),
                                          const SizedBox(height: 8),
                                          Text(
                                            AccountingCalculations.partyDueLabel(
  ((x['balance'] as num?)?.round() ?? 0),
),
style: TextStyle(
  fontWeight: FontWeight.w900,
  color: ((x['balance'] as num?)?.round() ?? 0) < 0
      ? SaqiaTheme.reportError
      : _green,
),
                                          ),
                                          _partyActivityAge(context, 'سقاية', x['last_irrigation_date']),
                                          const SizedBox(height: 12),
                                      if (x['party_diesel_balance'] is num)
                                        PartyDieselBalance(x['party_diesel_balance'] as num),
                                      PartyPaymentActions(
                                        repository: widget.r,
                                        userId: widget.userId,
                                        partyType: 'worker',
                                        partyId: x['id'] as int,
                                        onChanged: load,
                                      ),
                                      const SizedBox(height: 8),
                                          Align(
                                            alignment: Alignment.centerLeft,
                                            child: OutlinedButton.icon(
                                              onPressed: () => sendAccountSummary(x),
                                              icon: const Icon(Icons.send_rounded),
                                              label: const Text('إرسال الحساب المختصر'),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                              );
                        },
                      );
                    },
                  ),
          ),
          PartyListSummaryCard(rows: rows, partyType: 'worker', title: 'ملخص العمال', showDiesel: dieselDeliveryEnabled),
        ],
      ),
    );
  }
}

class PartnersPage extends StatefulWidget {
  final StationRepository r;
  final int userId;
  final bool manager;
  const PartnersPage(
    this.r, {
    required this.userId,
    required this.manager,
    super.key,
  });
  @override
  State<PartnersPage> createState() => _PartnersState();
}

class _PartnersState extends State<PartnersPage> {
  List<Map<String, Object?>> rows = [];
  String q = '';
  Timer? _searchDebounce;
  int _searchGeneration = 0;
  bool dieselSystem = false;
  bool dieselDeliveryEnabled = false;
  bool hybridSystem = false;

  Map<int, int> _netProfitByPartner = {};

  Future<void> load() async {
    final generation = ++_searchGeneration;
    final partnerRows = await widget.r.partners(search: q);
    final x = await PartyDieselBalance.loadRows(widget.r, 'partner', partnerRows);
    // Profit is independent of the search term; cache it while filtering.
    // Refresh it when the complete partner list is reloaded.
    if (q.trim().isEmpty || _netProfitByPartner.isEmpty) {
      final profitRows = await widget.r.report(
        'partner_profit_distribution',
        from: DateTime(2020, 1, 1),
        to: AppClock.now(),
      );
      _netProfitByPartner = {
        for (final row in profitRows)
          if (row['id'] is num)
            (row['id'] as num).toInt():
                (row['net_amount'] as num?)?.round() ?? 0,
      };
    }
    final displayRows = x.map((row) => <String, Object?>{
      ...row,
      'net_profit': _netProfitByPartner[(row['id'] as num).toInt()] ?? 0,
    }).toList();
    if (mounted && generation == _searchGeneration) {
      setState(() => rows = displayRows);
    }
  }

  @override
  void initState() {
    super.initState();
    _loadDieselSystem();
    load();
  }

  Future<void> _loadDieselSystem() async {
    final settings = await widget.r.settings();
    if (!mounted) return;
    setState(() {
      dieselSystem = settings['system_type'] == 'diesel';
      hybridSystem = settings['system_type'] == 'equivalent_hybrid';
      dieselDeliveryEnabled = const ['diesel', 'equivalent_hybrid'].contains(settings['system_type']);
    });
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _searchGeneration++;
    super.dispose();
  }

  Future<void> add() async {
    final dieselEnabled = PartyDieselRate.enabledForSystemType((await widget.r.settings())['system_type']);
    if (!mounted) {
      return;
    }
    final fuelRate = TextEditingController(text: '');
    final partnerHourlyRate = TextEditingController();
    final n = TextEditingController(), phone = TextEditingController(), j = TextEditingController();
    final open = TextEditingController(text: '0');
    final sh = TextEditingController(), pc = TextEditingController();
    String mode = 'percentage';
    DateTime entitlementStartDate = DateTime.now();
    String openingDirection = 'له';
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => StatefulBuilder(
        builder: (c, s) => AlertDialog(
          scrollable: true,
          title: const Text('إضافة شريك'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: n,
                decoration: const InputDecoration(labelText: 'اسم الشريك'),
              ),
              ContactPhoneField(controller: phone, labelText: 'الهاتف'),
              JerbaListEditor(initialValue: j.text, onChanged: (value) => j.text = value),
              Row(children: [
                const Expanded(child: Text('تاريخ بدء الاستحقاق')),
                Text(DateFormat('yyyy/MM/dd').format(entitlementStartDate)),
                IconButton(tooltip: 'اختيار تاريخ بدء الاستحقاق', icon: const Icon(Icons.calendar_month), onPressed: () async {
                  final picked = await showDatePicker(context: c, initialDate: entitlementStartDate, firstDate: DateTime(2000), lastDate: DateTime(2100));
                  if (picked != null) s(() => entitlementStartDate = picked);
                }),
              ]),
              if (dieselEnabled) PartyDieselRateField(fuelRate),
              TextField(controller: partnerHourlyRate, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'سعر الساعة الخاص بالشركاء (ريال)', helperText: 'يستبدل السعر العام في أساس احتساب الإيراد واستحقاقات العمال والشركاء لهذا الشخص، دون تغيير مبلغ السقاية عليه')),
              TextField(
                controller: open,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(labelText: 'مبلغ الرصيد الافتتاحي'),
              ),
              DropdownButtonFormField<String>(
                initialValue: openingDirection,
                decoration: const InputDecoration(labelText: 'طبيعة الرصيد الافتتاحي'),
                items: const [
                  DropdownMenuItem(value: 'له', child: Text('له')),
                  DropdownMenuItem(value: 'عليه', child: Text('عليه')),
                ],
                onChanged: (v) => s(() => openingDirection = v ?? 'له'),
              ),
              DropdownButtonFormField<String>(
                initialValue: mode,
                items: const [
                  DropdownMenuItem(
                    value: 'percentage',
                    child: Text('نسبة ملكية'),
                  ),
                  DropdownMenuItem(value: 'shares', child: Text('عدد حصص')),
                ],
                onChanged: (v) => s(() { mode = v!; if (mode == 'shares') {
                  pc.clear();
                } else {
                  sh.clear();
                } }),
                decoration: const InputDecoration(labelText: 'طريقة التوزيع'),
              ),
              if (mode == 'percentage')
                TextField(
                  controller: pc,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(labelText: 'النسبة %'),
                ),
              if (mode == 'shares')
                TextField(
                  controller: sh,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  decoration: const InputDecoration(labelText: 'عدد الحصص (يمكن إدخال 1.5 أو 4.5)'),
                ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c),
              child: const Text('إلغاء'),
            ),
            FilledButton(
              onPressed: () {
                final ownershipValue = mode == 'percentage'
                    ? (double.tryParse(pc.text.trim()) ?? 0)
                    : (double.tryParse(sh.text.trim().replaceAll(',', '.')) ?? 0);
                final ownershipValid = mode == 'percentage'
                    ? ownershipValue > 0 && ownershipValue <= 100
                    : ownershipValue > 0;
                if (!ownershipValid) {
                  unawaited(ErpAlertAudioService.partnerShareRequired(enabled: AppPrefs.current.sound && AppPrefs.current.partnerShareVoice));
                  return;
                }
                Navigator.pop(
                  c,
                  n.text.trim().isNotEmpty &&
                      (open.text.trim().isEmpty ||
                          int.tryParse(open.text.trim()) != null),
                );
              },
              child: const Text('حفظ'),
            ),
          ],
        ),
      ),
    );
    if (ok == true) {
      if (!mounted) return;
      if (!await runGuarded(
        context,
        () => widget.r.createPartner(
          dieselLitersPerHour: dieselEnabled ? PartyDieselRate.parseOptional(fuelRate.text) : null,
          partnerHourlyRate: int.tryParse(partnerHourlyRate.text.trim()),
          name: n.text,
          mode: mode,
          shares: double.tryParse(sh.text.trim().replaceAll(',', '.')) ?? 0,
          percentage: double.tryParse(pc.text) ?? 0,
          phone: phone.text,
          jerba: j.text,
          opening: signedOpeningBalanceForParty(
            partyKind: 'partner',
            amount: int.tryParse(open.text.trim()) ?? 0,
            direction: openingDirection,
          ),
          entitlementStartDate: entitlementStartDate,
          userId: widget.userId,
        ),
      )) {
        return;
      }
      await load();
    }
  }

  Future<void> share(Map<String, Object?> x) async {
    final partnerRows = await widget.r.partners();
    final amount = TextEditingController();
    final note = TextEditingController();
    final isPercentage = '${x['ownership_mode']}' == 'percentage';
    final pct = TextEditingController(
      text: '${x['ownership_percentage'] ?? 0}',
    );
    final partnerShares = (x['shares_count'] as num?)?.toDouble() ?? 0;
    final totalShares = partnerRows.where((p) => '${p['ownership_mode']}' == 'shares').fold<double>(0, (sum, p) => sum + ((p['shares_count'] as num?)?.toDouble() ?? 0));
    final sharePercent = totalShares > 0 ? partnerShares * 100 / totalShares : 0.0;
    final ownershipSnapshot = isPercentage ? ((x['ownership_percentage'] as num?)?.toDouble() ?? 0) : partnerShares;
    final basis = isPercentage
        ? 'ملكية الشريك: ${x['ownership_percentage'] ?? 0}%'
        : 'حصص الشريك: ${partnerShares.toStringAsFixed(partnerShares == partnerShares.roundToDouble() ? 0 : 2)} من ${totalShares.toStringAsFixed(totalShares == totalShares.roundToDouble() ? 0 : 2)} حصة (${sharePercent.toStringAsFixed(2)}%)';
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => FormDialog(
        title: 'توزيع أرباح الشريك',
        children: [
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: _reportCream,
              borderRadius: BorderRadius.circular(14),
            ),
            child: Row(
              children: [
                Icon(isPercentage ? Icons.percent_rounded : Icons.pie_chart_rounded, color: _reportOliveDark),
                const SizedBox(width: 8),
                Expanded(child: Text(basis, style: const TextStyle(fontWeight: FontWeight.w800))),
              ],
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: amount,
            keyboardType: TextInputType.number,
            decoration: const InputDecoration(labelText: 'قيمة الاستحقاق'),
          ),
          InputDecorator(
            decoration: const InputDecoration(labelText: 'أساس التوزيع', border: OutlineInputBorder()),
            child: Text(basis),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: note,
            maxLines: 2,
            decoration: const InputDecoration(labelText: 'بيان الاستحقاق (مطلوب)', hintText: 'مثال: استحقاق بدل صرف بعد إلغاء العملية'),
          ),
        ],
        onSave: () => Navigator.pop(
          context,
          int.tryParse(amount.text) != null && int.parse(amount.text) > 0 && note.text.trim().isNotEmpty,
        ),
      ),
    );
    if (ok == true) {
      try {
        await widget.r.accounting.createPartnerShare(
          partnerId: x['id'] as int,
          amount: int.parse(amount.text),
          date: AppClock.now(),
          percentage: double.tryParse(pct.text),
          ownershipSnapshot: ownershipSnapshot,
          notes: '${note.text.trim()} — أساس الملكية: $basis',
          userId: widget.userId,
        );
        await load();
        msg('تم تسجيل استحقاق الشريك والقيد المحاسبي');
      } catch (e) {
        msg(friendlyError(e));
      }
    }
  }

  Future<void> sendAccountSummary(Map<String, Object?> x) async {
    try {
      final id = x['id'] as int;
      final balanceData = await widget.r.accounting.partnerBalance(id);
      if (!mounted) return;
      final recipientName = x['name']?.toString() ?? 'الشريك';
      await ManualMessageService.offerChoices(
        context,
        title: 'إرسال كشف حساب مختصر',
        recipientName: recipientName,
        phone: x['phone']?.toString() ?? '',
        message: ManualMessageService.accountSummaryMessage(
          recipientName: recipientName,
          partyLabel: 'الشريك',
          balanceLabel: AccountingCalculations.partyDueLabel(
            balanceData['balance'] ?? 0,
          ),
          asOf: AppClock.now(),
        ),
      );
    } catch (e) {
      msg(friendlyError(e));
    }
  }

  Future<void> editPartner(Map<String, Object?> x) async {
    final dieselEnabled = PartyDieselRate.enabledForSystemType((await widget.r.settings())['system_type']);
    if (!mounted) {
      return;
    }
    final fuelRate = TextEditingController(text: x['diesel_liters_per_hour'] == null ? '' : DieselQuantity.format(x['diesel_liters_per_hour'] as num));
    final partnerHourlyRate = TextEditingController(text: x['partner_hourly_rate'] == null ? '' : '${x['partner_hourly_rate']}');
    final n = TextEditingController(text: '${x['name'] ?? ''}'),
        phone = TextEditingController(text: '${x['phone'] ?? ''}'),
        j = TextEditingController(text: '${x['jerba_number'] ?? ''}'),
        pct = TextEditingController(text: '${x['ownership_percentage'] ?? 0}'),
        sh = TextEditingController(text: '${x['shares_count'] ?? 0}');
    String mode = '${x['ownership_mode'] ?? 'percentage'}';
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => StatefulBuilder(
        builder: (c, s) => AlertDialog(
          scrollable: true,
          title: const Text('تعديل معلومات الشريك'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: n,
                decoration: const InputDecoration(labelText: 'الاسم'),
              ),
              ContactPhoneField(controller: phone, labelText: 'الهاتف'),
              JerbaListEditor(initialValue: j.text, onChanged: (value) => j.text = value),
              if (dieselEnabled) PartyDieselRateField(fuelRate),
              TextField(controller: partnerHourlyRate, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'سعر الساعة الخاص بالشركاء (ريال)', helperText: 'يستبدل السعر العام في أساس احتساب الإيراد واستحقاقات العمال والشركاء لهذا الشخص، دون تغيير مبلغ السقاية عليه')),
              DropdownButtonFormField<String>(
                initialValue: mode,
                items: const [
                  DropdownMenuItem(
                    value: 'percentage',
                    child: Text('نسبة ملكية'),
                  ),
                  DropdownMenuItem(value: 'shares', child: Text('عدد حصص')),
                ],
                onChanged: (v) => s(() { mode = v!; if (mode == 'shares') {
                  pct.clear();
                } else {
                  sh.clear();
                } }),
                decoration: const InputDecoration(labelText: 'طريقة التوزيع'),
              ),
              if (mode == 'percentage')
                TextField(
                  controller: pct,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(
                    labelText: 'نسبة الملكية %',
                  ),
                ),
              if (mode == 'shares')
                TextField(
                  controller: sh,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  decoration: const InputDecoration(labelText: 'عدد الحصص (يمكن إدخال 1.5 أو 4.5)'),
                ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c),
              child: const Text('إلغاء'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(c, n.text.trim().isNotEmpty),
              child: const Text('حفظ'),
            ),
          ],
        ),
      ),
    );
    if (ok == true) {
      if (!mounted) return;
      if (!await runGuarded(context, () => widget.r.updatePartner(x['id'] as int, {
        if (dieselEnabled) 'diesel_liters_per_hour': PartyDieselRate.parseOptional(fuelRate.text),
        'partner_hourly_rate': int.tryParse(partnerHourlyRate.text.trim()),
        'name': n.text.trim(),
        'phone': phone.text,
        'jerba_number': j.text,
        'ownership_mode': mode,
        'ownership_percentage': mode == 'percentage' ? (double.tryParse(pct.text) ?? 0) : 0,
        'shares_count': mode == 'shares' ? (double.tryParse(sh.text.trim().replaceAll(',', '.')) ?? 0) : 0,
      }, widget.userId))) {
        return;
      }
      await load();
    }
  }

  Future<void> deletePartner(Map<String, Object?> x) async {
    if (!widget.manager) {
      msg('حذف السجلات متاح للمدير فقط');
      return;
    }
    final r = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => FormDialog(
        title: 'حذف الشريك',
        children: [
          const Text('سيتم إخفاؤه من القوائم دون حذف حركاته المحاسبية.'),
          TextField(
            controller: r,
            decoration: const InputDecoration(labelText: 'سبب الحذف *'),
          ),
        ],
        onSave: () => Navigator.pop(context, r.text.trim().isNotEmpty),
      ),
    );
    if (ok == true) {
      if (!mounted) return;
      if (!await runGuarded(
        context,
        () => widget.r.deletePartner(x['id'] as int, widget.userId, r.text),
      )) {
        return;
      }
      await load();
    }
  }

  void partnerActions(Map<String, Object?> x) {
    showModalBottomSheet(
      context: context,
      showDragHandle: true,
      builder: (c) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.edit_outlined),
              title: const Text('تعديل معلومات الشريك'),
              onTap: () {
                Navigator.pop(c);
                editPartner(x);
              },
            ),
            if (widget.manager)
              ListTile(
              leading: Icon(Icons.delete_outline, color: SaqiaTheme.reportError),
              title: const Text('حذف'),
              onTap: () {
                Navigator.pop(c);
                deletePartner(x);
              },
            ),
          ],
        ),
      ),
    );
  }

  void msg(String x) {
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(x)));
    }
  }

  @override
  Widget build(BuildContext c) {
    final filtered = rows;
    return PageFrame(
      title: 'الشركاء',
      subtitle: 'ملكية الشركاء وحصصهم واستحقاقاتهم ومدفوعاتهم',
      actions: [
        ReportPdfLongPress(
  enabled: true,
  onLongPress: () => ReportPdfPreviewService.shareOnLongPress(() =>
  ReportService(widget.r).printPdf('partner_accounts')),
  child: OutlinedButton.icon(
          onPressed: () => ReportService(widget.r).printPdf('partner_accounts'),
          icon: const Icon(Icons.picture_as_pdf_rounded),
          label: const Text('تقرير الشركاء'),
        ),
),
        FilledButton.icon(
          onPressed: add,
          icon: const Icon(Icons.group_add),
          label: const Text('شريك جديد'),
        ),
      ],
      child: Column(
        children: [
          DebouncedSearchField(
            onChanged: (v) {
              _searchGeneration++;
              setState(() => q = v);
              _searchDebounce?.cancel();
              _searchDebounce = Timer(const Duration(milliseconds: 300), load);
            },
            decoration: const InputDecoration(
              prefixIcon: Icon(Icons.search),
              labelText: 'بحث باسم الشريك أو الهاتف',
            ),
          ),
          const SizedBox(height: 10),
          Expanded(
            child: filtered.isEmpty
                ? const EmptyView('لا يوجد شركاء مطابقون')
                : LayoutBuilder(
                    builder: (_, box) {
                      final w = box.maxWidth;
                      return ListView.separated(
                        padding: EdgeInsets.zero,
                        separatorBuilder: (_, index) => const SizedBox(height: 12),
                        itemCount: filtered.length,
                        itemBuilder: (context, index) {
                          final x = filtered[index];
                          return SizedBox(
                                width: w,
                                child: InkWell(
                                  borderRadius: BorderRadius.circular(24),
                                  onTap: () => Navigator.push(
                                    c,
                                    MaterialPageRoute(
                                      builder: (_) => RecordDetailsPage(
                                        widget.r,
                                        kind: 'partner',
                                        id: x['id'] as int,
                                        userId: widget.userId,
                                        title: 'تفاصيل الشريك',
                                      ),
                                    ),
                                  ),
                                  onLongPress: () => partnerActions(x),
                                  child: Card(
                                    margin: EdgeInsets.zero,
                                    child: Padding(
                                      padding: const EdgeInsets.all(18),
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          PartyQuickActions(
                                            repository: widget.r,
                                            partyType: 'partner',
                                            partyId: x['id'] as int,
                                            name: '${x['name']}',
                                             dieselEnabled: dieselDeliveryEnabled,
                                             hybridSystem: hybridSystem,
                                        onPayments: () async {
                                          await Navigator.of(context).push(MaterialPageRoute<void>(
                                            builder: (_) => PaymentsPage(widget.r, userId: widget.userId, initialTarget: 'partner', initialPartyId: x['id'] as int, partyOnly: true),
                                          ));
                                          if (mounted) await load();
                                        },
                                             onDieselDelivery: () async {
                                               await Navigator.of(context).push(
                                                 MaterialPageRoute<void>(
                                                   builder: (_) => DieselDeliveryPage(
                                                     widget.r,
                                                     userId: widget.userId,
                                                     initialPartyType: 'partner',
                                                     initialPartyId: x['id'] as int,
                                                   ),
                                                 ),
                                               );
                                               if (mounted) await load();
                                             },
                                            onNewIrrigation: () async {
                                              await Navigator.push(context, MaterialPageRoute<void>(
                                                builder: (_) => NewIrrigationPage(widget.r,
                                                  manager: widget.manager,
                                                  initialPartyType: 'partner',
                                                  initialPartyId: x['id'] as int,
                                                  compactOnly: true,
                                                ),
                                              ));
                                              if (mounted) await load();
                                            },
                                          ),
                                          Row(
                                            children: [
                                              const CircleAvatar(
                                                child: Icon(
                                                  Icons.handshake_rounded,
                                                ),
                                              ),
                                              const SizedBox(width: 12),
                                              Expanded(
                                                child: Text(
                                                  '${x['name']}',
                                                  style: const TextStyle(
                                                    fontSize: 17,
                                                    fontWeight: FontWeight.w900,
                                                  ),
                                                ),
                                              ),
                                            ],
                                          ),
                                          const SizedBox(height: 12),
                                          Text(
                                            x['ownership_mode'] == 'percentage'
                                                ? 'نسبة ملكية ${x['ownership_percentage'] ?? 0}%'
                                                : 'عدد حصص ${x['shares_count'] ?? 0}',
                                            style: TextStyle(
                                              color: Theme.of(
                                                c,
                                              ).colorScheme.onSurfaceVariant,
                                            ),
                                          ),
                                          const SizedBox(height: 8),
                                          Text(
                                                                                      'رصيد الحساب: ${AccountingCalculations.partyDueLabel((x['balance'] as num?)?.round() ?? 0)}',
                                            style: TextStyle(
                                              fontWeight: FontWeight.w900,
                                              color: ((x['balance'] as num?)?.round() ?? 0) < 0
                                                  ? SaqiaTheme.reportError
                                                  : _green,
                                            ),
                                          ),
                                          const SizedBox(height: 5),
                                          Text(
                                            'صافي الأرباح بعد المصروفات: ${money(x['net_profit'])}',
                                            style: TextStyle(
                                              fontWeight: FontWeight.w800,
                                              color: Theme.of(c).colorScheme.primary,
                                            ),
                                          ),
                                          _partyActivityAge(context, 'الأيام منذ آخر سقاية من المنظومة', x['last_irrigation_date']),
                                          const SizedBox(height: 12),
                                      if (x['party_diesel_balance'] is num)
                                        PartyDieselBalance(x['party_diesel_balance'] as num),
                                      PartyPaymentActions(
                                        repository: widget.r,
                                        userId: widget.userId,
                                        partyType: 'partner',
                                        partyId: x['id'] as int,
                                        onChanged: load,
                                      ),
                                      const SizedBox(height: 8),
                                          Row(
                                            children: [
                                              Expanded(
                                                child: OutlinedButton.icon(
                                                  onPressed: () => share(x),
                                                  icon: const Icon(Icons.add_chart),
                                                  label: const Text('استحقاق'),
                                                ),
                                              ),
                                              const SizedBox(width: 8),
                                              Expanded(
                                                child: OutlinedButton.icon(
                                                  onPressed: () => sendAccountSummary(x),
                                                  icon: const Icon(Icons.send_rounded),
                                                  label: const Text('إرسال الحساب المختصر'),
                                                ),
                                              ),
                                            ],
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                              );
                        },
                      );
                    },
                  ),
          ),
          PartyListSummaryCard(rows: rows, partyType: 'partner', title: 'ملخص الشركاء', showDiesel: dieselDeliveryEnabled),
        ],
      ),
    );
  }
}

// ───────────────────────── دفتر اليومية والأستاذ العام ─────────────────────────

/// تاريخ للعرض: «yyyy/MM/dd HH:mm» إن وُجد وقت، وإلا «yyyy/MM/dd».
String _fmtLedgerDate(Object? raw) {
  final text = '${raw ?? ''}';
  final d = DateTime.tryParse(text);
  if (d == null) return text.isEmpty ? '-' : text;
  return text.length > 10
      ? DateFormat('yyyy/MM/dd HH:mm').format(d)
      : DateFormat('yyyy/MM/dd').format(d);
}

/// رصيد الأستاذ الداخلي: الموجب عليه والسالب له.
String _drLabel(int n) => n > 0
    ? 'عليه ${money(n)}'
    : n < 0
    ? 'له ${money(n.abs())}'
    : money(0);

/// اسم عربي لمرجع القيد (نوع العملية الأصلية ورقمها).
String _refLabel(Object? type, Object? id) {
  final t = '${type ?? ''}';
  if (t.isEmpty) return '';
  final name = switch (t) {
    'irrigation' => 'سقاية',
    'irrigation_cancel' => 'إلغاء سقاية',
    'payment' => 'دفعة',
    'payment_cancel' => 'إلغاء دفعة',
    'expense' => 'مصروف',
    'cashbox_opening' => 'رصيد افتتاحي لصندوق',
    'cashbox_transfer' => 'تحويل بين الصناديق',
    'diesel' => 'تسليم ديزل',
    'diesel_advance' => 'سلفة ديزل',
    'diesel_consumption' => 'استهلاك ديزل',
    'diesel_receipt' => 'شراء ديزل',
    'worker' => 'استحقاق عامل',
    'partner' => 'حصة شريك',
    'beneficiary_opening' => 'رصيد افتتاحي لمستفيد',
    'beneficiary_carried' => 'رصيد مرحّل لمستفيد',
    'beneficiary_manual_debt' => 'إضافة مديونية سابقة لمستفيد',
    'manual_debt_reversal' => 'إلغاء مديونية سابقة',
    'worker_opening' => 'رصيد افتتاحي لعامل',
    'partner_opening' => 'رصيد افتتاحي لشريك',
    'reversal' => 'قيد عكسي',
    _ => t,
  };
  return id == null ? name : '$name #$id';
}

void _openJournalEntry(BuildContext c, StationRepository r, Map<String, Object?> x) {
  final id = x['journal_id'] ?? x['id'];
  if (id is! int) return;
  Navigator.push(
    c,
    MaterialPageRoute(
      builder: (_) => RecordDetailsPage(
        r,
        kind: 'journal',
        id: id,
        title: 'تفاصيل القيد المحاسبي',
      ),
    ),
  );
}

/// يفتح صفحة الطرف (مستفيد/عامل/شريك) المرتبط بسطر القيد.
void _openLedgerParty(BuildContext c, StationRepository r, Map<String, Object?> x) {
  final (kind, id) = x['beneficiary_id'] is int
      ? ('beneficiary', x['beneficiary_id'] as int)
      : x['worker_id'] is int
      ? ('worker', x['worker_id'] as int)
      : x['partner_id'] is int
      ? ('partner', x['partner_id'] as int)
      : ('', 0);
  if (kind.isEmpty) return;
  Navigator.push(
    c,
    MaterialPageRoute(
      builder: (_) => RecordDetailsPage(
        r,
        kind: kind,
        id: id,
        title: '${x['party_name'] ?? ''}',
      ),
    ),
  );
}

class _DateRangeBar extends StatelessWidget {
  final DateTime? from, to;
  final ValueChanged<DateTime> onFrom, onTo;
  final VoidCallback onClear;
  const _DateRangeBar({
    required this.from,
    required this.to,
    required this.onFrom,
    required this.onTo,
    required this.onClear,
  });

  Future<void> _pick(BuildContext c, DateTime? cur, ValueChanged<DateTime> cb) async {
    final d = await showDatePicker(
      context: c,
      firstDate: DateTime(2020),
      lastDate: DateTime(2100),
      initialDate: cur ?? AppClock.now(),
      locale: const Locale('ar'),
    );
    if (d != null) cb(d);
  }

  @override
  Widget build(BuildContext c) => Wrap(
    spacing: 8,
    runSpacing: 8,
    crossAxisAlignment: WrapCrossAlignment.center,
    children: [
      OutlinedButton.icon(
        onPressed: () => _pick(c, from, onFrom),
        icon: const Icon(Icons.date_range),
        label: Text(
          from == null ? 'من تاريخ' : 'من ${DateFormat('yyyy/MM/dd').format(from!)}',
        ),
      ),
      OutlinedButton.icon(
        onPressed: () => _pick(c, to, onTo),
        icon: const Icon(Icons.event),
        label: Text(
          to == null ? 'إلى تاريخ' : 'إلى ${DateFormat('yyyy/MM/dd').format(to!)}',
        ),
      ),
      if (from != null || to != null)
        TextButton.icon(
          onPressed: onClear,
          icon: const Icon(Icons.clear),
          label: const Text('مسح التواريخ'),
        ),
    ],
  );
}

class JournalPage extends StatefulWidget {
  final StationRepository r;
  const JournalPage(this.r, {super.key});
  @override
  State<JournalPage> createState() => _JournalState();
}

class _JournalState extends State<JournalPage> {
  List<Map<String, Object?>> lines = [];
  DateTime? from, to;
  String search = '';
  bool loading = true;
  String? error;
  int _seq = 0;

  Future<void> load() async {
    final seq = ++_seq;
    setState(() {
      loading = true;
      error = null;
    });
    try {
      final x = await widget.r.journal(from: from, to: to);
      if (!mounted || seq != _seq) return;
      setState(() {
        lines = x;
        loading = false;
      });
    } catch (e) {
      if (!mounted || seq != _seq) return;
      setState(() {
        error = friendlyError(e);
        loading = false;
      });
    }
  }

  @override
  void initState() {
    super.initState();
    load();
  }

  /// يجمع أسطر القيد الواحد في بطاقة واحدة (الأحدث أولًا).
  List<List<Map<String, Object?>>> get entries {
    final byId = <Object?, List<Map<String, Object?>>>{};
    for (final l in lines) {
      byId.putIfAbsent(l['journal_id'], () => []).add(l);
    }
    final q = search.trim();
    final out = byId.values.where((g) {
      if (q.isEmpty) return true;
      return g.any(
        (l) =>
            '${l['description']} ${l['account_code']} ${l['account_name']} ${l['party_name'] ?? ''} ${l['memo'] ?? ''} ${_refLabel(l['reference_type'], l['reference_id'])}'
                .contains(q),
      );
    }).toList();
    return out.reversed.toList();
  }

  Widget entryCard(BuildContext c, List<Map<String, Object?>> g) {
    final head = g.first;
    final totalDebit = g.fold<int>(0, (s, l) => s + ((l['debit'] as num?)?.round() ?? 0));
    final ref = _refLabel(head['reference_type'], head['reference_id']);
    return Card(
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: () => _openJournalEntry(c, widget.r, head),
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      '${head['description']}',
                      style: const TextStyle(fontWeight: FontWeight.w900),
                    ),
                  ),
                  Text(
                    _fmtLedgerDate(head['date']),
                    style: TextStyle(
                      color: Theme.of(c).colorScheme.onSurfaceVariant,
                      fontSize: 12,
                    ),
                  ),
                ],
              ),
              if (ref.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    'المرجع: $ref',
                    style: TextStyle(
                      color: Theme.of(c).colorScheme.onSurfaceVariant,
                      fontSize: 12,
                    ),
                  ),
                ),
              const Divider(height: 18),
              const Row(
                children: [
                  Expanded(
                    flex: 5,
                    child: Text('الحساب', style: TextStyle(fontWeight: FontWeight.w800)),
                  ),
                  Expanded(
                    flex: 2,
                    child: Text(
                      'عليه',
                      textAlign: TextAlign.end,
                      style: TextStyle(fontWeight: FontWeight.w800),
                    ),
                  ),
                  Expanded(
                    flex: 2,
                    child: Text(
                      'له',
                      textAlign: TextAlign.end,
                      style: TextStyle(fontWeight: FontWeight.w800),
                    ),
                  ),
                ],
              ),
              for (final l in g)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 3),
                  child: Row(
                    children: [
                      Expanded(
                        flex: 5,
                        child: Text(
                          '${l['account_name']}'
                          '${l['party_name'] != null ? ' • ${l['party_name']}' : ''}',
                        ),
                      ),
                      Expanded(
                        flex: 2,
                        child: Text(
                          ((l['debit'] as num?)?.round() ?? 0) > 0 ? money(l['debit']) : '',
                          textAlign: TextAlign.end,
                        ),
                      ),
                      Expanded(
                        flex: 2,
                        child: Text(
                          ((l['credit'] as num?)?.round() ?? 0) > 0 ? money(l['credit']) : '',
                          textAlign: TextAlign.end,
                        ),
                      ),
                    ],
                  ),
                ),
              const SizedBox(height: 4),
              Text(
                    'إجمالي الحركة: ${money(totalDebit)}',
                style: TextStyle(
                  color: Theme.of(c).colorScheme.onSurfaceVariant,
                  fontSize: 12,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext c) {
    final list = loading || error != null ? <List<Map<String, Object?>>>[] : entries;
    return PageFrame(
      title: 'دفتر اليومية',
      subtitle: 'كل القيود المحاسبية المتوازنة المرتبطة بالعمليات',
      actions: [
        OutlinedButton.icon(
          onPressed: load,
          icon: const Icon(Icons.refresh),
          label: const Text('تحديث'),
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _DateRangeBar(
            from: from,
            to: to,
            onFrom: (d) {
              from = d;
              if (to != null && d.isAfter(to!)) to = null;
              load();
            },
            onTo: (d) {
              to = d;
              if (from != null && d.isBefore(from!)) from = null;
              load();
            },
            onClear: () {
              from = null;
              to = null;
              load();
            },
          ),
          const SizedBox(height: 8),
          TextField(
            onChanged: (v) => setState(() => search = v),
            decoration: const InputDecoration(
              prefixIcon: Icon(Icons.search),
              labelText: 'بحث بالبيان أو الحساب أو الطرف أو المرجع',
            ),
          ),
          const SizedBox(height: 8),
          Expanded(
            child: loading
                ? const LoadingView()
                : error != null
                ? ErrorBox('تعذر تحميل القيود:\n$error')
                : list.isEmpty
                ? const EmptyView('لا توجد قيود مطابقة')
                : ListView.builder(
                    itemCount: list.length,
                    itemBuilder: (_, i) => entryCard(c, list[i]),
                  ),
          ),
        ],
      ),
    );
  }
}

class LedgerPage extends StatefulWidget {
  final StationRepository r;
  const LedgerPage(this.r, {super.key});
  @override
  State<LedgerPage> createState() => _LedgerState();
}

class _LedgerState extends State<LedgerPage> {
  String code = '1000';
  List<Map<String, Object?>> accounts = [];
  List<Map<String, Object?>> rows = [];
  List<String> accountIssues = [];
  int opening = 0, totalDebit = 0, totalCredit = 0, closing = 0;
  DateTime? from, to;
  bool loading = true;
  String? error;
  int _seq = 0;

  @override
  void initState() {
    super.initState();
    _init();
  }

  /// قائمة الحسابات من جدول accounts (لا قائمة ثابتة في الكود).
  Future<void> _init() async {
    try {
      final a = await widget.r.accounts();
      final issues = await widget.r.accountTreeIssues();
      if (!mounted) return;
      setState(() {
        accounts = a;
        accountIssues = issues;
        if (a.isNotEmpty && !a.any((x) => x['code'] == code)) {
          code = '${a.first['code']}';
        }
      });
    } catch (e) {
      if (mounted) setState(() => error = friendlyError(e));
    }
    await load();
  }

  String _accountIndent(Map<String, Object?> account) {
    final byId = <int, Map<String, Object?>>{
      for (final item in accounts)
        if (item['id'] is num) (item['id'] as num).toInt(): item,
    };
    final visited = <int>{};
    var parent = account['parent_id'] is num
        ? (account['parent_id'] as num).toInt()
        : null;
    var depth = 0;
    while (parent != null && byId.containsKey(parent) && visited.add(parent)) {
      depth++;
      final next = byId[parent]!['parent_id'];
      parent = next is num ? next.toInt() : null;
    }
    return depth == 0 ? '' : '${List.filled(depth, '  ').join()}↳ ';
  }

  Future<void> load() async {
    // رقم الطلب يتجاهل أي استجابة قديمة عند التبديل السريع بين الحسابات/التواريخ.
    final seq = ++_seq;
    setState(() {
      loading = true;
      error = null;
    });
    try {
      final st = await widget.r.ledgerStatement(code, from: from, to: to);
      if (!mounted || seq != _seq) return;
      setState(() {
        rows = (st['rows'] as List).cast<Map<String, Object?>>();
        opening = st['opening'] as int;
        totalDebit = st['total_debit'] as int;
        totalCredit = st['total_credit'] as int;
        closing = st['closing'] as int;
        loading = false;
      });
    } catch (e) {
      if (!mounted || seq != _seq) return;
      setState(() {
        error = friendlyError(e);
        rows = [];
        loading = false;
      });
    }
  }

  Widget rowCard(BuildContext c, Map<String, Object?> x) {
    final ref = _refLabel(x['reference_type'], x['reference_id']);
    final memo = '${x['memo'] ?? ''}'.trim();
    final muted = TextStyle(
      color: Theme.of(c).colorScheme.onSurfaceVariant,
      fontSize: 12,
    );
    final d = (x['debit'] as num?)?.round() ?? 0;
    final cr = (x['credit'] as num?)?.round() ?? 0;
    return Card(
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: () => _openJournalEntry(c, widget.r, x),
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      '${x['description'] ?? x['memo'] ?? 'حركة محاسبية'}',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontWeight: FontWeight.w900,
                        fontSize: 14,
                        height: 1.25,
                        color: Theme.of(c).colorScheme.onSurface,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    _fmtLedgerDate(x['date']),
                    style: TextStyle(
                      color: Theme.of(c).colorScheme.onSurface,
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (x['party_name'] != null)
                    ActionChip(
                      avatar: const Icon(Icons.person_outline, size: 16),
                      label: Text('${x['party_name']}'),
                      onPressed: () => _openLedgerParty(c, widget.r, x),
                    ),
                  if (ref.isNotEmpty) Text('المرجع: $ref', style: muted),
                  if (memo.isNotEmpty) Text(memo, style: muted),
                ],
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 18,
                runSpacing: 4,
                children: [
                  Text(
                    'عليه: ${d > 0 ? money(d) : '—'}',
                    style: TextStyle(color: _reportOrange, fontWeight: FontWeight.w800, fontSize: 12),
                  ),
                  Text(
                    'له: ${cr > 0 ? money(cr) : '—'}',
                    style: TextStyle(color: _reportGreen, fontWeight: FontWeight.w800, fontSize: 12),
                  ),
                  Text(
                    'الرصيد الجاري: ${_drLabel((x['balance'] as num?)?.round() ?? 0)}',
                    style: TextStyle(color: Theme.of(c).colorScheme.onSurface, fontWeight: FontWeight.w900, fontSize: 13),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext c) {
    final hasCode = accounts.any((x) => x['code'] == code);
    return PageFrame(
      title: 'الأستاذ العام',
      subtitle: 'حساب مستقل لكل رمز مع له وعليه والرصيد الجاري',
      actions: [
        ReportPdfLongPress(
  enabled: !loading,
  onLongPress: () => ReportPdfPreviewService.shareOnLongPress(_printLedger),
  child: OutlinedButton.icon(
          onPressed: loading ? null : _printLedger,
          icon: const Icon(Icons.print_rounded),
          label: const Text('طباعة كشف الحساب'),
        ),
),
        OutlinedButton.icon(
          onPressed: loading ? null : _init,
          icon: const Icon(Icons.refresh),
          label: const Text('تحديث'),
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          DropdownButtonFormField<String>(
            initialValue: hasCode ? code : null,
            isExpanded: true,
            items: [
              for (final a in accounts)
                DropdownMenuItem(
                  value: '${a['code']}',
                  child: Text('${_accountIndent(a)}${a['code']} • ${a['name']}'),
                ),
            ],
            onChanged: (v) {
              if (v == null || v == code) return;
              setState(() => code = v);
              load();
            },
            decoration: const InputDecoration(labelText: 'الحساب'),
          ),
          if (accountIssues.isNotEmpty) ...[
            const SizedBox(height: 8),
            Card(
              color: Theme.of(context).colorScheme.errorContainer,
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('تنبيه: توجد مشكلات في شجرة الحسابات', style: TextStyle(fontWeight: FontWeight.w800)),
                    const SizedBox(height: 4),
                    for (final issue in accountIssues.take(8))
                      Text('• $issue'),
                    if (accountIssues.length > 8)
                      Text('ومشكلات أخرى: ${accountIssues.length - 8}'),
                  ],
                ),
              ),
            ),
          ],
          const SizedBox(height: 8),
          _DateRangeBar(
            from: from,
            to: to,
            onFrom: (d) {
              from = d;
              if (to != null && d.isAfter(to!)) to = null;
              load();
            },
            onTo: (d) {
              to = d;
              if (from != null && d.isBefore(from!)) from = null;
              load();
            },
            onClear: () {
              from = null;
              to = null;
              load();
            },
          ),
          const SizedBox(height: 10),
          SizedBox(
            height: 112,
            child: PageView(
              controller: PageController(viewportFraction: .78),
              children: [
                _ledgerMetric('رصيد أول المدة', _drLabel(opening), Icons.account_balance_wallet_rounded, _blue),
                _ledgerMetric('إجمالي عليه', money(totalDebit), Icons.south_west_rounded, _purple),
                _ledgerMetric('إجمالي له', money(totalCredit), Icons.north_east_rounded, _cyan),
                _ledgerMetric('الرصيد الختامي', _drLabel(closing), Icons.balance_rounded, _green),
              ],
            ),
          ),
          const SizedBox(height: 10),
          Expanded(
            child: loading
                ? const LoadingView()
                : error != null
                ? ErrorBox('تعذر تحميل الأستاذ:\n$error')
                : rows.isEmpty
                ? const EmptyView('لا توجد حركات لهذا الحساب في الفترة المحددة')
                : ListView.builder(
                    padding: const EdgeInsets.only(bottom: 18),
                    itemCount: rows.length,
                    itemBuilder: (_, i) => rowCard(c, rows[i]),
                  ),
          ),
        ],
      ),
    );
  }

  Widget _ledgerMetric(String label, String value, IconData icon, Color color) =>
      Container(
        margin: const EdgeInsetsDirectional.only(end: 10, top: 3, bottom: 5),
        padding: const EdgeInsets.all(15),
        decoration: BoxDecoration(
          color: Theme.of(context).colorScheme.surface,
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: color.withValues(alpha: .45), width: 1.2),
          boxShadow: [
            BoxShadow(color: color.withValues(alpha: .09), blurRadius: 10, offset: const Offset(0, 3)),
          ],
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Row(children: [
              Icon(icon, color: color, size: 21),
              const SizedBox(width: 8),
              Expanded(child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis,
                style: TextStyle(color: Theme.of(context).colorScheme.onSurface, fontWeight: FontWeight.w700, fontSize: 12))),
            ]),
            const SizedBox(height: 10),
            FittedBox(
              fit: BoxFit.scaleDown,
              alignment: AlignmentDirectional.centerStart,
              child: Text(value, style: TextStyle(color: color, fontSize: 19, fontWeight: FontWeight.w900)),
            ),
            const SizedBox(height: 2),
            Text('اسحب لمشاهدة البطاقة التالية', style: TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant, fontSize: 9)),
          ],
        ),
      );

  Future<void> _printLedger() async {
    try {
      final account = accounts.where((x) => '${x['code']}' == code).toList();
      final accountName = account.isEmpty ? code : '${account.first['name'] ?? code}';
      final reportRows = <Map<String, Object?>>[
        for (final x in rows)
          <String, Object?>{
            'date': x['date'],
            'account_name': '$code • $accountName',
            'journal_entry_id': x['journal_entry_id'] ?? x['entry_id'] ?? x['id'],
            'description': x['description'] ?? x['memo'] ?? '',
            'alayh': x['debit'] ?? 0,
            'lah': x['credit'] ?? 0,
            'balance': x['balance'] ?? 0,
          },
      ];
      await ReportService(widget.r).printPdf(
        'ledger',
        from: from,
        to: to,
        sourceRows: reportRows,
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(friendlyError(e))),
        );
      }
    }
  }
}

Color get _reportOlive => SaqiaTheme.reportAccent;
Color get _reportOliveDark => SaqiaTheme.reportAccentDark;
Color get _reportCream => SaqiaTheme.reportBackground;
Color get _reportSurface => SaqiaTheme.reportSurface;
Color get _reportInk => SaqiaTheme.reportInk;
// Green/orange retain their financial status meaning across every palette.
Color get _reportGreen => SaqiaTheme.reportPositive;
Color get _reportOrange => SaqiaTheme.reportNegative;
Color get _reportLine => SaqiaTheme.reportOutline;


/// أزرار الفترات الموحدة لكل معاينات التقارير ذات نطاق التاريخ.
List<Widget> reportQuickRangeButtons(
  BuildContext context, {
  required void Function(DateTime from, DateTime to) onSelected,
}) {
  Future<void> choose(String range) async {
    final now = AppClock.now();
    final today = DateTime(now.year, now.month, now.day);
    Map<String, String> settings = {};
    try {
      settings = await StationRepository().settings();
    } catch (_) {}
    DateTime start;
    switch (range) {
      case 'today':
        start = today;
        break;
      case 'week':
        start = PeriodRanges.weekStart(
          today,
          settings['week_start'] ?? 'saturday',
        );
        break;
      case 'month':
        start = DateTime(today.year, today.month, 1);
        break;
      default:
        start = PeriodRanges.financialYearStart(
          today,
          settings['financial_year_start'] ?? '01-01',
        );
    }
    onSelected(start, today);
  }

  return [
    OutlinedButton.icon(
      onPressed: () => choose('today'),
      icon: const Icon(Icons.today_rounded, size: 16),
      label: const Text('اليوم'),
    ),
    OutlinedButton.icon(
      onPressed: () => choose('week'),
      icon: const Icon(Icons.view_week_rounded, size: 16),
      label: const Text('هذا الأسبوع'),
    ),
    OutlinedButton.icon(
      onPressed: () => choose('month'),
      icon: const Icon(Icons.calendar_month_rounded, size: 16),
      label: const Text('هذا الشهر'),
    ),
    OutlinedButton.icon(
      onPressed: () => choose('financial'),
      icon: const Icon(Icons.account_balance_rounded, size: 16),
      label: const Text('السنة المالية'),
    ),
  ];
}

class HybridActivityOverviewReportPage extends StatefulWidget {
  final StationRepository r;
  final List<Map<String, Object?>> rows;
  final DateTime? from, to;
  const HybridActivityOverviewReportPage(this.r, {required this.rows, this.from, this.to, super.key});
  @override
  State<HybridActivityOverviewReportPage> createState() => _HybridActivityOverviewReportPageState();
}
class _HybridActivityOverviewReportPageState extends State<HybridActivityOverviewReportPage> {
  int selectedTab = 0;
  late final List<Map<String, Object?>> rows = List<Map<String, Object?>>.from(widget.rows);
  final tabs = const ['solar', 'diesel', 'overall'];
  int _num(Object? v) => (v as num?)?.round() ?? int.tryParse('${v ?? 0}') ?? 0;
  String _money(Object? v) => NumberFormat('#,##0').format(_num(v));
  String _period() => '${widget.from == null ? 'من البداية' : DateFormat('yyyy/MM/dd').format(widget.from!)} — ${widget.to == null ? 'حتى الآن' : DateFormat('yyyy/MM/dd').format(widget.to!)}';
  Map<String, Object?>? get current {
    final key = tabs[selectedTab];
    for (final row in rows) { if ('${row['system_type']}' == key) return row; }
    return null;
  }
  Future<void> _pdf() async {
    try {
      final data = current == null ? <Map<String, Object?>>[] : [current!];
      await ReportService(widget.r).printPdf('activity_overview', from: widget.from, to: widget.to, systemType: 'equivalent_hybrid', sourceRows: data);
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('تعذر تجهيز PDF: ${friendlyError(e)}')));
    }
  }
  String _tabLabel(int i) => switch (i) { 0 => 'الشمسي', 1 => 'الديزل', _ => 'الإجمالي' };
  Widget _stat(String label, String value, IconData icon, Color color) => Expanded(child: Container(
    padding: const EdgeInsets.all(13), decoration: BoxDecoration(color: _reportSurface, border: Border.all(color: _reportLine), borderRadius: BorderRadius.circular(17)),
    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [Icon(icon, color: color, size: 20), const SizedBox(height: 8), Text(label, style: TextStyle(color: _reportInk.withValues(alpha: .55), fontSize: 11)), const SizedBox(height: 4), Text(value, style: TextStyle(color: color, fontWeight: FontWeight.w900, fontSize: 16))]),
  ));
  @override Widget build(BuildContext context) {
    final row = current;
    return Directionality(textDirection: TextDirection.rtl, child: Scaffold(
      backgroundColor: _reportCream,
      appBar: AppBar(backgroundColor: _reportCream, foregroundColor: _reportInk, elevation: 0, title: const Text('نظرة عامة على النشاط', style: TextStyle(fontWeight: FontWeight.w900)), actions: [IconButton(onPressed: _pdf, tooltip: 'PDF', icon: const Icon(Icons.print_rounded))]),
      body: ListView(padding: const EdgeInsets.fromLTRB(16,8,16,26), children: [
        Container(padding: const EdgeInsets.all(18), decoration: BoxDecoration(gradient: LinearGradient(colors: [_reportOliveDark,_reportOlive]), borderRadius: BorderRadius.circular(23)), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [Text('ملخص النشاط',style:TextStyle(color:Colors.white.withValues(alpha:.8))),const SizedBox(height:7),Text(_tabLabel(selectedTab),style:const TextStyle(color:Colors.white,fontWeight:FontWeight.w900,fontSize:24)),const SizedBox(height:7),Text(_period(),style:TextStyle(color:Colors.white.withValues(alpha:.8)))])),
        const SizedBox(height:14),
        SegmentedButton<int>(segments: const [ButtonSegment(value:0,label:Text('☀️ شمسي')),ButtonSegment(value:1,label:Text('⛽ ديزل')),ButtonSegment(value:2,label:Text('📊 إجمالي'))],selected:{selectedTab},onSelectionChanged:(v)=>setState(()=>selectedTab=v.first)),
        const SizedBox(height:14),
        if(row==null) const EmptyView('لا توجد بيانات لهذا القسم') else Column(children: [
          Row(children:[_stat('عدد العمليات',_money(row['operations']),Icons.water_drop_rounded,_reportOliveDark),const SizedBox(width:9),_stat('الدقائق',_money(row['minutes']),Icons.schedule_rounded,_reportGreen)]),
          const SizedBox(height:9),
          Row(children:[_stat('إجمالي الدخل',_money(row['total']),Icons.payments_rounded,_reportGreen),const SizedBox(width:9),_stat('تكلفة الديزل',_money(row['diesel_cost']),Icons.local_gas_station_rounded,_reportOrange)]),
        ]),
        const SizedBox(height:16),
        Container(padding:const EdgeInsets.all(14),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(18),border:Border.all(color:_reportLine)),child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text('تفاصيل النشاط',style:TextStyle(color:_reportInk,fontWeight:FontWeight.w900,fontSize:17)),const SizedBox(height:10),if(row==null)const EmptyView('لا توجد بيانات')else ...[
          _detail('عدد السقايات','${_money(row['operations'])}'),
          _detail('إجمالي الدقائق','${_money(row['minutes'])}'),
          _detail('إجمالي الدخل','${_money(row['total'])}'),
          _detail('تكلفة الديزل المسجلة','${_money(row['diesel_cost'])}'),
        ]]))
      ]),
    ));
  }
  Widget _detail(String label,String value)=>Padding(padding:const EdgeInsets.symmetric(vertical:6),child:Row(children:[Expanded(child:Text(label,style:TextStyle(color:_reportInk.withValues(alpha:.7)))),Text(value,style:TextStyle(color:_reportInk,fontWeight:FontWeight.w800))]));
}

class HybridSystemComparisonReportPage extends StatefulWidget {
  final StationRepository r;
  final List<Map<String, Object?>> rows;
  final DateTime? from, to;
  const HybridSystemComparisonReportPage(this.r, {required this.rows, this.from, this.to, super.key});
  @override
  State<HybridSystemComparisonReportPage> createState() => _HybridSystemComparisonReportPageState();
}

class _HybridSystemComparisonReportPageState extends State<HybridSystemComparisonReportPage> {
  int selectedTab = 0;
  late final List<Map<String, Object?>> rows = List<Map<String, Object?>>.from(widget.rows);
  final tabs = const ['solar', 'diesel', 'overall'];
  int _num(Object? v) => (v as num?)?.round() ?? int.tryParse('${v ?? 0}') ?? 0;
  String _money(Object? v) => NumberFormat('#,##0').format(_num(v));
  String _period() => '${widget.from == null ? 'من البداية' : DateFormat('yyyy/MM/dd').format(widget.from!)} — ${widget.to == null ? 'حتى الآن' : DateFormat('yyyy/MM/dd').format(widget.to!)}';
  Map<String, Object?>? get current {
    final key = tabs[selectedTab];
    for (final row in rows) {
      if ('${row['system_type']}' == key) return row;
    }
    return null;
  }
  Future<void> _pdf() async {
    try {
      final data = current == null ? <Map<String, Object?>>[] : [current!];
      await ReportService(widget.r).printPdf('system_comparison', from: widget.from, to: widget.to, systemType: 'equivalent_hybrid', sourceRows: data);
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('تعذر تجهيز PDF: ${friendlyError(e)}')));
    }
  }
  Widget _stat(String label, String value, IconData icon, Color color) => Expanded(child: Container(
    padding: const EdgeInsets.all(13), decoration: BoxDecoration(color: _reportSurface, border: Border.all(color: _reportLine), borderRadius: BorderRadius.circular(17)),
    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Icon(icon, color: color, size: 20), const SizedBox(height: 8),
      Text(label, style: TextStyle(color: _reportInk.withValues(alpha: .55), fontSize: 11)),
      const SizedBox(height: 4), Text(value, style: TextStyle(color: color, fontWeight: FontWeight.w900, fontSize: 16)),
    ]),
  ));
  String _tabLabel(int i) => switch (i) { 0 => 'الشمسي', 1 => 'الديزل', _ => 'الإجمالي' };
  @override
  Widget build(BuildContext context) {
    final row = current;
    return Directionality(textDirection: TextDirection.rtl, child: Scaffold(
      backgroundColor: _reportCream,
      appBar: AppBar(backgroundColor: _reportCream, foregroundColor: _reportInk, elevation: 0,
        title: const Text('مقارنة المنظومات', style: TextStyle(fontWeight: FontWeight.w900)),
        actions: [IconButton(onPressed: _pdf, tooltip: 'PDF', icon: const Icon(Icons.print_rounded))],
      ),
      body: ListView(padding: const EdgeInsets.fromLTRB(16, 8, 16, 26), children: [
        Container(padding: const EdgeInsets.all(18), decoration: BoxDecoration(gradient: LinearGradient(colors: [_reportOliveDark, _reportOlive]), borderRadius: BorderRadius.circular(23)),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('مقارنة أداء منظومة النوع الثالث', style: TextStyle(color: Colors.white, fontSize: 20, fontWeight: FontWeight.w900)),
            const SizedBox(height: 8), Text(_period(), style: TextStyle(color: Colors.white.withValues(alpha: .82), fontSize: 12)),
            const SizedBox(height: 8), const Text('تُعرض نتائج الشمس والديزل منفصلة مع إجمالي موحد، دون دمج إيراد المصدرين في بطاقة واحدة.', style: TextStyle(color: Colors.white, height: 1.45)),
          ]),
        ),
        const SizedBox(height: 14),
        Wrap(spacing: 8, runSpacing: 8, children: [
          for (var i = 0; i < tabs.length; i++) ChoiceChip(
            label: Text(_tabLabel(i)), selected: selectedTab == i,
            onSelected: (_) => setState(() => selectedTab = i),
            selectedColor: _reportOlive.withValues(alpha: .22),
            backgroundColor: _reportSurface,
            labelStyle: TextStyle(color: selectedTab == i ? _reportOliveDark : _reportInk, fontWeight: FontWeight.w800),
            side: BorderSide(color: _reportLine),
          ),
        ]),
        const SizedBox(height: 12),
        if (row == null) Container(padding: const EdgeInsets.all(18), decoration: BoxDecoration(color: _reportSurface, borderRadius: BorderRadius.circular(18), border: Border.all(color: _reportLine)), child: const Text('لا توجد بيانات لهذا القسم خلال الفترة المحددة.')),
        if (row != null) ...[
          Row(children: [
            _stat('عدد العمليات', _money(row['operations']), Icons.water_drop_rounded, _reportOliveDark),
            const SizedBox(width: 9), _stat('الدقائق', _money(row['minutes']), Icons.timer_rounded, _reportInk),
          ]),
          const SizedBox(height: 9),
          Row(children: [
            _stat('الدخل', _money(row['total']), Icons.payments_rounded, _reportGreen),
            const SizedBox(width: 9), _stat('تكلفة الديزل', _money(row['diesel_cost']), Icons.local_gas_station_rounded, _reportOrange),
          ]),
          const SizedBox(height: 12),
          Container(padding: const EdgeInsets.all(16), decoration: BoxDecoration(color: _reportSurface, borderRadius: BorderRadius.circular(19), border: Border.all(color: _reportLine)),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(_tabLabel(selectedTab), style: TextStyle(color: _reportInk, fontSize: 17, fontWeight: FontWeight.w900)),
              const SizedBox(height: 10),
              Text('عدد السقايات: ${_money(row['operations'])}', style: TextStyle(color: _reportInk, fontWeight: FontWeight.w700)),
              const SizedBox(height: 6), Text('إجمالي الدقائق: ${_money(row['minutes'])}', style: TextStyle(color: _reportInk)),
              const SizedBox(height: 6), Text('إجمالي الدخل: ${_money(row['total'])}', style: TextStyle(color: _reportGreen, fontWeight: FontWeight.w800)),
              const SizedBox(height: 6), Text('تكلفة الديزل المسجلة: ${_money(row['diesel_cost'])}', style: TextStyle(color: _reportOrange, fontWeight: FontWeight.w800)),
            ]),
          ),
        ],
      ]),
    ));
  }
}

class ReportsPage extends StatefulWidget {
  final StationRepository r;
  final String? initialReportKey;
  const ReportsPage(this.r, {this.initialReportKey, super.key});
  static const keys = [
    'invoices','irrigations','time_comparison','monthly_financial','global_financial','income',
    'payment_methods','payment_log','expenses_diesel','expenses_solar','expenses_combined','cashboxes','queue_bookings',
    'beneficiary_statement','beneficiary_detailed','beneficiary_stats','needy',
    'diesel_inventory','activity_overview','oil_status','debts','beneficiary_list',
    'revenue_comparison','system_comparison','journal','ledger',
    'worker_transactions','partner_accounts','partner_profit_distribution',
  ];
  @override State<ReportsPage> createState() => _ReportsState();
}

class _ReportsState extends State<ReportsPage> {
  List<Map<String,Object?>> bs=[],ws=[],ps=[],cs=[],ms=[];
  DateTime? from,to;
  bool _dateFilterEdited = false;
  bool _defaultPeriodLoaded = false;
  String? type,category,status;
  int? bid,wid,pid,cid,mid;
  String currentType='diesel'; Map<String,String> _cfg={};
  final Map<String, PageController> _reportControllers = {};
  @override void dispose(){for(final controller in _reportControllers.values){controller.dispose();}super.dispose();}
  List<(String,DateTime,DateTime)> _quickRanges(){
    final now=AppClock.now(),today=DateTime(now.year,now.month,now.day);
    return [('اليوم',today,today),('هذا الأسبوع',PeriodRanges.weekStart(today,_cfg['week_start']??'saturday'),today),('هذا الشهر',DateTime(now.year,now.month,1),today),('السنة المالية',PeriodRanges.financialYearStart(today,_cfg['financial_year_start']??'01-01'),today)];
  }
  Future<void> load() async {
    final b=await widget.r.workers(),p=await widget.r.partners(),c=await widget.r.cashboxes(),m=await widget.r.paymentMethods(),cfg=await widget.r.settings();
    IrrigationPeriodSelection? defaultPeriod;
    if (!_defaultPeriodLoaded && !_dateFilterEdited && from == null && to == null) {
      try {
        defaultPeriod = await AutomaticIrrigationPeriod.forRepository(
          widget.r,
          systemType: cfg['system_type'],
        );
      } catch (_) {
        // Existing report filters remain usable if the optional lookup fails.
      }
    }
    if(!mounted)return;
    setState((){
      if (!_defaultPeriodLoaded && !_dateFilterEdited &&
          from == null && to == null && defaultPeriod != null) {
        from = defaultPeriod.from;
        to = defaultPeriod.to;
      }
      _defaultPeriodLoaded = true;
      _cfg=cfg;ws=b;ps=p;cs=c;ms=m;bid=null;wid=null;pid=null;cid=cid??(c.isEmpty?null:c.first['id'] as int?);mid=null;currentType=cfg['system_type']??'diesel';type = currentType;
    });
    final initialKey = widget.initialReportKey;
    if (!_initialReportOpened && initialKey != null && ReportService.titles.containsKey(initialKey)) {
      _initialReportOpened = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) previewR(initialKey);
      });
    }
  }
  bool _initialReportOpened = false;
  @override void initState(){super.initState();load();}
  Future<List<Map<String,Object?>>> _rows(String k)=>widget.r.report(k,from:from,to:to,beneficiaryId:bid,workerId:wid,partnerId:pid,systemType:type,cashboxId:cid,paymentMethodId:mid,category:category,status:status);
  Future<void> previewR(String k) async {
    if (currentType == 'solar' && k == 'diesel_inventory') return;
    if (k == 'time_comparison') {
      if (!mounted) return;
      Navigator.push(context, MaterialPageRoute(builder: (_) => RevenueComparisonsPage(widget.r, autoSelectPeriod: !_dateFilterEdited, initialFrom: from, initialTo: to)));
      return;
    }
    if (k == 'global_financial') {
      if (!mounted) return;
      Navigator.push(context, MaterialPageRoute(builder: (_) => GlobalFinancialReportPage(widget.r, initialFrom: from, initialTo: to)));
      return;
    }
    if (k == 'monthly_financial') {
      if (!mounted) return;
      Navigator.push(context, MaterialPageRoute(builder: (_) => MonthlyFinancialReportPage(widget.r, autoSelectPeriod: !_dateFilterEdited, initialFrom: from, initialTo: to)));
      return;
    }
    if (k == 'cashboxes') {
      if (!mounted) return;
      Navigator.push(context, MaterialPageRoute(builder: (_) => CashboxesTransfersReportPage(widget.r, autoSelectPeriod: !_dateFilterEdited, initialFrom: from, initialTo: to)));
      return;
    }
    if (k == 'debts') {
      if (!mounted) return;
      Navigator.push(context, MaterialPageRoute(builder: (_) => DebtsReportPage(widget.r)));
      return;
    }
    if (k == 'income') {
      if (!mounted) return;
      Navigator.push(context, MaterialPageRoute(builder: (_) => RevenueCollectionsReportPage(widget.r, autoSelectPeriod: !_dateFilterEdited, initialFrom: from, initialTo: to, initialSystemType: type)));
      return;
    }
    if (k == 'diesel_inventory') {
      if (!mounted) return;
      Navigator.push(context, MaterialPageRoute(builder: (_) => InventoryMovementReportPage(widget.r, autoSelectPeriod: !_dateFilterEdited, initialFrom: from, initialTo: to)));
      return;
    }
    if (const ['expenses_diesel','expenses_solar','expenses_combined'].contains(k)) {
      if (!mounted) return;
      final source = k == 'expenses_diesel' ? 'diesel' : k == 'expenses_solar' ? 'solar' : 'all';
      // Expense reports default to the complete stored history. The generic
      // reports dashboard may carry an automatic current-period range, which
      // can hide older expense records and make every summary card appear 0.
      // Preserve a date range only when the user explicitly selected it.
      Navigator.push(context, MaterialPageRoute(builder: (_) => ExpensesDetailedReportPage(
        widget.r, autoSelectPeriod: false,
        initialFrom: _dateFilterEdited ? from : null,
        initialTo: _dateFilterEdited ? to : null,
        initialCategory: category, initialStatus: status,
        initialExpenseSystemType: source, allowSourceSwitch: currentType == 'equivalent_hybrid',
      )));
      return;
    }
    if (k == 'invoices') {
      if (!mounted) return;
      Navigator.push(context, MaterialPageRoute(builder: (_) => InvoicesReportPage(widget.r, autoSelectPeriod: !_dateFilterEdited, initialFrom: from, initialTo: to)));
      return;
    }
    if (k == 'irrigations') {
      if (!mounted) return;
      Navigator.push(context, MaterialPageRoute(builder: (_) => IrrigationDetailedReportPage(widget.r, autoSelectPeriod: !_dateFilterEdited, initialBeneficiaryId: bid, initialFrom: from, initialTo: to, initialSystemType: type)));
      return;
    }
    if (k == 'partner_accounts') {
      if (!mounted) return;
      Navigator.push(context, MaterialPageRoute(builder: (_) => PartnerAccountsReportPage(
        widget.r, autoSelectPeriod: !_dateFilterEdited,
        initialPartnerId: pid,
        initialFrom: from,
        initialTo: to,
        userId: null,
      )));
      return;
    }
    if (k == 'worker_transactions') {
      if (!mounted) return;
      Navigator.push(context, MaterialPageRoute(builder: (_) => WorkerTransactionsOverviewPage(
        widget.r, autoSelectPeriod: !_dateFilterEdited,
        initialWorkerId: null,
        initialFrom: from,
        initialTo: to,
      )));
      return;
    }
    if (k == 'partner_profit_distribution') {
      if (!mounted) return;
      if(currentType=='equivalent_hybrid'){Navigator.push(context,MaterialPageRoute(builder:(_)=>HybridPartnersOverviewReportPage(widget.r,initialFrom:from,initialTo:to)));return;}
      Navigator.push(context, MaterialPageRoute(builder: (_) => PartnerProfitDistributionPage(widget.r, initialFrom: from, initialTo: to)));
      return;
    }
    if (k == 'ledger') {
      if (!mounted) return;
      Navigator.push(context, MaterialPageRoute(builder: (_) => LedgerStatementsPage(
        widget.r, autoSelectPeriod: !_dateFilterEdited,
        initialFrom: from,
        initialTo: to,
      )));
      return;
    }
    if (k == 'system_comparison' && currentType == 'equivalent_hybrid') {
      try {
        final rows = await _rows(k);
        if (!mounted) return;
        Navigator.push(context, MaterialPageRoute(builder: (_) => HybridSystemComparisonReportPage(
          widget.r, rows: rows, from: from, to: to,
        )));
      } catch (e) {
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('تعذر إنشاء التقرير: $e')));
      }
      return;
    }
    if (k == 'activity_overview' && currentType == 'equivalent_hybrid') {
      try {
        final rows = await _rows(k);
        if (!mounted) return;
        Navigator.push(context, MaterialPageRoute(builder: (_) => HybridActivityOverviewReportPage(
          widget.r, rows: rows, from: from, to: to,
        )));
      } catch (e) {
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('تعذر إنشاء التقرير: $e')));
      }
      return;
    }
    try {
      final rows = await _rows(k);
      if (!mounted) return;
      Navigator.push(context, MaterialPageRoute(builder: (_) => ReportPreviewPage(widget.r, keyName: k, rows: rows, filters: '${from ?? ''} ${to ?? ''}', from: from, to: to, beneficiaryId: bid, workerId: wid, partnerId: pid, cashboxId: cid, paymentMethodId: mid, paymentMethods: ms, systemType: type, category: category, status: status)));
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('تعذر إنشاء التقرير: $e')));
    }
  }
  Future<void> printR(String k) async {try{if(const ['expenses_diesel','expenses_solar','expenses_combined'].contains(k)){final source=k=='expenses_diesel'?'diesel':k=='expenses_solar'?'solar':'all';final title=source=='diesel'?'تقرير مصروفات تشغيل الديزل':source=='solar'?'تقرير مصروفات المنظومة الشمسية':'تقرير مصروفات التشغيل مجتمعة';await ReportService(widget.r).printPdf('expenses',from:from,to:to,category:category,status:status,expenseSystemType:source,reportTitleOverride:title,fileNameOverride:title);return;}if(k=='invoices'){final invoiceRows=await widget.r.report('invoices',from:from,to:to,systemType:'all');if(!mounted)return;await ReportService(widget.r).printInvoicesPdf(rows:invoiceRows,from:from,to:to);return;}if(k=='global_financial'){if(!mounted)return;final data=await GlobalFinancialReportService(widget.r).load(from:from,to:to);await GlobalFinancialReportService(widget.r).pdf(data);return;}final rows = await _rows(k);if(!mounted)return;await ReportService(widget.r).printPdf(k,from:from,to:to,beneficiaryId:bid,workerId:wid,partnerId:pid,systemType:type,cashboxId:cid,paymentMethodId:mid,category:category,status:status,sourceRows:rows);}catch(e){if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text('$e')));}}
  Widget sel<T>(String label,T? v,List<DropdownMenuItem<T>> items,ValueChanged<T?> f)=>SizedBox(width:205,child:DropdownButtonFormField<T>(initialValue:v,items:items,onChanged:f,decoration:InputDecoration(labelText:label,filled:true,fillColor:_reportSurface,border:OutlineInputBorder(borderRadius:BorderRadius.circular(14),borderSide:BorderSide.none))));
  IconData _icon(String k)=>switch(k){'invoices'=>Icons.receipt_long_rounded,'irrigations'=>Icons.water_drop_rounded,'payment_log'=>Icons.payments_rounded,'expenses'=>Icons.receipt_long_rounded,'journal'=>Icons.menu_book_rounded,'ledger'=>Icons.account_balance_rounded,'worker_transactions'=>Icons.engineering_rounded,'partner_accounts'=>Icons.groups_rounded,'beneficiary_statement'=>Icons.person_pin_rounded,'monthly_financial'=>Icons.insights_rounded,'cashboxes'=>Icons.account_balance_wallet_rounded,_=>Icons.analytics_rounded};
  String _group(String k)=>switch(k){
    'invoices'||'irrigations'||'time_comparison'||'income'||'monthly_financial'||'global_financial'||'revenue_comparison'||'system_comparison'=>'السقايات والإيرادات',
    'expenses_diesel'||'expenses_solar'||'expenses_combined'||'cashboxes'||'payment_methods'||'payment_log'||'oil_status'||'diesel_inventory'=>'المالية والحركة',
    'beneficiary_statement'||'beneficiary_detailed'||'beneficiary_stats'||'beneficiary_list'||'needy'||'debts'=>'كشوف الحساب',
    'journal'||'ledger'=>'دفتر الأستاذ',
    'worker_transactions'||'partner_accounts'||'partner_profit_distribution'||'queue_bookings'||'activity_overview'=>'التشغيل والمتابعة',
    _=>'التشغيل والمتابعة',
  };
  String _description(String k)=>switch(k){
    'invoices'=>'فواتير السقايات بجدول مرتب وملخص إجمالي ومعاينة وطباعة ومشاركة PDF',
    'irrigations'=>'تفاصيل كل سقاية ومدتها ومبلغها والمدفوع منها',
    'time_comparison'=>'مقارنة الدقائق والعمليات بين الأشهر والمنظومات',
    'monthly_financial'=>'الدخل والمصروفات شهرياً بصورة مختصرة',
    'global_financial'=>'إيراد السقايات والقبوضات والمصروفات وأرصدة المستفيدين وحصص الشركاء',
    'income'=>'مصادر الدخل حسب نوع المنظومة',
    'payment_methods'=>'إجمالي الاستخدام لكل طريقة دفع',
    'payment_log'=>'سجل عمليات القبض والصرف مع الطرف وطريقة الدفع والصندوق والتاريخ، وفلاتر الفترة وطريقة الدفع والصندوق',
    'expenses_diesel'=>'مصروفات مضخة الديزل فقط، مع معاينة مستقلة وPDF مخصص',
    'expenses_solar'=>'مصروفات المنظومة الشمسية فقط، مع معاينة مستقلة وPDF مخصص',
    'expenses_combined'=>'مصروفات الديزل والشمس معًا (للمحطة الهجينة) مع معاينة وPDF',
    'cashboxes'=>'الوارد والمنصرف والرصيد الحالي لكل صندوق',
    'queue_bookings'=>'حالة الطابور وطلبات الحجز',
    'beneficiary_statement'=>'كشف له وعليه للمستفيد مع الرصيد الجاري',
    'beneficiary_detailed'=>'تفاصيل حركات المستفيد والسقايات والدفعات',
    'beneficiary_stats'=>'عدد السقايات والدقائق والإجمالي لكل مستفيد',
    'needy'=>'المستفيدون المحتاجون وأرصدتهم الحالية',
    'diesel_inventory'=>'إضافة الديزل وتسليمه واستهلاكه وحركة الرصيد',
    'activity_overview'=>'ملخص العمليات والدقائق والإيرادات',
    'oil_status'=>'إجمالي استهلاك الزيت والشحم',
    'debts'=>'ترتيب أرصدة المستفيدين من الأعلى إلى الأقل',
    'beneficiary_list'=>'قائمة المستفيدين وبيانات التواصل',
    'revenue_comparison'=>'مقارنة الإيرادات بين الأشهر والمنظومات',
    'system_comparison'=>'مقارنة أداء منظومات الري وتكلفة الديزل',
    'journal'=>'قيود اليومية مع الحسابات والمرجع',
    'ledger'=>'دفتر الأستاذ وحركة الرصيد لكل قيد',
    'worker_transactions'=>'كشف العامل من دفتر الأستاذ: له وعليه',
    'partner_accounts'=>'كشف الشريك من دفتر الأستاذ: له وعليه',
    'partner_profit_distribution'=>'صافي الربح بعد المصروفات والعمال وتوزيعه على الشركاء',
    _=>'معاينة البيانات والفلاتر والطباعة',
  };
  bool _allowedReport(String k) {
    if (k == 'diesel_inventory') return const ['diesel','equivalent_hybrid'].contains(currentType);
    if (k == 'expenses_diesel') return const ['diesel','equivalent_hybrid'].contains(currentType);
    if (k == 'expenses_solar') return const ['solar','equivalent_hybrid'].contains(currentType);
    if (k == 'expenses_combined') return currentType == 'equivalent_hybrid';
    return currentType == 'diesel' || k != 'oil_status';
  }
  Widget _reportCard(String k){final title=ReportService.titles[k]??'تقرير';return Container(padding:EdgeInsets.all(18),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(22),border:Border.all(color:_reportLine),boxShadow:[BoxShadow(color:_reportOlive.withValues(alpha: .08),blurRadius:18,offset:Offset(0,7))]),child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Row(children:[Container(width:44,height:44,decoration:BoxDecoration(color:_reportCream,borderRadius:BorderRadius.circular(14)),child:Icon(_icon(k),color:_reportOliveDark)),SizedBox(width:12),Expanded(child:Text(title,softWrap:true,style:TextStyle(fontWeight:FontWeight.w900,fontSize:16,color:_reportInk))),Icon(Icons.swipe_rounded,size:20,color:_reportOlive)]),SizedBox(height:14),Expanded(child:Align(alignment:Alignment.topRight,child:Text(_description(k),softWrap:true,style:TextStyle(color:_reportInk.withValues(alpha: .72),fontSize:13,height:1.5)))),SizedBox(height:10),Row(children:[Expanded(child:OutlinedButton.icon(onPressed:()=>previewR(k),style:OutlinedButton.styleFrom(foregroundColor:_reportOliveDark,side:BorderSide(color:_reportLine),shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(12))),icon:Icon(Icons.visibility_outlined,size:18),label:Text('معاينة كاملة'))),SizedBox(width:10),ReportPdfLongPress(
  enabled: true,
  onLongPress: () => ReportPdfPreviewService.shareOnLongPress(() => printR(k)),
  child: FilledButton.tonalIcon(onPressed:()=>printR(k),style:FilledButton.styleFrom(foregroundColor:_reportOliveDark,shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(12))),icon:Icon(Icons.print_rounded,size:18),label:Text('PDF')),
)])]));}
  @override Widget build(BuildContext c)=>Directionality(textDirection:TextDirection.rtl,child:Scaffold(backgroundColor:_reportCream,appBar:AppBar(backgroundColor:_reportCream,elevation:0,foregroundColor:_reportInk,title:Text('مركز التقارير',style:TextStyle(fontWeight:FontWeight.w900)),actions:[Padding(padding:EdgeInsetsDirectional.only(end:16),child:IconButton(onPressed:load,icon:Icon(Icons.refresh_rounded)))]),body:ListView(padding:EdgeInsets.fromLTRB(18,4,18,32),children:[Container(padding:EdgeInsets.all(22),decoration:BoxDecoration(gradient:LinearGradient(colors:[_reportOliveDark,_reportOlive]),borderRadius:BorderRadius.circular(28)),child:Row(children:[Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text('تقاريرك المالية والتشغيلية',style:TextStyle(color:Colors.white.withValues(alpha: .72),fontSize:13)),SizedBox(height:7),Text('كل الأرقام في نظرة واضحة',style:TextStyle(color:Colors.white,fontWeight:FontWeight.w900,fontSize:23)),SizedBox(height:10),Text('اختر فترة ثم افتح التقرير أو اطبعه PDF',style:TextStyle(color:Colors.white.withValues(alpha: .78),fontSize:12))]),),Container(width:68,height:68,decoration:BoxDecoration(color:_reportSurface.withValues(alpha: .15),shape:BoxShape.circle),child:Icon(Icons.insights_rounded,color:Colors.white,size:35))])),SizedBox(height:16),Container(padding:EdgeInsets.all(15),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(22),border:Border.all(color:_reportLine)),child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Row(children:[Icon(Icons.tune_rounded,color:_reportOliveDark),SizedBox(width:8),Text('نطاق التقرير',style:TextStyle(fontWeight:FontWeight.w900,fontSize:16)),Spacer(),TextButton(onPressed:()=>setState((){_dateFilterEdited=true;from=null;to=null;bid=null;wid=pid=cid=mid=null;category=status=null;type = currentType;}),child:Text('مسح الكل'))]),SizedBox(height:10),Wrap(spacing:8,runSpacing:8,children:[for(final qr in _quickRanges())ChoiceChip(label:Text(qr.$1),selected:from==qr.$2&&to==qr.$3,onSelected:(_)=>setState((){_dateFilterEdited=true;from=qr.$2;to=qr.$3;}),selectedColor:_reportOliveDark, labelStyle:TextStyle(color:from==qr.$2&&to==qr.$3?Colors.white:_reportInk)),OutlinedButton.icon(onPressed:()async{final value=await showDatePicker(context:context,firstDate:DateTime(2020),lastDate:DateTime(2100),initialDate:from??AppClock.now(),locale:Locale('ar'));if(value!=null&&mounted)setState((){_dateFilterEdited=true;from=value;});},icon:Icon(Icons.calendar_today_rounded,size:16),label:Text(from==null?'من تاريخ':'من ${from!.year}/${from!.month}/${from!.day}')),OutlinedButton.icon(onPressed:()async{final value=await showDatePicker(context:context,firstDate:DateTime(2020),lastDate:DateTime(2100),initialDate:to??AppClock.now(),locale:Locale('ar'));if(value!=null&&mounted)setState((){_dateFilterEdited=true;to=value;});},icon:Icon(Icons.event_rounded,size:16),label:Text(to==null?'إلى تاريخ':'إلى ${to!.year}/${to!.month}/${to!.day}'))]),SizedBox(height:12),Wrap(spacing:8,runSpacing:8,children:[sel<int>('الصندوق',cid,[DropdownMenuItem(value:null,child:Text('كل الصناديق')),for(final x in cs)DropdownMenuItem(value:x['id'] as int,child:Text('${x['name']}'))],(v)=>setState(()=>cid=v))])])),SizedBox(height:22),for(final group in ['السقايات والإيرادات','المالية والحركة','كشوف الحساب','دفتر الأستاذ','التشغيل والمتابعة']) _reportGroup(group)])));
  Widget _reportGroup(String group){final items=ReportsPage.keys.where((k)=>_group(k)==group&&_allowedReport(k)).toList();return Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Row(children:[Container(width:6,height:24,decoration:BoxDecoration(color:_reportOliveDark,borderRadius:BorderRadius.circular(5))),SizedBox(width:9),Expanded(child:Text(group,style:TextStyle(fontSize:19,fontWeight:FontWeight.w900,color:_reportInk))),Text('${items.length} تقارير',style:TextStyle(color:_reportInk.withValues(alpha: .5),fontSize:12))]),SizedBox(height:11),if(items.isNotEmpty)SizedBox(height:228,child:PageView.builder(scrollDirection:Axis.horizontal,physics:PageScrollPhysics(),padEnds:true,itemCount:items.length,controller:(_reportControllers[group]??=PageController(viewportFraction:.91)),itemBuilder:(context,index)=>Padding(padding:EdgeInsetsDirectional.only(end:10,bottom:4),child:_reportCard(items[index])))),if(items.length>1)Padding(padding:EdgeInsets.only(top:7),child:Center(child:Text('اسحب أفقيًا لاستعراض البطاقات • ${items.length} تقارير',style:TextStyle(color:_reportInk.withValues(alpha:.55),fontSize:11)))),SizedBox(height:25)]);}
}

String? reportFieldArabic(String key) => {
  'id': 'الرقم',
  'date': 'التاريخ',
  'start_datetime': 'بداية السقي',
  'end_datetime': 'نهاية السقي',
  'minutes': 'المدة بالدقائق',
  'system_type': 'نوع المنظومة',
  'total_amount': 'الإجمالي',
  'paid_amount': 'المدفوع',
  'remaining': 'حالة الرصيد',
  'beneficiary_name': 'المستفيد',
  'party_name': 'الجهة',
  'cloud_status': 'حالة خصم الغيم',
  'worker_name': 'العامل',
  'partner_name': 'الشريك',
  'cashbox_name': 'الصندوق',
  'method_name': 'طريقة الدفع',
  'account_name': 'الحساب',
  'account_code': null,
  'debit': 'عليه',
  'credit': 'له',
  'lah': 'له',
  'alayh': 'عليه',
  'amount': 'المبلغ',
  'liters': 'اللترات',
  'kind': 'نوع الحركة',
  'status': 'الحالة',
  'notes': 'ملاحظات',
  'description': 'البيان',
  'ownership_percentage': 'نسبة الملكية',
  'shares_count': 'عدد الحصص',
  'opening_balance': 'الرصيد الافتتاحي',
  'carried_balance': 'الرصيد المرحل',
  'balance': 'حالة الرصيد',
  'water_amount': 'قيمة المياه',
  'diesel_amount': 'قيمة الديزل',
  'cloud_minutes': 'دقائق الغيم',
  'chargeable_minutes': 'الدقائق المحاسبية',
  'category': 'التصنيف',
  'title': 'العنوان',
  'phone': 'الهاتف',
  'name': 'الاسم',
  'reference_number': 'رقم المرجع',
  'created_at': 'تاريخ الإنشاء',
  'updated_at': 'تاريخ التحديث',
  'position': 'الدور',
  'scheduled_start': 'بداية الموعد',
  'scheduled_end': 'نهاية الموعد',
  'payment_method_id': 'طريقة الدفع',
  'cashbox_id': 'الصندوق',
  'beneficiary_id': 'المستفيد',
  'worker_id': 'العامل',
  'partner_id': 'الشريك',
  'journal_id': 'رقم القيد',
  'journal_entry_id': 'رقم القيد',
  'ownership_mode': 'طريقة الملكية',
}[key];
String reportValueArabic(String key, Object? value) {
  if (value == null) return '-';
  if (key == 'system_type') return systemName('$value');
  if (key == 'status') return statusName(value);
  if (key == 'kind') return movementName('$value');
  if (key == 'ownership_mode') {
    return value == 'percentage' ? 'نسبة ملكية' : 'عدد حصص';
  }
  return '$value';
}

class ReportPreviewPage extends StatefulWidget {
  final StationRepository r; final String keyName; final List<Map<String,Object?>> rows; final String filters;
  final DateTime? from,to; final int? beneficiaryId,workerId,partnerId,cashboxId,paymentMethodId; final List<Map<String,Object?>> paymentMethods; final String? systemType,category,status;
  const ReportPreviewPage(this.r,{required this.keyName,required this.rows,required this.filters,this.from,this.to,this.beneficiaryId,this.workerId,this.partnerId,this.cashboxId,this.paymentMethodId,this.paymentMethods=const [],this.systemType,this.category,this.status,super.key});
  @override State<ReportPreviewPage> createState()=>_ReportPreviewPageState();
}

class _ReportPreviewPageState extends State<ReportPreviewPage> {
  String search = '';
  late List<Map<String,Object?>> _rows;
  int? _selectedPaymentMethodId;
  String? _selectedQueueBookingStatus;
  @override void initState(){super.initState();_rows=List<Map<String,Object?>>.from(widget.rows);_selectedPaymentMethodId=widget.paymentMethodId;_selectedQueueBookingStatus=widget.status;}
  bool get _hasPaymentMethodFilter => widget.keyName == 'payment_methods';
  bool get _hasQueueBookingStatusFilter => widget.keyName == 'queue_bookings';
  List<String> get _queueBookingStatuses => _rows.map((row)=>row['status']?.toString()).whereType<String>().where((value)=>value.isNotEmpty).toSet().toList()..sort();
  Future<void> _applyQueueBookingStatus(String? value) async {
    setState(()=>_selectedQueueBookingStatus=value);
    try {
      final result=await widget.r.report(widget.keyName,from:widget.from,to:widget.to,beneficiaryId:widget.beneficiaryId,workerId:widget.workerId,partnerId:widget.partnerId,systemType:widget.systemType,cashboxId:widget.cashboxId,paymentMethodId:widget.paymentMethodId,category:widget.category,status:value);
      if(mounted)setState(()=>_rows=result);
    } catch(e) {
      if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text('تعذر تطبيق فلتر الطابور والحجز: ${friendlyError(e)}')));
    }
  }
  Future<void> _applyPaymentMethod(int? id) async {
    setState(()=>_selectedPaymentMethodId=id);
    try {
      final result=await widget.r.report(widget.keyName,from:widget.from,to:widget.to,beneficiaryId:widget.beneficiaryId,workerId:widget.workerId,partnerId:widget.partnerId,systemType:widget.systemType,cashboxId:widget.cashboxId,paymentMethodId:id,category:widget.category,status:widget.status);
      if(mounted)setState(()=>_rows=result);
    } catch(e) {
      if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text('تعذر تطبيق فلتر طريقة الدفع: ${friendlyError(e)}')));
    }
  }
  bool get _hasBeneficiarySearch => const {'beneficiary_statement','beneficiary_detailed','beneficiary_stats','needy','beneficiary_list'}.contains(widget.keyName);
  List<Map<String,Object?>> get visibleRows {
    final q = search.trim().toLowerCase();
    if (q.isEmpty || !_hasBeneficiarySearch) return _rows;
    return _rows.where((row) => '${row['beneficiary_name'] ?? row['party_name'] ?? row['name'] ?? row['recipient_name'] ?? ''}'.toLowerCase().contains(q)).toList();
  }
  String _title()=>ReportService.titles[widget.keyName]??'تقرير';
  Color _valueColor(String k,Object? v){if(k=='lah'||k=='credit')return _reportGreen;if(k=='alayh'||k=='debit')return _reportOrange;return _reportInk;}
  String _value(String k, Object? v) {
    if (v == null) return '-';
    if (k == 'date' || k.endsWith('_datetime')) {
      final raw = '$v';
      final d = DateTime.tryParse(raw);
      if (d != null) {
        // Only the private partner statement changes its previous presentation:
        // preserve the actual clock when the saved row contains a timestamp.
        final partnerTimestamp = widget.keyName == 'partner_accounts' &&
            (raw.contains('T') || raw.contains(':'));
        return DateFormat(
          partnerTimestamp ? 'yyyy/MM/dd HH:mm' : 'yyyy/MM/dd',
        ).format(d);
      }
    }
    if (k == 'system_type') return systemName('$v');
    if (k == 'status') return statusName(v);
    if (k == 'kind') return movementName('$v');
    if (k == 'ownership_mode') return v == 'percentage' ? 'نسبة ملكية' : 'عدد حصص';
    return '$v';
  }
  List<MapEntry<String,Object?>> _visible(Map<String,Object?> row)=>row.entries.where((e)=>reportFieldArabic(e.key)!=null&&e.key!='id'&&e.key!='created_at'&&e.key!='updated_at'&&e.key!='journal_entry_id').toList();
  Widget _metric(String label, String value, IconData icon, Color color) =>
      Expanded(
        child: Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: _reportSurface,
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: _reportLine),
          ),
          child: Row(
            children: [
              Container(
                width: 38,
                height: 38,
                decoration: BoxDecoration(
                  color: color.withValues(alpha: .12),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Icon(icon, color: color, size: 20),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(label, style: TextStyle(color: _reportInk.withValues(alpha: .55), fontSize: 11)),
                    const SizedBox(height: 3),
                    Text(value, style: TextStyle(fontWeight: FontWeight.w900, color: _reportInk, fontSize: 16)),
                  ],
                ),
              ),
            ],
          ),
        ),
      );
  Widget _rowCard(Map<String,Object?> row,int index){
    if (widget.keyName == 'beneficiary_statement' && widget.beneficiaryId != null) {
      return BeneficiaryStatementCard(row: row);
    }
    final entries=_visible(row);
    return Container(
      margin:const EdgeInsetsDirectional.only(start:5,end:5,bottom:8),
      padding:const EdgeInsets.all(15),
      decoration:BoxDecoration(
        color:_reportSurface,
        borderRadius:BorderRadius.circular(20),
        border:Border.all(color:_reportLine),
        boxShadow:[BoxShadow(color:_reportOlive.withValues(alpha:.05),blurRadius:12,offset:Offset(0,4))],
      ),
      child:SingleChildScrollView(
        child:Column(
          crossAxisAlignment:CrossAxisAlignment.stretch,
          children:[
            Row(children:[
              Container(width:30,height:30,decoration:BoxDecoration(color:_reportCream,borderRadius:BorderRadius.circular(10)),child:Center(child:Text('${index+1}',style:TextStyle(color:_reportOliveDark,fontWeight:FontWeight.w900)))),
              const SizedBox(width:10),
              Expanded(child:Text(
                _value(entries.isNotEmpty?entries.first.key:'description', entries.isNotEmpty?entries.first.value:null),
                textDirection: widget.keyName == 'partner_accounts' &&
                        entries.isNotEmpty &&
                        (entries.first.key == 'date' || entries.first.key.endsWith('_datetime'))
                    ? TextDirection.ltr
                    : null,
                softWrap:true,
                style:TextStyle(fontWeight:FontWeight.w800,color:_reportInk),
              )),
              if(row['lah']!=null&&((row['lah'] as num?)?.abs()??0)>0)_badge('له','${row['lah']}',_reportGreen),
              if(row['alayh']!=null&&((row['alayh'] as num?)?.abs()??0)>0)_badge('عليه','${row['alayh']}',_reportOrange),
            ]),
            const SizedBox(height:12),
            Wrap(
              spacing:14,
              runSpacing:12,
              children:[
                for(final e in entries.skip(1))
                  SizedBox(
                    width:145,
                    child:Column(
                      crossAxisAlignment:CrossAxisAlignment.start,
                      mainAxisSize:MainAxisSize.min,
                      children:[
                        Text(reportFieldArabic(e.key)??e.key,softWrap:true,style:TextStyle(color:_reportInk.withValues(alpha:.55),fontSize:10)),
                        const SizedBox(height:3),
                        Text(
                          _value(e.key,e.value),
                          textDirection: widget.keyName == 'partner_accounts' &&
                                  (e.key == 'date' || e.key.endsWith('_datetime'))
                              ? TextDirection.ltr
                              : null,
                          softWrap:true,
                          style:TextStyle(color:_valueColor(e.key,e.value),fontWeight:FontWeight.w700,fontSize:12,height:1.35),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
  Widget _badge(String label,String value,Color color)=>Container(margin:const EdgeInsetsDirectional.only(start:5),padding:const EdgeInsets.symmetric(horizontal:9,vertical:5),decoration:BoxDecoration(color:color.withValues(alpha: .12),borderRadius:BorderRadius.circular(9)),child:Text('$label $value',style:TextStyle(color:color,fontSize:11,fontWeight:FontWeight.w900)));
  Future<void> _printReport() async {
    try {
      if (widget.keyName != 'beneficiary_statement') {
        await ReportService(widget.r).printPdf(
          widget.keyName,
          from: widget.from,
          to: widget.to,
          beneficiaryId: widget.beneficiaryId,
          workerId: widget.workerId,
          partnerId: widget.partnerId,
          cashboxId: widget.cashboxId,
          paymentMethodId: _selectedPaymentMethodId,
          systemType: widget.systemType,
          category: widget.category,
          status: _hasQueueBookingStatusFilter
              ? _selectedQueueBookingStatus
              : widget.status,
          sourceRows: visibleRows,
        );
        return;
      }

      final settings = await widget.r.settings();
      var beneficiaryName = search.trim();
      if (widget.beneficiaryId != null) {
        final person = await widget.r.db.rawQuery(
          'SELECT name FROM beneficiaries WHERE id=? LIMIT 1',
          [widget.beneficiaryId],
        );
        if (person.isNotEmpty) {
          beneficiaryName = '${person.first['name'] ?? ''}'.trim();
        }
      }
      if (beneficiaryName.isEmpty) beneficiaryName = 'جميع المستفيدين';

      final reportRows = visibleRows;
      num amountOf(Map<String, Object?> row, String key) {
        final value = row[key];
        if (value is num) return value;
        return num.tryParse('${value ?? ''}') ?? 0;
      }

      String amountText(num value) => NumberFormat('#,##0.##').format(value);
      String dateText(DateTime? value) =>
          value == null ? 'غير محدد' : DateFormat('yyyy/MM/dd').format(value);
      String cellDate(Object? value) {
        final parsed = DateTime.tryParse('${value ?? ''}');
        return parsed == null ? '${value ?? ''}' : DateFormat('yyyy/MM/dd').format(parsed);
      }

      final totalLah = reportRows.fold<num>(
        0,
        (sum, row) => sum + amountOf(row, 'lah'),
      );
      final totalAlayh = reportRows.fold<num>(
        0,
        (sum, row) => sum + amountOf(row, 'alayh'),
      );
      final totalMinutes = reportRows.fold<num>(
        0,
        (sum, row) => sum + amountOf(row, 'minutes'),
      );
      final dieselStatement = DieselReportColumns.dieselOnly(reportRows, settings['system_type'] ?? 'diesel');
      final totalFuel = reportRows.fold<num>(0, (sum, row) => sum + amountOf(row, 'diesel_consumption_liters'));
      final totalCloud = reportRows.fold<num>(
        0,
        (sum, row) => sum + amountOf(row, 'cloud_minutes'),
      );
      final totalValue = reportRows.fold<num>(
        0,
        (sum, row) => sum + amountOf(row, 'total_amount'),
      );
      final totalPaid = reportRows.fold<num>(
        0,
        (sum, row) => sum + amountOf(row, 'paid_amount'),
      );
      final endingBalance = BeneficiaryStatementTotals.closingBalance(
        reportRows,
        collective: widget.beneficiaryId == null,
      );
      final now = AppClock.now();
      final tableRows = reportRows.map((row) => <String>[
        cellDate(row['date']),
        '${row['description'] ?? ''}',
        amountText(amountOf(row, 'lah')),
        amountText(amountOf(row, 'alayh')),
        row['balance'] == null ? '' : amountText(amountOf(row, 'balance')),
      ]).toList();

      await OfficialReportTemplate.preview(
        rightHeader1: settings['station_name'] ?? 'منظومة السقاية',
        rightHeader2: settings['organization_name'] ?? 'الإدارة المالية',
        rightHeader3: 'نظام إدارة السقاية',
        date: DateFormat('yyyy/MM/dd').format(now),
        refNumber: 'BEN-${DateFormat('yyMMdd-HHmm').format(now)}',
        attachments: 'الفترة: ${dateText(widget.from)} إلى ${dateText(widget.to)}',
        reportTitle: 'كشف حساب المستفيد: $beneficiaryName',
        summaryBoxes: [
          StatBoxData(number: '1', title: 'إجمالي عدد السقايات', value: amountText(reportRows.length)),
          StatBoxData(number: '2', title: 'إجمالي الدقائق', value: amountText(totalMinutes)),
          StatBoxData(number: '3', title: dieselStatement ? 'استهلاك الديزل (لتر)' : 'إجمالي الغيم', value: dieselStatement ? DieselQuantity.format(totalFuel) : amountText(totalCloud)),
          StatBoxData(number: '4', title: 'إجمالي القيمة', value: amountText(totalValue), isBlueTint: true),
          StatBoxData(number: '5', title: 'إجمالي المدفوع', value: amountText(totalPaid)),
          StatBoxData(number: '6', title: 'إجمالي له أو عليه', value: 'له ${amountText(totalLah)} / عليه ${amountText(totalAlayh)}', isLarge: true),
        ],
        columns: const ['التاريخ', 'البيان', 'له', 'عليه', 'الرصيد التراكمي'],
        rows: tableRows,
        footerTotalRow: [
          'الإجمالي',
          '',
          amountText(totalLah),
          amountText(totalAlayh),
          amountText(endingBalance),
        ],
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('تعذرت طباعة التقرير: ${friendlyError(e)}')),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final net = widget.keyName == 'beneficiary_statement'
        ? '${BeneficiaryStatementTotals.closingBalance(
            visibleRows,
            collective: widget.beneficiaryId == null,
          )}'
        : (visibleRows.isEmpty ? '-' : '${visibleRows.last['balance'] ?? '-'}');
    return Directionality(textDirection:TextDirection.rtl,child:Scaffold(backgroundColor:_reportCream,appBar:AppBar(backgroundColor:_reportCream,elevation:0,foregroundColor:_reportInk,title:Text(_title(),style:TextStyle(fontWeight:FontWeight.w900)),actions:[Padding(padding:EdgeInsetsDirectional.only(end:12),child:ReportPdfLongPress(
  onLongPress: () => ReportPdfPreviewService.shareOnLongPress(_printReport),
  child: FilledButton.icon(style:FilledButton.styleFrom(backgroundColor:_reportOliveDark,foregroundColor:Colors.white,shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(14))),onPressed:_printReport,icon:Icon(Icons.print_rounded),label:Text('PDF')),
))]),body:ListView(padding:EdgeInsets.fromLTRB(18,4,18,30),children:[Container(padding:EdgeInsets.all(21),decoration:BoxDecoration(gradient:LinearGradient(colors:[_reportOliveDark,_reportOlive]),borderRadius:BorderRadius.circular(26)),child:Row(children:[Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text('لوحة التقرير',style:TextStyle(color:Colors.white.withValues(alpha: .72),fontSize:12)),SizedBox(height:6),Text(_title(),style:TextStyle(color:Colors.white,fontSize:22,fontWeight:FontWeight.w900)),SizedBox(height:6),Text(widget.filters.trim().isEmpty?'كل الفترات':widget.filters,style:TextStyle(color:Colors.white.withValues(alpha: .8),fontSize:11))]),),Icon(Icons.assessment_rounded,color:Colors.white,size:48)])),SizedBox(height:14),if(_hasBeneficiarySearch) ...[
  const SizedBox(height:14),
  TextField(
    onChanged:(value)=>setState(()=>search=value),
    decoration:const InputDecoration(
      labelText:'اكتب اسم المستفيد للبحث',
      hintText:'اكتب الاسم لتصفية نتائج المعاينة',
      prefixIcon:Icon(Icons.person_search_rounded),
      border:OutlineInputBorder(),
    ),
  ),
],
SizedBox(height:14),if(_hasPaymentMethodFilter) Padding(padding:EdgeInsets.only(bottom:14),child:DropdownButtonFormField<int>(initialValue:_selectedPaymentMethodId,items:[DropdownMenuItem<int>(value:null,child:Text('كل طرق الدفع')),for(final method in widget.paymentMethods)DropdownMenuItem<int>(value:method['id'] as int,child:Text('${method['name']}'))],onChanged:_applyPaymentMethod,decoration:InputDecoration(labelText:'طريقة الدفع',border:OutlineInputBorder(),prefixIcon:Icon(Icons.payments_rounded)))),if(_hasQueueBookingStatusFilter) Padding(padding:EdgeInsets.only(bottom:14),child:DropdownButtonFormField<String>(initialValue:_selectedQueueBookingStatus,items:[DropdownMenuItem<String>(value:null,child:Text('كل حالات الطابور والحجز')),for(final value in _queueBookingStatuses)DropdownMenuItem<String>(value:value,child:Text(statusName(value)))],onChanged:_applyQueueBookingStatus,decoration:InputDecoration(labelText:'حالة الطابور والحجز',border:OutlineInputBorder(),prefixIcon:Icon(Icons.event_available_rounded)))),Row(children:[_metric('عدد السجلات','${visibleRows.length}',Icons.view_list_rounded,_reportOliveDark),SizedBox(width:10),_metric(widget.keyName == 'beneficiary_statement' && widget.beneficiaryId == null ? 'إجمالي الرصيد الختامي' : 'آخر رصيد',net,Icons.account_balance_wallet_rounded,net.startsWith('-')?_reportOrange:_reportGreen)]),SizedBox(height:16),if(visibleRows.isEmpty)Container(padding:EdgeInsets.all(35),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(22)),child:Column(children:[Icon(Icons.inbox_rounded,size:44,color:_reportOlive),SizedBox(height:10),Text('لا توجد بيانات مطابقة للفلاتر المحددة',style:TextStyle(fontWeight:FontWeight.w700))]))else ...[
  Row(
    children: [
      Icon(Icons.view_agenda_rounded, color: _reportOliveDark),
      const SizedBox(width: 8),
      Expanded(
        key: null,
        child: Text(
          'تفاصيل السجلات',
          style: TextStyle(
            color: _reportInk,
            fontWeight: FontWeight.w900,
            fontSize: 16,
          ),
        ),
      ),
      Text(
        'عرض ${visibleRows.take(200).length} من ${visibleRows.length}',
        style: TextStyle(
          color: _reportInk.withValues(alpha: .6),
          fontSize: 11,
        ),
      ),
    ],
  ),
  const SizedBox(height: 10),
  ListView.builder(
    shrinkWrap: true,
    physics: const NeverScrollableScrollPhysics(),
    itemCount: visibleRows.take(200).length,
    itemBuilder: (context, index) => _rowCard(visibleRows[index], index),
  ),
  if (visibleRows.length > 200)
    Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Center(
        child: Text(
          'تم تحديد أول 200 سجل للمعاينة لتخفيف الحمل؛ استخدم البحث لتضييق النتائج.',
          textAlign: TextAlign.center,
          style: TextStyle(
            color: _reportInk.withValues(alpha: .55),
            fontSize: 11,
          ),
        ),
      ),
    ),
]])));}
}

/// Resolve a display-only default before the initial report load.
/// Explicitly supplied periods and date choices made while the async check
/// runs always win. Report calculations and record queries are unchanged.
Future<void> _initializeAutomaticReportRange({
  required StationRepository repository,
  required DateTime? initialFrom,
  required DateTime? initialTo,
  required bool Function() stillMounted,
  required bool Function() maySetDefault,
  required void Function(IrrigationPeriodSelection) apply,
  required Future<void> Function() load,
  String? systemType,
  bool enableAutomatic = true,
}) async {
  if (enableAutomatic && initialFrom == null && initialTo == null) {
    try {
      final period = await AutomaticIrrigationPeriod.forRepository(
        repository,
        systemType: systemType,
      );
      if (!stillMounted()) return;
      if (maySetDefault()) apply(period);
    } catch (_) {
      // Preserve previous report behavior if the optional date probe fails.
    }
  }
  if (stillMounted()) await load();
}

class RevenueComparisonsPage extends StatefulWidget {
  final StationRepository r;
  final bool autoSelectPeriod;final DateTime? initialFrom,initialTo;
  const RevenueComparisonsPage(this.r,{this.initialFrom,this.initialTo,this.autoSelectPeriod = true, super.key});
  @override State<RevenueComparisonsPage> createState()=>_RevenueComparisonsState();
}
class _RevenueComparisonsState extends State<RevenueComparisonsPage>{
  List<Map<String,Object?>> rows=[];DateTime? from,to;bool loading=true;String? error;
  @override void initState(){
    super.initState();
    from=widget.initialFrom;
    to=widget.initialTo;
    
    
    
    _initializeAutomaticReportRange(
      repository: widget.r,
      enableAutomatic: widget.autoSelectPeriod,
      initialFrom: widget.initialFrom,
      initialTo: widget.initialTo,
      stillMounted: () => mounted,
      maySetDefault: () => from == null && to == null,
      apply: (period) => setState(() { from=period.from; to=period.to; }),
      load: _load,
      systemType: null,
    );
  }
  Future<void> _load()async{if(mounted)setState((){loading=true;error=null;});try{final x=await widget.r.report('time_comparison',from:from,to:to,systemType:'all');if(mounted)setState((){rows=x;loading=false;});}catch(e){if(mounted)setState((){error=friendlyError(e);loading=false;});}}
  Future<void> _pick(bool start)async{final d=await showDatePicker(context:context,firstDate:DateTime(2020),lastDate:DateTime(2100),initialDate:(start?from:to)??AppClock.now(),locale:const Locale('ar'));if(d!=null){setState((){if(start) {
    from=d;
  } else {
    to=d;
  }});_load();}}
  Future<void> _print()async{try{await ReportService(widget.r).printPdf('time_comparison',from:from,to:to,systemType:'all');}catch(e){if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(friendlyError(e))));}}
  int _n(Object? v)=>(v as num?)?.round()??0;
  String _month(Object? v){final s='$v';final p=s.split('-');const n=['','يناير','فبراير','مارس','أبريل','مايو','يونيو','يوليو','أغسطس','سبتمبر','أكتوبر','نوفمبر','ديسمبر'];final m=int.tryParse(p.length>1?p[1]:'')??0;return m>0&&m<13?'${n[m]} ${p.first}':s;}
  Widget _kpi(String label,String value,IconData icon,Color color)=>Expanded(child:Container(padding:EdgeInsets.all(15),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(20),border:Border.all(color:_reportLine)),child:Row(children:[Container(width:42,height:42,decoration:BoxDecoration(color:color.withValues(alpha: .12),borderRadius:BorderRadius.circular(13)),child:Icon(icon,color:color)),SizedBox(width:10),Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text(label,style:TextStyle(color:_reportInk.withValues(alpha: .55),fontSize:10)),SizedBox(height:4),Text(value,style:TextStyle(color:_reportInk,fontSize:16,fontWeight:FontWeight.w900))]))])));
  Widget _monthCard(String m,Map<String,int> a,Map<String,int>? previous,int maxMonth,int index){final old=previous?['total']??0;final change=old<=0?0:((a['total']!-old)*100/old);final color=change>=0?_reportGreen:_reportOrange;return Container(margin:EdgeInsets.only(bottom:10),padding:EdgeInsets.all(15),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(19),border:Border.all(color:_reportLine)),child:Column(children:[Row(children:[Icon(Icons.calendar_today_rounded,color:_reportOliveDark,size:20),SizedBox(width:8),Expanded(child:Text(_month(m),style:TextStyle(fontWeight:FontWeight.w900,color:_reportInk,fontSize:15))),Text(money(a['total']??0),style:TextStyle(color:_reportGreen,fontWeight:FontWeight.w900,fontSize:16))]),SizedBox(height:10),ClipRRect(borderRadius:BorderRadius.circular(5),child:LinearProgressIndicator(value:maxMonth<=0?0:(a['total']??0)/maxMonth,minHeight:9,backgroundColor:_reportCream,color:_reportGreen)),SizedBox(height:8),Row(children:[Text('${a['operations']} عملية • ${a['minutes']} دقيقة',style:TextStyle(color:_reportInk.withValues(alpha: .58),fontSize:10)),Spacer(),Text(index==0?'بداية المقارنة':'${change>=0?'+':''}${change.toStringAsFixed(1)}% عن الشهر السابق',style:TextStyle(color:color,fontWeight:FontWeight.w900,fontSize:10))])]));}
  @override Widget build(BuildContext context){final total=rows.fold<int>(0,(s,x)=>s+_n(x['total']));final ops=rows.fold<int>(0,(s,x)=>s+_n(x['operations']));final minutes=rows.fold<int>(0,(s,x)=>s+_n(x['minutes']));final months=<String,Map<String,int>>{};final systems=<String,Map<String,int>>{};for(final x in rows){final m='${x['month']}';final st='${x['system_type']}';final a=months.putIfAbsent(m,()=>{'total':0,'operations':0,'minutes':0});a['total']=(a['total']??0)+_n(x['total']);a['operations']=(a['operations']??0)+_n(x['operations']);a['minutes']=(a['minutes']??0)+_n(x['minutes']);final b=systems.putIfAbsent(st,()=>{'total':0,'operations':0,'minutes':0});b['total']=(b['total']??0)+_n(x['total']);b['operations']=(b['operations']??0)+_n(x['operations']);b['minutes']=(b['minutes']??0)+_n(x['minutes']);}final maxMonth=months.values.fold<int>(0,(m,x)=>(x['total']??0)>m?(x['total']??0):m);final maxSystem=systems.values.fold<int>(0,(m,x)=>(x['total']??0)>m?(x['total']??0):m);final monthKeys=months.keys.toList()..sort();return Directionality(textDirection:TextDirection.rtl,child:Scaffold(backgroundColor:_reportCream,appBar:AppBar(backgroundColor:_reportCream,elevation:0,foregroundColor:_reportInk,title:Text('مقارنات الإيرادات',style:TextStyle(fontWeight:FontWeight.w900)),actions:[IconButton(onPressed:_load,tooltip:'تحديث',icon:Icon(Icons.refresh_rounded)),Padding(padding:EdgeInsetsDirectional.only(end:10),child:ReportPdfLongPress(
  onLongPress: () => ReportPdfPreviewService.shareOnLongPress(_print),
  child: FilledButton.icon(onPressed:_print,style:FilledButton.styleFrom(backgroundColor:_reportOliveDark,foregroundColor:Colors.white,shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(13))),icon:Icon(Icons.picture_as_pdf_rounded,size:18),label:Text('PDF')),
))]),body:loading?Center(child:CircularProgressIndicator()):error!=null?ErrorBox(error!):ListView(padding:EdgeInsets.fromLTRB(18,4,18,30),children:[Container(padding:EdgeInsets.all(21),decoration:BoxDecoration(gradient:LinearGradient(colors:[_reportOliveDark,_reportOlive]),borderRadius:BorderRadius.circular(27)),child:Row(children:[Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text('لوحة الاتجاهات المالية',style:TextStyle(color:Colors.white.withValues(alpha: .72),fontSize:12)),SizedBox(height:6),Text('مقارنات الإيرادات',style:TextStyle(color:Colors.white,fontSize:23,fontWeight:FontWeight.w900)),SizedBox(height:7),Text('قياس نمو الدخل بين الأشهر والمنظومات',style:TextStyle(color:Colors.white.withValues(alpha: .82),fontSize:11))]),),Icon(Icons.compare_arrows_rounded,color:Colors.white,size:46)])),SizedBox(height:14),Container(padding:EdgeInsets.all(14),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(20),border:Border.all(color:_reportLine)),child:Wrap(spacing:8,runSpacing:8,children:[OutlinedButton.icon(onPressed:()=>_pick(true),icon:Icon(Icons.calendar_today_rounded,size:16),label:Text(from==null?'من تاريخ':'من ${from!.day}/${from!.month}/${from!.year}')),OutlinedButton.icon(onPressed:()=>_pick(false),icon:Icon(Icons.event_rounded,size:16),label:Text(to==null?'إلى تاريخ':'إلى ${to!.day}/${to!.month}/${to!.year}')),
        ...reportQuickRangeButtons(
          context,
          onSelected: (rangeFrom, rangeTo) {
            setState(() { from = rangeFrom; to = rangeTo; });
            _load();
          },
        ),TextButton.icon(onPressed:(){final now=AppClock.now();setState((){from=DateTime(now.year,1,1);to=DateTime(now.year,now.month,now.day);});_load();},icon:Icon(Icons.calendar_view_month_rounded,size:16),label:Text('هذا العام')),if(from!=null||to!=null)TextButton(onPressed:(){setState((){from=null;to=null;});_load();},child:Text('مسح الفترة'))])),SizedBox(height:12),Row(children:[_kpi('إجمالي الإيرادات',money(total),Icons.trending_up_rounded,_reportGreen),SizedBox(width:8),_kpi('عدد العمليات','$ops',Icons.format_list_numbered_rounded,_reportOliveDark),SizedBox(width:8),_kpi('إجمالي الدقائق','$minutes د',Icons.timer_rounded,_reportOliveDark)]),SizedBox(height:18),Row(children:[Icon(Icons.calendar_month_rounded,color:_reportOliveDark),SizedBox(width:8),Text('مقارنة الأشهر',style:TextStyle(fontWeight:FontWeight.w900,fontSize:19,color:_reportInk)),Spacer(),Text('${monthKeys.length} شهر',style:TextStyle(color:_reportInk.withValues(alpha: .55),fontSize:12))]),SizedBox(height:10),if(monthKeys.isEmpty)EmptyView('لا توجد إيرادات للمقارنة')else ...[for(var i=0;i<monthKeys.length;i++)_monthCard(monthKeys[i],months[monthKeys[i]]!,i==0?null:months[monthKeys[i-1]],maxMonth,i)],SizedBox(height:14),Row(children:[Icon(Icons.category_rounded,color:_reportOliveDark),SizedBox(width:8),Text('مقارنة المنظومات',style:TextStyle(fontWeight:FontWeight.w900,fontSize:19,color:_reportInk))]),SizedBox(height:10),for(final e in systems.entries)Container(margin:EdgeInsets.only(bottom:10),padding:EdgeInsets.all(15),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(19),border:Border.all(color:_reportLine)),child:Column(children:[Row(children:[Expanded(child:Text(systemName(e.key),style:TextStyle(fontWeight:FontWeight.w900,color:_reportInk))),Text(money(e.value['total']??0),style:TextStyle(color:_reportOliveDark,fontWeight:FontWeight.w900))]),SizedBox(height:8),ClipRRect(borderRadius:BorderRadius.circular(5),child:LinearProgressIndicator(value:maxSystem<=0?0:(e.value['total']??0)/maxSystem,minHeight:8,backgroundColor:_reportCream,color:_reportOliveDark)),SizedBox(height:6),Align(alignment:Alignment.centerRight,child:Text('${e.value['operations']} عملية • ${e.value['minutes']} دقيقة',style:TextStyle(color:_reportInk.withValues(alpha: .58),fontSize:10)))]))])));}
}

class MonthlyFinancialReportPage extends StatefulWidget {
  final StationRepository r;
  final bool autoSelectPeriod;final DateTime? initialFrom,initialTo;
  const MonthlyFinancialReportPage(this.r,{this.initialFrom,this.initialTo,this.autoSelectPeriod = true, super.key});
  @override State<MonthlyFinancialReportPage> createState()=>_MonthlyFinancialReportState();
}
class _MonthlyFinancialReportState extends State<MonthlyFinancialReportPage>{
  List<Map<String,Object?>> rows=[];DateTime? from,to;bool loading=true;String? error;
  bool hybridStation=false; String financialView='overall';
  @override void initState(){
    super.initState();
    _loadHybridStation();
    from=widget.initialFrom;
    to=widget.initialTo;
    
    
    
    _initializeAutomaticReportRange(
      repository: widget.r,
      enableAutomatic: widget.autoSelectPeriod,
      initialFrom: widget.initialFrom,
      initialTo: widget.initialTo,
      stillMounted: () => mounted,
      maySetDefault: () => from == null && to == null,
      apply: (period) => setState(() { from=period.from; to=period.to; }),
      load: _load,
      systemType: null,
    );
  }
  Future<void> _loadHybridStation() async { final settings=await widget.r.settings(); if(mounted)setState(()=>hybridStation=settings['system_type']=='equivalent_hybrid'); }
  List<Map<String,Object?>> get visibleRows => rows.map((x){ if(!hybridStation || financialView=='overall') return x; final solar=financialView=='solar'; final income=_n(x[solar?'solar_income':'diesel_income']); final expenses=_n(x[solar?'solar_direct_expenses':'diesel_direct_expenses'])+_n(x[solar?'solar_shared_allocation':'diesel_shared_allocation']); return {...x,'income':income,'expenses':expenses}; }).toList();
  Future<void> _load()async{if(mounted)setState((){loading=true;error=null;});try{final x=await widget.r.report('monthly_financial',from:from,to:to);if(mounted)setState((){rows=x;loading=false;});}catch(e){if(mounted)setState((){error=friendlyError(e);loading=false;});}}
  Future<void> _pick(bool start)async{final d=await showDatePicker(context:context,firstDate:DateTime(2020),lastDate:DateTime(2100),initialDate:(start?from:to)??AppClock.now(),locale:const Locale('ar'));if(d!=null){setState((){if(start) {
    from=d;
  } else {
    to=d;
  }});_load();}}
  Future<void> _print()async{try{await ReportService(widget.r).printPdf('monthly_financial',from:from,to:to);}catch(e){if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(friendlyError(e))));}}
  int _n(Object? v)=>(v as num?)?.round()??0;
  String _month(Object? v){final s='$v';final p=s.split('-');const names=['','يناير','فبراير','مارس','أبريل','مايو','يونيو','يوليو','أغسطس','سبتمبر','أكتوبر','نوفمبر','ديسمبر'];final m=int.tryParse(p.length>1?p[1]:'')??0;return m>0&&m<13?'${names[m]} ${p.first}':s;}
  String _date(Object? v){final d=DateTime.tryParse('$v');return d==null?'—':'${d.day}/${d.month}/${d.year}';}
  Widget _kpi(String label,String value,IconData icon,Color color)=>Expanded(child:Container(padding:EdgeInsets.all(15),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(20),border:Border.all(color:_reportLine)),child:Row(children:[Container(width:42,height:42,decoration:BoxDecoration(color:color.withValues(alpha: .12),borderRadius:BorderRadius.circular(13)),child:Icon(icon,color:color)),SizedBox(width:10),Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text(label,style:TextStyle(color:_reportInk.withValues(alpha: .55),fontSize:10)),SizedBox(height:4),Text(value,style:TextStyle(color:_reportInk,fontSize:16,fontWeight:FontWeight.w900))]))])));
  Widget _monthCard(Map<String,Object?> x,int maxValue){final income=_n(x['income']);final expenses=_n(x['expenses']);final net=income-expenses;final margin=income<=0?0:net*100/income;final color=net>=0?_reportGreen:_reportOrange;final incomeWidth=maxValue<=0?0.0:income/maxValue;final expenseWidth=maxValue<=0?0.0:expenses/maxValue;return Container(margin:EdgeInsets.only(bottom:12),padding:EdgeInsets.all(17),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(21),border:Border.all(color:_reportLine)),child:Column(children:[Row(children:[Container(width:46,height:46,decoration:BoxDecoration(color:_reportCream,borderRadius:BorderRadius.circular(14)),child:Icon(Icons.calendar_month_rounded,color:_reportOliveDark)),SizedBox(width:11),Expanded(child:Text(_month(x['month']),style:TextStyle(color:_reportInk,fontWeight:FontWeight.w900,fontSize:17))),Column(crossAxisAlignment:CrossAxisAlignment.end,children:[Text('صافي النتيجة',style:TextStyle(color:_reportInk.withValues(alpha: .55),fontSize:10)),Text(money(net),style:TextStyle(color:color,fontWeight:FontWeight.w900,fontSize:17))])]),SizedBox(height:14),_bar('الإيرادات',income,incomeWidth,_reportGreen),SizedBox(height:8),_bar('المصروفات',expenses,expenseWidth,_reportOrange),SizedBox(height:12),Row(children:[Expanded(child:Text('المقبوض خلال الشهر',style:TextStyle(color:_reportInk.withValues(alpha: .65),fontSize:11))),Text(money(_n(x['collections'])),style:TextStyle(color:_reportGreen,fontWeight:FontWeight.w900,fontSize:12))]),SizedBox(height:5),if(!hybridStation || financialView=='overall') Row(children:[Expanded(child:Text('فرق الإيرادات والمقبوضات',style:TextStyle(color:_reportInk.withValues(alpha: .65),fontSize:11))),Text(money(_n(x['uncollected_difference'])),style:TextStyle(color:_reportOrange,fontWeight:FontWeight.w900,fontSize:12))]),SizedBox(height:5),Row(children:[Expanded(child:Text('مديونية الرعية بنهاية الشهر (تراكمي)',style:TextStyle(color:_reportInk.withValues(alpha: .65),fontSize:11))),Text(money(_n(x['beneficiary_receivable'])),style:TextStyle(color:_reportOrange,fontWeight:FontWeight.w900,fontSize:12))]),SizedBox(height:12),Row(children:[Text('الهامش ${margin.toStringAsFixed(1)}%',style:TextStyle(color:color,fontWeight:FontWeight.w900,fontSize:11)),Spacer(),Text('إيرادات ${money(income)} • مصروفات ${money(expenses)}',style:TextStyle(color:_reportInk.withValues(alpha: .55),fontSize:10))]) ]));}
  Widget _bar(String label,int value,double width,Color color)=>Row(children:[SizedBox(width:65,child:Text(label,style:TextStyle(color:_reportInk.withValues(alpha: .62),fontSize:11))),Expanded(child:ClipRRect(borderRadius:BorderRadius.circular(5),child:LinearProgressIndicator(value:width,minHeight:9,backgroundColor:_reportCream,color:color))),SizedBox(width:8),SizedBox(width:72,child:Text(money(value),textAlign:TextAlign.end,style:TextStyle(color:color,fontWeight:FontWeight.w900,fontSize:11))) ]);
  @override Widget build(BuildContext context){final displayRows=visibleRows;final income=displayRows.fold<int>(0,(s,x)=>s+_n(x['income']));final expenses=displayRows.fold<int>(0,(s,x)=>s+_n(x['expenses']));final net=income-expenses;final maxValue=displayRows.fold<int>(0,(m,x){final a=_n(x['income']);final b=_n(x['expenses']);return a>b?(a>m?a:m):(b>m?b:m);});final margin=income<=0?0:net*100/income;return Directionality(textDirection:TextDirection.rtl,child:Scaffold(backgroundColor:_reportCream,appBar:AppBar(backgroundColor:_reportCream,elevation:0,foregroundColor:_reportInk,title:Text('التقرير المالي الشهري',style:TextStyle(fontWeight:FontWeight.w900)),actions:[IconButton(onPressed:_load,tooltip:'تحديث',icon:Icon(Icons.refresh_rounded)),Padding(padding:EdgeInsetsDirectional.only(end:10),child:ReportPdfLongPress(
  onLongPress: () => ReportPdfPreviewService.shareOnLongPress(_print),
  child: FilledButton.icon(onPressed:_print,style:FilledButton.styleFrom(backgroundColor:_reportOliveDark,foregroundColor:Colors.white,shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(13))),icon:Icon(Icons.picture_as_pdf_rounded,size:18),label:Text('PDF')),
))]),body:loading?Center(child:CircularProgressIndicator()):error!=null?ErrorBox(error!):ListView(padding:EdgeInsets.fromLTRB(18,4,18,30),children:[Container(padding:EdgeInsets.all(21),decoration:BoxDecoration(gradient:LinearGradient(colors:[_reportOliveDark,_reportOlive]),borderRadius:BorderRadius.circular(27)),child:Row(children:[Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text('لوحة الأداء المالي',style:TextStyle(color:Colors.white.withValues(alpha: .72),fontSize:12)),SizedBox(height:6),Text('التقرير المالي الشهري',style:TextStyle(color:Colors.white,fontSize:23,fontWeight:FontWeight.w900)),SizedBox(height:7),Text('مقارنة الإيرادات والمصروفات وصافي النتيجة لكل شهر',style:TextStyle(color:Colors.white.withValues(alpha: .82),fontSize:11))]),),Icon(Icons.insights_rounded,color:Colors.white,size:46)])),SizedBox(height:14),Container(padding:EdgeInsets.all(14),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(20),border:Border.all(color:_reportLine)),child:Wrap(spacing:8,runSpacing:8,children:[OutlinedButton.icon(onPressed:()=>_pick(true),icon:Icon(Icons.calendar_today_rounded,size:16),label:Text(from==null?'من تاريخ':'من ${_date(from)}')),OutlinedButton.icon(onPressed:()=>_pick(false),icon:Icon(Icons.event_rounded,size:16),label:Text(to==null?'إلى تاريخ':'إلى ${_date(to)}')),
        ...reportQuickRangeButtons(
          context,
          onSelected: (rangeFrom, rangeTo) {
            setState(() { from = rangeFrom; to = rangeTo; });
            _load();
          },
        ),TextButton.icon(onPressed:(){final now=AppClock.now();setState((){from=DateTime(now.year,1,1);to=DateTime(now.year,now.month,now.day);});_load();},icon:Icon(Icons.calendar_view_month_rounded,size:16),label:Text('هذا العام')),if(from!=null||to!=null)TextButton(onPressed:(){setState((){from=null;to=null;});_load();},child:Text('مسح الفترة'))])),SizedBox(height:12),Row(children:[_kpi('الإيرادات',money(income),Icons.trending_up_rounded,_reportGreen),SizedBox(width:8),_kpi('المصروفات',money(expenses),Icons.receipt_long_rounded,_reportOrange),SizedBox(width:8),_kpi('صافي النتيجة',money(net),Icons.account_balance_wallet_rounded,net>=0?_reportGreen:_reportOrange)]),SizedBox(height:10),Container(padding:EdgeInsets.all(16),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(20),border:Border.all(color:_reportLine)),child:Row(children:[Icon(Icons.speed_rounded,color:_reportOliveDark),SizedBox(width:9),Text('الهامش المالي العام',style:TextStyle(fontWeight:FontWeight.w800)),Spacer(),Text('${margin.toStringAsFixed(1)}%',style:TextStyle(color:net>=0?_reportGreen:_reportOrange,fontSize:19,fontWeight:FontWeight.w900))])),SizedBox(height:18),Row(children:[Icon(Icons.bar_chart_rounded,color:_reportOliveDark),SizedBox(width:8),Text('الأداء حسب الشهر',style:TextStyle(fontWeight:FontWeight.w900,fontSize:19,color:_reportInk)),Spacer(),Text('${displayRows.length} شهر',style:TextStyle(color:_reportInk.withValues(alpha: .55),fontSize:12))]),SizedBox(height:10),if(hybridStation)Container(padding:EdgeInsets.all(5),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(15),border:Border.all(color:_reportLine)),child:Row(children:[for(final entry in const {'solar':'☀️ شمسي','diesel':'⛽ ديزل','overall':'📊 إجمالي'}.entries)Expanded(child:Padding(padding:EdgeInsets.all(2),child:TextButton(onPressed:()=>setState(()=>financialView=entry.key),style:TextButton.styleFrom(backgroundColor:financialView==entry.key?_reportOliveDark:null,foregroundColor:financialView==entry.key?Colors.white:_reportInk),child:Text(entry.value,style:TextStyle(fontWeight:FontWeight.w800,fontSize:12)))))])),if(hybridStation&&financialView!='overall')Padding(padding:EdgeInsets.symmetric(vertical:6),child:Text('المصروف المشترك موزع بنسبة الإيرادات. المقبوض ومديونية الرعية أرقام إجمالية مشتركة بين المصدرين. فرق الإيرادات والمقبوضات مؤشر حسابي وليس تخصيصًا للقبض على ديون الشهر الحالي؛ قد يتضمن المقبوض تسديد ديون سابقة.',style:TextStyle(color:_reportInk.withValues(alpha:.65),fontSize:11))),SizedBox(height:10),if(displayRows.isEmpty)EmptyView('لا توجد بيانات مالية في الفترة المحددة')else ...[for(final x in displayRows)_monthCard(x,maxValue)]])));}
}

class CashboxesTransfersReportPage extends StatefulWidget {
  final StationRepository r;
  final bool autoSelectPeriod;final DateTime? initialFrom,initialTo;
  const CashboxesTransfersReportPage(this.r,{this.initialFrom,this.initialTo,this.autoSelectPeriod = true, super.key});
  @override State<CashboxesTransfersReportPage> createState()=>_CashboxesTransfersReportState();
}
class _CashboxesTransfersReportState extends State<CashboxesTransfersReportPage>{
  List<Map<String,Object?>> boxes=[],transfers=[],flow=[];DateTime? from,to;String search='';bool loading=true;String? error;
  @override void initState(){
    super.initState();
    from=widget.initialFrom;
    to=widget.initialTo;
    
    
    
    _initializeAutomaticReportRange(
      repository: widget.r,
      enableAutomatic: widget.autoSelectPeriod,
      initialFrom: widget.initialFrom,
      initialTo: widget.initialTo,
      stillMounted: () => mounted,
      maySetDefault: () => from == null && to == null,
      apply: (period) => setState(() { from=period.from; to=period.to; }),
      load: _load,
      systemType: null,
    );
  }
  Future<void> _load()async{if(mounted)setState((){loading=true;error=null;});try{final b=await widget.r.cashboxes();final t=await widget.r.transfers();final f=await widget.r.report('cash_flow',from:from,to:to);if(mounted)setState((){boxes=b;transfers=t;flow=f;loading=false;});}catch(e){if(mounted)setState((){error=friendlyError(e);loading=false;});}}
  Future<void> _pick(bool start)async{final d=await showDatePicker(context:context,firstDate:DateTime(2020),lastDate:DateTime(2100),initialDate:(start?from:to)??AppClock.now(),locale:const Locale('ar'));if(d!=null){setState((){if(start) {
    from=d;
  } else {
    to=d;
  }});}}
  Future<void> _print(String key)async{try{final sourceRows=key=='cashboxes'?boxes: key=='cash_flow'?visibleFlow:null;await ReportService(widget.r).printPdf(key,from:from,to:to,sourceRows:sourceRows);}catch(e){if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(friendlyError(e))));}}
  int _n(Object? v)=>(v as num?)?.round()??0;
  String _date(Object? v){final d=DateTime.tryParse('$v');return d==null?'—':'${d.day}/${d.month}/${d.year}';}
  bool _dateOk(Object? v){final d=DateTime.tryParse('$v');return d==null||(from==null||!d.isBefore(from!))&&(to==null||d.isBefore(to!.add(const Duration(days:1))));}
  List<Map<String,Object?>> get visibleTransfers{final q=search.trim().toLowerCase();return transfers.where((x)=>_dateOk(x['date'])&&(q.isEmpty||'${x['from_cashbox']??''} ${x['to_cashbox']??''} ${x['notes']??''}'.toLowerCase().contains(q))).toList();}
  List<Map<String,Object?>> get visibleFlow{final q=search.trim().toLowerCase();return flow.where((x)=>_dateOk(x['date'])&&(q.isEmpty||'${x['title']??''} ${x['kind']??''}'.toLowerCase().contains(q))).toList();}
  Widget _kpi(String label,String value,IconData icon,Color color)=>Expanded(child:Container(padding:EdgeInsets.all(14),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(19),border:Border.all(color:_reportLine)),child:Row(children:[Icon(icon,color:color,size:21),SizedBox(width:8),Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text(label,style:TextStyle(color:_reportInk.withValues(alpha: .55),fontSize:10)),SizedBox(height:3),Text(value,style:TextStyle(color:_reportInk,fontWeight:FontWeight.w900,fontSize:15))]))])));
  Widget _boxCard(Map<String,Object?> x){final balance=_n(x['current_balance']);return Container(margin:EdgeInsets.only(bottom:10),padding:EdgeInsets.all(15),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(19),border:Border.all(color:_reportLine)),child:Row(children:[Container(width:44,height:44,decoration:BoxDecoration(color:_reportCream,borderRadius:BorderRadius.circular(13)),child:Icon(Icons.account_balance_wallet_rounded,color:_reportOliveDark)),SizedBox(width:10),Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text('${x['name']??'صندوق'}',style:TextStyle(color:_reportInk,fontWeight:FontWeight.w900,fontSize:15)),SizedBox(height:4),Text('الحساب النقدي المرتبط بالصندوق',style:TextStyle(color:_reportInk.withValues(alpha: .55),fontSize:10))])),Column(crossAxisAlignment:CrossAxisAlignment.end,children:[Text('الرصيد',style:TextStyle(color:_reportInk.withValues(alpha: .55),fontSize:10)),Text(money(balance),style:TextStyle(color:_reportGreen,fontWeight:FontWeight.w900,fontSize:17))]) ]));}
  Widget _transferCard(Map<String,Object?> x){return Container(margin:EdgeInsets.only(bottom:10),padding:EdgeInsets.all(15),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(19),border:Border.all(color:_reportLine)),child:Row(children:[Container(width:42,height:42,decoration:BoxDecoration(color:_reportOlive.withValues(alpha: .12),borderRadius:BorderRadius.circular(13)),child:Icon(Icons.swap_horiz_rounded,color:_reportOliveDark)),SizedBox(width:10),Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text('${x['from_cashbox']??'صندوق غير محدد'}  ←  ${x['to_cashbox']??'صندوق غير محدد'}',style:TextStyle(fontWeight:FontWeight.w900,color:_reportInk)),SizedBox(height:4),Text('${_date(x['date'])} • ${x['notes']??'تحويل داخلي'}',style:TextStyle(color:_reportInk.withValues(alpha: .58),fontSize:11))])),Text(money(_n(x['amount'])),style:TextStyle(color:_reportOliveDark,fontWeight:FontWeight.w900,fontSize:16))]));}
  Widget _flowCard(Map<String,Object?> x){final amount=_n(x['amount']);final positive=amount>=0;final color=positive?_reportGreen:_reportOrange;return Container(margin:EdgeInsets.only(bottom:10),padding:EdgeInsets.all(14),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(18),border:Border.all(color:_reportLine)),child:Row(children:[Icon(positive?Icons.arrow_downward_rounded:Icons.arrow_upward_rounded,color:color),SizedBox(width:9),Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text('${x['title']??'حركة نقدية'}',style:TextStyle(fontWeight:FontWeight.w800,color:_reportInk)),Text(_date(x['date']),style:TextStyle(color:_reportInk.withValues(alpha: .55),fontSize:10))])),Text(positive?'له ${money(amount)}':'عليه ${money(amount.abs())}',style:TextStyle(color:color,fontWeight:FontWeight.w900))]));}
  @override Widget build(BuildContext context){final boxBalance=boxes.fold<int>(0,(s,x)=>s+_n(x['current_balance']));final transferIn=visibleTransfers.fold<int>(0,(s,x)=>s+_n(x['amount']));final flowIn=visibleFlow.where((x)=>_n(x['amount'])>=0).fold<int>(0,(s,x)=>s+_n(x['amount']));final flowOut=visibleFlow.where((x)=>_n(x['amount'])<0).fold<int>(0,(s,x)=>s+_n(x['amount']).abs());return Directionality(textDirection:TextDirection.rtl,child:Scaffold(backgroundColor:_reportCream,appBar:AppBar(backgroundColor:_reportCream,elevation:0,foregroundColor:_reportInk,title:Text('الصناديق والتحويلات',style:TextStyle(fontWeight:FontWeight.w900)),actions:[IconButton(onPressed:_load,tooltip:'تحديث',icon:Icon(Icons.refresh_rounded)),ReportPdfLongPress(
  onLongPress: () => ReportPdfPreviewService.shareOnLongPress(() => _print('cash_flow')),
  child: IconButton(onPressed:()=>_print('cash_flow'),icon:const Icon(Icons.picture_as_pdf_rounded)),
),Padding(padding:const EdgeInsetsDirectional.only(end:10),child:ReportPdfLongPress(
  onLongPress: () => ReportPdfPreviewService.shareOnLongPress(() => _print('cashboxes')),
  child: FilledButton.icon(onPressed:()=>_print('cashboxes'),style:FilledButton.styleFrom(backgroundColor:_reportOliveDark,foregroundColor:Colors.white,shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(13))),icon:Icon(Icons.account_balance_wallet_rounded,size:18),label:Text('PDF الصناديق')),
))]),body:loading?Center(child:CircularProgressIndicator()):error!=null?ErrorBox(error!):ListView(padding:EdgeInsets.fromLTRB(18,4,18,30),children:[Container(padding:EdgeInsets.all(21),decoration:BoxDecoration(gradient:LinearGradient(colors:[_reportOliveDark,_reportOlive]),borderRadius:BorderRadius.circular(27)),child:Row(children:[Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text('لوحة النقدية الداخلية',style:TextStyle(color:Colors.white.withValues(alpha: .72),fontSize:12)),SizedBox(height:6),Text('الصناديق والتحويلات',style:TextStyle(color:Colors.white,fontSize:23,fontWeight:FontWeight.w900)),SizedBox(height:7),Text('الأرصدة والتحصيلات والمصروفات والتحويلات بين الصناديق',style:TextStyle(color:Colors.white.withValues(alpha: .82),fontSize:11))]),),Icon(Icons.swap_horiz_rounded,color:Colors.white,size:46)])),SizedBox(height:14),Container(padding:EdgeInsets.all(14),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(20),border:Border.all(color:_reportLine)),child:Column(children:[TextField(onChanged:(v)=>setState(()=>search=v),decoration:InputDecoration(labelText:'بحث في الصندوق أو البيان أو الملاحظات',prefixIcon:Icon(Icons.search_rounded),border:OutlineInputBorder())),SizedBox(height:10),Wrap(spacing:8,runSpacing:8,children:[OutlinedButton.icon(onPressed:()=>_pick(true),icon:Icon(Icons.calendar_today_rounded,size:16),label:Text(from==null?'من تاريخ':'من ${_date(from)}')),OutlinedButton.icon(onPressed:()=>_pick(false),icon:Icon(Icons.event_rounded,size:16),label:Text(to==null?'إلى تاريخ':'إلى ${_date(to)}')),
        ...reportQuickRangeButtons(
          context,
          onSelected: (rangeFrom, rangeTo) {
            setState(() { from = rangeFrom; to = rangeTo; });
            _load();
          },
        ),if(from!=null||to!=null)TextButton(onPressed:(){setState((){from=null;to=null;});},child:Text('مسح الفترة'))])])),SizedBox(height:12),Row(children:[_kpi('أرصدة الصناديق',money(boxBalance),Icons.account_balance_wallet_rounded,_reportGreen),SizedBox(width:8),_kpi('التحويلات','${visibleTransfers.length}',Icons.swap_horiz_rounded,_reportOliveDark),SizedBox(width:8),_kpi('دخل نقدي',money(flowIn),Icons.south_west_rounded,_reportGreen)]),SizedBox(height:10),Row(children:[_kpi('مصروف نقدي',money(flowOut),Icons.north_east_rounded,_reportOrange),SizedBox(width:8),_kpi('تحويلات داخلية',money(transferIn),Icons.compare_arrows_rounded,_reportOliveDark),SizedBox(width:8),_kpi('صافي النقد',money(flowIn-flowOut),Icons.insights_rounded,_reportGreen)]),SizedBox(height:18),Row(children:[Icon(Icons.account_balance_wallet_rounded,color:_reportOliveDark),SizedBox(width:8),Text('أرصدة الصناديق',style:TextStyle(fontWeight:FontWeight.w900,fontSize:19,color:_reportInk))]),SizedBox(height:10),if(boxes.isEmpty)EmptyView('لا توجد صناديق نشطة')else ...[for(final x in boxes)_boxCard(x)],SizedBox(height:14),Row(children:[Icon(Icons.swap_horiz_rounded,color:_reportOliveDark),SizedBox(width:8),Text('التحويلات بين الصناديق',style:TextStyle(fontWeight:FontWeight.w900,fontSize:19,color:_reportInk)),Spacer(),Text('${visibleTransfers.length} تحويل',style:TextStyle(color:_reportInk.withValues(alpha: .55),fontSize:12))]),SizedBox(height:10),if(visibleTransfers.isEmpty)EmptyView('لا توجد تحويلات مطابقة للفترة')else ...[for(final x in visibleTransfers.take(200))_transferCard(x)],SizedBox(height:14),Row(children:[Icon(Icons.timeline_rounded,color:_reportOliveDark),SizedBox(width:8),Text('التدفق النقدي',style:TextStyle(fontWeight:FontWeight.w900,fontSize:19,color:_reportInk)),Spacer(),Text('${visibleFlow.length} حركة',style:TextStyle(color:_reportInk.withValues(alpha: .55),fontSize:12))]),SizedBox(height:10),if(visibleFlow.isEmpty)EmptyView('لا توجد حركات نقدية مطابقة للفترة')else ...[for(final x in visibleFlow.take(200))_flowCard(x)]])));}
}

class DebtsReportPage extends StatefulWidget {
  final StationRepository r;
  const DebtsReportPage(this.r,{super.key});
  @override State<DebtsReportPage> createState()=>_DebtsReportState();
}
class _DebtsReportState extends State<DebtsReportPage>{
  List<Map<String,Object?>> rows=[];String search='';String view='all';bool loading=true;String? error;late DateTime month;
  @override void initState(){super.initState();final now=AppClock.now();month=DateTime(now.year,now.month,1);_load();}
  Future<void> _setDebtMonth(DateTime value)async{setState(()=>month=DateTime(value.year,value.month,1));await _load();}
  Future<void> _pickDebtMonth()async{final picked=await showDatePicker(context:context,firstDate:DateTime(2020),lastDate:DateTime(2100),initialDate:month,locale:const Locale('ar'),helpText:'اختر يوماً من الشهر المطلوب');if(picked!=null)await _setDebtMonth(picked);}
  Future<void> _load()async{if(mounted)setState((){loading=true;error=null;});try{final x=await widget.r.report('all_party_debts',from:month,to:DateTime(month.year,month.month+1,0));if(mounted)setState((){rows=x;loading=false;});}catch(e){if(mounted)setState((){error=friendlyError(e);loading=false;});}}
  Future<void> _print()async{try{await ReportService(widget.r).printPdf('all_party_debts',from:month,to:DateTime(month.year,month.month+1,0),sourceRows:visible);}catch(e){if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(friendlyError(e))));}}
  int _n(Object? v)=>(v as num?)?.round()??0;
  List<Map<String,Object?>> get visible{final q=search.trim().toLowerCase();return rows.where((x){final b=_n(x['balance']);final okView=view=='all'||(view=='alayh'&&b>0)||(view=='lah'&&b<0)||(view=='balanced'&&b==0);final okSearch=q.isEmpty||'${x['name']??''} ${x['phone']??''} ${x['party_type']??''}'.toLowerCase().contains(q);return okView&&okSearch;}).toList();}
  Widget _card(Map<String,Object?> x) {
    final balance = _n(x['balance']);
    final positive = balance > 0;
    final color = positive ? _reportOrange : balance < 0 ? _reportGreen : _reportOliveDark;
    final label = positive ? 'عليه' : balance < 0 ? 'له' : 'متوازن';
    final partyType = '${x['party_type'] ?? 'beneficiary'}';
    final partyLabel = switch (partyType) {
      'worker' => 'عامل',
      'partner' => 'شريك',
      _ => 'مستفيد',
    };
    final personId = (x['party_id'] as num?)?.toInt() ??
        (x['id'] as num?)?.toInt();
    return InkWell(
      onTap: personId == null ? null : () => Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => RecordDetailsPage(
            widget.r,
            kind: partyType,
            id: personId,
            title: 'تفاصيل حساب $partyLabel',
          ),
        ),
      ),
      borderRadius: BorderRadius.circular(21),
      child: Container(
        margin: const EdgeInsets.only(bottom: 11),
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: _reportSurface,
          borderRadius: BorderRadius.circular(21),
          border: Border.all(color: _reportLine),
        ),
        child: Row(children: [
          Container(
            width: 48,
            height: 48,
            decoration: BoxDecoration(
              color: color.withValues(alpha: .12),
              borderRadius: BorderRadius.circular(15),
            ),
            child: Icon(
              positive ? Icons.arrow_upward_rounded
                  : balance < 0 ? Icons.arrow_downward_rounded
                  : Icons.check_circle_rounded,
              color: color,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('${x['name'] ?? 'غير محدد'}',
                  style: TextStyle(
                    fontFamily: null,
                    color: _reportInk, fontWeight: FontWeight.w900, fontSize: 16)),
              const SizedBox(height: 4),
              Text('$partyLabel — ${x['phone'] ?? 'بدون هاتف'}',
                  style: TextStyle(
                    color: _reportInk.withValues(alpha: .55), fontSize: 11)),
              const SizedBox(height: 8),
              Text('فتح تفاصيل الحساب', key: null,
                  style: TextStyle(
                    color: _reportOliveDark, fontSize: 10, fontWeight: FontWeight.w800)),
            ],
          )),
          Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Text(label, style: TextStyle(
                  color: color, fontWeight: FontWeight.w900, fontSize: 12)),
              const SizedBox(height: 4),
              Text(money(balance.abs()), style: TextStyle(
                  color: color, fontWeight: FontWeight.w900, fontSize: 18)),
            ],
          ),
        ]),
      ),
    );
  }
  @override
  Widget build(BuildContext context) {
    // Use exactly the visible (searched/filtered) parties for all summary cards.
    final totals = DebtReportTotals.fromRows(visible);
    final totalAlayh = totals.totalAlayh;
    final totalLah = totals.totalLah;
    return Directionality(textDirection:TextDirection.rtl,child:Scaffold(backgroundColor:_reportCream,appBar:AppBar(backgroundColor:_reportCream,elevation:0,foregroundColor:_reportInk,title:Text('تقرير المديونيات',style:TextStyle(fontWeight:FontWeight.w900)),actions:[IconButton(onPressed:_load,tooltip:'تحديث',icon:Icon(Icons.refresh_rounded)),Padding(padding:EdgeInsetsDirectional.only(end:10),child:ReportPdfLongPress(
  onLongPress: () => ReportPdfPreviewService.shareOnLongPress(_print),
  child: FilledButton.icon(onPressed:_print,style:FilledButton.styleFrom(backgroundColor:_reportOliveDark,foregroundColor:Colors.white,shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(13))),icon:Icon(Icons.picture_as_pdf_rounded,size:18),label:Text('PDF')),
))]),body:loading?Center(child:CircularProgressIndicator()):error!=null?ErrorBox(error!):ListView(padding:EdgeInsets.fromLTRB(18,4,18,30),children:[Container(padding:EdgeInsets.all(21),decoration:BoxDecoration(gradient:LinearGradient(colors:[_reportOliveDark,_reportOlive]),borderRadius:BorderRadius.circular(27)),child:Row(children:[Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text('لوحة أرصدة الأطراف',style:TextStyle(color:Colors.white.withValues(alpha: .72),fontSize:12)),SizedBox(height:6),Text('المديونيات والحسابات',style:TextStyle(color:Colors.white,fontSize:23,fontWeight:FontWeight.w900)),SizedBox(height:7),Text('ترتيب واضح للحسابات التي عليها أو لها مبالغ',style:TextStyle(color:Colors.white.withValues(alpha: .82),fontSize:11))]),),Icon(Icons.account_balance_wallet_rounded,color:Colors.white,size:46)])),SizedBox(height:14),Container(padding:EdgeInsets.all(14),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(20),border:Border.all(color:_reportLine)),child:Column(children:[
        Row(children:[
          IconButton(onPressed:()=>_setDebtMonth(DateTime(month.year,month.month-1,1)),tooltip:'الشهر السابق',icon:const Icon(Icons.chevron_right_rounded)),
          Expanded(child:InkWell(onTap:_pickDebtMonth,child:Column(children:[
            const Text('المديونيات القائمة حتى نهاية الشهر',style:TextStyle(fontSize:11)),
            Text('${month.year}/${month.month.toString().padLeft(2,'0')}',style:const TextStyle(fontSize:20,fontWeight:FontWeight.w900)),
          ]))),
          IconButton(onPressed:()=>_setDebtMonth(DateTime(month.year,month.month+1,1)),tooltip:'الشهر التالي',icon:const Icon(Icons.chevron_left_rounded)),
        ]),
        TextField(onChanged:(v)=>setState(()=>search=v),decoration:InputDecoration(labelText:'بحث باسم الحساب أو الهاتف',prefixIcon:Icon(Icons.search_rounded),border:OutlineInputBorder())),SizedBox(height:10),Wrap(spacing:8,runSpacing:8,children:[ChoiceChip(label:Text('الكل'),selected:view=='all',onSelected:(_)=>setState(()=>view='all')),ChoiceChip(label:Text('عليه'),selected:view=='alayh',selectedColor:_reportOrange.withValues(alpha: .18),onSelected:(_)=>setState(()=>view='alayh')),ChoiceChip(label:Text('له'),selected:view=='lah',selectedColor:_reportGreen.withValues(alpha: .18),onSelected:(_)=>setState(()=>view='lah')),ChoiceChip(label:Text('متوازن'),selected:view=='balanced',onSelected:(_)=>setState(()=>view='balanced'))])])),SizedBox(height:14),
Container(
  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 15),
  decoration: BoxDecoration(
    color: _reportSurface,
    borderRadius: BorderRadius.circular(22),
    border: Border.all(color: _reportLine),
    boxShadow: [
      BoxShadow(color: _reportOlive.withValues(alpha: .16), blurRadius: 22, offset: const Offset(0, 8)),
    ],
  ),
  child: Row(children: [
    Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text('عدد الحسابات', style: TextStyle(color: _reportInk.withValues(alpha: .58), fontSize: 11)),
      const SizedBox(height: 5),
      Text('${visible.length}', style: TextStyle(color: _reportInk, fontSize: 21, fontWeight: FontWeight.w900)),
    ])),
    Container(width: 1, height: 42, color: _reportLine),
    const SizedBox(width: 12),
    Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text('إجمالي له', style: TextStyle(color: _reportGreen, fontSize: 11, fontWeight: FontWeight.w800)),
      const SizedBox(height: 5),
      Text(money(totalLah), style: TextStyle(color: _reportGreen, fontSize: 16, fontWeight: FontWeight.w900)),
    ])),
    Container(width: 1, height: 42, color: _reportLine),
    const SizedBox(width: 12),
    Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text('إجمالي عليه', style: TextStyle(color: _reportOrange, fontSize: 11, fontWeight: FontWeight.w800)),
      const SizedBox(height: 5),
      Text(money(totalAlayh), style: TextStyle(color: _reportOrange, fontSize: 16, fontWeight: FontWeight.w900)),
    ])),
  ]),
),
SizedBox(height:18),Row(children:[Icon(Icons.view_list_rounded,color:_reportOliveDark),SizedBox(width:8),Text('كشف الحسابات',style:TextStyle(fontWeight:FontWeight.w900,fontSize:19,color:_reportInk)),Spacer(),Text('${visible.length} نتيجة',style:TextStyle(color:_reportInk.withValues(alpha: .55),fontSize:12))]),SizedBox(height:10),if(visible.isEmpty)Container(padding:EdgeInsets.all(30),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(20)),child:Column(children:[Icon(Icons.inbox_rounded,size:42,color:_reportOlive),SizedBox(height:8),Text('لا توجد حسابات مطابقة للفلاتر')]))else ...[for(final x in visible.take(300))_card(x)]])));}
}

class RevenueCollectionsReportPage extends StatefulWidget {
  final StationRepository r;
  final bool autoSelectPeriod;final DateTime? initialFrom,initialTo;final String? initialSystemType;
  const RevenueCollectionsReportPage(this.r,{this.initialFrom,this.initialTo,this.initialSystemType,this.autoSelectPeriod = true, super.key});
  @override State<RevenueCollectionsReportPage> createState()=>_RevenueCollectionsReportState();
}
class _RevenueCollectionsReportState extends State<RevenueCollectionsReportPage>{
  List<Map<String,Object?>> income=[],payments=[];DateTime? from,to;String systemType='all',search='';int incomeTab=0;bool loading=true;String? error;
  @override void initState(){
    super.initState();
    from=widget.initialFrom;
    to=widget.initialTo;
    systemType=widget.initialSystemType??'all';
    
    
    _initializeAutomaticReportRange(
      repository: widget.r,
      enableAutomatic: widget.autoSelectPeriod,
      initialFrom: widget.initialFrom,
      initialTo: widget.initialTo,
      stillMounted: () => mounted,
      maySetDefault: () => from == null && to == null,
      apply: (period) => setState(() { from=period.from; to=period.to; }),
      load: _load,
      systemType: systemType,
    );
  }
  Future<void> _load()async{if(mounted)setState((){loading=true;error=null;});try{final a=await widget.r.report('income',from:from,to:to,systemType:systemType);final b=await widget.r.report('payment_log',from:from,to:to);if(mounted)setState((){income=a;payments=b;loading=false;});}catch(e){if(mounted)setState((){error=friendlyError(e);loading=false;});}}
  Future<void> _pick(bool start)async{final d=await showDatePicker(context:context,firstDate:DateTime(2020),lastDate:DateTime(2100),initialDate:(start?from:to)??AppClock.now(),locale:const Locale('ar'));if(d!=null){setState((){if(start) {
    from=d;
  } else {
    to=d;
  }});await _load();}}
  Future<void> _print(String key)async{try{await ReportService(widget.r).printPdf(key,from:from,to:to,systemType:systemType);}catch(e){if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(friendlyError(e))));}}
  int _n(Object? v)=>(v as num?)?.round()??0;
  String _date(Object? v){final d=DateTime.tryParse('$v');return d==null?'—':'${d.day}/${d.month}/${d.year}';}
  String _system(Object? v)=>systemName('$v');
  Widget _kpi(String label,String value,IconData icon,Color color)=>Expanded(child:Container(padding:EdgeInsets.all(14),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(19),border:Border.all(color:_reportLine)),child:Row(children:[Container(width:40,height:40,decoration:BoxDecoration(color:color.withValues(alpha: .12),borderRadius:BorderRadius.circular(12)),child:Icon(icon,color:color,size:20)),SizedBox(width:9),Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text(label,style:TextStyle(color:_reportInk.withValues(alpha: .55),fontSize:10)),SizedBox(height:3),Text(value,style:TextStyle(color:_reportInk,fontSize:15,fontWeight:FontWeight.w900))]))])));
  Widget _incomeCard(Map<String,Object?> x){final total=_n(x['total']);return Container(margin:EdgeInsets.only(bottom:10),padding:EdgeInsets.all(15),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(20),border:Border.all(color:_reportLine)),child:Row(children:[Container(width:44,height:44,decoration:BoxDecoration(color:_reportCream,borderRadius:BorderRadius.circular(13)),child:Icon(Icons.water_drop_rounded,color:_reportOliveDark)),SizedBox(width:11),Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text(_system(x['system_type']),style:TextStyle(fontWeight:FontWeight.w900,color:_reportInk,fontSize:15)),SizedBox(height:4),Text('${_n(x['operations'])} عملية • ${_n(x['minutes'])} دقيقة',style:TextStyle(color:_reportInk.withValues(alpha: .58),fontSize:11))])),Column(crossAxisAlignment:CrossAxisAlignment.end,children:[Text(money(total),style:TextStyle(color:_reportGreen,fontWeight:FontWeight.w900,fontSize:17)),Text('إيراد',style:TextStyle(color:_reportInk.withValues(alpha: .5),fontSize:10))]) ]));}
  Widget _paymentCard(Map<String,Object?> x){final amount=_n(x['amount']);return Container(margin:EdgeInsets.only(bottom:10),padding:EdgeInsets.all(15),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(20),border:Border.all(color:_reportLine)),child:Row(children:[Container(width:42,height:42,decoration:BoxDecoration(color:_reportGreen.withValues(alpha: .12),borderRadius:BorderRadius.circular(13)),child:Icon(Icons.payments_rounded,color:_reportGreen)),SizedBox(width:10),Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text('${x['party_name']??'تحصيل عام'}',style:TextStyle(fontWeight:FontWeight.w900,color:_reportInk)),SizedBox(height:4),Text('${x['method_name']??'طريقة غير محددة'} • ${x['cashbox_name']??'صندوق غير محدد'}',style:TextStyle(color:_reportInk.withValues(alpha: .58),fontSize:11))])),Column(crossAxisAlignment:CrossAxisAlignment.end,children:[Text(money(amount),style:TextStyle(color:_reportGreen,fontWeight:FontWeight.w900,fontSize:16)),Text(_date(x['date']),style:TextStyle(color:_reportInk.withValues(alpha: .5),fontSize:10))]) ]));}
  @override Widget build(BuildContext context){final revenue=income.where((x)=>'${x['system_type']}'!='الإجمالي العام').fold<int>(0,(s,x)=>s+_n(x['total']));final collected=payments.fold<int>(0,(s,x)=>s+_n(x['amount']));final hybridIncome=systemType=='equivalent_hybrid';final incomeTabKeys=const ['solar','diesel','الإجمالي العام'];final displayedIncome=hybridIncome?income.where((x)=>'${x['system_type']}'==incomeTabKeys[incomeTab]).toList():income.where((x)=>'${x['system_type']}'!='الإجمالي العام').toList();final due=revenue-collected;final rate=revenue<=0?0:collected*100/revenue;final q=search.trim().toLowerCase();final shownPayments=q.isEmpty?payments:payments.where((x)=>'${x['party_name']??''} ${x['method_name']??''} ${x['cashbox_name']??''}'.toLowerCase().contains(q)).toList();return Directionality(textDirection:TextDirection.rtl,child:Scaffold(backgroundColor:_reportCream,appBar:AppBar(backgroundColor:_reportCream,elevation:0,foregroundColor:_reportInk,title:Text('الإيرادات والتحصيلات المالية',style:TextStyle(fontWeight:FontWeight.w900)),actions:[IconButton(onPressed:_load,tooltip:'تحديث',icon:Icon(Icons.refresh_rounded)),ReportPdfLongPress(
  onLongPress: () => ReportPdfPreviewService.shareOnLongPress(() => _print('payment_log')),
  child: IconButton(onPressed:()=>_print('payment_log'),icon:const Icon(Icons.receipt_long_rounded)),
),Padding(padding:const EdgeInsetsDirectional.only(end:10),child:ReportPdfLongPress(
  onLongPress: () => ReportPdfPreviewService.shareOnLongPress(() => _print('income')),
  child: FilledButton.icon(onPressed:()=>_print('income'),style:FilledButton.styleFrom(backgroundColor:_reportOliveDark,foregroundColor:Colors.white,shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(13))),icon:Icon(Icons.picture_as_pdf_rounded,size:18),label:Text('PDF الإيرادات')),
))]),body:loading?Center(child:CircularProgressIndicator()):error!=null?ErrorBox(error!):ListView(padding:EdgeInsets.fromLTRB(18,4,18,30),children:[Container(padding:EdgeInsets.all(21),decoration:BoxDecoration(gradient:LinearGradient(colors:[_reportOliveDark,_reportOlive]),borderRadius:BorderRadius.circular(27)),child:Row(children:[Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text('لوحة الإيرادات والتحصيل',style:TextStyle(color:Colors.white.withValues(alpha: .72),fontSize:12)),SizedBox(height:6),Text('من الدخل إلى الصندوق',style:TextStyle(color:Colors.white,fontSize:23,fontWeight:FontWeight.w900)),SizedBox(height:7),Text('مقارنة الإيراد المسجل بالمبالغ المحصلة فعلياً',style:TextStyle(color:Colors.white.withValues(alpha: .82),fontSize:11))]),),Icon(Icons.insights_rounded,color:Colors.white,size:46)])),SizedBox(height:14),Container(padding:EdgeInsets.all(14),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(20),border:Border.all(color:_reportLine)),child:Column(children:[TextField(onChanged:(v)=>setState(()=>search=v),decoration:InputDecoration(labelText:'بحث في المستفيد أو طريقة الدفع أو الصندوق',prefixIcon:Icon(Icons.search_rounded),border:OutlineInputBorder())),SizedBox(height:10),Wrap(spacing:8,runSpacing:8,children:[OutlinedButton.icon(onPressed:()=>_pick(true),icon:Icon(Icons.calendar_today_rounded,size:16),label:Text(from==null?'من تاريخ':'من ${_date(from)}')),OutlinedButton.icon(onPressed:()=>_pick(false),icon:Icon(Icons.event_rounded,size:16),label:Text(to==null?'إلى تاريخ':'إلى ${_date(to)}')),
        ...reportQuickRangeButtons(
          context,
          onSelected: (rangeFrom, rangeTo) {
            setState(() { from = rangeFrom; to = rangeTo; });
            _load();
          },
        ),if(from!=null||to!=null)TextButton(onPressed:(){setState((){from=null;to=null;});_load();},child:Text('مسح الفترة'))])])),SizedBox(height:12),Row(children:[_kpi('الإيرادات',money(revenue),Icons.trending_up_rounded,_reportGreen),SizedBox(width:8),_kpi('التحصيلات',money(collected),Icons.payments_rounded,_reportOliveDark),SizedBox(width:8),_kpi('إجمالي عليه',money(due),Icons.pending_actions_rounded,_reportOrange)]),SizedBox(height:10),Container(padding:EdgeInsets.all(16),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(20),border:Border.all(color:_reportLine)),child:Row(children:[Icon(Icons.speed_rounded,color:_reportOliveDark),SizedBox(width:9),Text('نسبة التحصيل',style:TextStyle(fontWeight:FontWeight.w800)),Spacer(),Text('${rate.toStringAsFixed(1)}%',style:TextStyle(color:_reportGreen,fontSize:18,fontWeight:FontWeight.w900))])),SizedBox(height:18),Row(children:[Icon(Icons.trending_up_rounded,color:_reportOliveDark),SizedBox(width:8),Text('الإيرادات حسب المنظومة',style:TextStyle(fontWeight:FontWeight.w900,fontSize:19,color:_reportInk))]),if(hybridIncome)Padding(padding:const EdgeInsets.only(top:10,bottom:8),child:SegmentedButton<int>(segments:const [ButtonSegment(value:0,label:Text('☀️ شمسي')),ButtonSegment(value:1,label:Text('⛽ ديزل')),ButtonSegment(value:2,label:Text('📊 إجمالي'))],selected:{incomeTab},onSelectionChanged:(v)=>setState(()=>incomeTab=v.first))),SizedBox(height:10),if(displayedIncome.isEmpty)EmptyView('لا توجد إيرادات في الفترة المحددة')else ...[for(final x in displayedIncome)_incomeCard(x)],SizedBox(height:15),Row(children:[Icon(Icons.payments_rounded,color:_reportOliveDark),SizedBox(width:8),Text('سجل التحصيلات',style:TextStyle(fontWeight:FontWeight.w900,fontSize:19,color:_reportInk)),Spacer(),Text('${shownPayments.length} عملية',style:TextStyle(color:_reportInk.withValues(alpha: .55),fontSize:12))]),SizedBox(height:10),if(shownPayments.isEmpty)Container(padding:EdgeInsets.all(30),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(20)),child:Column(children:[Icon(Icons.inbox_rounded,size:42,color:_reportOlive),SizedBox(height:8),Text('لا توجد تحصيلات مطابقة للفلاتر')]))else ...[for(final x in shownPayments.take(300))_paymentCard(x)]])));}
}

class InventoryMovementReportPage extends StatefulWidget {
  final StationRepository r;
  final bool autoSelectPeriod;final DateTime? initialFrom,initialTo;
  const InventoryMovementReportPage(this.r,{this.initialFrom,this.initialTo,this.autoSelectPeriod = true, super.key});
  @override State<InventoryMovementReportPage> createState()=>_InventoryMovementReportState();
}
class _InventoryMovementReportState extends State<InventoryMovementReportPage>{
  List<Map<String,Object?>> rows=[];DateTime? from,to;String? kind;String search='';double stock=0,capacity=0;bool loading=true;String? error;
  @override void initState(){
    super.initState();
    from=widget.initialFrom;
    to=widget.initialTo;
    
    
    
    _initializeAutomaticReportRange(
      repository: widget.r,
      enableAutomatic: widget.autoSelectPeriod,
      initialFrom: widget.initialFrom,
      initialTo: widget.initialTo,
      stillMounted: () => mounted,
      maySetDefault: () => from == null && to == null,
      apply: (period) => setState(() { from=period.from; to=period.to; }),
      load: _load,
      systemType: null,
    );
  }
  Future<void> _load()async{if(mounted)setState((){loading=true;error=null;});try{final x=await widget.r.diesel();final s=await widget.r.dieselStock();final cfg=await widget.r.settings();if(mounted)setState((){rows=x;stock=s;capacity=double.tryParse('${cfg['diesel_tank_capacity_liters']??0}')??0;loading=false;});}catch(e){if(mounted)setState((){error=friendlyError(e);loading=false;});}}
  Future<void> _pick(bool start)async{final d=await showDatePicker(context:context,firstDate:DateTime(2020),lastDate:DateTime(2100),initialDate:(start?from:to)??AppClock.now(),locale:const Locale('ar'));if(d!=null){setState((){if(start) {
    from=d;
  } else {
    to=d;
  }});}}
  Future<void> _print()async{try{await ReportService(widget.r).printPdf('diesel_inventory',from:from,to:to);}catch(e){if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(friendlyError(e))));}}
  double _lit(Object? v)=>(v as num?)?.toDouble()??0;
  int _n(Object? v)=>(v as num?)?.round()??0;
  bool _in(String v)=>v=='receipt'||v=='opening_balance'||v=='correction';
  String _kind(String v)=>switch(v){'receipt'=>'توريد للمستودع','opening_balance'=>'رصيد افتتاحي','correction'=>'تسوية مخزون','delivery'=>'تسليم لمستفيد','advance'=>'سلفة ديزل','consumption'=>'استهلاك تشغيلي',_=>'حركة مخزون'};
  IconData _icon(String v)=>switch(v){'receipt'=>Icons.local_shipping_rounded,'opening_balance'=>Icons.flag_rounded,'correction'=>Icons.tune_rounded,'delivery'=>Icons.outbox_rounded,'advance'=>Icons.person_pin_rounded,'consumption'=>Icons.local_fire_department_rounded,_=>Icons.inventory_2_rounded};
  Color _color(String v)=>_in(v)?_reportGreen:_reportOrange;
  String _date(Object? v){final d=DateTime.tryParse('$v');return d==null?'—':'${d.day}/${d.month}/${d.year}';}
  List<Map<String,Object?>> get visible{final q=search.trim().toLowerCase();return rows.where((x){final d=DateTime.tryParse('${x['date']}');final okFrom=from==null||d==null||!d.isBefore(from!);final okTo=to==null||d==null||d.isBefore(to!.add(const Duration(days:1)));final okKind=kind==null||x['kind']==kind;final okSearch=q.isEmpty||'${x['kind']??''} ${x['beneficiary_name']??''} ${x['notes']??''}'.toLowerCase().contains(q);return okFrom&&okTo&&okKind&&okSearch;}).toList();}
  Widget _kpi(String label,String value,IconData icon,Color color)=>Expanded(child:Container(padding:EdgeInsets.all(14),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(19),border:Border.all(color:_reportLine)),child:Row(children:[Container(width:40,height:40,decoration:BoxDecoration(color:color.withValues(alpha: .12),borderRadius:BorderRadius.circular(12)),child:Icon(icon,color:color,size:20)),SizedBox(width:9),Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text(label,style:TextStyle(color:_reportInk.withValues(alpha: .55),fontSize:10)),SizedBox(height:3),Text(value,style:TextStyle(color:_reportInk,fontSize:15,fontWeight:FontWeight.w900))]))])));
  Widget _card(Map<String,Object?> x){final v='${x['kind']}';final incoming=_in(v);final liters=_lit(x['liters']);final color=_color(v);return Container(margin:EdgeInsets.only(bottom:11),padding:EdgeInsets.all(16),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(21),border:Border.all(color:_reportLine)),child:Column(children:[Row(children:[Container(width:46,height:46,decoration:BoxDecoration(color:color.withValues(alpha: .12),borderRadius:BorderRadius.circular(14)),child:Icon(_icon(v),color:color)),SizedBox(width:11),Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text(_kind(v),style:TextStyle(color:_reportInk,fontWeight:FontWeight.w900,fontSize:16)),SizedBox(height:4),Text('${_date(x['date'])} • ${x['beneficiary_name']??'المستودع الرئيسي'}',style:TextStyle(color:_reportInk.withValues(alpha: .58),fontSize:11))])),Text('${liters.toStringAsFixed(2)} لتر',style:TextStyle(color:color,fontWeight:FontWeight.w900,fontSize:16))]),SizedBox(height:11),Row(children:[_tag(Icons.scale_rounded,'${incoming?'وارد':'مصروف'} من المخزون'),_tag(Icons.payments_outlined,money(_n(x['amount']))),_tag(Icons.price_check_rounded,'سعر ${money(_n(x['unit_price']))}'),Spacer(),Icon(Icons.arrow_back_ios_new_rounded,size:14,color:_reportOlive)]),if('${x['notes']??''}'.trim().isNotEmpty)Padding(padding:EdgeInsets.only(top:10),child:Align(alignment:Alignment.centerRight,child:Text('${x['notes']}',style:TextStyle(color:_reportInk.withValues(alpha: .58),fontSize:11))))]));}
  Widget _tag(IconData icon,String text)=>Padding(padding:EdgeInsetsDirectional.only(end:9),child:Row(mainAxisSize:MainAxisSize.min,children:[Icon(icon,size:14,color:_reportOlive),SizedBox(width:4),Text(text,style:TextStyle(color:_reportInk.withValues(alpha: .62),fontSize:10))]));
  @override Widget build(BuildContext context){final v=visible;final incoming=v.where((x)=>_in('${x['kind']}')).fold<double>(0,(s,x)=>s+_lit(x['liters']));final outgoing=v.where((x)=>!_in('${x['kind']}')).fold<double>(0,(s,x)=>s+_lit(x['liters']));final amount=v.fold<int>(0,(s,x)=>s+_n(x['amount']));final fill=capacity<=0?0.0:(stock/capacity).clamp(0.0,1.0).toDouble();return Directionality(textDirection:TextDirection.rtl,child:Scaffold(backgroundColor:_reportCream,appBar:AppBar(backgroundColor:_reportCream,elevation:0,foregroundColor:_reportInk,title:Text('حركة المخزون والمستودعات',style:TextStyle(fontWeight:FontWeight.w900)),actions:[IconButton(onPressed:_load,tooltip:'تحديث',icon:Icon(Icons.refresh_rounded)),Padding(padding:EdgeInsetsDirectional.only(end:10),child:ReportPdfLongPress(
  onLongPress: () => ReportPdfPreviewService.shareOnLongPress(_print),
  child: FilledButton.icon(onPressed:_print,style:FilledButton.styleFrom(backgroundColor:_reportOliveDark,foregroundColor:Colors.white,shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(13))),icon:Icon(Icons.picture_as_pdf_rounded,size:18),label:Text('PDF')),
))]),body:loading?Center(child:CircularProgressIndicator()):error!=null?ErrorBox(error!):ListView(padding:EdgeInsets.fromLTRB(18,4,18,30),children:[Container(padding:EdgeInsets.all(21),decoration:BoxDecoration(gradient:LinearGradient(colors:[_reportOliveDark,_reportOlive]),borderRadius:BorderRadius.circular(27)),child:Row(children:[Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text('لوحة المستودع الرئيسي',style:TextStyle(color:Colors.white.withValues(alpha: .72),fontSize:12)),SizedBox(height:6),Text('حركة مخزون الديزل',style:TextStyle(color:Colors.white,fontSize:23,fontWeight:FontWeight.w900)),SizedBox(height:7),Text('التوريد والاستهلاك والتسليم والسلف في سجل واحد',style:TextStyle(color:Colors.white.withValues(alpha: .82),fontSize:11))]),),Icon(Icons.inventory_2_rounded,color:Colors.white,size:46)])),SizedBox(height:14),Container(padding:EdgeInsets.all(14),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(20),border:Border.all(color:_reportLine)),child:Column(children:[TextField(onChanged:(x)=>setState(()=>search=x),decoration:InputDecoration(labelText:'بحث في نوع الحركة أو المستفيد أو الملاحظات',prefixIcon:Icon(Icons.search_rounded),border:OutlineInputBorder())),SizedBox(height:10),Wrap(spacing:8,runSpacing:8,children:[DropdownButtonFormField<String>(initialValue:kind,items:[DropdownMenuItem<String>(value:null,child:Text('كل أنواع الحركة')),for(final x in ['receipt','opening_balance','correction','delivery','advance','consumption'])DropdownMenuItem(value:x,child:Text(_kind(x)))],onChanged:(x)=>setState(()=>kind=x),decoration:InputDecoration(labelText:'نوع الحركة',border:OutlineInputBorder())),OutlinedButton.icon(onPressed:()=>_pick(true),icon:Icon(Icons.calendar_today_rounded,size:16),label:Text(from==null?'من تاريخ':'من ${_date(from)}')),OutlinedButton.icon(onPressed:()=>_pick(false),icon:Icon(Icons.event_rounded,size:16),label:Text(to==null?'إلى تاريخ':'إلى ${_date(to)}')),
        ...reportQuickRangeButtons(
          context,
          onSelected: (rangeFrom, rangeTo) {
            setState(() { from = rangeFrom; to = rangeTo; });
            _load();
          },
        ),if(from!=null||to!=null||kind!=null)TextButton(onPressed:(){setState((){from=null;to=null;kind=null;});},child:Text('مسح الفلاتر'))])])),SizedBox(height:12),Container(padding:EdgeInsets.all(17),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(20),border:Border.all(color:_reportLine)),child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Row(children:[Icon(Icons.water_drop_rounded,color:_reportOliveDark),SizedBox(width:7),Text('الرصيد الحالي في المستودع',style:TextStyle(fontWeight:FontWeight.w800)),Spacer(),Text('${stock.toStringAsFixed(2)} لتر',style:TextStyle(color:_reportOliveDark,fontWeight:FontWeight.w900,fontSize:19))]),if(capacity>0)Padding(padding:EdgeInsets.only(top:10),child:ClipRRect(borderRadius:BorderRadius.circular(6),child:LinearProgressIndicator(value:fill,minHeight:8,backgroundColor:_reportCream,color:_reportOliveDark))),if(capacity>0)Padding(padding:EdgeInsets.only(top:5),child:Text('السعة ${capacity.toStringAsFixed(2)} لتر',style:TextStyle(color:_reportInk.withValues(alpha: .55),fontSize:10)))])),SizedBox(height:12),Row(children:[_kpi('عدد الحركات','${v.length}',Icons.format_list_numbered_rounded,_reportOliveDark),SizedBox(width:8),_kpi('الوارد','${incoming.toStringAsFixed(2)} لتر',Icons.south_west_rounded,_reportGreen),SizedBox(width:8),_kpi('المصروف','${outgoing.toStringAsFixed(2)} لتر',Icons.north_east_rounded,_reportOrange)]),SizedBox(height:10),Row(children:[_kpi('قيمة الحركات',money(amount),Icons.payments_rounded,_reportOliveDark),SizedBox(width:8),_kpi('نتائج العرض','${v.length}',Icons.filter_alt_rounded,_reportOliveDark),SizedBox(width:8),_kpi('حالة المخزون',capacity>0?'${(fill*100).toStringAsFixed(0)}%':'مفتوح',Icons.speed_rounded,_reportGreen)]),SizedBox(height:18),Row(children:[Icon(Icons.view_list_rounded,color:_reportOliveDark),SizedBox(width:8),Text('سجل حركة المستودع',style:TextStyle(fontWeight:FontWeight.w900,fontSize:19,color:_reportInk)),Spacer(),Text('${v.length} حركة',style:TextStyle(color:_reportInk.withValues(alpha: .55),fontSize:12))]),SizedBox(height:10),if(v.isEmpty)Container(padding:EdgeInsets.all(30),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(20)),child:Column(children:[Icon(Icons.inbox_rounded,size:42,color:_reportOlive),SizedBox(height:8),Text('لا توجد حركات مخزون مطابقة للفلاتر')]))else ...[for(final x in v.take(300))_card(x)]])));}
}

class ExpensesDetailedReportPage extends StatefulWidget {
  final StationRepository r;
  final bool autoSelectPeriod;final DateTime? initialFrom,initialTo;final String? initialCategory,initialStatus;final String? initialExpenseSystemType;final bool allowSourceSwitch;
  const ExpensesDetailedReportPage(this.r,{this.initialFrom,this.initialTo,this.initialCategory,this.initialStatus,this.initialExpenseSystemType,this.allowSourceSwitch=false,this.autoSelectPeriod = true, super.key});
  @override State<ExpensesDetailedReportPage> createState()=>_ExpensesDetailedReportState();
}
class _ExpensesDetailedReportState extends State<ExpensesDetailedReportPage>{
  List<Map<String,Object?>> rows=[];DateTime? from,to;String? category,status;String expenseSystemType='all';String search='';bool loading=true;String? error;
  @override void initState(){
    super.initState();
    from=widget.initialFrom;
    to=widget.initialTo;
    
    category=widget.initialCategory;status=widget.initialStatus;expenseSystemType=widget.initialExpenseSystemType??'all';
    
    _initializeAutomaticReportRange(
      repository: widget.r,
      enableAutomatic: widget.autoSelectPeriod,
      initialFrom: widget.initialFrom,
      initialTo: widget.initialTo,
      stillMounted: () => mounted,
      maySetDefault: () => from == null && to == null,
      apply: (period) => setState(() { from=period.from; to=period.to; }),
      load: _load,
      systemType: null,
    );
  }
  DateTime? get initialFrom=>widget.initialFrom;DateTime? get initialTo=>widget.initialTo;
  Future<void> _load()async{if(mounted)setState((){loading=true;error=null;});try{final x=await widget.r.expenseDetails(from:from,to:to,category:category,status:status,expenseSystemType:expenseSystemType);if(mounted)setState((){rows=x;loading=false;});}catch(e){if(mounted)setState((){error=friendlyError(e);loading=false;});}}
  Future<void> _pick(bool start)async{final d=await showDatePicker(context:context,firstDate:DateTime(2020),lastDate:DateTime(2100),initialDate:(start?from:to)??AppClock.now(),locale:const Locale('ar'));if(d!=null){setState((){if(start) {
    from=d;
  } else {
    to=d;
  }});await _load();}}
  Future<void> _print()async{try{const reportTitle='تقرير المصروفات التفصيلي — جميع الأنواع';await ReportService(widget.r).printPdf('expenses',from:from,to:to,category:category,status:status,expenseSystemType:expenseSystemType,sourceRows:rows,reportTitleOverride:reportTitle,fileNameOverride:reportTitle);}catch(e){if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(friendlyError(e))));}}
  int _n(Object? v)=>(v as num?)?.round()??0;
  String _date(Object? v){final d=DateTime.tryParse('$v');return d==null?'—':'${d.day}/${d.month}/${d.year}';}
  String _time(Object? v){final d=DateTime.tryParse('$v');return d==null?'':'${d.hour.toString().padLeft(2,'0')}:${d.minute.toString().padLeft(2,'0')}';}
  List<Map<String,Object?>> get visible{final q=search.trim().toLowerCase();return q.isEmpty?rows:rows.where((x)=>'${x['title']??''} ${x['notes']??''} ${x['category']??''} ${x['method_name']??''} ${x['cashbox_name']??''}'.toLowerCase().contains(q)).toList();}
  Color _statusColor(Object? v)=>'$v'=='posted'?_reportGreen:'$v'=='cancelled'?_reportOrange:_reportOliveDark;
  Widget _kpi(String label,String value,IconData icon,Color color)=>Expanded(child:Container(padding:EdgeInsets.all(14),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(19),border:Border.all(color:_reportLine)),child:Row(children:[Container(width:40,height:40,decoration:BoxDecoration(color:color.withValues(alpha: .12),borderRadius:BorderRadius.circular(12)),child:Icon(icon,color:color,size:20)),SizedBox(width:9),Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text(label,style:TextStyle(color:_reportInk.withValues(alpha: .55),fontSize:10)),SizedBox(height:3),Text(value,style:TextStyle(color:_reportInk,fontSize:15,fontWeight:FontWeight.w900))]))])));
  Widget _card(Map<String,Object?> x){final id=x['id'];final color=_statusColor(x['status']);return InkWell(onTap:id is int?()=>Navigator.push(context,MaterialPageRoute(builder:(_)=>RecordDetailsPage(widget.r,kind:'expense',id:id,title:'تفاصيل المصروف'))):null,borderRadius:BorderRadius.circular(21),child:Container(margin:EdgeInsets.only(bottom:11),padding:EdgeInsets.all(16),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(21),border:Border.all(color:_reportLine)),child:Column(children:[Row(children:[Container(width:46,height:46,decoration:BoxDecoration(color:_reportCream,borderRadius:BorderRadius.circular(14)),child:Icon(_expenseIcon('${x['category']}'),color:_reportOliveDark)),SizedBox(width:11),Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text('${x['title']??'مصروف تشغيلي'}',maxLines:1,overflow:TextOverflow.ellipsis,style:TextStyle(color:_reportInk,fontWeight:FontWeight.w900,fontSize:16)),SizedBox(height:4),Text('${(x['category_name_snapshot']?.toString().trim().isNotEmpty ?? false) ? x['category_name_snapshot'] : categoryName('${x['category']}')} • ${_date(x['date'])} ${_time(x['date'])}',style:TextStyle(color:_reportInk.withValues(alpha: .58),fontSize:11))])),Text(money(_n(x['amount'])),style:TextStyle(color:_reportOrange,fontWeight:FontWeight.w900,fontSize:17))]),SizedBox(height:11),Row(children:[_tag(Icons.category_outlined,categoryName('${x['category']}')),_tag(Icons.payments_outlined,'${x['method_name']??'طريقة غير محددة'}'),_tag(Icons.account_balance_wallet_outlined,'${x['cashbox_name']??'صندوق غير محدد'}'),Spacer(),Container(padding:EdgeInsets.symmetric(horizontal:9,vertical:5),decoration:BoxDecoration(color:color.withValues(alpha: .12),borderRadius:BorderRadius.circular(9)),child:Text(statusName(x['status']),style:TextStyle(color:color,fontWeight:FontWeight.w900,fontSize:10)))])])));}
  IconData _expenseIcon(String k)=>switch(k){'fuel'=>Icons.local_gas_station_rounded,'maintenance'=>Icons.build_rounded,'parts'=>Icons.settings_rounded,'oil'||'grease'=>Icons.opacity_rounded,'transport'=>Icons.local_shipping_rounded,'workers'||'partners'=>Icons.groups_rounded,_=>Icons.receipt_long_rounded};
  Widget _tag(IconData icon,String text)=>Padding(padding:EdgeInsetsDirectional.only(end:9),child:Row(mainAxisSize:MainAxisSize.min,children:[Icon(icon,size:14,color:_reportOlive),SizedBox(width:4),Text(text,style:TextStyle(color:_reportInk.withValues(alpha: .62),fontSize:10))]));
  @override Widget build(BuildContext context){final total=rows.fold<int>(0,(s,x)=>s+_n(x['amount']));final posted=rows.where((x)=>x['status']=='posted').fold<int>(0,(s,x)=>s+_n(x['amount']));final cancelled=rows.where((x)=>x['status']=='cancelled').length;return Directionality(textDirection:TextDirection.rtl,child:Scaffold(backgroundColor:_reportCream,appBar:AppBar(backgroundColor:_reportCream,elevation:0,foregroundColor:_reportInk,title:Text(expenseSystemType=='diesel'?'مصروفات تشغيل الديزل':expenseSystemType=='solar'?'مصروفات المنظومة الشمسية':'مصروفات الديزل والشمس معًا',style:TextStyle(fontWeight:FontWeight.w900)),actions:[IconButton(onPressed:_load,tooltip:'تحديث',icon:Icon(Icons.refresh_rounded)),Padding(padding:EdgeInsetsDirectional.only(end:10),child:ReportPdfLongPress(
  onLongPress: () => ReportPdfPreviewService.shareOnLongPress(_print),
  child: FilledButton.icon(onPressed:_print,style:FilledButton.styleFrom(backgroundColor:_reportOliveDark,foregroundColor:Colors.white,shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(13))),icon:Icon(Icons.picture_as_pdf_rounded,size:18),label:Text('PDF')),
))]),body:loading?Center(child:CircularProgressIndicator()):error!=null?ErrorBox(error!):ListView(padding:EdgeInsets.fromLTRB(18,4,18,30),children:[Container(padding:EdgeInsets.all(21),decoration:BoxDecoration(gradient:LinearGradient(colors:[_reportOliveDark,_reportOlive]),borderRadius:BorderRadius.circular(27)),child:Row(children:[Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text('لوحة المصروفات',style:TextStyle(color:Colors.white.withValues(alpha: .72),fontSize:12)),SizedBox(height:6),Text(expenseSystemType=='diesel'?'مصروفات تشغيل الديزل':expenseSystemType=='solar'?'مصروفات المنظومة الشمسية':'مصروفات الديزل والشمس معًا',style:TextStyle(color:Colors.white,fontSize:23,fontWeight:FontWeight.w900)),SizedBox(height:7),Text('التصنيف والمبلغ والصندوق وطريقة الدفع لكل عملية',style:TextStyle(color:Colors.white.withValues(alpha: .82),fontSize:11))]),),Icon(Icons.receipt_long_rounded,color:Colors.white,size:46)])),SizedBox(height:14),Container(padding:EdgeInsets.all(14),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(20),border:Border.all(color:_reportLine)),child:Column(children:[TextField(onChanged:(v)=>setState(()=>search=v),decoration:InputDecoration(labelText:'بحث في البيان أو التصنيف أو الصندوق',prefixIcon:Icon(Icons.search_rounded),border:OutlineInputBorder())),SizedBox(height:10),Wrap(spacing:8,runSpacing:8,children:[if(widget.allowSourceSwitch)Wrap(spacing:7,runSpacing:7,children:[
ChoiceChip(label:Text('ديزل فقط'),selected:expenseSystemType=='diesel',onSelected:(v){if(v){setState(()=>expenseSystemType='diesel');_load();}}),
ChoiceChip(label:Text('شمسي فقط'),selected:expenseSystemType=='solar',onSelected:(v){if(v){setState(()=>expenseSystemType='solar');_load();}}),
ChoiceChip(label:Text('الاثنان معًا'),selected:expenseSystemType=='all',onSelected:(v){if(v){setState(()=>expenseSystemType='all');_load();}}),
]),DropdownButtonFormField<String>(initialValue:category,items:[DropdownMenuItem<String>(value:null,child:Text('كل التصنيفات')),for(final v in ['workers','partners','fuel','oil','grease','maintenance','parts','transport','admin','other'])DropdownMenuItem(value:v,child:Text(categoryName(v)))],onChanged:(v){setState(()=>category=v);_load();},decoration:InputDecoration(labelText:'التصنيف',border:OutlineInputBorder())),DropdownButtonFormField<String>(initialValue:status,items:[DropdownMenuItem<String>(value:null,child:Text('كل الحالات')),for(final v in ['posted','cancelled','new','scheduled'])DropdownMenuItem(value:v,child:Text(statusName(v)))],onChanged:(v){setState(()=>status=v);_load();},decoration:InputDecoration(labelText:'الحالة',border:OutlineInputBorder())),OutlinedButton.icon(onPressed:()=>_pick(true),icon:Icon(Icons.calendar_today_rounded,size:16),label:Text(from==null?'من تاريخ':'من ${_date(from)}')),OutlinedButton.icon(onPressed:()=>_pick(false),icon:Icon(Icons.event_rounded,size:16),label:Text(to==null?'إلى تاريخ':'إلى ${_date(to)}')),
        ...reportQuickRangeButtons(
          context,
          onSelected: (rangeFrom, rangeTo) {
            setState(() { from = rangeFrom; to = rangeTo; });
            _load();
          },
        ),if(from!=null||to!=null)TextButton(onPressed:(){setState((){from=null;to=null;});_load();},child:Text('مسح الفترة'))])])),SizedBox(height:12),Row(children:[_kpi('عدد العمليات','${rows.length}',Icons.format_list_numbered_rounded,_reportOliveDark),SizedBox(width:8),_kpi('إجمالي المصروف',money(total),Icons.payments_rounded,_reportOrange),SizedBox(width:8),_kpi('المعتمد',money(posted),Icons.check_circle_rounded,_reportGreen)]),SizedBox(height:10),Row(children:[_kpi('ملغى','$cancelled',Icons.cancel_rounded,_reportOrange),SizedBox(width:8),_kpi('نتائج العرض','${visible.length}',Icons.filter_alt_rounded,_reportOliveDark),SizedBox(width:8),_kpi('التصنيفات','${rows.map((x)=>x['category']).toSet().length}',Icons.category_rounded,_reportOliveDark)]),SizedBox(height:18),Row(children:[Icon(Icons.view_list_rounded,color:_reportOliveDark),SizedBox(width:8),Text('سجل المصروفات',style:TextStyle(fontWeight:FontWeight.w900,fontSize:19,color:_reportInk)),Spacer(),Text('${visible.length} عملية',style:TextStyle(color:_reportInk.withValues(alpha: .55),fontSize:12))]),SizedBox(height:10),if(visible.isEmpty)Container(padding:EdgeInsets.all(30),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(20)),child:Column(children:[Icon(Icons.inbox_rounded,size:42,color:_reportOlive),SizedBox(height:8),Text('لا توجد مصروفات مطابقة للفلاتر')]))else ...[for(final x in visible.take(300))_card(x)]])));}
}

class InvoicesReportPage extends StatefulWidget {
  final StationRepository r;
  final bool autoSelectPeriod;
  final DateTime? initialFrom, initialTo;
  const InvoicesReportPage(this.r, {this.initialFrom, this.initialTo, this.autoSelectPeriod = true, super.key});
  @override
  State<InvoicesReportPage> createState() => _InvoicesReportPageState();
}

class _InvoicesReportPageState extends State<InvoicesReportPage> {
  List<Map<String, Object?>> rows = [];
  List<Map<String, Object?>> downtimeRows = [];
  int standaloneReceiptTotal = 0;
  DateTime? from, to;
  String search = '';
  String hybridSourceFilter = 'all';
  int _hybridSummaryTab = 0;
  String sortKey = 'start_datetime';
  String _reportSystemType = 'diesel';
  bool ascending = false, loading = true;
  bool partialHour = true;
  bool useSpecialMinuteRateReports = false;
  String? error;

    @override
  void initState() {
    super.initState();
    from = widget.initialFrom;
    to = widget.initialTo;
    _initializeAutomaticReportRange(
      repository: widget.r,
      enableAutomatic: widget.autoSelectPeriod,
      initialFrom: widget.initialFrom,
      initialTo: widget.initialTo,
      stillMounted: () => mounted,
      maySetDefault: () => from == null && to == null,
      apply: (period) => setState(() { from = period.from; to = period.to; }),
      load: _load,
      systemType: 'all',
    );
  }

  int _n(Object? value) => value is num ? value.round() : int.tryParse('$value') ?? 0;
  String _dateLabel(DateTime? d) => d == null ? 'اختر تاريخًا' : DateFormat('yyyy/MM/dd').format(d);

  String _arabicWeekday(DateTime date) => const [
    '', 'الاثنين', 'الثلاثاء', 'الأربعاء', 'الخميس', 'الجمعة', 'السبت', 'الأحد',
  ][date.weekday];

  String? get _todayCaption {
    final now = AppClock.now();
    final today = DateTime(now.year, now.month, now.day);
    if (from == null || to == null) return null;
    final isToday = from!.year == today.year && from!.month == today.month &&
        from!.day == today.day && to!.year == today.year &&
        to!.month == today.month && to!.day == today.day;
    if (!isToday) return null;
    return '${_arabicWeekday(today)} ${DateFormat('yyyy/MM/dd').format(today)}';
  }
  String _time(Object? value) {
    final d = DateTime.tryParse('$value');
    if (d == null) return '—';
    final hour = d.hour % 12 == 0 ? 12 : d.hour % 12;
    final periodLabel = d.hour < 12 ? 'ص' : 'م';
    return '${hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')} $periodLabel';
  }
  // عمود الدقائق في تقرير الفواتير يعرض الصافي بعد خصم الغيم للسقايات الشمسية فقط.
  // هذا للعرض والفرز في التقرير فقط؛ لا يغيّر دقائق السقاية المحفوظة أو الحسابات.
  int _invoiceNetMinutes(Map<String, Object?> row) {
    final minutes = _n(row['minutes']).clamp(0, 100000000).toInt();
    final isSolar = '${row['system_type'] ?? ''}' == 'solar' ||
        ('${row['system_type'] ?? ''}' == 'equivalent_hybrid' && row['hybrid_source'] == 'solar');
    if (!isSolar) return minutes;
    return (minutes - _n(row['cloud_minutes'])).clamp(0, 100000000).toInt();
  }

  String _hoursMinutes(Object? value) {
    final minutes = _n(value).clamp(0, 100000000);
    return '${minutes ~/ 60} ساعة و ${minutes % 60} دقيقة';
  }
  String _duration(Object? value) => _hoursMinutes(value);
  String _money(Object? value) => NumberFormat('#,##0').format(_n(value));

  Future<void> _load() async {
    if (mounted) setState(() { loading = true; error = null; });
    try {
      final settings = await widget.r.settings();
      final result = await widget.r.report('invoices', from: from, to: to, systemType: 'all');
      final receipts = await widget.r.invoiceStandaloneReceiptsTotal(from: from, to: to);
      List<Map<String,Object?>> downtimeResult = [];
      try {
        final stationId = await widget.r.accounting.currentStationId();
        final downtimeClauses = <String>['station_id=?'];
        final downtimeArgs = <Object?>[stationId];
        if (from != null) { downtimeClauses.add('start_datetime>=?'); downtimeArgs.add(from!.toIso8601String()); }
        if (to != null) { downtimeClauses.add('start_datetime<?'); downtimeArgs.add(to!.add(const Duration(days:1)).toIso8601String()); }
        downtimeResult = await widget.r.db.rawQuery(
          'SELECT * FROM downtime_records WHERE ${downtimeClauses.join(' AND ')} ORDER BY start_datetime,id',
          downtimeArgs,
        );
      } catch (_) { downtimeResult = []; }
      if (mounted) {
        setState(() {
          rows = result;
          downtimeRows = downtimeResult;
          standaloneReceiptTotal = receipts;
          _reportSystemType = settings['system_type'] ?? 'diesel';
          partialHour = settings['partial_hour'] != 'false';
          useSpecialMinuteRateReports =
              settings['work_price_report_display_special_rate'] == 'true';
          loading = false;
        });
      }
    } catch (e) {
      if (mounted) setState(() { error = friendlyError(e); loading = false; });
    }
  }

  Future<void> _pickDate(bool start) async {
    final selected = await showDatePicker(
      context: context,
      firstDate: DateTime(2020),
      lastDate: DateTime(2100),
      initialDate: (start ? from : to) ?? AppClock.now(),
      locale: const Locale('ar'),
    );
    if (selected == null) return;
    setState(() {
      if (start) {
        from = DateTime(selected.year, selected.month, selected.day);
        if (to != null && from!.isAfter(to!)) to = from;
      } else {
        to = DateTime(selected.year, selected.month, selected.day);
        if (from != null && to!.isBefore(from!)) from = to;
      }
    });
    await _load();
  }

  Future<void> _quickRange(String value) async {
    final now = AppClock.now();
    final today = DateTime(now.year, now.month, now.day);
    final settings = await widget.r.settings();
    DateTime? start;
    if (value == 'today') {
      start = today;
    } else if (value == 'week') {
      start = PeriodRanges.weekStart(today, settings['week_start'] ?? 'saturday');
    } else if (value == 'month') {
      start = DateTime(today.year, today.month, 1);
    } else if (value == 'financial') {
      start = PeriodRanges.financialYearStart(
        today,
        settings['financial_year_start'] ?? '01-01',
      );
    }
    if (!mounted) return;
    setState(() { from = start; to = start == null ? null : today; });
    await _load();
  }

  List<Map<String, Object?>> get visible {
    final query = search.trim().toLowerCase();
    final filtered = rows.where((row) {
      final source = '${row['hybrid_source'] ?? ''}';
      if (hybridSourceFilter != 'all' && source != hybridSourceFilter) return false;
      if (query.isEmpty) return true;
      return '${row['party_name'] ?? ''} ${row['notes'] ?? ''}'.toLowerCase().contains(query);
    }).toList();
    int compare(Map<String, Object?> a, Map<String, Object?> b) {
      if (sortKey == 'party_name' || sortKey == 'notes' || sortKey == 'hybrid_source') {
        return '${a[sortKey] ?? ''}'.toLowerCase().compareTo('${b[sortKey] ?? ''}'.toLowerCase());
      }
      if (sortKey == 'start_datetime' || sortKey == 'end_datetime') {
        return '${a[sortKey] ?? ''}'.compareTo('${b[sortKey] ?? ''}');
      }
      if (sortKey == 'minutes') {
        return _invoiceNetMinutes(a).compareTo(_invoiceNetMinutes(b));
      }
      if (sortKey == 'total_amount') {
        return _amountAfterCloud(a).compareTo(_amountAfterCloud(b));
      }
      return _n(a[sortKey]).compareTo(_n(b[sortKey]));
    }
    filtered.sort((a, b) => ascending ? compare(a, b) : compare(b, a));
    return filtered;
  }

  int get totalMinutes => visible.fold<int>(0, (sum, row) => sum + _invoiceNetMinutes(row));
  int get totalCloudMinutes => visible.fold<int>(0, (sum, row) =>
      sum + (('${row['system_type'] ?? ''}' == 'solar' ||
          ('${row['system_type'] ?? ''}' == 'equivalent_hybrid' && row['hybrid_source'] == 'solar'))
          ? _n(row['cloud_minutes']) : 0));
  int _hourlyAmount(Map<String, Object?> row, {required bool beforeCloud}) {
    final type = '${row['system_type'] ?? ''}';
    final rate = type == 'solar' || (type == 'equivalent_hybrid' && row['hybrid_source'] == 'solar')
        ? _n(row['solar_hourly_rate_snapshot'])
        : type == 'equivalent_hybrid'
            ? (row['hybrid_source'] == 'diesel'
                ? _n(row['hybrid_diesel_hourly_rate_snapshot'])
                : _n(row['third_type_hourly_rate_snapshot']))
            : _n(row['water_hourly_rate_snapshot']);
    final minutes = beforeCloud
        ? _n(row['minutes'])
        : _n(row['chargeable_minutes'] ?? (_n(row['minutes']) - _n(row['cloud_minutes'])));
    if (rate <= 0) {
      final savedBase = _n(row['work_base_water_amount_snapshot']);
      return (savedBase > 0 ? savedBase : _n(row['total_amount']) - _n(row['diesel_amount'])) +
          _n(row['diesel_amount']);
    }
    return AccountingCalculations.amountForMinutes(
          minutes.clamp(0, 100000000).toInt(), rate, 'up', partialHour,
        ) +
        _n(row['diesel_amount']);
  }

  int _reportAmount(Map<String, Object?> row, {required bool beforeCloud}) {
    if (_n(row['partner_calculation_override_enabled_snapshot']) == 1) {
      final savedBasis = _n(row['partner_calculation_amount_snapshot']);
      if (!beforeCloud) return savedBasis;
      final partnerRate = _n(row['partner_hourly_rate_snapshot']);
      if (partnerRate <= 0) return savedBasis;
      return AccountingCalculations.amountForMinutes(
        _n(row['minutes']).clamp(0, 100000000).toInt(),
        partnerRate,
        'up',
        partialHour,
      );
    }
    final minutes = beforeCloud
        ? _n(row['minutes'])
        : _n(row['chargeable_minutes'] ?? (_n(row['minutes']) - _n(row['cloud_minutes'])));
    final isBeneficiary = row['beneficiary_id'] != null;
    if (useSpecialMinuteRateReports && isBeneficiary) {
      final savedRate = _n(row['work_minute_rate_snapshot']);
      final rate = savedRate;
      if (rate > 0) {
        return ReportMinutePricing.amountAtMinuteRate(
              minutes.clamp(0, 100000000).toInt(), rate,
            ) +
            _n(row['diesel_amount']);
      }
    }
    return _hourlyAmount(row, beforeCloud: beforeCloud);
  }

  int _amountBeforeCloud(Map<String, Object?> row) =>
      _reportAmount(row, beforeCloud: true);
  int _amountAfterCloud(Map<String, Object?> row) =>
      _reportAmount(row, beforeCloud: false);
  int get totalAmountBeforeCloud =>
      visible.fold<int>(0, (sum, row) => sum + _amountBeforeCloud(row));
  int get totalCloudDeduction =>
      (totalAmountBeforeCloud - totalAmount).clamp(0, 1 << 62).toInt();
  int get totalAmount =>
      visible.fold<int>(0, (sum, row) => sum + _amountAfterCloud(row));
  int get totalPaid =>
      visible.fold<int>(0, (sum, row) => sum + _n(row['paid_amount'])) +
      (hybridSourceFilter == 'all' ? standaloneReceiptTotal : 0);
  int get totalOriginalAmount =>
      visible.fold<int>(0, (sum, row) => sum + _n(row['total_amount']));
  int get totalWorkBasis => visible.fold<int>(0, (sum, row) =>
      sum + (row.containsKey('partner_calculation_amount_snapshot')
          ? _n(row['partner_calculation_amount_snapshot'])
          : _hourlyAmount(row, beforeCloud: false)));
  // The operational surplus is an immutable historical invoice snapshot.
  // A report display switch must never fabricate or erase that surplus.
  int get totalWorkDifference => visible.fold<int>(
      0, (sum, row) => sum + _n(row['work_difference_snapshot']));

  Future<List<Map<String, Object?>>> _pdfRows({String source = 'all'}) async =>
      source == 'all' ? visible : visible.where((row) => row['hybrid_source'] == source).toList();

  Future<void> _editInvoice(Map<String, Object?> row) async {
    final id = _n(row['invoice_id']);
    final originalStart = DateTime.tryParse('${row['start_datetime']}');
    final originalEnd = DateTime.tryParse('${row['end_datetime']}');
    if (id <= 0 || originalStart == null || originalEnd == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('تعذر قراءة بيانات السقاية للتعديل')),
      );
      return;
    }

    final selectedDate = await showDatePicker(
      context: context, firstDate: DateTime(2020), lastDate: DateTime(2100),
      initialDate: DateTime(originalStart.year, originalStart.month, originalStart.day),
      locale: const Locale('ar'), helpText: 'اختيار تاريخ السقاية',
    );
    if (selectedDate == null || !mounted) return;
    final startTime = await showTimePicker(
      context: context, initialTime: TimeOfDay.fromDateTime(originalStart), helpText: 'اختر وقت بداية السقاية',
    );
    if (startTime == null || !mounted) return;
    final endTime = await showTimePicker(
      context: context, initialTime: TimeOfDay.fromDateTime(originalEnd), helpText: 'اختر وقت نهاية السقاية',
    );
    if (endTime == null || !mounted) return;

    final start = DateTime(selectedDate.year, selectedDate.month, selectedDate.day,
        startTime.hour, startTime.minute);
    var end = DateTime(selectedDate.year, selectedDate.month, selectedDate.day,
        endTime.hour, endTime.minute);
    // Match the new-irrigation form: a finish time not later than the start
    // belongs to the following calendar day.
    if (!end.isAfter(start)) {
      end = end.add(const Duration(days: 1));
    }
    final isSolar = '${row['system_type']}' == 'solar' ||
        ('${row['system_type']}' == 'equivalent_hybrid' && row['hybrid_source'] == 'solar');
    int? cloudOverride;
    if (isSolar) {
      final input = TextEditingController(text: '${_n(row['cloud_minutes'])}');
      final minutes = await showDialog<int>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('تعديل دقائق الغيم'),
          content: TextField(
            controller: input,
            keyboardType: TextInputType.number,
            decoration: const InputDecoration(labelText: 'إجمالي دقائق الغيم', helperText: 'سيحل الإجمالي الجديد محل فترات الغيم التفصيلية السابقة'),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('إلغاء')),
            FilledButton(onPressed: () {
              final value = int.tryParse(input.text.trim());
              if (value == null || value < 0 || value > end.difference(start).inMinutes) {
                ScaffoldMessenger.of(dialogContext).showSnackBar(const SnackBar(content: Text('أدخل دقائق صحيحة لا تتجاوز مدة السقاية')));
                return;
              }
              Navigator.pop(dialogContext, value);
            }, child: const Text('متابعة')),
          ],
        ),
      );
      input.dispose();
      if (minutes == null || !mounted) return;
      if (minutes != _n(row['cloud_minutes'])) cloudOverride = minutes;
    }

    final beneficiaryAmountInput = TextEditingController(
      text: _n(row['beneficiary_amount_override_enabled_snapshot']) == 1
          ? '${_n(row['water_amount'] ?? row['total_amount'])}'
          : '',
    );
    final amountsConfirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('تعديل مبالغ السقاية'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: beneficiaryAmountInput,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(
                  labelText: 'كم سيحسب للرعوي',
                  helperText: 'المبلغ الفعلي للسقاية. اتركه فارغًا للحساب التلقائي.',
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('إلغاء')),
          FilledButton(onPressed: () => Navigator.pop(dialogContext, true), child: const Text('متابعة')),
        ],
      ),
    );
    if (amountsConfirmed != true || !mounted) {
      beneficiaryAmountInput.dispose();
      return;
    }
    int? parseOptionalAmount(TextEditingController input) {
      final value = input.text.trim();
      if (value.isEmpty) return null;
      return int.tryParse(value);
    }
    final beneficiaryAmountOverride = parseOptionalAmount(beneficiaryAmountInput);
    final invalidAmount = (beneficiaryAmountInput.text.trim().isNotEmpty &&
            (beneficiaryAmountOverride == null || beneficiaryAmountOverride < 0));

    beneficiaryAmountInput.dispose();
    if (invalidAmount) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('أدخل مبلغًا صحيحًا غير سالب، أو اتركه فارغًا للحساب التلقائي')),
      );
      return;
    }

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('تأكيد تعديل السقاية'),
        content: Text('سيعاد احتساب مدة السقاية ومبالغها وقيودها واستحقاقاتها.\nمن: ${DateFormat('yyyy/MM/dd HH:mm').format(start)}\nإلى: ${DateFormat('yyyy/MM/dd HH:mm').format(end)}'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('إلغاء')),
          FilledButton(onPressed: () => Navigator.pop(dialogContext, true), child: const Text('تأكيد التعديل')),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    try {
      final newTotal = await widget.r.accounting.updateIrrigationBasic(
        id: id,
        start: start,
        end: end,
        cloudMinutesOverride: cloudOverride,
        beneficiaryAmountOverride: beneficiaryAmountOverride,
        updateBeneficiaryAmount: true,
      );
      if (!mounted) return;
      final paid = _n(row['paid_amount']);
      final partyLabel = row['worker_id'] != null
          ? 'العامل'
          : row['partner_id'] != null
              ? 'الشريك'
              : 'المستفيد';
      final message = paid > newTotal
          ? 'تم تعديل السقاية. المدفوعات المسجلة تتجاوز القيمة الجديدة بمقدار ${_money(paid - newTotal)}. لم يُسوَّ الفرق تلقائيًا؛ راجع كشف حساب $partyLabel للتحقق من أثره على الرصيد.'
          : 'تم تعديل السقاية وتحديث القيود والحركات التابعة.';
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(message)),
      );
      await _load();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(friendlyError(e))),
      );
    }
  }

  Future<void> _previewPdf() async {
    try {
      final bytes = await ReportService(widget.r).invoicesPdf(rows: await _pdfRows(), from: from, to: to, hybridSourceFilter: hybridSourceFilter == 'all' ? null : hybridSourceFilter);
      if (!mounted) return;
      await ReportPdfPreviewService.open(
        bytes: bytes,
        suggestedName: 'تقرير الفواتير',
      );
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(friendlyError(e))));
    }
  }

  Future<void> _printPdf() async {
    try {
      await ReportService(widget.r).printInvoicesPdf(rows: await _pdfRows(), from: from, to: to, hybridSourceFilter: hybridSourceFilter == 'all' ? null : hybridSourceFilter);
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(friendlyError(e))));
    }
  }

  Future<void> _sharePdf() async {
    try {
      await ReportService(widget.r).shareInvoicesPdf(rows: await _pdfRows(), from: from, to: to, hybridSourceFilter: hybridSourceFilter == 'all' ? null : hybridSourceFilter);
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(friendlyError(e))));
    }
  }

  Widget _summaryCard(String title, String value, IconData icon, Color color, int delay) =>
      AnimatedContainer(
        duration: Duration(milliseconds: 220 + delay * 35),
        curve: Curves.easeOutCubic,
        padding: const EdgeInsets.all(13),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(22),
          gradient: LinearGradient(
            begin: Alignment.topRight,
            end: Alignment.bottomLeft,
            colors: [color.withValues(alpha: .10), _reportSurface, _reportSurface],
          ),
          border: Border.all(color: color.withValues(alpha: .18)),
          boxShadow: [
            BoxShadow(color: color.withValues(alpha: .10), blurRadius: 18, offset: const Offset(0, 6)),
            BoxShadow(color: _reportInk.withValues(alpha: .035), blurRadius: 5, offset: const Offset(0, 2)),
          ],
        ),
        child: Row(children: [
          Container(
            width: 42, height: 42,
            decoration: BoxDecoration(
              gradient: LinearGradient(colors: [color.withValues(alpha: .18), color.withValues(alpha: .08)]),
              borderRadius: BorderRadius.circular(15),
              border: Border.all(color: color.withValues(alpha: .12)),
            ),
            child: Icon(icon, color: color, size: 21),
          ),
          const SizedBox(width: 10),
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(title, style: TextStyle(color: _reportInk.withValues(alpha: .62), fontSize: 10, fontWeight: FontWeight.w800), maxLines: 2, overflow: TextOverflow.ellipsis),
            const SizedBox(height: 5),
            Text(value, style: TextStyle(color: _reportInk, fontSize: 16, fontWeight: FontWeight.w900, letterSpacing: .1), maxLines: 2, overflow: TextOverflow.ellipsis),
          ])),
          Container(width: 3, height: 32, decoration: BoxDecoration(color: color.withValues(alpha: .65), borderRadius: BorderRadius.circular(8))),
        ]),
      );

  bool get _showInvoiceCloud => DieselReportColumns.invoiceHasCloud(visible, _reportSystemType);
  List<String> get _invoiceColumnKeys => [
    'invoice_id', 'party_name',
    if (_reportSystemType == 'equivalent_hybrid') 'hybrid_source',
    'start_datetime', 'end_datetime', 'minutes',
    if (_showInvoiceCloud) 'cloud_minutes',
    'total_amount', 'paid_amount', 'notes',
  ];

  void _sort(int column, bool ascendingValue) {
    final keys = _invoiceColumnKeys;
    setState(() {
      sortKey = keys[column];
      ascending = ascendingValue;
    });
  }

  @override
  Widget build(BuildContext context) {
    final data = visible;
    final showCloud = _showInvoiceCloud;
    final isHybridType3 = _reportSystemType == 'equivalent_hybrid';
    final sortIndex = _invoiceColumnKeys.indexOf(sortKey);
    return Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(
        backgroundColor: _reportCream,
        appBar: AppBar(
          backgroundColor: _reportCream,
          foregroundColor: _reportInk,
          elevation: 0,
          title: const Text('تقرير الفواتير', style: TextStyle(fontWeight: FontWeight.w900)),
          actions: [
            IconButton(onPressed: _load, tooltip: 'تحديث', icon: const Icon(Icons.refresh_rounded)),
            ReportPdfLongPress(
  onLongPress: () => ReportPdfPreviewService.shareOnLongPress(_previewPdf),
  child: IconButton(onPressed: _previewPdf, icon: const Icon(Icons.picture_as_pdf_rounded)),
),
          ],
        ),
        body: loading
            ? const Center(child: CircularProgressIndicator())
            : error != null
                ? ErrorBox(error!)
                : ListView(
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 28),
                    children: [
                      Container(
                        padding: const EdgeInsets.all(22),
                        decoration: BoxDecoration(
                          gradient: LinearGradient(colors: [_reportOliveDark, _reportOlive]),
                          borderRadius: BorderRadius.circular(26),
                        ),
                        child: Row(children: [
                          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                            Text('تقارير التحصيل والتشغيل', style: TextStyle(color: Colors.white.withValues(alpha: .72), fontSize: 12)),
                            const SizedBox(height: 6),
                            const Text('تقرير الفواتير', style: TextStyle(color: Colors.white, fontSize: 24, fontWeight: FontWeight.w900)),
                            const SizedBox(height: 7),
                            Text('عرض الساعات والمبالغ المسلّمة لكل سقاية', style: TextStyle(color: Colors.white.withValues(alpha: .84), fontSize: 11)),
                            if (_todayCaption != null) ...[
                              const SizedBox(height: 7),
                              Text(_todayCaption!, style: const TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.w900)),
                            ],
                          ])),
                          const Icon(Icons.receipt_long_rounded, color: Colors.white, size: 44),
                        ]),
                      ),
                      const SizedBox(height: 14),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
                        child: Text(
                          useSpecialMinuteRateReports
                              ? 'عرض التقرير: سعر الدقيقة الخاص'
                              : 'عرض التقرير: سعر الساعة العام',
                          style: TextStyle(
                            fontFamily: null,
                            color: _reportOliveDark, fontWeight: FontWeight.w800),
                        ),
                      ),
                      LayoutBuilder(builder: (context, constraints) {
                        final compact = constraints.maxWidth < 650;
                        final solarRows = visible.where((row) => row['hybrid_source'] == 'solar').toList();
                        final dieselRows = visible.where((row) => row['hybrid_source'] == 'diesel').toList();
                        int sourceAmount(List<Map<String, Object?>> sourceRows) => sourceRows.fold<int>(0, (sum, row) => sum + _amountAfterCloud(row));
                        int sourcePaid(List<Map<String, Object?>> sourceRows) => sourceRows.fold<int>(0, (sum, row) => sum + _n(row['paid_amount']));
                        int sourceMinutes(List<Map<String, Object?>> sourceRows) => sourceRows.fold<int>(0, (sum, row) => sum + _invoiceNetMinutes(row));
                        final cards = [
                          if (isHybridType3) ...[
                            _summaryCard('☀️ السقايات الشمسية', '${solarRows.length} سقاية', Icons.sunny, _reportGreen, 0),
                            _summaryCard('الشمس: الدقائق الصافية', _hoursMinutes(sourceMinutes(solarRows)), Icons.timer_rounded, _reportGreen, 1),
                            _summaryCard('الشمس: قيمة الفواتير', '${_money(sourceAmount(solarRows))} ريال', Icons.receipt_long_rounded, _reportGreen, 2),
                            _summaryCard('الشمس: المسلّمة', '${_money(sourcePaid(solarRows))} ريال', Icons.payments_rounded, _reportGreen, 3),
                            _summaryCard('⛽ سقايات الديزل', '${dieselRows.length} سقاية', Icons.local_gas_station, _reportOrange, 4),
                            _summaryCard('الديزل: الدقائق', _hoursMinutes(sourceMinutes(dieselRows)), Icons.timer_rounded, _reportOrange, 5),
                            _summaryCard('الديزل: قيمة الفواتير', '${_money(sourceAmount(dieselRows))} ريال', Icons.receipt_long_rounded, _reportOrange, 6),
                            _summaryCard('الديزل: المسلّمة', '${_money(sourcePaid(dieselRows))} ريال', Icons.payments_rounded, _reportOrange, 7),
                          ],
                          if (isHybridType3) _summaryCard('إجمالي عدد الفواتير', '${visible.length} فاتورة', Icons.receipt_long_rounded, _reportOliveDark, 8),






                          _summaryCard('إجمالي الساعات والدقائق', _hoursMinutes(totalMinutes), Icons.timer_rounded, _reportOliveDark, 9),
                          _summaryCard('دقائق خصم الغيم', _duration(totalCloudMinutes), Icons.cloud_rounded, _reportOliveDark, 9),
                          _summaryCard('الإيرادات قبل خصم الغيم', '${_money(totalAmountBeforeCloud)} ريال', Icons.price_check_rounded, _reportGreen, 10),
                          _summaryCard('قيمة خصم الغيم', '${_money(totalCloudDeduction)} ريال', Icons.remove_circle_outline_rounded, _reportOrange, 3),
                          _summaryCard('الإيرادات بعد خصم الغيم', '${_money(totalAmount)} ريال', Icons.receipt_long_rounded, _reportGreen, 4),
                          _summaryCard('المسلّمة', '${_money(totalPaid)} ريال', Icons.payments_rounded, _reportOrange, 11),
                          if (isHybridType3) _summaryCard('المتبقي الإجمالي', '${_money(totalOriginalAmount - totalPaid)} ريال', Icons.account_balance_wallet_rounded, _reportOrange, 12),
                          if (isHybridType3) _summaryCard('استهلاك الديزل (لتر)', DieselQuantity.format(dieselRows.fold<num>(0, (sum, row) => sum + ((row['diesel_consumption_liters'] as num?) ?? 0))), Icons.local_gas_station, _reportOrange, 13),
                        ];
                        final selectedCards = isHybridType3
                            ? (_hybridSummaryTab == 0
                                ? cards.take(4).toList()
                                : _hybridSummaryTab == 1
                                    ? cards.skip(4).take(4).toList()
                                    : cards.skip(8).toList())
                            : cards;
                        return Container(
                          padding: const EdgeInsets.all(14),
                          decoration: BoxDecoration(
                            color: _reportSurface,
                            borderRadius: BorderRadius.circular(24),
                            border: Border.all(color: _reportLine),
                            boxShadow: [
                              BoxShadow(
                                color: _reportOliveDark.withValues(alpha: .08),
                                blurRadius: 18,
                                offset: const Offset(0, 5),
                              ),
                            ],
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Row(
                                children: [
                                  Container(
                                    padding: const EdgeInsets.all(9),
                                    decoration: BoxDecoration(
                                      color: _reportOliveDark.withValues(alpha: .09),
                                      borderRadius: BorderRadius.circular(12),
                                    ),
                                    child: Icon(Icons.analytics_rounded, color: _reportOliveDark),
                                  ),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: Text(
                                      'ملخص التقرير',
                                      style: TextStyle(
                                        color: _reportInk,
                                        fontSize: 16,
                                        fontWeight: FontWeight.w900,
                                      ),
                                    ),
                                  ),
                                  Text(
                                    '${selectedCards.length} بطاقة',
                                    style: TextStyle(color: _reportInk.withValues(alpha: .55), fontSize: 11),
                                  ),
                                ],
                              ),
                              if (isHybridType3) ...[
                                const SizedBox(height: 12),
                                SegmentedButton<int>(
                                  segments: const [
                                    ButtonSegment(value: 0, label: Text('الشمس'), icon: Icon(Icons.sunny)),
                                    ButtonSegment(value: 1, label: Text('الديزل'), icon: Icon(Icons.local_gas_station)),
                                    ButtonSegment(value: 2, label: Text('الإجمالي'), icon: Icon(Icons.analytics_outlined)),
                                  ],
                                  selected: {_hybridSummaryTab},
                                  onSelectionChanged: (values) => setState(() => _hybridSummaryTab = values.first),
                                ),
                              ],
                              const SizedBox(height: 12),
                              Wrap(
                                spacing: 8,
                                runSpacing: 8,
                                children: [
                                  for (var i = 0; i < selectedCards.length; i++)
                                    SizedBox(
                                      width: compact ? constraints.maxWidth : (constraints.maxWidth - 44) / 3,
                                      child: selectedCards[i],
                                    ),
                                ],
                              ),
                            ],
                          ),
                        );
                      }),
                      const SizedBox(height: 8),
                      Container(
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(color: _reportSurface, borderRadius: BorderRadius.circular(19), border: Border.all(color: _reportLine)),
                        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                          TextField(
                            onChanged: (value) => setState(() => search = value),
                            decoration: const InputDecoration(labelText: 'بحث باسم المستفيد أو الملاحظات', prefixIcon: Icon(Icons.search_rounded), border: OutlineInputBorder()),
                          ),
                          const SizedBox(height: 10),
                          Wrap(spacing: 8, runSpacing: 8, children: [
                            ChoiceChip(label: const Text('كل الفترات'), selected: from == null && to == null, onSelected: (_) => _quickRange('all')),
                            OutlinedButton.icon(onPressed: () => _pickDate(true), icon: const Icon(Icons.calendar_today_rounded, size: 16), label: Text('من: ${_dateLabel(from)}')),
                            OutlinedButton.icon(onPressed: () => _pickDate(false), icon: const Icon(Icons.event_rounded, size: 16), label: Text('إلى: ${_dateLabel(to)}')),
                            ...reportQuickRangeButtons(
                              context,
                              onSelected: (rangeFrom, rangeTo) {
                                setState(() { from = rangeFrom; to = rangeTo; });
                                _load();
                              },
                            ),
                            if (from != null || to != null) TextButton(onPressed: () => _quickRange('all'), child: const Text('مسح الفترة')),
                          ]),
                        ]),
                      ),
                      const SizedBox(height: 14),
                      if (isHybridType3) ...[
                        SegmentedButton<String>(
                          segments: const [
                            ButtonSegment(value: 'all', label: Text('الكل'), icon: Icon(Icons.all_inclusive)),
                            ButtonSegment(value: 'solar', label: Text('شمسي'), icon: Icon(Icons.sunny)),
                            ButtonSegment(value: 'diesel', label: Text('ديزل'), icon: Icon(Icons.local_gas_station)),
                          ],
                          selected: {hybridSourceFilter},
                          onSelectionChanged: (values) => setState(() => hybridSourceFilter = values.first),
                        ),
                        const SizedBox(height: 10),
                      ],
                      Row(children: [
                        Icon(Icons.view_list_rounded, color: _reportOliveDark),
                        const SizedBox(width: 8),
                        Text('تفاصيل الفواتير', style: TextStyle(color: _reportInk, fontSize: 18, fontWeight: FontWeight.w900)),
                        const Spacer(),
                        Text('${data.length} فاتورة', style: TextStyle(color: _reportInk.withValues(alpha: .58), fontSize: 12)),
                      ]),
                      const SizedBox(height: 10),
                      if (data.isEmpty)
                        const EmptyView('لا توجد فواتير مطابقة للفلاتر')
                      else
                        Container(
                          decoration: BoxDecoration(color: _reportSurface, borderRadius: BorderRadius.circular(18), border: Border.all(color: _reportLine)),
                          child: SingleChildScrollView(
                            scrollDirection: Axis.horizontal,
                            child: DataTable(
                              sortAscending: ascending,
                              sortColumnIndex: sortIndex < 0 ? null : sortIndex,
                              headingRowColor: WidgetStateProperty.all(_reportCream),
                              dataRowMinHeight: 52,
                              dataRowMaxHeight: 70,
                              columns: [
                                DataColumn(label: const Text('م'), onSort: _sort),
                                DataColumn(label: const Text('اسم المستفيد'), onSort: _sort),
                                if (isHybridType3) DataColumn(label: const Text('المصدر'), onSort: _sort),
                                DataColumn(label: const Text('من'), onSort: _sort),
                                DataColumn(label: const Text('إلى'), onSort: _sort),
                                DataColumn(label: const Text('إجمالي الدقائق'), onSort: _sort),
                                if (showCloud) DataColumn(label: const Text('الغيم (دقيقة)'), numeric: true, onSort: _sort),
                                DataColumn(label: const Text('القيمة الإجمالية'), numeric: true, onSort: _sort),
                                DataColumn(label: const Text('المسلّمة'), numeric: true, onSort: _sort),
                                DataColumn(label: const Text('ملاحظات'), onSort: _sort),
                                const DataColumn(label: Text('إجراء')),
                              ],
                              rows: [
                                for (var i = 0; i < data.length; i++)
                                  DataRow(
                                    color: WidgetStateProperty.resolveWith((states) => i.isEven ? _reportSurface : _reportCream.withValues(alpha: .7)),
                                    cells: [
                                      DataCell(Text('${i + 1}')),
                                      DataCell(Text('${data[i]['party_name'] ?? 'غير محدد'}')),
                                      if (isHybridType3) DataCell(Text(data[i]['hybrid_source'] == 'solar' ? '☀️ شمسي' : data[i]['hybrid_source'] == 'diesel' ? '⛽ ديزل' : 'غير محدد')),
                                      DataCell(Text((data[i]['is_quick'] as num?)?.toInt() == 1 ? '—' : _time(data[i]['start_datetime']))),
                                      DataCell(Text((data[i]['is_quick'] as num?)?.toInt() == 1 ? '—' : _time(data[i]['end_datetime']))),
                                      DataCell(Text('${_invoiceNetMinutes(data[i])}')),
                                      if (showCloud) DataCell(Text(data[i]['system_type'] == 'diesel' || (data[i]['system_type'] == 'equivalent_hybrid' && data[i]['hybrid_source'] == 'diesel') ? '—' : '${_n(data[i]['cloud_minutes'])}')),
                                      DataCell(Text(_money(_amountAfterCloud(data[i])), style: const TextStyle(fontWeight: FontWeight.w800))),
                                      DataCell(Text(_money(data[i]['paid_amount']), style: const TextStyle(fontWeight: FontWeight.w800))),
                                      DataCell(SizedBox(width: 190, child: Text('${data[i]['notes'] ?? ''}', maxLines: 2, overflow: TextOverflow.ellipsis))),
                                      DataCell(IconButton(tooltip: 'تعديل السقاية', icon: Icon(Icons.edit_calendar_rounded, color: _reportOliveDark), onPressed: () => _editInvoice(data[i]))),
                                    ],
                                  ),
                              ],
                            ),
                          ),
                        ),
                      if (downtimeRows.isNotEmpty) ...[
                        const SizedBox(height: 12),
                        Container(
                          padding: const EdgeInsets.all(14),
                          decoration: BoxDecoration(color: _reportSurface, borderRadius: BorderRadius.circular(18), border: Border.all(color: _reportLine)),
                          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                            Row(children: [
                              Icon(Icons.pause_circle_outline_rounded, color: _reportOliveDark),
                              const SizedBox(width: 8),
                              Text('فترات الطفّي', style: TextStyle(color: _reportInk, fontSize: 17, fontWeight: FontWeight.w900)),
                              const Spacer(),
                              Text('${downtimeRows.length} سجل', style: TextStyle(color: _reportInk.withValues(alpha: .6))),
                            ]),
                            const SizedBox(height: 8),
                            for (final downtime in downtimeRows)
                              ListTile(
                                contentPadding: EdgeInsets.zero,
                                leading: const Icon(Icons.pause_circle_filled),
                                title: const Text('طافية', style: TextStyle(fontWeight: FontWeight.w800)),
                                subtitle: Text('${DateFormat('yyyy/MM/dd').format(DateTime.parse('${downtime['start_datetime']}'))} • من ${_time(downtime['start_datetime'])} إلى ${DateFormat('yyyy/MM/dd').format(DateTime.parse('${downtime['end_datetime']}'))} • ${_time(downtime['end_datetime'])}${(downtime['notes']??'').toString().trim().isEmpty?'':'\n${downtime['notes']}'}'),
                              ),
                          ]),
                        ),
                      ],
                      const SizedBox(height: 14),
                      Wrap(spacing: 10, runSpacing: 10, children: [
                        ReportPdfLongPress(
  onLongPress: () => ReportPdfPreviewService.shareOnLongPress(_previewPdf),
  child: FilledButton.icon(onPressed: _previewPdf, icon: const Icon(Icons.preview_rounded), label: const Text('معاينة PDF')),
),
                        ReportPdfLongPress(
  onLongPress: () => ReportPdfPreviewService.shareOnLongPress(_printPdf),
  child: FilledButton.icon(onPressed: _printPdf, icon: const Icon(Icons.print_rounded), label: const Text('طباعة مباشرة')),
),
                        ReportPdfLongPress(
  onLongPress: () => ReportPdfPreviewService.shareOnLongPress(_sharePdf),
  child: OutlinedButton.icon(onPressed: _sharePdf, icon: const Icon(Icons.share_rounded), label: const Text('مشاركة PDF')),
),
                      ]),
                    ],
                  ),
      ),
    );
  }
}

class IrrigationDetailedReportPage extends StatefulWidget {
  final StationRepository r;
  final bool autoSelectPeriod;final int? initialBeneficiaryId;final DateTime? initialFrom,initialTo;final String? initialSystemType;
  const IrrigationDetailedReportPage(this.r,{this.initialBeneficiaryId,this.initialFrom,this.initialTo,this.initialSystemType,this.autoSelectPeriod = true, super.key});
  @override State<IrrigationDetailedReportPage> createState()=>_IrrigationDetailedReportState();
}
class _IrrigationDetailedReportState extends State<IrrigationDetailedReportPage>{
  List<Map<String,Object?>> rows=[];DateTime? from,to;int? beneficiaryId;String systemType='all',search='';bool loading=true;String? error;
  @override void initState(){
    super.initState();
    from=widget.initialFrom;
    to=widget.initialTo;
    
    
    beneficiaryId=widget.initialBeneficiaryId;systemType=widget.initialSystemType??'all';
    _initializeAutomaticReportRange(
      repository: widget.r,
      enableAutomatic: widget.autoSelectPeriod,
      initialFrom: widget.initialFrom,
      initialTo: widget.initialTo,
      stillMounted: () => mounted,
      maySetDefault: () => from == null && to == null,
      apply: (period) => setState(() { from=period.from; to=period.to; }),
      load: _load,
      systemType: systemType,
    );
  }
  Future<void> _load()async{if(mounted)setState((){loading=true;error=null;});try{final x=await widget.r.report('irrigations',from:from,to:to,systemType:systemType);if(mounted)setState((){rows=x;loading=false;});}catch(e){if(mounted)setState((){error=friendlyError(e);loading=false;});}}
  Future<void> _pick(bool start)async{final d=await showDatePicker(context:context,firstDate:DateTime(2020),lastDate:DateTime(2100),initialDate:(start?from:to)??AppClock.now(),locale:const Locale('ar'));if(d!=null){setState((){if(start) {
    from=d;
  } else {
    to=d;
  }});await _load();}}
  Future<void> _print()async{try{await ReportService(widget.r).printPdf('irrigations',from:from,to:to,systemType:systemType,sourceRows:visible);}catch(e){if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(friendlyError(e))));}}
  int _n(Object? v)=>(v as num?)?.round()??0;
  String _date(Object? v){final d=DateTime.tryParse('$v');return d==null?'—':'${d.day}/${d.month}/${d.year}';}
  String _time(Object? v){final d=DateTime.tryParse('$v');if(d==null)return '';final h=d.hour%12==0?12:d.hour%12;final p=d.hour<12?'ص':'م';return '${h.toString().padLeft(2,'0')}:${d.minute.toString().padLeft(2,'0')} $p';}
  List<Map<String,Object?>> get visible{final q=search.trim().toLowerCase();return q.isEmpty?rows:rows.where((x)=>'${x['party_name']??''} ${x['start_datetime']??''}'.toLowerCase().contains(q)).toList();}
  Widget _kpi(String label,String value,IconData icon,Color color)=>Expanded(child:Container(padding:EdgeInsets.all(14),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(19),border:Border.all(color:_reportLine)),child:Row(children:[Container(width:40,height:40,decoration:BoxDecoration(color:color.withValues(alpha: .12),borderRadius:BorderRadius.circular(12)),child:Icon(icon,color:color,size:20)),SizedBox(width:9),Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text(label,style:TextStyle(color:_reportInk.withValues(alpha: .55),fontSize:10)),SizedBox(height:3),Text(value,style:TextStyle(color:_reportInk,fontSize:15,fontWeight:FontWeight.w900))]))])));
  Widget _card(Map<String,Object?> x){final total=_n(x['total_amount']);final paid=_n(x['paid_amount']);final due=total-paid;final cloud=_n(x['cloud_minutes'])>0;final id=x['irrigation_id'];return InkWell(onTap:id is int?()=>Navigator.push(context,MaterialPageRoute(builder:(_)=>RecordDetailsPage(widget.r,kind:'irrigation',id:id,title:'تفاصيل السقاية'))):null,borderRadius:BorderRadius.circular(21),child:Container(margin:EdgeInsets.only(bottom:11),padding:EdgeInsets.all(16),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(21),border:Border.all(color:_reportLine)),child:Column(children:[Row(children:[Container(width:48,height:48,decoration:BoxDecoration(color:_reportCream,borderRadius:BorderRadius.circular(15)),child:Icon(Icons.water_drop_rounded,color:_reportOliveDark)),SizedBox(width:12),Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text('${x['party_name']??'غير محدد'}',style:TextStyle(color:_reportInk,fontWeight:FontWeight.w900,fontSize:16)),SizedBox(height:4),Text((x['is_quick'] as num?)?.toInt() == 1 ? _date(x['date']) : '${_date(x['start_datetime'])} • ${_time(x['start_datetime'])}',style:TextStyle(color:_reportInk.withValues(alpha: .58),fontSize:11))])),if(cloud)Container(padding:EdgeInsets.symmetric(horizontal:9,vertical:6),decoration:BoxDecoration(color:_reportOrange.withValues(alpha: .12),borderRadius:BorderRadius.circular(10)),child:Text('بسعر مخفض',style:TextStyle(color:_reportOrange,fontWeight:FontWeight.w800,fontSize:10))),Icon(Icons.arrow_back_ios_new_rounded,size:15,color:_reportOlive)]),SizedBox(height:12),Row(children:[_mini('المدة','${_n(x['minutes'])} دقيقة',Icons.timer_outlined),SizedBox(width:10),_mini('الإجمالي',money(total),Icons.receipt_long_rounded),SizedBox(width:10),_mini('المدفوع',money(paid),Icons.payments_outlined)]),SizedBox(height:12),Container(padding:EdgeInsets.symmetric(horizontal:12,vertical:10),decoration:BoxDecoration(color:due>0?_reportOrange.withValues(alpha: .08):_reportGreen.withValues(alpha: .08),borderRadius:BorderRadius.circular(13)),child:Row(children:[Icon(due>0?Icons.pending_actions_rounded:Icons.check_circle_rounded,color:due>0?_reportOrange:_reportGreen,size:18),SizedBox(width:7),Text(due>0?'عليه ${money(due)}':'مكتملة السداد',style:TextStyle(color:due>0?_reportOrange:_reportGreen,fontWeight:FontWeight.w900,fontSize:12)),Spacer(),if(id is int)Text('فتح التفاصيل',style:TextStyle(color:_reportOliveDark,fontSize:11,fontWeight:FontWeight.w800))]))])));}
  Widget _mini(String label,String value,IconData icon)=>Expanded(child:Row(children:[Icon(icon,size:16,color:_reportOlive),SizedBox(width:5),Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text(label,style:TextStyle(color:_reportInk.withValues(alpha: .5),fontSize:9)),Text(value,style:TextStyle(color:_reportInk,fontWeight:FontWeight.w800,fontSize:11))]))]));
  @override Widget build(BuildContext context){final total=rows.fold<int>(0,(s,x)=>s+_n(x['total_amount']));final paid=rows.fold<int>(0,(s,x)=>s+_n(x['paid_amount']));final minutes=rows.fold<int>(0,(s,x)=>s+_n(x['minutes']));final due=total-paid;return Directionality(textDirection:TextDirection.rtl,child:Scaffold(backgroundColor:_reportCream,appBar:AppBar(backgroundColor:_reportCream,elevation:0,foregroundColor:_reportInk,title:Text('تقرير السقايات التفصيلي',style:TextStyle(fontWeight:FontWeight.w900)),actions:[IconButton(onPressed:_load,tooltip:'تحديث',icon:Icon(Icons.refresh_rounded)),Padding(padding:EdgeInsetsDirectional.only(end:10),child:ReportPdfLongPress(
  onLongPress: () => ReportPdfPreviewService.shareOnLongPress(_print),
  child: FilledButton.icon(onPressed:_print,style:FilledButton.styleFrom(backgroundColor:_reportOliveDark,foregroundColor:Colors.white,shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(13))),icon:Icon(Icons.picture_as_pdf_rounded,size:18),label:Text('PDF')),
))]),body:loading?Center(child:CircularProgressIndicator()):error!=null?ErrorBox(error!):ListView(padding:EdgeInsets.fromLTRB(18,4,18,30),children:[Container(padding:EdgeInsets.all(21),decoration:BoxDecoration(gradient:LinearGradient(colors:[_reportOliveDark,_reportOlive]),borderRadius:BorderRadius.circular(27)),child:Row(children:[Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text('لوحة التشغيل والتحصيل',style:TextStyle(color:Colors.white.withValues(alpha: .72),fontSize:12)),SizedBox(height:6),Text('تفاصيل السقايات',style:TextStyle(color:Colors.white,fontSize:23,fontWeight:FontWeight.w900)),SizedBox(height:7),Text('المدة والإجمالي والمدفوع والرصيد لكل عملية',style:TextStyle(color:Colors.white.withValues(alpha: .82),fontSize:11))]),),Icon(Icons.water_drop_rounded,color:Colors.white,size:46)])),SizedBox(height:14),Container(padding:EdgeInsets.all(14),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(20),border:Border.all(color:_reportLine)),child:Column(children:[TextField(onChanged:(v)=>setState(()=>search=v),decoration:InputDecoration(labelText:'بحث باسم المستفيد أو التاريخ',prefixIcon:Icon(Icons.search_rounded),border:OutlineInputBorder())),SizedBox(height:10),Wrap(spacing:8,runSpacing:8,children:[OutlinedButton.icon(onPressed:()=>_pick(true),icon:Icon(Icons.calendar_today_rounded,size:16),label:Text(from==null?'من تاريخ':'من ${_date(from)}')),OutlinedButton.icon(onPressed:()=>_pick(false),icon:Icon(Icons.event_rounded,size:16),label:Text(to==null?'إلى تاريخ':'إلى ${_date(to)}')),
        ...reportQuickRangeButtons(
          context,
          onSelected: (rangeFrom, rangeTo) {
            setState(() { from = rangeFrom; to = rangeTo; });
            _load();
          },
        ),if(from!=null||to!=null)TextButton(onPressed:(){setState((){from=null;to=null;});_load();},child:Text('مسح الفترة'))])])),SizedBox(height:12),Row(children:[_kpi('عدد السقايات','${rows.length}',Icons.format_list_numbered_rounded,_reportOliveDark),SizedBox(width:8),_kpi('إجمالي المدة','$minutes د',Icons.timer_rounded,_reportGreen),SizedBox(width:8),_kpi('الإيراد',money(total),Icons.trending_up_rounded,_reportOliveDark)]),SizedBox(height:10),Row(children:[_kpi('المدفوع',money(paid),Icons.payments_rounded,_reportGreen),SizedBox(width:8),_kpi('إجمالي عليه',money(due),Icons.pending_actions_rounded,_reportOrange),SizedBox(width:8),_kpi('نتائج العرض','${visible.length}',Icons.filter_alt_rounded,_reportOliveDark)]),SizedBox(height:18),Row(children:[Icon(Icons.view_list_rounded,color:_reportOliveDark),SizedBox(width:8),Text('سجل السقايات',style:TextStyle(fontWeight:FontWeight.w900,fontSize:19,color:_reportInk)),Spacer(),Text('${visible.length} عملية',style:TextStyle(color:_reportInk.withValues(alpha: .55),fontSize:12))]),SizedBox(height:10),if(visible.isEmpty)Container(padding:EdgeInsets.all(30),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(20)),child:Column(children:[Icon(Icons.inbox_rounded,size:42,color:_reportOlive),SizedBox(height:8),Text('لا توجد سقايات مطابقة للفلاتر')]))else ...[for(final x in visible.take(300))_card(x)]])));}
}

class PartnerProfitDistributionPage extends StatefulWidget {
  final StationRepository r;
  final DateTime? initialFrom,initialTo;
  const PartnerProfitDistributionPage(this.r,{this.initialFrom,this.initialTo,super.key});
  @override State<PartnerProfitDistributionPage> createState()=>_PartnerProfitDistributionState();
}
class _PartnerProfitDistributionState extends State<PartnerProfitDistributionPage>{
  late DateTime from,to;Map<String,Object?> summary={},irrigationAudit={};List<Map<String,Object?>> partners=[];String partnerSearch='';bool loading=true;String? error;bool? debtMode;bool includePreviousEntitlements=false;int periodDebt=0,previousDebt=0,debtToDeduct=0,previousDebtCollected=0,periodCollections=0;
  @override void initState(){super.initState();final now=AppClock.now();from=widget.initialFrom??DateTime(now.year,now.month,1);to=widget.initialTo??DateTime(now.year,now.month,now.day);_load();}
  Future<void> _load()async{
    if(mounted)setState((){loading=true;error=null;});
    try{
      final a=await widget.r.partnerProfitSummary(from:from,to:to);
      final auditResult=await widget.r.auditIrrigationRevenue(from:from,to:to);
      final p=await widget.r.report('partner_profit_distribution',from:from,to:to);
      if(debtMode==null&&!includePreviousEntitlements){
        if(mounted)setState((){summary=a;irrigationAudit=auditResult;partners=p;periodDebt=0;previousDebt=0;debtToDeduct=0;previousDebtCollected=0;periodCollections=0;loading=false;});
      }else{
        final debtData=await GlobalFinancialReportService(widget.r).load(from:from,to:to,deductDebt:debtMode!=null,includePreviousDebt:debtMode==true,includePreviousEntitlements:includePreviousEntitlements);
        final debtByPartner=<int,Map<String,Object?>>{for(final row in debtData.partners)(row['id'] as num).toInt():row};
        final previewPartners=p.map((row){final id=(row['id'] as num).toInt();final debtShare=(debtByPartner[id]?['debt_share'] as num?)?.round()??0;final previousEntitlement=(debtByPartner[id]?['previous_entitlement'] as num?)?.round()??0;final before=(row['net_amount'] as num?)?.round()??0;return <String,Object?>{...row,'debt_share':debtShare,'net_after_debt':before-debtShare,'previous_entitlement':previousEntitlement,'balance_with_previous_entitlement':before-debtShare+previousEntitlement};}).toList();
        if(mounted)setState((){summary=a;irrigationAudit=auditResult;partners=previewPartners;periodDebt=debtData.periodDebt;previousDebt=debtData.previousDebt;debtToDeduct=debtData.debtToDeduct;previousDebtCollected=debtData.previousDebtCollected;periodCollections=debtData.collections;loading=false;});
      }
    }catch(e){
      if(mounted)setState((){error=friendlyError(e);loading=false;});
    }
  }
  Future<void> _postDistribution() async {
    if (from.isAfter(to)) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('تاريخ البداية يجب ألا يتجاوز تاريخ النهاية')));
      return;
    }
    final confirm = await showDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        title: const Text('تأكيد فترة الترحيل'),
        content: Text('الفترة من ${DateFormat('yyyy/MM/dd').format(from)} إلى ${DateFormat('yyyy/MM/dd').format(to)}.\n\nسيُطلب إدخال مبالغ العمال ذوي الراتب الثابت فقط. عمال النسبة والساعة مستبعدون لأن استحقاقاتهم تُسجّل تلقائيًا.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(d, false), child: const Text('إلغاء')),
          FilledButton(onPressed: () => Navigator.pop(d, true), child: const Text('متابعة')),
        ],
      ),
    ) ?? false;
    if (!confirm || !mounted) return;

    final controllers = <int, TextEditingController>{};
    try {
      final allWorkers = await widget.r.workers();
      final fixedWorkers = allWorkers.where((w) => '${w['pay_type'] ?? ''}' == 'fixed' && (w['active'] as num?)?.toInt() != 0).toList();
      for (final w in fixedWorkers) {
        controllers[(w['id'] as num).toInt()] = TextEditingController();
      }
      if (!mounted) return;
      final amounts = await showDialog<Map<int, int>>(
        context: context,
        barrierDismissible: false,
        builder: (d) => AlertDialog(
          title: const Text('مبالغ العمال ذوي الراتب الثابت'),
          content: SizedBox(
            width: 420,
            child: fixedWorkers.isEmpty
              ? const Text('لا يوجد عمال نشطون بنظام الراتب الثابت.')
              : SingleChildScrollView(child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Text('أدخل مبلغ الاستحقاق لكل عامل في الفترة المختارة. اترك الحقل فارغًا أو صفرًا إذا لم يوجد استحقاق.'),
                    const SizedBox(height: 12),
                    for (final w in fixedWorkers)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 10),
                        child: TextField(
                          controller: controllers[(w['id'] as num).toInt()],
                          keyboardType: const TextInputType.numberWithOptions(decimal: false),
                          decoration: InputDecoration(labelText: '${w['name'] ?? 'عامل'} — المبلغ', suffixText: 'ريال', border: const OutlineInputBorder()),
                        ),
                      ),
                  ],
                )),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(d), child: const Text('إلغاء')),
            FilledButton(
              onPressed: () {
                final result = <int, int>{};
                for (final entry in controllers.entries) {
                  final raw = entry.value.text.trim();
                  final value = raw.isEmpty ? 0 : int.tryParse(raw);
                  if (value == null || value < 0) {
                    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('أدخل مبالغ صحيحة غير سالبة')));
                    return;
                  }
                  if (value > 0) result[entry.key] = value;
                }
                Navigator.pop(d, result);
              },
              child: const Text('مراجعة المبالغ'),
            ),
          ],
        ),
      );
      if (amounts == null || !mounted) return;

      final startDate = DateTime(from.year, from.month, from.day);
      final endDate = DateTime(to.year, to.month, to.day, 23, 59, 59);
      final periodKey = 'manual_fixed_salary_period:${startDate.year}-${startDate.month.toString().padLeft(2, '0')}-${startDate.day.toString().padLeft(2, '0')}_${to.year}-${to.month.toString().padLeft(2, '0')}-${to.day.toString().padLeft(2, '0')}';
      final sum = amounts.values.fold<int>(0, (total, value) => total + value);
      final lines = <String>[];
      for (final entry in amounts.entries) {
        final worker = fixedWorkers.firstWhere((w) => (w['id'] as num).toInt() == entry.key);
        lines.add('${worker['name'] ?? 'عامل'}: ${_money(entry.value)}');
      }
      final finalConfirm = await showDialog<bool>(
        context: context,
        builder: (d) => AlertDialog(
          title: const Text('تأكيد الترحيل النهائي'),
          content: Text('الفترة: ${DateFormat('yyyy/MM/dd').format(startDate)} إلى ${DateFormat('yyyy/MM/dd').format(to)}\nإجمالي استحقاقات الرواتب الثابتة: ${_money(sum)}\n\n${lines.isEmpty ? 'لا توجد مبالغ يدوية للعمال.' : lines.join('\n')}\n\nسيُرحّل توزيع أرباح الشركاء بعد تسجيل هذه الاستحقاقات.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(d, false), child: const Text('إلغاء')),
            FilledButton(onPressed: () => Navigator.pop(d, true), child: const Text('تأكيد الترحيل')),
          ],
        ),
      ) ?? false;
      if (!finalConfirm || !mounted) return;

      // نفحص كل العاملين قبل أي كتابة حتى لا يبدأ ترحيل جزئي إذا كانت الفترة مسجلة سابقًا.
      final stationId = await widget.r.accounting.currentStationId();
      final distributionAlready = await widget.r.db.rawQuery(
        "SELECT 1 FROM partner_transactions pt JOIN partners p ON p.id=pt.partner_id WHERE p.station_id=? AND pt.reference_type='profit_distribution' AND pt.reference_id=? LIMIT 1",
        [stationId, startDate.millisecondsSinceEpoch],
      );
      if (distributionAlready.isNotEmpty) {
        throw StateError('سبق ترحيل توزيع أرباح الشركاء للفترة نفسها؛ لم تُسجّل أي استحقاقات جديدة.');
      }
      for (final entry in amounts.entries) {
        final duplicate = await widget.r.db.rawQuery(
          "SELECT 1 FROM worker_transactions wt JOIN workers w ON w.id=wt.worker_id WHERE w.station_id=? AND wt.worker_id=? AND wt.notes LIKE ? LIMIT 1",
          [stationId, entry.key, '%$periodKey%'],
        );
        if (duplicate.isNotEmpty) {
          final worker = fixedWorkers.firstWhere((w) => (w['id'] as num).toInt() == entry.key);
          throw StateError('سبق ترحيل استحقاق العامل ${worker['name'] ?? ''} للفترة نفسها؛ أُلغي الترحيل لمنع التكرار.');
        }
      }

      var workerCount = 0;
      for (final entry in amounts.entries) {
        final worker = fixedWorkers.firstWhere((w) => (w['id'] as num).toInt() == entry.key);
        await widget.r.accounting.createWorkerAccrual(
          workerId: entry.key,
          amount: entry.value,
          date: endDate,
          memo: '$periodKey | استحقاق راتب ثابت للفترة ${DateFormat('yyyy/MM/dd').format(startDate)} إلى ${DateFormat('yyyy/MM/dd').format(to)} | العامل: ${worker['name'] ?? ''}',
        );
        workerCount++;
      }
      final count = await widget.r.accounting.distributePartnerProfits(from: from, to: to);
      await _load();
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('تم ترحيل استحقاق $count شريك وتسجيل $workerCount استحقاق راتب ثابت')));
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(friendlyError(e))));
    } finally {
      for (final controller in controllers.values) {
        controller.dispose();
      }
    }
  }
  Future<void> _pick(bool start)async{final d=await showDatePicker(context:context,firstDate:DateTime(2020),lastDate:DateTime(2100),initialDate:start?from:to,locale:const Locale('ar'));if(d!=null){setState((){if(start) {
    from=d;
  } else {
    to=d;
  }});await _load();}}
  Future<void> _print() async {
    try {
      final settings = await widget.r.settings();
      final stationName = settings['station_name'] ?? 'منظومة السقاية';
      final periodStart = DateTime(from.year, from.month, from.day);
      final periodEndExclusive = DateTime(to.year, to.month, to.day)
          .add(const Duration(days: 1));
      final startText = periodStart.toIso8601String();
      final endText = periodEndExclusive.toIso8601String();

      // الأرقام التشغيلية من السجلات الحالية، دون إعادة احتساب القيود المحاسبية.
      final irrigationRows = await widget.r.report(
        'invoices',
        from: from,
        to: to,
        systemType: 'all',
      );
      final totalMinutes = irrigationRows.fold<int>(
        0,
        (sum, row) => sum + ((row['minutes'] as num?)?.round() ?? 0),
      );
      final totalHours = totalMinutes / 60.0;
      final collections = await widget.r.db.rawQuery(
        "SELECT COALESCE(SUM(amount),0) total FROM payments "
        "WHERE status='posted' AND beneficiary_id IS NOT NULL AND date>=? AND date<?",
        [startText, endText],
      );
      final collected = (collections.first['total'] as num?)?.round() ?? 0;
      final debtRows = await widget.r.report('debts');
      final debts = debtRows.fold<int>(0, (sum, row) {
        final balance = (row['balance'] as num?)?.round() ?? 0;
        return sum + (balance > 0 ? balance : 0);
      });
      final stationId = await widget.r.accounting.currentStationId();
      final partnerRecords = await widget.r.db.rawQuery(
        'SELECT id,name,ownership_mode,shares_count,ownership_percentage '
        'FROM partners WHERE station_id=? ORDER BY id',
        [stationId],
      );
      final withdrawalsByPartner = <int, int>{};
      var totalWithdrawals = 0;
      for (final partner in partnerRecords) {
        final id = (partner['id'] as num).toInt();
        final paidRows = await widget.r.db.rawQuery(
          "SELECT COALESCE(SUM(amount),0) total FROM payments "
          "WHERE status='posted' AND partner_id=? AND date>=? AND date<?",
          [id, startText, endText],
        );
        final amount = (paidRows.first['total'] as num?)?.round() ?? 0;
        withdrawalsByPartner[id] = amount;
        totalWithdrawals += amount;
      }

      // نستخدم نفس صافي الربح المحاسبي الذي تعتمد عليه شاشة التوزيع
      // والترحيل، المحسوب من القيود اليومية المرحلة فقط؛ المسحوبات لا تخصم منه.
      final totalExpenses = _n(summary['expenses']);
      final salaries = _n(summary['workers']);
      final distributableProfit = _n(summary['distributable']);
      final debtData = debtMode == null && !includePreviousEntitlements ? null : await GlobalFinancialReportService(widget.r).load(from:from,to:to,deductDebt:debtMode!=null,includePreviousDebt:debtMode==true,includePreviousEntitlements:includePreviousEntitlements);
      final debtByPartner = <int,Map<String,Object?>>{if(debtData!=null) for(final row in debtData.partners)(row['id'] as num).toInt():row};

      String amountText(Object? value) => NumberFormat('#,##0').format((value as num?)?.round() ?? 0);
      final tableRows = <List<String>>[];
      var totalPartnerIncome = 0;
      var totalPartnerProfitBeforeDebt = 0;
      var totalPartnerOwnDebt = 0;
      var totalPartnerGeneralDebtShare = 0;
      var totalPartnerDebtShare = 0;
      var totalPartnerProfitAfterDebt = 0;
      var totalPreviousEntitlements = 0;
      var totalPartnerWithdrawals = 0;
      var totalPartnerBalance = 0;
      for (final p in partners) {
        final name = '${p['name'] ?? 'غير محدد'}';
        final id = (p['id'] as num?)?.toInt();
        // gross_amount هو دخل الشريك قبل مصروفاته الخاصة، أما net_amount
        // فهو صافي ربحه بعد تلك المصروفات وقبل خصم المديونية.
        final incomeBeforePersonalExpenses = _n(p['gross_amount']);
        final profitBeforeDebt = _n(p['net_amount']);
        final withdrawal = id == null ? 0 : (withdrawalsByPartner[id] ?? 0);
        final ownDebt = debtData == null || id == null ? 0 : _n(debtByPartner[id]?['own_debt']);
        // الدين العام يشمل مديونية المستفيدين والعاملين، ويوزع حسب حصص الملكية.
        final generalDebtShare = debtData == null || id == null ? 0 : _n(debtByPartner[id]?['general_debt_share']);
        final debtShare = ownDebt + generalDebtShare;
        final profitAfterDebt = profitBeforeDebt - debtShare;
        final previousEntitlement = debtData == null || id == null ? 0 : _n(debtByPartner[id]?['previous_entitlement']);
        // المستحقات السابقة تضاف للرصيد النهائي فقط ولا تدخل في الربح.
        final balance = profitAfterDebt + previousEntitlement - withdrawal;
        totalPartnerIncome += incomeBeforePersonalExpenses;
        totalPartnerProfitBeforeDebt += profitBeforeDebt;
        totalPartnerOwnDebt += ownDebt;
        totalPartnerGeneralDebtShare += generalDebtShare;
        totalPartnerDebtShare += debtShare;
        totalPartnerProfitAfterDebt += profitAfterDebt;
        totalPreviousEntitlements += previousEntitlement;
        totalPartnerWithdrawals += withdrawal;
        totalPartnerBalance += balance;
        final mode = p['mode'] == 'percentage'
            ? '${p['basis'] ?? 0}%'
            : '${p['basis'] ?? 0} حصة';
        final balanceLabel = balance > 0
            ? 'له ${NumberFormat('#,##0').format(balance)}'
            : balance < 0
                ? 'عليه ${NumberFormat('#,##0').format(balance.abs())}'
                : 'مصفّى';
        tableRows.add([
          name,
          mode,
          amountText(incomeBeforePersonalExpenses),
          amountText(profitBeforeDebt),
          if(debtData!=null) amountText(ownDebt),
          if(debtData!=null) amountText(generalDebtShare),
          if(debtData!=null) amountText(debtShare),
          if(debtData!=null) amountText(profitAfterDebt),
          if(includePreviousEntitlements) amountText(previousEntitlement),
          amountText(withdrawal),
          balanceLabel,
        ]);
      }

      final now = AppClock.now();
      await OfficialReportTemplate.preview(
        rightHeader1: stationName,
        rightHeader2: settings['organization_name'] ?? 'الإدارة المالية',
        rightHeader3: 'نظام إدارة السقاية',
        date: DateFormat('yyyy/MM/dd').format(now),
        refNumber: 'SP-${DateFormat('yyMMdd-HHmm').format(now)}',
        attachments: 'لا يوجد',
        reportTitle: 'تقرير مالي وإحصائي للشركاء',
        summaryBoxes: [
          StatBoxData(number: '1', title: 'إجمالي عدد الساعات', value: '${totalHours.toStringAsFixed(2)} ساعة'),
          StatBoxData(number: '2', title: 'إجمالي المصروفات', value: amountText(totalExpenses), isBlueTint: true),
          StatBoxData(number: '3', title: 'الرواتب ومستحقات العمال', value: amountText(salaries)),
          StatBoxData(number: '4', title: 'صافي الربح المحاسبي المعتمد للتوزيع', value: amountText(distributableProfit), isBlueTint: true, isLarge: true),
          StatBoxData(number: '5', title: 'المستلمات من الرعية', value: amountText(collected)),
          StatBoxData(number: '6', title: 'المديونيات القائمة', value: amountText(debts), isBlueTint: true),
          StatBoxData(number: '7', title: 'إجمالي المسحوبات', value: amountText(totalWithdrawals)),
          if(debtData!=null) ...[
            StatBoxData(number: '8',title:'أرباح الشركاء قبل خصم الدين',value:amountText(partners.fold<int>(0,(sum,p)=>sum+_n(p['net_amount'])))),
            StatBoxData(number: '9',title:'إجمالي الدين المحتسب',value:amountText(debtData.debtToDeduct),isBlueTint:true),
            StatBoxData(number: '10',title:'المسلمات خلال الفترة',value:amountText(debtData.collections)),
            if(debtMode==true) StatBoxData(number: '11',title:'المسلمات من الدين السابق',value:amountText(debtData.previousDebtCollected),isBlueTint:true),
            StatBoxData(number: '12',title:'أرباح الشركاء بعد خصم الدين',value:amountText(partners.fold<int>(0,(sum,p)=>sum+_n(p['net_amount'])-_n(debtByPartner[(p['id'] as num).toInt()]?['debt_share']))),isLarge:true),
          ],
        ],
        columns: [
          'اسم الشريك',
          'الحصص',
          'الدخل قبل المصروفات الخاصة',
          'الربح قبل الخصم',
          if(debtData!=null) 'الدين الخاص بالشريك',
          if(debtData!=null) 'نصيبه من الدين العام',
          if(debtData!=null) 'نصيب الدين الإجمالي',
          if(debtData!=null) 'الربح بعد الخصم',
          if(includePreviousEntitlements) 'مستحقات سابقة (له)',
          'المسحوبات',
          'المتبقي (له / عليه)',
        ],
        rows: tableRows,
        columnWidthWeights: [
          1.05, 0.55, 1.0, 1.0,
          if(debtData!=null) 0.85,
          if(debtData!=null) 0.68,
          if(debtData!=null) 0.85,
          if(debtData!=null) 1.0,
          if(includePreviousEntitlements) 0.9,
          0.85, 1.0,
        ],
        footerTotalRow: [
          'الإجمالي',
          '',
          amountText(totalPartnerIncome),
          amountText(totalPartnerProfitBeforeDebt),
          if(debtData!=null) amountText(totalPartnerOwnDebt),
          if(debtData!=null) amountText(totalPartnerGeneralDebtShare),
          if(debtData!=null) amountText(totalPartnerDebtShare),
          if(debtData!=null) amountText(totalPartnerProfitAfterDebt),
          if(includePreviousEntitlements) amountText(totalPreviousEntitlements),
          amountText(totalPartnerWithdrawals),
          totalPartnerBalance > 0
              ? 'له ${amountText(totalPartnerBalance)}'
              : totalPartnerBalance < 0
                  ? 'عليه ${amountText(totalPartnerBalance.abs())}'
                  : 'مصفّى',
        ],
        pageFormat: PdfPageFormat.a4.landscape,
        minTableRows: 7,
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(friendlyError(e))),
        );
      }
    }
  }
  int _n(Object? v)=>(v as num?)?.round()??0;
  String _money(Object? v)=>money(_n(v));
  Widget _kpi(String label,String value,IconData icon,Color color) {
    final cardWidth = ((MediaQuery.sizeOf(context).width - 52) / 2)
        .clamp(140.0, 220.0)
        .toDouble();
    return SizedBox(
      width: cardWidth,
      child: Container(
        constraints: const BoxConstraints(minHeight: 112),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: _reportSurface,
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: _reportLine),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  width: 32,
                  height: 32,
                  decoration: BoxDecoration(
                    color: color.withValues(alpha: .12),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Icon(icon, color: color, size: 18),
                ),
                const SizedBox(width: 7),
                Expanded(
                  child: Text(
                    label,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: _reportInk.withValues(alpha: .62),
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              child: FittedBox(
                fit: BoxFit.scaleDown,
                alignment: AlignmentDirectional.centerStart,
                child: Text(
                  value,
                  maxLines: 1,
                  softWrap: false,
                  style: TextStyle(
                    fontFamily: null,
                    color: _reportInk,
                    fontSize: 18,
                    fontWeight: FontWeight.w900,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
  Widget _partnerCard(Map<String,Object?> p,int profit){
    final gross=_n(p['gross_amount']);
    final personalExpenses=_n(p['partner_expenses']);
    final sharedExpenses=_n(p['shared_expenses']);
    final net=_n(p['net_amount']);
    final debtShare=_n(p['debt_share']);
    final netAfterDebt=_n(p['net_after_debt']);
    final direct=_n(p['direct_amount']);
    final share=_n(p['share_amount']);
    final basis=p['basis']??0;
    final mode=p['mode']=='percentage'?'نسبة ملكية $basis%':'$basis حصص';
    final percentage=profit<=0?0.0:(gross*100/profit);
    return Container(
      margin:const EdgeInsets.only(bottom:11),
      padding:const EdgeInsets.all(16),
      decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(21),border:Border.all(color:_reportLine)),
      child:Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
        Row(children:[
          Container(width:48,height:48,decoration:BoxDecoration(color:_reportCream,borderRadius:BorderRadius.circular(15)),child:Icon(p['mode']=='percentage'?Icons.percent_rounded:Icons.pie_chart_rounded,color:_reportOliveDark)),
          const SizedBox(width:12),
          Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
            Text('${p['name']??''}',style:TextStyle(color:_reportInk,fontWeight:FontWeight.w900,fontSize:16)),
            const SizedBox(height:4),
            Text(mode,style:TextStyle(color:_reportInk.withValues(alpha:.6),fontSize:11)),
            const SizedBox(height:8),
            ClipRRect(borderRadius:BorderRadius.circular(6),child:LinearProgressIndicator(value:(percentage/100).clamp(0.0,1.0).toDouble(),minHeight:7,backgroundColor:_reportCream,color:_reportOlive)),
            const SizedBox(height:4),
            Text('${percentage.toStringAsFixed(1)}% من إجمالي الاستحقاقات قبل المصروفات',style:TextStyle(color:_reportInk.withValues(alpha:.52),fontSize:10)),
          ])),
        ]),
        const SizedBox(height:13),
        LayoutBuilder(builder:(context,constraints){
          final metricWidth=((constraints.maxWidth-12)/2).clamp(120.0,220.0).toDouble();
          Widget metric(String label,int amount,Color amountColor,{double fontSize=16, bool alignEnd=false})=>SizedBox(
            width:metricWidth,
            child:Column(
              crossAxisAlignment:alignEnd?CrossAxisAlignment.end:CrossAxisAlignment.start,
              children:[
                Text(label,maxLines:2,overflow:TextOverflow.ellipsis,style:TextStyle(color:_reportInk.withValues(alpha:.58),fontSize:11,fontWeight:FontWeight.w600)),
                const SizedBox(height:5),
                SizedBox(width:double.infinity,child:FittedBox(
                  fit:BoxFit.scaleDown,
                  alignment:alignEnd?AlignmentDirectional.centerEnd:AlignmentDirectional.centerStart,
                  child:Text(_money(amount),maxLines:1,softWrap:false,style:TextStyle(color:amountColor,fontWeight:FontWeight.w900,fontSize:fontSize)),
                )),
              ],
            ),
          );
          return Wrap(
            spacing:12,
            runSpacing:12,
            children:[
              metric('إجمالي الاستحقاق',gross,_reportInk),
              metric('مصروف خاص',personalExpenses,_reportOrange,fontSize:15),
              metric('مصروف مشترك',sharedExpenses,_reportOrange,fontSize:15),
              if(debtMode!=null) ...[
                metric('الصافي قبل خصم الدين',net,net>=0?_reportGreen:_reportOrange,fontSize:16,alignEnd:true),
                metric('نصيب الشريك من الدين',debtShare,_reportOrange,fontSize:15),
                metric('الصافي بعد خصم الدين',netAfterDebt,netAfterDebt>=0?_reportGreen:_reportOrange,fontSize:17,alignEnd:true),
              ],
            ],
          );
        }),
        if(direct>0||share>0)...[
          const SizedBox(height:9),
          Divider(color:_reportLine,height:1),
          const SizedBox(height:7),
          Text('استحقاق مباشر من السقايات: ${_money(direct)}  •  نصيب من المتبقي: ${_money(share)}',style:TextStyle(color:_reportInk.withValues(alpha:.7),fontSize:11,fontWeight:FontWeight.w700)),
        ],
      ]),
    );
  }
  @override Widget build(BuildContext context){final expenses=_n(summary['expenses']);final workers=_n(summary['workers']);final workerDue=_n(summary['worker_due']);final partnerDue=_n(summary['partner_due']);final profit=_n(summary['distributable']);final grossProfit=_n(summary['gross_distributable']);final partnerProfitBefore=partners.fold<int>(0,(sum,p)=>sum+_n(p['net_amount']));final partnerProfitAfter=partners.fold<int>(0,(sum,p)=>sum+_n(p['net_after_debt']));final totalShares=partners.where((p)=>(p['active'] as num?)?.toInt()==1).fold<double>(0.0,(sum,p)=>sum+((p['basis'] as num?)?.toDouble()??0.0));final q=partnerSearch.trim().toLowerCase();final visiblePartners=partners.where((p)=>q.isEmpty||'${p['name']??''}'.toLowerCase().contains(q)).toList();return Directionality(textDirection:TextDirection.rtl,child:Scaffold(backgroundColor:_reportCream,appBar:AppBar(backgroundColor:_reportCream,elevation:0,foregroundColor:_reportInk,title:Text('صافي الأرباح والتوزيعات',style:TextStyle(fontWeight:FontWeight.w900)),actions:[IconButton(onPressed:_load,tooltip:'تحديث',icon:Icon(Icons.refresh_rounded)),FilledButton.icon(onPressed:loading ? null : _postDistribution,style:FilledButton.styleFrom(backgroundColor:_reportGreen,foregroundColor:Colors.white),icon:Icon(Icons.account_balance_rounded,size:18),label:Text('ترحيل التوزيع')),Padding(padding:EdgeInsetsDirectional.only(end:10),child:ReportPdfLongPress(
  onLongPress: () => ReportPdfPreviewService.shareOnLongPress(_print),
  child: FilledButton.icon(onPressed:_print,style:FilledButton.styleFrom(backgroundColor:_reportOliveDark,foregroundColor:Colors.white,shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(13))),icon:Icon(Icons.picture_as_pdf_rounded,size:18),label:Text('PDF')),
))]),body:loading?Center(child:CircularProgressIndicator()):error!=null?ErrorBox(error!):ListView(padding:EdgeInsets.fromLTRB(18,4,18,30),children:[Container(padding:EdgeInsets.all(21),decoration:BoxDecoration(gradient:LinearGradient(colors:[_reportOliveDark,_reportOlive]),borderRadius:BorderRadius.circular(27)),child:Row(children:[Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text('لوحة الربح والتوزيع',style:TextStyle(color:Colors.white.withValues(alpha: .72),fontSize:12)),SizedBox(height:6),Text('صافي الأرباح القابل للتوزيع',style:TextStyle(color:Colors.white,fontSize:22,fontWeight:FontWeight.w900)),SizedBox(height:7),Text('الإيرادات − المصروفات العامة − مستحقات العمال',style:TextStyle(color:Colors.white.withValues(alpha: .82),fontSize:11))]),),Icon(Icons.pie_chart_rounded,color:Colors.white,size:46)])),SizedBox(height:14),Container(padding:EdgeInsets.all(14),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(20),border:Border.all(color:_reportLine)),child:Wrap(spacing:8,runSpacing:8,children:[OutlinedButton.icon(onPressed:()=>_pick(true),icon:Icon(Icons.calendar_today_rounded,size:16),label:Text('من ${from.day}/${from.month}/${from.year}')),OutlinedButton.icon(onPressed:()=>_pick(false),icon:Icon(Icons.event_rounded,size:16),label:Text('إلى ${to.day}/${to.month}/${to.year}')),
        ...reportQuickRangeButtons(
          context,
          onSelected: (rangeFrom, rangeTo) {
            setState(() { from = rangeFrom; to = rangeTo; });
            _load();
          },
        ),TextButton.icon(onPressed:(){final now=AppClock.now();setState((){from=DateTime(now.year,now.month,1);to=DateTime(now.year,now.month,now.day);});_load();},icon:const Icon(Icons.restart_alt_rounded,size:16),label:const Text('هذا الشهر'))])),const SizedBox(height:12),Container(padding:const EdgeInsets.all(14),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(18),border:Border.all(color:_reportLine)),child:Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[Text('طريقة احتساب مديونية المستفيدين من أرباح الشركاء',style:TextStyle(color:_reportInk,fontWeight:FontWeight.w900,fontSize:14)),const SizedBox(height:8),Wrap(spacing:8,runSpacing:8,children:[ChoiceChip(label:const Text('مديونية الفترة فقط'),selected:debtMode==false,onSelected:(v){setState((){debtMode=v?false:null;if(!v)includePreviousEntitlements=false;});_load();}),ChoiceChip(label:const Text('ما قبل الفترة + الفترة'),selected:debtMode==true,onSelected:(v){setState((){debtMode=v?true:null;if(!v)includePreviousEntitlements=false;});_load();}),ChoiceChip(label:const Text('المستحقات السابقة (له)'),selected:includePreviousEntitlements,onSelected:(v){if(v&&debtMode==null)return;setState(()=>includePreviousEntitlements=v);_load();})]),Text('اختياري: لا تُحتسب المديونية ولا تظهر إضافاتها في المعاينة أو PDF إلا عند اختيار أحد الخيارين. يمكنك إلغاء الخيار بالضغط عليه مرة أخرى.',style:TextStyle(color:_reportInk.withValues(alpha:.62),fontSize:11))])),const SizedBox(height:12),Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            _kpi('الإيرادات المعتمدة بعد خصم الغيم',_money(_n(summary['hourly_base_revenue'])),Icons.trending_up_rounded,_reportGreen),
            _kpi('المصروفات العامة',_money(expenses),Icons.receipt_long_rounded,_reportOrange),
            _kpi('مصروف أجور الفترة',_money(workers),Icons.engineering_rounded,_reportOliveDark),
            _kpi('إجمالي مستحقات العمال',_money(workerDue),Icons.badge_rounded,_reportOliveDark),
            _kpi('إجمالي مستحقات الشركاء',_money(partnerDue),Icons.groups_rounded,_reportGreen),
            if(debtMode!=null) ...[
              _kpi('أرباح الشركاء قبل خصم الدين',_money(partnerProfitBefore),Icons.account_balance_wallet_rounded,_reportGreen),
              _kpi('إجمالي الدين المحتسب',_money(debtToDeduct),Icons.money_off_rounded,_reportOrange),
              _kpi('المسلمات خلال الفترة',_money(periodCollections),Icons.payments_rounded,_reportGreen),
              if(debtMode==true) _kpi('المسلمات من الدين السابق',_money(previousDebtCollected),Icons.history_rounded,_reportOliveDark),
              _kpi('أرباح الشركاء بعد خصم الدين',_money(partnerProfitAfter),Icons.account_balance_rounded,_reportGreen),
            ],
            _kpi('الحسابات الشخصية للشركاء','${partners.length}',Icons.account_tree_rounded,_reportOrange),
          ],
        ),SizedBox(height:6),if(includePreviousEntitlements)Text('المستحقات السابقة (له) تضاف إلى رصيد الشريك النهائي فقط ولا تدخل في إجمالي الربح.',style:TextStyle(color:_reportInk.withValues(alpha:.65),fontSize:11)),SizedBox(height:6),if(debtMode!=null)Text('مديونية الفترة: ${_money(periodDebt)}${debtMode==true?' • مديونية ما قبل الفترة: ${_money(previousDebt)}':''}.',style:TextStyle(color:_reportInk.withValues(alpha:.65),fontSize:11)),SizedBox(height:12),Container(padding:EdgeInsets.all(15),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(18),border:Border.all(color:_reportLine)),child:Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[Row(children:[Icon(_n(irrigationAudit['difference'])==0?Icons.verified_rounded:Icons.warning_amber_rounded,color:_n(irrigationAudit['difference'])==0?_reportGreen:_reportOrange),SizedBox(width:8),Expanded(child:Text('مطابقة السقايات مع دفتر الأستاذ',style:TextStyle(color:_reportInk,fontWeight:FontWeight.w900,fontSize:14))),Text(_n(irrigationAudit['difference'])==0?'متطابق':'يوجد فرق',style:TextStyle(color:_n(irrigationAudit['difference'])==0?_reportGreen:_reportOrange,fontWeight:FontWeight.w800))]),SizedBox(height:10),Row(mainAxisAlignment:MainAxisAlignment.spaceBetween,children:[Text('إجمالي السقايات في الفترة',style:TextStyle(color:_reportInk.withValues(alpha:.72),fontSize:12)),Text(_money(irrigationAudit['irrigation_total']),style:TextStyle(color:_reportInk,fontWeight:FontWeight.w800))]),SizedBox(height:5),Row(mainAxisAlignment:MainAxisAlignment.spaceBetween,children:[Text('إيراد الأستاذ في الفترة',style:TextStyle(color:_reportInk.withValues(alpha:.72),fontSize:12)),Text(_money(irrigationAudit['ledger_revenue_total']),style:TextStyle(color:_reportInk,fontWeight:FontWeight.w800))]),SizedBox(height:5),Row(mainAxisAlignment:MainAxisAlignment.spaceBetween,children:[Text('الفرق',style:TextStyle(color:_reportInk.withValues(alpha:.72),fontSize:12)),Text(_money(irrigationAudit['difference']),style:TextStyle(color:_n(irrigationAudit['difference'])==0?_reportGreen:_reportOrange,fontWeight:FontWeight.w900))]),Divider(height:18),Text('السقايات الملغاة في الفترة: ${_n(irrigationAudit['cancelled_irrigation_count'])} • إجماليها: ${_money(irrigationAudit['cancelled_irrigation_total'])}',style:TextStyle(color:_reportInk.withValues(alpha:.72),fontSize:11)),Text('سجلات إلغاء/حذف السقايات المسجلة بالتدقيق: ${_n(irrigationAudit['irrigation_audit_event_count'])}',style:TextStyle(color:_reportInk.withValues(alpha:.72),fontSize:11)),if(((irrigationAudit['mismatched_irrigations'] as List?)??[]).isNotEmpty)Text('تنبيه: توجد سقايات غير مطابقة لقيودها (${((irrigationAudit['mismatched_irrigations'] as List?)??[]).length}). راجعها قبل ترحيل الأرباح.',style:TextStyle(color:_reportOrange,fontWeight:FontWeight.w800,fontSize:12))])),SizedBox(height:12),Container(padding:EdgeInsets.all(19),decoration:BoxDecoration(gradient:LinearGradient(colors:[profit>=0?_reportGreen:_reportOrange,profit>=0?_reportGreen.withValues(alpha: .72):_reportOrange.withValues(alpha: .72)]),borderRadius:BorderRadius.circular(23)),child:Row(children:[Icon(Icons.account_balance_wallet_rounded,color:Colors.white,size:38),SizedBox(width:12),Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text('صافي الربح القابل للتوزيع',style:TextStyle(color:Colors.white.withValues(alpha: .82),fontSize:12)),SizedBox(height:5),Text(_money(profit),style:TextStyle(color:Colors.white,fontSize:25,fontWeight:FontWeight.w900))])),Text('${partners.length} شركاء',style:TextStyle(color:Colors.white.withValues(alpha: .85),fontWeight:FontWeight.w800))])),SizedBox(height:14),TextField(onChanged:(v)=>setState(()=>partnerSearch=v),decoration:InputDecoration(labelText:'اكتب اسم الشريك للبحث',prefixIcon:Icon(Icons.person_search_rounded),border:OutlineInputBorder())),SizedBox(height:18),Row(children:[Icon(Icons.groups_rounded,color:_reportOliveDark),SizedBox(width:8),Text('توزيع الاستحقاقات',style:TextStyle(fontWeight:FontWeight.w900,fontSize:19,color:_reportInk)),Spacer(),Text('$totalShares إجمالي الحصص/النسب',style:TextStyle(color:_reportInk.withValues(alpha: .55),fontSize:11))]),SizedBox(height:10),if(partners.isEmpty)EmptyView('أضف شركاء لعرض التوزيع')else if(visiblePartners.isEmpty)EmptyView('لا يوجد شريك يطابق الاسم المكتوب')else ...[for(final p in visiblePartners)_partnerCard(p,grossProfit)],SizedBox(height:8),Container(padding:EdgeInsets.all(15),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(19),border:Border.all(color:_reportLine)),child:Row(children:[Icon(Icons.info_outline_rounded,color:_reportOliveDark),SizedBox(width:9),Expanded(child:Text('يُوزع الاستحقاق قبل المصروفات، ثم يُحمّل نصيب كل شريك من المصروفات المشتركة والخاصة على حسابه.',style:TextStyle(color:_reportInk.withValues(alpha: .72),fontSize:12,fontWeight:FontWeight.w700)))]))])));}
}

class CentralLedgerReportPage extends StatefulWidget {
  final StationRepository r;
  final bool autoSelectPeriod;
  final DateTime? initialFrom, initialTo;
  const CentralLedgerReportPage(this.r,{this.initialFrom,this.initialTo,this.autoSelectPeriod = true, super.key});
  @override State<CentralLedgerReportPage> createState()=>_CentralLedgerReportState();
}
class _CentralLedgerReportState extends State<CentralLedgerReportPage>{
  List<Map<String,Object?>> rows=[];DateTime? from,to;String search='';bool loading=true;String? error;
  @override void initState(){
    super.initState();
    
    
    from=widget.initialFrom;
    to=widget.initialTo;
    _initializeAutomaticReportRange(
      repository: widget.r,
      enableAutomatic: widget.autoSelectPeriod,
      initialFrom: widget.initialFrom,
      initialTo: widget.initialTo,
      stillMounted: () => mounted,
      maySetDefault: () => from == null && to == null,
      apply: (period) => setState(() { from=period.from; to=period.to; }),
      load: _load,
    );
  }
  Future<void> _load()async{if(mounted)setState((){loading=true;error=null;});try{final x=await widget.r.report('ledger',from:from,to:to);if(mounted)setState((){rows=x;loading=false;});}catch(e){if(mounted)setState((){error=friendlyError(e);loading=false;});}}
  Future<void> _pick(bool start)async{final d=await showDatePicker(context:context,firstDate:DateTime(2020),lastDate:DateTime(2100),initialDate:(start?from:to)??AppClock.now(),locale:const Locale('ar'));if(d!=null){setState((){if(start) {
    from=d;
  } else {
    to=d;
  }});await _load();}}
  Future<void> _print()async{try{await ReportService(widget.r).printPdf('ledger',from:from,to:to);}catch(e){if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(friendlyError(e))));}}
  int _n(Object? v)=>(v as num?)?.round()??0;
  String _date(Object? v){final d=DateTime.tryParse('$v');return d==null?'—':'${d.day}/${d.month}/${d.year}';}
  List<Map<String,Object?>> get visible{final q=search.trim().toLowerCase();return q.isEmpty?rows:rows.where((x)=>'${x['description']??''} ${x['memo']??''} ${x['account_name']??''} ${x['account_code']??''} ${x['party_name']??''}'.toLowerCase().contains(q)).toList();}
  int _running(int index){var n=0;for(var i=0;i<=index&&i<rows.length;i++) {
    n+=_n(rows[i]['debit'])-_n(rows[i]['credit']);
  }return n;}
  Widget _kpi(String label,String value,IconData icon,Color color)=>Expanded(child:Container(padding:EdgeInsets.all(15),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(20),border:Border.all(color:_reportLine)),child:Row(children:[Container(width:42,height:42,decoration:BoxDecoration(color:color.withValues(alpha: .12),borderRadius:BorderRadius.circular(13)),child:Icon(icon,color:color)),SizedBox(width:10),Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text(label,style:TextStyle(color:_reportInk.withValues(alpha: .55),fontSize:11)),SizedBox(height:4),Text(value,style:TextStyle(color:_reportInk,fontSize:16,fontWeight:FontWeight.w900))]))])));
  Widget _line(Map<String,Object?> x,int index){final debit=_n(x['debit']);final credit=_n(x['credit']);final running=_running(rows.indexOf(x));return InkWell(onTap:()=>_openJournalEntry(context,widget.r,x),borderRadius:BorderRadius.circular(19),child:Container(margin:EdgeInsets.only(bottom:10),padding:EdgeInsets.all(14),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(19),border:Border.all(color:_reportLine)),child:Column(children:[Row(children:[Container(width:36,height:36,decoration:BoxDecoration(color:_reportCream,borderRadius:BorderRadius.circular(11)),child:Center(child:Text('${index+1}',style:TextStyle(color:_reportOliveDark,fontWeight:FontWeight.w900)))),SizedBox(width:10),Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text('${x['description']??x['memo']??'حركة مالية'}',maxLines:1,overflow:TextOverflow.ellipsis,style:TextStyle(fontWeight:FontWeight.w900,color:_reportInk)),SizedBox(height:3),Text(_date(x['date']),style:TextStyle(color:_reportInk.withValues(alpha: .58),fontSize:11))])),Icon(Icons.open_in_new_rounded,size:17,color:_reportOlive)]),SizedBox(height:10),Row(children:[if(credit>0)Text('له ${money(credit)}',style:TextStyle(color:_reportGreen,fontWeight:FontWeight.w900,fontSize:12)),if(debit>0)Padding(padding:EdgeInsetsDirectional.only(start:12),child:Text('عليه ${money(debit)}',style:TextStyle(color:_reportOrange,fontWeight:FontWeight.w900,fontSize:12))),Spacer(),Text('الرصيد ${money(running)}',style:TextStyle(color:_reportInk.withValues(alpha: .62),fontSize:11,fontWeight:FontWeight.w700))])])));}
  @override Widget build(BuildContext context){final totalDebit=rows.fold<int>(0,(s,x)=>s+_n(x['debit']));final totalCredit=rows.fold<int>(0,(s,x)=>s+_n(x['credit']));final net=totalDebit-totalCredit;return Directionality(textDirection:TextDirection.rtl,child:Scaffold(backgroundColor:_reportCream,appBar:AppBar(backgroundColor:_reportCream,elevation:0,foregroundColor:_reportInk,title:Text('دفتر الأستاذ المركزي',style:TextStyle(fontWeight:FontWeight.w900)),actions:[IconButton(onPressed:_load,tooltip:'تحديث',icon:Icon(Icons.refresh_rounded)),Padding(padding:EdgeInsetsDirectional.only(end:10),child:ReportPdfLongPress(
  onLongPress: () => ReportPdfPreviewService.shareOnLongPress(_print),
  child: FilledButton.icon(onPressed:_print,style:FilledButton.styleFrom(backgroundColor:_reportOliveDark,foregroundColor:Colors.white,shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(13))),icon:Icon(Icons.picture_as_pdf_rounded,size:18),label:Text('PDF')),
))]),body:loading?Center(child:CircularProgressIndicator()):error!=null?ErrorBox(error!):ListView(padding:EdgeInsets.fromLTRB(18,4,18,30),children:[Container(padding:EdgeInsets.all(21),decoration:BoxDecoration(gradient:LinearGradient(colors:[_reportOliveDark,_reportOlive]),borderRadius:BorderRadius.circular(27)),child:Row(children:[Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text('الحركات المالية المركزية',style:TextStyle(color:Colors.white.withValues(alpha: .72),fontSize:12)),SizedBox(height:6),Text('دفتر الأستاذ العام',style:TextStyle(color:Colors.white,fontSize:23,fontWeight:FontWeight.w900)),SizedBox(height:7),Text('مصدر موحد لكل القيود والحركات المالية',style:TextStyle(color:Colors.white.withValues(alpha: .82),fontSize:11))]),),Icon(Icons.account_balance_rounded,color:Colors.white,size:46)])),SizedBox(height:14),Container(padding:EdgeInsets.all(14),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(20),border:Border.all(color:_reportLine)),child:Column(children:[TextField(onChanged:(v)=>setState(()=>search=v),decoration:InputDecoration(labelText:'بحث في البيان أو الحساب أو المرجع',prefixIcon:Icon(Icons.search_rounded),border:OutlineInputBorder())),SizedBox(height:10),Wrap(spacing:8,runSpacing:8,children:[OutlinedButton.icon(onPressed:()=>_pick(true),icon:Icon(Icons.calendar_today_rounded,size:16),label:Text(from==null?'من تاريخ':'من ${_date(from)}')),OutlinedButton.icon(onPressed:()=>_pick(false),icon:Icon(Icons.event_rounded,size:16),label:Text(to==null?'إلى تاريخ':'إلى ${_date(to)}')),
        ...reportQuickRangeButtons(
          context,
          onSelected: (rangeFrom, rangeTo) {
            setState(() { from = rangeFrom; to = rangeTo; });
            _load();
          },
        ),if(from!=null||to!=null)TextButton(onPressed:(){setState((){from=null;to=null;});_load();},child:Text('مسح الفترة'))])])),SizedBox(height:12),Row(children:[_kpi('عدد القيود','${rows.length}',Icons.receipt_long_rounded,_reportOliveDark),SizedBox(width:9),_kpi('إجمالي له',money(totalCredit),Icons.south_west_rounded,_reportGreen),SizedBox(width:9),_kpi('إجمالي عليه',money(totalDebit),Icons.north_east_rounded,_reportOrange)]),SizedBox(height:12),Container(padding:EdgeInsets.all(15),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(19),border:Border.all(color:_reportLine)),child:Row(children:[Icon(Icons.balance_rounded,color:_reportOliveDark),SizedBox(width:9),Text('الصافي المركزي',style:TextStyle(fontWeight:FontWeight.w800)),Spacer(),Text(money(net),style:TextStyle(color:net<=0?_reportGreen:_reportOrange,fontWeight:FontWeight.w900,fontSize:16))])),SizedBox(height:18),Row(children:[Icon(Icons.view_list_rounded,color:_reportOliveDark),SizedBox(width:8),Text('الحركات المالية',style:TextStyle(fontWeight:FontWeight.w900,fontSize:19,color:_reportInk)),Spacer(),Text('${visible.length} نتيجة',style:TextStyle(color:_reportInk.withValues(alpha: .55),fontSize:12))]),SizedBox(height:10),if(visible.isEmpty)Container(padding:EdgeInsets.all(30),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(20)),child:Column(children:[Icon(Icons.inbox_rounded,size:42,color:_reportOlive),SizedBox(height:8),Text('لا توجد حركات مطابقة للفلاتر')]))else ...[for(var i=0;i<visible.length&&i<300;i++)_line(visible[i],i)]])));}
}

class LedgerStatementsPage extends StatefulWidget {
  final StationRepository r;
  final bool autoSelectPeriod;
  final DateTime? initialFrom, initialTo;
  const LedgerStatementsPage(this.r,{this.initialFrom,this.initialTo,this.autoSelectPeriod = true, super.key});
  @override State<LedgerStatementsPage> createState()=>_LedgerStatementsState();
}

class _LedgerStatementsState extends State<LedgerStatementsPage>{
  String kind='beneficiary'; int? selectedId; DateTime? from,to; String personSearch='';
  List<Map<String,Object?>> rows=[],beneficiaries=[],workers=[],partners=[],cashboxes=[]; Map<String,Object?> statementSummary={};
  bool loading=true; String? error;
  final labels=<String,String>{'beneficiary':'كشف المستفيد','worker':'كشف العامل','partner':'كشف الشريك','expenses':'كشف المصروفات','receipts':'كشف المقبوضات','payments':'كشف المدفوعات','cashbox':'كشف الصندوق'};
  @override void initState(){
    super.initState();
    
    
    from=widget.initialFrom;
    to=widget.initialTo;
    _initializeAutomaticReportRange(
      repository: widget.r,
      enableAutomatic: widget.autoSelectPeriod,
      initialFrom: widget.initialFrom,
      initialTo: widget.initialTo,
      stillMounted: () => mounted,
      maySetDefault: () => from == null && to == null,
      apply: (period) => setState(() { from=period.from; to=period.to; }),
      load: _loadLists,
    );
  }
  Future<void> _loadLists()async{try{final b=await widget.r.beneficiaries(),w=await widget.r.workers(),p=await widget.r.partners(),c=await widget.r.cashboxes();if(mounted)setState((){beneficiaries=b;workers=w;partners=p;cashboxes=c;selectedId=kind=='beneficiary'||b.isEmpty?null:b.first['id'] as int?;});await _load();}catch(e){if(mounted)setState((){error=friendlyError(e);loading=false;});}}
  Future<void> _load()async{if((kind=='beneficiary'||kind=='worker'||kind=='partner'||kind=='cashbox')&&selectedId==null){if(mounted)setState((){rows=[];statementSummary={'opening_balance':0,'total_lah':0,'total_alayh':0,'net_movement':0,'closing_balance':0,'rows':<Map<String,Object?>>[]};loading=false;error=null;});return;}if(mounted)setState((){loading=true;error=null;});try{final data=await widget.r.partyLedgerStatementData(kind:kind,id:selectedId,from:from,to:to);final x=(data['rows'] as List).cast<Map<String,Object?>>();if(mounted)setState((){rows=x;statementSummary=data;loading=false;});}catch(e){if(mounted)setState((){error=friendlyError(e);loading=false;});}}
  int _n(Object? v)=>(v as num?)?.round()??0;
  String _date(Object? v){final d=DateTime.tryParse('$v');return d==null?'—':'${d.day}/${d.month}/${d.year}';}
  String _name(){final list=kind=='beneficiary'?beneficiaries:kind=='worker'?workers:kind=='partner'?partners:cashboxes;final x=list.where((e)=>e['id']==selectedId).toList();return x.isEmpty?'': '${x.first['name']??''}';}
  String _movementLabel(Object? value)=>switch('$value'){
    'irrigation'=>'سقاية',
    'payment'=>'دفعة مالية',
    'expense'=>'مصروف تشغيلي',
    'petty_expense'=>'مصروف نثري',
    'partner_share'=>'استحقاق أرباح الشريك',
    'partner'=>'استحقاق الشريك',
    'worker'=>'استحقاق العامل',
    'worker_salary'=>'راتب العامل',
    'cashbox_transfer'=>'تحويل بين الصناديق',
    'cashbox_opening'=>'رصيد افتتاحي للصندوق',
    'diesel_receipt'=>'شراء ديزل',
    'diesel_consumption'=>'استهلاك ديزل',
    'reversal'=>'عكس حركة',
    _=>'حركة مالية',
  };
  List<Map<String,Object?>> get visible=>rows;
  Future<void> _pick(bool start)async{final d=await showDatePicker(context:context,firstDate:DateTime(2020),lastDate:DateTime(2100),initialDate:(start?from:to)??AppClock.now(),locale:const Locale('ar'));if(d!=null){setState((){if(start) {
    from=d;
  } else {
    to=d;
  }});_load();}}
  Widget _selector(){
    final needs=kind=='beneficiary'||kind=='worker'||kind=='partner'||kind=='cashbox';
    final list=kind=='beneficiary'?beneficiaries:kind=='worker'?workers:kind=='partner'?partners:cashboxes;
    final matching=list.where((x)=>_matchesSearch(x['name'],personSearch)).toList();
    return Column(children:[
      DropdownButtonFormField<String>(
        initialValue:kind,
        items:[for(final e in labels.entries)DropdownMenuItem(value:e.key,child:Text(e.value))],
        onChanged:(v){
          if(v==null)return;
          final l=v=='beneficiary'?beneficiaries:v=='worker'?workers:v=='partner'?partners:cashboxes;
          setState((){
            kind=v;
            personSearch='';
            selectedId=v=='beneficiary'||l.isEmpty?null:l.first['id'] as int?;
          });
          _load();
        },
        decoration:const InputDecoration(labelText:'نوع الكشف',prefixIcon:Icon(Icons.account_tree_rounded),border:OutlineInputBorder()),
      ),
      if(needs) ...[
        const SizedBox(height:10),
        TextField(
          onChanged:(v)=>setState(()=>personSearch=v),
          decoration:InputDecoration(
            labelText:'ابحث في ${labels[kind]}',
            hintText:'اكتب حرفًا أو جزءًا من الاسم لعرض النتائج',
            prefixIcon:const Icon(Icons.person_search_rounded),
            suffixIcon:personSearch.isEmpty?null:IconButton(
              onPressed:()=>setState(()=>personSearch=''),
              icon:const Icon(Icons.close_rounded),
            ),
            border:const OutlineInputBorder(),
          ),
        ),
        if(personSearch.trim().isNotEmpty) ...[
          const SizedBox(height:8),
          if(matching.isEmpty)
            Align(
              alignment:AlignmentDirectional.centerStart,
              child:Text('لا توجد نتائج مطابقة في ${labels[kind]}'),
            ),
          for(final x in matching.take(10))
            ListTile(
              dense:true,
              leading:Icon(
                kind=='worker'?Icons.engineering_rounded:
                kind=='partner'?Icons.groups_rounded:
                kind=='cashbox'?Icons.account_balance_wallet_rounded:
                Icons.person_outline_rounded,
                color:_reportOliveDark,
              ),
              title:Text('${x['name']??''}'),
              trailing:Icon(
                selectedId==x['id']?Icons.check_circle:Icons.chevron_left_rounded,
                color:selectedId==x['id']?_reportGreen:_reportOlive,
              ),
              selected:selectedId==x['id'],
              onTap:(){
                setState(()=>selectedId=x['id'] as int?);
                _load();
              },
            ),
        ],
        if(selectedId!=null)
          Align(
            alignment:AlignmentDirectional.centerStart,
            child:TextButton.icon(
              onPressed:(){
                setState(()=>selectedId=null);
                _load();
              },
              icon:const Icon(Icons.filter_alt_off_rounded,size:17),
              label:Text('إلغاء تحديد ${labels[kind]}'),
            ),
          ),
      ],
      const SizedBox(height:10),
      Wrap(spacing:8,runSpacing:8,children:[
        OutlinedButton.icon(onPressed:()=>_pick(true),icon:const Icon(Icons.calendar_today_rounded,size:16),label:Text(from==null?'من تاريخ':'من ${_date(from)}')),
        OutlinedButton.icon(onPressed:()=>_pick(false),icon:const Icon(Icons.event_rounded,size:16),label:Text(to==null?'إلى تاريخ':'إلى ${_date(to)}')),
        ...reportQuickRangeButtons(
          context,
          onSelected: (rangeFrom, rangeTo) {
            setState(() { from = rangeFrom; to = rangeTo; });
            _load();
          },
        ),
        if(from!=null||to!=null)TextButton(onPressed:(){setState((){from=null;to=null;});_load();},child:const Text('مسح الفترة')),
      ]),
    ]);
  }
  Widget _line(Map<String,Object?> x,int i){final lah=_n(x['lah']),alayh=_n(x['alayh']),balance=_n(x['balance']);return Container(margin:EdgeInsets.only(bottom:10),padding:EdgeInsets.all(14),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(18),border:Border.all(color:_reportLine)),child:Column(children:[Row(children:[Container(width:34,height:34,decoration:BoxDecoration(color:_reportCream,borderRadius:BorderRadius.circular(10)),child:Center(child:Text('${i+1}',style:TextStyle(fontWeight:FontWeight.w900,color:_reportOliveDark)))),SizedBox(width:9),Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text('${x['description']??x['memo']??_movementLabel(x['reference_type'])}',maxLines:1,overflow:TextOverflow.ellipsis,style:TextStyle(fontWeight:FontWeight.w900,color:_reportInk)),SizedBox(height:3),Text('${_date(x['date'])} • ${_movementLabel(x['reference_type'])}',style:TextStyle(color:_reportInk.withValues(alpha: .55),fontSize:10))])),if(lah>0)Text('له ${money(lah)}',style:TextStyle(color:_reportGreen,fontWeight:FontWeight.w900,fontSize:12)),if(alayh>0)Padding(padding:EdgeInsetsDirectional.only(start:10),child:Text('عليه ${money(alayh)}',style:TextStyle(color:_reportOrange,fontWeight:FontWeight.w900,fontSize:12)))]),SizedBox(height:8),Row(children:[Text('${x['party_name']??''}',style:TextStyle(color:_reportInk.withValues(alpha: .5),fontSize:10)),Spacer(),Text('الرصيد ${money(balance)}',style:TextStyle(color:_reportInk.withValues(alpha: .7),fontWeight:FontWeight.w800,fontSize:11))]) ]));}
  @override Widget build(BuildContext context){final opening=_n(statementSummary['opening_balance']),netMovement=_n(statementSummary['net_movement']),closing=_n(statementSummary['closing_balance']);final reconciled=opening+netMovement==closing;return Directionality(textDirection:TextDirection.rtl,child:Scaffold(backgroundColor:_reportCream,appBar:AppBar(backgroundColor:_reportCream,elevation:0,foregroundColor:_reportInk,title:Text(labels[kind]!,style:TextStyle(fontWeight:FontWeight.w900)),actions:[IconButton(onPressed:_load,tooltip:'تحديث',icon:Icon(Icons.refresh_rounded))]),body:loading?Center(child:CircularProgressIndicator()):error!=null?ErrorBox(error!):ListView(padding:EdgeInsets.fromLTRB(18,6,18,30),children:[Container(padding:EdgeInsets.all(21),decoration:BoxDecoration(gradient:LinearGradient(colors:[_reportOliveDark,_reportOlive]),borderRadius:BorderRadius.circular(27)),child:Row(children:[Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text('الكشوف المالية',style:TextStyle(color:Colors.white.withValues(alpha: .72),fontSize:12)),SizedBox(height:6),Text('${labels[kind]} ${_name()}'.trim(),style:TextStyle(color:Colors.white,fontSize:22,fontWeight:FontWeight.w900)),SizedBox(height:7),Text('عرض مبسط للحركات المالية والرصيد',style:TextStyle(color:Colors.white.withValues(alpha: .82),fontSize:11))]),),Icon(Icons.menu_book_rounded,color:Colors.white,size:46)])),SizedBox(height:14),Container(padding:EdgeInsets.all(14),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(20),border:Border.all(color:_reportLine)),child:_selector()),SizedBox(height:12),Row(children:[Expanded(child:_stat('الرصيد الافتتاحي',money(opening),_reportOliveDark)),SizedBox(width:8),Expanded(child:_stat('صافي حركات الفترة',money(netMovement),netMovement>=0?_reportGreen:_reportOrange)),SizedBox(width:8),Expanded(child:_stat('الرصيد الختامي',money(closing),reconciled?_reportGreen:_reportOrange))]),SizedBox(height:8),Container(padding:EdgeInsets.symmetric(horizontal:12,vertical:9),decoration:BoxDecoration(color:reconciled?SaqiaTheme.reportPositive.withValues(alpha: .12):Theme.of(context).colorScheme.errorContainer,borderRadius:BorderRadius.circular(12)),child:Text(reconciled?'تمت المطابقة: الرصيد الافتتاحي + صافي الحركات = الرصيد الختامي':'تنبيه: يوجد فرق في مطابقة الرصيد التراكمي',style:TextStyle(color:reconciled?SaqiaTheme.reportPositive:Theme.of(context).colorScheme.onErrorContainer,fontWeight:FontWeight.w800,fontSize:11))),SizedBox(height:18),if(visible.isEmpty)EmptyView('لا توجد حركات لهذا الكشف في الفترة المحددة')else ...[for(var i=0;i<visible.length&&i<500;i++)_line(visible[i],i)] ])));}
  Widget _stat(String label,String value,Color color)=>Container(padding:EdgeInsets.all(13),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(17),border:Border.all(color:_reportLine)),child:Column(children:[Text(label,style:TextStyle(color:_reportInk.withValues(alpha: .55),fontSize:10)),SizedBox(height:4),Text(value,style:TextStyle(color:color,fontWeight:FontWeight.w900,fontSize:14))]));
}

class WorkerTransactionsOverviewPage extends StatefulWidget {
  final StationRepository r;
  final bool autoSelectPeriod; final int? initialWorkerId; final DateTime? initialFrom, initialTo;
  const WorkerTransactionsOverviewPage(this.r,{this.initialWorkerId,this.initialFrom,this.initialTo,this.autoSelectPeriod = true, super.key});
  @override State<WorkerTransactionsOverviewPage> createState()=>_WorkerTransactionsOverviewState();
}
class _WorkerTransactionsOverviewState extends State<WorkerTransactionsOverviewPage>{
  List<Map<String,Object?>> data=[]; DateTime? from,to; String search=''; bool loading=true; String? error;
  @override void initState(){
    super.initState();
    
    
    from=widget.initialFrom;
    to=widget.initialTo;
    _initializeAutomaticReportRange(
      repository: widget.r,
      enableAutomatic: widget.autoSelectPeriod,
      initialFrom: widget.initialFrom,
      initialTo: widget.initialTo,
      stillMounted: () => mounted,
      maySetDefault: () => from == null && to == null,
      apply: (period) => setState(() { from=period.from; to=period.to; }),
      load: _load,
    );
  }
  Future<void> _load()async{if(mounted)setState((){loading=true;error=null;});try{final ws=await widget.r.workers();final out=<Map<String,Object?>>[];for(final w in ws){final tx=await widget.r.report('worker_transactions',workerId:w['id'] as int,from:from,to:to);final financial=tx.where((x)=>!const ['opening_balance','current_balance','worker_irrigation_info'].contains(x['type'])).toList();final openingRows=tx.where((x)=>x['type']=='opening_balance').toList();final lah=financial.fold<int>(0,(s,x)=>s+_n(x['lah']))+openingRows.fold<int>(0,(s,x)=>s+_n(x['lah']));final alayh=financial.fold<int>(0,(s,x)=>s+_n(x['alayh']))+openingRows.fold<int>(0,(s,x)=>s+_n(x['alayh']));out.add({...w,'lahTotal':lah,'alayhTotal':alayh,'movementCount':financial.where((x)=>x['type']!='worker_income_total').length});}if(mounted)setState((){data=out;loading=false;});}catch(e){if(mounted)setState((){error=friendlyError(e);loading=false;});}}
  int _n(Object? v)=>(v as num?)?.round()??0;
  String _date(Object? v){final d=DateTime.tryParse('$v');return d==null?'—':'${d.day}/${d.month}/${d.year}';}
  Future<void> _pick(bool start)async{final d=await showDatePicker(context:context,firstDate:DateTime(2020),lastDate:DateTime(2100),initialDate:(start?from:to)??AppClock.now(),locale:const Locale('ar'));if(d!=null){setState((){if(start) {
    from=d;
  } else {
    to=d;
  }});_load();}}
  Future<void> _print(int id)async{try{await ReportService(widget.r).printPdf('worker_transactions',workerId:id,from:from,to:to);}catch(e){if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(friendlyError(e))));}}
  List<Map<String,Object?>> get visible{final q=search.trim().toLowerCase();return q.isEmpty?data:data.where((x)=>'${x['name']??''} ${x['phone']??''}'.toLowerCase().contains(q)).toList();}
  Widget _kpi(String label,String value,IconData icon,Color color)=>Expanded(child:Container(padding:EdgeInsets.all(14),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(19),border:Border.all(color:_reportLine)),child:Row(children:[Icon(icon,color:color,size:21),SizedBox(width:8),Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text(label,style:TextStyle(color:_reportInk.withValues(alpha: .55),fontSize:10)),SizedBox(height:3),Text(value,style:TextStyle(color:_reportInk,fontWeight:FontWeight.w900,fontSize:15))]))])));
  Widget _mini(String l,String v,Color c)=>Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text(l,style:TextStyle(color:_reportInk.withValues(alpha: .52),fontSize:10)),SizedBox(height:3),Text(v,style:TextStyle(color:c,fontWeight:FontWeight.w900,fontSize:14))]));
  Widget _card(Map<String,Object?> x){final id=x['id'] as int;final lah=_n(x['lahTotal']);final alayh=_n(x['alayhTotal']);final opening=_n(x['opening_balance']);final balance=lah-alayh;final color=balance>=0?_reportGreen:_reportOrange;return Container(margin:EdgeInsets.only(bottom:11),padding:EdgeInsets.all(16),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(21),border:Border.all(color:_reportLine)),child:Column(children:[Row(children:[Container(width:48,height:48,decoration:BoxDecoration(color:_reportCream,borderRadius:BorderRadius.circular(15)),child:Icon(Icons.engineering_rounded,color:_reportOliveDark)),SizedBox(width:11),Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text('${x['name']??''}',style:TextStyle(color:_reportInk,fontWeight:FontWeight.w900,fontSize:16)),SizedBox(height:4),Text('${payTypeName('${x['pay_type']}')} • ${x['phone']??'بدون هاتف'}',style:TextStyle(color:_reportInk.withValues(alpha: .58),fontSize:11))])),ReportPdfLongPress(
  onLongPress: () => ReportPdfPreviewService.shareOnLongPress(() => _print(id)),
  child: IconButton(onPressed:()=>_print(id),icon:Icon(Icons.picture_as_pdf_rounded,color:_reportOliveDark)),
),IconButton(onPressed:()=>Navigator.push(context,MaterialPageRoute(builder:(_)=>WorkerAccountsReportPage(widget.r,initialWorkerId:id,initialFrom:from,initialTo:to,autoSelectPeriod:false))),tooltip:'فتح الكشف',icon:Icon(Icons.open_in_new_rounded,color:_reportOliveDark))]),SizedBox(height:11),Align(alignment:Alignment.centerRight,child:Text(opening>0?'الرصيد الافتتاحي له ${money(opening.abs())}':opening<0?'الرصيد الافتتاحي عليه ${money(opening.abs())}':'الرصيد الافتتاحي صفر',style:TextStyle(color:_reportInk.withValues(alpha:.7),fontSize:11,fontWeight:FontWeight.w700))),SizedBox(height:8),Row(children:[_mini('له',money(lah),_reportGreen),SizedBox(width:10),_mini('عليه',money(alayh),_reportOrange),SizedBox(width:10),_mini('الحركات','${x['movementCount']??0}',_reportOliveDark)]),SizedBox(height:10),Container(padding:EdgeInsets.symmetric(horizontal:12,vertical:9),decoration:BoxDecoration(color:color.withValues(alpha: .08),borderRadius:BorderRadius.circular(12)),child:Row(children:[Icon(balance>=0?Icons.account_balance_wallet_rounded:Icons.warning_amber_rounded,color:color,size:18),SizedBox(width:7),Text(balance>=0?'صافي الحساب له ${money(balance.abs())}':'صافي الحساب عليه ${money(balance.abs())}',style:TextStyle(color:color,fontWeight:FontWeight.w900,fontSize:12)),Spacer(),Text('كشف تفصيلي',style:TextStyle(color:_reportOliveDark,fontSize:10,fontWeight:FontWeight.w800))]))]));}
  @override Widget build(BuildContext context){final lah=data.fold<int>(0,(s,x)=>s+_n(x['lahTotal']));final alayh=data.fold<int>(0,(s,x)=>s+_n(x['alayhTotal']));final movements=data.fold<int>(0,(s,x)=>s+_n(x['movementCount']));return Directionality(textDirection:TextDirection.rtl,child:Scaffold(backgroundColor:_reportCream,appBar:AppBar(backgroundColor:_reportCream,elevation:0,foregroundColor:_reportInk,title:Text('معاملات العمال',style:TextStyle(fontWeight:FontWeight.w900)),actions:[IconButton(onPressed:_load,tooltip:'تحديث',icon:Icon(Icons.refresh_rounded))]),body:loading?Center(child:CircularProgressIndicator()):error!=null?ErrorBox(error!):ListView(padding:EdgeInsets.fromLTRB(18,4,18,30),children:[Container(padding:EdgeInsets.all(21),decoration:BoxDecoration(gradient:LinearGradient(colors:[_reportOliveDark,_reportOlive]),borderRadius:BorderRadius.circular(27)),child:Row(children:[Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text('لوحة استحقاقات العمال',style:TextStyle(color:Colors.white.withValues(alpha: .72),fontSize:12)),SizedBox(height:6),Text('المعاملات والاستحقاقات',style:TextStyle(color:Colors.white,fontSize:23,fontWeight:FontWeight.w900)),SizedBox(height:7),Text('الدفعات والاستحقاقات والسلف من دفتر الأستاذ المركزي',style:TextStyle(color:Colors.white.withValues(alpha: .82),fontSize:11))]),),Icon(Icons.engineering_rounded,color:Colors.white,size:46)])),SizedBox(height:14),Container(padding:EdgeInsets.all(14),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(20),border:Border.all(color:_reportLine)),child:Column(children:[TextField(onChanged:(v)=>setState(()=>search=v),decoration:InputDecoration(labelText:'بحث باسم العامل أو الهاتف',prefixIcon:Icon(Icons.search_rounded),border:OutlineInputBorder())),SizedBox(height:10),Wrap(spacing:8,runSpacing:8,children:[OutlinedButton.icon(onPressed:()=>_pick(true),icon:Icon(Icons.calendar_today_rounded,size:16),label:Text(from==null?'من تاريخ':'من ${_date(from)}')),OutlinedButton.icon(onPressed:()=>_pick(false),icon:Icon(Icons.event_rounded,size:16),label:Text(to==null?'إلى تاريخ':'إلى ${_date(to)}')),
        ...reportQuickRangeButtons(
          context,
          onSelected: (rangeFrom, rangeTo) {
            setState(() { from = rangeFrom; to = rangeTo; });
            _load();
          },
        ),if(from!=null||to!=null)TextButton(onPressed:(){setState((){from=null;to=null;});_load();},child:Text('مسح الفترة'))])])),SizedBox(height:12),Row(children:[_kpi('عدد العمال','${data.length}',Icons.groups_rounded,_reportOliveDark),SizedBox(width:8),_kpi('إجمالي له',money(lah),Icons.south_west_rounded,_reportGreen),SizedBox(width:8),_kpi('إجمالي عليه',money(alayh),Icons.north_east_rounded,_reportOrange)]),SizedBox(height:10),Container(padding:EdgeInsets.all(15),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(19),border:Border.all(color:_reportLine)),child:Row(children:[Icon(Icons.timeline_rounded,color:_reportOliveDark),SizedBox(width:8),Text('إجمالي الحركات',style:TextStyle(fontWeight:FontWeight.w800)),Spacer(),Text('$movements حركة',style:TextStyle(color:_reportOliveDark,fontWeight:FontWeight.w900))])),SizedBox(height:18),Row(children:[Icon(Icons.view_list_rounded,color:_reportOliveDark),SizedBox(width:8),Text('حسابات العمال',style:TextStyle(fontWeight:FontWeight.w900,fontSize:19,color:_reportInk)),Spacer(),Text('${visible.length} عامل',style:TextStyle(color:_reportInk.withValues(alpha: .55),fontSize:12))]),SizedBox(height:10),if(visible.isEmpty)EmptyView('لا توجد معاملات عمال مطابقة للفلاتر')else ...[for(final x in visible)_card(x)]])));}
}

class WorkerAccountsReportPage extends StatefulWidget {
  final StationRepository r;
  final bool autoSelectPeriod;
  final int? initialWorkerId;
  final DateTime? initialFrom, initialTo;
  const WorkerAccountsReportPage(this.r, {this.initialWorkerId, this.initialFrom, this.initialTo, this.autoSelectPeriod = true, super.key});
  @override State<WorkerAccountsReportPage> createState() => _WorkerAccountsReportState();
}

class _WorkerAccountsReportState extends State<WorkerAccountsReportPage> {
  List<Map<String,Object?>> workers=[];
  List<Map<String,Object?>> rows=[];
  Map<String,Object?> summary={};
  int? selectedId;
  DateTime? from,to;
  final TextEditingController workerSearchController=TextEditingController();
  String workerSearch='';
  bool loading=true;
  String? error;
  @override void initState(){
    super.initState();
    selectedId=widget.initialWorkerId;
    
    from=widget.initialFrom;
    to=widget.initialTo;
    _initializeAutomaticReportRange(
      repository: widget.r,
      enableAutomatic: widget.autoSelectPeriod,
      initialFrom: widget.initialFrom,
      initialTo: widget.initialTo,
      stillMounted: () => mounted,
      maySetDefault: () => from == null && to == null,
      apply: (period) => setState(() { from=period.from; to=period.to; }),
      load: _load,
    );
  }
  @override void dispose(){workerSearchController.dispose();super.dispose();}
  Future<void> _load() async {
    if(mounted)setState((){loading=true;error=null;});
    try{final list=await widget.r.workers();final id=selectedId;var detail=<Map<String,Object?>>[];var totals=<String,Object?>{};if(id!=null){detail=await widget.r.report('worker_transactions',workerId:id,from:from,to:to);totals=await widget.r.partyFinancialSummary('worker',id);}if(mounted)setState((){workers=list;selectedId=id;rows=detail;summary=totals;loading=false;});}catch(e){if(mounted)setState((){error=friendlyError(e);loading=false;});}
  }
  Future<void> _pickDate(bool start) async{final d=await showDatePicker(context:context,firstDate:DateTime(2020),lastDate:DateTime(2100),initialDate:(start?from:to)??AppClock.now(),locale:const Locale('ar'));if(d!=null){setState((){if(start) {
    from=d;
  } else {
    to=d;
  }});await _load();}}
  Future<void> _print() async{try{await ReportService(widget.r).printPdf('worker_transactions',workerId:selectedId,from:from,to:to);}catch(e){if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(friendlyError(e))));}}
  Map<String,Object?>? get worker=>selectedId==null?null:workers.firstWhere((x)=>x['id']==selectedId,orElse:()=>{});
  int _n(Object? v)=>(v as num?)?.round()??0;
  String _date(Object? value){final d=DateTime.tryParse('$value');return d==null?'—':'${d.day}/${d.month}/${d.year}';}
  String _type(Object? value)=>switch('$value'){'payment'=>'دفعة للعامل','payment_note'=>'ملاحظة الدفع','accrual'=>'استحقاق أجر','worker_income_total'=>'إجمالي دخل العامل','opening_balance'=>'الرصيد الافتتاحي','irrigation'=>'سقاية على حساب العامل','worker_irrigation_info'=>'سقاية مرتبطة بالعامل',_=>'حركة محاسبية'};
  IconData _typeIcon(Object? value)=>switch('$value'){'payment'=>Icons.payments_rounded,'payment_note'=>Icons.sticky_note_2_rounded,'accrual'||'worker_income_total'=>Icons.engineering_rounded,'opening_balance'=>Icons.flag_rounded,_=>Icons.water_drop_rounded};
  Widget _kpi(String label,String value,IconData icon,Color color)=>Expanded(child:Container(padding:EdgeInsets.all(15),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(20),border:Border.all(color:_reportLine)),child:Row(children:[Container(width:42,height:42,decoration:BoxDecoration(color:color.withValues(alpha: .12),borderRadius:BorderRadius.circular(13)),child:Icon(icon,color:color)),SizedBox(width:10),Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text(label,style:TextStyle(color:_reportInk.withValues(alpha: .55),fontSize:11)),SizedBox(height:4),Text(value,style:TextStyle(color:_reportInk,fontSize:16,fontWeight:FontWeight.w900))]))])));
  Widget _movement(Map<String,Object?> x){final kind='${x['type']??''}';final signed=_n(x['signed_amount']);final positive=signed>=0;final color=positive?_reportGreen:_reportOrange;final isIrrigationInfo=kind=='worker_irrigation_info';return Container(margin:EdgeInsets.only(bottom:11),padding:EdgeInsets.all(15),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(20),border:Border.all(color:_reportLine)),child:Row(crossAxisAlignment:CrossAxisAlignment.start,children:[Container(width:42,height:42,decoration:BoxDecoration(color:color.withValues(alpha: .12),borderRadius:BorderRadius.circular(14)),child:Icon(_typeIcon(x['type']),color:color)),SizedBox(width:12),Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Row(children:[Expanded(child:Text('${x['description']??_type(x['type'])}',maxLines:2,overflow:TextOverflow.ellipsis,style:TextStyle(fontWeight:FontWeight.w900,color:_reportInk))),Text(_date(x['date']),style:TextStyle(color:_reportInk.withValues(alpha: .5),fontSize:11))]),SizedBox(height:5),Text(_type(x['type']),style:TextStyle(color:color,fontSize:11,fontWeight:FontWeight.w800)),if(!isIrrigationInfo)...[SizedBox(height:8),Row(children:[Text(positive?'له':'عليه',style:TextStyle(color:color,fontWeight:FontWeight.w900)),SizedBox(width:6),Text(money(signed.abs()),style:TextStyle(color:color,fontWeight:FontWeight.w900)),Spacer(),Text('الرصيد ${money(_n(x['balance']))}',style:TextStyle(color:_reportInk.withValues(alpha: .62),fontSize:11,fontWeight:FontWeight.w700))])] else Padding(padding:EdgeInsets.only(top:6),child:Text('معلومة عن السقاية فقط — لا تُحتسب هنا كدخل منفصل',style:TextStyle(fontSize:11,color:_reportInk))) ]))]));}
  @override Widget build(BuildContext context){final w=worker;final bal=_n(summary['balance']);final openingRow=rows.where((x)=>x['type']=='opening_balance').firstOrNull;final opening=_n(openingRow?['signed_amount']??openingRow?['balance']);final financialRows=rows.where((x)=>!['opening_balance','carried_balance','current_balance','worker_irrigation_info','worker_income_total'].contains(x['type'])).toList();final lah=financialRows.fold<int>(0,(sum,x)=>sum+_n(x['lah']));final alayh=financialRows.fold<int>(0,(sum,x)=>sum+_n(x['alayh']));final pay=w==null?'':payTypeName('${w['pay_type']}');final payDetail=w==null?'':w['pay_type']=='hourly'?'${w['hourly_rate']??0} لكل ساعة':w['pay_type']=='percentage'?'${w['percentage_rate']??0}% من السقاية':'راتب ${w['fixed_salary']??0} شهرياً';return Directionality(textDirection:TextDirection.rtl,child:Scaffold(backgroundColor:_reportCream,appBar:AppBar(backgroundColor:_reportCream,elevation:0,foregroundColor:_reportInk,title:Text('تفاصيل حسابات العمال',style:TextStyle(fontWeight:FontWeight.w900)),actions:[IconButton(onPressed:_load,tooltip:'تحديث',icon:Icon(Icons.refresh_rounded)),Padding(padding:EdgeInsetsDirectional.only(end:10),child:ReportPdfLongPress(
  onLongPress: () => ReportPdfPreviewService.shareOnLongPress(_print),
  child: FilledButton.icon(onPressed:_print,style:FilledButton.styleFrom(backgroundColor:_reportOliveDark,foregroundColor:Colors.white,shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(13))),icon:Icon(Icons.picture_as_pdf_rounded,size:18),label:Text('PDF')),
))]),body:loading?Center(child:CircularProgressIndicator()):error!=null?ErrorBox(error!):ListView(padding:EdgeInsets.fromLTRB(18,4,18,30),children:[Container(padding:EdgeInsets.all(21),decoration:BoxDecoration(gradient:LinearGradient(colors:[_reportOliveDark,_reportOlive]),borderRadius:BorderRadius.circular(27)),child:Row(children:[Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text('كشف استحقاقات العامل',style:TextStyle(color:Colors.white.withValues(alpha: .72),fontSize:12)),SizedBox(height:6),Text(w==null?'اختر عاملاً':w['name']?.toString()??'اختر عاملاً',style:TextStyle(color:Colors.white,fontSize:23,fontWeight:FontWeight.w900)),SizedBox(height:7),Text('الساعات والاستحقاقات والدفعات من دفتر الأستاذ المركزي',style:TextStyle(color:Colors.white.withValues(alpha: .82),fontSize:11))]),),Icon(Icons.engineering_rounded,color:Colors.white,size:46)])),SizedBox(height:14),Container(padding:EdgeInsets.all(14),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(20),border:Border.all(color:_reportLine)),child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[TextField(controller:workerSearchController,onChanged:(v)=>setState(()=>workerSearch=v),decoration:InputDecoration(labelText:'اكتب اسم العامل للبحث',hintText:'اكتب اسم العامل',prefixIcon:Icon(Icons.search_rounded),suffixIcon:workerSearch.isEmpty?null:IconButton(onPressed:(){workerSearchController.clear();setState(()=>workerSearch='');},icon:Icon(Icons.close_rounded)),border:OutlineInputBorder())),if(workerSearch.trim().isNotEmpty) ...[SizedBox(height:8),...workers.where((x)=>'${x['name']??''}'.toLowerCase().contains(workerSearch.trim().toLowerCase())).take(8).map((x)=>ListTile(dense:true,leading:Icon(Icons.engineering_rounded),title:Text('${x['name']??''}'),subtitle:Text('${x['phone']??'بدون هاتف'}'),onTap:(){final id=x['id'] as int;workerSearchController.text='${x['name']??''}';setState((){selectedId=id;workerSearch='${x['name']??''}';});_load();})),if(!workers.any((x)=>'${x['name']??''}'.toLowerCase().contains(workerSearch.trim().toLowerCase())))Padding(padding:EdgeInsets.all(8),child:Text('لا يوجد عامل يطابق الاسم المكتوب'))]])),SizedBox(height:12),Wrap(spacing:8,runSpacing:8,children:[OutlinedButton.icon(onPressed:()=>_pickDate(true),icon:Icon(Icons.calendar_today_rounded,size:16),label:Text(from==null?'من تاريخ':'من ${_date(from)}')),OutlinedButton.icon(onPressed:()=>_pickDate(false),icon:Icon(Icons.event_rounded,size:16),label:Text(to==null?'إلى تاريخ':'إلى ${_date(to)}')),
        ...reportQuickRangeButtons(
          context,
          onSelected: (rangeFrom, rangeTo) {
            setState(() { from = rangeFrom; to = rangeTo; });
            _load();
          },
        ),if(from!=null||to!=null)TextButton(onPressed:(){setState((){from=null;to=null;});_load();},child:Text('مسح الفترة'))]),SizedBox(height:15),if(w!=null)Container(padding:EdgeInsets.all(16),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(20),border:Border.all(color:_reportLine)),child:Row(children:[Container(width:48,height:48,decoration:BoxDecoration(color:_reportCream,borderRadius:BorderRadius.circular(15)),child:Icon(Icons.schedule_rounded,color:_reportOliveDark)),SizedBox(width:12),Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text('نظام أجر العامل',style:TextStyle(color:_reportInk.withValues(alpha: .55),fontSize:11)),SizedBox(height:3),Text(pay,style:TextStyle(fontWeight:FontWeight.w900,color:_reportInk,fontSize:17)),Text(payDetail,style:TextStyle(color:_reportInk.withValues(alpha: .62),fontSize:11))])),OutlinedButton.icon(onPressed:()=>Navigator.push(context,MaterialPageRoute(builder:(_)=>RecordDetailsPage(widget.r,kind:'worker',id:selectedId!,title:'تفاصيل العامل'))),icon:Icon(Icons.open_in_new_rounded,size:16),label:Text('ملف العامل'))])),SizedBox(height:12),Row(children:[_kpi('الرصيد الحالي',money(bal),Icons.account_balance_wallet_rounded,bal>=0?_reportGreen:_reportOrange),SizedBox(width:9),_kpi('إجمالي له',money(lah),Icons.south_west_rounded,_reportGreen),SizedBox(width:9),_kpi('إجمالي عليه',money(alayh),Icons.north_east_rounded,_reportOrange)]),SizedBox(height:9),Container(padding:EdgeInsets.symmetric(horizontal:14,vertical:11),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(14),border:Border.all(color:_reportLine)),child:Row(children:[Icon(Icons.flag_rounded,color:_reportOliveDark,size:18),SizedBox(width:8),Expanded(child:Text('الرصيد الافتتاحي',style:TextStyle(color:_reportInk,fontWeight:FontWeight.w800,fontSize:12))),Text(opening>0?'له ${money(opening.abs())}':opening<0?'عليه ${money(opening.abs())}':'صفر',style:TextStyle(color:opening>=0?_reportGreen:_reportOrange,fontWeight:FontWeight.w900,fontSize:13))])),SizedBox(height:18),Row(children:[Icon(Icons.timeline_rounded,color:_reportOliveDark),SizedBox(width:8),Text('سجل الاستحقاقات والدفعات',style:TextStyle(fontWeight:FontWeight.w900,fontSize:19,color:_reportInk)),Spacer(),Text('${rows.length} حركة',style:TextStyle(color:_reportInk.withValues(alpha: .55),fontSize:12))]),SizedBox(height:10),if(selectedId==null||workers.isEmpty)EmptyView('أضف عاملاً لعرض كشف الحساب')else if(rows.isEmpty)Container(padding:EdgeInsets.all(30),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(20)),child:Column(children:[Icon(Icons.inbox_rounded,size:42,color:_reportOlive),SizedBox(height:8),Text('لا توجد حركات في الفترة المحددة')]))else ...[for(final x in rows.take(300))_movement(x)]])));}
}

class PartnerAccountsReportPage extends StatefulWidget {
  final StationRepository r;
  final bool autoSelectPeriod;
  final int? initialPartnerId;
  final DateTime? initialFrom, initialTo;
  final int? userId;
  const PartnerAccountsReportPage(this.r, {this.initialPartnerId, this.initialFrom, this.initialTo, this.userId, this.autoSelectPeriod = true, super.key});
  @override State<PartnerAccountsReportPage> createState() => _PartnerAccountsReportState();
}

class _PartnerAccountsReportState extends State<PartnerAccountsReportPage> {
  List<Map<String,Object?>> partners=[];
  List<Map<String,Object?>> rows=[];
  Map<String,Object?> summary={};
  int? selectedId;
  String partnerSearch='';
  DateTime? from,to;
  bool loading=true;
  String? error;
  bool hybridSystem=false;
  int sharedExpenses=0;
  Map<String,int> hybridSolar={};
  Map<String,int> hybridDiesel={};

  @override void initState(){
    super.initState();
    
    selectedId=widget.initialPartnerId;
    from=widget.initialFrom;
    to=widget.initialTo;
    _initializeAutomaticReportRange(
      repository: widget.r,
      enableAutomatic: widget.autoSelectPeriod,
      initialFrom: widget.initialFrom,
      initialTo: widget.initialTo,
      stillMounted: () => mounted,
      maySetDefault: () => from == null && to == null,
      apply: (period) => setState(() { from=period.from; to=period.to; }),
      load: _load,
    );
  }
  Future<void> _load() async {
    if (mounted) setState((){loading=true;error=null;});
    try {
      final settings=await widget.r.settings();final isHybrid=settings['system_type']=='equivalent_hybrid';
      final list=await widget.r.partners(includeInactive: true);final id=selectedId;
      var detail=<Map<String,Object?>>[]; var totals=<String,Object?>{};var solarSummary=<String,int>{};var dieselSummary=<String,int>{};var partnerSharedExpenses=0;
      if(id!=null){
        detail=await widget.r.report('partner_accounts',partnerId:id,from:from,to:to);
        totals=await widget.r.partyFinancialSummary('partner',id);
        final distribution=await widget.r.report('partner_profit_distribution',from:from,to:to);
        final distributionRow=distribution.where((x)=>(x['id'] as num?)?.toInt()==id).firstOrNull;
        partnerSharedExpenses=(distributionRow?['shared_expenses'] as num?)?.round()??0;
        if(isHybrid){final station=await widget.r.accounting.currentStationId();final args=<Object?>[station,id];var dateSql='';if(from!=null){dateSql+=' AND date(i.date)>=date(?)';args.add(DateTime(from!.year,from!.month,from!.day).toIso8601String());}if(to!=null){dateSql+=' AND date(i.date)<date(?)';args.add(DateTime(to!.year,to!.month,to!.day+1).toIso8601String());}
          final ir=await widget.r.db.rawQuery('''SELECT CASE WHEN i.system_type='equivalent_hybrid' THEN COALESCE(i.hybrid_source,'') ELSE i.system_type END source_type,COUNT(*) operations,COALESCE(SUM(i.chargeable_minutes),SUM(i.minutes)) minutes,COALESCE(SUM(i.total_amount),0) amount FROM irrigations i WHERE i.station_id=? AND i.partner_id=? AND i.party_type='partner' AND COALESCE(i.status,'')!='cancelled' $dateSql GROUP BY CASE WHEN i.system_type='equivalent_hybrid' THEN COALESCE(i.hybrid_source,'') ELSE i.system_type END''',args);
          for(final x in ir){final src='${x['source_type']}';final target=src=='solar'?solarSummary:src=='diesel'?dieselSummary:null;if(target!=null){target['operations']=(x['operations'] as num?)?.toInt()??0;target['minutes']=(x['minutes'] as num?)?.round()??0;target['amount']=(x['amount'] as num?)?.round()??0;}}
        }
        // لا تترك جدول الكشف فارغًا تمامًا إذا لم توجد حركات مطابقة للفترة؛
        // اعرض الرصيد الحالي بوضوح دون تقديمه على أنه رصيد تاريخي للفترة.
        if(detail.isEmpty){
          final balance=(totals['balance'] as num?)?.round() ?? 0;
          final selected=list.where((x)=>x['id']==id).firstOrNull;
          detail=[{
            'date':null,
            'partner_id':id,
            'partner_name':selected?['name'] ?? '',
            'description':(from!=null || to!=null)
                ? 'لا توجد حركات مطابقة للفترة — الرصيد الحالي'
                : 'الرصيد الحالي',
            'type':'current_balance',
            'amount':balance.abs(),
            'signed_amount':balance,
            'lah':balance>0?balance:0,
            'alayh':balance<0?-balance:0,
            'balance':balance,
            'statement_kind':'partner',
          }];
        }
      }
      if(mounted)setState((){partners=list;selectedId=id;rows=detail;summary=totals;sharedExpenses=partnerSharedExpenses;hybridSystem=isHybrid;hybridSolar=solarSummary;hybridDiesel=dieselSummary;loading=false;});
    }catch(e){if(mounted)setState((){error=friendlyError(e);loading=false;});}
  }
  Future<void> _pickDate(bool start) async {final d=await showDatePicker(context:context,firstDate:DateTime(2020),lastDate:DateTime(2100),initialDate:(start?from:to)??AppClock.now(),locale:const Locale('ar'));if(d!=null){setState((){if(start) {
    from=d;
  } else {
    to=d;
  }});await _load();}}
  Future<void> _print() async {
    final cfg=await widget.r.settings();
    if(cfg['system_type']=='equivalent_hybrid'){await _printHybridPartnerPdf();return;}
    if (selectedId == null || partner == null || partner!.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('اختر الشريك أولاً لطباعة كشف حسابه')),
      );
      return;
    }
    try {
      final settings = await widget.r.settings();
      final stationName = settings['station_name'] ?? 'منظومة السقاية';
      final p = partner!;
      final periodStart = from == null ? null : DateTime(from!.year, from!.month, from!.day);
      final periodEndExclusive = to == null ? null : DateTime(to!.year, to!.month, to!.day).add(const Duration(days: 1));
      final startText = (periodStart ?? DateTime(2020)).toIso8601String();
      final endText = (periodEndExclusive ?? AppClock.now().add(const Duration(days: 1))).toIso8601String();

      // المؤشرات العامة من نفس دفتر الأستاذ الذي يستخدمه منطق توزيع الأرباح.
      final financial = await widget.r.partnerProfitSummary(
        from: periodStart ?? DateTime(2020),
        to: to ?? AppClock.now(),
      );
      final invoiceRows = await widget.r.report(
        'invoices',
        from: from,
        to: to,
        systemType: 'all',
      );
      final minutes = invoiceRows.fold<int>(
        0,
        (sum, row) => sum + ((row['minutes'] as num?)?.round() ?? 0),
      );
      final stationId = await widget.r.accounting.currentStationId();
      final withdrawalRows = await widget.r.db.rawQuery(
        "SELECT COALESCE(SUM(amount),0) total FROM payments WHERE status='posted' AND partner_id IN (SELECT id FROM partners WHERE station_id=?) AND date>=? AND date<?",
        [stationId, startText, endText],
      );
      final allWithdrawals = (withdrawalRows.first['total'] as num?)?.round() ?? 0;
      final ownWithdrawalRows = await widget.r.db.rawQuery(
        "SELECT COALESCE(SUM(amount),0) total FROM payments WHERE status='posted' AND partner_id=? AND date>=? AND date<?",
        [selectedId, startText, endText],
      );
      final ownWithdrawals = (ownWithdrawalRows.first['total'] as num?)?.round() ?? 0;

      final distribution = await widget.r.report(
        'partner_profit_distribution',
        from: from,
        to: to,
      );
      final distributionRow = distribution.where((x) => (x['id'] as num?)?.toInt() == selectedId).firstOrNull;
      final grossShare = (distributionRow?['gross_amount'] as num?)?.round() ?? _n(summary['earnings']);
      final netAfterCosts = (distributionRow?['net_amount'] as num?)?.round() ?? grossShare;
      final partnerSharedExpenses = (distributionRow?['shared_expenses'] as num?)?.round() ?? 0;
      final shares = p['ownership_mode'] == 'percentage'
          ? '${p['ownership_percentage'] ?? 0}%'
          : '${p['shares_count'] ?? 0} حصة';

      final profitTotalRow = partnerStatementPdfNetProfitSummary(rows);
      final orderedRows = rows
          .where((row) => row['type'] != 'partner_profit_total')
          .toList()
          .reversed
          .toList();
      // Keep the profit summary out of the transaction list; it is rendered
      // in its own section after the real financial movements.
      // The PDF footer must also ignore informational rows with no balance.
      final closingRow = profitTotalRow ??
          orderedRows.where(PartyStatementBalanceDisplay.hasBalance).lastOrNull;
      final movementRows = <List<String>>[];
      for (final x in orderedRows) {
        final type = '${x['type'] ?? ''}';
        final description = '${x['description'] ?? _type(type)}';
        final date = _date(x['date']);
        final credit = _n(x['lah']);
        final debit = _n(x['alayh']);
        final balanceText = PartyStatementBalanceDisplay.format(
          x,
          money: (value) => NumberFormat('#,##0').format(value),
        );
        movementRows.add([
          date,
          description,
          credit == 0 ? '—' : NumberFormat('#,##0').format(credit),
          debit == 0 ? '—' : NumberFormat('#,##0').format(debit),
          balanceText,
        ]);
      }
      final pdfFinancialRows = partnerStatementPdfFinancialMovements(rows);
      String amountText(Object? value) => NumberFormat('#,##0').format((value as num?)?.round() ?? 0);
      final now = AppClock.now();
      final periodLabel = 'الفترة: ${from == null ? 'البداية' : DateFormat('yyyy/MM/dd').format(from!)} إلى ${to == null ? 'حتى اليوم' : DateFormat('yyyy/MM/dd').format(to!)}';
      await OfficialReportTemplate.preview(
        rightHeader1: stationName,
        rightHeader2: settings['organization_name'] ?? 'الإدارة المالية',
        rightHeader3: 'نظام إدارة السقاية',
        date: DateFormat('yyyy/MM/dd').format(now),
        refNumber: 'PA-${DateFormat('yyMMdd-HHmm').format(now)}',
        attachments: 'لا يوجد',
        reportTitle: 'كشف حساب شريك: ${p['name'] ?? 'غير محدد'} — $periodLabel',
        summaryBoxes: [
          StatBoxData(number: '1', title: 'إجمالي ساعات التشغيل', value: '${(minutes / 60).toStringAsFixed(2)} ساعة'),
          StatBoxData(number: '2', title: 'نصيب الشريك من المصروفات العامة', value: amountText(partnerSharedExpenses), isBlueTint: true),
          StatBoxData(number: '3', title: 'إجمالي المسحوبات', value: amountText(allWithdrawals)),
          StatBoxData(number: '4', title: 'إجمالي دخل المشروع', value: amountText(financial['revenue']), isBlueTint: true),
          StatBoxData(number: '5', title: 'عدد أسهم الشريك', value: shares),
          StatBoxData(number: '6', title: 'استحقاق الشريك قبل المصروفات', value: amountText(grossShare)),
          StatBoxData(number: '7', title: 'استحقاق الشريك بعد المصروفات', value: amountText(netAfterCosts), isBlueTint: true),
          StatBoxData(number: '8', title: 'مسحوبات الشريك', value: amountText(ownWithdrawals)),
        ],
        columns: const ['التاريخ', 'البيان', 'له', 'عليه', 'الرصيد المتراكم'],
        rows: movementRows,
        footerTotalRow: [
          'إجمالي الحركات / الرصيد النهائي',
          '',
          amountText(pdfFinancialRows.fold<int>(0, (sum, row) => sum + _n(row['lah']))),
          amountText(pdfFinancialRows.fold<int>(0, (sum, row) => sum + _n(row['alayh']))),
          closingRow == null
              ? '—'
              : PartyStatementBalanceDisplay.format(
                  closingRow,
                  money: (value) => NumberFormat('#,##0').format(value),
                ),
        ],
        additionalSections: [
          if (profitTotalRow != null)
            OfficialReportTableSection(
              title: 'صافي أرباح الشريك بعد المصروفات (مستقل عن الحركات)',
              columns: const ['البيان', 'له', 'عليه'],
              rows: [[
                'صافي أرباح الشريك بعد المصروفات',
                amountText(profitTotalRow['lah']),
                amountText(profitTotalRow['alayh']),
              ]],
            ),
          OfficialReportTableSection(
            title: 'إجمالي المصروفات العامة',
            columns: const ['البيان', 'المبلغ'],
            rows: [[
              'نصيب الشريك من المصروفات العامة',
              amountText(partnerSharedExpenses),
            ]],
          ),
        ],
        minTableRows: 8,
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(friendlyError(e))),
        );
      }
    }
  }
  Future<void> _printHybridPartnerPdf() async {
    if(selectedId==null||partner==null||partner!.isEmpty){ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('اختر الشريك أولاً')));return;}
    try{
      final p=partner!;final cfg=await widget.r.settings();final station=await widget.r.accounting.currentStationId();
      final start=from==null?null:DateTime(from!.year,from!.month,from!.day);final end=to==null?null:DateTime(to!.year,to!.month,to!.day+1);
      final args=<Object?>[station,selectedId];var f='';if(start!=null){f+=' AND date(i.date)>=date(?)';args.add(start.toIso8601String());}if(end!=null){f+=' AND date(i.date)<date(?)';args.add(end.toIso8601String());}
      final ir=await widget.r.db.rawQuery('''SELECT CASE WHEN i.system_type='equivalent_hybrid' THEN COALESCE(i.hybrid_source,'') ELSE i.system_type END source_type,COUNT(*) operations,COALESCE(SUM(i.chargeable_minutes),SUM(i.minutes)) minutes,COALESCE(SUM(i.total_amount),0) amount FROM irrigations i WHERE i.station_id=? AND i.partner_id=? AND i.party_type='partner' AND COALESCE(i.status,'')!='cancelled' $f GROUP BY CASE WHEN i.system_type='equivalent_hybrid' THEN COALESCE(i.hybrid_source,'') ELSE i.system_type END''',args);
      int agg(String source,String field)=>ir.where((x)=>'${x['source_type']}'==source).fold<int>(0,(s,x)=>s+_n(x[field]));
      final fin=partnerStatementPdfFinancialMovements(rows).reversed.toList();
      final lh=fin.fold<int>(0,(s,x)=>s+_n(x['lah']));final ah=fin.fold<int>(0,(s,x)=>s+_n(x['alayh']));
      final table=<List<String>>[];for(final x in fin){table.add([_date(x['date']),'${x['description']??_type(x['type'])}',_n(x['lah'])==0?'—':money(_n(x['lah'])),_n(x['alayh'])==0?'—':money(_n(x['alayh'])),PartyStatementBalanceDisplay.format(x,money:(v)=>NumberFormat('#,##0').format(v))]);}
      final close=partnerStatementPdfNetProfitSummary(rows);
      final distribution=await widget.r.report('partner_profit_distribution',from:from,to:to);
      final distributionRow=distribution.where((x)=>(x['id'] as num?)?.toInt()==selectedId).firstOrNull;
      final partnerSharedExpenses=(distributionRow?['shared_expenses'] as num?)?.round()??0;
      final now=AppClock.now();String fmt(int v)=>NumberFormat('#,##0').format(v);
      await OfficialReportTemplate.preview(rightHeader1:cfg['station_name']??'منظومة السقيا',rightHeader2:cfg['organization_name']??'الإدارة المالية',rightHeader3:'النوع الثالث — شمسي وديزل',date:DateFormat('yyyy/MM/dd').format(now),refNumber:'HP-${DateFormat('yyMMdd-HHmm').format(now)}',attachments:'الفترة: ${from==null?'من البداية':DateFormat('yyyy/MM/dd').format(from!)} إلى ${to==null?'حتى اليوم':DateFormat('yyyy/MM/dd').format(to!)}',reportTitle:'كشف حساب الشريك — ${p['name']??''}',summaryBoxes:[
        StatBoxData(number:'1',title:'سقايات شمسي',value:'${agg('solar','operations')} • ${(agg('solar','minutes')/60).toStringAsFixed(2)} ساعة',isBlueTint:true),
        StatBoxData(number:'2',title:'قيمة شمسي',value:'${fmt(agg('solar','amount'))} ريال'),
        StatBoxData(number:'3',title:'سقايات ديزل',value:'${agg('diesel','operations')} • ${(agg('diesel','minutes')/60).toStringAsFixed(2)} ساعة',isBlueTint:true),
        StatBoxData(number:'4',title:'قيمة ديزل',value:'${fmt(agg('diesel','amount'))} ريال'),
        StatBoxData(number:'5',title:'له بالحركات',value:'${fmt(lh)} ريال'),StatBoxData(number:'6',title:'عليه بالحركات',value:'${fmt(ah)} ريال',isBlueTint:true),
        StatBoxData(number:'7',title:'رصيد نهاية الفترة',value:PartyStatementBalanceDisplay.format(close??{'balance':0},money:(v)=>fmt(v.round())),isLarge:true),
        StatBoxData(number:'8',title:'الرصيد الحالي',value:PartyStatementBalanceDisplay.format({'balance':_n(summary['balance'])},money:(v)=>fmt(v.round()))),
      ],columns:const ['التاريخ','البيان','له','عليه','الرصيد'],rows:table,footerTotalRow:['إجمالي الحركات','','${fmt(lh)}','${fmt(ah)}',PartyStatementBalanceDisplay.format(close??{'balance':0},money:(v)=>fmt(v.round()))],additionalSections:[if(close!=null) OfficialReportTableSection(title:'صافي أرباح الشريك بعد المصروفات (مستقل عن الحركات)',columns:const ['البيان','له','عليه'],rows:[['صافي أرباح الشريك بعد المصروفات',fmt(_n(close['lah'])),fmt(_n(close['alayh']))]]),OfficialReportTableSection(title:'إجمالي المصروفات العامة',columns:const ['البيان','المبلغ'],rows:[['نصيب الشريك من المصروفات العامة',fmt(partnerSharedExpenses)]])],pageFormat:PdfPageFormat.a4.landscape,minTableRows:6);
    }catch(e){if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(friendlyError(e))));}
  }
  Map<String,Object?>? get partner=>selectedId==null?null:partners.cast<Map<String,Object?>>().firstWhere((x)=>x['id']==selectedId,orElse:()=>{});
  int _n(Object? v)=>(v as num?)?.round()??0;
  String _date(Object? value){final d=DateTime.tryParse('$value');return d==null?'—':'${d.day}/${d.month}/${d.year}';}
  String _type(Object? value)=>switch('$value'){ 'payment'=>'دفعة للشريك','share_accrual'=>'استحقاق أرباح','partner_profit_total'=>'صافي أرباح الشريك بعد المصروفات','partner_irrigation_info'=>'سقاية خاصة بالشريك','opening_balance'=>'رصيد افتتاحي','irrigation'=>'سقاية على حساب الشريك',_=>'حركة محاسبية'};
  IconData _typeIcon(Object? value)=>switch('$value'){ 'payment'=>Icons.payments_rounded,'share_accrual'||'partner_profit_total'=>Icons.trending_up_rounded,'opening_balance'=>Icons.flag_rounded,_=>Icons.receipt_long_rounded};
  Widget _kpi(String label,String value,IconData icon,Color color)=>Expanded(child:Container(padding:EdgeInsets.all(15),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(20),border:Border.all(color:_reportLine)),child:Row(children:[Container(width:42,height:42,decoration:BoxDecoration(color:color.withValues(alpha: .12),borderRadius:BorderRadius.circular(13)),child:Icon(icon,color:color)),SizedBox(width:10),Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text(label,style:TextStyle(color:_reportInk.withValues(alpha: .55),fontSize:11)),SizedBox(height:4),Text(value,style:TextStyle(color:_reportInk,fontSize:16,fontWeight:FontWeight.w900))]))])));
  Widget _movement(Map<String,Object?> x){final kind='${x['type']??''}';final signed=_n(x['signed_amount']);final positive=signed>=0;final color=positive?_reportGreen:_reportOrange;final info=kind=='partner_irrigation_info';return Container(margin:EdgeInsets.only(bottom:11),padding:EdgeInsets.all(15),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(20),border:Border.all(color:_reportLine)),child:Row(crossAxisAlignment:CrossAxisAlignment.start,children:[Container(width:42,height:42,decoration:BoxDecoration(color:color.withValues(alpha: .12),borderRadius:BorderRadius.circular(14)),child:Icon(_typeIcon(x['type']),color:color)),SizedBox(width:12),Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Row(children:[Expanded(child:Text('${x['description']??_type(x['type'])}',maxLines:2,overflow:TextOverflow.ellipsis,style:TextStyle(fontWeight:FontWeight.w900,color:_reportInk))),Text(_date(x['date']),style:TextStyle(color:_reportInk.withValues(alpha: .5),fontSize:11))]),SizedBox(height:5),Text(_type(x['type']),style:TextStyle(color:color,fontSize:11,fontWeight:FontWeight.w800)),if(!info)...[SizedBox(height:8),Row(children:[Text(positive?'له':'عليه',style:TextStyle(color:color,fontWeight:FontWeight.w900)),SizedBox(width:6),Text(money(signed.abs()),style:TextStyle(color:color,fontWeight:FontWeight.w900)),Spacer(),Text('الرصيد ${money(_n(x['balance']))}',style:TextStyle(color:_reportInk.withValues(alpha: .62),fontSize:11,fontWeight:FontWeight.w700))])] else Padding(padding:EdgeInsets.only(top:6),child:Text('بيان السقاية فقط؛ دون عرض ربحها بشكل منفصل',style:TextStyle(fontSize:11,color:_reportInk))) ]))]));}
  @override
  Widget build(BuildContext context) {
    final p = partner;
    final bal = _n(summary['balance']);
    final periodSummary = rows.where((x) => x['type'] == 'partner_profit_total').firstOrNull;
    final periodBal = _n(periodSummary?['balance']);
    final financialRows = rows.where((x) => !const {'partner_profit_total', 'partner_irrigation_info', 'current_balance', 'opening_balance', 'carried_balance'}.contains(x['type']));
    final lah = financialRows.fold<int>(0, (sum, x) => sum + _n(x['lah']));
    final alayh = financialRows.fold<int>(0, (sum, x) => sum + _n(x['alayh']));

    return Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(
        backgroundColor: _reportCream,
        appBar: AppBar(
          backgroundColor: _reportCream,
          elevation: 0,
          foregroundColor: _reportInk,
          title: const Text(
            'تفاصيل حسابات الشركاء',
            style: TextStyle(fontWeight: FontWeight.w900),
          ),
          actions: [
            IconButton(
              onPressed: _load,
              tooltip: 'تحديث',
              icon: const Icon(Icons.refresh_rounded),
            ),
            Padding(
              padding: const EdgeInsetsDirectional.only(end: 10),
              child: ReportPdfLongPress(
  onLongPress: () => ReportPdfPreviewService.shareOnLongPress(_print),
  child: FilledButton.icon(
                onPressed: _print,
                style: FilledButton.styleFrom(
                  backgroundColor: _reportOliveDark,
                  foregroundColor: Colors.white,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(13),
                  ),
                ),
                icon: const Icon(Icons.picture_as_pdf_rounded, size: 18),
                label: const Text('PDF'),
              ),
),
            ),
          ],
        ),
        body: loading
            ? const Center(child: CircularProgressIndicator())
            : error != null
                ? ErrorBox(error!)
                : ListView(
                    padding: const EdgeInsets.fromLTRB(18, 4, 18, 30),
                    children: [
                      Container(
                        padding: const EdgeInsets.all(21),
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            colors: <Color>[_reportOliveDark, _reportOlive],
                          ),
                          borderRadius: BorderRadius.circular(27),
                        ),
                        child: Row(
                          children: [
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    'كشف حساب مالي',
                                    style: TextStyle(
                                      color: Colors.white.withValues(alpha: .72),
                                      fontSize: 12,
                                    ),
                                  ),
                                  const SizedBox(height: 6),
                                  Text(
                                    p == null
                                        ? 'اختر شريكاً'
                                        : p['name']?.toString() ?? 'اختر شريكاً',
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 23,
                                      fontWeight: FontWeight.w900,
                                    ),
                                  ),
                                  const SizedBox(height: 7),
                                  Text(
                                    'كل الحركات مترجمة إلى له وعليه من دفتر الأستاذ المركزي',
                                    style: TextStyle(
                                      color: Colors.white.withValues(alpha: .82),
                                      fontSize: 11,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const Icon(
                              Icons.groups_rounded,
                              color: Colors.white,
                              size: 46,
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 14),
                      Container(
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          color: _reportSurface,
                          borderRadius: BorderRadius.circular(20),
                          border: Border.all(color: _reportLine),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            TextField(
                              onChanged: (v) => setState(() => partnerSearch = v),
                              decoration: const InputDecoration(
                                labelText: 'اكتب اسم الشريك للبحث',
                                hintText: 'اكتب الاسم ثم اختر الشريك من النتائج',
                                prefixIcon: Icon(Icons.person_search_rounded),
                                border: OutlineInputBorder(),
                              ),
                            ),
                            if (partnerSearch.trim().isNotEmpty) ...[
                              const SizedBox(height: 8),
                              for (final x in partners
                                  .where((x) => '${x['name'] ?? ''}'
                                      .toLowerCase()
                                      .contains(partnerSearch.trim().toLowerCase()))
                                  .take(8))
                                ListTile(
                                  dense: true,
                                  leading: Icon(
                                    Icons.person_outline_rounded,
                                    key: null,
                                    color: _reportOliveDark,
                                  ),
                                  title: Text('${x['name'] ?? ''}'),
                                  subtitle: (x['active'] as num?)?.toInt() == 1
                                      ? null
                                      : const Text('شريك غير نشط — كشف تاريخي'),
                                  selected: selectedId == x['id'],
                                  onTap: () {
                                    setState(() {
                                      selectedId = x['id'] as int;
                                      partnerSearch = '${x['name'] ?? ''}';
                                    });
                                    _load();
                                  },
                                ),
                              if (partners
                                  .where((x) => '${x['name'] ?? ''}'
                                      .toLowerCase()
                                      .contains(partnerSearch.trim().toLowerCase()))
                                  .isEmpty)
                                const Padding(
                                  padding: EdgeInsets.all(8),
                                  child: Text('لا توجد أسماء مطابقة'),
                                ),
                            ],
                          ],
                        ),
                      ),
                      const SizedBox(height: 12),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          OutlinedButton.icon(
                            onPressed: () => _pickDate(true),
                            icon: const Icon(Icons.calendar_today_rounded, size: 16),
                            label: Text(
                              from == null ? 'من تاريخ' : 'من ${_date(from)}',
                            ),
                          ),
                          OutlinedButton.icon(
                            onPressed: () => _pickDate(false),
                            icon: const Icon(Icons.event_rounded, size: 16),
                            label: Text(
                              to == null ? 'إلى تاريخ' : 'إلى ${_date(to)}',
                            ),
                          ),
                          ...reportQuickRangeButtons(
                            context,
                            onSelected: (rangeFrom, rangeTo) {
                              setState(() {
                                from = rangeFrom;
                                to = rangeTo;
                              });
                              _load();
                            },
                          ),
                          if (from != null || to != null)
                            TextButton(
                              onPressed: () {
                                setState(() {
                                  from = null;
                                  to = null;
                                });
                                _load();
                              },
                              child: const Text('مسح الفترة'),
                            ),
                        ],
                      ),
                      const SizedBox(height: 15),
                      if (p != null)
                        Container(
                          padding: const EdgeInsets.all(16),
                          decoration: BoxDecoration(
                            color: _reportSurface,
                            borderRadius: BorderRadius.circular(20),
                            border: Border.all(color: _reportLine),
                          ),
                          child: Row(
                            children: [
                              Container(
                                width: 48,
                                height: 48,
                                decoration: BoxDecoration(
                                  color: _reportCream,
                                  borderRadius: BorderRadius.circular(15),
                                ),
                                child: Icon(
                                  p['ownership_mode'] == 'percentage'
                                      ? Icons.percent_rounded
                                      : Icons.pie_chart_rounded,
                                  color: _reportOliveDark,
                                ),
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      'أساس توزيع الأرباح',
                                      style: TextStyle(
                                        color: _reportInk.withValues(alpha: .55),
                                        fontSize: 11,
                                      ),
                                    ),
                                    const SizedBox(height: 3),
                                    Text(
                                      p['ownership_mode'] == 'percentage'
                                          ? 'نسبة ملكية ${p['ownership_percentage'] ?? 0}%'
                                          : '${p['shares_count'] ?? 0} حصص',
                                      style: TextStyle(
                                        fontFamily: null,
                                        fontWeight: FontWeight.w900,
                                        color: _reportInk,
                                        fontSize: 17,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              OutlinedButton.icon(
                                onPressed: () => Navigator.push(
                                  context,
                                  MaterialPageRoute(
                                    builder: (_) => RecordDetailsPage(
                                      widget.r,
                                      kind: 'partner',
                                      id: selectedId!,
                                      title: 'تفاصيل الشريك',
                                    ),
                                  ),
                                ),
                                icon: const Icon(Icons.open_in_new_rounded, size: 16),
                                label: const Text('ملف الشريك'),
                              ),
                            ],
                          ),
                        ),
                      const SizedBox(height: 12),
                      Row(
                        children: [
                          _kpi(
                            'الرصيد الحالي',
                            money(bal),
                            Icons.account_balance_wallet_rounded,
                            bal >= 0 ? _reportGreen : _reportOrange,
                          ),
                          const SizedBox(width: 9),
                          _kpi(
                            from != null || to != null ? 'رصيد نهاية الفترة' : 'الرصيد الختامي',
                            money(periodBal),
                            Icons.event_available_rounded,
                            periodBal >= 0 ? _reportGreen : _reportOrange,
                          ),
                        ],
                      ),
                      const SizedBox(height: 9),
                      Row(
                        children: [
                          _kpi('إجمالي له', money(lah), Icons.south_west_rounded, _reportGreen),
                          const SizedBox(width: 9),
                          _kpi('إجمالي عليه', money(alayh), Icons.north_east_rounded, _reportOrange),
                        ],
                      ),
                      const SizedBox(height: 9),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 12),
                        decoration: BoxDecoration(color: _reportSurface, borderRadius: BorderRadius.circular(16), border: Border.all(color: _reportLine)),
                        child: Row(children: [
                          Icon(Icons.receipt_long_rounded, color: _reportOrange),
                          const SizedBox(width: 9),
                          Expanded(child: Text('نصيب الشريك من المصروفات العامة', style: TextStyle(color: _reportInk, fontWeight: FontWeight.w800))),
                          Text(money(sharedExpenses), style: TextStyle(color: _reportOrange, fontWeight: FontWeight.w900)),
                        ]),
                      ),
                      if(hybridSystem) ...[
                        const SizedBox(height:12),Container(padding:const EdgeInsets.all(14),decoration:BoxDecoration(color:_reportSurface,borderRadius:BorderRadius.circular(18),border:Border.all(color:_reportLine)),child:Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[Text('تفصيل السقايات الخاصة بالشريك — النوع الثالث',style:TextStyle(color:_reportInk,fontWeight:FontWeight.w900)),const SizedBox(height:10),Text('شمسي: ${hybridSolar['operations']??0} سقاية • ${((hybridSolar['minutes']??0)/60).toStringAsFixed(2)} ساعة • ${money(hybridSolar['amount']??0)}',style:TextStyle(color:_reportGreen,fontWeight:FontWeight.w800)),const SizedBox(height:6),Text('ديزل: ${hybridDiesel['operations']??0} سقاية • ${((hybridDiesel['minutes']??0)/60).toStringAsFixed(2)} ساعة • ${money(hybridDiesel['amount']??0)}',style:TextStyle(color:_reportOrange,fontWeight:FontWeight.w800))])),
                      ],
                      const SizedBox(height: 18),
                      Row(
                        children: [
                          Icon(Icons.timeline_rounded, color: _reportOliveDark),
                          const SizedBox(width: 8),
                          Text(
                            'سجل الحركات',
                            key: null,
                            style: TextStyle(
                              fontWeight: FontWeight.w900,
                              fontSize: 19,
                              color: _reportInk,
                            ),
                          ),
                          const Spacer(),
                          Text(
                            '${rows.length} حركة',
                            style: TextStyle(
                              color: _reportInk.withValues(alpha: .55),
                              fontSize: 12,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      if (selectedId == null || partners.isEmpty)
                        const EmptyView('أضف شريكاً لعرض كشف الحساب')
                      else if (rows.isEmpty)
                        Container(
                          padding: const EdgeInsets.all(30),
                          decoration: BoxDecoration(
                            color: _reportSurface,
                            borderRadius: BorderRadius.circular(20),
                          ),
                          child: Column(
                            key: null,
                            children: [
                              Icon(Icons.inbox_rounded, size: 42, color: _reportOlive),
                              SizedBox(height: 8),
                              Text('لا توجد حركات في الفترة المحددة'),
                            ],
                          ),
                        )
                      else
                        ...[
                          for (final x in rows.take(300)) _movement(x),
                        ],
                    ],
                  ),
      ),
    );
  }
}

class NotificationsPage extends StatefulWidget {
  final StationRepository r;
  const NotificationsPage(this.r, {super.key});
  @override
  State<NotificationsPage> createState() => _NotificationsState();
}

class _NotificationsState extends State<NotificationsPage> {
  List<Map<String, Object?>> rows = [];
  String snoozeNote(Map<String, Object?> x) {
    final until = DateTime.tryParse('${x['snoozed_until'] ?? ''}');
    return until != null && until.isAfter(AppClock.now())
        ? '\nمؤجّل حتى ${until.toString().substring(0, 16)}'
        : '';
  }

  Future<void> load() async {
    final x = await widget.r.notifications();
    if (mounted) setState(() => rows = x);
  }

  @override
  void initState() {
    super.initState();
    load();
  }

  @override
  Widget build(c) => PageFrame(
    title: 'الإشعارات',
    subtitle: 'تنبيهات المستفيدين وحالات القراءة',
    child: rows.isEmpty
        ? const EmptyView('لا توجد إشعارات')
        : ListView(
            children: [
              for (final x in rows)
                Card(
                  child: ListTile(
                    onTap: () async {
                      if (!await runGuarded(
                        context,
                        () => widget.r.markNotificationRead(x['id'] as int),
                      )) {
                        return;
                      }
                      load();
                    },
                    leading: Icon(
                      x['read_at'] == null
                          ? Icons.notifications_active
                          : Icons.notifications_none,
                      color: x['read_at'] == null ? _cyan : null,
                    ),
                    title: Text('${x['title']}'),
                    subtitle: Text(
                      '${x['body']}\n${x['created_at']}${snoozeNote(x)}',
                    ),
                    trailing: PopupMenuButton<int>(
                      tooltip: 'تأجيل التنبيه',
                      icon: const Icon(Icons.snooze_rounded),
                      onSelected: (m) async {
                        if (!await runGuarded(
                          context,
                          () => widget.r.snoozeNotification(
                            x['id'] as int,
                            minutes: m,
                          ),
                        )) {
                          return;
                        }
                        await load();
                      },
                      itemBuilder: (_) => const [
                        PopupMenuItem(value: 10, child: Text('10 دقائق')),
                        PopupMenuItem(value: 60, child: Text('ساعة')),
                        PopupMenuItem(value: 1440, child: Text('يوم')),
                      ],
                    ),
                  ),
                ),
            ],
          ),
  );
}

class SettingsPage extends StatefulWidget {
  final StationRepository r;
  final int userId;
  final bool manager;
  final ValueChanged<String>? onSystemTypeChanged;
  const SettingsPage(
    this.r, {
    required this.userId,
    required this.manager,
    this.onSystemTypeChanged,
    super.key,
  });
  @override
  State<SettingsPage> createState() => _SettingsState();
}

class _SettingsState extends State<SettingsPage> {
  Map<String, String> s = {};
  bool _bubbleEnabled = false;
  bool _bubbleBusy = false;
  String _shortcutLabel = 'منظومة';
  Uint8List? _shortcutIconBytes;
  bool _shortcutBusy = false;

  Future<void> _loadShortcutLabel() async {
    try {
      final value = await _appShortcutChannel.invokeMethod<String>('getShortcutLabel');
      if (mounted && value != null && value.trim().isNotEmpty) {
        setState(() => _shortcutLabel = value);
      }
    } catch (_) {
      // Home-screen shortcut names are supported only by Android launchers
      // that expose the pinned-shortcut API.
    }
  }

  Future<void> _loadShortcutIcon() async {
    try {
      final bytes = await _appShortcutChannel.invokeMethod<Uint8List>('getShortcutIcon');
      if (mounted && bytes != null && bytes.isNotEmpty) {
        setState(() => _shortcutIconBytes = bytes);
      }
    } catch (_) {
      // Older installed builds may not expose custom shortcut icons yet.
    }
  }

  Future<void> _chooseShortcutIcon() async {
    if (_shortcutBusy) return;
    try {
      final picked = await FilePicker.platform.pickFiles(
        type: FileType.image,
        allowMultiple: false,
        withData: true,
      );
      if (picked == null || picked.files.isEmpty) return;
      final file = picked.files.single;
      final bytes = file.bytes ??
          (file.path == null ? null : await File(file.path!).readAsBytes());
      if (bytes == null || bytes.isEmpty) {
        throw StateError('تعذر قراءة الصورة المختارة من المعرض.');
      }
      if (bytes.length > 8 * 1024 * 1024) {
        throw StateError('اختر صورة لا يتجاوز حجمها 8 ميجابايت.');
      }
      if (!mounted) return;
      setState(() => _shortcutBusy = true);
      final accepted = await _appShortcutChannel.invokeMethod<bool>(
        'setShortcutIcon',
        {'imageBytes': bytes},
      );
      if (!mounted) return;
      if (accepted == true) {
        setState(() => _shortcutIconBytes = bytes);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('تم تجهيز صورة الاختصار. أكّد إضافته إلى الشاشة الرئيسية إذا طلب Android ذلك.'),
          ),
        );
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('تعذر تحديث الاختصار؛ قد لا يدعم مشغّل الهاتف تثبيت الاختصارات.')),
        );
      }
    } on PlatformException catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(e.message ?? 'تعذر تحديث صورة الاختصار.')),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('$e')),
        );
      }
    } finally {
      if (mounted) setState(() => _shortcutBusy = false);
    }
  }

  Future<void> _saveShortcutLabel(String value) async {
    final label = value.trim();
    if (label.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('اكتب اسمًا للأيقونة أولاً.')),
      );
      return;
    }
    if (label.length > 40) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('اسم الأيقونة يجب ألا يتجاوز 40 حرفًا.')),
      );
      return;
    }
    if (_shortcutBusy) return;
    setState(() => _shortcutBusy = true);
    try {
      final accepted = await _appShortcutChannel.invokeMethod<bool>(
        'setShortcutLabel',
        {'label': label},
      );
      if (accepted == true && mounted) {
        setState(() => _shortcutLabel = label);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('تم إرسال طلب تحديث اختصار الشاشة الرئيسية. وافق على الإضافة إذا ظهرت رسالة Android.')),
        );
      } else if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('هذا المشغّل لا يدعم تثبيت اختصارات الشاشة الرئيسية.')),
        );
      }
    } on PlatformException catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(e.message ?? 'تعذر تحديث اسم الأيقونة.')),
        );
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('تغيير اسم اختصار الشاشة الرئيسية متاح على Android 8 أو أحدث.')),
        );
      }
    } finally {
      if (mounted) setState(() => _shortcutBusy = false);
    }
  }

  Future<void> _loadBubbleState() async {
    try {
      // Permission availability is not the running state; query the service separately.
      final running = await _floatingBubbleChannel.invokeMethod<bool>('isBubbleRunning');
      if (mounted) setState(() => _bubbleEnabled = running ?? false);
    } catch (_) {
      if (mounted) setState(() => _bubbleEnabled = false);
    }
  }

  Future<void> _setBubbleEnabled(bool enable) async {
    if (_bubbleBusy) return;
    setState(() => _bubbleBusy = true);
    try {
      if (enable) {
        final allowed = await _floatingBubbleChannel.invokeMethod<bool>('canDrawOverlays') ?? false;
        if (!allowed) {
          await _floatingBubbleChannel.invokeMethod<bool>('requestOverlayPermission');
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('اسمح لساقية بالظهور فوق التطبيقات، ثم ارجع واضغط تشغيل الفقاعة مرة أخرى.')),
            );
          }
          return;
        }
        await _floatingBubbleChannel.invokeMethod<bool>('startBubble');
        if (mounted) {
          setState(() => _bubbleEnabled = true);
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('تم تشغيل فقاعة ساقية. يمكنك سحبها، وإيقافها من هذا المفتاح.')),
          );
        }
      } else {
        await _floatingBubbleChannel.invokeMethod<bool>('stopBubble');
        if (mounted) {
          setState(() => _bubbleEnabled = false);
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('تم إيقاف الفقاعة وإزالة ظهورها فوق التطبيقات.')),
          );
        }
      }
    } on PlatformException catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(e.message ?? 'تعذر تغيير حالة الفقاعة')),
      );
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('ميزة الفقاعة متاحة على أجهزة Android فقط.')),
      );
      }
    } finally {
      if (mounted) setState(() => _bubbleBusy = false);
    }
  }

  Future<void> load() async {
    final x = await widget.r.settings();
    // أي حفظ لإعداد يمر من هنا: نطبّق التفضيلات الحية (اسم التطبيق، الحركة، التنبيهات، مصدر الوقت).
    await AppPrefs.apply(x);
    if (mounted) setState(() => s = x);
  }

  @override
  void initState() {
    super.initState();
    load();
    _loadBubbleState();
    _loadShortcutLabel();
    _loadShortcutIcon();
  }

  Future<void> edit(
    String key,
    String label, {
    bool numeric = false,
    String? preset,
  }) async {
    final c = TextEditingController(text: preset ?? s[key] ?? '');
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => FormDialog(
        title: label,
        children: [
          TextField(
            controller: c,
            keyboardType: numeric ? TextInputType.number : null,
            decoration: InputDecoration(labelText: label),
          ),
        ],
        onSave: () => Navigator.pop(context, c.text.trim().isNotEmpty),
      ),
    );
    if (ok == true) {
      if (key == 'financial_year_start' &&
          !PeriodRanges.validFinancialYearStart(c.text)) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('الصيغة المطلوبة: شهر-يوم مثل 01-01 أو 07-01'),
            ),
          );
        }
        return;
      }
      if (key == 'system_type') {
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('نوع المنظومة ثابت منذ الإعداد الأولي ولا يمكن تغييره')));
        return;
      } else {
        if (!mounted) return;
        if (!await runGuarded(context, () => widget.r.setSetting(key, c.text))) {
          return;
        }
      }
      await load();
    }
  }

  Future<void> _saveAppearance(String key, String value) async {
    try {
      await widget.r.setSetting(key, value);
      await load();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('تم تطبيق المظهر الجديد على التطبيق')),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('تعذر حفظ المظهر: ${friendlyError(e)}')),
        );
      }
    }
  }

  Future<void> editMessageTemplates() async {
    const keys = [
      MessageTemplateService.irrigationKey,
      MessageTemplateService.quickIrrigationKey,
      MessageTemplateService.receiptKey,
      MessageTemplateService.paymentKey,
      MessageTemplateService.smartQueueKey,
    ];
    const labels = ['رسالة السقاية', 'رسالة السقاية السريعة', 'رسالة القبض', 'رسالة الدفع', 'رسالة الدور الذكي'];
    var selected = keys.first;
    final controllers = <String, TextEditingController>{
      for (final key in keys)
        key: TextEditingController(
          text: s[key] ?? MessageTemplateService.defaultFor(key, systemType: s['system_type']),
        ),
    };
    try {
      await showDialog<void>(
        context: context,
        builder: (dialogContext) => StatefulBuilder(
          builder: (context, refresh) => AlertDialog(
            title: const Text('قوالب الرسائل'),
            content: SizedBox(
              width: 560,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    const Text('اختر نوع الرسالة ثم عدّل نصها. لإضافة معلومة، اخترها من القائمة؛ لا تحتاج إلى كتابة أي رموز.'),
                    const SizedBox(height: 12),
                    DropdownButtonFormField<String>(
                      initialValue: selected,
                      isExpanded: true,
                      decoration: const InputDecoration(labelText: 'نوع الرسالة'),
                      items: [
                        for (var i = 0; i < keys.length; i++)
                          DropdownMenuItem(value: keys[i], child: Text(labels[i])),
                      ],
                      onChanged: (value) => refresh(() => selected = value ?? keys.first),
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      key: ValueKey('message-template-$selected'),
                      controller: controllers[selected],
                      onChanged: (_) => refresh(() {}),
                      minLines: 8,
                      maxLines: 14,
                      decoration: const InputDecoration(labelText: 'نص الرسالة', border: OutlineInputBorder(), alignLabelWithHint: true),
                    ),
                    const SizedBox(height: 12),
                    const Text('إضافة معلومة إلى الرسالة', style: TextStyle(fontWeight: FontWeight.bold)),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        for (final field in MessageTemplateService.availableFields(selected, systemType: s['system_type']))
                          ActionChip(
                            label: Text(field),
                            onPressed: () {
                              final controller = controllers[selected]!;
                              final text = controller.text;
                              final selection = controller.selection;
                              final insertion = '{$field}';
                              final start = selection.isValid ? selection.start : text.length;
                              final end = selection.isValid ? selection.end : text.length;
                              controller.value = TextEditingValue(
                                text: text.replaceRange(start, end, insertion),
                                selection: TextSelection.collapsed(offset: start + insertion.length),
                              );
                              refresh(() {});
                            },
                          ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    OutlinedButton.icon(
                      onPressed: () => refresh(() => controllers[selected]!.text = MessageTemplateService.defaultFor(selected, systemType: s['system_type'])),
                      icon: const Icon(Icons.restore),
                      label: const Text('استعادة النص الافتراضي'),
                    ),
                    const Divider(),
                    const Text('معاينة تجريبية', style: TextStyle(fontWeight: FontWeight.bold)),
                    const SizedBox(height: 6),
                    Text(MessageTemplateService.preview(controllers[selected]!.text, key: selected, systemType: s['system_type'])),
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('إلغاء')),
              FilledButton.icon(
                onPressed: () async {
                  try {
                    for (final key in keys) {
                      await widget.r.setSetting(key, controllers[key]!.text);
                    }
                    await load();
                    if (dialogContext.mounted) Navigator.pop(dialogContext);
                    if (mounted) ScaffoldMessenger.of(this.context).showSnackBar(const SnackBar(content: Text('تم حفظ قوالب الرسائل')));
                  } catch (e) {
                    if (dialogContext.mounted) ScaffoldMessenger.of(dialogContext).showSnackBar(SnackBar(content: Text('تعذر حفظ القوالب: $e')));
                  }
                },
                icon: const Icon(Icons.save),
                label: const Text('حفظ القوالب'),
              ),
            ],
          ),
        ),
      );
    } finally {
      for (final controller in controllers.values) {
        controller.dispose();
      }
    }
  }

  Widget _appearanceSettings() {
    final selected = s['theme_key'] ?? 'olive';
    final mode = s['theme_mode'] ?? 'system';
    const keys = ['olive', 'ocean', 'emerald', 'violet', 'rose'];
    return SettingGroup(
      title: 'المظهر والثيمات',
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 6),
          child: Text(
            'اختر لوحة ألوان عصرية، وسيتم حفظ اختيارك لهذا التطبيق.',
            style: TextStyle(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
              fontSize: 12,
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          child: Wrap(
            spacing: 9,
            runSpacing: 9,
            children: [
              for (final key in keys)
                ChoiceChip(
                  selected: selected == key,
                  onSelected: selected == key
                      ? null
                      : (_) => _saveAppearance('theme_key', key),
                  avatar: CircleAvatar(
                    radius: 9,
                    backgroundColor: SaqiaTheme.accent(key),
                    child: selected == key
                        ? const Icon(Icons.check, size: 12, color: Colors.white)
                        : null,
                  ),
                  label: Text(SaqiaTheme.name(key)),
                ),
            ],
          ),
        ),
        ListTile(
          leading: const Icon(Icons.brightness_6_rounded),
          title: const Text('وضع العرض'),
          subtitle: const Text('فاتح أو داكن أو حسب إعداد الجهاز'),
          trailing: SizedBox(
            width: 145,
            child: DropdownButtonFormField<String>(
              // ignore: deprecated_member_use
              value: const ['system', 'light', 'dark'].contains(mode)
                  ? mode
                  : 'system',
              isExpanded: true,
              decoration: const InputDecoration(isDense: true),
              items: const [
                DropdownMenuItem(value: 'system', child: Text('تلقائي')),
                DropdownMenuItem(value: 'light', child: Text('فاتح')),
                DropdownMenuItem(value: 'dark', child: Text('داكن')),
              ],
              onChanged: (value) {
                if (value != null && value != mode) {
                  _saveAppearance('theme_mode', value);
                }
              },
            ),
          ),
        ),
      ],
    );
  }

  Future<void> users() async {
    final x = await AdminService(widget.r.db).users();
    if (!mounted) return;
    showDialog(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('المستخدمون'),
        content: SizedBox(
          width: 450,
          height: 360,
          child: ListView(
            children: [
              for (final u in x)
                ListTile(
                  title: Text('${u['name']}'),
                  subtitle: Text(
                    '${u['username']} • ${roleArabic('${u['role']}')}',
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  String roleArabic(String x) =>
      {
        'manager': 'مدير',
        'accountant': 'محاسب',
        'operations': 'تشغيل',
        'beneficiary': 'مستفيد',
      }[x] ??
      'مستخدم';

  Future<void> reconcileCashAndBank() async {
    final balances = <String, TextEditingController>{};
    final references = <String, TextEditingController>{};
    final notes = <String, TextEditingController>{};
    try {
      if (!widget.manager) throw StateError('مطابقة النقد والبنك متاحة للمدير فقط');
      final fiscalStartSetting = s['financial_year_start'] ?? '01-01';
      final currentStart = PeriodRanges.financialYearStart(AppClock.now(), fiscalStartSetting);
      final endExclusive = DateTime(currentStart.year, currentStart.month, currentStart.day);
      final start = PeriodRanges.financialYearStart(DateTime(currentStart.year - 1, 12, 31), fiscalStartSetting);
      final stationId = await widget.r.accounting.currentStationId();
      final targets = await widget.r.accounting.cashReconciliationTargets(
        stationId: stationId, endExclusive: endExclusive,
      );
      if (!mounted) return;
      if (targets.isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('لا توجد حسابات نقدية أو بنكية تحتاج إلى مطابقة لهذه المحطة')),
        );
        return;
      }
      for (final target in targets) {
        final code = '${target['account_code']}';
        balances[code] = TextEditingController();
        references[code] = TextEditingController();
        notes[code] = TextEditingController();
      }
      String sourceLabel(String type) => switch (type) {
        'cash_count' => 'عدّ نقدي فعلي',
        'bank_statement' => 'كشف حساب بنكي',
        'wallet_statement' => 'كشف محفظة إلكترونية',
        _ => 'مستند رصيد فعلي',
      };
      final lastDay = endExclusive.subtract(const Duration(days: 1));
      final accepted = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('مطابقة النقد وكشوف البنوك'),
          content: SizedBox(
            width: 560,
            height: 500,
            child: ListView(
              children: [
                Text('المحطة الحالية • تاريخ القطع ${DateFormat('yyyy/MM/dd').format(lastDay)}'),
                const SizedBox(height: 8),
                const Text('أدخل الرصيد الفعلي أو رصيد الكشف كما في تاريخ القطع. للحساب البنكي أدخل مرجع الكشف. تحفظ المحاولة للتدقيق ولا ينشأ قيد تسوية تلقائي.'),
                const SizedBox(height: 14),
                for (final target in targets) ...[
                  Card(
                    child: Padding(
                      padding: const EdgeInsets.all(12),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('${target['account_code']} • ${target['account_name']}', style: const TextStyle(fontWeight: FontWeight.w800)),
                          Text('${sourceLabel('${target['source_type']}')} • ${target['currency']} • رصيد الأستاذ بتاريخ القطع: ${money(target['book_balance'])}'),
                          if ((target['cashbox_names'] as List).isNotEmpty)
                            Text('الصناديق المرتبطة: ${(target['cashbox_names'] as List).join('، ')}'),
                          if (target['currency_conflict'] == true)
                            const Text('خطأ: الحساب مرتبط بصناديق بعملات مختلفة، ولا يمكن مطابقتها معًا.'),
                          const SizedBox(height: 8),
                          TextField(
                            controller: balances['${target['account_code']}'],
                            keyboardType: const TextInputType.numberWithOptions(signed: true),
                            decoration: InputDecoration(
                              labelText: 'الرصيد الفعلي بوحدة ${target['currency']}',
                              hintText: 'أدخل رقمًا صحيحًا دون فواصل',
                            ),
                          ),
                          if ('${target['source_type']}' != 'cash_count')
                            TextField(
                              controller: references['${target['account_code']}'],
                              decoration: const InputDecoration(labelText: 'مرجع الكشف/المستند (مطلوب)'),
                            ),
                          TextField(
                            controller: notes['${target['account_code']}'],
                            decoration: const InputDecoration(labelText: 'ملاحظات (اختياري)'),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('إلغاء')),
            FilledButton(onPressed: () => Navigator.pop(dialogContext, true), child: const Text('حفظ واعتماد المطابقات الصفرية')),
          ],
        ),
      );
      if (accepted != true || !mounted) return;
      final entries = <Map<String, Object?>>[];
      for (final target in targets) {
        final code = '${target['account_code']}';
        final raw = balances[code]!.text.trim().replaceAll(',', '').replaceAll('٬', '');
        final value = int.tryParse(raw);
        if (value == null) throw FormatException('أدخل رصيدًا صحيحًا للحساب $code');
        entries.add({
          'account_code': code,
          'actual_balance': value,
          'reference': references[code]!.text.trim(),
          'notes': notes[code]!.text.trim(),
        });
      }
      final results = await widget.r.accounting.recordCashReconciliations(
        stationId: stationId,
        start: start,
        endExclusive: endExclusive,
        userId: widget.userId,
        entries: entries,
      );
      if (!mounted) return;
      final resultLines = results.map((row) =>
        '${row['account_code']}: دفتر ${money(row['book_balance'])} / فعلي ${money(row['actual_balance'])} / فرق ${money(row['difference'])}'
      ).join('\n');
      final hasDifference = results.any((row) => row['difference'] != 0);
      await showDialog<void>(
        context: context,
        builder: (d) => AlertDialog(
          title: Text(hasDifference ? 'سُجلت فروق — الإقفال ممنوع' : 'تم اعتماد المطابقات الصفرية'),
          content: SingleChildScrollView(
            child: Text('$resultLines\n\n${hasDifference ? 'راجع سبب الفرق وسجّل أي تسوية مبررة في فترة مفتوحة، ثم أعد العدّ/المطابقة. لا ينشئ التطبيق قيد تسوية تلقائيًا.' : 'أعيد فحص رصيد الأستاذ عند الإقفال؛ أي حركة لاحقة تغيّر الرصيد ستجعل المطابقة قديمة وتمنع الإقفال.'}'),
          ),
          actions: [TextButton(onPressed: () => Navigator.pop(d), child: const Text('إغلاق'))],
        ),
      );
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('$e')));
    } finally {
      for (final controller in [...balances.values, ...references.values, ...notes.values]) {
        controller.dispose();
      }
    }
  }

  Future<void> close() async {
    try {
      if (!widget.manager) throw StateError('إقفال السنة المالية متاح للمدير فقط');
      final fiscalStartSetting = s['financial_year_start'] ?? '01-01';
      final currentStart = PeriodRanges.financialYearStart(AppClock.now(), fiscalStartSetting);
      final endExclusive = DateTime(currentStart.year, currentStart.month, currentStart.day);
      final start = PeriodRanges.financialYearStart(DateTime(currentStart.year - 1, 12, 31), fiscalStartSetting);
      final stationId = await widget.r.accounting.currentStationId();
      final preview = await widget.r.accounting.previewFiscalYear(
        stationId: stationId, start: start, endExclusive: endExclusive,
      );
      if (!mounted) return;
      final subledgerRows = (preview['subledger_reconciliation'] as List? ?? const [])
          .cast<Map<String, Object?>>();
      final actualCashRows = (preview['actual_cash_reconciliation'] as List? ?? const [])
          .cast<Map<String, Object?>>();
      final actualCashLines = actualCashRows.map((row) {
        final state = switch ('${row['evidence_status']}') {
          'matched' => 'مطابق ومعتمد',
          'missing' => 'لم يسجل بعد',
          'stale' => 'قديم — تغير رصيد الأستاذ',
          'mixed_currency' => 'عملات مختلطة',
          'invalid_account' => 'حساب أستاذ غير موجود',
          _ => 'فرق ${money(row['difference'] ?? 0)}',
        };
        return '${row['account_code']} • ${row['account_name']}: دفتر ${money(row['book_balance'])} / فعلي ${row['actual_balance'] == null ? '—' : money(row['actual_balance'])} / $state';
      }).join('\n');
      String subledgerName(String kind) => switch (kind) {
        'beneficiaries' => 'المستفيدون',
        'workers' => 'العمال',
        'partners' => 'الشركاء',
        _ => kind,
      };
      final subledgerLines = subledgerRows.map((row) {
        final details = (row['mismatches'] as List? ?? const [])
            .cast<Map<String, Object?>>()
            .map((party) => '${party['name']}: فرق ${money(party['difference'])}')
            .join('، ');
        return '${subledgerName('${row['kind']}')}: دفتر فرعي ${money(row['subledger_balance'])} / أستاذ ${money(row['general_ledger_balance'])} / فرق ${money(row['difference'])}${details.isEmpty ? '' : '\n$details'}';
      }).join('\n');
      if (preview['valid'] != true) {
        await showDialog<void>(
          context: context,
          builder: (d) => AlertDialog(
            title: const Text('تعذّر إقفال السنة'),
            content: SingleChildScrollView(
              child: Text([
                ...(preview['errors'] as List).map((error) => '$error'),
                if (actualCashLines.isNotEmpty) '\nمطابقة العدّ النقدي وكشوف الحسابات:\n$actualCashLines',
                if (subledgerLines.isNotEmpty) '\nمطابقة الدفاتر الفرعية:\n$subledgerLines',
              ].join('\n')),
            ),
            actions: [TextButton(onPressed: () => Navigator.pop(d), child: const Text('إغلاق'))],
          ),
        );
        return;
      }
      final lastDay = endExclusive.subtract(const Duration(days: 1));
      final cashLines = (preview['cashbox_reconciliation'] as List)
          .map((r) => 'حساب ${r['code']}: صندوق ${money(r['cashbox_balance'])} / أستاذ ${money(r['ledger_balance'])}')
          .join('\n');
      final carryRows = (preview['carry_accounts'] as List)
          .where((r) => ['2100', '2200', '3000', '3100', '3200', '3300'].contains('${r['code']}'))
          .map((r) => '${r['code']} ${r['name']}: ${money(r['credit_balance'])}')
          .join('\n');
      final warningLines = (preview['warnings'] as List).map((w) => '• $w').join('\n');
      final accepted = await showDialog<bool>(
        context: context,
        builder: (d) => AlertDialog(
          title: const Text('مراجعة إقفال السنة المالية'),
          content: Text(
            'الفترة: ${DateFormat('yyyy/MM/dd').format(start)} – ${DateFormat('yyyy/MM/dd').format(lastDay)}\n'
            'الإيرادات: ${money(preview['income'])}\n'
            'المصروفات: ${money(preview['expenses'])}\n'
            'صافي النتيجة: ${money(preview['net_profit'])}\n\n'
            'ميزان المراجعة: مدين ${money(preview['trial_balance_debit'])} / دائن ${money(preview['trial_balance_credit'])}\n'
            'مطابقة الصناديق الحالية:\n${cashLines.isEmpty ? 'لا توجد صناديق مسجلة' : cashLines}\n\n'
            'العدّ النقدي وكشوف الحسابات عند نهاية السنة:\n${actualCashLines.isEmpty ? 'لا توجد حسابات تتطلب شهادة مطابقة' : actualCashLines}\n\n'
            'مطابقة الدفاتر الفرعية مع الأستاذ:\n${subledgerLines.isEmpty ? 'لا توجد بيانات' : subledgerLines}\n\n'
            'الأرصدة المرحّلة:\n${carryRows.isEmpty ? 'لا توجد أرصدة في الحسابات المحددة' : carryRows}\n\n'
            'تنبيهات قبل الاعتماد:\n$warningLines\n\n'
            'سيُقفل صافي النتائج في 3300. تبقى الأصول والالتزامات في الدفتر المتصل دون قيود افتتاحية مكررة.',
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(d, false), child: const Text('إلغاء')),
            FilledButton(onPressed: () => Navigator.pop(d, true), child: const Text('اعتماد الإقفال')),
          ],
        ),
      );
      if (accepted != true || !mounted) return;
      await widget.r.accounting.closeFiscalYear(
        stationId: stationId, start: start, endExclusive: endExclusive,
        userId: widget.userId, notes: 'إقفال معتمد من الإعدادات',
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('تم إقفال السنة المالية ${start.year} وترحيل نتيجتها')),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('$e')));
      }
    }
  }

  Future<void> _reopenClosure(int closureId) async {
    if (!widget.manager) return;
    final reason = TextEditingController();
    final accepted = await showDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
          title: const Text('إعادة فتح السنة المالية'),
          content: Column(mainAxisSize: MainAxisSize.min, children: [
            const Text('سيُسجَّل قيد عكسي لقيد الإقفال، ويُرفع القفل بعد إدخال سبب موثق. لا يُحذف سجل الإقفال.'),
            const SizedBox(height: 12),
            TextField(controller: reason, autofocus: true, maxLines: 2, decoration: const InputDecoration(labelText: 'سبب إعادة الفتح')),
          ]),
          actions: [
            TextButton(onPressed: () => Navigator.pop(d, false), child: const Text('إلغاء')),
            FilledButton(onPressed: () => Navigator.pop(d, true), child: const Text('عكس الإقفال وفتح السنة')),
          ],
      ),
    ) ?? false;
    final why = reason.text.trim();
    reason.dispose();
    if (!accepted || !mounted) return;
    if (why.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('سبب إعادة الفتح مطلوب')));
      return;
    }
    try {
      await widget.r.accounting.reopenFiscalYear(
        closureId: closureId, userId: widget.userId, reason: why,
      );
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('تم تسجيل عكس الإقفال وإعادة فتح السنة')));
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('$e')));
    }
  }

  Future<void> manageClosures() async {
    if (!widget.manager) return;
    final stationId = await widget.r.accounting.currentStationId();
    final all = await AdminService(widget.r.db).closedPeriods();
    final closures = all.where((r) => (r['station_id'] as num?)?.toInt() == stationId).toList();
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (d) => AlertDialog(
        title: const Text('سجل الإقفالات المالية'),
        content: SizedBox(
          width: 560,
          height: 420,
          child: closures.isEmpty
              ? const Center(child: Text('لا توجد إقفالات لهذه المحطة'))
              : ListView.separated(
                  itemCount: closures.length,
                  separatorBuilder: (_, __) => const Divider(height: 1),
                  itemBuilder: (c, index) {
                    final row = closures[index];
                    final status = '${row['status'] ?? 'locked'}';
                    final start = DateTime.tryParse('${row['period_start']}');
                    final end = DateTime.tryParse('${row['period_end_exclusive'] ?? row['period_end']}');
                    final title = start == null ? 'فترة محاسبية' : 'السنة المالية ${start.year}';
                    final range = start == null || end == null ? '' : '${DateFormat('yyyy/MM/dd').format(start)} – ${DateFormat('yyyy/MM/dd').format(end.subtract(const Duration(days: 1)))}';
                    return ListTile(
                      title: Text('$title • ${status == 'closed' ? 'مقفلة' : status == 'reopened' ? 'أعيد فتحها' : 'مقفلة سابقًا'}'),
                      subtitle: Text('$range\nصافي النتيجة: ${money(row['net_profit'] ?? 0)}'),
                      isThreeLine: true,
                      trailing: status == 'closed'
                          ? TextButton(
                              onPressed: () async {
                                final id = (row['id'] as num).toInt();
                                Navigator.pop(d);
                                await _reopenClosure(id);
                              },
                              child: const Text('إعادة فتح'),
                            )
                          : null,
                    );
                  },
                ),
        ),
        actions: [TextButton(onPressed: () => Navigator.pop(d), child: const Text('إغلاق'))],
      ),
    );
  }

  String _solarSettingValue(String key) => s[key] ??
      (key == SolarOperatingHours.sunriseKey
          ? SolarOperatingHours.defaultSunrise
          : SolarOperatingHours.defaultSunset);

  Future<void> _editSolarTime(String key, String label) async {
    final initial = SolarOperatingHours.parseTime(_solarSettingValue(key));
    final picked = await showTimePicker(
      context: context,
      initialTime: TimeOfDay(hour: initial.hour, minute: initial.minute),
      helpText: label,
      builder: (context, child) => Directionality(
        textDirection: TextDirection.rtl,
        child: child ?? const SizedBox.shrink(),
      ),
    );
    if (picked == null || !mounted) return;
    final value = SolarOperatingHours.formatTime(picked.hour, picked.minute);
    final candidateSunrise = key == SolarOperatingHours.sunriseKey
        ? value
        : _solarSettingValue(SolarOperatingHours.sunriseKey);
    final candidateSunset = key == SolarOperatingHours.sunsetKey
        ? value
        : _solarSettingValue(SolarOperatingHours.sunsetKey);
    final validation = SolarOperatingHours.validateWindow(candidateSunrise, candidateSunset);
    if (validation != null) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(validation)));
      return;
    }
    if (!await runGuarded(context, () => widget.r.setSetting(key, value))) return;
    await load();
  }

  Widget _solarHoursGroup() => SettingGroup(
    title: 'ساعات تشغيل الطاقة الشمسية',
    children: [
      ListTile(
        leading: const Icon(Icons.wb_sunny_outlined),
        title: const Text('بداية السماح (الشروق)'),
        subtitle: Text(_solarSettingValue(SolarOperatingHours.sunriseKey)),
        trailing: const Icon(Icons.edit),
        onTap: () => _editSolarTime(
          SolarOperatingHours.sunriseKey,
          'تحديد بداية السماح بالسقاية الشمسية',
        ),
      ),
      ListTile(
        leading: const Icon(Icons.nights_stay_outlined),
        title: const Text('نهاية السماح (الغروب)'),
        subtitle: Text(_solarSettingValue(SolarOperatingHours.sunsetKey)),
        trailing: const Icon(Icons.edit),
        onTap: () => _editSolarTime(
          SolarOperatingHours.sunsetKey,
          'تحديد نهاية السماح بالسقاية الشمسية',
        ),
      ),
      const Padding(
        padding: EdgeInsets.symmetric(horizontal: 16, vertical: 6),
        child: Text(
          'تمنع السقايات الشمسية قبل بداية السماح أو بعد نهايته. يجب أن تكون بداية التشغيل قبل نهاية التشغيل في اليوم نفسه. النوع الثالث يطبق هذا القيد عند اختيار شمسي فقط، ولا يؤثر على الديزل.',
          style: TextStyle(fontSize: 12, height: 1.5),
        ),
      ),
    ],
  );

  Widget _pumpSettingTile() => ListTile(
    title: const Text('المضخة المستخدمة في السقي'),
    subtitle: Text(s['pump_name'] ?? 'غير محددة'),
    trailing: const Icon(Icons.arrow_drop_down),
    onTap: () async {
      final pumps = await widget.r.db.query(
        'pumps',
        where: 'active=1',
        orderBy: 'id',
      );
      if (!mounted) return;
      final v = await showDialog<int>(
        context: context,
        builder: (d) => SimpleDialog(
          title: const Text('اختيار المضخة المستخدمة'),
          children: [
            for (final p in pumps)
              SimpleDialogOption(
                onPressed: () => Navigator.pop(d, p['id'] as int),
                child: Text(
                  '${p['name']} • ${systemName('${p['system_type']}')}',
                ),
              ),
          ],
        ),
      );
      if (v != null) {
        if (!mounted) return;
        if (!await runGuarded(context, () => widget.r.selectPump(v))) return;
        await load();
        widget.onSystemTypeChanged?.call(s['system_type'] ?? 'diesel');
      }
    },
  );

  Future<void> _pickImageSetting(String key, String label) async {
    try {
      final result = await FilePicker.platform.pickFiles(
        dialogTitle: 'اختيار $label',
        type: FileType.image,
        allowMultiple: false,
        withData: false,
      );
      if (result == null || result.files.isEmpty) return;
      final path = result.files.single.path;
      if (key == 'pdf_signature_path') {
        final file = result.files.single;
        final bytes = file.bytes ?? (path == null ? null : await File(path).readAsBytes());
        if (!file.name.toLowerCase().endsWith('.png') || bytes == null || bytes.length < 8 ||
            bytes[0] != 0x89 || bytes[1] != 0x50 || bytes[2] != 0x4e || bytes[3] != 0x47) {
          throw StateError('يجب اختيار صورة توقيع بصيغة PNG.');
        }
        if (bytes.length > 5 * 1024 * 1024) throw StateError('حجم صورة التوقيع يجب ألا يتجاوز 5 ميجابايت.');
        final appDir = await getApplicationDocumentsDirectory();
        final signatureDir = Directory('${appDir.path}/station_assets');
        await signatureDir.create(recursive: true);
        final saved = File('${signatureDir.path}/manager_signature.png');
        await saved.writeAsBytes(bytes, flush: true);
        // Keep the image itself in SQLite so verified database backups carry
        // the signature across restore/device changes. The path remains only
        // as a compatibility fallback for older installations.
        if (!await runGuarded(
          context,
          () async {
            await widget.r.setSetting('pdf_signature_data', base64Encode(bytes));
            await widget.r.setSetting(key, saved.path);
          },
        )) return;
        await load();
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('تم حفظ توقيع مدير المحطة وسيظهر في تقارير PDF.')));
        return;
      }
      if (path == null || path.trim().isEmpty) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('تعذر الوصول إلى مسار الصورة المختارة على هذا الجهاز')),
          );
        }
        return;
      }
      if (!mounted) return;
      if (!await runGuarded(context, () => widget.r.setSetting(key, path))) return;
      await load();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('تم حفظ $label')),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('تعذر اختيار الصورة: ${friendlyError(e)}')),
        );
      }
    }
  }

  Widget _imageSettingTile(String key, String label, IconData icon) {
    final path = (s[key] ?? '').trim();
    return ListTile(
      leading: Icon(icon),
      title: Text(label),
      subtitle: Text(
        path.isEmpty ? 'لم يتم اختيار صورة' : path,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
      trailing: FilledButton.tonalIcon(
        onPressed: () => _pickImageSetting(key, label),
        icon: const Icon(Icons.folder_open_rounded),
        label: const Text('اختيار صورة'),
      ),
    );
  }

  Widget setTile(String k, String label, [bool n = false]) => ListTile(
    title: Text(label),
    subtitle: Text(settingDisplay(k, s[k] ?? 'غير مضبوط')),
    trailing: const Icon(Icons.edit),
    onTap: () => edit(k, label, numeric: n),
  );
  Widget workDifferenceTile() {
    const key = 'work_price_difference_enabled';
    final enabled = (s[key] ?? 'false') == 'true';
    return SwitchListTile.adaptive(
      title: const Text('تفعيل فارق العمل'),
      subtitle: Text(enabled
          ? 'مفعّل — تحفظ فاتورة المستفيد بسعر الدقيقة الخاص، والشركاء والعاملون على السعر العام'
          : 'متوقف — تحفظ السقايات الجديدة بسعر الساعة العام'),
      value: enabled,
      onChanged: (value) async {
        if (!await runGuarded(context,
            () => widget.r.setWorkDifferenceEnabled(value))) {
          return;
        }
        await load();
      },
      secondary: Icon(enabled ? Icons.toggle_on_rounded : Icons.toggle_off_rounded),
      contentPadding: const EdgeInsets.symmetric(horizontal: 16),
    );
  }

  Widget boolTile(String k, String label, {bool defaultValue = false}) => SwitchListTile.adaptive(
    title: Text(label),
    subtitle: k == 'sound_notifications'
        ? Text((s[k] ?? 'true') == 'true'
            ? 'الأصوات القصيرة مفعّلة للأحداث المهمة فقط. يمكنك إيقافها نهائيًا من هنا.'
            : 'كل الأصوات داخل التطبيق متوقفة؛ لن تُفعّل تلقائيًا.')
        : null,
    value: (s[k] ?? (defaultValue ? 'true' : 'false')) == 'true',
    onChanged: (v) async {
      if (k == 'sound_notifications') {
        try {
          await widget.r.setSetting(k, v ? 'true' : 'false');
          await load(); // Apply the persisted mute state before any feedback.
          if (v) {
            await AudioFeedbackService.play(
              AudioFeedbackEvent.success,
              enabled: AppPrefs.current.sound,
            );
          }
        } catch (e) {
          await AudioFeedbackService.play(
            AudioFeedbackEvent.error,
            enabled: AppPrefs.current.sound,
          );
          if (mounted) ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('تعذر حفظ إعداد الصوت: ${friendlyError(e)}')),
          );
        }
        return;
      }
      if (!await runGuarded(
        context,
        () => widget.r.setSetting(k, v ? 'true' : 'false'),
      )) {
        return;
      }
      if (k == 'smart_queue_auto_workers' || k == 'smart_queue_auto_partners') {
        await SmartQueueService(widget.r).setAutoMode(
          k == 'smart_queue_auto_workers' ? 'worker' : 'partner',
          v,
        );
      }
      await load();
    },
    secondary: const Icon(Icons.toggle_on_outlined),
    contentPadding: const EdgeInsets.symmetric(horizontal: 16),
  );
  Widget dropdownTile(
    String k,
    String label,
    List<MapEntry<String, String>> options,
  ) => ListTile(
    title: Text(label),
    subtitle: Text(settingDisplay(k, s[k] ?? 'غير مضبوط')),
    trailing: const Icon(Icons.keyboard_arrow_down_rounded),
    onTap: () async {
      final current = s[k];
      final v = await showDialog<String>(
        context: context,
        builder: (d) => SimpleDialog(
          title: Text(label),
          children: [
            for (final o in options)
              SimpleDialogOption(
                onPressed: () => Navigator.pop(d, o.key),
                child: Row(
                  children: [
                    if (o.key == current)
                      const Icon(Icons.check_rounded, size: 18),
                    const SizedBox(width: 8),
                    Text(o.value),
                  ],
                ),
              ),
          ],
        ),
      );
      if (v != null) {
        if (!mounted) return;
        if (!await runGuarded(context, () => widget.r.setSetting(k, v))) return;
        await load();
      }
    },
  );

  Widget _settingsHero() => Container(
    margin: const EdgeInsets.only(bottom: 16),
    padding: const EdgeInsets.all(22),
    decoration: BoxDecoration(
      gradient: LinearGradient(colors: [_reportOliveDark, _reportOlive]),
      borderRadius: BorderRadius.circular(28),
      boxShadow: [BoxShadow(color: _reportOlive.withValues(alpha: .18), blurRadius: 18, offset: Offset(0, 8))],
    ),
    child: Row(children: [
      Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('مركز التحكم', style: TextStyle(color: Colors.white.withValues(alpha: .72), fontSize: 12)),
        const SizedBox(height: 6),
        Text(s['station_name'] ?? 'إعدادات المحطة', style: const TextStyle(color: Colors.white, fontSize: 24, fontWeight: FontWeight.w900)),
        const SizedBox(height: 7),
        Text('اضبط التشغيل والتسعير والتنبيهات والمحاسبة من مكان واحد', style: TextStyle(color: Colors.white.withValues(alpha: .84), fontSize: 11)),
        const SizedBox(height: 14),
        Wrap(spacing: 7, runSpacing: 7, children: [
          _settingBadge(Icons.water_drop_rounded, settingDisplay('system_type', s['system_type'] ?? 'diesel')),
          _settingBadge(Icons.access_time_rounded, s['time_source'] == 'server' ? 'وقت الخادم' : 'وقت الجهاز'),
          _settingBadge(Icons.currency_exchange_rounded, s['currency'] ?? 'YER'),
        ]),
      ])),
      Container(width: 66, height: 66, decoration: BoxDecoration(color: _reportSurface.withValues(alpha: .14), borderRadius: BorderRadius.circular(22)), child: Icon(Icons.tune_rounded, color: Colors.white, size: 34)),
    ]),
  );
  Widget _settingBadge(IconData icon, String text) => Container(padding: EdgeInsets.symmetric(horizontal: 10, vertical: 7), decoration: BoxDecoration(color: _reportSurface.withValues(alpha: .14), borderRadius: BorderRadius.circular(11)), child: Row(mainAxisSize: MainAxisSize.min, children: [Icon(icon, size: 14, color: Colors.white), SizedBox(width: 5), Text(text, style: TextStyle(color: Colors.white, fontSize: 10, fontWeight: FontWeight.w800))]));

  @override
  Widget build(BuildContext c) {
    return PageFrame(
      title: 'الإعدادات',
      subtitle: 'إعداد المحطة والمضخة والتسعير والطابور والتنبيهات',
      actions: [
        OutlinedButton.icon(
          onPressed: users,
          icon: const Icon(Icons.people_alt),
          label: const Text('المستخدمون'),
        ),
        if (widget.manager) FilledButton.icon(
          onPressed: close,
          icon: const Icon(Icons.lock_clock),
          label: const Text('إقفال آخر سنة مكتملة'),
        ),
        if (widget.manager) OutlinedButton.icon(
          onPressed: reconcileCashAndBank,
          icon: const Icon(Icons.account_balance_wallet_outlined),
          label: const Text('مطابقة النقد والبنك'),
        ),
        if (widget.manager) OutlinedButton.icon(
          onPressed: manageClosures,
          icon: const Icon(Icons.history),
          label: const Text('سجل الإقفالات'),
        ),
      ],
      child: ListView(
        children: [
          _settingsHero(),
          SettingGroup(
            title: 'اسم وصورة اختصار الشاشة الرئيسية',
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
                child: Text(
                  'غيّر اسم الاختصار واختر صورته من المعرض لهذه النسخة فقط. تبقى أيقونة التطبيق الأصلية كما هي، وقد يعرض Android طلب تأكيد لإضافة الاختصار.',
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                    fontSize: 12,
                    height: 1.5,
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                child: TextFormField(
                  key: ValueKey('home-shortcut-$_shortcutLabel'),
                  initialValue: _shortcutLabel,
                  maxLength: 40,
                  decoration: const InputDecoration(
                    labelText: 'الاسم الظاهر تحت الأيقونة',
                    hintText: 'مثال: منظومة المحطة الثانية',
                    border: OutlineInputBorder(),
                  ),
                  onChanged: (value) => _shortcutLabel = value,
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
                child: Row(
                  children: [
                    ClipRRect(
                      borderRadius: BorderRadius.circular(14),
                      child: _shortcutIconBytes == null
                          ? Container(
                              width: 64,
                              height: 64,
                              color: Theme.of(context).colorScheme.surfaceContainerHighest,
                              child: const Icon(Icons.apps_rounded, size: 34),
                            )
                          : Image.memory(
                              _shortcutIconBytes!,
                              width: 64,
                              height: 64,
                              fit: BoxFit.cover,
                            ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(
                        _shortcutIconBytes == null
                            ? 'الأيقونة الافتراضية'
                            : 'الصورة المختارة للاختصار',
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.onSurface,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    OutlinedButton.icon(
                      onPressed: _shortcutBusy ? null : _chooseShortcutIcon,
                      icon: const Icon(Icons.photo_library_outlined),
                      label: const Text('اختيار صورة'),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 14),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: FilledButton.icon(
                    onPressed: _shortcutBusy
                        ? null
                        : () => _saveShortcutLabel(_shortcutLabel),
                    icon: _shortcutBusy
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.add_to_home_screen_rounded),
                    label: const Text('تحديث اسم أيقونة الشاشة الرئيسية'),
                  ),
                ),
              ),
            ],
          ),
          _appearanceSettings(),
          SettingGroup(
            title: 'قوالب الرسائل',
            children: [
              ListTile(
                leading: Icon(Icons.message_outlined, color: _reportOliveDark),
                title: const Text('تعديل رسائل السقاية والقبض والدفع والدور الذكي'),
                subtitle: const Text('تعديل النص، إدراج المتغيرات، معاينة الرسالة واستعادة النص الافتراضي لكل قالب'),
                trailing: const Icon(Icons.chevron_right),
                onTap: editMessageTemplates,
              ),
            ],
          ),
          SettingGroup(
            title: 'الفقاعة العائمة',
            children: [
              SwitchListTile.adaptive(
                value: _bubbleEnabled,
                onChanged: _bubbleBusy ? null : _setBubbleEnabled,
                secondary: _bubbleBusy
                    ? const SizedBox(width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 2))
                    : Icon(Icons.bubble_chart_rounded, color: _reportOliveDark),
                title: const Text('إظهار فقاعة ساقية فوق التطبيقات'),
                subtitle: const Text('فقاعة واحدة: تظهر داخل ساقية كالمعتاد، وتنتقل للظهور فوق التطبيقات عند تفعيل هذا المفتاح. تختفي نسخة التراكب تلقائياً أثناء استخدام التطبيق لمنع التكرار. تتطلب صلاحية الظهور فوق التطبيقات وتعرض إشعاراً أثناء عملها.'),
                contentPadding: const EdgeInsets.symmetric(horizontal: 16),
              ),
            ],
          ),
          Container(
            margin: const EdgeInsets.only(bottom: 16),
            padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 13),
            decoration: BoxDecoration(color: _reportSurface, borderRadius: BorderRadius.circular(18), border: Border.all(color: _reportLine)),
            child: Row(children: [Icon(Icons.info_outline_rounded, color: _reportOliveDark), SizedBox(width: 9), Expanded(child: Text('اضغط على أي قسم لعرض إعداداته. يتم حفظ التغييرات مباشرة وتطبيق إعدادات التنبيهات والحركة فوراً.', style: TextStyle(color: _reportInk.withValues(alpha: .68), fontSize: 11, fontWeight: FontWeight.w700)))]),
          ),
          SettingGroup(
            title: 'بيانات المحطة',
            children: [
              setTile('station_name', 'اسم المحطة'),
              if (widget.manager) setTile('manager_name', 'اسم المدير'),
              setTile('organization_name', 'اسم المؤسسة / الإدارة'),
              _pumpSettingTile(),
              setTile('address', 'العنوان'),
              setTile('phone', 'الهاتف'),
              setTile('currency', 'العملة'),
              setTile('timezone', 'المنطقة الزمنية'),
              _imageSettingTile('station_logo_path', 'شعار المحطة', Icons.image_outlined),
              _imageSettingTile('pdf_signature_path', 'توقيع مدير المحطة في تقارير PDF', Icons.draw_outlined),
            ],
          ),
          SettingGroup(
            title: 'المنظومة والتسعير',
            children: [
              ListTile(
                leading: Icon(Icons.lock_outline_rounded, color: _reportOliveDark),
                title: const Text('نوع المنظومة'),
                subtitle: Text('${settingDisplay('system_type', s['system_type'] ?? 'diesel')} • ثابت منذ الإعداد الأولي'),
                trailing: Icon(Icons.verified_rounded, color: _reportGreen),
              ),
              if ((s['system_type'] ?? 'diesel') == 'diesel') ...[
                ListTile(leading: const Icon(Icons.oil_barrel_outlined), title: const Text('موعد تغيير الزيت وتكلفته'), subtitle: const Text('ساعات السقاية، التنبيه، وسجل المصروفات'), onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => DieselOilPage(widget.r, userId: widget.userId, role: widget.manager ? 'manager' : 'operations')))),
                setTile(
                  'diesel_hourly_water_rate',
                  'سعر مياه الديزل بالساعة',
                  true,
                ),
                setTile(
                  'diesel_liters_per_hour',
                  'لترات الديزل في الساعة',
                  true,
                ),
                setTile('diesel_price_per_liter', 'سعر لتر الديزل', true),
              ],
              if ((s['system_type'] ?? 'diesel') == 'solar')
                setTile('solar_hourly_rate', 'سعر السقي الشمسي بالساعة', true),
              if ((s['system_type'] ?? 'diesel') == 'equivalent_hybrid') ...[
                setTile('hybrid_diesel_hourly_rate', 'سعر ساعة تشغيل الديزل في النوع الثالث', true),
                boolTile('third_type_cross_source_overlap_enabled', 'السماح بتداخل سقاية الديزل والشمس بمصدرين مختلفين'),
                setTile('solar_hourly_rate', 'سعر ساعة تشغيل الطاقة الشمسية', true),
              ],
              if (widget.manager) ...[
                const Divider(height: 8),
                setTile('work_minute_rate', 'سعر الدقيقة الخاص للمستفيدين', true),
                workDifferenceTile(),
                boolTile('work_price_report_display_special_rate', 'عرض سعر الدقيقة الخاص في تقرير الفواتير وPDF'),
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                  child: Text('زر فارق العمل يحدّد سعر السقايات الجديدة فقط: عند التفعيل تُحفظ فاتورة المستفيد بسعر الدقيقة الخاص، بينما يبقى أساس أرباح الشركاء والعمال بسعر الساعة العام. عند الإيقاف تُحفظ الفاتورة بالسعر العام. خيار العرض الثاني مستقل للتقارير، وكشف المستفيد يعرض سعر الدقيقة الخاص دائمًا. السقايات السابقة لا يعاد تسعيرها أو تعديل قيودها.', style: TextStyle(fontSize: 12, height: 1.5)),
                ),
              ],
              boolTile('irrigation_minute_discount_enabled', 'إظهار زر خصم دقائق السقاية', defaultValue: false),
              boolTile('quick_irrigation_paid_enabled', 'إظهار حقل المدفوع في السقاية السريعة', defaultValue: false),
              boolTile('irrigation_custom_amount_fields_enabled', 'إظهار حقل مبلغ الرعوي في فورم السقاية', defaultValue: false),
              boolTile('irrigation_jerba_picker_enabled', 'إظهار قائمة الجِرَب في السقاية السريعة', defaultValue: false),
              boolTile('partial_hour', 'محاسبة الجزء من الساعة'),
              dropdownTile('rounding', 'سياسة التقريب', const [
                MapEntry('nearest', 'التقريب إلى أقرب عدد صحيح'),
                MapEntry('up', 'التقريب لأعلى'),
                MapEntry('down', 'التقريب لأسفل'),
              ]),
            ],
          ),
          if ((s['system_type'] ?? 'diesel') == 'solar' ||
              (s['system_type'] ?? 'diesel') == 'equivalent_hybrid')
            _solarHoursGroup(),
          SettingGroup(
            title: 'الطابور والجلسات',
            children: [
              dropdownTile('queue_type', 'نمط التشغيل', const [
                MapEntry('circular', 'طابور دائري'),
                MapEntry('booking', 'نظام حجز'),
              ]),
              dropdownTile('time_source', 'مصدر الوقت', const [
                MapEntry('device', 'وقت الجهاز'),
                MapEntry('server', 'وقت الخادم'),
              ]),
              if ((s['time_source'] ?? 'device') == 'server')
                setTile('server_url', 'عنوان الخادم (لمزامنة الوقت)'),
              SyncConnectionPanel(initialServerUrl: s['server_url'] ?? ''),
              dropdownTile('week_start', 'بداية الأسبوع', const [
                MapEntry('saturday', 'السبت'),
                MapEntry('sunday', 'الأحد'),
                MapEntry('monday', 'الاثنين'),
                MapEntry('tuesday', 'الثلاثاء'),
                MapEntry('wednesday', 'الأربعاء'),
                MapEntry('thursday', 'الخميس'),
                MapEntry('friday', 'الجمعة'),
              ]),
              setTile('financial_year_start', 'بداية السنة المالية (شهر-يوم)'),
              setTile('min_wait_days', 'الحد الأدنى لأيام الانتظار', true),
              boolTile('manager_override_required', 'اشتراط تجاوز المدير'),
              boolTile('smart_queue_auto_workers', 'إضافة العمال تلقائيًا إلى الدور'),
              boolTile('smart_queue_auto_partners', 'إضافة الشركاء تلقائيًا إلى الدور'),
              boolTile('smart_queue_nine_hour_limit', 'تقييد قائمة المشاركة بتسع ساعات', defaultValue: true),
              dropdownTile('absence_policy', 'سياسة الغياب', const [
                MapEntry('keep_order', 'إبقاء الدور'),
                MapEntry('postpone', 'نقل لآخر الدور'),
                MapEntry('cancel', 'إزالة من الدور'),
              ]),
              boolTile('allow_midnight_crossing', 'السماح بعبور منتصف الليل', defaultValue: true),
            ],
          ),
          SettingGroup(
            title: 'قنوات الإشعارات وقوالبها',
            children: [
              boolTile('sound_notifications', 'التنبيهات الصوتية'),
              boolTile('irrigation_time_voice', 'إعلان وقت السقاية (من إلى)', defaultValue: true),
              const Divider(height: 8),
              boolTile('welcome_voice', 'إعلان الترحيب عند أول تشغيل', defaultValue: true),
              boolTile('diesel_alert_voice', 'تنبيه الديزل', defaultValue: true),
              boolTile('irrigation_duration_voice', 'إعلان مدة السقاية', defaultValue: true),
              boolTile('conflict_owner_voice', 'تنبيه تعارض اسم السقاية', defaultValue: true),
              boolTile('end_before_start_voice', 'تنبيه وقت النهاية قبل البداية', defaultValue: true),
              boolTile('money_voice', 'إعلان القبض والصرف والمصروفات', defaultValue: true),
              boolTile('worker_salary_voice', 'تنبيه استحقاق راتب العامل', defaultValue: true),
              boolTile('partner_share_voice', 'تنبيه استحقاق حصة الشريك', defaultValue: true),
              boolTile('oil_change_voice', 'تنبيه تغيير الزيت', defaultValue: true),
              boolTile('popup_notifications', 'النوافذ المنبثقة'),
              FilledButton.tonalIcon(
                onPressed: () async {
                  final ok = await DeviceNotificationSettings.open();
                  if (!ok && mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                        content: Text(
                          'إعدادات إشعارات الجهاز متاحة على أندرويد من زر الإشعارات في إعدادات التطبيق.',
                        ),
                      ),
                    );
                  }
                },
                icon: const Icon(Icons.notifications_active_outlined),
                label: const Text('إدارة إشعارات التطبيق من إعدادات الجهاز'),
              ),
              setTile('notification_appointment_title', 'عنوان إشعار الموعد'),
              setTile('notification_appointment_body', 'نص إشعار الموعد'),
              setTile('notification_payment_title', 'عنوان إشعار الدفع'),
              setTile('notification_payment_body', 'نص إشعار الدفع'),
              setTile('notification_balance_title', 'عنوان إشعار الرصيد'),
              setTile('notification_balance_body', 'نص إشعار الرصيد'),
            ],
          ),
          SettingGroup(
            title: 'التنبيهات والتقارير',
            children: [
              if ((s['system_type'] ?? 'diesel') == 'diesel') ...[
                setTile('diesel_warning_percent', 'نسبة تنبيه الديزل', true),
                setTile(
                  'diesel_snooze_minutes',
                  'مدة تأجيل تنبيه الديزل بالدقائق',
                  true,
                ),
              ],
              setTile('pdf_rows', 'عدد الصفوف الافتراضي في التقرير', true),
              boolTile('reduced_motion', 'تقليل الحركة'),
            ],
          ),
        ],
      ),
    );
  }
}

class SettingGroup extends StatelessWidget {
  final String title;
  final List<Widget> children;
  const SettingGroup({required this.title, required this.children, super.key});
  IconData get _icon => switch (title) {
    'بيانات المحطة' => Icons.storefront_rounded,
    'المنظومة والتسعير' => Icons.price_change_rounded,
    'الطابور والجلسات' => Icons.alt_route_rounded,
    'قنوات الإشعارات وقوالبها' => Icons.notifications_active_rounded,
    _ => Icons.analytics_rounded,
  };
  @override
  Widget build(BuildContext c) => Container(
    margin: const EdgeInsets.only(bottom: 14),
    decoration: BoxDecoration(color: _reportSurface, borderRadius: BorderRadius.circular(22), border: Border.all(color: _reportLine), boxShadow: [BoxShadow(color: _reportOlive.withValues(alpha: .05), blurRadius: 14, offset: Offset(0, 5))]),
    child: Theme(data: Theme.of(c).copyWith(dividerColor: Colors.transparent), child: ExpansionTile(
      initiallyExpanded: true,
      tilePadding: const EdgeInsets.symmetric(horizontal: 17, vertical: 4),
      childrenPadding: const EdgeInsets.only(bottom: 8),
      leading: Container(width: 42, height: 42, decoration: BoxDecoration(color: _reportCream, borderRadius: BorderRadius.circular(13)), child: Icon(_icon, color: _reportOliveDark)),
      title: Text(title, style: TextStyle(fontWeight: FontWeight.w900, color: _reportInk, fontSize: 16)),
      subtitle: Text('${children.length} إعداد', style: TextStyle(color: _reportInk.withValues(alpha: .52), fontSize: 10)),
      children: children,
    )),
  );
}

class PerformancePage extends StatefulWidget {
  final StationRepository r;
  const PerformancePage(this.r, {super.key});
  @override
  State<PerformancePage> createState() => _PerformanceState();
}

class _PerformanceState extends State<PerformancePage> {
  List<Map<String, Object?>> reports = [], metrics = [];
  Future<void> load() async {
    final a = await widget.r.db.query(
      'report_runs',
      orderBy: 'generated_at DESC',
      limit: 30,
    );
    final b = await widget.r.db.query(
      'performance_metrics',
      orderBy: 'opened_at DESC',
      limit: 30,
    );
    if (mounted) {
      setState(() {
        reports = a;
        metrics = b;
      });
    }
  }

  @override
  void initState() {
    super.initState();
    load();
  }

  @override
  Widget build(c) => PageFrame(
    title: 'قياس الأداء',
    subtitle: 'زمن فتح الشاشة والاستعلام وإنشاء التقارير',
    actions: [
      OutlinedButton.icon(
        onPressed: load,
        icon: const Icon(Icons.refresh),
        label: const Text('تحديث'),
      ),
    ],
    child: ListView(
      children: [
        SectionCard(
          title: 'آخر التقارير',
          icon: Icons.picture_as_pdf,
          child: reports.isEmpty
              ? const EmptyView('لا توجد قياسات تقارير بعد')
              : Column(
                  children: [
                    for (final x in reports)
                      ListTile(
                        title: Text(
                          ReportService.titles['${x['report_key'] ?? ''}'] ??
                              'تقرير',
                        ),
                        subtitle: Text(
                          '${x['generated_at'] ?? '-'} • ${x['row_count'] ?? 0} صف',
                        ),
                        trailing: Text('${x['duration_ms'] ?? 0} مللي ثانية'),
                      ),
                  ],
                ),
        ),
        SectionCard(
          title: 'قياسات الشاشة والاستعلام',
          icon: Icons.speed,
          child: metrics.isEmpty
              ? const EmptyView('لا توجد قياسات شاشة بعد')
              : Column(
                  children: [
                    for (final x in metrics)
                      ListTile(
                        title: Text('فتح الشاشة: ${x['screen'] ?? '-'}'),
                        subtitle: Text(
                          '${x['opened_at'] ?? '-'} • استعلام ${x['query_ms'] ?? 0} مللي ثانية',
                        ),
                        trailing: Text('${x['open_ms'] ?? 0} مللي ثانية'),
                      ),
                  ],
                ),
        ),
      ],
    ),
  );
}

class BackupPage extends StatefulWidget {
  final StationRepository r;
  const BackupPage(this.r, {super.key});
  @override
  State<BackupPage> createState() => _BackupState();
}
class _BackupState extends State<BackupPage> with WidgetsBindingObserver {
  List<Map<String, Object?>> history = [];
  Map<String, String> settings = {};
  bool busy = false;
  String? driveProgressMessage;
  String? driveAccount;
  bool automaticBackupEnabled = false;
  bool automaticPersonalBackupEnabled = false;
  String? automaticBackupLastSuccess;
  String? automaticCentralBackupLastSuccess;
  String? automaticBackupError;
  String? centralRequestStatus;
  String? centralRequestError;
  Timer? _centralStatusTimer;
  int schemaVersion = 0;
  BackupService get service => BackupService(widget.r.accounting);
  final PersonalDriveAuthorization driveAuthorization = PersonalDriveAuthorization();
  final PersonalDriveApi driveApi = PersonalDriveApi();
  final BackupEncryptionService encryption = BackupEncryptionService();
  final CentralAppsScriptBackupApi centralBackupApi = CentralAppsScriptBackupApi();

  Future<void> load() async {
    try {
      final h = await service.history();
      final cfg = await widget.r.settings();
      final database = await widget.r.accounting.database.db;
      final versionRows = await database.rawQuery('PRAGMA user_version');
      final actualSchemaVersion = (versionRows.first['user_version'] as num?)?.toInt() ?? 0;
      if (mounted) setState(() {
        history = h;
        settings = cfg;
        schemaVersion = actualSchemaVersion;
      });
    } catch (e) { if (mounted) msg(friendlyError(e)); }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    load();
    _loadAutomaticBackupState();
    _centralStatusTimer = Timer.periodic(
      const Duration(seconds: 4),
      (_) {
        _loadAutomaticBackupState();
        _refreshSchemaVersion();
      },
    );
  }

  // The backup page can remain mounted inside the app's tab stack. Refresh
  // SQLite user_version while visible/app-active so migrations performed by
  // another screen are reflected without requiring the user to reopen it.
  Future<void> _refreshSchemaVersion() async {
    try {
      final database = await widget.r.accounting.database.db;
      final versionRows = await database.rawQuery('PRAGMA user_version');
      final actualSchemaVersion = (versionRows.first['user_version'] as num?)?.toInt() ?? 0;
      if (mounted && actualSchemaVersion != schemaVersion) {
        setState(() => schemaVersion = actualSchemaVersion);
      }
    } catch (_) {
      // A transient database close during restore/reopen must not break the
      // backup status polling; the next refresh will read the new version.
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      load();
      _refreshSchemaVersion();
    }
  }

  Future<void> _loadAutomaticBackupState() async {
    final enabled = await AutomaticDriveBackupScheduler.isCentralEnabled();
    final personalEnabled = await AutomaticDriveBackupScheduler.isPersonalEnabled();
    final lastSuccess = await AutomaticDriveBackupScheduler.lastSuccess();
    final centralLastSuccess = await AutomaticDriveBackupScheduler.lastCentralSuccess();
    final lastError = await AutomaticDriveBackupScheduler.lastError();
    final requestStatus = await AutomaticDriveBackupScheduler.centralRequestStatus();
    final requestError = await AutomaticDriveBackupScheduler.centralRequestError();
    if (mounted) setState(() {
      automaticBackupEnabled = enabled;
      automaticPersonalBackupEnabled = personalEnabled;
      automaticBackupLastSuccess = lastSuccess;
      automaticCentralBackupLastSuccess = centralLastSuccess;
      automaticBackupError = lastError;
      centralRequestStatus = requestStatus;
      centralRequestError = requestError;
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _centralStatusTimer?.cancel();
    driveApi.close();
    centralBackupApi.close();
    super.dispose();
  }

  Future<void> backup({bool saveToLocation = false}) async {
    setState(() => busy = true);
    try {
      if (saveToLocation) {
        final path = await service.saveBackupToLocation();
        msg(path != null
            ? 'تم حفظ النسخة والتحقق من الملف النهائي بنجاح'
            : 'تم إلغاء حفظ النسخة؛ لم يُسجَّل حفظ جديد');
      } else {
        await service.createAndShare();
        msg('تم إنشاء النسخة والتحقق منها ومشاركتها');
      }
      await load();
    } catch (e) { msg(friendlyError(e)); }
    finally { if (mounted) setState(() => busy = false); }
  }

  Future<String?> _requestBackupPassword({required bool confirm}) async {
    final passwordController = TextEditingController();
    final confirmController = TextEditingController();
    String? error;
    try {
      return await showDialog<String>(
        context: context,
        barrierDismissible: false,
        builder: (dialogContext) => StatefulBuilder(
          builder: (dialogContext, setDialogState) => AlertDialog(
            title: Text(confirm ? 'تعيين كلمة مرور النسخة المشفرة' : 'كلمة مرور فك تشفير النسخة'),
            content: Column(mainAxisSize: MainAxisSize.min, children: [
              const Text('تُستخدم لتشفير قاعدة SQLite بصيغة AES-256-GCM. عند تفعيل النسخ التلقائي تُحفظ محليًا في التخزين الآمن للجهاز ولا تُرفع إلى Drive. احتفظ بها خارج الجهاز لاستعادة النسخة على جهاز جديد.', style: TextStyle(fontSize: 12, height: 1.45)),
              const SizedBox(height: 12),
              TextField(controller: passwordController, obscureText: true, autofocus: true, decoration: const InputDecoration(labelText: 'كلمة المرور (12 حرفًا على الأقل)')),
              if (confirm) ...[
                const SizedBox(height: 8),
                TextField(controller: confirmController, obscureText: true, decoration: const InputDecoration(labelText: 'تأكيد كلمة المرور')),
              ],
              if (error != null) ...[
                const SizedBox(height: 8),
                Text(error!, style: const TextStyle(color: Colors.red, fontSize: 12)),
              ],
            ]),
            actions: [
              TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('إلغاء')),
              FilledButton(
                onPressed: () {
                  final password = passwordController.text;
                  if (password.length < BackupEncryptionService.minimumPasswordLength) {
                    setDialogState(() => error = 'كلمة المرور قصيرة؛ الحد الأدنى 12 حرفًا.');
                    return;
                  }
                  if (confirm && password != confirmController.text) {
                    setDialogState(() => error = 'كلمتا المرور غير متطابقتين.');
                    return;
                  }
                  Navigator.pop(dialogContext, password);
                },
                child: Text(confirm ? 'تشفير ورفع' : 'فك التشفير'),
              ),
            ],
          ),
        ),
      );
    } finally {
      passwordController.dispose();
      confirmController.dispose();
    }
  }

  Future<void> backupToPersonalDrive() async {
    setState(() { busy = true; driveProgressMessage = 'تهيئة النسخة الاحتياطية…'; });
    File? snapshot;
    try {
      if (mounted) setState(() => driveProgressMessage = 'الاتصال بحساب Google…');
      final authorization = await driveAuthorization.authorize();
      final db = await widget.r.accounting.database.db;
      final dirtyRows = await widget.r.accounting.database.query(
        'settings', columns: ['value'], where: 'key=?',
        whereArgs: ['backup_dirty_since_utc'], limit: 1,
      );
      final capturedDirty = dirtyRows.isEmpty ? null : '${dirtyRows.first['value'] ?? ''}';
      final stationUuid = await StationBackupIdentity.ensure(db);
      final config = await widget.r.settings();
      if (mounted) setState(() => driveProgressMessage = 'إنشاء نسخة من قاعدة البيانات…');
      snapshot = await service.createDatabaseBackup();
      if (mounted) setState(() => driveProgressMessage = 'رفع نسخة SQLite العادية إلى Google Drive… لا تغلق التطبيق');
      final uploaded = await driveApi.uploadBackup(
        token: authorization.token,
        file: snapshot,
        systemType: config['system_type'] ?? 'diesel',
        stationName: config['station_name'] ?? 'المحطة',
        stationUuid: stationUuid,
      );
      if (capturedDirty != null) {
        await widget.r.accounting.database.clearBackupDirtyIfUnchanged(capturedDirty);
      }
      var removedOldBackups = 0;
      String? retentionWarning;
      try {
        removedOldBackups = await driveApi.retainNewestBackups(authorization.token, keep: 10, stationUuid: stationUuid);
      } catch (retentionError) {
        retentionWarning = retentionError.toString();
      }
      await widget.r.accounting.database.insert('backup_records', {
        'path': 'Google Drive personal: ${uploaded['id']}',
        'created_at': DateTime.now().toUtc().toIso8601String(),
        'status': 'drive_uploaded',
        'notes': 'تم رفع النسخة ${uploaded['name'] ?? 'العربية'} إلى Drive الشخصي؛ المحطة: ${config['station_name'] ?? '-'}؛ النوع: ${config['system_type'] ?? 'diesel'}',
      });
      if (mounted) setState(() => driveAccount = authorization.email);
      msg(retentionWarning == null
          ? 'اكتمل رفع النسخة «${uploaded['name'] ?? 'نسخة السقيا'}» إلى Drive. تم الاحتفاظ بأحدث 10 نسخ وحذف $removedOldBackups نسخة أقدم.'
          : 'تم رفع النسخة بنجاح، لكن تعذر تنظيف النسخ الأقدم من العشر: $retentionWarning');
      await load();
    } catch (e) {
      msg('تعذر رفع النسخة إلى Drive: ${friendlyError(e)}');
    } finally {
      if (snapshot != null && await snapshot.exists()) {
        try { await snapshot.delete(); } catch (_) {}
      }
      if (mounted) setState(() { busy = false; driveProgressMessage = null; });
    }
  }

  Future<void> enableAutomaticDriveBackup() async {
    setState(() => busy = true);
    try {
      final authorization = await driveAuthorization.authorize();
      await driveApi.ensureBackupFolder(authorization.token);
      await AutomaticDriveBackupScheduler.enablePersonal();
      if (mounted) setState(() { automaticPersonalBackupEnabled = true; driveAccount = authorization.email; });
      msg('تم تفعيل الرفع التلقائي كل 3 ساعات إلى Google Drive الشخصي.');
    } catch (e) {
      msg('تعذر تفعيل النسخ التلقائي: ' + e.toString());
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> disableAutomaticDriveBackup() async {
    await AutomaticDriveBackupScheduler.disablePersonal();
    if (mounted) setState(() => automaticPersonalBackupEnabled = false);
    msg('تم إيقاف الرفع التلقائي إلى Drive الشخصي دون حذف النسخ الموجودة.');
  }

  Future<void> enableAutomaticCentralBackup() async {
    setState(() => busy = true);
    try {
      await AutomaticDriveBackupScheduler.enableCentral();
      if (mounted) setState(() => automaticBackupEnabled = true);
      await _loadAutomaticBackupState();
      msg('تم تفعيل النسخ المركزي التلقائي كل 3 ساعات دون الحاجة إلى ربط حساب Google الشخصي.');
    } catch (e) {
      msg('تعذر تفعيل النسخ المركزي التلقائي: ${friendlyError(e)}');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> disableAutomaticCentralBackup() async {
    await AutomaticDriveBackupScheduler.disableCentral();
    if (mounted) setState(() => automaticBackupEnabled = false);
    msg('تم إيقاف النسخ المركزي التلقائي دون حذف النسخ الموجودة.');
  }

  /// Restore a selected system type from the signed-in Firebase account folder.
  /// UID selects the account folder; station UUID is descriptive metadata only.
  Future<void> restoreCentralBackupToThisDevice() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        title: const Text('استعادة نسخة الحساب المركزي'),
        content: const Text(
          'سينزّل التطبيق نسخة SQLite العادية من مجلد حساب Firebase الحالي ونوع المنظومة المحدد، ثم يفحص سلامة قاعدة البيانات قبل الاستبدال. النسخ القديمة المشفّرة ستظل قابلة للاستعادة بكلمة مرورها. ستُنشأ نقطة رجوع تلقائية للبيانات الحالية.',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(d, false), child: const Text('إلغاء')),
          FilledButton(onPressed: () => Navigator.pop(d, true), child: const Text('متابعة')),
        ],
      ),
    ) ?? false;
    if (!confirmed) return;

    setState(() { busy = true; driveProgressMessage = 'تحديد حساب النسخ المركزي…'; });
    File? downloadedFile;
    File? decryptedFile;
    try {
      final uid = FirebaseAuth.instance.currentUser?.uid;
      if (uid == null || uid.trim().isEmpty) {
        throw StateError('يجب تسجيل الدخول إلى حساب Firebase قبل استعادة النسخة المركزية');
      }
      final config = await widget.r.settings();
      final systemType = config['system_type'] ?? 'diesel';
      if (!{'diesel', 'solar', 'equivalent_hybrid'}.contains(systemType)) {
        throw StateError('نوع المنظومة الحالي غير صالح للاستعادة المركزية');
      }
      if (mounted) setState(() => driveProgressMessage = 'تنزيل النسخة المركزية…');
      downloadedFile = await centralBackupApi.downloadBackup(uid: uid, systemType: systemType);
      File restoreFile = downloadedFile;
      if (await BackupEncryptionService.isEncryptedBackup(downloadedFile)) {
        final password = await _requestBackupPassword(confirm: false);
        if (password == null) return;
        final tempDir = await getTemporaryDirectory();
        decryptedFile = File('${tempDir.path}/saqia-central-restore-${DateTime.now().microsecondsSinceEpoch}.db');
        if (mounted) setState(() => driveProgressMessage = 'فك تشفير النسخة القديمة وفحصها…');
        await encryption.decryptDatabase(source: downloadedFile, destination: decryptedFile, password: password, expectedSystemType: systemType);
        restoreFile = decryptedFile;
      } else if (mounted) {
        setState(() => driveProgressMessage = 'فحص سلامة نسخة SQLite…');
      }
      if (mounted) setState(() => driveProgressMessage = 'إنشاء نقطة الرجوع واستعادة قاعدة البيانات…');
      final result = await service.restoreDatabaseFromFile(
        restoreFile.path,
        trustedSystemType: systemType,
      );
      if (result['restored'] != true) {
        throw StateError('${result['error'] ?? 'تعذرت استعادة النسخة المركزية'}');
      }
      await load();
      msg('تمت استعادة النسخة المركزية للحساب بنجاح. أغلق التطبيق وافتحه مجدداً لتحديث جميع الشاشات.');
    } catch (e) {
      msg('تعذرت استعادة النسخة المركزية: ${friendlyError(e)}');
    } finally {
      for (final file in [downloadedFile, decryptedFile]) {
        if (file != null && await file.exists()) {
          try { await file.delete(); } catch (_) {}
        }
      }
      if (mounted) setState(() { busy = false; driveProgressMessage = null; });
    }
  }

  Future<void> requestCentralBackupNow() async {
    setState(() {
      busy = true;
      centralRequestStatus = 'queued';
      centralRequestError = null;
    });
    try {
      await AutomaticDriveBackupScheduler.requestCentralBackupNow();
      await _loadAutomaticBackupState();
      msg('تم إرسال طلب الرفع المركزي. ستتحدث الحالة تلقائيًا حتى اكتمال الرفع أو ظهور سبب التعذر.');
    } catch (e) {
      if (mounted) {
        setState(() {
          centralRequestStatus = 'failed';
          centralRequestError = friendlyError(e);
        });
      }
      msg('تعذر جدولة الرفع المركزي: ${friendlyError(e)}');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }


  Future<Map<String, dynamic>?> _choosePersonalDriveBackup(
    List<Map<String, dynamic>> backups,
  ) {
    return showDialog<Map<String, dynamic>>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('اختيار نسخة من Google Drive'),
        content: SizedBox(
          width: double.maxFinite,
          height: 420,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'وجد التطبيق نسخًا في حساب Drive الشخصي. اختر النسخة المطلوبة. '
                'سيتم فك تشفيرها وفحص سلامة قاعدة البيانات ونوع المنظومة قبل استبدال البيانات، دون اشتراط تطابق معرّف المحطة.',
                style: TextStyle(fontSize: 12, height: 1.45),
              ),
              const SizedBox(height: 10),
              Expanded(
                child: ListView.separated(
                  itemCount: backups.length,
                  separatorBuilder: (_, __) => const Divider(height: 1),
                  itemBuilder: (_, index) {
                    final item = backups[index];
                    final name = '${item['name'] ?? 'نسخة Drive'}';
                    final description = '${item['description'] ?? ''}';
                    final stationMatch = RegExp(r'station_name=(.*?);\s*system_type=').firstMatch(description);
                    final stationName = stationMatch?.group(1)?.trim();
                    final typeMatch = RegExp(r'system_type=([^;\s]+)').firstMatch(description);
                    final systemType = typeMatch?.group(1) ?? 'غير محدد';
                    final modified = DateTime.tryParse('${item['modifiedTime'] ?? ''}');
                    final dateText = modified == null
                        ? '${item['modifiedTime'] ?? 'تاريخ غير متوفر'}'
                        : DateFormat('yyyy/MM/dd  HH:mm').format(modified.toLocal());
                    return ListTile(
                      dense: true,
                      leading: const Icon(Icons.backup_outlined),
                      title: Text(
                        stationName?.isNotEmpty == true ? stationName! : name,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Text(
                        '$dateText\nالنوع: $systemType',
                        style: const TextStyle(fontSize: 11),
                      ),
                      isThreeLine: true,
                      onTap: () => Navigator.pop(dialogContext, item),
                    );
                  },
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('إلغاء'),
          ),
        ],
      ),
    );
  }

  Future<void> restoreLatestFromPersonalDrive() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        title: const Text('استعادة نسخة من Drive'),
        content: const Text(
          'سيبحث التطبيق في نسخ Drive الشخصية لهذا الحساب. بعد اختيار النسخة، سيتحقق من سلامة قاعدة البيانات ونوع المنظومة دون اشتراط تطابق معرّف المحطة. النسخ القديمة المشفّرة ستطلب كلمة مرورها فقط. لن تُستبدل البيانات إلا بعد التحقق، وستُنشأ نقطة رجوع تلقائية. هل تريد المتابعة؟',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(d, false), child: const Text('إلغاء')),
          FilledButton(
            onPressed: () => Navigator.pop(d, true),
            style: FilledButton.styleFrom(backgroundColor: _reportOrange),
            child: const Text('البحث عن النسخ'),
          ),
        ],
      ),
    ) ?? false;
    if (!confirmed) return;

    setState(() => busy = true);
    File? downloaded;
    File? restoreCandidate;
    try {
      final authorization = await driveAuthorization.authorize();
      final backups = await driveApi.listBackups(authorization.token);
      if (backups.isEmpty) {
        msg('لم يعثر التطبيق على ملفات نسخ شخصية في مجلد SaqiaPersonalBackups لهذا الحساب.');
        return;
      }

      final selected = await _choosePersonalDriveBackup(backups);
      if (selected == null) return;
      final description = '${selected['description'] ?? ''}';
      final typeMatch = RegExp(r'system_type=([^;\s]+)').firstMatch(description);
      final expectedSystemType = typeMatch?.group(1);
      final fileId = selected['id'] as String?;
      if (fileId == null || fileId.isEmpty) {
        throw StateError('ملف النسخة المختارة لا يحتوي معرّف Drive صالحًا');
      }

      downloaded = await driveApi.downloadBackup(token: authorization.token, fileId: fileId);
      restoreCandidate = downloaded;
      if (await BackupEncryptionService.isEncryptedBackup(downloaded)) {
        final password = await _requestBackupPassword(confirm: false);
        if (password == null) return;
        restoreCandidate = File('${downloaded.path}.decrypted.db');
        await encryption.decryptDatabase(source: downloaded, destination: restoreCandidate, password: password, expectedSystemType: expectedSystemType);
      }

      final validation = await service.validateDatabaseFile(
        restoreCandidate.path,
        allowMissingStationIdentity: true,
        validateStationIdentity: false,
      );
      if (validation['valid'] != true) {
        throw StateError('${validation['error'] ?? 'النسخة المنزّلة غير صالحة'}');
      }
      final result = await service.restoreDatabaseFromFile(
        restoreCandidate.path,
        rollbackDirectory: await getTemporaryDirectory(),
      );
      if (result['restored'] != true) {
        throw StateError('${result['error'] ?? 'فشلت الاستعادة'}');
      }
      if (mounted) setState(() => driveAccount = authorization.email);
      msg('تم استعادة النسخة المختارة بنجاح والتحقق من سلامة قاعدة البيانات ونوع المنظومة.');
      await load();
    } catch (e) {
      msg('تعذر استعادة نسخة Drive: ${friendlyError(e)}');
    } finally {
      if (restoreCandidate != null && restoreCandidate.path != downloaded?.path && await restoreCandidate.exists()) {
        try { await restoreCandidate.delete(); } catch (_) {}
      }
      if (downloaded != null && await downloaded.exists()) {
        try { await downloaded.delete(); } catch (_) {}
      }
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> disconnectPersonalDrive() async {
    setState(() => busy = true);
    try {
      await driveAuthorization.disconnect();
      if (mounted) setState(() => driveAccount = null);
      msg('تم فصل صلاحية Google Drive من التطبيق');
    } catch (e) {
      msg('تعذر فصل حساب Drive: ${friendlyError(e)}');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  void restore() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        title: const Text('تأكيد استعادة البيانات'),
        content: const Text('سيتم إنشاء نقطة رجوع تلقائية ثم استبدال قاعدة البيانات الحالية. يجب أن تكون النسخة من نفس نوع المنظومة الحالية. لا تستخدم ملف الاختبار على بيانات فعلية. هل تريد المتابعة؟'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(d, false), child: const Text('إلغاء')),
          FilledButton(onPressed: () => Navigator.pop(d, true), style: FilledButton.styleFrom(backgroundColor: _reportOrange), child: const Text('استعادة الآن')),
        ],
      ),
    ) ?? false;
    if (!confirmed) return;
    setState(() => busy = true);
    try {
      final x = await service.pickAndRestoreDatabase();
      msg(x['restored'] == true
          ? 'تم الاسترجاع والتحقق بنجاح'
          : x['cancelled'] == true ? 'تم الإلغاء' : '${x['error'] ?? 'تعذر الاسترجاع'}');
      await load();
    } catch (e) { msg(friendlyError(e)); }
    finally { if (mounted) setState(() => busy = false); }
  }

  void msg(String x) {
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(x)));
  }

  Widget _badge(IconData icon, String title, String value, Color color) => Container(
    padding: const EdgeInsets.all(15),
    decoration: BoxDecoration(color: _reportSurface, borderRadius: BorderRadius.circular(19), border: Border.all(color: _reportLine)),
    child: Row(children: [
      Container(width: 39, height: 39, decoration: BoxDecoration(color: color.withValues(alpha: .12), borderRadius: BorderRadius.circular(12)), child: Icon(icon, color: color, size: 21)),
      const SizedBox(width: 10),
      Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(title, style: TextStyle(color: _reportInk.withValues(alpha: .55), fontSize: 10)),
        const SizedBox(height: 3),
        Text(value, style: TextStyle(color: _reportInk, fontWeight: FontWeight.w900, fontSize: 13)),
      ])),
    ]),
  );

  Widget _historyCard(Map<String, Object?> x) {
    final restored = '${x['status']}' == 'restored';
    final cloud = '${x['status']}' == 'drive_uploaded';
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(color: _reportSurface, borderRadius: BorderRadius.circular(18), border: Border.all(color: _reportLine)),
      child: Row(children: [
        Container(width: 42, height: 42, decoration: BoxDecoration(color: (restored ? _reportOrange : _reportGreen).withValues(alpha: .12), borderRadius: BorderRadius.circular(13)), child: Icon(cloud ? Icons.cloud_done_rounded : restored ? Icons.restore_rounded : Icons.verified_rounded, color: restored ? _reportOrange : _reportGreen)),
        const SizedBox(width: 10),
        Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(cloud ? 'نسخة مرفوعة إلى Google Drive' : restored ? 'استعادة نسخة' : 'نسخة احتياطية منشأة', style: TextStyle(fontWeight: FontWeight.w900, color: _reportInk)),
          const SizedBox(height: 4),
          Text('${x['created_at'] ?? ''}', style: TextStyle(color: _reportInk.withValues(alpha: .58), fontSize: 10)),
          if ('${x['notes'] ?? ''}'.trim().isNotEmpty) Text('${x['notes']}', style: TextStyle(color: _reportInk.withValues(alpha: .5), fontSize: 10)),
        ])),
        Icon(Icons.chevron_left_rounded, color: _reportOliveDark),
      ]),
    );
  }

  @override
  Widget build(BuildContext c) {
    final type = settings['system_type'] ?? 'diesel';
    final station = settings['station_name'] ?? 'المحطة الحالية';
    return PageFrame(
      title: 'النسخ الاحتياطي والاستعادة',
      subtitle: 'نسخ SQLite واستعادتها محليًا ومن Google Drive الشخصي',
      child: ListView(children: [
        Container(
          padding: const EdgeInsets.all(21),
          decoration: BoxDecoration(gradient: LinearGradient(colors: [_reportOliveDark, _reportOlive]), borderRadius: BorderRadius.circular(27)),
          child: Row(children: [
            Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(station, style: TextStyle(color: Colors.white.withValues(alpha: .72), fontSize: 12)),
              const SizedBox(height: 6),
              const Text('مركز حماية البيانات', style: TextStyle(color: Colors.white, fontSize: 23, fontWeight: FontWeight.w900)),
              const SizedBox(height: 7),
              Text('كل نسخة تحمل هوية منظومة ${systemName(type)} ولا تُستعاد على منظومة مختلفة', style: TextStyle(color: Colors.white.withValues(alpha: .84), fontSize: 11)),
            ])),
            Container(width: 61, height: 61, decoration: BoxDecoration(color: _reportSurface.withValues(alpha: .14), borderRadius: BorderRadius.circular(20)), child: const Icon(Icons.shield_rounded, color: Colors.white, size: 34)),
          ]),
        ),
        const SizedBox(height: 14),
        GridView.count(
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          crossAxisCount: 2,
          crossAxisSpacing: 10,
          mainAxisSpacing: 10,
          childAspectRatio: 2.45,
          children: [
            _badge(Icons.lock_rounded, 'نوع المنظومة', systemName(type), _reportOliveDark),
            _badge(Icons.schema_rounded, 'إصدار قاعدة البيانات', '$schemaVersion', _blue),
            _badge(Icons.verified_user_rounded, 'حالة القفل', 'ثابت بعد التثبيت', _reportGreen),
            _badge(Icons.history_rounded, 'العمليات المسجلة', '${history.length}', _reportOrange),
          ],
        ),
        const SizedBox(height: 14),
        Container(
          padding: const EdgeInsets.all(17),
          decoration: BoxDecoration(color: _reportSurface, borderRadius: BorderRadius.circular(22), border: Border.all(color: _reportLine)),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Icon(Icons.backup_rounded, color: _reportOliveDark),
              const SizedBox(width: 8),
              Text('إدارة النسخ', style: TextStyle(fontWeight: FontWeight.w900, fontSize: 17, color: _reportInk)),
              const Spacer(),
              if (busy) const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2)),
            ]),
            const SizedBox(height: 8),
            Text('أنشئ نسخة قبل تحديث التطبيق أو صيانة قاعدة البيانات. يتم فحص سلامة SQLite والجداول والعلاقات قبل اعتماد النسخة.', style: TextStyle(color: _reportInk.withValues(alpha: .62), fontSize: 11, height: 1.45)),
            const SizedBox(height: 14),
            Wrap(spacing: 9, runSpacing: 9, children: [
              FilledButton.icon(onPressed: busy ? null : () => backup(), icon: const Icon(Icons.share_rounded), label: const Text('إنشاء ومشاركة')),
              OutlinedButton.icon(onPressed: busy ? null : () => backup(saveToLocation: true), icon: const Icon(Icons.save_alt_rounded), label: const Text('حفظ في الجهاز')),
              OutlinedButton.icon(onPressed: busy ? null : restore, style: OutlinedButton.styleFrom(foregroundColor: _reportOrange), icon: const Icon(Icons.restore_rounded), label: const Text('استعادة نسخة')),
            ]),
          ]),
        ),
        const SizedBox(height: 14),
        Container(
          padding: const EdgeInsets.all(17),
          decoration: BoxDecoration(color: _reportSurface, borderRadius: BorderRadius.circular(22), border: Border.all(color: _reportLine)),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Icon(Icons.cloud_outlined, color: _reportOliveDark),
              const SizedBox(width: 8),
              Text('النسخ الشخصي — Google Drive', style: TextStyle(fontWeight: FontWeight.w900, fontSize: 16, color: _reportInk)),
            ]),
            const SizedBox(height: 8),
            Text(
              driveAccount == null
                  ? 'يُطلب ربط حساب Google فقط عند الرفع إلى Drive الشخصي. النسخ المركزي يعمل بحساب Firebase ولا يحتاج إلى ربط Google.'
                  : 'آخر حساب Google شخصي تم استخدامه: $driveAccount',
              style: TextStyle(color: _reportInk.withValues(alpha: .62), fontSize: 11, height: 1.5),
            ),
            const SizedBox(height: 12),
            Wrap(spacing: 9, runSpacing: 9, children: [
              FilledButton.icon(
                onPressed: busy ? null : backupToPersonalDrive,
                icon: const Icon(Icons.cloud_upload_rounded),
                label: Text(busy && driveProgressMessage != null ? 'جاري الرفع…' : 'رفع نسخة احتياطية إلى Google Drive'),
              ),
              if (automaticPersonalBackupEnabled)
                OutlinedButton.icon(
                  onPressed: busy ? null : disableAutomaticDriveBackup,
                  icon: const Icon(Icons.cloud_off_rounded),
                  label: const Text('إيقاف الرفع التلقائي الشخصي'),
                )
              else
                OutlinedButton.icon(
                  onPressed: busy ? null : enableAutomaticDriveBackup,
                  icon: const Icon(Icons.schedule_rounded),
                  label: const Text('تفعيل الرفع التلقائي إلى Drive الشخصي'),
                ),
              if (automaticBackupEnabled)
                OutlinedButton.icon(
                  onPressed: busy ? null : disableAutomaticCentralBackup,
                  icon: const Icon(Icons.cloud_off_rounded),
                  label: const Text('إيقاف النسخ المركزي التلقائي'),
                )
              else
                FilledButton.icon(
                  onPressed: busy ? null : enableAutomaticCentralBackup,
                  icon: const Icon(Icons.cloud_sync_rounded),
                  label: const Text('تفعيل النسخ المركزي التلقائي كل 3 ساعات'),
                ),
              if (automaticBackupEnabled)
                OutlinedButton.icon(
                  onPressed: busy ? null : requestCentralBackupNow,
                  icon: const Icon(Icons.cloud_upload_outlined),
                  label: const Text('رفع النسخة المركزية الآن'),
                ),
              OutlinedButton.icon(
                onPressed: busy ? null : restoreLatestFromPersonalDrive,
                icon: const Icon(Icons.cloud_download_rounded),
                label: const Text('تنزيل أحدث نسخة واستعادتها'),
              ),
              OutlinedButton.icon(
                onPressed: busy ? null : restoreCentralBackupToThisDevice,
                icon: const Icon(Icons.cloud_sync_rounded),
                label: const Text('استعادة محطة الحساب من النسخة المركزية'),
              ),
              if (driveAccount != null)
                TextButton.icon(
                  onPressed: busy ? null : disconnectPersonalDrive,
                  icon: const Icon(Icons.link_off_rounded),
                  label: const Text('فصل الحساب'),
                ),
            ]),
            if (automaticBackupEnabled || automaticPersonalBackupEnabled)
              Padding(
                padding: const EdgeInsets.only(top: 10),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      automaticBackupError != null
                          ? 'حالة النسخ التلقائي: يحتاج إجراء — ${automaticBackupError}'
                          : 'النسخ المركزي: ${automaticBackupEnabled ? 'مفعّل' : 'متوقف'} • آخر رفع: ${automaticCentralBackupLastSuccess ?? 'لم يرفع بعد'}\nDrive الشخصي: ${automaticPersonalBackupEnabled ? 'مفعّل' : 'متوقف'} • آخر رفع: ${automaticBackupLastSuccess ?? 'لم يرفع بعد'}',
                      style: TextStyle(
                        color: automaticBackupError != null ? _reportOrange : _reportOliveDark,
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    if (centralRequestStatus != null) ...[
                      const SizedBox(height: 8),
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: centralRequestStatus == 'success'
                              ? _reportOlive.withValues(alpha: .10)
                              : centralRequestStatus == 'failed'
                                  ? _reportOrange.withValues(alpha: .10)
                                  : _reportOlive.withValues(alpha: .06),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(
                            color: centralRequestStatus == 'failed'
                                ? _reportOrange.withValues(alpha: .35)
                                : _reportOlive.withValues(alpha: .25),
                          ),
                        ),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Icon(
                              centralRequestStatus == 'success'
                                  ? Icons.cloud_done_rounded
                                  : centralRequestStatus == 'failed'
                                      ? Icons.error_outline_rounded
                                      : Icons.cloud_sync_rounded,
                              size: 18,
                              color: centralRequestStatus == 'failed'
                                  ? _reportOrange
                                  : _reportOliveDark,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                centralRequestStatus == 'success'
                                    ? 'الرفع المركزي مكتمل بنجاح • ${automaticCentralBackupLastSuccess ?? ''}'
                                    : centralRequestStatus == 'failed'
                                        ? 'فشل الرفع المركزي: ${centralRequestError ?? 'راجع سجل الخطأ'}'
                                        : centralRequestStatus == 'running'
                                            ? 'جارٍ إنشاء النسخة ورفعها إلى التخزين المركزي…'
                                            : centralRequestStatus == 'retrying'
                                                ? 'تعذر الاتصال أو التنفيذ مؤقتًا؛ سيعيد النظام المحاولة تلقائيًا. ${centralRequestError ?? ''}'
                                                : 'طلب الرفع المركزي في الطابور؛ ينتظر تنفيذ الخلفية وتوفر الشبكة.',
                                style: TextStyle(
                                  color: centralRequestStatus == 'failed'
                                      ? _reportOrange
                                      : _reportInk,
                                  fontSize: 11,
                                  height: 1.45,
                                  fontWeight: FontWeight.w800,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            if (busy && driveProgressMessage != null) ...[
              const SizedBox(height: 12),
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(color: _reportOlive.withValues(alpha: .09), borderRadius: BorderRadius.circular(14), border: Border.all(color: _reportOlive.withValues(alpha: .28))),
                child: Row(children: [
                  const SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2.5)),
                  const SizedBox(width: 10),
                  Expanded(child: Text(driveProgressMessage!, style: TextStyle(color: _reportInk, fontSize: 12, fontWeight: FontWeight.w800))),
                ]),
              ),
            ],
          ]),
        ),
        const SizedBox(height: 14),
        Container(padding: const EdgeInsets.all(17), decoration: BoxDecoration(color: _reportOrange.withValues(alpha: .08), borderRadius: BorderRadius.circular(19), border: Border.all(color: _reportOrange.withValues(alpha: .22))), child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Icon(Icons.warning_amber_rounded, color: _reportOrange),
          const SizedBox(width: 9),
          Expanded(child: Text('الاستعادة تستبدل البيانات الحالية بعد إنشاء نقطة رجوع تلقائية. افحص اسم النسخة ونوع المنظومة وهوية المحطة قبل تأكيد الاستعادة. يدعم البحث الآن النسخ التي تحمل هوية محطة محفوظة سابقًا.', style: TextStyle(color: _reportInk.withValues(alpha: .75), fontSize: 11, fontWeight: FontWeight.w800, height: 1.45))),
        ])),
        const SizedBox(height: 20),
        Row(children: [
          Icon(Icons.history_rounded, color: _reportOliveDark),
          const SizedBox(width: 8),
          Text('سجل العمليات', style: TextStyle(fontSize: 19, fontWeight: FontWeight.w900, color: _reportInk)),
          const Spacer(),
          IconButton(onPressed: busy ? null : load, icon: const Icon(Icons.refresh_rounded)),
        ]),
        const SizedBox(height: 8),
        if (history.isEmpty) const EmptyView('لا توجد عمليات نسخ أو استعادة بعد') else ...[for (final x in history.take(50)) _historyCard(x)],
      ]),
    );
  }
}

/// Search input that delays publishing query changes until typing pauses.
/// Keeps large result screens from rebuilding for every individual keystroke.
class DebouncedSearchField extends StatefulWidget {
  const DebouncedSearchField({
    super.key,
    required this.onChanged,
    required this.decoration,
    this.debounce = const Duration(milliseconds: 250),
  });

  final ValueChanged<String> onChanged;
  final InputDecoration decoration;
  final Duration debounce;

  @override
  State<DebouncedSearchField> createState() => _DebouncedSearchFieldState();
}

class _DebouncedSearchFieldState extends State<DebouncedSearchField> {
  Timer? _debounceTimer;

  void _handleChanged(String value) {
    _debounceTimer?.cancel();
    _debounceTimer = Timer(widget.debounce, () {
      if (mounted) widget.onChanged(value);
    });
  }

  @override
  void dispose() {
    _debounceTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => TextField(
        onChanged: _handleChanged,
        decoration: widget.decoration,
      );
}


class HybridPartnersOverviewReportPage extends StatefulWidget {
  final StationRepository r;final DateTime? initialFrom,initialTo;
  const HybridPartnersOverviewReportPage(this.r,{this.initialFrom,this.initialTo,super.key});
  @override State<HybridPartnersOverviewReportPage> createState()=>_HybridPartnersOverviewState();
}
class _HybridPartnersOverviewState extends State<HybridPartnersOverviewReportPage>{
  List<Map<String,Object?>> data=[];DateTime? from,to;bool loading=true;String? error;String search='';
  int n(Object? x)=>(x as num?)?.round()??0;String m(int x)=>NumberFormat('#,##0').format(x);String d(DateTime? x)=>x==null?'—':'${x.day}/${x.month}/${x.year}';
  @override void initState(){super.initState();from=widget.initialFrom;to=widget.initialTo;load();}
  Future<void> pick(bool start)async{final v=await showDatePicker(context:context,firstDate:DateTime(2020),lastDate:DateTime(2100),initialDate:(start?from:to)??AppClock.now(),locale:const Locale('ar'));if(v!=null){setState(()=>start?from=v:to=v);load();}}
  Future<void> load()async{setState(()=>loading=true);try{final station=await widget.r.accounting.currentStationId();final ps=await widget.r.partners(includeInactive:true);final start=from==null?null:DateTime(from!.year,from!.month,from!.day);final end=to==null?null:DateTime(to!.year,to!.month,to!.day+1);final out=<Map<String,Object?>>[];
    for(final p in ps){final id=(p['id'] as num).toInt();final report=await widget.r.report('partner_accounts',partnerId:id,from:from,to:to);final closing=report.where((x)=>x['type']=='partner_profit_total').firstOrNull;final sum=await widget.r.partyFinancialSummary('partner',id);final tx=await widget.r.partnerTransactions(id);var ph=0,pa=0;
      for(final t in tx){if(const {'opening_balance','carried_balance','current_balance'}.contains(t['type']))continue;final dt=DateTime.tryParse('${t['date']??''}');if(start!=null&&(dt==null||dt.isBefore(start)))continue;if(end!=null&&(dt==null||!dt.isBefore(end)))continue;final v=n(t['signed_amount']);if(v>0)ph+=v;else if(v<0)pa-=v;}
      final args=<Object?>[station,id];var filter='';if(start!=null){filter+=' AND date(i.date)>=date(?)';args.add(start.toIso8601String());}if(end!=null){filter+=' AND date(i.date)<date(?)';args.add(end.toIso8601String());}
      final ir=await widget.r.db.rawQuery('''SELECT CASE WHEN i.system_type='equivalent_hybrid' THEN COALESCE(i.hybrid_source,'') ELSE i.system_type END source_type,COUNT(*) operations,COALESCE(SUM(i.chargeable_minutes),SUM(i.minutes)) minutes,COALESCE(SUM(i.total_amount),0) amount FROM irrigations i WHERE i.station_id=? AND i.partner_id=? AND i.party_type='partner' AND COALESCE(i.status,'')!='cancelled' $filter GROUP BY CASE WHEN i.system_type='equivalent_hybrid' THEN COALESCE(i.hybrid_source,'') ELSE i.system_type END''',args);
      int agg(String src,String field)=>ir.where((x)=>'${x['source_type']}'==src).fold<int>(0,(s,x)=>s+n(x[field]));
      out.add({...p,'balance':n(sum['balance']),'periodBalance':n(closing?['balance']),'periodLah':ph,'periodAlayh':pa,'solarMinutes':agg('solar','minutes'),'solarAmount':agg('solar','amount'),'dieselMinutes':agg('diesel','minutes'),'dieselAmount':agg('diesel','amount')});
    }if(mounted)setState(()=>data=out);}catch(e){if(mounted)setState(()=>error=friendlyError(e));}if(mounted)setState(()=>loading=false);}
  List<Map<String,Object?>> get visible{final q=search.trim().toLowerCase();return q.isEmpty?data:data.where((x)=>'${x['name']??''}'.toLowerCase().contains(q)).toList();}
  Future<void> printReport() async {
    try {
      final has = data.where((x) => n(x['balance']) > 0).fold<int>(0, (s, x) => s + n(x['balance']));
      final owes = data.where((x) => n(x['balance']) < 0).fold<int>(0, (s, x) => s + n(x['balance']).abs());
      final solar = data.fold<int>(0, (s, x) => s + n(x['solarAmount']));
      final diesel = data.fold<int>(0, (s, x) => s + n(x['dieselAmount']));
      final ph = data.fold<int>(0, (s, x) => s + n(x['periodLah']));
      final pa = data.fold<int>(0, (s, x) => s + n(x['periodAlayh']));
      final table = <List<String>>[
        for (final x in data)
          [
            '${x['name'] ?? ''}',
            m(n(x['solarAmount'])),
            (n(x['solarMinutes']) / 60).toStringAsFixed(2),
            m(n(x['dieselAmount'])),
            (n(x['dieselMinutes']) / 60).toStringAsFixed(2),
            n(x['periodBalance']) >= 0
                ? 'له ${m(n(x['periodBalance']))}'
                : 'عليه ${m(n(x['periodBalance']).abs())}',
            n(x['balance']) >= 0
                ? 'له ${m(n(x['balance']))}'
                : 'عليه ${m(n(x['balance']).abs())}',
          ],
      ];
      final now = AppClock.now();
      await OfficialReportTemplate.preview(
        rightHeader1: 'منظومة السقيا',
        rightHeader2: 'الإدارة المالية',
        rightHeader3: 'تقرير النوع الثالث',
        date: DateFormat('yyyy/MM/dd').format(now),
        refNumber: 'HG-${DateFormat('yyMMdd-HHmm').format(now)}',
        attachments: 'الفترة: ${from == null ? 'من البداية' : DateFormat('yyyy/MM/dd').format(from!)} إلى ${to == null ? 'حتى اليوم' : DateFormat('yyyy/MM/dd').format(to!)}',
        reportTitle: 'التقرير العام للشركاء',
        summaryBoxes: [
          StatBoxData(number: '1', title: 'عدد الشركاء', value: '${data.length}'),
          StatBoxData(number: '2', title: 'إجمالي له الآن', value: '${m(has)} ريال', isBlueTint: true),
          StatBoxData(number: '3', title: 'إجمالي عليه الآن', value: '${m(owes)} ريال'),
          StatBoxData(number: '4', title: 'سقايات شمسي', value: '${m(solar)} ريال', isBlueTint: true),
          StatBoxData(number: '5', title: 'سقايات ديزل', value: '${m(diesel)} ريال'),
          StatBoxData(number: '6', title: 'له الفترة', value: '${m(ph)} ريال'),
          StatBoxData(number: '7', title: 'عليه الفترة', value: '${m(pa)} ريال', isBlueTint: true),
        ],
        columns: const ['الشريك', 'شمسي ريال', 'شمسي ساعات', 'ديزل ريال', 'ديزل ساعات', 'رصيد نهاية الفترة', 'الرصيد الحالي'],
        rows: table,
        footerTotalRow: [
          'الإجمالي',
          m(solar),
          (data.fold<int>(0, (s, x) => s + n(x['solarMinutes'])) / 60).toStringAsFixed(2),
          m(diesel),
          (data.fold<int>(0, (s, x) => s + n(x['dieselMinutes'])) / 60).toStringAsFixed(2),
          'له ${m(has)} / عليه ${m(owes)}',
        ],
        pageFormat: PdfPageFormat.a4.landscape,
        minTableRows: 5,
      );
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(friendlyError(e))));
    }
  }
  Widget card(Map<String,Object?> x){final b=n(x['balance']);final color=b>=0?_reportGreen:_reportOrange;return Card(color:_reportSurface,child:Padding(padding:const EdgeInsets.all(12),child:Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[Text('${x['name']??''}',style:TextStyle(fontWeight:FontWeight.w900,color:_reportInk)),Text('${b>=0?'له':'عليه'} ${m(b.abs())} ريال',style:TextStyle(color:color,fontWeight:FontWeight.w800)),Text('شمسي ${m(n(x['solarAmount']))} • ${(n(x['solarMinutes'])/60).toStringAsFixed(2)} ساعة'),Text('ديزل ${m(n(x['dieselAmount']))} • ${(n(x['dieselMinutes'])/60).toStringAsFixed(2)} ساعة'),Text('رصيد نهاية الفترة: ${n(x['periodBalance'])>=0?'له':'عليه'} ${m(n(x['periodBalance']).abs())}'),Text('له الفترة ${m(n(x['periodLah']))} • عليه الفترة ${m(n(x['periodAlayh']))}'),TextButton(onPressed:()=>Navigator.push(context,MaterialPageRoute(builder:(_)=>PartnerAccountsReportPage(widget.r,initialPartnerId:x['id'] as int,initialFrom:from,initialTo:to,autoSelectPeriod:false))),child:const Text('فتح التقرير الفردي'))])));}
  @override Widget build(BuildContext context){final has=data.where((x)=>n(x['balance'])>0).fold<int>(0,(s,x)=>s+n(x['balance']));final owes=data.where((x)=>n(x['balance'])<0).fold<int>(0,(s,x)=>s+n(x['balance']).abs());final solar=data.fold<int>(0,(s,x)=>s+n(x['solarAmount']));final diesel=data.fold<int>(0,(s,x)=>s+n(x['dieselAmount']));return Directionality(textDirection:TextDirection.rtl,child:Scaffold(backgroundColor:_reportCream,appBar:AppBar(title:const Text('التقرير العام للشركاء'),actions:[IconButton(onPressed:load,icon:const Icon(Icons.refresh)),IconButton(onPressed:printReport,icon:const Icon(Icons.picture_as_pdf))]),body:loading?const Center(child:CircularProgressIndicator()):error!=null?ErrorBox(error!):ListView(padding:const EdgeInsets.all(14),children:[Container(padding:const EdgeInsets.all(15),decoration:BoxDecoration(gradient:LinearGradient(colors:[_reportOliveDark,_reportOlive]),borderRadius:BorderRadius.circular(18)),child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[const Text('ملخص النوع الثالث',style:TextStyle(color:Colors.white,fontWeight:FontWeight.w900,fontSize:20)),Text('${data.length} شريك',style:const TextStyle(color:Colors.white)),Text('له ${m(has)} • عليه ${m(owes)}',style:const TextStyle(color:Colors.white,fontWeight:FontWeight.w800)),Text('شمسي ${m(solar)} • ديزل ${m(diesel)}',style:const TextStyle(color:Colors.white))])),Wrap(spacing:8,children:[OutlinedButton(onPressed:()=>pick(true),child:Text(from==null?'من تاريخ':'من ${d(from)}')),OutlinedButton(onPressed:()=>pick(false),child:Text(to==null?'إلى تاريخ':'إلى ${d(to)}')),if(from!=null||to!=null)TextButton(onPressed:(){setState(()=>from=to=null);load();},child:const Text('مسح'))]),TextField(onChanged:(v)=>setState(()=>search=v),decoration:const InputDecoration(labelText:'بحث الشريك')),if(visible.isEmpty)const EmptyView('لا يوجد شركاء')else ...visible.map(card)])));}
}
