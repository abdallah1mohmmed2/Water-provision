// اختبارات تكامل على قاعدة SQLite حقيقية (sqflite_common_ffi).
// تغطي هذه النسخة أيضًا فحص بنية شجرة الحسابات والحسابات اليتيمة.
// تغطي الإصلاحات: اتجاه دفع العامل، منع ازدواج الديزل، عدم تضاعف السلفة،
// القيد العكسي عند الإلغاء، وتاريخ القيد = تاريخ العملية.
// ملاحظة: كُتبت دون تشغيل (لا يوجد Flutter SDK في بيئة الكتابة) — شغّلها بـ flutter test.
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:saqia_station/data/local/database.dart';
import 'package:saqia_station/data/repositories/repositories.dart';
import 'package:saqia_station/domain/accounting/accounting_service.dart';
import 'package:saqia_station/domain/accounting/calculations.dart';
import 'package:saqia_station/domain/accounting/reconciliation_service.dart';
import 'package:saqia_station/services/admin_service.dart';
import 'package:saqia_station/services/backup_service.dart';
import 'package:saqia_station/services/station_backup_identity.dart';
import 'package:saqia_station/services/report_service.dart';
import 'package:saqia_station/features/global_financial_report.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AppDatabase db;
  late AccountingService svc;
  late Directory testDatabaseDirectory;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    testDatabaseDirectory = await Directory.systemTemp.createTemp(
      'saqia_accounting_integration_test_',
    );
    await databaseFactory.setDatabasesPath(testDatabaseDirectory.path);
    await databaseFactory.deleteDatabase(
      '${await databaseFactory.getDatabasesPath()}/saqia_station_v2.db',
    );
    db = AppDatabase.instance;
    svc = AccountingService(db);
    await db.db;
  });

  tearDownAll(() async {
    await db.close();
    await testDatabaseDirectory.delete(recursive: true);
  });

  Future<int> cashboxBalance(int id) async =>
      ((await db.query('SELECT current_balance b FROM cashboxes WHERE id=?',
                  args: [id]))
              .first['b'] as num)
          .round();

  Future<num> accountNet(String code) async => (await db.query(
        "SELECT COALESCE(SUM(l.debit)-SUM(l.credit),0) n FROM journal_lines l JOIN accounts a ON a.id=l.account_id WHERE a.code=? OR (? IN ('2100','2200') AND a.parent_id=(SELECT id FROM accounts WHERE code=?))",
        args: [code, code, code],
      )).first['n'] as num;

  Future<void> reconcileCashboxesForTest(int stationId) async {
    final boxes = await db.query(
      "SELECT id,COALESCE(NULLIF(ledger_account_code,''),'1000') code,current_balance FROM cashboxes WHERE station_id=? ORDER BY id",
      args: [stationId],
    );
    final codes = boxes.map((r) => '${r['code']}').toSet();
    final boxTotals = <String, int>{};
    for (final row in boxes) {
      final code = '${row['code']}';
      boxTotals[code] = (boxTotals[code] ?? 0) + (row['current_balance'] as num).round();
    }
    for (final code in codes) {
      final ledgerRows = await db.query(
        "SELECT COALESCE(SUM(jl.debit-jl.credit),0) balance FROM journal_entries je JOIN journal_lines jl ON jl.journal_entry_id=je.id JOIN accounts a ON a.id=jl.account_id WHERE je.station_id=? AND je.status='posted' AND a.code=?",
        args: [stationId, code],
      );
      final ledger = (ledgerRows.first['balance'] as num).round();
      final difference = ledger - (boxTotals[code] ?? 0);
      if (difference == 0) continue;
      final target = boxes.firstWhere((r) => '${r['code']}' == code);
      await db.update(
        'cashboxes',
        {'current_balance': (target['current_balance'] as num).round() + difference},
        'id=?',
        [target['id']],
      );
    }
  }

  Future<void> seedCashEquityForTest(int stationId, DateTime date, int amount) async {
    final rows = await db.query("SELECT code,id FROM accounts WHERE code IN ('1000','3000')");
    final accounts = {for (final r in rows) '${r['code']}': r['id']};
    final entry = await db.insert('journal_entries', {
      'station_id': stationId, 'date': date.toIso8601String(),
      'reference_type': 'test_cash_opening', 'description': 'رصيد نقدي متوازن للاختبار',
      'status': 'posted', 'created_at': DateTime.now().toIso8601String(),
    });
    await db.insert('journal_lines', {
      'journal_entry_id': entry, 'account_id': accounts['1000'],
      'debit': amount, 'credit': 0, 'memo': 'نقد اختبار',
    });
    await db.insert('journal_lines', {
      'journal_entry_id': entry, 'account_id': accounts['3000'],
      'debit': 0, 'credit': amount, 'memo': 'مقابل اختبار',
    });
    await db.update(
      'cashboxes', {'current_balance': await cashboxBalance(1) + amount}, 'id=?', [1],
    );
  }

  Future<List<Map<String, Object?>>> recordCashEvidenceForTest({
    required int stationId,
    required DateTime start,
    required DateTime endExclusive,
    required int userId,
    int difference = 0,
  }) async {
    final targets = await svc.cashReconciliationTargets(
      stationId: stationId, endExclusive: endExclusive,
    );
    return svc.recordCashReconciliations(
      stationId: stationId,
      start: start,
      endExclusive: endExclusive,
      userId: userId,
      entries: [
        for (final target in targets)
          {
            'account_code': target['account_code'],
            'actual_balance': (target['book_balance'] as num).round() + difference,
            'reference': target['source_type'] == 'cash_count'
                ? 'اختبار عدّ ${target['account_code']}'
                : 'TEST-STATEMENT-${target['account_code']}',
            'notes': 'بيانات اختبار تكامل',
          },
      ],
    );
  }


  test('السقاية السريعة تستخدم السعر اليدوي دون تغيير سعر المستفيد أو إعداد النظام', () async {
    final stationId = await svc.currentStationId();
    final settings = await svc.settings();
    final originalType = settings['system_type'] ?? 'diesel';
    final originalRate = settings['diesel_hourly_water_rate'] ?? '0';
    final now = DateTime.now();
    final beneficiaryId = await db.insert('beneficiaries', {
      'station_id': stationId,
      'name': 'اختبار السقاية السريعة',
      'custom_hourly_rate': 9000,
      'status': 'active',
      'created_at': now.toIso8601String(),
      'updated_at': now.toIso8601String(),
    });
    int? quickIrrigationId;
    try {
      await db.update('settings', {'value': 'diesel'}, 'key=?', ['system_type']);
      await db.update('settings', {'value': '600'}, 'key=?', ['diesel_hourly_water_rate']);
      final pumpId = int.parse((await svc.settings())['selected_pump_id']!);
      final start = DateTime(now.year, now.month, now.day);
      quickIrrigationId = await svc.recordIrrigation(
        stationId: stationId,
        pumpId: pumpId,
        beneficiaryId: beneficiaryId,
        start: start,
        end: start.add(const Duration(hours: 2)),
        actualRuntimeMinutes: 120,
        systemType: 'diesel',
        waterRate: 600,
        litersPerHour: 0,
        dieselPrice: 0,
        solarRate: 0,
        thirdRate: 0,
        cloudMinutes: 0,
        paidAmount: 0,
        isQuick: true,
        agreedHourlyRate: 500,
      );
      final row = (await db.query(
        'SELECT is_quick,agreed_hourly_rate_snapshot,total_amount,water_amount,beneficiary_price_mode_snapshot,beneficiary_price_value_snapshot FROM irrigations WHERE id=?',
        args: [quickIrrigationId],
      )).single;
      expect(row['is_quick'], 1);
      expect(row['agreed_hourly_rate_snapshot'], 500);
      expect(row['total_amount'], 1000);
      expect(row['water_amount'], 1000);
      expect(row['beneficiary_price_mode_snapshot'], 'station');
      expect(row['beneficiary_price_value_snapshot'], 0);
      expect((await svc.settings())['diesel_hourly_water_rate'], '600');
      final owner = (await db.query(
        'SELECT custom_hourly_rate FROM beneficiaries WHERE id=?',
        args: [beneficiaryId],
      )).single;
      expect(owner['custom_hourly_rate'], 9000);
    } finally {
      if (quickIrrigationId != null) {
        await svc.cancelIrrigation(quickIrrigationId, 1, 'تنظيف اختبار السقاية السريعة');
      }
      await db.update('settings', {'value': originalType}, 'key=?', ['system_type']);
      await db.update('settings', {'value': originalRate}, 'key=?', ['diesel_hourly_water_rate']);
    }
  });

  test('منع الشمس خارج ساعات التشغيل وإعفاء ديزل النوع الثالث', () async {
    final stationId = await svc.currentStationId();
    final settings = await svc.settings();
    final pumpId = int.parse(settings['selected_pump_id']!);
    final originalSystemType = settings['system_type'] ?? 'diesel';
    final originalHybridDieselRate = settings['hybrid_diesel_hourly_rate'] ?? '0';
    final now = DateTime.now();
    final beneficiaryId = await db.insert('beneficiaries', {
      'station_id': stationId,
      'name': 'اختبار قيد ساعات الشمس',
      'status': 'active',
      'created_at': now.toIso8601String(),
      'updated_at': now.toIso8601String(),
    });
    await db.update('settings', {'value': 'solar'}, 'key=?', ['system_type']);
    final before = (await db.query('SELECT COUNT(*) n FROM irrigations')).single['n'];
    await expectLater(
      svc.recordIrrigation(
        stationId: stationId,
        pumpId: pumpId,
        beneficiaryId: beneficiaryId,
        start: DateTime(now.year, now.month, now.day, 4),
        end: DateTime(now.year, now.month, now.day, 5),
        systemType: 'solar',
        waterRate: 0,
        litersPerHour: 0,
        dieselPrice: 0,
        solarRate: 0,
        thirdRate: 0,
        cloudMinutes: 0,
        paidAmount: 0,
      ),
      throwsA(isA<ArgumentError>().having((e) => e.message, 'message', contains('قبل بداية التشغيل'))),
    );
    expect((await db.query('SELECT COUNT(*) n FROM irrigations')).single['n'], before);

    await db.update('settings', {'value': 'equivalent_hybrid'}, 'key=?', ['system_type']);
    await db.update('settings', {'value': '1000'}, 'key=?', ['hybrid_diesel_hourly_rate']);
    final dieselIrrigationId = await svc.recordIrrigation(
      stationId: stationId,
      pumpId: pumpId,
      beneficiaryId: beneficiaryId,
      start: DateTime(now.year, now.month, now.day, 2),
      end: DateTime(now.year, now.month, now.day, 3),
      systemType: 'equivalent_hybrid',
      hybridSource: 'diesel',
      waterRate: 0,
      litersPerHour: 0,
      dieselPrice: 0,
      solarRate: 0,
      thirdRate: 0,
      cloudMinutes: 0,
      paidAmount: 0,
    );
    expect(
      (await db.query('SELECT status,hybrid_source FROM irrigations WHERE id=?', args: [dieselIrrigationId])).single,
      containsPair('hybrid_source', 'diesel'),
    );
    await svc.cancelIrrigation(dieselIrrigationId, 1, 'تنظيف اختبار ساعات الشمس');
    await db.update('settings', {'value': originalHybridDieselRate}, 'key=?', ['hybrid_diesel_hourly_rate']);
    await db.update('settings', {'value': originalSystemType}, 'key=?', ['system_type']);
  });

  test('مقاصة مديونية المستفيد تتم داخل حسابه وتفصل الدين السابق عن دين الفترة', () {
    int period(int opening, int movement) =>
        GlobalFinancialReportService.beneficiaryPeriodDebt(
          openingBalance: opening, periodMovement: movement,
        );
    int previous(int opening) =>
        GlobalFinancialReportService.beneficiaryPreviousDebt(opening);
    int movement({required int irrigation,required int collections,int manualDebt=0,int manualCredit=0,int dieselAdvance=0,int dieselDelivery=0,bool dieselCredit=false}) =>
        GlobalFinancialReportService.beneficiaryPeriodMovement(
          irrigation: irrigation, collections: collections,
          manualDebt: manualDebt, manualCredit: manualCredit,
          dieselAdvance: dieselAdvance, dieselDelivery: dieselDelivery,
          dieselCredit: dieselCredit,
        );

    // دين سابق 31,000 + صافي حركة الفترة 20,000 = 51,000.
    expect(previous(31000), 31000);
    expect(period(31000, 20000), 20000);
    expect(movement(irrigation: 25000, collections: 5000), 20000);
    expect(period(-10000, movement(irrigation: 25000, collections: 5000)), 10000);
    expect(movement(irrigation: 25000, collections: 5000, manualDebt: 3000, manualCredit: 1000), 22000);
    expect(movement(irrigation: 25000, collections: 5000, dieselAdvance: 2000, dieselDelivery: 4000, dieselCredit: true), 18000);
    expect(previous(31000) + period(31000, 20000), 51000);

    // رصيد دائن سابق 10,000 يخصم من حركة الفترة: 25,000 - قبض 5,000 - 10,000.
    expect(period(-10000, 20000), 10000);
    // الرصيد الدائن السابق يغطي كامل سقايات الفترة فلا ينشأ دين.
    expect(period(-31000, 25000), 0);
    // رصيد المستفيد الأول لا يُستخدم في تسوية حساب المستفيد الثاني.
    final partyOneDebt = period(-10000, 20000);
    final partyTwoDebt = period(0, 7000);
    expect(partyOneDebt + partyTwoDebt, 17000);
    expect(partyTwoDebt, 7000);
  });

  test('التقرير المالي العام يضم يوم النهاية ويظل للقراءة فقط ويحد قبض الدين السابق لكل مستفيد', () async {
    final stationId = await StationRepository(db).accounting.currentStationId();
    final reportDay = DateTime.now();
    final priorDay = reportDay.subtract(const Duration(days: 1));
    final beneficiaryId = await db.insert('beneficiaries', {
      'station_id': stationId, 'name': 'اختبار تقرير مالي عام',
      'opening_balance': 1000, 'carried_balance': 0, 'status': 'active',
      'created_at': priorDay.toIso8601String(), 'updated_at': priorDay.toIso8601String(),
    });
    Future<int> irrigation(DateTime date, int amount, {String type = 'solar', String? hybridSource, String status = 'posted'}) => db.insert('irrigations', {
      'station_id': stationId, 'pump_id': 1, 'beneficiary_id': beneficiaryId,
      'party_type': 'beneficiary', 'date': date.toIso8601String(),
      'start_datetime': date.toIso8601String(), 'end_datetime': date.add(const Duration(hours: 1)).toIso8601String(),
      'minutes': 60, 'system_type': type, 'hybrid_source': hybridSource, 'chargeable_minutes': 60,
      'total_amount': amount, 'paid_amount': 0, 'status': status,
      'created_at': date.toIso8601String(), 'updated_at': date.toIso8601String(),
    });
    await irrigation(priorDay, 5000);
    final inPeriodIrrigationId = await irrigation(reportDay, 3000);
    final cancelledIrrigationId = await irrigation(reportDay, 9000);
    await svc.cancelIrrigation(cancelledIrrigationId, 1, 'إلغاء سقاية ضمن اختبار التقرير');
    final pendingIrrigationId = await irrigation(reportDay, 7000, status: 'pending');
    await irrigation(reportDay, 1000, type: 'diesel');
    await irrigation(reportDay, 2000, type: 'equivalent_hybrid', hybridSource: 'solar');
    final expenseId = await db.insert('expenses', {
      'station_id': stationId, 'category': 'maintenance', 'title': 'مصروف محطة اختبار التقرير',
      'amount': 300, 'date': reportDay.toIso8601String(), 'status': 'posted',
      'expense_system_type': 'shared',
    });
    // Older station expense rows can have no station_id; safely scope them
    // through their cashbox's station ownership.
    await db.insert('expenses', {
      'category': 'maintenance', 'title': 'مصروف قديم بلا station_id',
      'amount': 200, 'date': reportDay.toIso8601String(), 'status': 'posted',
      'cashbox_id': 1, 'payment_method_id': 1, 'expense_system_type': 'shared',
    });
    final reportRepo = StationRepository(db);
    final reportWorkerId = await reportRepo.createWorker(
      name: 'عامل مستحقات التقرير العام', payType: 'hourly', hourlyRate: 1000,
    );
    final workerEntitlementsBefore = (await GlobalFinancialReportService(reportRepo)
        .load(from: reportDay, to: reportDay)).workerEntitlements;
    await svc.createWorkerAccrual(
      workerId: reportWorkerId, amount: 900, date: priorDay, memo: 'استحقاق خارج الفترة',
    );
    await svc.createWorkerAccrual(
      workerId: reportWorkerId, amount: 1800, date: reportDay, memo: 'استحقاق داخل الفترة',
    );
    // Verify the actual expense-save path writes station_id and that cancelled
    // station expenses are excluded from the global report total.
    final cashboxBalanceBeforeExpenses = await cashboxBalance(1);
    final savedExpenseId = await svc.addExpense(
      category: 'maintenance', title: 'مصروف محطة محفوظ فعليًا',
      amount: 450, date: reportDay, paymentMethodId: 1, cashboxId: 1,
    );
    final cancelledExpenseId = await svc.addExpense(
      category: 'maintenance', title: 'مصروف محطة ملغى للاختبار',
      amount: 125, date: reportDay, paymentMethodId: 1, cashboxId: 1,
    );
    await svc.cancelExpense(cancelledExpenseId, 1, 'إلغاء مصروف ضمن اختبار التقرير');
    final savedExpense = (await db.query(
      'SELECT station_id,status FROM expenses WHERE id=?', args: [savedExpenseId],
    )).single;
    expect(savedExpense['station_id'], stationId);
    expect(savedExpense['status'], 'posted');
    expect((await db.query(
      'SELECT status FROM expenses WHERE id=?', args: [cancelledExpenseId],
    )).single['status'], 'cancelled');
    // Legacy receipt fixture: old saves did not stamp station_id.
    final paymentId = await db.insert('payments', {
      'beneficiary_id': beneficiaryId, 'amount': 2500,
      'date': reportDay.toIso8601String(), 'payment_method_id': 1, 'cashbox_id': 1,
      'status': 'posted',
    });
    expect((await db.query('SELECT station_id FROM payments WHERE id=?', args: [paymentId])).single['station_id'], isNull);
    // Exercise the real receipt-save path twice. The second receipt is cancelled
    // and must no longer contribute to the report total.
    final cashboxBalanceBeforeReceipts = await cashboxBalance(1);
    final savedReceiptId = await svc.receivePayment(
      beneficiaryId: beneficiaryId, amount: 700, paymentMethodId: 1, cashboxId: 1,
    );
    final cancelledReceiptId = await svc.receivePayment(
      beneficiaryId: beneficiaryId, amount: 800, paymentMethodId: 1, cashboxId: 1,
    );
    await svc.cancelPayment(cancelledReceiptId, 1, 'إلغاء قبض ضمن اختبار التقرير');
    final savedReceipt = (await db.query(
      'SELECT station_id,status FROM payments WHERE id=?', args: [savedReceiptId],
    )).single;
    expect(savedReceipt['station_id'], stationId);
    expect(savedReceipt['status'], 'posted');
    expect((await db.query(
      'SELECT status FROM payments WHERE id=?', args: [cancelledReceiptId],
    )).single['status'], 'cancelled');
    // Exercise partner withdrawals through the real payment path. A cancelled withdrawal must not appear.
    final reportPartnerId = await reportRepo.createPartner(
      name: 'شريك اختبار سحبيات التقرير', mode: 'shares', shares: 1, opening: 1000,
    );
    final savedPartnerWithdrawalId = await svc.payPartner(
      partnerId: reportPartnerId, amount: 200, paymentMethodId: 1, cashboxId: 1,
    );
    final cancelledPartnerWithdrawalId = await svc.payPartner(
      partnerId: reportPartnerId, amount: 25, paymentMethodId: 1, cashboxId: 1,
    );
    await svc.cancelPayment(cancelledPartnerWithdrawalId, 1, 'إلغاء سحب شريك ضمن اختبار التقرير');
    expect((await db.query('SELECT status FROM payments WHERE id=?', args: [savedPartnerWithdrawalId])).single['status'], 'posted');
    expect((await db.query('SELECT status FROM payments WHERE id=?', args: [cancelledPartnerWithdrawalId])).single['status'], 'cancelled');
    final irrigationCountBefore = (await db.query('SELECT COUNT(*) n FROM irrigations')).single['n'];
    final paymentCountBefore = (await db.query('SELECT COUNT(*) n FROM payments')).single['n'];
    final journalCountBefore = (await db.query('SELECT COUNT(*) n FROM journal_entries')).single['n'];
    final expenseCountBefore = (await db.query('SELECT COUNT(*) n FROM expenses')).single['n'];
    try {
      final report = await GlobalFinancialReportService(StationRepository(db)).load(from: reportDay, to: reportDay);
      final party = report.beneficiaries.singleWhere((r) => r['id'] == beneficiaryId);
      expect(party['irrigation_total'], 6000); // all three system types and inclusive end date
      expect(party['collections'], 3200); // multiple real receipts included; cancelled receipt excluded
      expect(party['closing_balance'], 8800); // opening + prior + all current irrigations - posted receipts
      expect(party['opening_balance'], 6000); // opening + prior activity, before this period
      expect(party['period_movement'], 2800); // current irrigations less posted receipts
      expect(report.previousDebtCollected, 3200); // capped by debt before period
      expect(report.revenue, 6000);
      expect(report.collections, 3200);
      expect(report.expenses, 950); // includes the legacy NULL-station expense safely scoped by cashbox
      expect(report.workerEntitlements - workerEntitlementsBefore, 1800); // only the in-period accrual is added
      expect(report.net, 2250); // partner withdrawals must not reduce station net a second time
      expect(report.partnerWithdrawals, greaterThanOrEqualTo(200));
      final partnerReportRow = report.partners.singleWhere((r) => r['id'] == reportPartnerId);
      expect(partnerReportRow['withdrawals'], 200); // cancelled 75 is excluded
      expect(partnerReportRow['closing_balance'], 800); // opening 1000 less posted withdrawal 200
      expect(report.receivable, greaterThanOrEqualTo(8800));
      expect((await db.query('SELECT COUNT(*) n FROM irrigations')).single['n'], irrigationCountBefore);
      expect((await db.query('SELECT COUNT(*) n FROM payments')).single['n'], paymentCountBefore);
      expect((await db.query('SELECT COUNT(*) n FROM journal_entries')).single['n'], journalCountBefore);
      expect((await db.query('SELECT COUNT(*) n FROM expenses')).single['n'], expenseCountBefore);
      expect((await db.query('SELECT id FROM irrigations WHERE id=?', args: [inPeriodIrrigationId])).length, 1);
    } finally {
      await db.transaction((tx) async {
        final expenseEntries = await tx.query(
          'journal_entries',
          columns: ['id'],
          where: "reference_type='expense' AND reference_id IN (?,?)",
          whereArgs: [savedExpenseId, cancelledExpenseId],
        );
        final allExpenseEntries = <Map<String, Object?>>[...expenseEntries];
        allExpenseEntries.addAll(await tx.query(
          'journal_entries',
          where: "reference_type='reversal' AND reference_id IN (SELECT id FROM journal_entries WHERE reference_type='expense' AND reference_id IN (?,?))",
          whereArgs: [savedExpenseId, cancelledExpenseId],
        ));
        for (final entry in allExpenseEntries) {
          await tx.delete('journal_lines', where: 'journal_entry_id=?', whereArgs: [entry['id']]);
          await tx.delete('journal_entries', where: 'id=?', whereArgs: [entry['id']]);
        }
        await tx.delete('expenses', where: 'id=?', whereArgs: [savedExpenseId]);
        await tx.delete('expenses', where: 'id=?', whereArgs: [expenseId]);
        await tx.delete('expenses', where: 'id=?', whereArgs: [cancelledExpenseId]);
        await tx.update(
          'cashboxes',
          {'current_balance': cashboxBalanceBeforeExpenses},
          where: 'id=?',
          whereArgs: [1],
        );
      });
      await db.delete('irrigations', 'id=?', [cancelledIrrigationId]);
      await db.delete('irrigations', 'id=?', [pendingIrrigationId]);
      await db.delete('payments', 'id=?', [paymentId]);
      await db.transaction((tx) async {
        final entries = await tx.query(
          'journal_entries',
          columns: ['id'],
          where: "((reference_type='payment' AND reference_id IN (?,?)) OR (reference_type='reversal' AND reference_id IN (SELECT id FROM journal_entries WHERE reference_type='payment' AND reference_id IN (?,?))))",
          whereArgs: [savedReceiptId, cancelledReceiptId, savedReceiptId, cancelledReceiptId],
        );
        for (final entry in entries) {
          await tx.delete(
            'journal_lines',
            where: 'journal_entry_id=?',
            whereArgs: [entry['id']],
          );
          await tx.delete(
            'journal_entries',
            where: 'id=?',
            whereArgs: [entry['id']],
          );
        }
        await tx.delete('payments', where: 'id=?', whereArgs: [savedReceiptId]);
        await tx.delete('payments', where: 'id=?', whereArgs: [cancelledReceiptId]);
        await tx.update(
          'cashboxes',
          {'current_balance': cashboxBalanceBeforeReceipts},
          where: 'id=?',
          whereArgs: [1],
        );
      });
      await db.transaction((tx) async {
        final workerEntries = await tx.rawQuery(
          'SELECT DISTINCT je.id FROM journal_entries je JOIN journal_lines jl ON jl.journal_entry_id=je.id WHERE jl.worker_id=?',
          [reportWorkerId],
        );
        for (final entry in workerEntries) {
          await tx.delete('journal_lines', where: 'journal_entry_id=?', whereArgs: [entry['id']]);
          await tx.delete('journal_entries', where: 'id=?', whereArgs: [entry['id']]);
        }
        await tx.delete('worker_transactions', where: 'worker_id=?', whereArgs: [reportWorkerId]);
        final workerAccount = await tx.query('accounts', columns: ['id'], where: 'code=?', whereArgs: ['2100.W$reportWorkerId']);
        if (workerAccount.isNotEmpty) {
          await tx.delete('accounts', where: 'id=?', whereArgs: [workerAccount.single['id']]);
        }
        await tx.delete('workers', where: 'id=?', whereArgs: [reportWorkerId]);
      });
      await db.delete('expenses', 'id=?', [expenseId]);
      await db.transaction((tx) async {
        final accountRows = await tx.query('accounts', columns: ['id'], where: 'code=?', whereArgs: ['2200.P$reportPartnerId']);
        final partnerAccountId = accountRows.isEmpty ? -1 : (accountRows.single['id'] as num).toInt();
        final partnerEntries = await tx.rawQuery(
          'SELECT DISTINCT je.id FROM journal_entries je JOIN journal_lines jl ON jl.journal_entry_id=je.id WHERE jl.partner_id=? OR jl.account_id=?',
          [reportPartnerId, partnerAccountId],
        );
        for (final entry in partnerEntries) {
          await tx.delete('journal_lines', where: 'journal_entry_id=?', whereArgs: [entry['id']]);
          await tx.delete('journal_entries', where: 'id=?', whereArgs: [entry['id']]);
        }
        await tx.delete('partner_transactions', where: 'partner_id=?', whereArgs: [reportPartnerId]);
        await tx.delete('payments', where: 'partner_id=?', whereArgs: [reportPartnerId]);
        if (partnerAccountId > 0) {
          await tx.delete('accounts', where: 'id=?', whereArgs: [partnerAccountId]);
        }
        await tx.delete('partners', where: 'id=?', whereArgs: [reportPartnerId]);
        await tx.update('cashboxes', {'current_balance': cashboxBalanceBeforeExpenses}, where: 'id=?', whereArgs: [1]);
      });
      await db.transaction((tx) async {
        // Remove every dependent row created for this temporary beneficiary
        // before deleting the parent; foreign keys are enabled in this suite.
        await tx.delete('beneficiary_manual_debts', where: 'beneficiary_id=?', whereArgs: [beneficiaryId]);
        await tx.delete('beneficiary_sessions', where: 'beneficiary_id=?', whereArgs: [beneficiaryId]);
        await tx.delete('beneficiary_auth_codes', where: 'beneficiary_id=?', whereArgs: [beneficiaryId]);
        await tx.delete('notifications', where: 'beneficiary_id=?', whereArgs: [beneficiaryId]);
        await tx.delete('diesel_movements', where: 'beneficiary_id=?', whereArgs: [beneficiaryId]);
        await tx.delete('payments', where: 'beneficiary_id=?', whereArgs: [beneficiaryId]);
        await tx.delete('expenses', where: 'beneficiary_id=?', whereArgs: [beneficiaryId]);
        await tx.delete('irrigations', where: 'beneficiary_id=?', whereArgs: [beneficiaryId]);
        await tx.delete('irrigation_sessions', where: 'beneficiary_id=?', whereArgs: [beneficiaryId]);
        await tx.delete('queue_entries', where: 'beneficiary_id=?', whereArgs: [beneficiaryId]);
        await tx.delete('booking_requests', where: 'beneficiary_id=?', whereArgs: [beneficiaryId]);
        final beneficiaryEntries = await tx.rawQuery(
          'SELECT DISTINCT je.id FROM journal_entries je JOIN journal_lines jl ON jl.journal_entry_id=je.id WHERE jl.beneficiary_id=?',
          [beneficiaryId],
        );
        for (final entry in beneficiaryEntries) {
          await tx.delete('journal_lines', where: 'journal_entry_id=?', whereArgs: [entry['id']]);
          await tx.delete('journal_entries', where: 'id=?', whereArgs: [entry['id']]);
        }
        await tx.delete('beneficiaries', where: 'id=?', whereArgs: [beneficiaryId]);
      });
    }
  });

  test('دفع راتب لعامل ينقص الصندوق ويقيّد مدين المستحقات / دائن الصندوق', () async {
    final w = await db.insert('workers', {
      'name': 'عامل',
      'pay_type': 'fixed',
    });
    await db.transaction((tx) => tx.rawUpdate('UPDATE cashboxes SET current_balance=100000 WHERE id=1'));
    final before = await cashboxBalance(1);
    await svc.payWorker(
      workerId: w, amount: 1000, paymentMethodId: 1, cashboxId: 1,
    );
    expect(await cashboxBalance(1), before - 1000);
    expect(await accountNet('2100'), 1000); // مدين المستحقات
  });

  test('مصروف العمال العام مرفوض لتجنب ازدواج الاستحقاق مع كشف العامل', () async {
    await expectLater(
      svc.addExpense(
        category: 'workers',
        title: 'راتب مسجل كمصروف عام',
        amount: 500,
        date: DateTime(2026, 4, 1),
        paymentMethodId: 1,
        cashboxId: 1,
      ),
      throwsA(isA<ArgumentError>()),
    );
  });

  test('دفع استحقاق العامل لا يسجل مصروفًا ثانيًا', () async {
    final worker = await db.insert('workers', {
      'name': 'عامل فصل الاستحقاق والدفع',
      'pay_type': 'fixed',
    });
    await db.update('cashboxes', {'current_balance': 100000}, 'id=?', [1]);
    final cashBefore = await cashboxBalance(1);
    final expenseBefore = await accountNet('5000');
    await svc.createWorkerAccrual(
      workerId: worker,
      amount: 1000,
      date: DateTime(2026, 3, 1),
    );
    final expenseAfterAccrual = await accountNet('5000');
    expect(expenseAfterAccrual, expenseBefore + 1000);
    expect((await svc.workerBalance(worker))['balance'], 1000);
    await svc.payWorker(
      workerId: worker,
      amount: 400,
      paymentMethodId: 1,
      cashboxId: 1,
    );
    expect(await cashboxBalance(1), cashBefore - 400);
    expect(await accountNet('5000'), expenseAfterAccrual);
    expect((await svc.workerBalance(worker))['balance'], 600);
  });

  test('تاريخ القيد هو تاريخ المصروف لا لحظة الحفظ', () async {
    final d = DateTime(2026, 3, 5, 10);
    final id = await svc.addExpense(
      category: 'maintenance', title: 't', amount: 100, date: d,
      paymentMethodId: 1, cashboxId: 1,
    );
    final r = await db.query(
      "SELECT date FROM journal_entries WHERE reference_type='expense' AND reference_id=?",
      args: [id],
    );
    expect((r.first['date'] as String).startsWith('2026-03-05'), isTrue);
  });

  test('إلغاء مصروف: يعيد الصندوق ويعكس القيد ولا يتعلق', () async {
    final before = await cashboxBalance(1);
    final id = await svc.addExpense(
      category: 'maintenance', title: 'x', amount: 250, date: DateTime.now(),
      paymentMethodId: 1, cashboxId: 1,
    );
    expect(await cashboxBalance(1), before - 250);
    await svc.cancelExpense(id, 1, 'خطأ إدخال').timeout(const Duration(seconds: 10));
    expect(await cashboxBalance(1), before);
    final rev = await db.query("SELECT COUNT(*) c FROM journal_entries WHERE reference_type='reversal'");
    expect((rev.first['c'] as num) >= 1, isTrue);
  });

  test('ترحيل الراتب الشهري idempotent ويحفظ قيمة الراتب وقت الاستحقاق', () async {
    final repo = StationRepository(db);
    final worker = await repo.createWorker(
      name: 'عامل راتب شهري snapshot',
      payType: 'fixed',
      fixedSalary: 1200,
    );
    final month = DateTime(2040, 5, 1);
    await svc.accrueMonthlySalaries(month: month);
    final first = await db.query(
      "SELECT amount,rate_snapshot,reference_id FROM worker_transactions WHERE worker_id=? AND reference_type='monthly_salary' AND reference_id=?",
      args: [worker, 204005],
    );
    expect(first.length, 1);
    expect(first.single['amount'], 1200);
    expect(first.single['rate_snapshot'], 1200);
    await repo.updateWorker(worker, {'fixed_salary': 1900}, null);
    await svc.accrueMonthlySalaries(month: month);
    final second = await db.query(
      "SELECT amount,rate_snapshot FROM worker_transactions WHERE worker_id=? AND reference_type='monthly_salary' AND reference_id=?",
      args: [worker, 204005],
    );
    expect(second.length, 1);
    expect(second.single['amount'], 1200);
    expect(second.single['rate_snapshot'], 1200);
  });

  test('حركة ديزل (تسليم) لا تتعلق ويُقيَّد جانبها المحاسبي', () async {
    await svc
        .addDieselMovement(
          kind: 'receipt', liters: 100, unitPrice: 100, date: DateTime.now(), cashboxId: 1,
        )
        .timeout(const Duration(seconds: 10));
    expect(await svc.dieselStock(), greaterThanOrEqualTo(100));
  });
  test('تحويل بين صندوق نقدي وبنكي: قيد على حسابي الصندوقين الصحيحين', () async {
    await db.transaction((tx) => tx.rawUpdate('UPDATE cashboxes SET current_balance=50000 WHERE id=1'));
    final cashBefore = await accountNet('1000');
    final bankBefore = await accountNet('1100');
    // يفترض وجود صندوق ثانٍ مرتبط بطريقة دفع بنكية في بيانات البذر؛ وإلا تُتخطى.
    final boxes = await db.query('SELECT id FROM cashboxes ORDER BY id');
    if (boxes.length < 2) return;
    final other = boxes[1]['id'] as int;
    await svc.transferCash(from: 1, to: other, amount: 1000, date: DateTime.now());
    expect((await accountNet('1000')) - cashBefore, -1000);
    expect((await accountNet('1100')) - bankBefore, 1000);
  });

  test('التحويل إلى نفس الصندوق مرفوض', () async {
    expect(
      () => svc.transferCash(from: 1, to: 1, amount: 10, date: DateTime.now()),
      throwsA(isA<ArgumentError>()),
    );
  });

  test('يسمح بالصرف والمصروف وشراء الديزل عندما يصبح الصندوق سالبًا', () async {
    final originalBalance = await cashboxBalance(1);
    final repo = StationRepository(db);
    final worker = await repo.createWorker(name: 'عامل اختبار الصندوق السالب', payType: 'fixed');
    final partner = await repo.createPartner(name: 'شريك اختبار الصندوق السالب', mode: 'shares', shares: 1);
    final ledgerBefore = await accountNet('1000');
    await db.update('cashboxes', {'current_balance': 0}, 'id=?', [1]);
    try {
      await svc.payWorker(workerId: worker, amount: 1, paymentMethodId: 1, cashboxId: 1);
      expect(await cashboxBalance(1), -1);
      await svc.payPartner(partnerId: partner, amount: 1, paymentMethodId: 1, cashboxId: 1);
      expect(await cashboxBalance(1), -2);
      await svc.addExpense(
        category: 'maintenance',
        title: 'مصروف مع صندوق سالب',
        amount: 1,
        date: DateTime.now(),
        paymentMethodId: 1,
        cashboxId: 1,
      );
      expect(await cashboxBalance(1), -3);
      await svc.addDieselMovement(
        kind: 'receipt',
        liters: 1,
        unitPrice: 1,
        date: DateTime.now(),
        cashboxId: 1,
      );
      expect(await cashboxBalance(1), -4);
      expect(await accountNet('1000'), ledgerBefore - 4);
    } finally {
      await db.update('cashboxes', {'current_balance': originalBalance}, 'id=?', [1]);
    }
  });

  test('الدين السابق للعامل يدعم الاتجاهين دون حركة صندوق', () async {
    final repo = StationRepository(db);
    final worker = await repo.createWorker(
      name: 'عامل دين سابق بالاتجاهين',
      payType: 'fixed',
    );
    final cashBefore = await cashboxBalance(1);
    final date = DateTime.now();
    await svc.addPreviousPartyDebt(
      partyType: 'worker',
      partyId: worker,
      amount: 50000,
      date: date,
      notes: 'دين سابق على العامل',
      partyOwesStation: true,
    );
    expect((await svc.workerBalance(worker))['balance'], -50000);
    await svc.addPreviousPartyDebt(
      partyType: 'worker',
      partyId: worker,
      amount: 12000,
      date: date,
      notes: 'مستحق سابق للعامل',
      partyOwesStation: false,
    );
    expect((await svc.workerBalance(worker))['balance'], -38000);
    expect(await cashboxBalance(1), cashBefore);
    final txs = await db.query(
      "SELECT type,amount FROM worker_transactions WHERE worker_id=? AND reference_type='previous_debt' ORDER BY id",
      args: [worker],
    );
    expect(txs.map((x) => x['type']).toList(),
        ['previous_receivable', 'opening_balance']);
    expect(txs.map((x) => x['amount']).toList(), [50000, 12000]);
  });

  test('الدين النقدي السابق للشريك يدعم الاتجاهين دون حركة صندوق', () async {
    final repo = StationRepository(db);
    final partner = await repo.createPartner(
      name: 'شريك دين سابق بالاتجاهين',
      mode: 'shares',
      shares: 1,
    );
    final cashBefore = await cashboxBalance(1);
    final date = DateTime.now();

    await svc.addPreviousPartyDebt(
      partyType: 'partner',
      partyId: partner,
      amount: 50000,
      date: date,
      notes: 'دين سابق على الشريك للمحطة',
      partyOwesStation: true,
    );
    expect((await svc.partnerBalance(partner))['balance'], -50000);

    await svc.addPreviousPartyDebt(
      partyType: 'partner',
      partyId: partner,
      amount: 12000,
      date: date,
      notes: 'مستحق سابق للشريك على المحطة',
      partyOwesStation: false,
    );
    expect((await svc.partnerBalance(partner))['balance'], -38000);
    expect(await cashboxBalance(1), cashBefore);

    final txs = await db.query(
      "SELECT type,amount FROM partner_transactions WHERE partner_id=? AND reference_type='previous_debt' ORDER BY id",
      args: [partner],
    );
    expect(txs.map((x) => x['type']).toList(),
        ['previous_receivable', 'opening_balance']);
    expect(txs.map((x) => x['amount']).toList(), [50000, 12000]);

    final gl = await db.rawQuery(
      "SELECT COALESCE(SUM(credit)-SUM(debit),0) balance FROM journal_lines WHERE partner_id=?",
      [partner],
    );
    expect((gl.single['balance'] as num).round(), -38000);
  });

  test('أرصدة الأطراف المنشأة عبر المستودع تظهر في الأستاذ والكشف', () async {
    final repo = StationRepository(db);
    final w = await repo.createWorker(name: 'عامل برصيد افتتاحي', payType: 'fixed', opening: 1200);
    final p = await repo.createPartner(name: 'شريك برصيد افتتاحي', mode: 'shares', shares: 1, opening: 700);
    expect((await svc.workerBalance(w))['balance'], 1200);
    expect((await svc.partnerBalance(p))['balance'], 700);
    final workerRow = (await repo.workers()).singleWhere((row) => row['id'] == w);
    final partnerRow = (await repo.partners()).singleWhere((row) => row['id'] == p);
    expect(workerRow['balance'], 1200);
    expect(partnerRow['balance'], 700);
  });

  // ---------- توحيد قيود العامل/الشريك مع كشوفهم ----------
  Future<void> useSolar6000() async {
    for (final e in {'system_type': 'solar', 'solar_hourly_rate': '6000'}.entries) {
      await db.update('settings', {'value': e.value}, 'key=?', [e.key]);
    }
  }

  Future<int> glPayable(String code, String col, int id) async => ((await db.query(
        "SELECT COALESCE(SUM(l.credit)-SUM(l.debit),0) n FROM journal_lines l JOIN accounts a ON a.id=l.account_id WHERE (a.code=? OR (? IN ('2100','2200') AND a.parent_id=(SELECT id FROM accounts WHERE code=?))) AND l.$col=?",
        args: [code, code, code, id],
      )).first['n'] as num).round();

  Future<int> irrigationFor({int? workerId, int? partnerId, required DateTime start}) =>
      svc.recordIrrigation(
        stationId: 1,
        pumpId: 1,
        workerId: workerId,
        partnerId: partnerId,
        partyType: workerId != null ? 'worker' : 'partner',
        start: start,
        end: start.add(const Duration(hours: 1)),
        systemType: 'solar',
        waterRate: 0,
        litersPerHour: 0,
        dieselPrice: 0,
        solarRate: 0,
        thirdRate: 0,
        cloudMinutes: 0,
        paidAmount: 0,
      );

  test('تعديل السقاية يعيد احتساب أجور العمال وحصص الشركاء دون مضاعفة الرصيد التراكمي', () async {
    await useSolar6000();
    await db.update('workers', {'active': 0}, 'id>?', [0]);
    await db.update('partners', {'active': 0}, 'id>?', [0]);

    final start = DateTime(2044, 3, 4, 8);
    final beneficiary = await db.insert('beneficiaries', {
      'name': 'مستفيد اختبار إعادة توزيع السقاية',
      'created_at': start.toIso8601String(),
      'updated_at': start.toIso8601String(),
    });
    final worker = await db.insert('workers', {
      'name': 'عامل اختبار إعادة الاحتساب',
      'pay_type': 'hourly',
      'hourly_rate': 700,
      'active': 1,
    });
    final p1 = await db.insert('partners', {
      'name': 'شريك اختبار إعادة الاحتساب أ',
      'ownership_mode': 'shares',
      'shares_count': 1,
      'active': 1,
      'entitlement_start_date': start.toIso8601String(),
    });
    final p2 = await db.insert('partners', {
      'name': 'شريك اختبار إعادة الاحتساب ب',
      'ownership_mode': 'shares',
      'shares_count': 1,
      'active': 1,
      'entitlement_start_date': start.toIso8601String(),
    });

    final id = await svc.recordIrrigation(
      stationId: 1,
      pumpId: 1,
      beneficiaryId: beneficiary,
      operatorWorkerId: worker,
      start: start,
      end: start.add(const Duration(hours: 1)),
      systemType: 'solar',
      waterRate: 0,
      litersPerHour: 0,
      dieselPrice: 0,
      solarRate: 0,
      thirdRate: 0,
      cloudMinutes: 0,
      paidAmount: 0,
    );

    // قبل التعديل: 6,000 إيراد، 700 للعامل، و2,650 لكل شريك.
    expect(await glPayable('2100', 'worker_id', worker), 700);
    expect(await glPayable('2200', 'partner_id', p1), 2650);
    expect(await glPayable('2200', 'partner_id', p2), 2650);
    expect((await svc.workerBalance(worker))['balance'], 700);
    expect((await svc.partnerBalance(p1))['balance'], 2650);
    expect((await svc.partnerBalance(p2))['balance'], 2650);

    await svc.updateIrrigationBasic(
      id: id,
      start: start,
      end: start.add(const Duration(hours: 2)),
      userId: 1,
    );

    // بعد التعديل: 12,000 إيراد، 1,400 للعامل، و5,300 لكل شريك.
    // يجب أن يكون الرصيد النهائي مساويًا للاستحقاق الجديد، لا القديم + الجديد.
    expect(await glPayable('2100', 'worker_id', worker), 1400);
    expect(await glPayable('2200', 'partner_id', p1), 5300);
    expect(await glPayable('2200', 'partner_id', p2), 5300);
    expect((await svc.workerBalance(worker))['balance'], 1400);
    expect((await svc.partnerBalance(p1))['balance'], 5300);
    expect((await svc.partnerBalance(p2))['balance'], 5300);

    final workerRows = await db.query(
      "SELECT type,amount,reference_type,reference_id FROM worker_transactions WHERE worker_id=? AND ((reference_type='irrigation' AND reference_id=?) OR (reference_type='irrigation_edit' AND reference_id IN (SELECT id FROM worker_transactions WHERE worker_id=? AND reference_type='irrigation' AND reference_id=?))) ORDER BY id",
      args: [worker, id, worker, id],
    );
    expect(workerRows.where((r) => r['type'] == 'irrigation').length, 2);
    expect(workerRows.where((r) => r['type'] == 'irrigation_reversal').length, 1);
    // يحتفظ السجل التاريخي بالاستحقاق القديم (700) والجديد (1,400).
    // لا تُجمع هذه الصفوف وحدها كرصيد؛ صف العكس المنفصل يلغي القديم محاسبيًا.
    expect(workerRows.where((r) => r['type'] == 'irrigation').fold<int>(
      0, (sum, row) => sum + (row['amount'] as num).round(),
    ), 2100);

    for (final partnerId in [p1, p2]) {
      final partnerRows = await db.query(
        "SELECT type,amount,reference_type,reference_id FROM partner_transactions WHERE partner_id=? AND reference_type IN ('irrigation_profit','irrigation_edit') AND reference_id IN (?, (SELECT id FROM partner_transactions WHERE partner_id=? AND reference_type='irrigation_profit' AND reference_id=? LIMIT 1)) ORDER BY id",
        args: [partnerId, id, partnerId, id],
      );
      expect(partnerRows.where((r) => r['type'] == 'share_accrual').length, 2);
      expect(partnerRows.where((r) => r['type'] == 'irrigation_reversal').length, 1);
    }

    final audit = await StationRepository(db).auditIrrigationRevenue(
      from: DateTime(2044, 3, 4),
      to: DateTime(2044, 3, 4),
    );
    expect(audit['irrigation_total'], 12000);
    expect(audit['ledger_revenue_total'], 12000);
    expect(audit['difference'], 0);
  });

  test('تعديل وقت السقاية يعيد احتساب المدة والقيمة وقيد الإيراد', () async {
    await useSolar6000();
    await db.update('workers', {'active': 0}, 'id>?', [0]);
    await db.update('partners', {'active': 0}, 'id>?', [0]);
    final partner = await StationRepository(db).createPartner(
      name: 'شريك اختبار تعديل السقاية',
      mode: 'shares',
      shares: 1,
    );
    await db.update('partners', {'active': 0}, 'id=?', [partner]);

    final start = DateTime(2044, 3, 2, 8);
    final irrigationId = await irrigationFor(partnerId: partner, start: start);
    final updatedTotal = await svc.updateIrrigationBasic(
      id: irrigationId,
      start: start,
      end: start.add(const Duration(hours: 2)),
      userId: 1,
    );

    final updated = (await db.query(
      'SELECT minutes,total_amount,start_datetime,end_datetime,status FROM irrigations WHERE id=?',
      args: [irrigationId],
    )).single;
    expect(updated['status'], 'posted');
    expect(updated['minutes'], 120);
    expect(updated['total_amount'], 12000);
    expect(updatedTotal, 12000);
    final audit = await StationRepository(db).auditIrrigationRevenue(
      from: DateTime(2044, 3, 2),
      to: DateTime(2044, 3, 2),
    );
    expect(audit['irrigation_total'], 12000);
    expect(audit['ledger_revenue_total'], 12000);
    expect(audit['difference'], 0);
  });

  test('تدقيق الإيرادات يكشف اختلاف قيمة السقاية عن قيد الأستاذ', () async {
    await useSolar6000();
    await db.update('workers', {'active': 0}, 'id>?', [0]);
    await db.update('partners', {'active': 0}, 'id>?', [0]);
    final date = DateTime(2042, 2, 3, 8);
    final irrigationId = await irrigationFor(
      partnerId: await db.insert('partners', {
        'name': 'شريك تدقيق الإيراد',
        'ownership_mode': 'shares',
        'shares_count': 1,
        'active': 1,
      }),
      start: date,
    );
    final before = await StationRepository(db).auditIrrigationRevenue(
      from: DateTime(2042, 2, 3),
      to: DateTime(2042, 2, 3),
    );
    expect(before['irrigation_total'], 6000);
    expect(before['ledger_revenue_total'], 6000);
    expect((before['mismatched_irrigations'] as List).isEmpty, isTrue);

    await (await db.db).rawUpdate(
      """UPDATE journal_lines SET credit=5000
         WHERE journal_entry_id=(
           SELECT id FROM journal_entries
           WHERE reference_type='irrigation' AND reference_id=? AND status='posted'
           ORDER BY id DESC LIMIT 1
         ) AND account_id=(SELECT id FROM accounts WHERE code='4000')""",
      [irrigationId],
    );
    final after = await StationRepository(db).auditIrrigationRevenue(
      from: DateTime(2042, 2, 3),
      to: DateTime(2042, 2, 3),
    );
    expect(after['difference'], 1000);
    expect((after['mismatched_irrigations'] as List).length, 1);
    expect((after['mismatched_irrigations'] as List).single['irrigation_id'], irrigationId);
  });

  test('تقرير السقايات يشمل كامل اليوم المحدد ولا يخلط اليوم التالي', () async {
    final day = DateTime(2043, 6, 12);
    final beneficiaryId = await db.insert('beneficiaries', {
      'name': 'فلتر',
      'created_at': day.toIso8601String(),
      'updated_at': day.toIso8601String(),
    });
    Future<int> insertReportFixture(DateTime start) => db.insert('irrigations', {
      'station_id': 1,
      'pump_id': 1,
      'beneficiary_id': beneficiaryId,
      'party_type': 'beneficiary',
      'date': '${start.year.toString().padLeft(4, '0')}-${start.month.toString().padLeft(2, '0')}-${start.day.toString().padLeft(2, '0')}',
      'start_datetime': start.toIso8601String(),
      'end_datetime': start.add(const Duration(hours: 1)).toIso8601String(),
      'minutes': 60,
      'system_type': 'solar',
      'chargeable_minutes': 60,
      'total_amount': 6000,
      'paid_amount': 0,
      'status': 'posted',
      'created_at': day.toIso8601String(),
      'updated_at': day.toIso8601String(),
    });
    final sameDayId = await insertReportFixture(day.add(const Duration(hours: 8)));
    final nextDayId = await insertReportFixture(day.add(const Duration(days: 1, hours: 8)));
    final rows = await StationRepository(db).report(
      'irrigations',
      from: day,
      to: day,
      systemType: 'solar',
    );
    final ids = rows.map((r) => (r['irrigation_id'] as num).toInt()).toSet();
    expect(ids, contains(sameDayId));
    expect(ids, isNot(contains(nextDayId)));
    final pdf = await ReportService(StationRepository(db)).pdf(
      'irrigations', from: day, to: day, systemType: 'solar',
    );
    expect(pdf, isNotEmpty);
    final reportRun = await db.query(
      "SELECT row_count FROM report_runs WHERE report_key='irrigations' ORDER BY id DESC LIMIT 1",
    );
    expect((reportRun.single['row_count'] as num).toInt(), 1);
    await db.delete('irrigations', 'id IN (?,?)', [sameDayId, nextDayId]);
    await db.delete('beneficiaries', 'id=?', [beneficiaryId]);
  });

  test('السقاية تخصم أجر العامل أولاً ثم توزع الصافي على الشركاء', () async {
    await db.update('settings', {'value': 'solar'}, 'key=?', ['system_type']);
    await db.update('settings', {'value': '5000'}, 'key=?', ['solar_hourly_rate']);
    await db.update('partners', {'active': 0}, 'id>?', [0]);
    final now = DateTime(2027, 1, 5, 8);
    final b = await db.insert('beneficiaries', {
      'name': 'مستفيد اختبار الخصم',
      'created_at': now.toIso8601String(),
      'updated_at': now.toIso8601String(),
    });
    final w = await db.insert('workers', {
      'name': 'عامل بالساعة 700',
      'pay_type': 'hourly',
      'hourly_rate': 700,
    });
    final p1 = await db.insert('partners', {
      'name': 'شريك خمسة أسهم',
      'ownership_mode': 'shares',
      'shares_count': 5,
      'active': 1,
    });
    final p2 = await db.insert('partners', {
      'name': 'شريك ثلاثة أسهم',
      'ownership_mode': 'shares',
      'shares_count': 3,
      'active': 1,
    });
    final irrigationId = await svc.recordIrrigation(
      stationId: 1,
      pumpId: 1,
      beneficiaryId: b,
      operatorWorkerId: w,
      start: now,
      end: now.add(const Duration(hours: 1)),
      systemType: 'solar',
      waterRate: 0,
      litersPerHour: 0,
      dieselPrice: 0,
      solarRate: 0,
      thirdRate: 0,
      cloudMinutes: 0,
      paidAmount: 0,
    );
    expect(await glPayable('2100', 'worker_id', w), 700);
    expect(await glPayable('2200', 'partner_id', p1), 2687);
    expect(await glPayable('2200', 'partner_id', p2), 1612);
    expect(
      (await glPayable('2200', 'partner_id', p1)) +
          (await glPayable('2200', 'partner_id', p2)),
      4299,
    );
    final direct = await db.query(
      "SELECT amount FROM partner_transactions WHERE reference_type='irrigation_profit' AND reference_id=? ORDER BY id",
      args: [irrigationId],
    );
    expect(direct.fold<int>(0, (sum, row) => sum + (row['amount'] as num).round()), 4299);
  });

  test('السقاية تحسب أجر العامل بالنسبة المئوية ثم توزع المتبقي', () async {
    await db.update('settings', {'value': 'solar'}, 'key=?', ['system_type']);
    await db.update('settings', {'value': '5000'}, 'key=?', ['solar_hourly_rate']);
    await db.update('partners', {'active': 0}, 'id>?', [0]);
    await db.update('workers', {'active': 0}, 'id>?', [0]);
    final now = DateTime(2027, 1, 6, 8);
    final b = await db.insert('beneficiaries', {
      'name': 'مستفيد اختبار النسبة',
      'created_at': now.toIso8601String(),
      'updated_at': now.toIso8601String(),
    });
    final w = await db.insert('workers', {
      'name': 'عامل نسبة 10%',
      'pay_type': 'percentage',
      'percentage_rate': 10,
    });
    final p1 = await db.insert('partners', {
      'name': 'شريك نسبة أول',
      'ownership_mode': 'shares',
      'shares_count': 1,
      'active': 1,
    });
    final p2 = await db.insert('partners', {
      'name': 'شريك نسبة ثان',
      'ownership_mode': 'shares',
      'shares_count': 1,
      'active': 1,
    });
    await svc.recordIrrigation(
      stationId: 1,
      pumpId: 1,
      beneficiaryId: b,
      operatorWorkerId: w,
      start: now,
      end: now.add(const Duration(hours: 1)),
      systemType: 'solar',
      waterRate: 0,
      litersPerHour: 0,
      dieselPrice: 0,
      solarRate: 0,
      thirdRate: 0,
      cloudMinutes: 0,
      paidAmount: 0,
    );
    // 5,000 × 10% = 500 للعامل، والباقي 4,500 للشريكين.
    expect(await glPayable('2100', 'worker_id', w), 500);
    expect(await glPayable('2200', 'partner_id', p1), 2250);
    expect(await glPayable('2200', 'partner_id', p2), 2250);
    // أجور العامل وحصص الشركاء أرباح/استحقاقات داخلية لا تظهر في رسائلهم.
    expect(await svc.partyOperationalMessageBalance(partyType: 'worker', partyId: w), 0);
    expect(await svc.partyOperationalMessageBalance(partyType: 'partner', partyId: p1), 0);
    expect(await svc.partyOperationalMessageBalance(partyType: 'partner', partyId: p2), 0);
    final workerRows = await db.query(
      "SELECT amount,percentage_snapshot FROM worker_transactions WHERE worker_id=? AND type='irrigation'",
      args: [w],
    );
    expect(workerRows.single['amount'], 500);
    expect(workerRows.single['percentage_snapshot'], 10);
  });

  test('سقاية على حساب عامل: الأستاذ 2100 يطابق كشف العامل، والإلغاء يعكس بلا حذف', () async {
    await useSolar6000();
    final w = await db.insert('workers', {'name': 'عامل سقاية', 'pay_type': 'fixed'});
    await svc.createWorkerAccrual(workerId: w, amount: 10000, date: DateTime(2026, 3, 1));
    final id = await irrigationFor(workerId: w, start: DateTime(2026, 3, 1, 8));
    expect(await glPayable('2100', 'worker_id', w), 4000);
    expect((await svc.workerBalance(w))['balance'], 4000);
    // تستبعد الرسالة استحقاق الأجر 10,000 وتعرض فقط خصم السقاية 6,000.
    expect(await svc.partyOperationalMessageBalance(partyType: 'worker', partyId: w), -6000);
    // لا شيء على ذمم المستفيدين لهذا العامل
    expect(await glPayable('1200', 'worker_id', w), 0);

    await svc.cancelIrrigation(id, 1, 'خطأ إدخال');
    expect(await glPayable('2100', 'worker_id', w), 10000);
    expect((await svc.workerBalance(w))['balance'], 10000);
    expect(await svc.partyOperationalMessageBalance(partyType: 'worker', partyId: w), 0);
    final kept = await db.query(
      "SELECT COUNT(*) n FROM worker_transactions WHERE worker_id=? AND type='irrigation'",
      args: [w],
    );
    expect(kept.first['n'], 1); // حركة السقاية الأصلية باقية في الكشف
  });

  test('سقاية على حساب شريك: الأستاذ 2200 يطابق كشف الشريك بعد الخصم والإلغاء', () async {
    await useSolar6000();
    final p = await db.insert('partners', {'name': 'شريك سقاية', 'ownership_mode': 'shares'});
    await svc.createPartnerShare(partnerId: p, amount: 10000, date: DateTime(2026, 3, 1));
    final personal = await db.query(
      'SELECT code,parent_id FROM accounts WHERE code=?',
      args: ['2200.P$p'],
    );
    expect(personal.single['code'], '2200.P$p');
    expect(personal.single['parent_id'], isNotNull);
    final id = await irrigationFor(partnerId: p, start: DateTime(2026, 3, 3, 8));
    expect(await glPayable('2200', 'partner_id', p), 4000);
    expect((await svc.partnerBalance(p))['balance'], 4000);
    // تستبعد الرسالة حصة الأرباح 10,000 وتعرض خصم السقاية 6,000 فقط.
    expect(await svc.partyOperationalMessageBalance(partyType: 'partner', partyId: p), -6000);
    await svc.cancelIrrigation(id, 1, 'خطأ إدخال');
    expect(await glPayable('2200', 'partner_id', p), 10000);
    expect((await svc.partnerBalance(p))['balance'], 10000);
    expect(await svc.partyOperationalMessageBalance(partyType: 'partner', partyId: p), 0);
  });

  test('رصيد الرسائل يخصم المصروفات الشخصية ولا يكشف الأرباح', () async {
    final repo = StationRepository(db);
    final worker = await repo.createWorker(name: 'عامل مصروف رسالة', payType: 'fixed');
    final partner = await repo.createPartner(name: 'شريك مصروف رسالة', mode: 'shares', shares: 1);
    final date = DateTime(2045, 2, 3);
    // الأرباح/الاستحقاقات موجودة في الحساب الرسمي، لكنها لا تظهر في الرسائل.
    await svc.createWorkerAccrual(
      workerId: worker, amount: 1000, date: date,
    );
    final workerExpenseId = await svc.addExpense(
      category: 'maintenance',
      title: 'مصروف مرتبط بالعامل',
      amount: 300,
      date: date,
      paymentMethodId: 1,
      cashboxId: 1,
      workerId: worker,
    );
    final partnerExpenseId = await svc.addExpense(
      category: 'maintenance',
      title: 'مصروف شخصي للشريك',
      amount: 450,
      date: date,
      paymentMethodId: 1,
      cashboxId: 1,
      partnerId: partner,
    );
    expect(await svc.partyOperationalMessageBalance(
      partyType: 'worker', partyId: worker), -300);
    expect(await svc.partyOperationalMessageBalance(
      partyType: 'partner', partyId: partner), -450);
    // الرسالة تستبعد استحقاق العامل وحصة الشريك، وتخصم مصروف كل طرف.
    expect((await svc.workerBalance(worker))['balance'], 700);
    expect((await svc.partnerBalance(partner))['balance'], -450);
    // Keep the shared integration-test database isolated for following tests.
    await svc.cancelExpense(workerExpenseId, 1, 'تنظيف مصروف الاختبار');
    await svc.cancelExpense(partnerExpenseId, 1, 'تنظيف مصروف الاختبار');
  });

  test('كشف الشريك يعرض خصم السقاية ومدفوعاته ويطابق رصيد الأستاذ', () async {
    await useSolar6000();
    final previousPartnerStates = await db.query('SELECT id,active FROM partners');
    await db.update('partners', {'active': 0}, 'id>?', [0]);
    final repo = StationRepository(db);
    final partner = await db.insert('partners', {
      'name': 'شريك اختبار كشف السقاية والدفع',
      'ownership_mode': 'shares',
      'shares_count': 1,
    });
    await svc.createPartnerShare(
      partnerId: partner,
      amount: 10000,
      date: DateTime(2026, 3, 1),
    );

    final irrigationId = await irrigationFor(
      partnerId: partner,
      start: DateTime(2026, 3, 3, 8),
    );
    final previousCashboxBalance = await cashboxBalance(1);
    await db.update('cashboxes', {'current_balance': 100000}, 'id=?', [1]);
    final paymentId = await svc.payPartner(
      partnerId: partner,
      amount: 1000,
      paymentMethodId: 1,
      cashboxId: 1,
      notes: 'دفعة اختبار كشف الشريك',
    );

    final statement = await repo.partnerTransactions(partner);
    final irrigationRow = statement.singleWhere(
      (row) => row['reference_type'] == 'irrigation' &&
          row['reference_id'] == irrigationId,
    );
    final paymentRow = statement.singleWhere(
      (row) => row['reference_type'] == 'payment' &&
          row['reference_id'] == paymentId,
    );

    expect((irrigationRow['signed_amount'] as num).round(), -6000);
    expect((paymentRow['signed_amount'] as num).round(), -1000);
    final accrualRows = await db.query(
      "SELECT amount FROM partner_transactions WHERE partner_id=? AND type='share_accrual' AND reference_type='irrigation_profit' AND reference_id=?",
      args: [partner, irrigationId],
    );
    final irrigationProfitShare = accrualRows.fold<int>(0, (sum, row) => sum + (row['amount'] as num).round());
    final expectedBalance = 10000 + irrigationProfitShare - 6000 - 1000;
    // يتبع التوزيع إعدادات الشركاء الحالية؛ الأهم أن الكشف والأستاذ يتطابقان.
    expect((statement.first['balance'] as num).round(), expectedBalance);
    expect((await svc.partnerBalance(partner))['balance'], expectedBalance);
    expect(await glPayable('2200', 'partner_id', partner), expectedBalance);
    expect((await repo.partyFinancialSummary('partner', partner))['paid'], 1000);
    await db.update('partners', {'active': 0}, 'id=?', [partner]);
    await db.update('cashboxes', {'current_balance': previousCashboxBalance}, 'id=?', [1]);
    for (final row in previousPartnerStates) {
      await db.update('partners', {'active': row['active']}, 'id=?', [row['id']]);
    }
  });


  test('كشف الشريك يخفي عكس حصص السقايات من السطور مع إبقاء صافي الرصيد صحيحًا', () async {
    await useSolar6000();
    final previousPartnerStates = await db.query('SELECT id,active FROM partners');
    await db.update('partners', {'active': 0}, 'id>?', [0]);
    final repo = StationRepository(db);
    final partner = await repo.createPartner(
      name: 'شريك اختبار إخفاء عكس الحصة',
      mode: 'shares',
      shares: 1,
    );
    final start = DateTime(2099, 3, 4, 8);
    final beneficiary = await db.insert('beneficiaries', {
      'name': 'مستفيد اختبار عكس حصة الشريك',
      'created_at': start.toIso8601String(),
      'updated_at': start.toIso8601String(),
    });
    final irrigationId = await svc.recordIrrigation(
      stationId: 1,
      pumpId: 1,
      beneficiaryId: beneficiary,
      start: start,
      end: start.add(const Duration(hours: 1)),
      systemType: 'solar',
      waterRate: 0,
      litersPerHour: 0,
      dieselPrice: 0,
      solarRate: 0,
      thirdRate: 0,
      cloudMinutes: 0,
      paidAmount: 0,
    );
    await svc.updateIrrigationBasic(
      id: irrigationId,
      start: start,
      end: start.add(const Duration(hours: 2)),
      userId: 1,
    );

    final ledgerRows = await repo.partnerTransactions(partner);
    expect(ledgerRows.any((row) => row['partner_share_reversal'] == true), isTrue);

    final statement = await repo.report(
      'partner_accounts',
      partnerId: partner,
      from: DateTime(2099, 3, 4),
      to: DateTime(2099, 3, 4),
    );
    expect(statement.any((row) => row['partner_share_reversal'] == true), isFalse);
    expect(statement.any((row) =>
      '${row['description']}'.contains('عكس نصيب الشريك') ||
      '${row['description']}'.contains('عكس حصة الشريك السابقة')), isFalse);

    final monthlyProfitRows = statement.where(
      (row) => row['type'] == 'partner_monthly_profit',
    );
    // The original accrual is reversed and hidden, while editing the
    // irrigation creates a fresh accrual from its updated duration.
    expect(monthlyProfitRows.fold<int>(0, (sum, row) =>
      sum + ((row['signed_amount'] as num?)?.round() ?? 0)), 10800);
    expect(statement.any((row) => row['type'] == 'partner_profit_total'), isFalse);
    expect(statement.fold<int>(0, (sum, row) =>
      sum + ((row['signed_amount'] as num?)?.round() ?? 0)),
      (await svc.partnerBalance(partner))['balance']);
    for (final row in previousPartnerStates) {
      await db.update('partners', {'active': row['active']}, 'id=?', [row['id']]);
    }
  });

  test('كشف الشريك يستعيد الحركات القديمة إذا كان الأستاذ فارغًا', () async {
    final repo = StationRepository(db);
    final partner = await db.insert('partners', {
      'name': 'شريك حركات قديمة',
      'ownership_mode': 'shares',
      'shares_count': 1,
    });
    await db.insert('partner_transactions', {
      'partner_id': partner,
      'date': DateTime(2026, 3, 1).toIso8601String(),
      'type': 'share_accrual',
      'amount': 8000,
      'reference_type': 'legacy_test',
      'reference_id': 1,
      'notes': 'استحقاق قديم',
    });
    await db.insert('partner_transactions', {
      'partner_id': partner,
      'date': DateTime(2026, 3, 2).toIso8601String(),
      'type': 'payment',
      'amount': 2000,
      'reference_type': 'payment',
      'reference_id': 2,
      'notes': 'دفعة قديمة',
    });

    final rows = await repo.partnerTransactions(partner);
    expect(rows, hasLength(2));
    expect((rows.first['signed_amount'] as num).round(), -2000);
    expect((rows.last['signed_amount'] as num).round(), 8000);
    expect((rows.first['balance'] as num).round(), 6000);
    expect((await svc.partnerBalance(partner))['balance'], 6000);
    await expectLater(
      repo.deletePartner(partner, 1, 'له رصيد قديم'),
      throwsStateError,
    );
  });

  test('الدفعة المرافقة للسقاية مرفوضة لغير المستفيد', () async {
    await useSolar6000();
    final w = await db.insert('workers', {'name': 'عامل 2', 'pay_type': 'fixed'});
    expect(
      () => svc.recordIrrigation(
        stationId: 1, pumpId: 1, workerId: w, partyType: 'worker',
        start: DateTime(2026, 3, 5, 8), end: DateTime(2026, 3, 5, 9),
        systemType: 'solar', waterRate: 0, litersPerHour: 0, dieselPrice: 0,
        solarRate: 0, thirdRate: 0, cloudMinutes: 0, paidAmount: 500,
      ),
      throwsA(isA<ArgumentError>()),
    );
  });

  // ---------- النسخة المحمولة JSON ----------
  test('تصدير/استعادة JSON يحفظ فترات الغيم والفترات المغلقة وجداول المستفيد', () async {
    await useSolar6000();
    final now = DateTime.now().toIso8601String();
    final b = await db.insert('beneficiaries', {
      'name': 'مستفيد غيم', 'created_at': now, 'updated_at': now,
    });
    final start = DateTime(2026, 4, 1, 8);
    await svc.recordIrrigation(
      stationId: 1, pumpId: 1, beneficiaryId: b,
      start: start, end: start.add(const Duration(hours: 2)),
      systemType: 'solar', waterRate: 0, litersPerHour: 0, dieselPrice: 0,
      solarRate: 0, thirdRate: 0, cloudMinutes: 0, paidAmount: 0,
      cloudPeriods: [
        {
          'start': start.add(const Duration(minutes: 10)).toIso8601String(),
          'end': start.add(const Duration(minutes: 40)).toIso8601String(),
        },
      ],
    );
    await db.insert('beneficiary_auth_codes', {
      'beneficiary_id': b, 'code_hash': 'x', 'expires_at': now, 'created_at': now,
    });
    await seedCashEquityForTest(1, DateTime(2020, 1, 1), 100000);
    await reconcileCashboxesForTest(1);
    await recordCashEvidenceForTest(
      stationId: 1,
      start: DateTime(2020, 1, 1),
      endExclusive: DateTime(2021, 1, 1),
      userId: 1,
    );
    await AdminService(db).closePeriod(
      stationId: 1, start: DateTime(2020, 1, 1), end: DateTime(2020, 12, 31), userId: 1,
    );

    Future<int> count(String t) async =>
        (await db.query('SELECT COUNT(*) n FROM $t')).first['n'] as int;
    final clouds = await count('cloud_periods');
    final closures = await count('period_closures');
    final codes = await count('beneficiary_auth_codes');
    final cashEvidence = await count('cash_reconciliations');
    expect(clouds, greaterThan(0));
    expect(closures, greaterThan(0));
    expect(cashEvidence, greaterThan(0));

    await StationBackupIdentity.ensure(await db.db);
    final json = await svc.exportStateJson();
    final backup = BackupService(svc);
    final bytes = Uint8List.fromList(utf8.encode(json));
    expect((await backup.validatePortableJson(bytes))['valid'], true);
    final foreignStation = jsonDecode(json) as Map<String, dynamic>;
    final foreignSettings = foreignStation['settings'] as List;
    final identityRow = foreignSettings.cast<Map>().singleWhere(
      (row) => row['key'] == StationBackupIdentity.settingKey,
    );
    identityRow['value'] = 'station-from-another-device';
    final foreignBytes = Uint8List.fromList(utf8.encode(jsonEncode(foreignStation)));
    expect((await backup.validatePortableJson(foreignBytes))['valid'], isTrue);
    await backup.restorePortableJson(foreignBytes);
    expect(
      await StationBackupIdentity.read(await db.db),
      'station-from-another-device',
    );
    await backup.restorePortableJson(bytes);
    expect(await count('cloud_periods'), clouds);
    expect(await count('period_closures'), closures);
    expect(await count('beneficiary_auth_codes'), codes);
    expect(await count('cash_reconciliations'), cashEvidence);

    // ملف قديم بلا الجداول الجديدة: يُقبل، ولا تُفتح الفترات المغلقة.
    final old = jsonDecode(json) as Map<String, dynamic>;
    for (final k in AccountingService.optionalPortableTables) {
      old.remove(k);
    }
    for (final row in (old['journal_entries'] as List)) {
      if (row is Map) row.remove('station_id');
    }
    final oldBytes = Uint8List.fromList(utf8.encode(jsonEncode(old)));
    expect((await backup.validatePortableJson(oldBytes))['valid'], true);
    await backup.restorePortableJson(oldBytes);
    expect(await count('period_closures'), closures);
    // Omitted optional tables are preserved, then checked for valid references.
    expect(await count('cash_reconciliations'), cashEvidence);
    expect((await db.query('SELECT COUNT(*) n FROM journal_entries WHERE station_id IS NULL')).first['n'], 0);
  });

  // ---------- تطابق الأرقام بين الشاشات ----------
  test('كشف المستفيد: الرصيد الجاري الأخير = beneficiaryBalance (دفعات + سلف الديزل)', () async {
    await useSolar6000();
    final repo = StationRepository(db);
    final b = await repo.createBeneficiary(name: 'مستفيد كشف', opening: 1000);
    final start = DateTime(2026, 6, 1, 8);
    await svc.recordIrrigation(
      stationId: 1, pumpId: 1, beneficiaryId: b,
      start: start, end: start.add(const Duration(hours: 1)),
      systemType: 'solar', waterRate: 0, litersPerHour: 0, dieselPrice: 0,
      solarRate: 0, thirdRate: 0, cloudMinutes: 0, paidAmount: 0,
    );
    await svc.receivePayment(beneficiaryId: b, amount: 2000, paymentMethodId: 1, cashboxId: 1);
    await svc.addDieselMovement(
      beneficiaryId: b, kind: 'advance', liters: 5, unitPrice: 100, date: DateTime.now(),
    );
    final stmt = await repo.beneficiaryStatement(b);
    final expected = (await svc.beneficiaryBalance(b))['balance'];
    expect(stmt.last['balance'], expected);
    expect(expected, 1000 + 6000 + 500 - 2000);

    // موجب المستفيد يعني «عليه»: السقاية والسلفة مدينة، والدفعة دائنة.
    final irrigationRow = stmt.singleWhere((row) => row['type'] == 's');
    final paymentRow = stmt.singleWhere((row) => row['type'] == 'p');
    final advanceRow = stmt.singleWhere((row) => row['type'] == 'a');
    expect(irrigationRow['lah'], 0);
    expect(irrigationRow['alayh'], 6000);
    expect(paymentRow['lah'], 2000);
    expect(paymentRow['alayh'], 0);
    final paymentMethodName = (await db.query('SELECT name FROM payment_methods WHERE id=1')).single['name'];
    expect('${paymentRow['description']}', contains('قبض - $paymentMethodName'));
    expect(advanceRow['lah'], 0);
    expect(advanceRow['alayh'], 500);
    final openingRow = stmt.singleWhere((row) => row['type'] == 'opening_balance');
    expect(openingRow['lah'], 0);
    expect(openingRow['alayh'], 1000);

    // الأعمدة التي يعرضها تقرير PDF موجودة في الصفوف
    for (final k in ['description', 'debit', 'credit', 'lah', 'alayh', 'balance']) {
      expect(stmt.first.containsKey(k), isTrue, reason: k);
    }
  });

  test('مصروف المستفيد يظهر في كشفه مع طريقة الدفع دون الاعتماد على رصيد الطريقة', () async {
    final repo = StationRepository(db);
    final beneficiary = await repo.createBeneficiary(name: 'مستفيد مصروف طريقة دفع');
    final method = (await db.query('SELECT id,name FROM payment_methods WHERE id=1')).single;
    await svc.addExpense(
      category: 'maintenance',
      title: 'مصروف خاص بالمستفيد',
      amount: 1,
      date: DateTime.now(),
      paymentMethodId: 1,
      cashboxId: 1,
      beneficiaryId: beneficiary,
    );
    final statement = await repo.beneficiaryStatement(beneficiary);
    final expense = statement.singleWhere((row) => row['type'] == 'expense');
    expect(expense['alayh'], 1);
    expect('${expense['description']}', contains('${method['name']}'));
    expect('${expense['description']}', contains('طريقة الدفع: ${method['name']}'));
  });

  test('مديونية المستفيد السابقة: رصيد موحد، لا نقد ولا إيراد، وتُلغى بعكس القيد', () async {
    final repo = StationRepository(db);
    final b = await repo.createBeneficiary(name: 'مستفيد مديونية سابقة');
    final cashBefore = await cashboxBalance(1);
    final revenueBefore = await accountNet('4000');
    final receivableBefore = await accountNet('1200');
    final carriedBefore = await accountNet('3100');
    final debtId = await svc.addPreviousPartyDebt(
      partyType: 'beneficiary',
      partyId: b,
      amount: 25000,
      date: DateTime.now(),
      notes: 'رصيد مديونية سابق للمحطة',
      userId: 1,
    );
    expect(await cashboxBalance(1), cashBefore);
    expect(await accountNet('4000'), revenueBefore);
    expect(await accountNet('1200'), receivableBefore + 25000);
    expect(await accountNet('3100'), carriedBefore - 25000);
    expect((await svc.beneficiaryBalance(b))['balance'], 25000);
    final statement = await repo.beneficiaryStatement(b);
    final debtRow = statement.singleWhere((row) => row['type'] == 'manual_debt');
    expect(debtRow['id'], debtId);
    expect(debtRow['debit'], 25000);
    expect(debtRow['credit'], 0);
    expect(statement.last['balance'], 25000);

    // دفعة لاحقة تخصم من الرصيد الموحد، دون إنشاء رصيد مقدم منفصل.
    await svc.receivePayment(
      beneficiaryId: b,
      amount: 10000,
      paymentMethodId: 1,
      cashboxId: 1,
    );
    expect((await svc.beneficiaryBalance(b))['balance'], 15000);

    await svc.cancelBeneficiaryDebt(debtId, 1, 'إدخال المديونية على المستفيد الخطأ');
    expect((await svc.beneficiaryBalance(b))['balance'], -10000);
    expect(await cashboxBalance(1), cashBefore + 10000);
    expect(await accountNet('4000'), revenueBefore);
    final row = (await db.query(
      'SELECT status FROM beneficiary_manual_debts WHERE id=?',
      args: [debtId],
    )).single;
    expect(row['status'], 'cancelled');
    final afterCancelStatement = await repo.beneficiaryStatement(b);
    expect(afterCancelStatement.any((x) => x['type'] == 'manual_debt' && x['status'] == 'cancelled'), isTrue);
    expect(afterCancelStatement.any((x) => x['type'] == 'manual_debt_reversal'), isTrue);
    expect(afterCancelStatement.last['balance'], -10000);
    await expectLater(
      svc.cancelBeneficiaryDebt(debtId, 1, 'محاولة إلغاء مكرر'),
      throwsA(isA<StateError>()),
    );
  });

  test('اتجاه المديونية السابقة للمستفيد: له على المحطة ينعكس في الرصيد والأستاذ والكشف', () async {
    final repo = StationRepository(db);
    final b = await repo.createBeneficiary(name: 'مستفيد له رصيد سابق');
    final cashBefore = await cashboxBalance(1);
    final revenueBefore = await accountNet('4000');
    final receivableBefore = await accountNet('1200');
    final carriedBefore = await accountNet('3100');
    final debtId = await svc.addPreviousPartyDebt(
      partyType: 'beneficiary',
      partyId: b,
      amount: 18000,
      date: DateTime.now(),
      notes: 'مستحق سابق للمستفيد',
      partyOwesStation: false,
      userId: 1,
    );
    expect((await svc.beneficiaryBalance(b))['balance'], -18000);
    expect(await accountNet('1200'), receivableBefore - 18000);
    expect(await accountNet('3100'), carriedBefore + 18000);
    expect(await accountNet('4000'), revenueBefore);
    expect(await cashboxBalance(1), cashBefore);
    final statement = await repo.beneficiaryStatement(b);
    final row = statement.singleWhere((x) => x['type'] == 'manual_debt');
    expect(row['id'], debtId);
    expect(row['debit'], 0);
    expect(row['credit'], 18000);
    expect(row['lah'], 18000);
    expect(row['alayh'], 0);
    expect(statement.last['balance'], -18000);
  });

  test('تثبيت جديد: عمود snoozed_until موجود ويعمل تأجيل الإشعار', () async {
    final repo = StationRepository(db);
    final id = await db.insert('notifications', {
      'type': 't', 'title': 't', 'body': 'b', 'created_at': DateTime.now().toIso8601String(),
    });
    await repo.snoozeNotification(id);
    final r = await db.query('SELECT snoozed_until FROM notifications WHERE id=?', args: [id]);
    expect(r.first['snoozed_until'], isNotNull);
  });

  test('مصدر الدفع: الافتراضي نقدي مفعّل، والمختار يحدد صندوقه، وغير الموجود يُرفض', () async {
    final cb = await db.insert('cashboxes', {
      'station_id': 1, 'name': 'صندوق بنك', 'opening_balance': 0,
      'current_balance': 0, 'currency': 'YER', 'active': 1,
    });
    final bank = await db.insert('payment_methods', {
      'station_id': 1, 'name': 'تحويل بنكي', 'type': 'bank_transfer',
      'cashbox_id': cb, 'ledger_account_code': '1100', 'active': 1,
    });
    final def = await svc.paymentSource();
    final defType = (await db.query(
      'SELECT type FROM payment_methods WHERE id=?', args: [def['method']],
    )).first['type'];
    expect(defType, 'cash');
    final chosen = await svc.paymentSource(paymentMethodId: bank);
    expect(chosen['method'], bank);
    expect(chosen['cashbox'], cb);
    await expectLater(svc.paymentSource(paymentMethodId: 999999), throwsArgumentError);
  });

  test('الطابور الدائري: إنهاء الدور يعيد المستفيد لآخر الطابور ويزيد دورته', () async {
    final repo = StationRepository(db);
    await db.transaction((tx) => tx.rawDelete('DELETE FROM queue_entries'));
    final ids = <int>[];
    for (final n in ['طابور ١', 'طابور ٢', 'طابور ٣']) {
      final b = await repo.createBeneficiary(name: n);
      ids.add(await repo.enqueue(b));
    }
    await repo.completeQueue(ids.first);
    final r = await db.query(
      'SELECT id,position,status,cycle_number FROM queue_entries ORDER BY position',
    );
    expect(r.map((e) => e['id']).toList(), [ids[1], ids[2], ids[0]]);
    expect(r.last['status'], 'waiting');
    expect(r.last['cycle_number'], 2);
    expect(r.map((e) => e['position']).toList(), [1, 2, 3]);
  });

  test('اختيار المضخة عبر المستودع: يحفظ الإعدادين ويرفض مضخة غير موجودة', () async {
    final repo = StationRepository(db);
    await repo.selectPump(1);
    final st = await repo.settings();
    expect(st['selected_pump_id'], '1');
    expect(st['pump_name'], isNotEmpty);
    await expectLater(repo.selectPump(999999), throwsArgumentError);
  });

  // ---------- إصلاحات V24 ----------
  test('الصندوق ذو رصيد افتتاحي يُقيَّد في الأستاذ مقابل 3000', () async {
    final before = await accountNet('3000');
    final repo = StationRepository(db);
    final id = await repo.createCashbox(name: 'افتتاحي', openingBalance: 700);
    expect(await cashboxBalance(id), 700);
    expect((await accountNet('3000')) - before, -700);
  });

  test('طريقة دفع وصندوق متعارضان يُرفضان', () async {
    final cb = await db.insert('cashboxes', {
      'station_id': 1, 'name': 'آخر', 'opening_balance': 0,
      'current_balance': 0, 'currency': 'YER', 'active': 1,
    });
    await expectLater(
      svc.addExpense(
        category: 'other', title: 't', amount: 10, date: DateTime.now(),
        paymentMethodId: 1, cashboxId: cb,
      ),
      throwsArgumentError,
    );
  });

  test('إلغاء قبض مستفيد مسموح حتى لو جعل رصيد الصندوق سالبًا', () async {
    final repo = StationRepository(db);
    final b = await repo.createBeneficiary(name: 'مستفيد إلغاء');
    await svc.receivePayment(beneficiaryId: b, amount: 300, paymentMethodId: 1, cashboxId: 1);
    final pay = (await db.query("SELECT id FROM payments WHERE beneficiary_id=? ORDER BY id DESC", args: [b])).first['id'] as int;
    final before = await cashboxBalance(1);
    await svc.cancelPayment(pay, 1, 'خطأ');
    expect(await cashboxBalance(1), before - 300);
    await svc.receivePayment(beneficiaryId: b, amount: 300, paymentMethodId: 1, cashboxId: 1);
    final pay2 = (await db.query("SELECT id FROM payments WHERE beneficiary_id=? AND status='posted'", args: [b])).first['id'] as int;
    await db.transaction((tx) => tx.rawUpdate('UPDATE cashboxes SET current_balance=0 WHERE id=1'));
    await svc.cancelPayment(pay2, 1, 'خطأ');
    expect(await cashboxBalance(1), -300);
    expect(
      (await db.query("SELECT status FROM payments WHERE id=?", args: [pay2])).single['status'],
      'cancelled',
    );
  });

  test('تعديل سند القبض يحافظ على التاريخ ويحدّث الصندوق مرة واحدة', () async {
    final repo = StationRepository(db);
    final beneficiary = await repo.createBeneficiary(name: 'اختبار تعديل سند القبض');
    await db.transaction((tx) => tx.rawUpdate(
      'UPDATE cashboxes SET current_balance=100000 WHERE id=1',
    ));
    await svc.receivePayment(
      beneficiaryId: beneficiary,
      amount: 300,
      paymentMethodId: 1,
      cashboxId: 1,
    );
    final original = (await db.query(
      "SELECT id FROM payments WHERE beneficiary_id=? AND status='posted' ORDER BY id DESC LIMIT 1",
      args: [beneficiary],
    )).single;
    final paymentId = original['id'] as int;
    final originalDate = DateTime.now()
        .subtract(const Duration(days: 1))
        .toIso8601String();
    await db.update('payments', {'date': originalDate}, 'id=?', [paymentId]);
    final cashBeforeEdit = await cashboxBalance(1);

    final replacementId = await svc.replacePayment(
      id: paymentId,
      userId: 1,
      reason: 'تصحيح مبلغ السند',
      beneficiaryId: beneficiary,
      amount: 500,
      paymentMethodId: 1,
      cashboxId: 1,
      referenceNumber: 'TEST-REPLACEMENT',
    );

    final replacement = (await db.query(
      'SELECT date, status, amount FROM payments WHERE id=?',
      args: [replacementId],
    )).single;
    expect(replacement['status'], 'posted');
    expect(replacement['amount'], 500);
    expect(
      DateTime.parse(replacement['date'] as String).isAtSameMomentAs(
        DateTime.parse(originalDate),
      ),
      isTrue,
    );
    expect(await cashboxBalance(1), cashBeforeEdit + 200);
    expect(
      (await db.query('SELECT status FROM payments WHERE id=?', args: [paymentId]))
          .single['status'],
      'cancelled',
    );
    expect(
      (await db.query(
        "SELECT COUNT(*) n FROM journal_entries WHERE reference_type='payment' AND reference_id=? AND status='posted'",
        args: [replacementId],
      )).single['n'],
      1,
    );
  });

  test('حذف مستفيد برصيد غير صفر مرفوض، وتعديل الافتتاحي يقيّد فرقًا', () async {
    final repo = StationRepository(db);
    final b = await repo.createBeneficiary(name: 'برصيد', opening: 500);
    await expectLater(repo.deleteBeneficiary(b, 1, 'سبب'), throwsStateError);
    final net = await accountNet('1200');
    await repo.updateBeneficiary(b, {'opening_balance': 800}, 1);
    expect((await accountNet('1200')) - net, 300);
    await expectLater(repo.updateBeneficiary(b, {'status': 'x'}, 1), throwsArgumentError);
  });

  test('عكس سقاية الشريك لا يُحسب أرباحًا', () async {
    await useSolar6000();
    final p = await db.insert('partners', {'name': 'شريك أرباح', 'ownership_mode': 'shares'});
    final id = await irrigationFor(partnerId: p, start: DateTime(2026, 5, 3, 8));
    await svc.cancelIrrigation(id, 1, 'خطأ');
    final sum = await StationRepository(db).partyFinancialSummary('partner', p);
    expect(sum['earnings'], 0);
    expect(sum['paid'], 0);
    expect(sum['balance'], 0);
  });

  test('الرقم المرجعي يُحفظ في دفع العامل والشريك، وحركة الشريك تُربط بالدفعة', () async {
    await db.transaction((tx) => tx.rawUpdate('UPDATE cashboxes SET current_balance=100000 WHERE id=1'));
    final w = await db.insert('workers', {'name': 'عامل مرجع', 'pay_type': 'fixed'});
    final p = await db.insert('partners', {'name': 'شريك مرجع', 'ownership_mode': 'shares'});
    final pw = await svc.payWorker(
      workerId: w, amount: 100, paymentMethodId: 1, cashboxId: 1, userId: 1, referenceNumber: 'REF-W',
    );
    final pp = await svc.payPartner(
      partnerId: p, amount: 100, paymentMethodId: 1, cashboxId: 1, userId: 1, referenceNumber: 'REF-P',
    );
    final refs = {
      for (final r in await db.query(
        'SELECT id,reference_number FROM payments WHERE id IN (?,?)',
        args: [pw, pp],
      ))
        r['id']: r['reference_number'],
    };
    expect(refs, {pw: 'REF-W', pp: 'REF-P'});
    final pt = await db.query(
      "SELECT reference_type,reference_id,created_by FROM partner_transactions WHERE partner_id=? AND type='payment'",
      args: [p],
    );
    expect(pt.first['reference_type'], 'payment');
    expect(pt.first['reference_id'], pp);
    expect(pt.first['created_by'], 1);
    // إلغاء الدفعة يعكس حركة الشريك ويربط العكس بالدفعة الملغاة.
    await svc.cancelPayment(pp, 1, 'خطأ');
    final rev = await db.query(
      "SELECT reference_type,reference_id FROM partner_transactions WHERE partner_id=? AND type='payment_reversal'",
      args: [p],
    );
    expect(rev.first['reference_type'], 'payment_cancel');
    expect(rev.first['reference_id'], pp);
  });

  test('سقاية الشريك وإلغاؤها تُربطان بالسقاية في partner_transactions', () async {
    await useSolar6000();
    final p = await db.insert('partners', {'name': 'شريك ربط', 'ownership_mode': 'shares'});
    final id = await irrigationFor(partnerId: p, start: DateTime(2026, 6, 3, 8));
    final used = await db.query(
      "SELECT reference_type,reference_id FROM partner_transactions WHERE partner_id=? AND type='irrigation'",
      args: [p],
    );
    expect(used.first['reference_type'], 'irrigation');
    expect(used.first['reference_id'], id);
    await svc.cancelIrrigation(id, 1, 'خطأ');
    final rev = await db.query(
      "SELECT reference_type,reference_id FROM partner_transactions WHERE partner_id=? AND type='irrigation_reversal'",
      args: [p],
    );
    expect(rev.first['reference_type'], 'irrigation_cancel');
    expect(rev.first['reference_id'], id);
  });

  test('الرصيد الافتتاحي للعامل والشريك يُقيَّد في الأستاذ ويطابق كشفيهما', () async {
    final repo = StationRepository(db);
    final w = await repo.createWorker(name: 'عامل افتتاحي', payType: 'fixed', opening: 700, phone: '777');
    final p = await repo.createPartner(name: 'شريك افتتاحي', mode: 'shares', shares: 1, opening: -300);
    expect((await svc.workerBalance(w))['balance'], 700);
    expect(await glPayable('2100', 'worker_id', w), 700);
    expect((await svc.partnerBalance(p))['balance'], -300);
    expect(await glPayable('2200', 'partner_id', p), -300);
    final row = await db.query('SELECT phone FROM workers WHERE id=?', args: [w]);
    expect(row.first['phone'], '777'); // الهاتف لم يعد يضيع عند الإنشاء
    // حذف عامل/شريك برصيد غير صفر يرمي StateError مفهومًا تلتقطه الواجهة بـ runGuarded.
    await expectLater(repo.deleteWorker(w, 1, 'سبب'), throwsStateError);
    await expectLater(repo.deletePartner(p, 1, 'سبب'), throwsStateError);
  });

  test('استحقاق الشريك اليدوي يحفظ لقطة الحصص والبيان ويظهر كسطر مستقل في كشف PDF', () async {
    final repo = StationRepository(db);
    final partner = await repo.createPartner(
      name: 'شريك اختبار الاستحقاق اليدوي',
      mode: 'shares',
      shares: 10,
    );
    final date = DateTime(2046, 4, 12);
    await svc.createPartnerShare(
      partnerId: partner,
      amount: 19273,
      date: date,
      ownershipSnapshot: 10,
      notes: 'استحقاق بدل صرف بعد إلغاء العملية — حصص الشريك: 10 من 32',
    );
    final saved = await db.query(
      "SELECT ownership_snapshot,notes,reference_type FROM partner_transactions WHERE partner_id=? AND reference_type='standalone_share'",
      args: [partner],
    );
    expect(saved.single['ownership_snapshot'], 10);
    expect('${saved.single['notes']}', contains('10 من 32'));
    final statement = await repo.report(
      'partner_accounts',
      partnerId: partner,
      from: DateTime(2046, 4, 1),
      to: DateTime(2046, 4, 30),
    );
    final manual = statement.singleWhere(
      (row) => row['standalone_share'] == true,
    );
    expect(manual['signed_amount'], 19273);
    expect('${manual['description']}', contains('10 من 32'));
    expect(statement.any((row) => row['type'] == 'partner_profit_total'), isFalse);
    expect(statement.any((row) => row['type'] == 'partner_monthly_profit'), isFalse);
  });

  test('استحقاق حصة الشريك يُقيَّد على 3200 لا على مصروف العمال 5000', () async {
    final p = await db.insert('partners', {'name': 'شريك حصة', 'ownership_mode': 'shares'});
    final b5000 = await accountNet('5000');
    final b3200 = await accountNet('3200');
    await svc.createPartnerShare(partnerId: p, amount: 900, date: DateTime(2026, 3, 1), userId: 1);
    expect((await accountNet('5000')) - b5000, 0);
    expect((await accountNet('3200')) - b3200, 900);
    expect(await glPayable('2200', 'partner_id', p), 900);
  });

  test('SQLite سليمة والمفاتيح الأجنبية مفعّلة ولا توجد مراجع يتيمة', () async {
    final foreignKeys = await db.query('PRAGMA foreign_keys');
    expect((foreignKeys.single.values.single as num).toInt(), 1);
    final integrity = await db.query('PRAGMA integrity_check');
    expect(integrity.single['integrity_check'], 'ok');
    final violations = await db.query('PRAGMA foreign_key_check');
    expect(violations, isEmpty);
    final treeIssues = await StationRepository(db).accountTreeIssues();
    expect(treeIssues, isEmpty, reason: 'يجب أن تكون شجرة الحسابات الافتراضية سليمة');
  });

  test('SQLite backup يعيد فتح قاعدة التشغيل بعد النجاح والفشل', () async {
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'getTemporaryDirectory') {
        return Directory.systemTemp.path;
      }
      return null;
    });

    final backupService = BackupService(svc);
    final originalSettings = await svc.settings();
    final originalType = originalSettings['system_type'] ?? 'diesel';
    final originalStationName = originalSettings['station_name'] ?? '';
    File? created;
    try {
      created = await backupService.createDatabaseBackup();
      expect(await created.exists(), isTrue);
      final identity = await StationBackupIdentity.ensure(await db.db);
      final snapshot = await openDatabase(created.path, readOnly: true);
      try {
        final manifest = await snapshot.query('backup_manifest');
        expect(manifest, hasLength(1));
        expect(manifest.single['station_uuid'], identity);
        expect(manifest.single['manifest_version'], 1);
      } finally {
        await snapshot.close();
      }
      expect((await db.query('PRAGMA integrity_check')).single.values.single, 'ok');
      expect(await db.query('SELECT COUNT(*) FROM settings'), isNotEmpty);

      // أجبر التحقق على الرفض، ثم تأكد أن finally أعاد فتح قاعدة التشغيل.
      await db.update('settings', {'value': 'اسم اختبار فشل النسخ'}, 'key=?', ['station_name']);
      await db.update('settings', {'value': 'invalid_backup_type'}, 'key=?', ['system_type']);
      await expectLater(backupService.createDatabaseBackup(), throwsA(isA<StateError>()));
      expect(await db.query('SELECT COUNT(*) FROM settings'), isNotEmpty);
      expect((await db.query('PRAGMA integrity_check')).single.values.single, 'ok');
    } finally {
      await db.update('settings', {'value': originalType}, 'key=?', ['system_type']);
      await db.update('settings', {'value': originalStationName}, 'key=?', ['station_name']);
      if (created != null && await created.exists()) await created.delete();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('استعادة ملف SQLite سليم من النوع المطابق تعمل مع بقاء رفض النوع المختلف', () async {
    final backupService = BackupService(svc);
    final databasePath = await backupService.databasePath();
    final temp = await Directory.systemTemp.createTemp('water-restore-test-');
    final source = File('${temp.path}/solar-backup.db');
    final originalSettings = await svc.settings();
    final originalType = originalSettings['system_type'] ?? 'diesel';
    final originalStationName = originalSettings['station_name'] ?? '';
    try {
      await StationBackupIdentity.ensure(await db.db);
      await db.update('settings', {'value': 'solar'}, 'key=?', ['system_type']);
      await db.query('PRAGMA wal_checkpoint(TRUNCATE)');
      await db.close();
      await File(databasePath).copy(source.path);

      await db.db;
      await db.update('settings', {'value': 'محطة مؤقتة بعد النسخ'}, 'key=?', ['station_name']);
      final liveUuid = await StationBackupIdentity.ensure(await db.db);
      final liveVersion = await db.db.then((value) => value.getVersion());
      await (await db.db).execute('CREATE TABLE IF NOT EXISTS backup_manifest (backup_id TEXT PRIMARY KEY, station_uuid TEXT NOT NULL, system_type TEXT NOT NULL, created_at_utc TEXT NOT NULL, database_user_version INTEGER NOT NULL, manifest_version INTEGER NOT NULL)');
      await db.insert('backup_manifest', {
        'backup_id': 'stale-live-manifest', 'station_uuid': liveUuid,
        'system_type': 'diesel', 'created_at_utc': DateTime.now().toUtc().toIso8601String(),
        'database_user_version': liveVersion - 1, 'manifest_version': 1,
      });
      final wrongType = await backupService.validateDatabaseFile(
        source.path,
        expectedSystemType: 'diesel',
      );
      expect(wrongType['valid'], isFalse);

      final result = await backupService.restoreDatabaseFromFile(
        source.path,
        rollbackDirectory: temp,
      );
      expect(result['restored'], isTrue, reason: '${result['error']}');
      expect(result['system_type'], 'solar');
      expect((await db.query("SELECT value FROM settings WHERE key='system_type'")).single['value'], 'solar');
      expect((await db.query("SELECT value FROM settings WHERE key='station_name'")).single['value'], originalStationName);
      expect((await db.query('PRAGMA integrity_check')).single.values.single, 'ok');
      expect(await db.query('PRAGMA foreign_key_check'), isEmpty);
      expect(await db.rawQuery("SELECT name FROM sqlite_master WHERE type='table' AND name='backup_manifest'"), isEmpty);

      // أعد إعداد الاختبارات اللاحقة إلى قيمها الأصلية.
      await db.update('settings', {'value': originalType}, 'key=?', ['system_type']);
    } finally {
      await db.close();
      await temp.delete(recursive: true);
      await db.db;
      await db.update('settings', {'value': originalType}, 'key=?', ['system_type']);
      await db.update('settings', {'value': originalStationName}, 'key=?', ['station_name']);
    }
  });

  test('الصندوق والشريك الجديدان يتبعان محطة المضخة المحددة لا الرقم 1', () async {
    final repo = StationRepository(db);
    final now = DateTime(2026, 1, 1).toIso8601String();
    final st = await db.insert('stations', {'name': 'محطة ثانية', 'created_at': now, 'updated_at': now});
    final pump = await db.insert('pumps', {'station_id': st, 'name': 'مضخة 2', 'system_type': 'diesel', 'active': 1});
    await db.update('settings', {'value': '$pump'}, 'key=?', ['selected_pump_id']);
    try {
      expect(await svc.currentStationId(), st);
      final cb = await repo.createCashbox(name: 'صندوق المحطة الثانية');
      final pt = await repo.createPartner(name: 'شريك المحطة الثانية', mode: 'shares', shares: 1);
      expect((await db.query('SELECT station_id FROM cashboxes WHERE id=?', args: [cb])).first['station_id'], st);
      expect((await db.query('SELECT station_id FROM partners WHERE id=?', args: [pt])).first['station_id'], st);
    } finally {
      await db.update('settings', {'value': '1'}, 'key=?', ['selected_pump_id']);
    }
  });

  test('ملخص الأرباح والتوزيع واستحقاق السقاية معزولة حسب المحطة', () async {
    final repo = StationRepository(db);
    final originalSettings = await db.query(
      "SELECT key,value FROM settings WHERE key IN ('selected_pump_id','system_type','solar_hourly_rate')",
    );
    final oldValues = {for (final row in originalSettings) '${row['key']}': row['value']};
    final now = DateTime(2026, 1, 1).toIso8601String();
    Future<(int, int, int)> createStation(String name, String partnerName) async {
      final stationId = await db.insert('stations', {
        'name': name, 'created_at': now, 'updated_at': now,
      });
      final pumpId = await db.insert('pumps', {
        'station_id': stationId, 'name': 'مضخة $name', 'system_type': 'solar', 'active': 1,
      });
      await db.update('settings', {'value': '$pumpId'}, 'key=?', ['selected_pump_id']);
      final partnerId = await repo.createPartner(name: partnerName, mode: 'shares', shares: 1);
      return (stationId, pumpId, partnerId);
    }

    try {
      final (stationA, pumpA, partnerA) = await createStation('محطة توزيع ألف', 'شريك ألف');
      final (stationB, pumpB, partnerB) = await createStation('محطة توزيع باء', 'شريك باء');
      await db.insert('workers', {
        'station_id': stationA, 'name': 'عامل ألف', 'pay_type': 'fixed', 'fixed_salary': 300,
      });
      await db.insert('workers', {
        'station_id': stationB, 'name': 'عامل باء', 'pay_type': 'fixed', 'fixed_salary': 500,
      });
      await db.update('settings', {'value': 'solar'}, 'key=?', ['system_type']);
      await db.update('settings', {'value': '1200'}, 'key=?', ['solar_hourly_rate']);
      await db.update('settings', {'value': '$pumpA'}, 'key=?', ['selected_pump_id']);

      await svc.recordIrrigation(
        stationId: stationA, pumpId: pumpA, partnerId: partnerA, partyType: 'partner',
        start: DateTime(2029, 6, 1, 8), end: DateTime(2029, 6, 1, 9),
        systemType: 'solar', waterRate: 0, litersPerHour: 0, dieselPrice: 0,
        solarRate: 1200, thirdRate: 0, cloudMinutes: 0, paidAmount: 0,
      );
      final directA = await db.query(
        "SELECT amount FROM partner_transactions WHERE partner_id=? AND reference_type='irrigation_profit'",
        args: [partnerA],
      );
      final directB = await db.query(
        "SELECT amount FROM partner_transactions WHERE partner_id=? AND reference_type='irrigation_profit'",
        args: [partnerB],
      );
      expect(directA, hasLength(1));
      expect(directB, isEmpty);

      final accountRows = await db.query("SELECT code,id FROM accounts WHERE code IN ('1000','4000')");
      final accounts = {for (final row in accountRows) '${row['code']}': row['id']};
      Future<void> addRevenue(int stationId, int amount, DateTime date) async {
        final entryId = await db.insert('journal_entries', {
          'station_id': stationId, 'date': date.toIso8601String(),
          'reference_type': 'test_station_profit', 'description': 'إيراد اختبار محطتين',
          'status': 'posted', 'created_at': DateTime.now().toIso8601String(),
        });
        await db.insert('journal_lines', {
          'journal_entry_id': entryId, 'account_id': accounts['1000'],
          'debit': amount, 'credit': 0,
        });
        await db.insert('journal_lines', {
          'journal_entry_id': entryId, 'account_id': accounts['4000'],
          'debit': 0, 'credit': amount,
        });
      }
      await addRevenue(stationA, 10000, DateTime(2030, 6, 30, 12));
      await addRevenue(stationA, 10000, DateTime(2030, 12, 31, 12));
      await addRevenue(stationB, 20000, DateTime(2030, 12, 31, 12));

      // Partner C is registered after the June income. The audit timestamp
      // is set to July so only December's irrigation-period income can accrue.
      await db.update('settings', {'value': '$pumpA'}, 'key=?', ['selected_pump_id']);
      final partnerC = await repo.createPartner(
        name: 'شريك دخل بعد الإيراد', mode: 'shares', shares: 1,
      );
      await db.update(
        'audit_logs',
        {'created_at': DateTime(2030, 7, 1).toIso8601String()},
        "table_name='partners' AND record_id=? AND operation='create'",
        [partnerC],
      );

      final from = DateTime(2030, 1, 1), to = DateTime(2030, 12, 31);
      expect(await svc.accrueMonthlySalaries(month: DateTime(2030, 12, 1)), 1);
      final partnersA = await repo.partners();
      expect(partnersA.any((row) => row['id'] == partnerA), isTrue);
      expect(partnersA.any((row) => row['id'] == partnerC), isTrue);
      expect(partnersA.any((row) => row['id'] == partnerB), isFalse);
      final summaryA = await repo.partnerProfitSummary(from: from, to: to);
      expect(summaryA['revenue'], 20000);
      expect(summaryA['workers'], 300);
      final previewA = await repo.report('partner_profit_distribution', from: from, to: to);
      final previewById = {for (final row in previewA) (row['id'] as num).toInt(): row};
      expect(previewById[partnerA]?['share_amount'], 14850);
      expect(previewById[partnerC]?['share_amount'], 4850);
      expect(await svc.distributePartnerProfits(from: from, to: to), 2);

      await db.update('settings', {'value': '$pumpB'}, 'key=?', ['selected_pump_id']);
      expect(await svc.accrueMonthlySalaries(month: DateTime(2030, 12, 1)), 1);
      final partnersB = await repo.partners();
      expect(partnersB.any((row) => row['id'] == partnerB), isTrue);
      expect(partnersB.any((row) => row['id'] == partnerA), isFalse);
      final summaryB = await repo.partnerProfitSummary(from: from, to: to);
      expect(summaryB['revenue'], 20000);
      expect(summaryB['workers'], 500);
      // Same period key, isolated by station; station A also proves partner
      // C cannot claim the June revenue predating the registration audit.
      expect(await svc.distributePartnerProfits(from: from, to: to), 1);

      for (final expectation in [
        (stationA, partnerA, 14850),
        (stationA, partnerC, 4850),
        (stationB, partnerB, 19500),
      ]) {
        final (stationId, partnerId, expectedAmount) = expectation;
        final distribution = await db.query(
          "SELECT id,amount FROM partner_transactions WHERE partner_id=? AND reference_type='profit_distribution'",
          args: [partnerId],
        );
        expect(distribution, hasLength(1));
        expect(distribution.single['amount'], expectedAmount);
        final journal = await db.query(
          "SELECT station_id,date FROM journal_entries WHERE reference_type='partner' AND reference_id=?",
          args: [distribution.single['id']],
        );
        expect(journal.single['station_id'], stationId);
        expect('${journal.single['date']}', startsWith('2030-12-31'));
      }
    } finally {
      for (final entry in oldValues.entries) {
        await db.update('settings', {'value': entry.value}, 'key=?', [entry.key]);
      }
    }
  });

  test('إقفال سنة مكتملة يرحّل النتيجة ويمنع التعديل داخل الفترة', () async {
    final ids = await db.query("SELECT code,id FROM accounts WHERE code IN ('1000','1200','2100','2200','3000','4000','5000')");
    final account = {for (final row in ids) '${row['code']}': row['id'] as int};
    Future<int> insertEntry(String ref, DateTime date, List<Map<String, Object?>> lines) async {
      final id = await db.insert('journal_entries', {
        'station_id': 1, 'date': date.toIso8601String(), 'reference_type': 'test_$ref',
        'description': ref, 'status': 'posted', 'created_at': DateTime.now().toIso8601String(),
      });
      for (final line in lines) {
        await db.insert('journal_lines', {...line, 'journal_entry_id': id});
      }
      return id;
    }
    await insertEntry('income', DateTime(2025, 6, 1), [
      {'account_id': account['1000'], 'debit': 10000, 'credit': 0},
      {'account_id': account['4000'], 'debit': 0, 'credit': 10000},
    ]);
    await insertEntry('expense', DateTime(2025, 7, 1), [
      {'account_id': account['5000'], 'debit': 4000, 'credit': 0},
      {'account_id': account['1000'], 'debit': 0, 'credit': 4000},
    ]);
    final unreconciledBeneficiary = await db.insert('beneficiaries', {
      'station_id': 1,
      'name': 'مستفيد بلا قيد افتتاحي',
      'opening_balance': 250,
      'created_at': DateTime(2024, 12, 1).toIso8601String(),
      'updated_at': DateTime(2024, 12, 1).toIso8601String(),
    });
    await db.update('settings', {'value': '1'}, 'key=?', ['selected_pump_id']);
    final reconciliationRepo = StationRepository(db);
    final workerId = await reconciliationRepo.createWorker(
      name: 'عامل مطابقة الأستاذ', payType: 'fixed', opening: 100,
    );
    final partnerId = await reconciliationRepo.createPartner(
      name: 'شريك مطابقة الأستاذ', mode: 'shares', shares: 1, opening: 60,
    );
    final workerAccount = (await db.query(
      'SELECT id FROM accounts WHERE code=?', args: ['2100.W$workerId'],
    )).single['id'] as int;
    final partnerAccount = (await db.query(
      'SELECT id FROM accounts WHERE code=?', args: ['2200.P$partnerId'],
    )).single['id'] as int;
    final unassignedWorkerEntry = await insertEntry('worker_control_unassigned', DateTime(2024, 12, 1), [
      {'account_id': account['2100'], 'debit': 0, 'credit': 77},
      {'account_id': account['3000'], 'debit': 77, 'credit': 0},
    ]);
    final unassignedPartnerEntry = await insertEntry('partner_control_unassigned', DateTime(2024, 12, 1), [
      {'account_id': account['2200'], 'debit': 0, 'credit': 55},
      {'account_id': account['3000'], 'debit': 55, 'credit': 0},
    ]);
    await seedCashEquityForTest(1, DateTime(2025, 1, 2), 100000);
    await db.update(
      'cashboxes', {'current_balance': await cashboxBalance(1) + 1}, 'id=?', [1],
    );
    final unreconciled = await svc.previewFiscalYear(
      stationId: 1, start: DateTime(2025, 1, 1), endExclusive: DateTime(2026, 1, 1),
    );
    expect(unreconciled['valid'], false);
    expect('${unreconciled['errors']}', contains('الصناديق الحالية'));
    expect('${unreconciled['errors']}', contains('لم تُسجل مطابقة العد النقدي'));
    expect('${unreconciled['errors']}', contains('الدفاتر الفرعية'));
    final reconciliationRows = (unreconciled['subledger_reconciliation'] as List)
        .cast<Map<String, Object?>>();
    final beneficiaryMismatch = reconciliationRows.singleWhere((row) => row['kind'] == 'beneficiaries');
    final workerMismatch = reconciliationRows.singleWhere((row) => row['kind'] == 'workers');
    final partnerMismatch = reconciliationRows.singleWhere((row) => row['kind'] == 'partners');
    expect(beneficiaryMismatch['difference'], 250);
    expect(workerMismatch['difference'], -77);
    expect(partnerMismatch['difference'], -55);
    await reconcileCashboxesForTest(1);
    await insertEntry('beneficiary_opening', DateTime(2024, 12, 1), [
      {
        'account_id': account['1200'], 'beneficiary_id': unreconciledBeneficiary,
        'debit': 250, 'credit': 0,
      },
      {'account_id': account['3000'], 'debit': 0, 'credit': 250},
    ]);
    await db.update(
      'journal_lines', {'account_id': workerAccount, 'worker_id': workerId},
      'journal_entry_id=? AND account_id=?', [unassignedWorkerEntry, account['2100']],
    );
    await db.update(
      'journal_lines', {'account_id': partnerAccount, 'partner_id': partnerId},
      'journal_entry_id=? AND account_id=?', [unassignedPartnerEntry, account['2200']],
    );
    final start = DateTime(2025, 1, 1), endExclusive = DateTime(2026, 1, 1);
    await db.insert('cashboxes', {
      'station_id': 1,
      'name': 'حساب البنك للاختبار',
      'opening_balance': 0,
      'current_balance': 0,
      'currency': 'YER',
      'active': 1,
      'ledger_account_code': '1100',
    });
    final cashTargets = await svc.cashReconciliationTargets(
      stationId: 1, endExclusive: endExclusive,
    );
    expect(cashTargets.any((row) => row['source_type'] == 'bank_statement'), isTrue);
    final noBankReferenceEntries = [
      for (final target in cashTargets)
        {
          'account_code': target['account_code'],
          'actual_balance': target['book_balance'],
          'reference': '',
        },
    ];
    final journalCountBeforeReconciliation = (await db.query(
      'SELECT COUNT(*) n FROM journal_entries',
    )).single['n'];
    await expectLater(
      svc.recordCashReconciliations(
        stationId: 1, start: start, endExclusive: endExclusive, userId: 1,
        entries: noBankReferenceEntries,
      ),
      throwsArgumentError,
    );
    expect((await db.query('SELECT COUNT(*) n FROM journal_entries')).single['n'], journalCountBeforeReconciliation);
    final journalCountBeforeEvidence = (await db.query(
      'SELECT COUNT(*) n FROM journal_entries',
    )).single['n'];
    final cashBalanceBeforeEvidence = await cashboxBalance(1);
    final varianceRows = await recordCashEvidenceForTest(
      stationId: 1, start: start, endExclusive: endExclusive, userId: 1, difference: 1,
    );
    expect(varianceRows.any((row) => row['difference'] == 1), isTrue);
    expect((await db.query('SELECT COUNT(*) n FROM journal_entries')).single['n'], journalCountBeforeEvidence);
    expect(await cashboxBalance(1), cashBalanceBeforeEvidence);
    final cashVariancePreview = await svc.previewFiscalYear(
      stationId: 1, start: start, endExclusive: endExclusive,
    );
    expect(cashVariancePreview['valid'], false);
    expect('${cashVariancePreview['errors']}', contains('مطابقة النقد والبنك غير مكتملة أو بها فروق'));
    final matchedRows = await recordCashEvidenceForTest(
      stationId: 1, start: start, endExclusive: endExclusive, userId: 1,
    );
    expect(matchedRows.every((row) => row['difference'] == 0 && row['status'] == 'matched'), isTrue);
    final preview = await svc.previewFiscalYear(stationId: 1, start: start, endExclusive: endExclusive);
    expect(preview['valid'], true, reason: '${preview['errors']}');
    expect('${preview['warnings']}', contains('تقييم مخزون الديزل ماليًا غير مشمول'));
    expect(preview['income'], 10000);
    expect(preview['expenses'], 4000);
    expect(preview['net_profit'], 6000);
    final closeId = await svc.closeFiscalYear(stationId: 1, start: start, endExclusive: endExclusive, userId: 1);
    final closure = (await db.query('SELECT * FROM period_closures WHERE id=?', args: [closeId])).first;
    expect(closure['status'], 'closed');
    expect(closure['net_profit'], 6000);
    expect(closure['close_journal_entry_id'], isNotNull);
    expect(closure['reconciliation_json'], isNotNull);
    final closureSnapshot = jsonDecode('${closure['reconciliation_json']}') as Map<String, dynamic>;
    final savedSubledger = (closureSnapshot['subledger_reconciliation'] as List)
        .cast<Map<String, dynamic>>();
    expect(savedSubledger, hasLength(3));
    expect(savedSubledger.every((row) => row['difference'] == 0), isTrue);
    expect(closureSnapshot['actual_cash_reconciliation_valid'], true);
    final savedCashEvidence = (closureSnapshot['actual_cash_reconciliation'] as List)
        .cast<Map<String, dynamic>>();
    expect(savedCashEvidence.every((row) => row['evidence_status'] == 'matched'), isTrue);
    expect(savedCashEvidence.any((row) => row['source_type'] == 'bank_statement'), isTrue);
    final retained = await db.query(
      "SELECT l.debit,l.credit FROM journal_lines l JOIN accounts a ON a.id=l.account_id WHERE l.journal_entry_id=? AND a.code='3300'",
      args: [closure['close_journal_entry_id']],
    );
    expect(retained.single['debit'], 0);
    expect(retained.single['credit'], 6000);
    final report = await StationRepository(db).partnerProfitSummary(
      from: start, to: DateTime(2025, 12, 31),
    );
    expect(report['revenue'], 10000);
    expect(report['workers'], 4000);
    await expectLater(svc.closeFiscalYear(stationId: 1, start: start, endExclusive: endExclusive, userId: 1), throwsStateError);
    await expectLater(svc.addExpense(
      category: 'maintenance', title: 'محاولة بعد الإقفال', amount: 100,
      date: DateTime(2025, 8, 1), paymentMethodId: 1, cashboxId: 1,
    ), throwsStateError);
    await svc.reopenFiscalYear(closureId: closeId, userId: 1, reason: 'اختبار إعادة الفتح الموثقة');
    final reopened = (await db.query('SELECT * FROM period_closures WHERE id=?', args: [closeId])).first;
    expect(reopened['status'], 'reopened');
    expect(reopened['reopen_journal_entry_id'], isNotNull);
    await svc.addExpense(
      category: 'maintenance', title: 'مصروف بعد إعادة الفتح', amount: 100,
      date: DateTime(2025, 8, 1), paymentMethodId: 1, cashboxId: 1,
    );
    final staleCashPreview = await svc.previewFiscalYear(
      stationId: 1, start: start, endExclusive: endExclusive,
    );
    expect(staleCashPreview['valid'], false);
    expect('${staleCashPreview['errors']}', contains('تغير رصيد الدفاتر بعد المطابقة'));
    await recordCashEvidenceForTest(
      stationId: 1, start: start, endExclusive: endExclusive, userId: 1,
    );
    final reclosePreview = await svc.previewFiscalYear(stationId: 1, start: start, endExclusive: endExclusive);
    expect(reclosePreview['valid'], true, reason: '${reclosePreview['errors']}');
    expect(reclosePreview['net_profit'], 5900);
    final reclosedId = await svc.closeFiscalYear(
      stationId: 1, start: start, endExclusive: endExclusive, userId: 1,
      notes: 'إعادة إقفال بعد التسوية',
    );
    expect(reclosedId, isNot(closeId));
    final afterRecloseReport = await StationRepository(db).partnerProfitSummary(
      from: start, to: DateTime(2025, 12, 31),
    );
    expect(afterRecloseReport['revenue'], 10000);
    expect(afterRecloseReport['expenses'], 100);
  });

  test('مدير المحطة لا يستطيع تسجيل مطابقة لمحطة أخرى', () async {
    final managerId = await db.insert('app_users', {
      'station_id': 1,
      'name': 'مدير محطة الاختبار',
      'username': 'station_manager_cash_test',
      'password_hash': 'test-hash',
      'role': 'manager',
      'active': 1,
      'created_at': DateTime.now().toIso8601String(),
    });
    await expectLater(
      svc.recordCashReconciliations(
        stationId: 999,
        start: DateTime(2025, 1, 1),
        endExclusive: DateTime(2026, 1, 1),
        userId: managerId,
        entries: const [],
      ),
      throwsStateError,
    );
  });


  test('تقرير المديونيات الموحد يضم الأطراف الثلاثة باتجاه عليه الصحيح دون تغيير الصندوق', () async {
    final repo = StationRepository(db);
    final unique = DateTime.now().microsecondsSinceEpoch.toString();
    final beneficiary = await repo.createBeneficiary(name: 'ALL-DEBTS-B-$unique');
    final worker = await repo.createWorker(
      name: 'ALL-DEBTS-W-$unique', payType: 'fixed',
    );
    final partner = await repo.createPartner(
      name: 'ALL-DEBTS-P-$unique', mode: 'shares', shares: 1,
    );
    final cashBefore = await cashboxBalance(1);
    final date = DateTime(2026, 11, 7, 10);
    final end = DateTime(2026, 11, 30);
    final before = await repo.report('all_party_debts', to: end);
    Map<String, Object?> forParty(
        List<Map<String, Object?>> rows, String kind, int partyId) =>
      rows.singleWhere((r) =>
        r['party_type'] == kind && r['party_id'] == partyId);
    final b0 = (forParty(before, 'beneficiary', beneficiary)['balance'] as num).round();
    final w0 = (forParty(before, 'worker', worker)['balance'] as num).round();
    final p0 = (forParty(before, 'partner', partner)['balance'] as num).round();

    await svc.addPreviousPartyDebt(
      partyType: 'beneficiary', partyId: beneficiary,
      amount: 1300, date: date, notes: 'اختبار مديونية مستفيد',
    );
    await svc.addPreviousPartyDebt(
      partyType: 'worker', partyId: worker,
      amount: 2400, date: date, notes: 'اختبار مديونية عامل',
    );
    await svc.addPreviousPartyDebt(
      partyType: 'partner', partyId: partner,
      amount: 3500, date: date, notes: 'اختبار مديونية شريك',
    );
    final after = await repo.report('all_party_debts', to: end);
    expect(forParty(after, 'beneficiary', beneficiary)['balance'], b0 + 1300);
    expect(forParty(after, 'worker', worker)['balance'], w0 + 2400);
    expect(forParty(after, 'partner', partner)['balance'], p0 + 3500);
    expect((await svc.workerBalance(worker))['balance'], -2400);
    expect((await svc.partnerBalance(partner))['balance'], -3500);

    // Use the same existing statement columns as beneficiary debts.
    // No separate prior-debt column and no duplicate journal posting.
    expect(ReportService.reportColumns['worker_transactions'],
        ['date', 'description', 'lah', 'alayh', 'balance']);
    expect(ReportService.reportColumns['partner_accounts'],
        ['date', 'description', 'lah', 'alayh', 'balance']);
    expect(ReportService.reportColumns['all_party_debts'],
        ['party_type', 'name', 'balance']);
    final workerStatement = await repo.report('worker_transactions',
        workerId: worker);
    final partnerStatement = await repo.report('partner_accounts',
        partnerId: partner);
    final workerDebitRow = workerStatement.singleWhere(
      (row) => row['type'] == 'previous_receivable',
    );
    final partnerDebitRow = partnerStatement.singleWhere(
      (row) => row['type'] == 'previous_receivable',
    );
    expect(workerDebitRow['lah'], 0);
    expect(workerDebitRow['alayh'], 2400);
    expect(workerDebitRow['signed_amount'], -2400);
    expect('${workerDebitRow['description']}', contains('إضافة مديونية سابقة'));
    expect('${workerDebitRow['description']}', contains('اختبار مديونية عامل'));
    expect(partnerDebitRow['lah'], 0);
    expect(partnerDebitRow['alayh'], 3500);
    expect(partnerDebitRow['signed_amount'], -3500);
    expect('${partnerDebitRow['description']}', contains('إضافة مديونية سابقة'));
    expect('${partnerDebitRow['description']}', contains('اختبار مديونية شريك'));
    expect(workerDebitRow.containsKey('previous_debt_total'), isFalse);
    expect(partnerDebitRow.containsKey('previous_debt_total'), isFalse);

    for (final party in [('worker', worker, 2400),
                         ('partner', partner, 3500)]) {
      final statement = await repo.partyLedgerStatementData(
        kind: party.$1, id: party.$2,
      );
      final movement = (statement['rows'] as List)
          .cast<Map<String,Object?>>()
          .singleWhere((row) =>
              row['debit'] == party.$3 &&
              row['alayh'] == party.$3);
      expect(movement['lah'], 0);
      expect(statement['closing_balance'], -party.$3);
      expect(movement.containsKey('payment_method_name'), isTrue);
    }
    expect(
      (await repo.report('debts', to: end))
          .any((row) => row['id'] == worker && row['name'] == 'ALL-DEBTS-W-$unique'),
      isFalse,
    );
    expect(
      (await repo.report('partner_accounts', partnerId: partner))
          .any((row) => row['type'] == 'previous_receivable'
              && row['alayh'] == 3500),
      isTrue,
    );
    expect(
      (await repo.report('worker_transactions', workerId: worker))
          .any((row) => row['type'] == 'previous_receivable'
              && row['alayh'] == 2400),
      isTrue,
    );
    expect(await cashboxBalance(1), cashBefore);
    // The same date cutoff must not include later debt postings.
    final beforeDebtDate = await repo.report(
      'all_party_debts', to: DateTime(2026, 11, 6),
    );
    expect(forParty(beforeDebtDate, 'worker', worker)['balance'], w0);
    expect(forParty(beforeDebtDate, 'partner', partner)['balance'], p0);
    expect(forParty(beforeDebtDate, 'beneficiary', beneficiary)['balance'], b0);
  });

  test('مديونية العامل والشريك تخفض له أولًا ثم تزيد عليه داخل الأعمدة الأصلية', () async {
    final repo = StationRepository(db);
    final unique = DateTime.now().microsecondsSinceEpoch.toString();
    final worker = await repo.createWorker(
      name: 'DEBT-NET-W-$unique', payType: 'fixed', opening: 5000,
    );
    final partner = await repo.createPartner(
      name: 'DEBT-NET-P-$unique', mode: 'shares', shares: 1, opening: 5000,
    );
    final baselineCash = await cashboxBalance(1);
    for (final party in [('worker', worker), ('partner', partner)]) {
      final kind = party.$1;
      final id = party.$2;
      final first = DateTime.now().add(const Duration(minutes: 5));
      final second = first.add(const Duration(minutes: 1));
      final initialBalance = kind == 'worker'
          ? (await svc.workerBalance(id))['balance']
          : (await svc.partnerBalance(id))['balance'];
      expect(initialBalance, 5000);
      await svc.addPreviousPartyDebt(
        partyType: kind, partyId: id, amount: 2000,
        date: first, notes: 'دين أول',
      );
      final afterFirst = kind == 'worker'
          ? (await svc.workerBalance(id))['balance']
          : (await svc.partnerBalance(id))['balance'];
      expect(afterFirst, 3000); // 5,000 له - 2,000 عليه.
      await svc.addPreviousPartyDebt(
        partyType: kind, partyId: id, amount: 6000,
        date: second, notes: 'دين ثانٍ',
      );
      final afterSecond = kind == 'worker'
          ? (await svc.workerBalance(id))['balance']
          : (await svc.partnerBalance(id))['balance'];
      expect(afterSecond, -3000); // 3,000 له - 6,000 عليه.
      final statement = await repo.report(
        kind == 'worker' ? 'worker_transactions' : 'partner_accounts',
        workerId: kind == 'worker' ? id : null,
        partnerId: kind == 'partner' ? id : null,
      );
      final debtRows = statement
          .where((row) => row['type'] == 'previous_receivable')
          .toList();
      expect(debtRows, hasLength(2));
      expect(debtRows.map((row) => row['alayh']).toSet(), {2000, 6000});
      expect(debtRows.every((row) => row['lah'] == 0), isTrue);
      expect(debtRows.every((row) =>
          '${row['description']}'.contains('إضافة مديونية سابقة')), isTrue);
      expect(debtRows.every((row) =>
          !row.containsKey('previous_debt_total')), isTrue);
      final unified = await repo.report('all_party_debts');
      final person = unified.singleWhere((row) =>
          row['party_type'] == kind && row['party_id'] == id);
      expect(person['balance'], 3000);
    }
    expect(await cashboxBalance(1), baselineCash);
  });

  test('ترقية v17 تنشئ جداول المطابقة والحسابات العامة وسجلات الطفّي وتصل إلى الإصدار 50', () async {
    final opened = await db.db;
    await opened.execute('PRAGMA user_version=17');
    await db.close();
    final upgraded = await db.db;
    final tables = await upgraded.rawQuery(
      "SELECT name FROM sqlite_master WHERE type='table' AND name IN ('cash_reconciliations','general_accounts','general_account_transactions')",
    );
    final cashIndex = await upgraded.rawQuery(
      "SELECT name FROM sqlite_master WHERE type='index' AND name='idx_cash_rec_period'",
    );
    final generalIndex = await upgraded.rawQuery(
      "SELECT name FROM sqlite_master WHERE type='index' AND name='idx_general_account_transactions_account_date'",
    );
    final version = await upgraded.rawQuery('PRAGMA user_version');
    expect(tables.map((row) => row['name']).toSet(), containsAll({
      'cash_reconciliations',
      'general_accounts',
      'general_account_transactions',
    }));
    expect(cashIndex, isNotEmpty);
    expect(generalIndex, isNotEmpty);
    expect((version.single.values.single as num).toInt(), 52);
    final downtimeColumns = (await upgraded.rawQuery('PRAGMA table_info(downtime_records)')).map((r) => r['name']).toSet();
    expect(downtimeColumns, containsAll({'station_id','start_datetime','end_datetime','notes','created_at','updated_at'}));
    final dieselColumns = (await upgraded.rawQuery('PRAGMA table_info(diesel_movements)')).map((r) => r['name']).toSet();
    expect(dieselColumns, containsAll({'worker_id','partner_id','party_receipt','request_id'}));
    final irrigationColumns = (await upgraded.rawQuery(
      'PRAGMA table_info(irrigations)',
    )).map((row) => row['name']).toSet();
    expect(irrigationColumns, containsAll({
      'work_minute_rate_snapshot',
      'work_price_enabled_snapshot',
      'work_base_water_amount_snapshot',
      'work_difference_snapshot',
      'partner_hourly_rate_snapshot',
    }));
    final historical = await upgraded.rawQuery(
      "SELECT id,water_amount,total_amount,work_price_enabled_snapshot,work_difference_snapshot FROM irrigations WHERE status!='cancelled' LIMIT 1",
    );
    if (historical.isNotEmpty) {
      // Migration adds snapshots; it must never reprice a posted invoice.
      expect(historical.single['work_price_enabled_snapshot'], 0);
      expect(historical.single['work_difference_snapshot'], 0);
    }
  });

  test('دورة المصروف العام والخاص وإلغاء الخاص تطابق الصندوق والشريك وصافي الأرباح', () async {
    final repo = StationRepository(db);
    final partnerId = await repo.createPartner(
      name: 'شريك دورة المصروفات ${DateTime.now().microsecondsSinceEpoch}',
      mode: 'shares',
      shares: 1,
    );
    final stationId = await svc.currentStationId();
    final start = DateTime(2028, 1, 1);
    final end = DateTime(2028, 1, 31);
    const seedRevenue = 10000;
    const generalExpenseAmount = 100;
    const partnerExpenseAmount = 250;
    const cashboxId = 1;
    const paymentMethodId = 1;

    final cashBeforeSeed = await cashboxBalance(cashboxId);
    final box = await db.query(
      "SELECT COALESCE(NULLIF(ledger_account_code,''),'1000') code FROM cashboxes WHERE id=?",
      args: [cashboxId],
    );
    final cashCode = '${box.single['code']}';
    final revenueRows = await db.query(
      "SELECT id FROM accounts WHERE type='revenue' ORDER BY id LIMIT 1",
    );
    expect(revenueRows, isNotEmpty, reason: 'يجب وجود حساب إيراد في مخطط الحسابات');
    final cashRows = await db.query(
      'SELECT id FROM accounts WHERE code=? LIMIT 1',
      args: [cashCode],
    );
    expect(cashRows, isNotEmpty, reason: 'يجب ربط الصندوق بحساب أستاذ');
    final seedEntryId = await db.insert('journal_entries', {
      'station_id': stationId,
      'date': start.add(const Duration(days: 9)).toIso8601String(),
      'reference_type': 'test_expense_cycle_revenue',
      'description': 'إيراد أساس لدورة اختبار المصروفات',
      'status': 'posted',
      'created_at': DateTime.now().toIso8601String(),
    });
    await db.insert('journal_lines', {
      'journal_entry_id': seedEntryId,
      'account_id': cashRows.single['id'],
      'debit': seedRevenue,
      'credit': 0,
      'memo': 'إيراد اختبار',
    });
    await db.insert('journal_lines', {
      'journal_entry_id': seedEntryId,
      'account_id': revenueRows.single['id'],
      'debit': 0,
      'credit': seedRevenue,
      'memo': 'إيراد اختبار',
    });
    await db.update(
      'cashboxes',
      {'current_balance': cashBeforeSeed + seedRevenue},
      'id=?',
      [cashboxId],
    );

    final partnerBalanceBefore = (await svc.partnerBalance(partnerId))['balance'] as num;
    final profitBeforeExpenses = await repo.partnerProfitSummary(from: start, to: end);
    expect(profitBeforeExpenses['distributable'], seedRevenue);

    final generalId = await svc.addExpense(
      category: 'maintenance',
      title: 'اختبار مصروف عام',
      amount: generalExpenseAmount,
      date: start.add(const Duration(days: 10)),
      paymentMethodId: paymentMethodId,
      cashboxId: cashboxId,
      notes: 'اختبار آلي فقط',
    );
    final generalEntry = (await db.query(
      "SELECT id FROM journal_entries WHERE reference_type='expense' AND reference_id=? AND status='posted' ORDER BY id LIMIT 1",
      args: [generalId],
    )).single;
    final generalShareRows = await db.query(
      """SELECT COALESCE(SUM(jl.debit),0) amount
        FROM journal_lines jl JOIN accounts a ON a.id=jl.account_id
        WHERE jl.journal_entry_id=? AND jl.partner_id=? AND a.code=?
          AND jl.debit>0 AND jl.memo LIKE ?""",
      args: [
        generalEntry['id'],
        partnerId,
        '2200.P$partnerId',
        'نصيب الشريك من المصروف المشترك:%',
      ],
    );
    final generalExpenseShare = (generalShareRows.single['amount'] as num).toInt();
    expect(generalExpenseShare, greaterThan(0));
    expect(await cashboxBalance(cashboxId), cashBeforeSeed + seedRevenue - generalExpenseAmount);
    final afterGeneral = await repo.partnerProfitSummary(from: start, to: end);
    expect(afterGeneral['distributable'], seedRevenue - generalExpenseAmount);
    expect(
      (await db.query("SELECT status FROM expenses WHERE id=?", args: [generalId])).single['status'],
      'posted',
    );

    final partnerBalanceBeforePrivate = (await svc.partnerBalance(partnerId))['balance'] as num;
    final cashBeforePrivate = await cashboxBalance(cashboxId);
    final partnerExpenseId = await svc.addExpense(
      category: 'maintenance',
      title: 'اختبار مصروف خاص بالشريك',
      amount: partnerExpenseAmount,
      date: start.add(const Duration(days: 11)),
      paymentMethodId: paymentMethodId,
      cashboxId: cashboxId,
      partnerId: partnerId,
      notes: 'اختبار آلي فقط',
    );
    expect(await cashboxBalance(cashboxId), cashBeforePrivate - partnerExpenseAmount);
    expect(
      (await svc.partnerBalance(partnerId))['balance'],
      partnerBalanceBeforePrivate - partnerExpenseAmount,
    );
    final afterPrivate = await repo.partnerProfitSummary(from: start, to: end);
    expect(afterPrivate['distributable'], afterGeneral['distributable'],
        reason: 'المصروف الخاص لا يخفض الربح العام ولا يخصم مرتين');
    final partnerRows = await repo.partners();
    final partnerName = partnerRows.singleWhere((p) => p['id'] == partnerId)['name'];
    final privateReport = await repo.report(
      'partner_profit_distribution',
      from: start,
      to: end,
    );
    final privateRow = privateReport.singleWhere((r) => r['name'] == partnerName);
    expect(privateRow['partner_expenses'], partnerExpenseAmount);
    expect(privateRow['shared_expenses'], generalExpenseShare);
    expect(privateRow['net_amount'],
        (privateRow['gross_amount'] as num) - partnerExpenseAmount - generalExpenseShare);

    // The statement now separates monthly gross earnings from the shared
    // expense debit. The personal expense remains reflected in the balance
    // without being folded into the shared-expense summary.
    final statementRows = await repo.report(
      'partner_accounts',
      partnerId: partnerId,
      from: start,
      to: end,
    );
    final statementProfit = statementRows.singleWhere(
      (row) => row['type'] == 'partner_monthly_profit',
    );
    final statementSharedExpense = statementRows.singleWhere(
      (row) => row['type'] == 'partner_monthly_shared_expense',
    );
    expect(statementProfit['signed_amount'], privateRow['gross_amount']);
    expect(statementSharedExpense['signed_amount'], -generalExpenseShare);
    expect(statementSharedExpense['balance'],
        (await svc.partnerBalance(partnerId))['balance']);

    await svc.cancelExpense(partnerExpenseId, 1, 'إلغاء ضمن اختبار دورة المصروفات');
    expect(await cashboxBalance(cashboxId), cashBeforePrivate);
    expect((await svc.partnerBalance(partnerId))['balance'], partnerBalanceBeforePrivate);
    expect(
      (await db.query('SELECT status FROM expenses WHERE id=?', args: [partnerExpenseId])).single['status'],
      'cancelled',
    );
    final reversalRows = await db.query(
      "SELECT COUNT(*) c FROM journal_entries WHERE reference_type='reversal' AND reference_id IN (SELECT id FROM journal_entries WHERE reference_type='expense' AND reference_id=?)",
      args: [partnerExpenseId],
    );
    expect((reversalRows.single['c'] as num).toInt(), 1);
    final afterCancel = await repo.partnerProfitSummary(from: start, to: end);
    expect(afterCancel['distributable'], seedRevenue - generalExpenseAmount);
    final finalReport = await repo.report(
      'partner_profit_distribution',
      from: start,
      to: end,
    );
    final finalRow = finalReport.singleWhere((r) => r['name'] == privateRow['name']);
    expect(finalRow['partner_expenses'], 0);
    expect(finalRow['shared_expenses'], generalExpenseShare);
    expect(finalRow['net_amount'],
        (finalRow['gross_amount'] as num) - generalExpenseShare);
    expect(await cashboxBalance(cashboxId), cashBeforeSeed + seedRevenue - generalExpenseAmount);
    expect((await svc.partnerBalance(partnerId))['balance'], partnerBalanceBefore - generalExpenseShare);
  });


  test('دورة محاسبية كاملة: تسجيل إيراد ثم سقاية وأجور ودفع جزئي وإلغاء مصروف ومطابقة التقارير', () async {
    final repo = StationRepository(db);
    final stationId = await svc.currentStationId();
    final settings = await svc.settings();
    final pumpId = int.parse(settings['selected_pump_id']!);
    final now = DateTime.now();
    final monthStart = DateTime(now.year, now.month, 1);
    final nextMonth = DateTime(now.year, now.month + 1, 1);
    final monthEnd = nextMonth.subtract(const Duration(days: 1));
    final operationStart = DateTime(now.year, now.month, now.day, 10);
    const cashboxId = 1;
    const paymentMethodId = 1;

    // عزل الدورة عن الأطراف النشطة السابقة، ثم إعداد منظومة الاختبار.
    await db.update('workers', {'active': 0}, 'station_id=?', [stationId]);
    await db.update('partners', {'active': 0}, 'station_id=?', [stationId]);
    await db.update('settings', {'value': 'solar'}, 'key=?', ['system_type']);
    await db.update('settings', {'value': '100000'}, 'key=?', ['solar_hourly_rate']);

    final summaryBefore = await repo.partnerProfitSummary(from: monthStart, to: monthEnd);
    final cashBefore = await cashboxBalance(cashboxId);
    final box = await db.query(
      "SELECT COALESCE(NULLIF(ledger_account_code,''),'1000') code FROM cashboxes WHERE id=?",
      args: [cashboxId],
    );
    final cashCode = '${box.single['code']}';
    final ledgerCashBefore = await accountNet(cashCode);
    final pnlBeforeRows = await db.query(
      "SELECT COALESCE(SUM(CASE WHEN a.type='revenue' THEN jl.credit-jl.debit WHEN a.type='expense' THEN jl.credit-jl.debit ELSE 0 END),0) net FROM journal_lines jl JOIN journal_entries je ON je.id=jl.journal_entry_id JOIN accounts a ON a.id=jl.account_id WHERE je.station_id=? AND je.status='posted' AND je.date>=? AND je.date<?",
      args: [stationId, monthStart.toIso8601String(), nextMonth.toIso8601String()],
    );
    final pnlBefore = (pnlBeforeRows.single['net'] as num).round();

    // أولًا: تسجيل إيراد سقاية محصّل نقدًا قبل تفعيل استحقاقات العمال والشركاء.
    final revenueBeneficiary = await db.insert('beneficiaries', {
      'name': 'مستفيد إيراد دورة المحاسبة',
      'created_at': now.toIso8601String(),
      'updated_at': now.toIso8601String(),
    });
    final revenueIrrigationId = await svc.recordIrrigation(
      stationId: stationId,
      pumpId: pumpId,
      beneficiaryId: revenueBeneficiary,
      start: operationStart,
      end: operationStart.add(const Duration(hours: 1)),
      systemType: 'solar',
      waterRate: 0,
      litersPerHour: 0,
      dieselPrice: 0,
      solarRate: 0,
      thirdRate: 0,
      cloudMinutes: 0,
      paidAmount: 100000,
      paymentMethodId: paymentMethodId,
      cashboxId: cashboxId,
    );
    expect(
      (await db.query('SELECT total_amount,status FROM irrigations WHERE id=?', args: [revenueIrrigationId])).single['total_amount'],
      100000,
    );

    // ثانيًا: إنشاء عامل بالساعة وآخر بالنسبة وعامل راتب شهري وشريكين.
    final hourlyWorker = await repo.createWorker(
      name: 'اختبار دورة عامل بالساعة',
      payType: 'hourly',
      hourlyRate: 1000,
    );
    final percentageWorker = await repo.createWorker(
      name: 'اختبار دورة عامل بالنسبة',
      payType: 'percentage',
      percentageRate: 10,
    );
    final monthlyWorker = await repo.createWorker(
      name: 'اختبار دورة راتب شهري',
      payType: 'fixed',
      fixedSalary: 1500,
    );
    await repo.createPartner(name: 'اختبار دورة شريك 1', mode: 'shares', shares: 1);
    await repo.createPartner(name: 'اختبار دورة شريك 2', mode: 'shares', shares: 1);
    final irrigationBeneficiary = await db.insert('beneficiaries', {
      'name': 'مستفيد السقاية الثانية',
      'created_at': now.toIso8601String(),
      'updated_at': now.toIso8601String(),
    });

    // ثالثًا: سقاية ثانية؛ تُنشئ استحقاق الساعة 1,000 والنسبة 10,000.
    final irrigationId = await svc.recordIrrigation(
      stationId: stationId,
      pumpId: pumpId,
      beneficiaryId: irrigationBeneficiary,
      start: operationStart.add(const Duration(hours: 2)),
      end: operationStart.add(const Duration(hours: 3)),
      systemType: 'solar',
      waterRate: 0,
      litersPerHour: 0,
      dieselPrice: 0,
      solarRate: 0,
      thirdRate: 0,
      cloudMinutes: 0,
      paidAmount: 100000,
      paymentMethodId: paymentMethodId,
      cashboxId: cashboxId,
    );
    expect(
      (await db.query('SELECT total_amount,status FROM irrigations WHERE id=?', args: [irrigationId])).single['total_amount'],
      100000,
    );
    expect(await glPayable('2100', 'worker_id', hourlyWorker), 1000);
    expect(await glPayable('2100', 'worker_id', percentageWorker), 10000);

    // رابعًا: استحقاق راتب الشهر مرة واحدة فقط.
    expect(await svc.accrueMonthlySalaries(month: monthStart), 1);
    expect(await svc.accrueMonthlySalaries(month: monthStart), 0);
    expect(await glPayable('2100', 'worker_id', monthlyWorker), 1500);

    // خامسًا: دفع جزء من مستحقات عامل الساعة والراتب الشهري.
    await svc.payWorker(
      workerId: hourlyWorker,
      amount: 300,
      paymentMethodId: paymentMethodId,
      cashboxId: cashboxId,
      notes: 'دفعة جزئية ضمن اختبار الدورة',
    );
    await svc.payWorker(
      workerId: monthlyWorker,
      amount: 200,
      paymentMethodId: paymentMethodId,
      cashboxId: cashboxId,
      notes: 'دفعة جزئية ضمن اختبار الدورة',
    );

    // سادسًا: مصروف تجريبي ثم إلغاؤه؛ لا يبقى له أثر نقدي أو على صافي الربح.
    final cashBeforeExpense = await cashboxBalance(cashboxId);
    final expenseId = await svc.addExpense(
      category: 'maintenance',
      title: 'مصروف تجريبي للإلغاء ضمن الدورة',
      amount: 200,
      date: operationStart.add(const Duration(hours: 4)),
      paymentMethodId: paymentMethodId,
      cashboxId: cashboxId,
      notes: 'اختبار تكامل آلي',
    );
    expect(await cashboxBalance(cashboxId), cashBeforeExpense - 200);
    await svc.cancelExpense(expenseId, 1, 'إلغاء المصروف التجريبي في اختبار الدورة');
    expect(await cashboxBalance(cashboxId), cashBeforeExpense);
    expect(
      (await db.query('SELECT status FROM expenses WHERE id=?', args: [expenseId])).single['status'],
      'cancelled',
    );

    // مطابقة الصندوق مع الأستاذ: قبض 200,000 ناقص دفعات عمال 500.
    expect(await cashboxBalance(cashboxId), cashBefore + 199500);
    expect((await accountNet(cashCode)) - ledgerCashBefore, 199500);

    // مطابقة كشوف العمال مع أرصدة حسابات الالتزامات بعد الدفع الجزئي.
    for (final entry in [
      (hourlyWorker, 700),
      (percentageWorker, 10000),
      (monthlyWorker, 1300),
    ]) {
      final workerId = entry.$1;
      final expected = entry.$2;
      expect((await svc.workerBalance(workerId))['balance'], expected);
      expect(await glPayable('2100', 'worker_id', workerId), expected);
      final statement = await repo.workerTransactions(workerId);
      expect(statement, isNotEmpty);
      expect((statement.first['balance'] as num).round(), expected);
    }

    // مطابقة تقرير الربح والخسارة: إيراد 200,000 وأجور مستحقة 12,500.
    final summaryAfter = await repo.partnerProfitSummary(from: monthStart, to: monthEnd);
    expect((summaryAfter['revenue'] as num) - (summaryBefore['revenue'] as num), 200000);
    expect((summaryAfter['expenses'] as num), summaryBefore['expenses']);
    expect((summaryAfter['workers'] as num) - (summaryBefore['workers'] as num), 12500);
    final expectedDistributable = (
      (summaryAfter['revenue'] as num).round() -
      (summaryAfter['expenses'] as num).round() -
      (summaryAfter['workers'] as num).round()
    ).clamp(0, 1 << 62);
    expect(summaryAfter['distributable'], expectedDistributable);
    final pnlAfterRows = await db.query(
      "SELECT COALESCE(SUM(CASE WHEN a.type='revenue' THEN jl.credit-jl.debit WHEN a.type='expense' THEN jl.credit-jl.debit ELSE 0 END),0) net FROM journal_lines jl JOIN journal_entries je ON je.id=jl.journal_entry_id JOIN accounts a ON a.id=jl.account_id WHERE je.station_id=? AND je.status='posted' AND je.date>=? AND je.date<?",
      args: [stationId, monthStart.toIso8601String(), nextMonth.toIso8601String()],
    );
    expect((pnlAfterRows.single['net'] as num).round() - pnlBefore, 187500);

    // أخيرًا: ترحيل توزيع الأرباح، مع منع الاستحقاقات المباشرة من تجاوز صافي الربح.
    await svc.distributePartnerProfits(from: monthStart, to: monthEnd, userId: 1);
    final distribution = await repo.report(
      'partner_profit_distribution',
      from: monthStart,
      to: monthEnd,
    );
    final selectedRows = distribution
        .where((row) => '${row['name']}'.startsWith('اختبار دورة شريك '))
        .toList();
    expect(selectedRows.length, 2);
    final grossDistributed = selectedRows.fold<int>(
      0,
      (sum, row) => sum + ((row['gross_amount'] as num?)?.round() ?? 0),
    );
    expect(grossDistributed, lessThanOrEqualTo((summaryAfter['gross_distributable'] as num).round()));
    expect(grossDistributed, greaterThan(0));
    expect(selectedRows.every((row) => (row['net_amount'] as num) >= 0), isTrue);
  });

  test('تدقيق شجرة الحسابات يكشف الحلقة والنوع غير الصحيح ويحفظ علاقة الأب', () async {
    final repo = StationRepository(db);
    final parent = await db.insert('accounts', {
      'code': 'TEST-TREE-PARENT',
      'name': 'حساب أب للاختبار',
      'type': 'asset',
    });
    final child = await db.insert('accounts', {
      'parent_id': parent,
      'code': 'TEST-TREE-CHILD',
      'name': 'حساب فرعي للاختبار',
      'type': 'liability',
    });
    final invalidType = await db.insert('accounts', {
      'code': 'TEST-TREE-BADTYPE',
      'name': 'نوع غير صالح للاختبار',
      'type': 'not-a-ledger-type',
    });
    // محاكاة قاعدة قديمة فيها مرجع أب يتيم رغم تفعيل المفاتيح الأجنبية عادةً.
    await (await db.db).execute('PRAGMA foreign_keys=OFF');
    final orphan = await db.insert('accounts', {
      'parent_id': 999999999,
      'code': 'TEST-TREE-ORPHAN',
      'name': 'حساب يتيم للاختبار',
      'type': 'asset',
    });
    await (await db.db).execute('PRAGMA foreign_keys=ON');
    await db.update('accounts', {'parent_id': child}, 'id=?', [parent]);

    final accounts = await repo.accounts();
    final childRow = accounts.firstWhere((row) => row['id'] == child);
    expect(childRow['parent_id'], parent);
    expect(childRow['parent_code'], 'TEST-TREE-PARENT');

    final issues = await repo.accountTreeIssues();
    expect(issues.any((issue) => issue.contains('حلقة')), isTrue);
    expect(issues.any((issue) => issue.contains('حساب أب غير موجود: TEST-TREE-ORPHAN')), isTrue);
    expect(issues.any((issue) => issue.contains('نوع حساب غير صالح: TEST-TREE-BADTYPE')), isTrue);

    await db.update('accounts', {'parent_id': null}, 'id=?', [parent]);
    await db.delete('accounts', 'id=?', [child]);
    await db.delete('accounts', 'id=?', [invalidType]);
    await db.delete('accounts', 'id=?', [orphan]);
    await db.delete('accounts', 'id=?', [parent]);
  });

  test('ترحيل رصيد الشريك من ديسمبر إلى يناير مع فصل ربح ومصروفات الشهر', () async {
    final repo = StationRepository(db);
    final stationId = await svc.currentStationId();
    final settings = await svc.settings();
    final pumpId = int.parse(settings['selected_pump_id']!);
    final december = DateTime(2026, 12, 1);
    final january = DateTime(2027, 1, 1);
    final february = DateTime(2027, 2, 1);

    await db.update('partners', {'active': 0}, 'station_id=?', [stationId]);
    await db.update('workers', {'active': 0}, 'station_id=?', [stationId]);
    await db.update('settings', {'value': 'solar'}, 'key=?', ['system_type']);
    await db.update('settings', {'value': '12000'}, 'key=?', ['solar_hourly_rate']);
    await seedCashEquityForTest(stationId, december, 200000);

    final p1 = await repo.createPartner(
      name: 'اختبار ترحيل ديسمبر يناير أ',
      mode: 'shares',
      shares: 1,
    );
    final p2 = await repo.createPartner(
      name: 'اختبار ترحيل ديسمبر يناير ب',
      mode: 'shares',
      shares: 1,
    );

    Future<int> addIrrigation(DateTime date, String name) async {
      final beneficiary = await db.insert('beneficiaries', {
        'name': name,
        'created_at': date.toIso8601String(),
        'updated_at': date.toIso8601String(),
      });
      return svc.recordIrrigation(
        stationId: stationId,
        pumpId: pumpId,
        beneficiaryId: beneficiary,
        start: date.add(const Duration(hours: 8)),
        end: date.add(const Duration(hours: 9)),
        systemType: 'solar',
        waterRate: 0,
        litersPerHour: 0,
        dieselPrice: 0,
        solarRate: 12000,
        thirdRate: 0,
        cloudMinutes: 0,
        paidAmount: 0,
      );
    }

    await addIrrigation(DateTime(2026, 12, 15), 'سقاية اختبار ديسمبر');
    await addIrrigation(DateTime(2027, 1, 10), 'سقاية اختبار يناير');
    await addIrrigation(DateTime(2027, 1, 20), 'سقاية اختبار يناير الثانية');

    await svc.addExpense(
      category: 'maintenance',
      title: 'مصروف عام لشهر يناير فقط',
      amount: 4000,
      date: DateTime(2027, 1, 15, 10),
      paymentMethodId: 1,
      cashboxId: 1,
    );

    final decemberStatement = await repo.report(
      'partner_accounts',
      from: december,
      to: DateTime(2026, 12, 31),
      partnerId: p1,
    );
    final decemberOpening = decemberStatement.singleWhere(
      (row) => row['type'] == 'opening_balance',
    );
    final decemberProfit = decemberStatement
        .where((row) => row['type'] == 'partner_monthly_profit')
        .fold<int>(0, (sum, row) =>
            sum + ((row['signed_amount'] as num?)?.round() ?? 0));
    final decemberExpense = decemberStatement
        .where((row) => row['type'] == 'partner_monthly_shared_expense')
        .fold<int>(0, (sum, row) =>
            sum + ((row['signed_amount'] as num?)?.round() ?? 0));
    final decemberClosing =
        ((decemberOpening['signed_amount'] as num?)?.round() ?? 0) +
        decemberProfit + decemberExpense;

    final januaryDistribution = await repo.report(
      'partner_profit_distribution',
      from: january,
      to: DateTime(2027, 1, 31),
    );
    final januaryPartner = januaryDistribution.singleWhere(
      (row) => row['id'] == p1,
    );
    final januaryPartnerB = januaryDistribution.singleWhere(
      (row) => row['id'] == p2,
    );
    final januaryStatement = await repo.report(
      'partner_accounts',
      from: january,
      to: DateTime(2027, 1, 31),
      partnerId: p1,
    );
    final januaryOpening = januaryStatement.singleWhere(
      (row) => row['type'] == 'opening_balance',
    );
    final januaryProfit = januaryStatement
        .where((row) => row['type'] == 'partner_monthly_profit')
        .fold<int>(0, (sum, row) =>
            sum + ((row['signed_amount'] as num?)?.round() ?? 0));
    final januaryExpense = januaryStatement.singleWhere(
      (row) => row['type'] == 'partner_monthly_shared_expense',
    );
    expect(januaryOpening['signed_amount'], decemberClosing);
    expect(januaryProfit, (januaryPartner['gross_amount'] as num).round());
    expect(
      januaryExpense['signed_amount'],
      -((januaryPartner['shared_expenses'] as num).round()),
    );
    expect(januaryPartner['shared_expenses'], 2000);
    expect(januaryPartnerB['shared_expenses'], 2000);
    // This report can also include historical allocations for inactive partners
    // from other integration scenarios sharing the same in-memory test database.
    // Restrict this assertion to the two partners created by this scenario.
    expect(
      januaryDistribution
          .where((row) => row['id'] == p1 || row['id'] == p2)
          .fold<int>(
            0,
            (sum, row) =>
                sum + ((row['shared_expenses'] as num?)?.round() ?? 0),
          ),
      4000,
    );
    final januaryPdf = await ReportService(repo).pdf(
      'partner_accounts',
      from: january,
      to: DateTime(2027, 1, 31),
      partnerId: p1,
    );
    expect(januaryPdf, isNotEmpty);
    expect(String.fromCharCodes(januaryPdf.take(4)), '%PDF');

    final januaryClosing = decemberClosing + januaryProfit +
        ((januaryExpense['signed_amount'] as num).round());
    final februaryStatement = await repo.report(
      'partner_accounts',
      from: february,
      to: DateTime(2027, 2, 28),
      partnerId: p1,
    );
    final februaryOpening = februaryStatement.singleWhere(
      (row) => row['type'] == 'opening_balance',
    );
    expect(februaryOpening['signed_amount'], januaryClosing);
  });

  test('صافي الأرباح وتوزيعات الشركاء تتطابق مع السقايات والمصروفات والأستاذ وPDF مع استبعاد قيد الإقفال', () async {
    final repo = StationRepository(db);
    final stationId = await svc.currentStationId();
    final settings = await svc.settings();
    final pumpId = int.parse(settings['selected_pump_id']!);
    final start = DateTime(2035, 1, 1);
    final end = DateTime(2035, 12, 31);
    final operationDate = DateTime(2035, 3, 5, 8);

    await db.update('partners', {'active': 0}, 'station_id=?', [stationId]);
    await db.update('workers', {'active': 0}, 'station_id=?', [stationId]);
    await db.update('settings', {'value': 'solar'}, 'key=?', ['system_type']);
    await db.update('settings', {'value': '30000'}, 'key=?', ['solar_hourly_rate']);
    await seedCashEquityForTest(stationId, operationDate, 100000);

    final p1 = await repo.createPartner(name: 'اختبار صافي الربح شريك مباشر', mode: 'shares', shares: 1);
    final beneficiary = await db.insert('beneficiaries', {
      'name': 'مستفيد اختبار توزيع الأرباح',
      'created_at': operationDate.toIso8601String(),
      'updated_at': operationDate.toIso8601String(),
    });

    final irrigationId = await svc.recordIrrigation(
      stationId: stationId,
      pumpId: pumpId,
      beneficiaryId: beneficiary,
      start: operationDate,
      end: operationDate.add(const Duration(hours: 1)),
      systemType: 'solar',
      waterRate: 0,
      litersPerHour: 0,
      dieselPrice: 0,
      solarRate: 30000,
      thirdRate: 0,
      cloudMinutes: 0,
      paidAmount: 0,
    );
    expect(
      ((await db.query('SELECT total_amount FROM irrigations WHERE id=?', args: [irrigationId])).single['total_amount'] as num).round(),
      30000,
    );

    final p2 = await repo.createPartner(name: 'اختبار صافي الربح شريك ثان', mode: 'shares', shares: 1);
    final worker = await repo.createWorker(name: 'اختبار صافي الربح عامل', payType: 'hourly', hourlyRate: 1000);
    await svc.createWorkerAccrual(workerId: worker, amount: 5000, date: operationDate, hours: 5, rateSnapshot: 1000);

    final accountRows = await db.query(
      "SELECT code,id FROM accounts WHERE code IN ('1000','3300') OR type='revenue' ORDER BY code",
    );
    final accountIds = {for (final row in accountRows) '${row['code']}': (row['id'] as num).toInt()};
    final revenueAccountRows = await db.query("SELECT id FROM accounts WHERE type='revenue' ORDER BY id LIMIT 1");
    final revenueAccount = (revenueAccountRows.single['id'] as num).toInt();
    final cashAccount = accountIds['1000']!;
    final equityAccount = accountIds['3300']!;

    Future<int> insertTestEntry(String referenceType, int amount, DateTime date, {required bool creditRevenue}) async {
      final entryId = await db.insert('journal_entries', {
        'station_id': stationId,
        'date': date.toIso8601String(),
        'reference_type': referenceType,
        'description': 'قيد اختبار تقرير صافي الأرباح: $referenceType',
        'status': 'posted',
        'created_by': 1,
        'created_at': date.toIso8601String(),
      });
      await db.insert('journal_lines', {
        'journal_entry_id': entryId,
        'account_id': creditRevenue ? cashAccount : equityAccount,
        'debit': amount,
        'credit': 0,
        'memo': 'طرف مدين للاختبار',
      });
      await db.insert('journal_lines', {
        'journal_entry_id': entryId,
        'account_id': revenueAccount,
        'debit': 0,
        'credit': amount,
        'memo': 'طرف دائن للاختبار',
      });
      return entryId;
    }

    final extraRevenueEntry = await db.insert('journal_entries', {
      'station_id': stationId,
      'date': operationDate.add(const Duration(hours: 2)).toIso8601String(),
      'reference_type': 'test_profit_revenue',
      'description': 'إيراد إضافي للاختبار',
      'status': 'posted',
      'created_by': 1,
      'created_at': operationDate.toIso8601String(),
    });
    await db.insert('journal_lines', {
      'journal_entry_id': extraRevenueEntry,
      'account_id': cashAccount,
      'debit': 70000,
      'credit': 0,
      'memo': 'نقد اختبار',
    });
    await db.insert('journal_lines', {
      'journal_entry_id': extraRevenueEntry,
      'account_id': revenueAccount,
      'debit': 0,
      'credit': 70000,
      'memo': 'إيراد اختبار',
    });
    await db.update('cashboxes', {'current_balance': await cashboxBalance(1) + 70000}, 'id=?', [1]);

    await svc.addExpense(
      category: 'maintenance',
      title: 'مصروف عام لاختبار التوزيع',
      amount: 10000,
      date: operationDate.add(const Duration(hours: 3)),
      paymentMethodId: 1,
      cashboxId: 1,
    );
    await svc.addExpense(
      category: 'maintenance',
      title: 'مصروف خاص لاختبار التوزيع',
      amount: 7000,
      date: operationDate.add(const Duration(hours: 4)),
      paymentMethodId: 1,
      cashboxId: 1,
      partnerId: p1,
    );

    // قيد إقفال السنة: يجب ألا يضخم إيرادات أو صافي ربح الفترة.
    await insertTestEntry('year_close', 900000, DateTime(2035, 12, 31, 23, 59), creditRevenue: false);

    final summary = await repo.partnerProfitSummary(from: start, to: end);
    expect(summary['revenue'], 100000);
    expect(summary['expenses'], 10000);
    expect(summary['workers'], 5000);
    expect(summary['distributable'], 85000);

    final beforePosting = await repo.report('partner_profit_distribution', from: start, to: end);
    final before1 = beforePosting.singleWhere((row) => row['name'] == 'اختبار صافي الربح شريك مباشر');
    final before2 = beforePosting.singleWhere((row) => row['name'] == 'اختبار صافي الربح شريك ثان');
    expect(before1['direct_amount'], 30000);
    expect(before1['share_amount'], 32500);
    expect(before1['gross_amount'], 62500);
    expect(before1['partner_expenses'], 7000);
    expect(before1['shared_expenses'], 5000);
    expect(before1['net_amount'], 50500);
    expect(before2['direct_amount'], 0);
    expect(before2['share_amount'], 32500);
    expect(before2['shared_expenses'], 5000);
    expect(before2['net_amount'], 27500);
    expect(
      beforePosting.fold<int>(0, (sum, row) => sum + ((row['gross_amount'] as num).round())),
      95000,
    );

    await svc.distributePartnerProfits(from: start, to: end, userId: 1);
    final postedShares = await db.query(
      "SELECT COALESCE(SUM(amount),0) total FROM partner_transactions WHERE reference_type='profit_distribution' AND reference_id=?",
      args: [start.millisecondsSinceEpoch],
    );
    expect((postedShares.single['total'] as num).round(), 65000);
    final afterPosting = await repo.report('partner_profit_distribution', from: start, to: end);
    expect(afterPosting, beforePosting);
    expect(await glPayable('2200', 'partner_id', p1), 50500);
    expect(await glPayable('2200', 'partner_id', p2), 27500);
    expect((await svc.partnerBalance(p1))['balance'], 50500);
    expect((await svc.partnerBalance(p2))['balance'], 27500);

    final pdfBytes = await ReportService(repo).pdf('partner_profit_distribution', from: start, to: end);
    expect(pdfBytes, isNotEmpty);
    expect(String.fromCharCodes(pdfBytes.take(4)), '%PDF');

    // اختبار المطابقة بين التقرير العام والكشف التفصيلي بعد تسوية فائض
    // الاستحقاق المباشر: يجب أن تُخصم التسوية من إجمالي أرباح الشريك في كليهما.
    final directAccrual = (await db.query(
      "SELECT id FROM partner_transactions WHERE partner_id=? AND reference_type='irrigation_profit' AND reference_id=? ORDER BY id LIMIT 1",
      args: [p1, irrigationId],
    )).single;
    final directAccrualId = (directAccrual['id'] as num).toInt();
    final adjustmentDate = operationDate.add(const Duration(hours: 5));
    final adjustmentId = await db.insert('partner_transactions', {
      'partner_id': p1,
      'date': adjustmentDate.toIso8601String(),
      'type': 'share_adjustment',
      'amount': 5000,
      'reference_type': 'partner_profit_adjustment',
      'reference_id': directAccrualId,
      'notes': 'تسوية اختبارية لمطابقة تقارير الشركاء',
      'created_by': 1,
    });
    final partnerAccount = (await db.query(
      "SELECT id FROM accounts WHERE code=? LIMIT 1",
      args: ['2200.P$p1'],
    )).single;
    final equityAccountRow = (await db.query(
      "SELECT id FROM accounts WHERE code='3200' LIMIT 1",
    )).single;
    final adjustmentEntry = await db.insert('journal_entries', {
      'station_id': stationId,
      'date': adjustmentDate.toIso8601String(),
      'reference_type': 'partner_profit_adjustment',
      'reference_id': adjustmentId,
      'description': 'تسوية اختبارية لفائض حصة الشريك',
      'status': 'posted',
      'created_by': 1,
      'created_at': adjustmentDate.toIso8601String(),
    });
    await db.insert('journal_lines', {
      'journal_entry_id': adjustmentEntry,
      'account_id': partnerAccount['id'],
      'partner_id': p1,
      'debit': 5000,
      'credit': 0,
      'memo': 'خصم تسوية من مستحق الشريك',
    });
    await db.insert('journal_lines', {
      'journal_entry_id': adjustmentEntry,
      'account_id': equityAccountRow['id'],
      'partner_id': p1,
      'debit': 0,
      'credit': 5000,
      'memo': 'عكس فائض حصة الشريك',
    });

    final generalAfterAdjustment = await repo.report(
      'partner_profit_distribution',
      from: start,
      to: end,
    );
    final generalPartner = generalAfterAdjustment.singleWhere((row) => row['id'] == p1);
    expect(generalPartner['gross_amount'], 57500);
    expect(generalPartner['net_amount'], 45500);

    final detailedAfterAdjustment = await repo.report(
      'partner_accounts',
      from: start,
      to: end,
      partnerId: p1,
    );
    final detailedProfitRows = detailedAfterAdjustment
        .where((row) => row['type'] == 'partner_monthly_profit')
        .toList();
    final detailedSharedExpense = detailedAfterAdjustment.singleWhere(
      (row) => row['type'] == 'partner_monthly_shared_expense',
    );
    // Profit is displayed in separate monthly rows; their total must still
    // match the annual distribution, and the latest row carries the balance
    // after all preceding monthly movements.
    expect(
      detailedProfitRows.fold<int>(
        0,
        (sum, row) => sum + ((row['signed_amount'] as num?)?.round() ?? 0),
      ),
      57500,
    );
    expect(detailedProfitRows.first['balance'], 50500);
    expect(detailedSharedExpense['signed_amount'], -5000);
    // The shared expense belongs to March, so its row carries the March
    // closing balance. The annual distribution is posted in December and
    // is reflected in the final partner balance, not retroactively in March.
    expect(detailedSharedExpense['balance'], 13000);
    expect((await svc.partnerBalance(p1))['balance'], 45500);

    // الفترة المقفلة فعليًا يجب أن تمنع ترحيل توزيع جديد حتى لو كان التقرير قابلًا للعرض.
    final closedStart = DateTime(2034, 1, 1);
    final closedEndExclusive = DateTime(2035, 1, 1);
    await db.insert('period_closures', {
      'station_id': stationId,
      'period_start': closedStart.toIso8601String(),
      'period_end': closedEndExclusive.subtract(const Duration(microseconds: 1)).toIso8601String(),
      'period_end_exclusive': closedEndExclusive.toIso8601String(),
      'closed_at': operationDate.toIso8601String(),
      'closed_by': 1,
      'opening_transfer': 0,
      'net_profit': 0,
      'status': 'closed',
    });
    await expectLater(
      svc.distributePartnerProfits(from: closedStart, to: closedEndExclusive.subtract(const Duration(days: 1)), userId: 1),
      throwsStateError,
    );
  });

  test('رفض الاستحقاقات اليدوية ذات المبلغ الصفري أو السالب والطرف غير الموجود', () async {
    final worker = await db.insert('workers', {
      'name': 'عامل تحقق مبلغ الاستحقاق',
      'pay_type': 'fixed',
    });
    final partner = await db.insert('partners', {
      'name': 'شريك تحقق مبلغ الحصة',
      'ownership_mode': 'shares',
      'shares_count': 1,
    });
    final workerCountBefore = (await db.query(
      'SELECT COUNT(*) c FROM worker_transactions WHERE worker_id=?',
      args: [worker],
    )).single['c'];
    final partnerCountBefore = (await db.query(
      'SELECT COUNT(*) c FROM partner_transactions WHERE partner_id=?',
      args: [partner],
    )).single['c'];

    for (final amount in [0, -1]) {
      await expectLater(
        svc.createWorkerAccrual(workerId: worker, amount: amount, date: DateTime(2042, 1, 1)),
        throwsA(isA<ArgumentError>()),
      );
      await expectLater(
        svc.createPartnerShare(partnerId: partner, amount: amount, date: DateTime(2042, 1, 1)),
        throwsA(isA<ArgumentError>()),
      );
    }
    await expectLater(
      svc.createWorkerAccrual(workerId: -999, amount: 100, date: DateTime(2042, 1, 1)),
      throwsStateError,
    );
    await expectLater(
      svc.createPartnerShare(partnerId: -999, amount: 100, date: DateTime(2042, 1, 1)),
      throwsStateError,
    );

    expect(
      (await db.query('SELECT COUNT(*) c FROM worker_transactions WHERE worker_id=?', args: [worker])).single['c'],
      workerCountBefore,
    );
    expect(
      (await db.query('SELECT COUNT(*) c FROM partner_transactions WHERE partner_id=?', args: [partner])).single['c'],
      partnerCountBefore,
    );
  });

  test('منع مجموع نسب ملكية الشركاء النشطين من تجاوز 100%', () async {
    final repo = StationRepository(db);
    final p1 = await repo.createPartner(
      name: 'شريك نسبة 60',
      mode: 'percentage',
      percentage: 60,
    );
    final p2 = await repo.createPartner(
      name: 'شريك نسبة 40',
      mode: 'percentage',
      percentage: 40,
    );
    await expectLater(
      repo.createPartner(
        name: 'شريك يتجاوز الحد',
        mode: 'percentage',
        percentage: 1,
      ),
      throwsA(isA<ArgumentError>()),
    );
    await expectLater(
      repo.updatePartner(p2, {'ownership_percentage': 41}, null),
      throwsA(isA<ArgumentError>()),
    );
    final partners = await db.query(
      "SELECT id,ownership_percentage FROM partners WHERE id IN (?,?) ORDER BY id",
      args: [p1, p2],
    );
    expect((partners[0]['ownership_percentage'] as num).toDouble(), 60);
    expect((partners[1]['ownership_percentage'] as num).toDouble(), 40);
  });

  test('رفض إعدادات أجر العامل غير الصالحة عند الإنشاء والتعديل', () async {
    final repo = StationRepository(db);
    await expectLater(
      repo.createWorker(name: 'عامل نسبة سالبة', payType: 'percentage', percentageRate: -1),
      throwsA(isA<ArgumentError>()),
    );
    await expectLater(
      repo.createWorker(name: 'عامل نسبة عالية', payType: 'percentage', percentageRate: 101),
      throwsA(isA<ArgumentError>()),
    );
    await expectLater(
      repo.createWorker(name: 'عامل أجر سالب', payType: 'hourly', hourlyRate: -1),
      throwsA(isA<ArgumentError>()),
    );
    await expectLater(
      repo.createWorker(name: 'عامل نوع غير صالح', payType: 'monthly'),
      throwsA(isA<ArgumentError>()),
    );

    final worker = await repo.createWorker(
      name: 'عامل إعداد صحيح',
      payType: 'hourly',
      hourlyRate: 500,
    );
    await expectLater(
      repo.updateWorker(worker, {'hourly_rate': -10}, null),
      throwsA(isA<ArgumentError>()),
    );
    await expectLater(
      repo.updateWorker(worker, {'percentage_rate': 101}, null),
      throwsA(isA<ArgumentError>()),
    );
    final saved = (await db.query(
      'SELECT hourly_rate,percentage_rate FROM workers WHERE id=?',
      args: [worker],
    )).single;
    expect((saved['hourly_rate'] as num).round(), 500);
    expect((saved['percentage_rate'] as num).toDouble(), 0);
  });

  test('يدعم عدد حصص الشريك الكسري في الإنشاء والتعديل والتخزين', () async {
    final repo = StationRepository(db);
    final partner = await repo.createPartner(
      name: 'شريك حصص كسرية',
      mode: 'shares',
      shares: 1.5,
    );
    var saved = (await db.query(
      'SELECT shares_count FROM partners WHERE id=?',
      args: [partner],
    )).single;
    expect((saved['shares_count'] as num).toDouble(), 1.5);

    await repo.updatePartner(partner, {'shares_count': 2.5}, null);
    saved = (await db.query(
      'SELECT shares_count FROM partners WHERE id=?',
      args: [partner],
    )).single;
    expect((saved['shares_count'] as num).toDouble(), 2.5);

    await expectLater(
      repo.createPartner(name: 'شريك حصص غير صالحة', mode: 'shares', shares: 0),
      throwsA(isA<ArgumentError>()),
    );
  });

  test('خفض الاستحقاقات المباشرة المتجاوزة للربح يحافظ على التساوي', () {
    final scaled = AccountingCalculations.scaleAmountsToTotal(
      amounts: {101: 9000, 202: 9000},
      target: 1000,
    );
    expect(scaled[101], 500);
    expect(scaled[202], 500);
    expect(scaled[101], scaled[202]);
    expect(scaled.values.fold<int>(0, (sum, amount) => sum + amount), 1000);
  });

  test('تقريب نسب الشركاء لا يوزع أكثر من مبلغ السقاية', () {
    final allocations = AccountingCalculations.partnerDistributionAmounts(
      distributable: 2,
      partners: [
        {'id': 1, 'ownership_mode': 'percentage', 'ownership_percentage': 33.33},
        {'id': 2, 'ownership_mode': 'percentage', 'ownership_percentage': 33.33},
        {'id': 3, 'ownership_mode': 'percentage', 'ownership_percentage': 33.33},
      ],
    );
    expect(allocations.values.fold<int>(0, (sum, value) => sum + value), lessThanOrEqualTo(2));
  });

  test('كشف الشريك القديم يميز عكس السقاية عن عكس استحقاق الربح ولو تساوى المبلغ', () async {
    final repo = StationRepository(db);
    final partner = await db.insert('partners', {
      'name': 'شريك عكس قديم',
      'ownership_mode': 'shares',
      'shares_count': 1,
      'active': 0,
    });
    await db.insert('partner_transactions', {
      'partner_id': partner,
      'date': DateTime(2044, 1, 1).toIso8601String(),
      'type': 'irrigation',
      'amount': 6000,
      'reference_type': 'irrigation',
      'reference_id': 77,
      'notes': 'سقاية على حساب الشريك',
    });
    await db.insert('partner_transactions', {
      'partner_id': partner,
      'date': DateTime(2044, 1, 1).toIso8601String(),
      'type': 'share_accrual',
      'amount': 6000,
      'reference_type': 'irrigation_profit',
      'reference_id': 77,
      'notes': 'حصة أرباح السقاية',
    });
    await db.insert('partner_transactions', {
      'partner_id': partner,
      'date': DateTime(2044, 1, 2).toIso8601String(),
      'type': 'irrigation_reversal',
      'amount': 6000,
      'reference_type': 'irrigation_cancel',
      'reference_id': 77,
      'notes': 'عكس سقاية الشريك رقم 77: اختبار',
    });
    await db.insert('partner_transactions', {
      'partner_id': partner,
      'date': DateTime(2044, 1, 2).toIso8601String(),
      'type': 'irrigation_reversal',
      'amount': 6000,
      'reference_type': 'irrigation_cancel',
      'reference_id': 77,
      'notes': 'عكس نصيب الشريك من السقاية رقم 77: اختبار',
    });

    final rows = await repo.partnerTransactions(partner);
    final directReversal = rows.singleWhere(
      (row) => '${row['notes']}'.startsWith('عكس سقاية الشريك'),
    );
    final profitReversal = rows.singleWhere(
      (row) => '${row['notes']}'.startsWith('عكس نصيب الشريك'),
    );
    expect((directReversal['signed_amount'] as num).round(), 6000);
    expect((profitReversal['signed_amount'] as num).round(), -6000);
    expect(rows.first['balance'], 0);
  });

  test('سلفة الديزل اليدوية تخصم من المخزون وتعود عند الإلغاء دون مضاعفة أثر الأستاذ', () async {
    final beforeStock = await svc.dieselStock();
    if (beforeStock < 5) {
      await svc.addDieselMovement(
        kind: 'receipt',
        liters: 10,
        unitPrice: 0,
        date: DateTime.now(),
      );
    }
    final repo = StationRepository(db);
    final beneficiary = await repo.createBeneficiary(name: 'مستفيد سلفة الديزل');
    final stockBeforeAdvance = await svc.dieselStock();
    final inventoryBefore = await accountNet('1300');
    final advanceDate = DateTime.now();
    await expectLater(
      svc.addDieselMovement(
        beneficiaryId: beneficiary,
        kind: 'advance',
        liters: stockBeforeAdvance + 1,
        unitPrice: 100,
        date: advanceDate,
      ),
      throwsStateError,
    );
    expect(await svc.dieselStock(), closeTo(stockBeforeAdvance, 0.0001));
    await svc.addDieselMovement(
      beneficiaryId: beneficiary,
      kind: 'advance',
      liters: 5,
      unitPrice: 100,
      date: advanceDate,
    );
    expect(await svc.dieselStock(), closeTo(stockBeforeAdvance - 5, 0.0001));
    expect((await repo.dieselWarning())['stock'], closeTo(stockBeforeAdvance - 5, 0.0001));
    expect(await accountNet('1300'), inventoryBefore - 500);

    final movement = (await db.query(
      "SELECT id FROM diesel_movements WHERE beneficiary_id=? AND kind='advance' AND irrigation_id IS NULL ORDER BY id DESC LIMIT 1",
      args: [beneficiary],
    )).single;
    await svc.cancelDieselMovement((movement['id'] as num).toInt(), 1, 'سلفة اختبارية');
    expect(await svc.dieselStock(), closeTo(stockBeforeAdvance, 0.0001));
    expect(await accountNet('1300'), inventoryBefore);
  });

  test('رفض سعر ديزل سالب أو كمية غير صالحة قبل إنشاء حركة', () async {
    final before = (await db.query('SELECT COUNT(*) c FROM diesel_movements')).single['c'];
    await expectLater(
      svc.addDieselMovement(
        kind: 'advance',
        liters: 5,
        unitPrice: -1,
        date: DateTime.now(),
      ),
      throwsA(isA<ArgumentError>()),
    );
    await expectLater(
      svc.addDieselMovement(
        kind: 'advance',
        liters: double.nan,
        unitPrice: 100,
        date: DateTime.now(),
      ),
      throwsA(isA<ArgumentError>()),
    );
    expect((await db.query('SELECT COUNT(*) c FROM diesel_movements')).single['c'], before);
  });

  test('تصحيح مخزون الديزل ينشئ قيدًا ماليًا قابلًا للعكس', () async {
    final stockBefore = await svc.dieselStock();
    final inventoryBefore = await accountNet('1300');
    final fuelExpenseBefore = await accountNet('5010');
    final date = DateTime.now();
    await svc.addDieselMovement(
      kind: 'correction',
      liters: 2,
      unitPrice: 100,
      date: date,
      notes: 'تصحيح مخزون اختبار',
    );
    expect(await svc.dieselStock(), closeTo(stockBefore + 2, 0.0001));
    expect(await accountNet('1300'), inventoryBefore + 200);
    expect(await accountNet('5010'), fuelExpenseBefore - 200);
    final movement = (await db.query(
      "SELECT id FROM diesel_movements WHERE kind='correction' AND notes='تصحيح مخزون اختبار' ORDER BY id DESC LIMIT 1",
    )).single;
    await svc.cancelDieselMovement((movement['id'] as num).toInt(), 1, 'إلغاء تصحيح اختباري');
    expect(await svc.dieselStock(), closeTo(stockBefore, 0.0001));
    expect(await accountNet('1300'), inventoryBefore);
    expect(await accountNet('5010'), fuelExpenseBefore);
  });

  test('رصيد ديزل المستفيد الافتتاحي لا يزيد مخزون المحطة', () async {
    final repo = StationRepository(db);
    final stationStockBefore = await svc.dieselStock();
    final movementCountBefore = (await db.query(
      "SELECT COUNT(*) c FROM diesel_movements WHERE kind='opening_balance'",
    )).single['c'];
    final beneficiary = await repo.createBeneficiary(
      name: 'مستفيد رصيد ديزل افتتاحي',
      openingDiesel: 12,
    );
    expect(await svc.dieselStock(), closeTo(stationStockBefore, 0.0001));
    expect(
      (await db.query(
        "SELECT opening_diesel_liters FROM beneficiaries WHERE id=?",
        args: [beneficiary],
      )).single['opening_diesel_liters'],
      12,
    );
    expect(
      (await db.query(
        "SELECT COUNT(*) c FROM diesel_movements WHERE kind='opening_balance'",
      )).single['c'],
      movementCountBefore,
    );
    await expectLater(
      repo.deleteBeneficiary(beneficiary, 1, 'اختبار رصيد الديزل'),
      throwsStateError,
    );
  });

  test('تعديل رصيد المستفيد يرفض الكسور ولا يغيّر الحقل أو الأستاذ', () async {
    final repo = StationRepository(db);
    final beneficiary = await repo.createBeneficiary(
      name: 'مستفيد رصيد صحيح',
      opening: 250,
    );
    final ledgerBefore = await glPayable('1200', 'beneficiary_id', beneficiary);
    await expectLater(
      repo.updateBeneficiary(beneficiary, {'opening_balance': 250.5}, 1),
      throwsA(isA<ArgumentError>()),
    );
    final saved = (await db.query(
      'SELECT opening_balance FROM beneficiaries WHERE id=?',
      args: [beneficiary],
    )).single;
    expect((saved['opening_balance'] as num).round(), 250);
    expect(await glPayable('1200', 'beneficiary_id', beneficiary), ledgerBefore);
  });

  test('استحقاقات السقاية للشركاء لا تتجاوز المبلغ بسبب تقريب النسب', () async {
    await useSolar6000();
    await db.update('settings', {'value': '2'}, 'key=?', ['solar_hourly_rate']);
    await db.update('partners', {'active': 0}, 'id>?', [0]);
    await db.update('workers', {'active': 0}, 'id>?', [0]);
    final repo = StationRepository(db);
    for (var i = 0; i < 3; i++) {
      await repo.createPartner(
        name: 'شريك تقريب $i',
        mode: 'percentage',
        percentage: 33.33,
      );
    }
    final beneficiary = await repo.createBeneficiary(name: 'مستفيد تقريب النسب');
    final start = DateTime(2046, 1, 1, 8);
    final irrigationId = await svc.recordIrrigation(
      stationId: 1,
      pumpId: 1,
      beneficiaryId: beneficiary,
      start: start,
      end: start.add(const Duration(hours: 1)),
      systemType: 'solar',
      waterRate: 0,
      litersPerHour: 0,
      dieselPrice: 0,
      solarRate: 0,
      thirdRate: 0,
      cloudMinutes: 0,
      paidAmount: 0,
    );
    final accruals = await db.query(
      "SELECT COALESCE(SUM(amount),0) total FROM partner_transactions WHERE reference_type='irrigation_profit' AND reference_id=?",
      args: [irrigationId],
    );
    expect((accruals.single['total'] as num).round(), lessThanOrEqualTo(2));
    // التقريب لأسفل لكل شريك قد يترك مبلغًا صغيرًا غير موزع؛ لا نرفع الحصص لتعويضه.
    expect((accruals.single['total'] as num).round(), 0);
  });

  test('رصيد العامل يستعيد حركاته القديمة عند غياب قيود الأستاذ مع اتجاه عكس صحيح', () async {
    final worker = await db.insert('workers', {
      'name': 'عامل حركات قديمة',
      'pay_type': 'fixed',
    });
    Future<void> movement(String type, int amount, String notes, {String? referenceType, int? referenceId}) async {
      await db.insert('worker_transactions', {
        'worker_id': worker,
        'date': DateTime(2047, 1, 1).toIso8601String(),
        'type': type,
        'amount': amount,
        'notes': notes,
        'reference_type': referenceType,
        'reference_id': referenceId,
      });
    }
    await movement('accrual', 1000, 'استحقاق قديم');
    await movement('irrigation', 300, 'خصم قيمة سقاية من حساب العامل', referenceType: 'irrigation', referenceId: 801);
    await movement('irrigation_reversal', 300, 'عكس سقاية العامل من السقاية رقم 801');
    await movement('irrigation', 100, 'استحقاق بالساعة من السقاية', referenceType: 'irrigation', referenceId: 802);
    await movement('irrigation_reversal', 100, 'عكس استحقاق العامل من السقاية رقم 802');
    await movement('payment', 200, 'دفعة قديمة');
    await movement('payment_reversal', 50, 'عكس دفعة قديمة');
    expect((await svc.workerBalance(worker))['balance'], 850);
    final repo = StationRepository(db);
    final statement = await repo.workerTransactions(worker);
    expect(statement, hasLength(7));
    expect((statement.first['balance'] as num).round(), 850);
    await expectLater(
      repo.deleteWorker(worker, 1, 'له رصيد قديم'),
      throwsStateError,
    );
  });

  test('ملخص الشريك يستبعد الدفعات الملغاة من إجمالي المدفوع', () async {
    final repo = StationRepository(db);
    final partner = await repo.createPartner(
      name: 'شريك ملخص الدفعات الملغاة',
      mode: 'shares',
      shares: 1,
    );
    await svc.createPartnerShare(partnerId: partner, amount: 1000, date: DateTime.now());
    await db.update('cashboxes', {'current_balance': 100000}, 'id=?', [1]);
    final payment = await svc.payPartner(
      partnerId: partner,
      amount: 200,
      paymentMethodId: 1,
      cashboxId: 1,
    );
    final before = await repo.partyFinancialSummary('partner', partner);
    expect(before['paid'], 200);
    expect(before['earnings'], 1000);
    await svc.cancelPayment(payment, 1, 'اختبار إلغاء الدفعة');
    final after = await repo.partyFinancialSummary('partner', partner);
    expect(after['paid'], 0);
    expect(after['earnings'], 1000);
    expect(after['balance'], 1000);
  });

  test('ملخص دخل العامل يعكس استحقاق السقاية الملغاة ولا يتركه ضمن الأرباح', () async {
    await useSolar6000();
    await db.update('workers', {'active': 0}, 'id>? ', [0]);
    await db.update('partners', {'active': 0}, 'id>? ', [0]);
    final repo = StationRepository(db);
    final worker = await repo.createWorker(
      name: 'عامل استحقاق ملغى',
      payType: 'hourly',
      hourlyRate: 500,
    );
    final beneficiary = await repo.createBeneficiary(name: 'مستفيد سقاية ملغاة');
    final start = DateTime(2048, 2, 1, 8);
    final irrigation = await svc.recordIrrigation(
      stationId: 1,
      pumpId: 1,
      beneficiaryId: beneficiary,
      operatorWorkerId: worker,
      start: start,
      end: start.add(const Duration(hours: 1)),
      systemType: 'solar',
      waterRate: 0,
      litersPerHour: 0,
      dieselPrice: 0,
      solarRate: 0,
      thirdRate: 0,
      // نصف مدة السقاية غيم؛ أجر العامل يجب أن يعتمد على 30 دقيقة صافية فقط.
      cloudMinutes: 30,
      paidAmount: 0,
    );
    final irrigationRow = await db.query(
      'SELECT minutes,cloud_minutes,chargeable_minutes FROM irrigations WHERE id=?',
      args: [irrigation],
    );
    expect(irrigationRow.single['minutes'], 60);
    expect(irrigationRow.single['cloud_minutes'], 30);
    expect(irrigationRow.single['chargeable_minutes'], 30);
    final before = await repo.partyFinancialSummary('worker', worker);
    expect(before['earnings'], 250);
    final statementBefore = await repo.report('worker_transactions', workerId: worker);
    expect(
      statementBefore.singleWhere((row) => row['type'] == 'worker_income_total')['signed_amount'],
      250,
      reason: 'إجمالي دخل كشف العامل يجب أن يستخدم الدقائق الصافية بعد الغيم',
    );
    await svc.cancelIrrigation(irrigation, 1, 'اختبار إلغاء استحقاق العامل');
    final after = await repo.partyFinancialSummary('worker', worker);
    expect(after['earnings'], 0);
    expect(after['balance'], 0);
    final statementAfter = await repo.report('worker_transactions', workerId: worker);
    expect(
      statementAfter.singleWhere((row) => row['type'] == 'worker_income_total')['signed_amount'],
      0,
      reason: 'كشف العامل يجب أن يطرح الاستحقاق الذي عكسه إلغاء السقاية',
    );
  });

  test('دفتر التسوية مستقل ولا يغيّر الأستاذ أو الصندوق', () async {
    final reconciliation = ReconciliationService(db);
    final month = DateTime(2098, 3, 1);
    final cashBefore = await cashboxBalance(1);
    final journalBefore = (await db.query('SELECT COUNT(*) n FROM journal_entries')).single['n'];
    await reconciliation.saveMonth(
      month: month,
      openingBalance: 1000,
      manualPaid: 1300,
      openingDetails: 'يناير 2098: 400 ريال\nفبراير 2098: 600 ريال',
      userId: 1,
    );
    final result = await reconciliation.loadMonth(month);
    expect(result['opening_balance'], 1000);
    expect(result['manual_paid'], 1300);
    expect(result['closing_balance'], -300);
    expect(result['opening_details'], contains('يناير 2098'));
    expect(await cashboxBalance(1), cashBefore);
    expect(
      (await db.query('SELECT COUNT(*) n FROM journal_entries')).single['n'],
      journalBefore,
    );

    // أرباح شهر غير محفوظ بين تسويتين يجب أن تدخل في الرصيد المرحّل للشهر التالي.
    final repo = StationRepository(db);
    final partner = await repo.createPartner(
      name: 'شريك اختبار ترحيل الأشهر المتجاوزة',
      mode: 'shares',
      shares: 1,
    );
    await svc.createPartnerShare(
      partnerId: partner,
      amount: 500,
      date: DateTime(2098, 4, 10),
    );
    final june = await reconciliation.loadMonth(DateTime(2098, 6, 1));
    expect(june['opening_balance'], -300 + 500);
    final history = (june['history'] as List).cast<Map<String, Object?>>();
    final april = history.singleWhere((row) => row['month_key'] == '2098-04');
    expect(april['partner_profit'], 500);
    expect(april['closing_balance'], 200);
  });

  test('النوع الثالث يستخدم سعر مصدر التشغيل المختار ويحفظ لقطته', () async {
    final keys = ['system_type', 'solar_hourly_rate', 'hybrid_diesel_hourly_rate', 'diesel_liters_per_hour', 'work_price_difference_enabled'];
    final previous = <String, String>{};
    for (final key in keys) {
      final rows = await db.query('SELECT value FROM settings WHERE key=?', args: [key]);
      previous[key] = rows.isEmpty ? '' : '${rows.first['value']}';
    }
    try {
      await db.update('settings', {'value': 'equivalent_hybrid'}, 'key=?', ['system_type']);
      await db.update('settings', {'value': '6000'}, 'key=?', ['solar_hourly_rate']);
      await db.update('settings', {'value': '2'}, 'key=?', ['diesel_liters_per_hour']);
      await db.insert('settings', {'key': 'work_price_difference_enabled', 'value': 'false', 'updated_at': DateTime.now().toIso8601String()}, conflictAlgorithm: ConflictAlgorithm.replace);
      await db.insert('settings', {
        'key': 'hybrid_diesel_hourly_rate',
        'value': '9000',
        'updated_at': DateTime.now().toIso8601String(),
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      final start = DateTime(2048, 5, 6, 8);
      final dieselParty = await db.insert('beneficiaries', {
        'name': 'مستفيد اختبار ديزل النوع الثالث',
        'diesel_liters_per_hour': 2.0,
        'created_at': start.toIso8601String(),
        'updated_at': start.toIso8601String(),
      });
      final solarParty = await db.insert('beneficiaries', {
        'name': 'مستفيد اختبار شمسي النوع الثالث',
        'diesel_liters_per_hour': 2.0,
        'created_at': start.toIso8601String(),
        'updated_at': start.toIso8601String(),
      });
      final dieselId = await svc.recordIrrigation(
        stationId: 1, pumpId: 1, beneficiaryId: dieselParty,
        start: start, end: start.add(const Duration(hours: 1)),
        systemType: 'equivalent_hybrid', waterRate: 0, litersPerHour: 0,
        dieselPrice: 0, solarRate: 0, thirdRate: 0, hybridSource: 'diesel',
        cloudMinutes: 0, paidAmount: 0,
      );
      final solarId = await svc.recordIrrigation(
        stationId: 1, pumpId: 1, beneficiaryId: solarParty,
        start: start.add(const Duration(hours: 2)),
        end: start.add(const Duration(hours: 3)),
        systemType: 'equivalent_hybrid', waterRate: 0, litersPerHour: 0,
        dieselPrice: 0, solarRate: 0, thirdRate: 0, hybridSource: 'solar',
        cloudMinutes: 15, paidAmount: 0,
      );
      final diesel = (await db.query('SELECT * FROM irrigations WHERE id=?', args: [dieselId])).single;
      final solar = (await db.query('SELECT * FROM irrigations WHERE id=?', args: [solarId])).single;
      expect(diesel['hybrid_source'], 'diesel');
      expect(diesel['hybrid_diesel_hourly_rate_snapshot'], 9000);
      expect(diesel['solar_hourly_rate_snapshot'], 0);
      expect(diesel['third_type_hourly_rate_snapshot'], 0);
      expect(diesel['total_amount'], 9000);
      expect(diesel['diesel_liters_per_hour_snapshot'], 2);
      final dieselMoves = await db.query('SELECT kind,liters FROM diesel_movements WHERE irrigation_id=? ORDER BY id', args: [dieselId]);
      expect(dieselMoves.map((row) => row['kind']).toList(), ['advance', 'consumption']);
      expect(dieselMoves.map((row) => row['liters']).toList(), [2, 2]);
      expect(solar['hybrid_source'], 'solar');
      expect(solar['solar_hourly_rate_snapshot'], 6000);
      expect(solar['hybrid_diesel_hourly_rate_snapshot'], 0);
      expect(solar['third_type_hourly_rate_snapshot'], 0);
      expect(solar['cloud_minutes'], 15);
      expect(solar['chargeable_minutes'], 45);
      expect(solar['total_amount'], 4500);
      expect(solar['diesel_liters_per_hour_snapshot'], 0);
      expect(await db.query('SELECT id FROM diesel_movements WHERE irrigation_id=?', args: [solarId]), isEmpty);
    } finally {
      for (final entry in previous.entries) {
        if (entry.value.isNotEmpty) {
          await db.update('settings', {'value': entry.value}, 'key=?', [entry.key]);
        }
      }
    }
  });


  test('استحقاق عمال النوع الثالث يتبع مصدر السقاية ويفصل حسابات الأجور', () async {
    final keys = ['system_type', 'solar_hourly_rate', 'hybrid_diesel_hourly_rate'];
    final previous = <String, String>{};
    for (final key in keys) {
      final rows = await db.query('SELECT value FROM settings WHERE key=?', args: [key]);
      previous[key] = rows.isEmpty ? '' : '${rows.first['value']}';
    }
    try {
      await db.update('settings', {'value': 'equivalent_hybrid'}, 'key=?', ['system_type']);
      await db.update('settings', {'value': '6000'}, 'key=?', ['solar_hourly_rate']);
      await db.update('settings', {'value': '6000'}, 'key=?', ['hybrid_diesel_hourly_rate']);
      await db.update('workers', {'active': 0}, 'id>? ', [0]);
      await db.update('partners', {'active': 0}, 'id>? ', [0]);
      final repo = StationRepository(db);
      final solarWorker = await repo.createWorker(name: 'عامل شمسي مصدر', payType: 'hourly', hourlyRate: 700, sourceAffiliation: 'solar');
      final dieselWorker = await repo.createWorker(name: 'عامل ديزل مصدر', payType: 'hourly', hourlyRate: 700, sourceAffiliation: 'diesel');
      final sharedWorker = await repo.createWorker(name: 'عامل مشترك مصدر', payType: 'hourly', hourlyRate: 700, sourceAffiliation: 'shared');
      final solarBefore = await accountNet('5040');
      final dieselBefore = await accountNet('5050');
      final sharedBefore = await accountNet('5000');
      final solarBeneficiary = await repo.createBeneficiary(name: 'مستفيد مصدر شمسي');
      final dieselBeneficiary = await repo.createBeneficiary(name: 'مستفيد مصدر ديزل');
      final start = DateTime(2049, 6, 12, 8);
      await svc.recordIrrigation(
        stationId: 1, pumpId: 1, beneficiaryId: solarBeneficiary,
        start: start, end: start.add(const Duration(hours: 1)),
        systemType: 'equivalent_hybrid', waterRate: 0, litersPerHour: 0,
        dieselPrice: 0, solarRate: 0, thirdRate: 0, hybridSource: 'solar',
        cloudMinutes: 0, paidAmount: 0,
      );
      await svc.recordIrrigation(
        stationId: 1, pumpId: 1, beneficiaryId: dieselBeneficiary,
        start: start.add(const Duration(hours: 2)),
        end: start.add(const Duration(hours: 3)),
        systemType: 'equivalent_hybrid', waterRate: 0, litersPerHour: 0,
        dieselPrice: 0, solarRate: 0, thirdRate: 0, hybridSource: 'diesel',
        cloudMinutes: 0, paidAmount: 0,
      );
      expect((await svc.workerBalance(solarWorker))['balance'], 700);
      expect((await svc.workerBalance(dieselWorker))['balance'], 700);
      expect((await svc.workerBalance(sharedWorker))['balance'], 1400);
      expect((await accountNet('5040')) - solarBefore, 700);
      expect((await accountNet('5050')) - dieselBefore, 700);
      expect((await accountNet('5000')) - sharedBefore, 1400);
    } finally {
      for (final entry in previous.entries) {
        if (entry.value.isNotEmpty) {
          await db.update('settings', {'value': entry.value}, 'key=?', [entry.key]);
        }
      }
    }
  });


  test('استحقاق النوع الثالث اليدوي والراتب الثابت والدفعة يحافظون على حساب المصدر', () async {
    final keys = ['system_type'];
    final previous = <String, String>{};
    for (final key in keys) {
      final rows = await db.query('SELECT value FROM settings WHERE key=?', args: [key]);
      previous[key] = rows.isEmpty ? '' : '${rows.first['value']}';
    }
    try {
      await db.update('settings', {'value': 'equivalent_hybrid'}, 'key=?', ['system_type']);
      await db.update('workers', {'active': 0}, 'id>? ', [0]);
      final repo = StationRepository(db);
      final solar = await repo.createWorker(name: 'راتب شمسي مصدر', payType: 'fixed', fixedSalary: 1000, sourceAffiliation: 'solar');
      final diesel = await repo.createWorker(name: 'راتب ديزل مصدر', payType: 'fixed', fixedSalary: 1000, sourceAffiliation: 'diesel');
      final shared = await repo.createWorker(name: 'راتب مشترك مصدر', payType: 'fixed', fixedSalary: 1000, sourceAffiliation: 'shared');
      final createPayload = await db.query("SELECT payload FROM sync_queue WHERE table_name='workers' AND record_id=? ORDER BY id DESC LIMIT 1", args: [solar]);
      expect((jsonDecode('${createPayload.single['payload']}') as Map)['source_affiliation'], 'solar');
      final beforeSolar = await accountNet('5040');
      final beforeDiesel = await accountNet('5050');
      final beforeShared = await accountNet('5000');

      await svc.accrueMonthlySalaries(month: DateTime(2051, 2, 1));
      await svc.createWorkerAccrualBatch(
        amounts: {solar: 200, diesel: 200, shared: 200},
        from: DateTime(2051, 3, 1),
        to: DateTime(2051, 3, 31),
        date: DateTime(2051, 3, 31),
        periodKey: 'P3CTEST205103',
        periodLabel: 'مارس 2051',
      );
      await svc.createWorkerAccrual(
        workerId: solar,
        amount: 50,
        date: DateTime(2051, 4, 1),
        memo: 'استحقاق يدوي للاختبار',
      );

      expect((await accountNet('5040')) - beforeSolar, 1250);
      expect((await accountNet('5050')) - beforeDiesel, 1200);
      // A shared hybrid worker has two independently configured fixed wages:
      // the monthly solar + diesel salaries are both due, plus the batch accrual.
      expect((await accountNet('5000')) - beforeShared, 2200);
      final summary = await repo.partnerProfitSummary(from: DateTime(2051, 2, 1), to: DateTime(2051, 4, 1));
      expect(summary['workers'], 4650);
      await repo.updateWorker(diesel, {'source_affiliation': 'shared'}, null);
      final updatePayload = await db.query("SELECT payload FROM sync_queue WHERE table_name='workers' AND record_id=? ORDER BY id DESC LIMIT 1", args: [diesel]);
      expect((jsonDecode('${updatePayload.single['payload']}') as Map)['source_affiliation'], 'shared');

      final cashBefore = await cashboxBalance(1);
      final solarExpenseBeforePayment = await accountNet('5040');
      await svc.payWorker(
        workerId: solar,
        amount: 400,
        paymentMethodId: 1,
        cashboxId: 1,
      );
      expect(await cashboxBalance(1), cashBefore - 400);
      expect(await accountNet('5040'), solarExpenseBeforePayment);
      expect((await svc.workerBalance(solar))['balance'], 850);
    } finally {
      if (previous['system_type']!.isNotEmpty) {
        await db.update('settings', {'value': previous['system_type']}, 'key=?', ['system_type']);
      }
    }
  });

  test('عكس استحقاق السقاية يستخدم حساب المصروف الأصلي بعد تغيير مصدر العامل', () async {
    final rows = await db.query("SELECT key,value FROM settings WHERE key IN ('system_type','solar_hourly_rate')");
    final previous = {for (final row in rows) '${row['key']}': '${row['value']}'};
    try {
      await db.update('settings', {'value': 'equivalent_hybrid'}, 'key=?', ['system_type']);
      await db.update('settings', {'value': '6000'}, 'key=?', ['solar_hourly_rate']);
      await db.update('workers', {'active': 0}, 'id>? ', [0]);
      await db.update('partners', {'active': 0}, 'id>? ', [0]);
      final repo = StationRepository(db);
      final worker = await repo.createWorker(
        name: 'عامل يتغير مصدره بعد الاستحقاق',
        payType: 'hourly',
        hourlyRate: 700,
        sourceAffiliation: 'solar',
      );
      final beneficiary = await repo.createBeneficiary(name: 'مستفيد اختبار عكس المصدر');
      final solarBefore = await accountNet('5040');
      final dieselBefore = await accountNet('5050');
      final start = DateTime(2052, 7, 12, 8);
      final irrigationId = await svc.recordIrrigation(
        stationId: 1,
        pumpId: 1,
        beneficiaryId: beneficiary,
        start: start,
        end: start.add(const Duration(hours: 1)),
        systemType: 'equivalent_hybrid',
        waterRate: 0,
        litersPerHour: 0,
        dieselPrice: 0,
        solarRate: 0,
        thirdRate: 0,
        hybridSource: 'solar',
        cloudMinutes: 0,
        paidAmount: 0,
      );
      expect((await accountNet('5040')) - solarBefore, 700);
      await repo.updateWorker(worker, {'source_affiliation': 'diesel'}, null);
      await svc.cancelIrrigation(irrigationId, 1, 'اختبار عكس حساب المصدر التاريخي');
      expect(await accountNet('5040'), solarBefore);
      expect(await accountNet('5050'), dieselBefore);
      expect((await svc.workerBalance(worker))['balance'], 0);
    } finally {
      for (final entry in previous.entries) {
        await db.update('settings', {'value': entry.value}, 'key=?', [entry.key]);
      }
    }
  });

  test('التقرير الشهري يفصل إيراد السقايات عن المقبوض وعن مديونية الرعية', () async {
    await useSolar6000();
    await db.update('workers', {'active': 0}, 'id>?', [0]);
    await db.update('partners', {'active': 0}, 'id>?', [0]);
    final repo = StationRepository(db);
    // Use the configured pump (recordIrrigation enforces it) and an isolated
    // historical month to avoid both pump collisions and test fixture dates.
    final settings = await svc.settings();
    final testPumpId = int.parse(settings['selected_pump_id']!);
    // Keep both irrigation and payment in the current report month. Use a
    // fixed midday slot on day 15, safely inside the solar operating window,
    // and extend the report through month-end so current-date payments are included.
    final current = DateTime.now();
    final now = DateTime(current.year, current.month, 15, 12);
    final reportEnd = DateTime(current.year, current.month + 1, 0, 23, 59, 59);
    final monthStart = DateTime(current.year, current.month, 1);
    // Other integration tests or seeded fixtures may already occupy the
    // preferred midday slot. Select a free one-hour slot within the same
    // report month and solar operating window instead of relying on a fixed
    // timestamp that can collide with existing irrigation #16.
    DateTime? irrigationStart;
    for (var hour = 6; hour < 18 && irrigationStart == null; hour++) {
      final candidate = DateTime(current.year, current.month, 15, hour);
      final candidateEnd = candidate.add(const Duration(hours: 1));
      final conflicts = await db.query(
        'SELECT id FROM irrigations WHERE pump_id=? AND status!=? '
        'AND start_datetime<? AND end_datetime>? LIMIT 1',
        args: [
          testPumpId,
          'cancelled',
          candidateEnd.toIso8601String(),
          candidate.toIso8601String(),
        ],
      );
      if (conflicts.isEmpty) irrigationStart = candidate;
    }
    if (irrigationStart == null) {
      throw StateError('لم يُعثر على فترة خالية لاختبار التقرير الشهري');
    }
    final beneficiary = await repo.createBeneficiary(name: 'مستفيد اختبار الإيراد والتحصيل');
    final before = await repo.report('monthly_financial', from: monthStart, to: reportEnd);
    final baseline = before.firstWhere(
      (row) => row['month'] == '${now.year}-${now.month.toString().padLeft(2, '0')}',
      orElse: () => <String, Object?>{'income': 0, 'expenses': 0, 'collections': 0, 'uncollected_difference': 0, 'beneficiary_receivable': 0},
    );
    // Legacy posted expenses with station_id NULL are attributed by their station-owned cashbox.
    await db.insert('expenses', {
      'category': 'maintenance', 'title': 'مصروف شهري قديم بلا محطة',
      'amount': 375, 'date': now.toIso8601String(), 'status': 'posted',
      'cashbox_id': 1, 'payment_method_id': 1, 'expense_system_type': 'shared',
    });
    final irrigationId = await svc.recordIrrigation(
      stationId: 1, pumpId: testPumpId, beneficiaryId: beneficiary,
      start: irrigationStart,
      end: irrigationStart.add(const Duration(hours: 1)),
      systemType: 'solar', waterRate: 0, litersPerHour: 0, dieselPrice: 0,
      solarRate: 0, thirdRate: 0, cloudMinutes: 0, paidAmount: 2000,
      paymentMethodId: 1, cashboxId: 1,
    );
    expect((await db.query('SELECT total_amount,paid_amount FROM irrigations WHERE id=?', args: [irrigationId])).single,
      {'total_amount': 6000, 'paid_amount': 2000});
    await svc.receivePayment(beneficiaryId: beneficiary, amount: 1000, paymentMethodId: 1, cashboxId: 1);
    final after = await repo.report('monthly_financial', from: monthStart, to: reportEnd);
    final row = after.singleWhere((x) => x['month'] == '${now.year}-${now.month.toString().padLeft(2, '0')}');
    expect((row['income'] as num) - (baseline['income'] as num), 6000);
    expect((row['expenses'] as num) - (baseline['expenses'] as num), 375,
      reason: 'المصروف القديم بلا station_id يجب احتسابه عبر صندوق المحطة');
    expect((row['collections'] as num) - (baseline['collections'] as num), 3000);
    expect((row['uncollected_difference'] as num) - (baseline['uncollected_difference'] as num), 3000);
    expect((row['beneficiary_receivable'] as num) - (baseline['beneficiary_receivable'] as num), 3000);
  });

  test('سعر المستفيد الخاص ومبلغ الرعوي وأساس حسابه تصل إلى الترحيل وأرباح السقاية', () async {
    final stationId = await svc.currentStationId();
    final settings = await svc.settings();
    final pumpId = int.parse(settings['selected_pump_id']!);
    final settingKeys = [
      'system_type', 'solar_hourly_rate', 'hybrid_diesel_hourly_rate',
      'partial_hour', 'rounding', 'work_price_difference_enabled',
    ];
    final previousSettings = <String, String>{};
    for (final key in settingKeys) {
      previousSettings[key] = settings[key] ?? '';
    }
    final oldWorkers = await db.query(
      'SELECT id,active FROM workers WHERE station_id=?', args: [stationId],
    );
    final oldPartners = await db.query(
      'SELECT id,active FROM partners WHERE station_id=?', args: [stationId],
    );
    int? workerId;
    int? partnerId;
    int? specialIrrigationId;
    int? specialPricedIrrigationId;
    int? generalIrrigationId;
    try {
      await db.update('settings', {'value': 'equivalent_hybrid'}, 'key=?', ['system_type']);
      await db.update('settings', {'value': '6000'}, 'key=?', ['solar_hourly_rate']);
      await db.update('settings', {'value': '9000'}, 'key=?', ['hybrid_diesel_hourly_rate']);
      await db.update('settings', {'value': 'true'}, 'key=?', ['partial_hour']);
      await db.update('settings', {'value': 'nearest'}, 'key=?', ['rounding']);
      await db.update('settings', {'value': 'false'}, 'key=?', ['work_price_difference_enabled']);
      await db.update('workers', {'active': 0}, 'station_id=?', [stationId]);
      await db.update('partners', {'active': 0}, 'station_id=?', [stationId]);

      final repo = StationRepository(db);
      workerId = await repo.createWorker(
        name: 'عامل أساس الرعوي للاختبار',
        payType: 'percentage',
        percentageRate: 10,
      );
      partnerId = await repo.createPartner(
        name: 'شريك أساس الرعوي للاختبار',
        mode: 'shares',
        shares: 1,
      );
      final specialBeneficiary = await repo.createBeneficiary(
        name: 'مستفيد بسعر شمسي خاص',
        customSolarHourlyRate: 9000,
      );
      final start = DateTime(2054, 8, 12, 8);
      final revenueBefore = await accountNet('4000');
      specialIrrigationId = await svc.recordIrrigation(
        stationId: stationId,
        pumpId: pumpId,
        beneficiaryId: specialBeneficiary,
        start: start,
        end: start.add(const Duration(hours: 1)),
        systemType: 'equivalent_hybrid',
        hybridSource: 'solar',
        waterRate: 0,
        litersPerHour: 0,
        dieselPrice: 0,
        solarRate: 0,
        thirdRate: 0,
        cloudMinutes: 0,
        paidAmount: 0,
        beneficiaryAmountOverride: 10000,
        partnerCalculationAmount: 7000,
      );
      var special = (await db.query(
        'SELECT water_amount,total_amount,partner_calculation_amount_snapshot,beneficiary_price_mode_snapshot,beneficiary_amount_override_enabled_snapshot,partner_calculation_override_enabled_snapshot '
        'FROM irrigations WHERE id=?',
        args: [specialIrrigationId],
      )).single;
      expect(special['water_amount'], 10000);
      expect(special['total_amount'], 10000);
      expect(special['partner_calculation_amount_snapshot'], 6000);
      expect(special['beneficiary_amount_override_enabled_snapshot'], 1);
      expect(special['partner_calculation_override_enabled_snapshot'], 0);
      expect(special['beneficiary_price_mode_snapshot'], 'solar_hourly');
      final invoiceReport = await StationRepository(db).report('invoices', beneficiaryId: specialBeneficiary, systemType: 'equivalent_hybrid');
      final invoiceRow = invoiceReport.singleWhere((row) => row['invoice_id'] == specialIrrigationId);
      expect(invoiceRow['total_amount'], 10000);
      expect(invoiceRow['partner_calculation_amount_snapshot'], 6000);
      expect(invoiceRow['beneficiary_amount_override_enabled_snapshot'], 1);
      expect(invoiceRow['partner_calculation_override_enabled_snapshot'], 0);
      expect((await accountNet('4000')) - revenueBefore, -10000);
      expect((await svc.workerBalance(workerId))['balance'], 600);
      expect((await svc.partnerBalance(partnerId))['balance'], 5400);

      // Time edits must reverse and recreate the same saved amount and basis.
      await svc.updateIrrigationBasic(
        id: specialIrrigationId,
        start: start,
        end: start.add(const Duration(hours: 2)),
        userId: 1,
      );
      special = (await db.query(
        'SELECT water_amount,total_amount,partner_calculation_amount_snapshot,beneficiary_amount_override_enabled_snapshot,partner_calculation_override_enabled_snapshot '
        'FROM irrigations WHERE id=?',
        args: [specialIrrigationId],
      )).single;
      expect(special['water_amount'], 10000);
      expect(special['total_amount'], 10000);
      expect(special['partner_calculation_amount_snapshot'], 10000);
      expect(special['beneficiary_amount_override_enabled_snapshot'], 1);
      expect(special['partner_calculation_override_enabled_snapshot'], 0);
      expect((await svc.workerBalance(workerId))['balance'], 1000);
      expect((await svc.partnerBalance(partnerId))['balance'], 9000);
      expect((await accountNet('4000')) - revenueBefore, -10000);

      // Editing the beneficiary amount must replace the old value, reverse
      // prior entitlements, and rebuild worker/partner balances.
      await svc.updateIrrigationBasic(
        id: specialIrrigationId,
        start: start,
        end: start.add(const Duration(hours: 2)),
        beneficiaryAmountOverride: 12000,
        partnerCalculationAmount: 8000,
        updateAmountOverrides: true,
        userId: 1,
      );
      special = (await db.query(
        'SELECT water_amount,total_amount,partner_calculation_amount_snapshot,beneficiary_amount_override_enabled_snapshot,partner_calculation_override_enabled_snapshot '
        'FROM irrigations WHERE id=?',
        args: [specialIrrigationId],
      )).single;
      expect(special['water_amount'], 12000);
      expect(special['total_amount'], 12000);
      expect(special['partner_calculation_amount_snapshot'], 12000);
      expect(special['beneficiary_amount_override_enabled_snapshot'], 1);
      expect(special['partner_calculation_override_enabled_snapshot'], 0);
      expect((await svc.workerBalance(workerId))['balance'], 1200);
      expect((await svc.partnerBalance(partnerId))['balance'], 10800);
      expect((await accountNet('4000')) - revenueBefore, -12000);
      final editedInvoice = (await repo.report(
        'invoices',
        beneficiaryId: specialBeneficiary,
        systemType: 'equivalent_hybrid',
      )).singleWhere((row) => row['invoice_id'] == specialIrrigationId);
      expect(editedInvoice['total_amount'], 12000);
      expect(editedInvoice['water_amount'], 12000);
      expect(editedInvoice['partner_calculation_amount_snapshot'], 12000);
      expect(editedInvoice['beneficiary_amount_override_enabled_snapshot'], 1);
      expect(editedInvoice['partner_calculation_override_enabled_snapshot'], 0);

      final partnerSummary = await repo.partnerProfitSummary(from: start, to: start);
      expect(partnerSummary['hourly_base_revenue'], 12000);
      expect(partnerSummary['workers'], 1200);
      expect(partnerSummary['distributable'], 10800);
      final generalPartnerReport = await repo.report(
        'partner_profit_distribution',
        from: start,
        to: start,
      );
      final generalPartnerRow = generalPartnerReport.singleWhere(
        (row) => row['id'] == partnerId,
      );
      expect(generalPartnerRow['gross_amount'], 10800);
      final privatePartnerReport = await repo.report(
        'partner_accounts',
        partnerId: partnerId,
        from: start,
        to: start,
      );
      final privateProfitRow = privatePartnerReport.singleWhere(
        (row) => row['type'] == 'partner_monthly_profit',
      );
      expect(privateProfitRow['signed_amount'], 10800);

      // A beneficiary-specific hourly rate affects the billed amount only;
      // partner and worker entitlements still use the main station tariff.
      final pricedBeneficiary = await repo.createBeneficiary(
        name: 'مستفيد بالسعر الخاص دون override',
        customSolarHourlyRate: 9000,
      );
      specialPricedIrrigationId = await svc.recordIrrigation(
        stationId: stationId,
        pumpId: pumpId,
        beneficiaryId: pricedBeneficiary,
        start: start.add(const Duration(hours: 2)),
        end: start.add(const Duration(hours: 3)),
        systemType: 'equivalent_hybrid',
        hybridSource: 'solar',
        waterRate: 0,
        litersPerHour: 0,
        dieselPrice: 0,
        solarRate: 0,
        thirdRate: 0,
        cloudMinutes: 0,
        paidAmount: 0,
      );
      final priced = (await db.query(
        'SELECT water_amount,total_amount,partner_calculation_amount_snapshot,beneficiary_amount_override_enabled_snapshot,partner_calculation_override_enabled_snapshot '
        'FROM irrigations WHERE id=?',
        args: [specialPricedIrrigationId],
      )).single;
      expect(priced['water_amount'], 9000);
      expect(priced['total_amount'], 9000);
      expect(priced['partner_calculation_amount_snapshot'], 6000);
      expect(priced['beneficiary_amount_override_enabled_snapshot'], 0);
      expect(priced['partner_calculation_override_enabled_snapshot'], 0);
      expect((await svc.workerBalance(workerId))['balance'], 1800);
      expect((await svc.partnerBalance(partnerId))['balance'], 16200);
      expect((await accountNet('4000')) - revenueBefore, -21000);

      final generalBeneficiary = await repo.createBeneficiary(
        name: 'مستفيد بالسعر العام للاختبار',
      );
      generalIrrigationId = await svc.recordIrrigation(
        stationId: stationId,
        pumpId: pumpId,
        beneficiaryId: generalBeneficiary,
        start: start.add(const Duration(hours: 4)),
        end: start.add(const Duration(hours: 5)),
        systemType: 'equivalent_hybrid',
        hybridSource: 'solar',
        waterRate: 0,
        litersPerHour: 0,
        dieselPrice: 0,
        solarRate: 0,
        thirdRate: 0,
        cloudMinutes: 0,
        paidAmount: 0,
      );
      final general = (await db.query(
        'SELECT water_amount,total_amount,partner_calculation_amount_snapshot '
        'FROM irrigations WHERE id=?',
        args: [generalIrrigationId],
      )).single;
      expect(general['water_amount'], 6000);
      expect(general['total_amount'], 6000);
      expect(general['partner_calculation_amount_snapshot'], 6000);
      expect((await svc.workerBalance(workerId))['balance'], 2400);
      expect((await svc.partnerBalance(partnerId))['balance'], 21600);
      expect((await accountNet('4000')) - revenueBefore, -27000);
    } finally {
      if (generalIrrigationId != null) {
        await svc.cancelIrrigation(generalIrrigationId, 1, 'تنظيف اختبار أساس الرعوي');
      }
      if (specialPricedIrrigationId != null) {
        await svc.cancelIrrigation(specialPricedIrrigationId, 1, 'تنظيف اختبار أساس الرعوي');
      }
      if (specialIrrigationId != null) {
        await svc.cancelIrrigation(specialIrrigationId, 1, 'تنظيف اختبار أساس الرعوي');
      }
      if (workerId != null) {
        await db.update('workers', {'active': 0}, 'id=?', [workerId]);
      }
      if (partnerId != null) {
        await db.update('partners', {'active': 0}, 'id=?', [partnerId]);
      }
      for (final row in oldWorkers) {
        await db.update('workers', {'active': row['active']}, 'id=?', [row['id']]);
      }
      for (final row in oldPartners) {
        await db.update('partners', {'active': row['active']}, 'id=?', [row['id']]);
      }
      for (final entry in previousSettings.entries) {
        if (entry.value.isNotEmpty) {
          await db.update('settings', {'value': entry.value}, 'key=?', [entry.key]);
        }
      }
    }
  });


  test('سعر الساعة الخاص بالشركاء يستبدل أساس الإيرادات فقط للأطراف الثلاثة ويحفظ تاريخيًا', () async {
    final stationId = await svc.currentStationId();
    final settings = await svc.settings();
    final pumpId = int.parse(settings['selected_pump_id']!);
    final previous = <String, String>{
      for (final key in ['system_type', 'solar_hourly_rate', 'partial_hour', 'rounding'])
        key: settings[key] ?? '',
    };
    final repo = StationRepository(db);
    final start = DateTime(2055, 2, 3, 8);
    int? beneficiaryId;
    int? workerId;
    int? partnerId;
    int? beneficiaryIrrigationId;
    int? quickIrrigationId;
    int? workerIrrigationId;
    int? partnerIrrigationId;
    int? defaultIrrigationId;
    try {
      await db.update('settings', {'value': 'solar'}, 'key=?', ['system_type']);
      await db.update('settings', {'value': '7000'}, 'key=?', ['solar_hourly_rate']);
      await db.update('settings', {'value': 'true'}, 'key=?', ['partial_hour']);
      await db.update('settings', {'value': 'nearest'}, 'key=?', ['rounding']);

      beneficiaryId = await repo.createBeneficiary(
        name: 'مستفيد بسعر أساس خاص للاختبار',
        partnerHourlyRate: 8000,
      );
      workerId = await repo.createWorker(
        name: 'عامل بسعر أساس خاص للاختبار',
        payType: 'fixed',
        fixedSalary: 1000,
        partnerHourlyRate: 9000,
      );
      partnerId = await repo.createPartner(
        name: 'شريك بسعر أساس خاص للاختبار',
        mode: 'shares',
        shares: 1,
        partnerHourlyRate: 8500,
      );

      beneficiaryIrrigationId = await svc.recordIrrigation(
        stationId: stationId,
        pumpId: pumpId,
        beneficiaryId: beneficiaryId,
        start: start,
        end: start.add(const Duration(hours: 1)),
        systemType: 'solar',
        waterRate: 0,
        litersPerHour: 0,
        dieselPrice: 0,
        solarRate: 0,
        thirdRate: 0,
        cloudMinutes: 0,
        paidAmount: 0,
      );
      var row = (await db.query(
        'SELECT water_amount,total_amount,partner_calculation_amount_snapshot,partner_hourly_rate_snapshot,partner_calculation_override_enabled_snapshot '
        'FROM irrigations WHERE id=?',
        args: [beneficiaryIrrigationId],
      )).single;
      expect(row['water_amount'], 7000);
      expect(row['total_amount'], 7000);
      expect(row['partner_calculation_amount_snapshot'], 8000);
      expect(row['partner_hourly_rate_snapshot'], 8000);
      expect(row['partner_calculation_override_enabled_snapshot'], 1);

      final invoice = (await repo.report(
        'invoices',
        beneficiaryId: beneficiaryId,
        systemType: 'solar',
      )).singleWhere((item) => item['invoice_id'] == beneficiaryIrrigationId);
      expect(invoice['total_amount'], 7000);
      expect(invoice['partner_calculation_amount_snapshot'], 8000);
      expect(invoice['partner_calculation_override_enabled_snapshot'], 1);

      final initialPartnerSummary = await repo.partnerProfitSummary(from: start, to: start);
      expect(initialPartnerSummary['hourly_base_revenue'], 8000);

      // Changing the party's current rate must not reprice the saved irrigation.
      await repo.updateBeneficiary(beneficiaryId, {'partner_hourly_rate': 10000}, 1);
      await svc.updateIrrigationBasic(
        id: beneficiaryIrrigationId,
        start: start,
        end: start.add(const Duration(hours: 2)),
        userId: 1,
      );
      row = (await db.query(
        'SELECT water_amount,total_amount,partner_calculation_amount_snapshot,partner_hourly_rate_snapshot,partner_calculation_override_enabled_snapshot '
        'FROM irrigations WHERE id=?',
        args: [beneficiaryIrrigationId],
      )).single;
      expect(row['water_amount'], 14000);
      expect(row['total_amount'], 14000);
      expect(row['partner_calculation_amount_snapshot'], 16000);
      expect(row['partner_hourly_rate_snapshot'], 8000);
      expect(row['partner_calculation_override_enabled_snapshot'], 1);
      final editedInvoice = (await repo.report(
        'invoices',
        beneficiaryId: beneficiaryId,
        systemType: 'solar',
      )).singleWhere((item) => item['invoice_id'] == beneficiaryIrrigationId);
      expect(editedInvoice['total_amount'], 14000);
      expect(editedInvoice['partner_calculation_amount_snapshot'], 16000);
      expect((await repo.partnerProfitSummary(from: start, to: start))['hourly_base_revenue'], 16000);

      quickIrrigationId = await svc.recordIrrigation(
        stationId: stationId,
        pumpId: pumpId,
        beneficiaryId: beneficiaryId,
        start: start.add(const Duration(hours: 2)),
        end: start.add(const Duration(hours: 3)),
        systemType: 'solar',
        waterRate: 0,
        litersPerHour: 0,
        dieselPrice: 0,
        solarRate: 0,
        thirdRate: 0,
        cloudMinutes: 0,
        isQuick: true,
        agreedHourlyRate: 5000,
        paidAmount: 0,
      );
      var quickRow = (await db.query(
        'SELECT total_amount,partner_calculation_amount_snapshot,partner_hourly_rate_snapshot '
        'FROM irrigations WHERE id=?',
        args: [quickIrrigationId],
      )).single;
      expect(quickRow['total_amount'], 5000);
      expect(quickRow['partner_calculation_amount_snapshot'], 10000);
      expect(quickRow['partner_hourly_rate_snapshot'], 10000);
      await svc.updateIrrigationBasic(
        id: quickIrrigationId,
        start: start.add(const Duration(hours: 2)),
        end: start.add(const Duration(hours: 4)),
        userId: 1,
      );
      quickRow = (await db.query(
        'SELECT total_amount,partner_calculation_amount_snapshot,partner_hourly_rate_snapshot '
        'FROM irrigations WHERE id=?',
        args: [quickIrrigationId],
      )).single;
      expect(quickRow['total_amount'], 10000);
      expect(quickRow['partner_calculation_amount_snapshot'], 20000);
      expect(quickRow['partner_hourly_rate_snapshot'], 10000);

      workerIrrigationId = await svc.recordIrrigation(
        stationId: stationId,
        pumpId: pumpId,
        workerId: workerId,
        partyType: 'worker',
        start: start.add(const Duration(hours: 4)),
        end: start.add(const Duration(hours: 5)),
        systemType: 'solar',
        waterRate: 0,
        litersPerHour: 0,
        dieselPrice: 0,
        solarRate: 0,
        thirdRate: 0,
        cloudMinutes: 0,
        paidAmount: 0,
      );
      final workerRow = (await db.query(
        'SELECT total_amount,partner_calculation_amount_snapshot,partner_hourly_rate_snapshot,partner_calculation_override_enabled_snapshot '
        'FROM irrigations WHERE id=?',
        args: [workerIrrigationId],
      )).single;
      expect(workerRow['total_amount'], 7000);
      expect(workerRow['partner_calculation_amount_snapshot'], 9000);
      expect(workerRow['partner_hourly_rate_snapshot'], 9000);
      expect(workerRow['partner_calculation_override_enabled_snapshot'], 1);

      partnerIrrigationId = await svc.recordIrrigation(
        stationId: stationId,
        pumpId: pumpId,
        partnerId: partnerId,
        partyType: 'partner',
        start: start.add(const Duration(hours: 6)),
        end: start.add(const Duration(hours: 7)),
        systemType: 'solar',
        waterRate: 0,
        litersPerHour: 0,
        dieselPrice: 0,
        solarRate: 0,
        thirdRate: 0,
        cloudMinutes: 0,
        paidAmount: 0,
      );
      final partnerRow = (await db.query(
        'SELECT total_amount,partner_calculation_amount_snapshot,partner_hourly_rate_snapshot,partner_calculation_override_enabled_snapshot '
        'FROM irrigations WHERE id=?',
        args: [partnerIrrigationId],
      )).single;
      expect(partnerRow['total_amount'], 7000);
      expect(partnerRow['partner_calculation_amount_snapshot'], 8500);
      expect(partnerRow['partner_hourly_rate_snapshot'], 8500);
      expect(partnerRow['partner_calculation_override_enabled_snapshot'], 1);

      final defaultBeneficiary = await repo.createBeneficiary(
        name: 'مستفيد بالسعر العام دون سعر خاص للاختبار',
      );
      defaultIrrigationId = await svc.recordIrrigation(
        stationId: stationId,
        pumpId: pumpId,
        beneficiaryId: defaultBeneficiary,
        start: start.add(const Duration(hours: 8)),
        end: start.add(const Duration(hours: 9)),
        systemType: 'solar',
        waterRate: 0,
        litersPerHour: 0,
        dieselPrice: 0,
        solarRate: 0,
        thirdRate: 0,
        cloudMinutes: 0,
        paidAmount: 0,
      );
      final defaultRow = (await db.query(
        'SELECT total_amount,partner_calculation_amount_snapshot,partner_hourly_rate_snapshot,partner_calculation_override_enabled_snapshot '
        'FROM irrigations WHERE id=?',
        args: [defaultIrrigationId],
      )).single;
      expect(defaultRow['total_amount'], 7000);
      expect(defaultRow['partner_calculation_amount_snapshot'], 7000);
      expect(defaultRow['partner_hourly_rate_snapshot'], 0);
      expect(defaultRow['partner_calculation_override_enabled_snapshot'], 0);
    } finally {
      for (final id in [
        defaultIrrigationId,
        partnerIrrigationId,
        quickIrrigationId,
        workerIrrigationId,
        beneficiaryIrrigationId,
      ]) {
        if (id != null) {
          await svc.cancelIrrigation(id, 1, 'تنظيف اختبار سعر الساعة الخاص بالشركاء');
        }
      }
      if (workerId != null) await db.update('workers', {'active': 0}, 'id=?', [workerId]);
      if (partnerId != null) await db.update('partners', {'active': 0}, 'id=?', [partnerId]);
      for (final entry in previous.entries) {
        if (entry.value.isNotEmpty) {
          await db.update('settings', {'value': entry.value}, 'key=?', [entry.key]);
        }
      }
    }
  });


  test('الاستحقاق اليومي المشروط بالسقاية idempotent ويُعكس عند إلغاء آخر سقاية', () async {
    final stationId = await svc.currentStationId();
    final repo = StationRepository(db);
    final originalSystemType = (await svc.settings())['system_type'] ?? 'diesel';
    await db.update('settings', {'value': 'diesel'}, 'key=?', ['system_type']);
    final now = DateTime.now();
    // Use an isolated future day: the integration database is shared by all
    // tests, so today's unrelated irrigations can otherwise keep this daily
    // accrual posted and make the cancellation assertion order-dependent.
    DateTime testDay = DateTime(now.year, now.month, now.day + 1);
    for (var offset = 0; offset < 366; offset++) {
      final dayStart = testDay.toIso8601String();
      final nextDay = DateTime(
        testDay.year, testDay.month, testDay.day + 1,
      ).toIso8601String();
      final existingActivity = await db.query(
        "SELECT id FROM irrigations WHERE station_id=? AND status!='cancelled' AND start_datetime>=? AND start_datetime<? "
        "UNION ALL "
        "SELECT id FROM expenses WHERE station_id=? AND accrual_date=? AND accrual_rule_snapshot='if_irrigation' AND status='posted' LIMIT 1",
        args: [stationId, dayStart, nextDay, stationId,
          testDay.toIso8601String().substring(0, 10)],
      );
      if (existingActivity.isEmpty) break;
      testDay = DateTime(testDay.year, testDay.month, testDay.day + 1);
    }
    final start = testDay.add(const Duration(hours: 10));
    final end = start.add(const Duration(minutes: 15));
    final beforeCash = await cashboxBalance(1);
    final categoryId = await repo.createExpenseCategory(
      name: 'اختبار استحقاق يومي مشروط',
      inputType: 'daily',
      dailyRule: 'if_irrigation',
      dailyAmount: 125,
      paymentMethodId: 1,
      cashboxId: 1,
      accrualStartDate: testDay,
    );
    // Simulate a category restored from an older/inbox database without its
    // local global-identity row. Daily accrual must repair this before posting.
    await db.delete(
      'sync_global_identities',
      'table_name=? AND local_id=?',
      ['expense_categories', categoryId],
    );
    final beneficiaryId = await repo.createBeneficiary(
      name: 'مستفيد اختبار الاستحقاق اليومي',
    );
    int? irrigationId;
    try {
      irrigationId = await svc.recordIrrigation(
        stationId: stationId,
        pumpId: int.parse((await svc.settings())['selected_pump_id']!),
        beneficiaryId: beneficiaryId,
        start: start,
        end: end,
        systemType: 'diesel',
        waterRate: 0,
        litersPerHour: 0,
        dieselPrice: 0,
        solarRate: 0,
        thirdRate: 0,
        cloudMinutes: 0,
        paidAmount: 0,
      );
      expect(await svc.processDailyExpenseAccruals(throughDate: end, userId: 1), 1);
      expect(await db.query(
        'SELECT global_id FROM sync_global_identities WHERE table_name=? AND local_id=?',
        args: ['expense_categories', categoryId],
      ), isNotEmpty);
      final expense = (await db.query(
        "SELECT * FROM expenses WHERE category_id=? AND accrual_date=? AND status='posted'",
        args: [categoryId, testDay.toIso8601String().substring(0, 10)],
      )).single;
      expect(expense['amount'], 125);
      expect(expense['accrual_rule_snapshot'], 'if_irrigation');
      expect(expense['accrual_irrigation_id'], irrigationId);
      expect(await cashboxBalance(1), beforeCash - 125);
      expect(await svc.processDailyExpenseAccruals(throughDate: end, userId: 1), 0);
      expect(await cashboxBalance(1), beforeCash - 125);

      await svc.cancelIrrigation(irrigationId, 1, 'تنظيف اختبار الاستحقاق اليومي');
      irrigationId = null;
      final cancelled = (await db.query(
        'SELECT status FROM expenses WHERE id=?',
        args: [expense['id']],
      )).single;
      expect(cancelled['status'], 'cancelled');
      expect(await cashboxBalance(1), beforeCash);
      expect((await db.query(
        'SELECT id FROM expense_category_accruals WHERE expense_id=?',
        args: [expense['id']],
      )), isNotEmpty);
    } finally {
      if (irrigationId != null) {
        await svc.cancelIrrigation(irrigationId, 1, 'تنظيف اختبار الاستحقاق اليومي');
      }
      await repo.updateExpenseCategory(
        categoryId,
        name: 'اختبار استحقاق يومي مشروط',
        inputType: 'daily',
        dailyRule: 'if_irrigation',
        dailyAmount: 125,
        paymentMethodId: 1,
        cashboxId: 1,
        expenseAccountCode: '5030',
        active: false,
      );
      await db.update('beneficiaries', {'status': 'inactive'}, 'id=?', [beneficiaryId]);
      await db.update('settings', {'value': originalSystemType}, 'key=?', ['system_type']);
    }
  });


  test('التقرير التاريخي يحتفظ بأثر السقايات والديون المعكوسة بعد نهاية الفترة', () async {
    final stationId = await svc.currentStationId();
    final repo = StationRepository(db);
    final today = DateTime.now();
    final day = DateTime(today.year, today.month, today.day - 1);
    final settings = await svc.settings();
    final previous = <String, String>{
      for (final key in ['system_type', 'solar_hourly_rate', 'partial_hour', 'rounding'])
        key: settings[key] ?? '',
    };
    final beneficiaryId = await repo.createBeneficiary(
      name: 'مستفيد اختبار الأثر التاريخي',
    );
    final baselineRevenue = (await GlobalFinancialReportService(repo).load(from: day, to: day)).revenue;
    int? irrigationId;
    int? debtId;
    int? stockMovementId;
    try {
      await db.update('settings', {'value': 'solar'}, 'key=?', ['system_type']);
      await db.update('settings', {'value': '6000'}, 'key=?', ['solar_hourly_rate']);
      await db.update('settings', {'value': 'true'}, 'key=?', ['partial_hour']);
      await db.update('settings', {'value': 'nearest'}, 'key=?', ['rounding']);

      irrigationId = await svc.recordIrrigation(
        stationId: stationId,
        pumpId: int.parse((await svc.settings())['selected_pump_id']!),
        beneficiaryId: beneficiaryId,
        start: day.add(const Duration(hours: 8)),
        end: day.add(const Duration(hours: 9)),
        systemType: 'solar',
        waterRate: 0,
        litersPerHour: 0,
        dieselPrice: 0,
        solarRate: 0,
        thirdRate: 0,
        cloudMinutes: 0,
        paidAmount: 0,
      );
      debtId = await svc.addBeneficiaryDebt(
        beneficiaryId: beneficiaryId,
        amount: 5000,
        date: day,
        notes: 'مديونية تاريخية للاختبار',
      );

      await svc.addDieselMovement(
        kind: 'opening_balance',
        liters: 10,
        unitPrice: 100,
        date: day,
        notes: 'مخزون اختبار الأثر التاريخي',
      );
      stockMovementId = (await db.query(
        "SELECT id FROM diesel_movements WHERE kind='opening_balance' AND notes=? ORDER BY id DESC LIMIT 1",
        args: ['مخزون اختبار الأثر التاريخي'],
      )).single['id'] as int;
      await svc.addDieselMovement(
        beneficiaryId: beneficiaryId,
        kind: 'advance',
        liters: 2,
        unitPrice: 100,
        date: day,
        notes: 'سلفة اختبار الأثر التاريخي',
      );
      final dieselAdvanceId = (await db.query(
        "SELECT id FROM diesel_movements WHERE beneficiary_id=? AND kind='advance' AND notes=? ORDER BY id DESC LIMIT 1",
        args: [beneficiaryId, 'سلفة اختبار الأثر التاريخي'],
      )).single['id'] as int;

      // All three originals are cancelled now, years after the report cutoff.
      await svc.cancelBeneficiaryDebt(debtId, 1, 'اختبار عكس بعد الفترة');
      await svc.cancelDieselMovement(dieselAdvanceId, 1, 'اختبار عكس بعد الفترة');
      await svc.cancelIrrigation(irrigationId, 1, 'اختبار عكس بعد الفترة');

      final report = await GlobalFinancialReportService(repo).load(from: day, to: day);
      final party = report.beneficiaries.singleWhere((row) => row['id'] == beneficiaryId);
      expect(party['irrigation_total'], 6000);
      expect(report.revenue - baselineRevenue, 6000);
      // Irrigation (6000) + manual debt (5000) + diesel advance (200)
      // all existed at the historical cutoff; later reversals must not erase them.
      expect(party['closing_balance'], 11200);
      expect(party['period_movement'], 11200);
    } finally {
      await db.transaction((tx) async {
        final ids = await tx.rawQuery(
          'SELECT DISTINCT je.id FROM journal_entries je LEFT JOIN journal_lines jl ON jl.journal_entry_id=je.id WHERE jl.beneficiary_id=? OR (je.reference_type=? AND je.reference_id=?) OR (je.reference_type=? AND je.reference_id=?) OR (je.reference_type=? AND je.reference_id=?)',
          [beneficiaryId, 'irrigation', irrigationId ?? -1, 'beneficiary_manual_debt', debtId ?? -1, 'diesel_opening_balance', stockMovementId ?? -1],
        );
        // Source tables hold foreign keys to their journal entries. Remove
        // them before deleting journal lines/entries to keep FK enforcement on.
        await tx.delete('beneficiary_manual_debts', where: 'beneficiary_id=?', whereArgs: [beneficiaryId]);
        await tx.delete('diesel_movements', where: 'notes IN (?,?)', whereArgs: ['مخزون اختبار الأثر التاريخي', 'سلفة اختبار الأثر التاريخي']);
        for (final row in ids) {
          await tx.delete('journal_lines', where: 'journal_entry_id=?', whereArgs: [row['id']]);
          await tx.delete('journal_entries', where: 'id=?', whereArgs: [row['id']]);
        }
        if (irrigationId != null) {
          await tx.delete('cloud_periods', where: 'irrigation_id=?', whereArgs: [irrigationId]);
          await tx.delete('irrigations', where: 'id=?', whereArgs: [irrigationId]);
        }
        await tx.delete('beneficiaries', where: 'id=?', whereArgs: [beneficiaryId]);
      });
      for (final entry in previous.entries) {
        if (entry.value.isNotEmpty) {
          await db.update('settings', {'value': entry.value}, 'key=?', [entry.key]);
        }
      }
    }
  });



  test('المصروف المشترك يحمّل على الشركاء بحسب الأسهم ويُعكس دون تكرار', () async {
    final stationId = await svc.currentStationId();
    final repo = StationRepository(db);
    final previousPartners = await db.query(
      'SELECT id,active FROM partners WHERE station_id=?',
      args: [stationId],
    );
    for (final partner in previousPartners) {
      await db.update(
        'partners',
        {'active': 0},
        'id=?',
        [(partner['id'] as num).toInt()],
      );
    }

    final expenseDate = DateTime(2099, 1, 1);
    int? firstPartnerId;
    int? secondPartnerId;
    int? expenseId;
    int? legacyExpenseId;
    final beforeCash = await cashboxBalance(1);
    try {
      firstPartnerId = await repo.createPartner(
        name: 'اختبار شريك ثلاثة أسهم',
        mode: 'shares',
        shares: 3,
        entitlementStartDate: expenseDate.subtract(const Duration(days: 1)),
      );
      secondPartnerId = await repo.createPartner(
        name: 'اختبار شريك سهم واحد',
        mode: 'shares',
        shares: 1,
        entitlementStartDate: expenseDate.subtract(const Duration(days: 1)),
      );
      final firstBefore = await accountNet('2200.P$firstPartnerId');
      final secondBefore = await accountNet('2200.P$secondPartnerId');
      final equityBefore = await accountNet('3200');
      final expenseBefore = await accountNet('5030');

      expenseId = await svc.addExpense(
        category: 'maintenance',
        title: 'اختبار تحميل المصروف المشترك',
        amount: 4000,
        date: expenseDate,
        paymentMethodId: 1,
        cashboxId: 1,
        userId: 1,
      );

      expect(
        (await accountNet('2200.P$firstPartnerId')) - firstBefore,
        3000,
      );
      expect(
        (await accountNet('2200.P$secondPartnerId')) - secondBefore,
        1000,
      );
      expect((await accountNet('3200')) - equityBefore, -4000);
      expect((await accountNet('5030')) - expenseBefore, 4000);
      expect(await svc.ensureSharedExpensePartnerAllocations(), 0);
      expect(await cashboxBalance(1), beforeCash - 4000);

      await svc.cancelExpense(expenseId, 1, 'تنظيف اختبار المصروف المشترك');
      expenseId = null;
      expect(await accountNet('2200.P$firstPartnerId'), firstBefore);
      expect(await accountNet('2200.P$secondPartnerId'), secondBefore);
      expect(await accountNet('3200'), equityBefore);
      expect(await accountNet('5030'), expenseBefore);
      expect(await cashboxBalance(1), beforeCash);

      // محاكاة مصروف قديم من قاعدة موجودة قبل إضافة تحميل المصروفات المشتركة.
      final legacyDate = expenseDate.add(const Duration(days: 1));
      legacyExpenseId = await db.insert('expenses', {
        'station_id': stationId,
        'category': 'maintenance',
        'title': 'مصروف مشترك قديم للاختبار',
        'amount': 800,
        'date': legacyDate.toIso8601String(),
        'payment_method_id': 1,
        'cashbox_id': 1,
        'status': 'posted',
        'created_by': 1,
        'expense_system_type': 'shared',
      });
      await db.update(
        'cashboxes',
        {'current_balance': beforeCash - 800},
        'id=?',
        [1],
      );
      final cashCode = (await db.query(
        "SELECT COALESCE(NULLIF(ledger_account_code,''),'1000') code FROM cashboxes WHERE id=?",
        args: [1],
      )).single['code'];
      final cashAccountId = (await db.query(
        'SELECT id FROM accounts WHERE code=? LIMIT 1',
        args: [cashCode],
      )).single['id'];
      final expenseAccountId = (await db.query(
        "SELECT id FROM accounts WHERE code='5030' LIMIT 1",
      )).single['id'];
      final legacyEntryId = await db.insert('journal_entries', {
        'station_id': stationId,
        'date': legacyDate.toIso8601String(),
        'reference_type': 'expense',
        'reference_id': legacyExpenseId,
        'description': 'مصروف مشترك قديم للاختبار',
        'status': 'posted',
        'created_by': 1,
        'created_at': legacyDate.toIso8601String(),
      });
      await db.insert('journal_lines', {
        'journal_entry_id': legacyEntryId,
        'account_id': expenseAccountId,
        'debit': 800,
        'credit': 0,
        'memo': 'مصروف قديم',
      });
      await db.insert('journal_lines', {
        'journal_entry_id': legacyEntryId,
        'account_id': cashAccountId,
        'debit': 0,
        'credit': 800,
        'memo': 'مصروف قديم',
      });

      expect(await svc.ensureSharedExpensePartnerAllocations(), 1);
      expect(
        (await accountNet('2200.P$firstPartnerId')) - firstBefore,
        600,
      );
      expect(
        (await accountNet('2200.P$secondPartnerId')) - secondBefore,
        200,
      );
      expect(await svc.ensureSharedExpensePartnerAllocations(), 0);
      await svc.cancelExpense(legacyExpenseId, 1, 'تنظيف اختبار المصروف القديم');
      legacyExpenseId = null;
      expect(await accountNet('2200.P$firstPartnerId'), firstBefore);
      expect(await accountNet('2200.P$secondPartnerId'), secondBefore);
      expect(await cashboxBalance(1), beforeCash);
    } finally {
      if (expenseId != null) {
        await svc.cancelExpense(expenseId, 1, 'تنظيف اختبار المصروف المشترك');
      }
      if (legacyExpenseId != null) {
        await svc.cancelExpense(legacyExpenseId, 1, 'تنظيف اختبار المصروف القديم');
      }
      if (firstPartnerId != null) {
        await db.update('partners', {'active': 0}, 'id=?', [firstPartnerId]);
      }
      if (secondPartnerId != null) {
        await db.update('partners', {'active': 0}, 'id=?', [secondPartnerId]);
      }
      for (final partner in previousPartners) {
        await db.update(
          'partners',
          {'active': partner['active']},
          'id=?',
          [(partner['id'] as num).toInt()],
        );
      }
    }
  });



  test('كشف الشريك يستبعد المصروف الملغى وقيده العكسي من السطور والأرصدة', () async {
    final repo = StationRepository(db);
    final partnerId = await repo.createPartner(
      name: 'شريك اختبار إخفاء المصروف الملغى',
      mode: 'shares',
      shares: 1,
      opening: 0,
    );
    const title = 'مصروف يجب ألا يعود بعد الإلغاء';
    final expenseDate = DateTime(2098, 6, 15);
    int? expenseId;
    try {
      final before = await repo.partnerTransactions(partnerId);
      final beforeNet = before.fold<int>(
        0, (sum, row) => sum + ((row['signed_amount'] as num?)?.round() ?? 0),
      );
      expenseId = await svc.addExpense(
        category: 'partners',
        title: title,
        amount: 3500,
        date: expenseDate,
        paymentMethodId: 1,
        cashboxId: 1,
        partnerId: partnerId,
        userId: 1,
      );
      final postedRows = await repo.partnerTransactions(partnerId);
      expect(postedRows.any((row) => '${row['description']}'.contains(title)), isTrue);

      await svc.cancelExpense(expenseId, 1, 'اختبار إلغاء المصروف');
      final cancelledRows = await repo.partnerTransactions(partnerId);
      expect(
        cancelledRows.any((row) => '${row['description']}'.contains(title)),
        isFalse,
      );
      expect(
        cancelledRows.any((row) =>
          row['reference_type'] == 'reversal' &&
          row['original_partner_tx_id'] == expenseId),
        isFalse,
      );
      final afterNet = cancelledRows.fold<int>(
        0, (sum, row) => sum + ((row['signed_amount'] as num?)?.round() ?? 0),
      );
      expect(afterNet, beforeNet);

      final statement = await repo.report(
        'partner_accounts',
        partnerId: partnerId,
      );
      expect(
        statement.any((row) => '${row['description']}'.contains(title)),
        isFalse,
      );
    } finally {
      if (expenseId != null) {
        final expenseRows = await db.query(
          'SELECT status FROM expenses WHERE id=?',
          args: [expenseId],
        );
        if (expenseRows.isNotEmpty && expenseRows.first['status'] == 'posted') {
          await svc.cancelExpense(expenseId, 1, 'تنظيف اختبار كشف الشريك');
        }
      }
      await db.update('partners', {'active': 0}, 'id=?', [partnerId]);
    }
  });

}
