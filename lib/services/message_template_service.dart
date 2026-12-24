/// تعريف قوالب رسائل السقاية والقبض والدفع واستبدال حقولها.
///
/// هذا الملف مستقل عن قاعدة البيانات؛ تُحفظ نصوص القوالب في إعدادات التطبيق.
class MessageTemplateService {
  static const irrigationKey = 'message_template_irrigation';
  static const quickIrrigationKey = 'message_template_quick_irrigation';
  static const receiptKey = 'message_template_receipt';
  static const paymentKey = 'message_template_payment';
  static const smartQueueKey = 'smart_queue_message_template';

  static const Map<String, String> defaults = {
    quickIrrigationKey:
        'سقاية سريعة: {اسم العميل}\nالتاريخ: {تاريخ السقاية}\nالمدة: {مدة السقاية}\nسعر الساعة: {سعر الساعة}\nخصم الغيم: {مدة خصم الغيم}\nقيمة السقاية: {قيمة السقاية}\nالمبلغ المدفوع: {المبلغ المدفوع}\nالمتبقي من قيمة السقاية: {المتبقي من السقاية}\nرصيد الحساب قبل السقاية: {الرصيد السابق}\nرصيد الحساب بعد السقاية: {الرصيد الحالي}\nرقم العملية: {رقم العملية}',
    irrigationKey:
        'السقاية: {اسم العميل}\nالتاريخ: {تاريخ السقاية}\nمن {وقت البداية} إلى {وقت النهاية} ({إجمالي الدقائق} دقيقة)\nمدة خصم الغيم: {مدة خصم الغيم}\nقيمة السقاية: {قيمة السقاية}\nالمبلغ المدفوع: {المبلغ المدفوع}\nالمتبقي من قيمة السقاية: {المتبقي من السقاية}\nرصيد الحساب قبل السقاية: {الرصيد السابق}\nرصيد الحساب بعد السقاية: {الرصيد الحالي}\nرقم العملية: {رقم العملية}',
    receiptKey:
        'سند قبض\nالاسم: {اسم العميل}\nالتاريخ: {التاريخ}\nرقم السند: {رقم السند}\nالمبلغ: {المبلغ}\nطريقة الدفع: {طريقة الدفع}\nالبيان: {البيان}\nرصيد الحساب قبل القبض: {الرصيد السابق}\nرصيد الحساب بعد القبض: {الرصيد الحالي}',
    paymentKey:
        'سند دفع\nالاسم: {اسم العميل}\nالتاريخ: {التاريخ}\nرقم السند: {رقم السند}\nالمبلغ: {المبلغ}\nطريقة الدفع: {طريقة الدفع}\nالبيان: {البيان}\nرصيد الحساب قبل الدفع: {الرصيد السابق}\nرصيد الحساب بعد الدفع: {الرصيد الحالي}',
    smartQueueKey:
        'كشف ترتيب الدور ليوم {day} الموافق {date}\n\nالمسقّيون القادمون\n\n{names}\n\nالاحتياط:\n{backup}',
  };

  static const Map<String, List<String>> fields = {
    quickIrrigationKey: [
      'اسم العميل', 'تاريخ السقاية', 'مدة السقاية', 'سعر الساعة', 'مدة خصم الغيم',
      'قيمة السقاية', 'المبلغ المدفوع', 'المتبقي من السقاية', 'الرصيد السابق',
      'الرصيد الحالي', 'رقم العملية',
    ],
    irrigationKey: [
      'اسم العميل',
      'تاريخ السقاية',
      'وقت البداية',
      'وقت النهاية',
      'إجمالي الدقائق',
      'مدة خصم الغيم',
      'قيمة السقاية',
      'المبلغ المدفوع',
      'المتبقي من السقاية',
      'الرصيد السابق',
      'الرصيد الحالي',
      'رقم العملية',
    ],
    receiptKey: [
      'اسم العميل',
      'التاريخ',
      'رقم السند',
      'المبلغ',
      'طريقة الدفع',
      'البيان',
      'الرصيد السابق',
      'الرصيد الحالي',
    ],
    paymentKey: [
      'اسم العميل',
      'التاريخ',
      'رقم السند',
      'المبلغ',
      'طريقة الدفع',
      'البيان',
      'الرصيد السابق',
      'الرصيد الحالي',
    ],
    smartQueueKey: ['day', 'date', 'names', 'backup'],
  };

  static const dieselFields = [
    'رصيد الديزل السابق', 'الديزل المستهلك', 'رصيد الديزل المتبقي', 'ديزل له', 'ديزل عليه',
  ];

