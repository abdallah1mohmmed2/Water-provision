import 'package:saqia_station/core/message_time.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:saqia_station/services/message_template_service.dart';

void main() {
  group('MessageTemplateService live templates', () {
    test('smart queue template is available in settings and supports preview', () {
      const key = MessageTemplateService.smartQueueKey;
      final template = MessageTemplateService.defaultFor(key);
      expect(MessageTemplateService.defaults, contains(key));
      expect(MessageTemplateService.availableFields(key), ['day', 'date', 'names', 'backup']);
      expect(template, contains('{names}'));
      expect(template, isNot(contains('{total}')));
      expect(template, contains('{backup}'));
      final preview = MessageTemplateService.preview(template, key: key);
      expect(preview, contains('كشف ترتيب الدور ليوم الثلاثاء الموافق 22/12/2026'));
      expect(preview, contains('أحمد محمد'));
      expect(preview, isNot(contains('ساعات')));
      expect(preview, isNot(contains('{')));
    });

    test('message clocks use 12 hours with Arabic periods for every system', () {
      for (final system in ['diesel', 'solar', 'equivalent_hybrid']) {
        final values = <String,Object?>{
          'وقت البداية': MessageTime.time(DateTime(2026, 11, 17, 13, 5)),
          'وقت النهاية': MessageTime.time(DateTime(2026, 11, 17, 23, 45)),
        };
        expect(MessageTemplateService.render('{وقت البداية} / {وقت النهاية}', MessageTemplateService.irrigationKey, values, systemType: system), contains('01:05 م / 11:45 م'));
      }
      expect(MessageTime.time(DateTime(2026, 1, 1)), '12:00 ص');
      expect(MessageTime.time(DateTime(2026, 1, 1, 12)), '12:00 م');
      expect(MessageTime.dateTime(DateTime(2026, 1, 2, 13, 5)), '2026/01/02 01:05 م');
    });

    test('fuel fields and defaults belong only to diesel irrigation templates', () {
      const key = MessageTemplateService.irrigationKey;
      const saved = 'رسالة خاصة\nالاسم: {اسم العميل}\nالسابق: {رصيد الديزل السابق}\nاستهلاك: {الديزل المستهلك}\nالوقود المتبقي: {رصيد الديزل المتبقي}';
      const values = {'اسم العميل':'سالم', 'رصيد الديزل السابق':'له 12 لتر', 'الديزل المستهلك':'9.3 لتر', 'رصيد الديزل المتبقي':'عليه 3.55 لتر'};
      final diesel = MessageTemplateService.render(saved, key, values, systemType: 'diesel');
      expect(diesel, contains('9.3 لتر'));
      expect(diesel, contains('عليه 3.55 لتر'));
      expect(diesel, startsWith('رسالة خاصة'));
      expect(MessageTemplateService.availableFields(key, systemType: 'diesel'), containsAll(MessageTemplateService.dieselFields));
      expect(MessageTemplateService.defaultFor(key, systemType: 'diesel'), contains('{الديزل المستهلك}'));
      expect(MessageTemplateService.availableFields(key), contains('مدة خصم الغيم'));
      expect(MessageTemplateService.defaultFor(key), contains('مدة خصم الغيم: {مدة خصم الغيم}'));
      final oldSolarTemplate = MessageTemplateService.render('السقاية: {اسم العميل}', key, {'اسم العميل':'سالم', 'مدة خصم الغيم':'15 دقيقة'}, systemType: 'solar');
      expect(oldSolarTemplate, contains('مدة خصم الغيم: 15 دقيقة'));
      expect(MessageTemplateService.render('', key, const {}, systemType: 'solar'), isEmpty);
      // Previously saved templates are automatically augmented with the new fields.
      final oldTemplate = MessageTemplateService.render(
        'السقاية: {اسم العميل}',
        key,
        values,
        systemType: 'diesel',
      );
      expect(oldTemplate, contains('رصيد الديزل السابق: له 12 لتر'));
      expect(oldTemplate, contains('الديزل المستهلك: 9.3 لتر'));
      expect(oldTemplate, contains('رصيد الديزل المتبقي: عليه 3.55 لتر'));
      expect(MessageTemplateService.render(saved, key, values, systemType: 'solar'), 'رسالة خاصة\nالاسم: سالم\nمدة خصم الغيم: —');
      expect(MessageTemplateService.availableFields(key, systemType: 'solar'), isNot(contains('الديزل المستهلك')));
      expect(MessageTemplateService.defaultFor(key, systemType: 'solar'), isNot(contains('ديزل')));
      final hybridDiesel = MessageTemplateService.render(saved, key, values, systemType: 'equivalent_hybrid', dieselSourceSelected: true);
      expect(hybridDiesel, contains('له 12 لتر'));
      expect(hybridDiesel, contains('9.3 لتر'));
      expect(hybridDiesel, contains('عليه 3.55 لتر'));
      expect(MessageTemplateService.availableFields(key, systemType: 'equivalent_hybrid'), containsAll(MessageTemplateService.dieselFields));
      expect(MessageTemplateService.defaultFor(key, systemType: 'equivalent_hybrid'), contains('{رصيد الديزل السابق}'));
      final hybridSolar = MessageTemplateService.render(saved, key, values, systemType: 'equivalent_hybrid', dieselSourceSelected: false);
      expect(hybridSolar, 'رسالة خاصة\nالاسم: سالم\nمدة خصم الغيم: —');
      expect(MessageTemplateService.preview(saved, key: key, systemType: 'equivalent_hybrid'), contains('له 12.5 لتر'));
      for (final key in [MessageTemplateService.receiptKey, MessageTemplateService.paymentKey]) {
        expect(MessageTemplateService.availableFields(key, systemType: 'diesel'), isNot(contains('الديزل المستهلك')));
      }
      expect(MessageTemplateService.preview(saved, key: key, systemType: 'diesel'), contains('عليه 3.55 لتر'));
    });

    test('renders irrigation fields and hides unknown placeholders', () {
      final message = MessageTemplateService.render(
        '{اسم العميل}|{تاريخ السقاية}|{وقت البداية}|{وقت النهاية}|'
        '{إجمالي الدقائق}|{قيمة السقاية}|{المبلغ المدفوع}|'
        '{المتبقي من السقاية}|{الرصيد السابق}|{الرصيد الحالي}|{رقم العملية}|'
        '{حقل غير معروف}',
        MessageTemplateService.irrigationKey,
        {
          'اسم العميل': 'أحمد',
          'تاريخ السقاية': '2026/10/28',
          'وقت البداية': '08:00',
          'وقت النهاية': '09:30',
          'إجمالي الدقائق': '90',
          'مدة خصم الغيم': '15 دقيقة',
          'قيمة السقاية': '2000 ريال',
          'المبلغ المدفوع': '500 ريال',
          'المتبقي من السقاية': '1500 ريال',
          'الرصيد السابق': 'عليه 5000 ريال',
          'الرصيد الحالي': 'عليه 6500 ريال',
          'رقم العملية': '125',
        },
      );

      expect(message, contains('أحمد|2026/10/28|08:00|09:30|90'));
      expect(message, contains('عليه 5000 ريال|عليه 6500 ريال|125'));
      expect(message, isNot(contains('{')));
    });

    test('renders receipt and payment templates with actual transaction fields', () {
      final values = <String, Object?>{
        'اسم العميل': 'سالم',
        'التاريخ': '2026/10/28 10:15',
        'رقم السند': 'R-125',
        'المبلغ': '700 ريال',
        'طريقة الدفع': 'نقدًا',
        'البيان': 'تسديد حساب',
        'الرصيد السابق': 'عليه 2000 ريال',
        'الرصيد الحالي': 'عليه 1300 ريال',
      };

      final receipt = MessageTemplateService.render(
        '{اسم العميل}|{التاريخ}|{رقم السند}|{المبلغ}|{طريقة الدفع}|'
        '{البيان}|{الرصيد السابق}|{الرصيد الحالي}',
        MessageTemplateService.receiptKey,
        values,
      );
      final payment = MessageTemplateService.render(
        '{اسم العميل}|{التاريخ}|{رقم السند}|{المبلغ}|{طريقة الدفع}|'
        '{البيان}|{الرصيد السابق}|{الرصيد الحالي}',
        MessageTemplateService.paymentKey,
        values,
      );

      expect(receipt, 'سالم|2026/10/28 10:15|R-125|700 ريال|نقدًا|تسديد حساب|عليه 2000 ريال|عليه 1300 ريال');
      expect(payment, receipt);
      expect(receipt, isNot(contains('{')));
    });

    test('uses defaults only when no template was saved', () {
      final message = MessageTemplateService.render(
        null,
        MessageTemplateService.receiptKey,
        const {},
      );

      expect(message, contains('—'));
      expect(message, isNot(contains('{')));
    });
    test('explicitly cleared templates and previews never restore themselves', () {
      for (final system in ['diesel', 'solar', 'equivalent_hybrid']) {
        for (final key in MessageTemplateService.defaults.keys) {
          for (final deleted in ['', '   ']) {
            expect(MessageTemplateService.render(deleted, key, const {}, systemType: system), isEmpty);
            expect(MessageTemplateService.preview(deleted, key: key, systemType: system), isEmpty);
          }
          expect(MessageTemplateService.render(null, key, const {}, systemType: system), isNotEmpty);
        }
      }
    });
    test('quick irrigation template is editable and renders all default fields', () {
      const key = MessageTemplateService.quickIrrigationKey;
      final template = MessageTemplateService.defaultFor(key);
      expect(template, contains('{مدة السقاية}'));
      expect(MessageTemplateService.availableFields(key), containsAll([
        'مدة السقاية', 'سعر الساعة', 'مدة خصم الغيم',
        'قيمة السقاية', 'المبلغ المدفوع', 'المتبقي من السقاية',
      ]));
      final message = MessageTemplateService.render(template, key, const {
        'اسم العميل': 'أحمد',
        'تاريخ السقاية': '2026/12/10',
        'مدة السقاية': 'ساعة و30 دقيقة',
        'سعر الساعة': '2000 ريال',
        'مدة خصم الغيم': '10 دقائق',
        'قيمة السقاية': '3000 ريال',
        'المبلغ المدفوع': '1000 ريال',
        'المتبقي من السقاية': '2000 ريال',
        'الرصيد السابق': 'عليه 500 ريال',
        'الرصيد الحالي': 'عليه 2500 ريال',
        'رقم العملية': '125',
      });
      expect(message, contains('ساعة و30 دقيقة'));
      expect(message, contains('عليه 2500 ريال'));
      expect(message, isNot(contains('{')));
    });

    test('quick irrigation templates support diesel fields and hybrid source selection', () {
      const key = MessageTemplateService.quickIrrigationKey;
      const template = 'سريعة: {اسم العميل}\\nالديزل: {الديزل المستهلك}\\nخصم الغيم: {مدة خصم الغيم}';
      final values = const {
        'اسم العميل': 'أحمد',
        'الديزل المستهلك': '8 لتر',
        'مدة خصم الغيم': '12 دقيقة',
      };
      final diesel = MessageTemplateService.render(
        template, key, values,
        systemType: 'equivalent_hybrid',
        dieselSourceSelected: true,
      );
      expect(diesel, contains('8 لتر'));
      expect(diesel, contains('12 دقيقة'));
      final solar = MessageTemplateService.render(
        template, key, values,
        systemType: 'equivalent_hybrid',
        dieselSourceSelected: false,
      );
      expect(solar, isNot(contains('8 لتر')));
      expect(MessageTemplateService.availableFields(key, systemType: 'diesel'),
          contains('الديزل المستهلك'));
    });

    test('default Arabic labels distinguish irrigation amount from account balance', () {
      final quick = MessageTemplateService.defaultFor(MessageTemplateService.quickIrrigationKey);
      final irrigation = MessageTemplateService.defaultFor(MessageTemplateService.irrigationKey);
      final receipt = MessageTemplateService.defaultFor(MessageTemplateService.receiptKey);
      final payment = MessageTemplateService.defaultFor(MessageTemplateService.paymentKey);
      for (final template in [quick, irrigation]) {
        expect(template, contains('المتبقي من قيمة السقاية:'));
        expect(template, contains('رصيد الحساب قبل السقاية:'));
        expect(template, contains('رصيد الحساب بعد السقاية:'));
      }
      expect(receipt, contains('رصيد الحساب قبل القبض:'));
      expect(receipt, contains('رصيد الحساب بعد القبض:'));
      expect(payment, contains('رصيد الحساب قبل الدفع:'));
      expect(payment, contains('رصيد الحساب بعد الدفع:'));
    });


    test('hides account balance and irrigation remaining rows for workers and partners only', () {
      const irrigation = MessageTemplateService.irrigationKey;
      const custom = 'السقاية: {اسم العميل}\n'
          'الرصيد السابق: {الرصيد السابق}\n'
          'الرصيد الحالي: {الرصيد الحالي}\n'
          'المتبقي من السقاية: {المتبقي من السقاية}\n'
          'السعر السابق: {السعر السابق}\n'
          'السعر الحالي: {السعر الحالي}\n'
          'المبلغ المتبقي: {المبلغ المتبقي}\n'
          'قيمة السقاية: {قيمة السقاية}';
      final values = const {
        'اسم العميل': 'سالم',
        'الرصيد السابق': 'له 1000 ريال',
        'الرصيد الحالي': 'له 1500 ريال',
        'المتبقي من السقاية': '500 ريال',
        'قيمة السقاية': '2000 ريال',
      };
      for (final partyType in ['worker', 'partner']) {
        final message = MessageTemplateService.render(
          custom, irrigation, values, partyType: partyType,
        );
        expect(message, 'السقاية: سالم\nقيمة السقاية: 2000 ريال\nمدة خصم الغيم: —');
        final receipt = MessageTemplateService.render(
          MessageTemplateService.defaultFor(MessageTemplateService.paymentKey),
          MessageTemplateService.paymentKey,
          values,
          partyType: partyType,
        );
        expect(receipt, isNot(contains('الرصيد السابق')));
        expect(receipt, isNot(contains('الرصيد الحالي')));
      }
      final beneficiary = MessageTemplateService.render(
        custom, irrigation, values, partyType: 'beneficiary',
      );
      expect(beneficiary, contains('الرصيد السابق: له 1000 ريال'));
      expect(beneficiary, contains('الرصيد الحالي: له 1500 ريال'));
      expect(beneficiary, contains('المتبقي من السقاية: 500 ريال'));
    });

    test('legacy diesel templates do not duplicate fuel rows when backfilled', () {
      const key = MessageTemplateService.irrigationKey;
      const saved = 'السقاية: {اسم العميل}\n'
          'السابق: {رصيد الديزل السابق}\n'
          'المستهلك: {الديزل المستهلك} - خصم الغيم: {مدة خصم الغيم}';
      final message = MessageTemplateService.render(
        saved,
        key,
        const {
          'اسم العميل': 'سالم',
          'رصيد الديزل السابق': 'له 12 لتر',
          'الديزل المستهلك': '9 لتر',
          'رصيد الديزل المتبقي': '3 لتر',
          'مدة خصم الغيم': '—',
        },
        systemType: 'diesel',
      );
      expect('رصيد الديزل السابق:'.allMatches(message).length, 1);
      expect('الديزل المستهلك:'.allMatches(message).length, 1);
      expect('رصيد الديزل المتبقي:'.allMatches(message).length, 1);
      expect('خصم الغيم:'.allMatches(message).length, 1);
      expect(message, contains('خصم الغيم: —'));
      expect(message, contains('الديزل المستهلك: 9 لتر - خصم الغيم: —'));
    });
  });
}