  static bool _dieselCapable(String? systemType) =>
      systemType == 'diesel' || systemType == 'equivalent_hybrid';

  static List<String> availableFields(String key, {String? systemType}) => [
    ...(fields[key] ?? const <String>[]),
    if ((key == irrigationKey || key == quickIrrigationKey) && _dieselCapable(systemType)) ...dieselFields,
  ];

  static String defaultFor(String key, {String? systemType}) {
    final base = defaults[key] ?? '';
    if (key == irrigationKey && _dieselCapable(systemType)) {
      final newline = String.fromCharCode(10);
      return '$base${newline}رصيد الديزل السابق: {رصيد الديزل السابق}${newline}الديزل المستهلك: {الديزل المستهلك}${newline}رصيد الديزل المتبقي: {رصيد الديزل المتبقي}';
    }
    return base;
  }
  static String render(
    Object? savedTemplate,
    String key,
    Map<String, Object?> values, {
    String? systemType,
    bool? dieselSourceSelected,
    String? partyType,
  }) {
    // A saved empty template is an explicit deletion, not a request to restore.
    var template = savedTemplate == null
        ? defaultFor(key, systemType: systemType)
        : savedTemplate.toString();
    final knownFields = availableFields(key, systemType: systemType);
    final hideAccountRows = partyType == 'worker' || partyType == 'partner';
    if (hideAccountRows && template.trim().isNotEmpty) {
      const hiddenPartyFields = {
        'الرصيد السابق',
        'الرصيد الحالي',
        'المتبقي من السقاية',
        'السعر السابق',
        'السعر الحالي',
        'المبلغ المتبقي',
        'الرصيد المتبقي',
        'رصيد الديزل السابق',
        'رصيد الديزل المتبقي',
        'ديزل له',
        'ديزل عليه',
        'المتبقي',
      };
      const hiddenPartyLabels = [
        'الرصيد السابق',
        'الرصيد الحالي',
        'المتبقي من السقاية',
        'السعر السابق',
        'السعر الحالي',
        'المبلغ المتبقي',
        'الرصيد المتبقي',
        'رصيد الديزل السابق',
        'رصيد الديزل المتبقي',
        'ديزل له',
        'ديزل عليه',
      ];
      template = template.split('\n').where((line) {
        final tokens = RegExp(r'\{([^{}]+)\}').allMatches(line)
            .map((match) => match.group(1)!.trim());
        return !tokens.any(hiddenPartyFields.contains) &&
            !hiddenPartyLabels.any(line.contains);
      }).join('\n');
    }
    final fuelSelected = dieselSourceSelected ?? systemType == 'diesel';
    // Remove fuel-specific rows for solar-only operation and hybrid solar source.
    if ((key == irrigationKey || key == quickIrrigationKey) && !fuelSelected) {
      template = template.split('\n').where((line) {
        final tokens = RegExp(r'\{([^{}]+)\}').allMatches(line).map((m) => m.group(1)!.trim()).toList();
        return !tokens.any(dieselFields.contains);
      }).join('\n');
    }
    // Backfill the cloud-duration field in previously customized templates.
    // Keep an explicitly empty template disabled.
    if ((key == irrigationKey || key == quickIrrigationKey) && template.trim().isNotEmpty &&
        !template.contains('{مدة خصم الغيم}')) {
      template = '$template${String.fromCharCode(10)}مدة خصم الغيم: {مدة خصم الغيم}';
    }
    // Normalize only known shorthand labels in legacy fuel rows.
    // Keep the user's row content and any other placeholders on that same line.
    if ((key == irrigationKey || key == quickIrrigationKey) && fuelSelected && template.trim().isNotEmpty) {
      const legacyFuelLabels = <String, List<String>>{
        'رصيد الديزل السابق': ['السابق', 'رصيد سابق', 'رصيد الديزل'],
        'الديزل المستهلك': ['المستهلك', 'استهلاك الديزل', 'المستهلك من الديزل'],
        'رصيد الديزل المتبقي': ['المتبقي', 'الرصيد المتبقي', 'رصيد متبقٍ'],
      };
      final normalizedLines = template.split('\n').map((line) {
        for (final entry in legacyFuelLabels.entries) {
          if (!line.contains('{${entry.key}}')) continue;
          final trimmed = line.trimLeft();
          final indent = line.substring(0, line.length - trimmed.length);
          for (final legacyLabel in entry.value) {
            final prefix = '$legacyLabel:';
            if (trimmed.startsWith(prefix)) {
              return '$indent${entry.key}: ${trimmed.substring(prefix.length).trimLeft()}';
            }
          }
        }
        return line;
      }).toList();
      template = normalizedLines.join('\n');
    }
    // Backfill newly introduced fuel fields for older saved templates.
    // Preserve explicitly empty templates; those are intentionally disabled.
    if ((key == irrigationKey || key == quickIrrigationKey) && fuelSelected && template.trim().isNotEmpty) {
      final newline = String.fromCharCode(10);
      // Append only missing fuel placeholders. Do not discard existing lines:
      // a user may place fuel and cloud-duration placeholders on the same line.
      for (final field in dieselFields.take(3)) {
        if (!template.contains('{$field}')) {
          final label = field;
          template = '$template${newline}$label: {$field}';
        }
      }
    }
    // Apply party-row suppression last: legacy-template backfills above can
    // reintroduce balance rows after the initial filtering pass.
    if (hideAccountRows && template.trim().isNotEmpty) {
      const hiddenPartyFields = {
        'الرصيد السابق', 'الرصيد الحالي', 'المتبقي من السقاية',
        'السعر السابق', 'السعر الحالي', 'المبلغ المتبقي',
        'الرصيد المتبقي', 'رصيد الديزل السابق', 'رصيد الديزل المتبقي',
        'ديزل له', 'ديزل عليه', 'المتبقي',
      };
      const hiddenPartyLabels = [
        'الرصيد السابق', 'الرصيد الحالي', 'المتبقي من السقاية',
        'السعر السابق', 'السعر الحالي', 'المبلغ المتبقي',
        'الرصيد المتبقي', 'رصيد الديزل السابق', 'رصيد الديزل المتبقي',
        'ديزل له', 'ديزل عليه',
      ];
      template = template.split('\n').where((line) {
        final tokens = RegExp(r'\{([^{}]+)\}').allMatches(line)
            .map((match) => match.group(1)!.trim());
        return !tokens.any(hiddenPartyFields.contains) &&
            !hiddenPartyLabels.any(line.contains);
      }).join('\n');
    }
    return template.replaceAllMapped(RegExp(r'\{([^{}]+)\}'), (match) {
      final name = match.group(1)!.trim();
      if (!knownFields.contains(name) || (dieselFields.contains(name) && !fuelSelected)) return '';
      final value = values[name];
      final text = value == null ? '' : value.toString().trim();
      return text.isEmpty ? '—' : text;
    }).trim();
  }

  static String preview(String template, {String? key, String? systemType}) {
    const samples = <String, Object?>{
      'اسم العميل': 'أحمد محمد',
      'تاريخ السقاية': '2026/10/28',
      'وقت البداية': '08:00 ص',
      'وقت النهاية': '09:30 ص',
      'إجمالي الدقائق': '90',
      'مدة خصم الغيم': '15 دقيقة',
      'قيمة السقاية': '2000 ريال',
      'المبلغ المدفوع': '500 ريال',
      'المتبقي من السقاية': '1500 ريال',
      'التاريخ': '2026/10/28 01:15 م',
      'رصيد الديزل السابق': 'له 12.5 لتر',
      'الديزل المستهلك': '9.3 لتر',
      'رصيد الديزل المتبقي': 'عليه 3.55 لتر',
      'ديزل له': '0 لتر',
      'ديزل عليه': '3.55 لتر',
      'رقم السند': 'R-125',
      'المبلغ': '700 ريال',
      'طريقة الدفع': 'نقدًا',
      'البيان': 'تسديد حساب',
      'الرصيد السابق': 'عليه 2000 ريال',
      'الرصيد الحالي': 'عليه 1300 ريال',
      'رقم العملية': '125',
      'day': 'الثلاثاء',
      'date': '22/12/2026',
      'names': '1. أحمد محمد\n2. سالم علي',
      'total': '3 ساعات و30 دقيقة',
      'backup': '1. خالد حسن',
    };
    if (key != null) {
      return render(template, key, samples, systemType: systemType, dieselSourceSelected: _dieselCapable(systemType));
    }
    for (final key in defaults.keys) {
      if (fields[key]!.any((field) => template.contains('{$field}'))) {
        return render(template, key, samples, systemType: systemType, dieselSourceSelected: systemType == 'diesel');
      }
    }
    return template.replaceAll(RegExp(r'\{[^{}]*\}'), '—');
  }
}
