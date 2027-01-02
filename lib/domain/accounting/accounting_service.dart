import '../../core/party_diesel_rate.dart';
import 'party_entitlement_date.dart';
import '../maintenance/diesel_delivery_service.dart';
import '../../core/app_clock.dart';
import '../../core/app_prefs.dart';
import '../../core/period_ranges.dart';
import 'dart:convert';
import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';
import 'calculations.dart';
import 'report_minute_pricing.dart';
import '../../data/local/database.dart';
import '../../data/local/global_identity.dart';
import '../../data/local/queue_rotation.dart';
import 'balance_sql.dart';
import '../../services/solar_operating_hours.dart';

/// رصيد ديزل المستفيد (لترات) = افتتاحي + مرحّل + تسليم + سلف − استهلاك.
/// السلف داخلة في الرصيد حتى لا يبقى الرصيد سالبًا فتتضاعف السلفة التالية.
/// مخزون المحطة (لترات).
const String _stationDieselStockSql =
    "SELECT COALESCE(SUM(CASE WHEN kind='receipt' OR (kind IN ('opening_balance','correction') AND beneficiary_id IS NULL) THEN liters WHEN kind IN ('delivery','consumption') THEN -liters WHEN kind='advance' AND irrigation_id IS NULL THEN -liters ELSE 0 END),0) stock FROM diesel_movements WHERE station_id=? OR (station_id IS NULL AND (SELECT COUNT(*) FROM stations)=1)";

const String _beneficiaryDieselStockSql =
    "SELECT COALESCE((SELECT opening_diesel_liters FROM beneficiaries WHERE id=?),0)"
    "+COALESCE((SELECT carried_diesel_liters FROM beneficiaries WHERE id=?),0)"
    "+COALESCE((SELECT SUM(CASE WHEN (kind='delivery' OR (kind='receipt' AND party_receipt=1)) THEN liters WHEN kind='advance' AND irrigation_id IS NULL THEN liters WHEN kind='consumption' THEN -liters ELSE 0 END) FROM diesel_movements WHERE beneficiary_id=?),0) stock";

class AccountingService {
  final AppDatabase database;
  AccountingService([AppDatabase? db]) : database = db ?? AppDatabase.instance;

  // تنبيهات تُجمَّع داخل المعاملة وتُطلق بعد نجاحها فقط (صوت/نافذة منبثقة حسب الإعدادات).
  final List<AppAlert> _pendingAlerts = [];

  Future<T> _withAlerts<T>(Future<T> Function() body) async {
    _pendingAlerts.clear();
    try {
      final r = await body();
      for (final a in List<AppAlert>.of(_pendingAlerts)) {
        AppAlerts.emit(a.title, a.body);
      }
      return r;
    } finally {
      _pendingAlerts.clear();
    }
  }

  Future<int> _accountIdTx(Transaction tx, String code) async {
    final r = await tx.query(
      'accounts',
      columns: ['id'],
      where: 'code=?',
      whereArgs: [code],
      limit: 1,
    );
    if (r.isNotEmpty) return r.first['id'] as int;
    // حسابات أُضيفت بعد إصدارات سابقة: تُنشأ عند غيابها (مثل استعادة نسخة احتياطية قديمة).
    final auto = _autoAccounts[code];
    if (auto == null) throw StateError('الحساب غير موجود: $code');
    return tx.insert('accounts', {'code': code, 'name': auto.$1, 'type': auto.$2});
  }

  /// الحساب الشخصي للعامل. الحساب 2100 هو الحساب التجميعي فقط، بينما كل
  /// حركة تفصيلية تُرحّل إلى حساب فرعي مستقل يمكن تتبعه باسم العامل.
  Future<int> _workerAccountIdTx(Transaction tx, int workerId) async {
    final worker = await tx.query(
      'workers',
      columns: ['name'],
      where: 'id=?',
      whereArgs: [workerId],
      limit: 1,
    );
    if (worker.isEmpty) throw StateError('العامل غير موجود: $workerId');
    final code = '2100.W$workerId';
    final existing = await tx.query(
      'accounts',
      columns: ['id'],
      where: 'code=?',
      whereArgs: [code],
      limit: 1,
    );
    if (existing.isNotEmpty) return (existing.first['id'] as num).toInt();
    final parent = await _accountIdTx(tx, '2100');
    return tx.insert('accounts', {
      'parent_id': parent,
      'code': code,
      'name': 'حساب العامل الشخصي: ${worker.first['name']}',
      'type': 'liability',
    });
  }

  /// الحساب الشخصي للشريك. الحساب 2200 يبقى حساباً تجميعياً، وكل حركة
  /// تفصيلية للشريك تُرحّل إلى حسابه الفرعي المستقل.
  Future<int> _partnerAccountIdTx(Transaction tx, int partnerId) async {
    final partner = await tx.query(
      'partners',
      columns: ['name'],
      where: 'id=?',
      whereArgs: [partnerId],
      limit: 1,
    );
    if (partner.isEmpty) throw StateError('الشريك غير موجود: $partnerId');
    final code = '2200.P$partnerId';
    final existing = await tx.query(
      'accounts',
      columns: ['id'],
      where: 'code=?',
      whereArgs: [code],
      limit: 1,
    );
    if (existing.isNotEmpty) return (existing.first['id'] as num).toInt();
    final parent = await _accountIdTx(tx, '2200');
    return tx.insert('accounts', {
      'parent_id': parent,
      'code': code,
      'name': 'حساب الشريك الشخصي: ${partner.first['name']}',
      'type': 'liability',
    });
  }

  static const Map<String, (String, String)> _autoAccounts = {
    '5040': ('مصروف أجور العمال الشمسية', 'expense'),
    '5050': ('مصروف أجور عمال الديزل', 'expense'),
    '3200': ('حصص الشركاء من الأرباح', 'equity'),
    '3300': ('الأرباح المبقاة', 'equity'),
  };

  Future<int> _selectedStationIdTx(Transaction tx) async {
    final selected = await tx.rawQuery(
      "SELECT p.station_id FROM settings s JOIN pumps p ON p.id=CAST(s.value AS INTEGER) WHERE s.key='selected_pump_id' AND p.active=1 LIMIT 1",
    );
    if (selected.isNotEmpty) return (selected.first['station_id'] as num).toInt();
    final station = await tx.rawQuery('SELECT id FROM stations WHERE active=1 ORDER BY id LIMIT 1');
    return station.isEmpty ? 1 : (station.first['id'] as num).toInt();
  }

  Future<int> _entry(
    Transaction tx, {
    required String description,
    required String referenceType,
    int? referenceId,
    required List<Map<String, Object?>> lines,
    int? userId,
    DateTime? date,
    int? stationId,
  }) async {
    final debit = lines.fold<int>(
      0,
      (s, x) => s + ((x['debit'] as num?)?.round() ?? 0),
    );
    final credit = lines.fold<int>(
      0,
      (s, x) => s + ((x['credit'] as num?)?.round() ?? 0),
    );
    if (debit != credit) {
      throw StateError('القيد غير متوازن: المدين $debit / الدائن $credit');
    }
    if (debit <= 0 || credit <= 0 || lines.isEmpty) {
      throw StateError('القيد المحاسبي يجب أن يحتوي مبلغًا موجبًا ومتوازنًا');
    }
    for (final line in lines) {
      final lineDebit = (line['debit'] as num?)?.toDouble() ?? 0;
      final lineCredit = (line['credit'] as num?)?.toDouble() ?? 0;
      if (lineDebit < 0 ||
          lineCredit < 0 ||
          (lineDebit > 0 && lineCredit > 0) ||
          lineDebit != lineDebit.roundToDouble() ||
          lineCredit != lineCredit.roundToDouble()) {
        throw StateError('سطر القيد المحاسبي يحتوي مبلغًا غير صالح');
      }
    }
    final now = AppClock.now().toIso8601String();
    final entryStationId = stationId ?? await _selectedStationIdTx(tx);
    // تاريخ القيد = تاريخ العملية الفعلي (وليس لحظة الحفظ) حتى لا تُرحَّل
    // الحركات القديمة إلى اليوم ولا يُتجاوز إغلاق الفترة.
    final id = await tx.insert('journal_entries', {
      'station_id': entryStationId,
      'date': (date ?? AppClock.now()).toIso8601String(),
      'reference_type': referenceType,
      'reference_id': referenceId,
      'description': description,
      'status': 'posted',
      'created_by': userId,
      'created_at': now,
    });
    for (final line in lines) {
      await tx.insert('journal_lines', {...line, 'journal_entry_id': id});
    }
    return id;
  }

  Future<Map<String, String>> settings() async {
    // Keep large binary settings out of bulk reads to avoid Android
    // CursorWindow row-size limits. Read those values by key when required.
    final r = await database.query(
      "SELECT key,value FROM settings WHERE key!='pdf_signature_data'",
    );
    return {for (final x in r) x['key'] as String: x['value'] as String};
  }

  Future<bool> _settingBool(String key, {bool fallback = false}) async =>
      (await settings())[key]?.toLowerCase() == 'true' ? true : fallback;


  /// يعكس كل القيود المرحّلة المرتبطة بمرجع معيّن بقيد عكسي (مدين↔دائن).
  /// لا يعدّل القيد الأصلي؛ يبقى مرحّلاً ويُلغى أثره بقيد عكسي مرحّل.
  /// آمن للاستدعاء مرتين: القيد الذي له عكس سابق يُتجاوز.
  Future<int> _reverseEntriesTx(
    Transaction tx, {
    required String referenceType,
    required int referenceId,
    required String reason,
    int? userId,
    String? descriptionEquals,
    DateTime? date,
  }) async {
    final entries = await tx.rawQuery(
      "SELECT je.id,je.description FROM journal_entries je WHERE je.reference_type=? AND je.reference_id=? AND je.status='posted' "
      "${descriptionEquals == null ? '' : 'AND je.description=? '}"
      "AND NOT EXISTS (SELECT 1 FROM journal_entries r WHERE r.reference_type='reversal' AND r.reference_id=je.id)",
      [referenceType, referenceId, if (descriptionEquals != null) descriptionEquals],
    );
    var n = 0;
    for (final e in entries) {
      final eid = e['id'] as int;
      final lines = await tx.query(
        'journal_lines',
        where: 'journal_entry_id=?',
        whereArgs: [eid],
      );
      await _entry(
        tx,
        description: 'عكس قيد رقم $eid: ${e['description']} — $reason',
        referenceType: 'reversal',
        referenceId: eid,
        lines: [
          for (final l in lines)
            {
              'account_id': l['account_id'],
              'beneficiary_id': l['beneficiary_id'],
              'worker_id': l['worker_id'],
              'partner_id': l['partner_id'],
              'debit': l['credit'],
              'credit': l['debit'],
              'memo': 'عكس: ${l['memo'] ?? ''}',
            },
        ],
        userId: userId,
        date: date,
      );
      n++;
    }
    return n;
  }

  Future<void> _assertPeriodOpen(Transaction tx, DateTime date, {int? stationId}) async {
    final station = stationId ?? await _selectedStationIdTx(tx);
    final value = date.toIso8601String();
    final rows = await tx.rawQuery(
      "SELECT id FROM period_closures WHERE station_id=? AND status!='reopened' AND period_start<=? AND ((period_end_exclusive IS NOT NULL AND period_end_exclusive>?) OR (period_end_exclusive IS NULL AND period_end>=?)) LIMIT 1",
      [station, value, value, value],
    );
    if (rows.isNotEmpty) {
      throw StateError('الفترة المحاسبية مغلقة ولا يمكن إضافة حركة إليها');
    }
  }

  Future<void> _assertPeriodRangeOpen(
    Transaction tx, DateTime start, DateTime endExclusive, {int? stationId}
  ) async {
    final station = stationId ?? await _selectedStationIdTx(tx);
    final rows = await tx.rawQuery(
      "SELECT id FROM period_closures WHERE station_id=? AND status!='reopened' AND period_start<? AND ((period_end_exclusive IS NOT NULL AND period_end_exclusive>?) OR (period_end_exclusive IS NULL AND period_end>=?)) LIMIT 1",
      [station, endExclusive.toIso8601String(), start.toIso8601String(), start.toIso8601String()],
    );
    if (rows.isNotEmpty) throw StateError('الفترة المحاسبية المطلوبة مغلقة');
  }

  Future<int> _checkWaiting(
    Transaction tx,
    int beneficiaryId,
    DateTime start, {
    required int minDays,
    required bool override,
    String? reason,
    int? userId,
  }) async {
    // نفحص أقرب سقاية سابقة وأقرب سقاية لاحقة للتاريخ المُدخل، فالإدخال بتاريخ
    // قديم لا يُرفض خطأً بسبب سقاية أحدث، وفي المقابل لا يُسمح بسقاية قريبة جدًا
    // قبل سقاية لاحقة مسجلة.
    final startIso = start.toIso8601String();
    final prev = await tx.rawQuery(
      "SELECT MAX(start_datetime) d FROM irrigations WHERE beneficiary_id=? AND status!='cancelled' AND start_datetime<=?",
      [beneficiaryId, startIso],
    );
    final next = await tx.rawQuery(
      "SELECT MIN(start_datetime) d FROM irrigations WHERE beneficiary_id=? AND status!='cancelled' AND start_datetime>?",
      [beneficiaryId, startIso],
    );
    final prevV = prev.first['d'], nextV = next.first['d'];
    if (prevV == null && nextV == null) return 0;
    var elapsed = 1 << 30;
    if (prevV != null) {
      elapsed = start.difference(DateTime.parse(prevV as String)).inDays;
    }
    if (nextV != null) {
      final gap = DateTime.parse(nextV as String).difference(start).inDays;
      if (gap < elapsed) elapsed = gap;
    }
    if (elapsed < minDays && override) {
      if (reason == null || reason.trim().isEmpty) {
        throw StateError('يجب إدخال سبب تجاوز مدة الانتظار');
      }
      await database.auditTx(
        tx,
        userId: userId,
        operation: 'waiting_period_override',
        table: 'irrigations',
        recordId: null,
        reason: reason,
      );
      return 1;
    }
    return 0;
  }

  /// يحدد طريقة الدفع والصندوق معًا. الصندوق «تابع» للطريقة: إن كان للطريقة صندوق مرتبط
  /// فهو الصندوق الوحيد المسموح، وأي صندوق مختلف يُرفض (حتى لا يتباعد رصيد الصندوق عن قيد
  /// الأستاذ). الطريقة بلا صندوق مرتبط تقبل صندوقًا يُمرَّر صراحةً، وإلا أول صندوق مفعّل.
  /// عند عدم اختيار طريقة تُستخدم أول طريقة نقدية مفعّلة.
  Future<Map<String, int>> resolvePaymentSource(
    DatabaseExecutor ex, {
    int? paymentMethodId,
    int? cashboxId,
  }) async {
    final m = paymentMethodId != null
        ? await ex.rawQuery(
            'SELECT id,cashbox_id FROM payment_methods WHERE id=? AND active=1',
            [paymentMethodId],
          )
        : await ex.rawQuery(
            "SELECT id,cashbox_id FROM payment_methods WHERE active=1 ORDER BY CASE WHEN type='cash' THEN 0 ELSE 1 END, id LIMIT 1",
          );
    if (m.isEmpty) {
      throw ArgumentError(paymentMethodId != null
          ? 'طريقة الدفع غير موجودة أو غير مفعّلة'
          : 'لا توجد طريقة دفع مفعّلة');
    }
    final methodBox = (m.first['cashbox_id'] as num?)?.toInt();
    if (methodBox != null && cashboxId != null && cashboxId != methodBox) {
      throw ArgumentError('الصندوق المختار لا يطابق الصندوق المرتبط بطريقة الدفع');
    }
    var cb = methodBox ?? cashboxId;
    if (cb == null) {
      final c = await ex.rawQuery(
        'SELECT id FROM cashboxes WHERE active=1 ORDER BY id LIMIT 1',
      );
      if (c.isEmpty) throw ArgumentError('لا يوجد صندوق مفعّل');
      cb = (c.first['id'] as num).toInt();
    } else {
      final c = await ex.rawQuery(
        'SELECT id FROM cashboxes WHERE id=? AND active=1',
        [cb],
      );
      if (c.isEmpty) throw ArgumentError('الصندوق غير موجود أو غير مفعّل');
    }
    return {'method': (m.first['id'] as num).toInt(), 'cashbox': cb};
  }

  Future<Map<String, int>> paymentSource({
    int? paymentMethodId,
    int? cashboxId,
  }) async => resolvePaymentSource(
    await database.db,
    paymentMethodId: paymentMethodId,
    cashboxId: cashboxId,
  );

  /// يتحقق من وجود الصندوق فقط. يسمح النظام عمدًا بالرصيد السالب لأن الصندوق
  /// حساب عهدة للصراف له وعليه، ولا يُشترط وجود نقد سابق لإثبات عملية صرف.
  Future<void> _assertCashboxCanSpend(DatabaseExecutor ex, int cashboxId, int amount) async {
    final rows = await ex.rawQuery(
      'SELECT id FROM cashboxes WHERE id=? AND active=1',
      [cashboxId],
    );
    if (rows.isEmpty) {
      throw StateError('الصندوق غير موجود أو غير مفعّل');
    }
  }

  /// محطة العمل الحالية: محطة المضخة المحددة في الإعدادات، وإلا أول محطة فعالة، وإلا 1.
  /// تُقرأ خارج أي معاملة مفتوحة (تفاديًا لتعليق sqflite).
  Future<int> currentStationId() async {
    final set = await settings();
    final pumpId = int.tryParse(set['selected_pump_id'] ?? '');
    if (pumpId != null) {
      final r = await database.query(
        'SELECT station_id FROM pumps WHERE id=? LIMIT 1',
        args: [pumpId],
      );
      final v = r.isEmpty ? null : (r.first['station_id'] as num?)?.toInt();
      if (v != null) return v;
    }
    final r = await database.query(
      'SELECT id FROM stations WHERE active=1 ORDER BY id LIMIT 1',
    );
    return r.isEmpty ? 1 : (r.first['id'] as num).toInt();
  }

  DateTime _day(DateTime d) => DateTime(d.year, d.month, d.day);

  Future<String?> _fiscalRangeError(DatabaseExecutor tx, DateTime start, DateTime endExclusive) async {
    if (!endExclusive.isAfter(start)) return 'نهاية السنة المالية غير صحيحة';
    if (_day(start) != start || _day(endExclusive) != endExclusive) return 'يجب أن تكون حدود السنة المالية عند منتصف الليل';
    final setting = await tx.rawQuery("SELECT value FROM settings WHERE key='financial_year_start' LIMIT 1");
    final mmdd = setting.isEmpty ? '01-01' : '${setting.first['value']}';
    final expectedStart = PeriodRanges.financialYearStart(start, mmdd);
    final expectedEnd = PeriodRanges.financialYearStart(DateTime(start.year + 1, 12, 31), mmdd);
    if (_day(expectedStart) != _day(start) || _day(expectedEnd) != _day(endExclusive)) {
      return 'النطاق لا يطابق سنة مالية كاملة حسب إعداد بداية السنة ($mmdd)';
    }
    if (endExclusive.isAfter(AppClock.now())) return 'لا يمكن إقفال سنة مالية لم تنتهِ بعد';
    return null;
  }

  Future<List<Map<String, Object?>>> _subledgerReconciliationTx(
    Transaction tx, {required int stationId, required DateTime endExclusive}
  ) async {
    final end = endExclusive.toIso8601String();
    final financialDeliverySetting = await tx.rawQuery(
      "SELECT value FROM settings WHERE key='diesel_delivery_financial_credit' LIMIT 1",
    );
    final financialDeliveryValue = financialDeliverySetting.isEmpty
        ? ''
        : '${financialDeliverySetting.first['value']}';
    final financialDeliveries = financialDeliveryValue.toLowerCase() == 'true';

    final beneficiaries = await tx.rawQuery('''
      SELECT b.id,b.name,
        COALESCE(b.opening_balance,0)+COALESCE(b.carried_balance,0)
        -COALESCE(adj.balance,0)+COALESCE(ir.total,0)+COALESCE(dm.advances,0)
        -COALESCE(pay.total,0)
        -CASE WHEN ?=1 THEN COALESCE(dm.deliveries,0) ELSE 0 END AS subledger_balance,
        COALESCE(gl.balance,0) AS general_ledger_balance
      FROM beneficiaries b
      LEFT JOIN (
        SELECT jl.beneficiary_id, SUM(jl.debit-jl.credit) balance
        FROM journal_entries je JOIN journal_lines jl ON jl.journal_entry_id=je.id
        JOIN accounts a ON a.id=jl.account_id
        WHERE je.status='posted' AND je.date>=? AND a.code='1200'
          AND je.reference_type IN ('beneficiary_opening','beneficiary_carried')
          AND jl.beneficiary_id IN (SELECT id FROM beneficiaries WHERE station_id=?)
        GROUP BY jl.beneficiary_id
      ) adj ON adj.beneficiary_id=b.id
      LEFT JOIN (
        SELECT i.beneficiary_id,i.station_id,SUM(i.total_amount) total
        FROM irrigations i
        WHERE i.station_id=? AND i.status!='cancelled' AND i.start_datetime<?
        GROUP BY i.beneficiary_id,i.station_id
      ) ir ON ir.beneficiary_id=b.id AND ir.station_id=b.station_id
      LEFT JOIN (
        SELECT d.beneficiary_id,
          SUM(CASE WHEN d.kind='advance' AND d.irrigation_id IS NULL THEN d.amount ELSE 0 END) advances,
          SUM(CASE WHEN d.kind='delivery' THEN d.amount ELSE 0 END) deliveries
        FROM diesel_movements d
        WHERE d.date<? AND d.beneficiary_id IN (SELECT id FROM beneficiaries WHERE station_id=?)
        GROUP BY d.beneficiary_id
      ) dm ON dm.beneficiary_id=b.id
      LEFT JOIN (
        SELECT p.beneficiary_id,SUM(p.amount) total
        FROM payments p
        WHERE p.status='posted' AND p.date<?
          AND p.beneficiary_id IN (SELECT id FROM beneficiaries WHERE station_id=?)
        GROUP BY p.beneficiary_id
      ) pay ON pay.beneficiary_id=b.id
      LEFT JOIN (
        SELECT jl.beneficiary_id, SUM(jl.debit-jl.credit) balance
        FROM journal_entries je JOIN journal_lines jl ON jl.journal_entry_id=je.id
        JOIN accounts a ON a.id=jl.account_id
        WHERE je.station_id=? AND je.status='posted' AND je.date<? AND a.code='1200'
        GROUP BY jl.beneficiary_id
      ) gl ON gl.beneficiary_id=b.id
      WHERE b.station_id=?
    ''', [financialDeliveries ? 1 : 0, end, stationId, stationId, end, end, stationId, end, stationId, stationId, end, stationId]);
    final beneficiaryReconciliation = <Map<String, Object?>>[];
    for (final beneficiary in beneficiaries) {
      final subledgerBalance = (beneficiary['subledger_balance'] as num?)?.round() ?? 0;
      final ledgerBalance = (beneficiary['general_ledger_balance'] as num?)?.round() ?? 0;
      if (subledgerBalance != ledgerBalance) {
        beneficiaryReconciliation.add({
          'id': beneficiary['id'], 'name': beneficiary['name'],
          'subledger_balance': subledgerBalance,
          'general_ledger_balance': ledgerBalance,
          'difference': subledgerBalance - ledgerBalance,
        });
      }
    }

    Future<Map<String, Object?>> reconcileControlAccount({
      required String kind,
      required String accountCode,
      required String table,
    }) async {
      final control = await tx.rawQuery('''
        SELECT COALESCE(SUM(jl.credit-jl.debit),0) balance
        FROM journal_lines jl JOIN journal_entries je ON je.id=jl.journal_entry_id
        WHERE je.station_id=? AND je.status='posted' AND je.date<?
          AND jl.account_id IN (
            SELECT a.id FROM accounts a
            WHERE a.code=? OR a.parent_id=(SELECT id FROM accounts WHERE code=?)
          )
      ''', [stationId, end, accountCode, accountCode]);
      final entityColumn = table == 'workers' ? 'worker_id' : 'partner_id';
      final codePrefix = table == 'workers' ? '2100.W' : '2200.P';
      final subsidiary = await tx.rawQuery('''
        SELECT COALESCE(SUM(jl.credit-jl.debit),0) balance
        FROM journal_lines jl JOIN journal_entries je ON je.id=jl.journal_entry_id
        WHERE je.station_id=? AND je.status='posted' AND je.date<? AND (
          jl.account_id IN (
            SELECT a.id FROM accounts a JOIN $table x ON a.code=('$codePrefix'||x.id)
            WHERE x.station_id=?
          ) OR (
            jl.account_id=(SELECT id FROM accounts WHERE code=?)
            AND jl.$entityColumn IN (SELECT id FROM $table WHERE station_id=?)
          )
        )
      ''', [stationId, end, stationId, accountCode, stationId]);
      final controlBalance = (control.first['balance'] as num?)?.round() ?? 0;
      final subsidiaryBalance = (subsidiary.first['balance'] as num?)?.round() ?? 0;
      return {
        'kind': kind,
        'control_account': accountCode,
        'subledger_balance': subsidiaryBalance,
        'general_ledger_balance': controlBalance,
        'difference': subsidiaryBalance - controlBalance,
      };
    }

    final workers = await reconcileControlAccount(
      kind: 'workers', accountCode: '2100', table: 'workers',
    );
    final partners = await reconcileControlAccount(
      kind: 'partners', accountCode: '2200', table: 'partners',
    );
    final beneficiaryTotal = beneficiaries.fold<int>(
      0, (sum, row) => sum + ((row['subledger_balance'] as num?)?.round() ?? 0),
    );
    final beneficiaryLedgerTotal = await tx.rawQuery('''
      SELECT COALESCE(SUM(jl.debit-jl.credit),0) balance
      FROM journal_entries je JOIN journal_lines jl ON jl.journal_entry_id=je.id
      JOIN accounts a ON a.id=jl.account_id
      WHERE je.station_id=? AND je.status='posted' AND je.date<? AND a.code='1200'
    ''', [stationId, end]);
    final totalLedgerBalance = (beneficiaryLedgerTotal.first['balance'] as num?)?.round() ?? 0;
    return [
      {
        'kind': 'beneficiaries',
        'control_account': '1200',
        'party_count': beneficiaries.length,
        'subledger_balance': beneficiaryTotal,
        'general_ledger_balance': totalLedgerBalance,
        'difference': beneficiaryTotal - totalLedgerBalance,
        'mismatches': beneficiaryReconciliation,
      },
      workers,
      partners,
    ];
  }

  Future<List<Map<String, Object?>>> _cashReconciliationTargetsTx(
    Transaction tx, {required int stationId, required DateTime endExclusive}
  ) async {
    final boxes = await tx.rawQuery('''
      SELECT c.id,c.name,c.currency,
        COALESCE(NULLIF(c.ledger_account_code,''),
          NULLIF((SELECT pm.ledger_account_code FROM payment_methods pm
            WHERE pm.cashbox_id=c.id AND pm.active=1 ORDER BY pm.id LIMIT 1),''),
          CASE (SELECT pm.type FROM payment_methods pm
            WHERE pm.cashbox_id=c.id AND pm.active=1 ORDER BY pm.id LIMIT 1)
            WHEN 'bank_transfer' THEN '1100' WHEN 'wallet' THEN '1120' ELSE '1000' END
        ) code,
        (SELECT GROUP_CONCAT(DISTINCT pm.type) FROM payment_methods pm
          WHERE pm.cashbox_id=c.id AND pm.active=1) method_types
      FROM cashboxes c
      WHERE c.station_id=? AND (c.active=1 OR c.current_balance<>0)
      ORDER BY c.id
    ''', [stationId]);
    final grouped = <String, Map<String, Object?>>{};
    for (final box in boxes) {
      final code = '${box['code'] ?? '1000'}';
      final group = grouped.putIfAbsent(code, () => {
        'currencies': <String>{},
        'box_names': <String>{},
        'box_ids': <int>{},
        'method_types': <String>{},
      });
      (group['currencies'] as Set<String>).add('${box['currency'] ?? 'YER'}');
      (group['box_names'] as Set<String>).add('${box['name']}');
      (group['box_ids'] as Set<int>).add((box['id'] as num).toInt());
      final methodTypes = '${box['method_types'] ?? ''}'.split(',').where((x) => x.isNotEmpty);
      (group['method_types'] as Set<String>).addAll(methodTypes);
    }
    final codes = <String>{'1000', '1100', '1120', ...grouped.keys}.toList()..sort();
    final placeholders = List.filled(codes.length, '?').join(',');
    final accountRows = await tx.rawQuery(
      'SELECT id,code,name FROM accounts WHERE code IN ($placeholders)', codes,
    );
    final accounts = {for (final row in accountRows) '${row['code']}': row};
    final ledgerRows = await tx.rawQuery('''
      SELECT a.code,COALESCE(SUM(jl.debit-jl.credit),0) balance
      FROM journal_entries je JOIN journal_lines jl ON jl.journal_entry_id=je.id
      JOIN accounts a ON a.id=jl.account_id
      WHERE je.station_id=? AND je.status='posted' AND je.date<?
        AND a.code IN ($placeholders)
      GROUP BY a.code
    ''', [stationId, endExclusive.toIso8601String(), ...codes]);
    final ledgerBalances = {
      for (final row in ledgerRows)
        '${row['code']}': (row['balance'] as num?)?.round() ?? 0,
    };
    final result = <Map<String, Object?>>[];
    for (final code in codes) {
      final group = grouped[code];
      final bookBalance = ledgerBalances[code] ?? 0;
      if (group == null && bookBalance == 0) continue;
      final currencies = (group?['currencies'] as Set<String>?) ?? <String>{};
      final methodTypes = (group?['method_types'] as Set<String>?) ?? <String>{};
      final isMixedSource = methodTypes.contains('cash') &&
          (methodTypes.contains('bank_transfer') || methodTypes.contains('wallet'));
      final sourceType = isMixedSource
          ? 'other'
          : methodTypes.contains('bank_transfer') || code == '1100'
              ? 'bank_statement'
              : methodTypes.contains('wallet') || code == '1120'
                  ? 'wallet_statement'
                  : methodTypes.contains('cash') || code == '1000' || methodTypes.isEmpty
                      ? 'cash_count'
                      : 'other';
      final account = accounts[code];
      result.add({
        'account_code': code,
        'account_name': '${account?['name'] ?? 'حساب $code'}',
        'cashbox_names': ((group?['box_names'] as Set<String>?) ?? <String>{}).toList()..sort(),
        'cashbox_ids': ((group?['box_ids'] as Set<int>?) ?? <int>{}).toList()..sort(),
        'currency': currencies.length == 1 ? currencies.single : currencies.isEmpty ? 'YER' : 'MIXED',
        'currency_conflict': currencies.length > 1,
        'source_type': sourceType,
        'book_balance': bookBalance,
        'account_exists': account != null,
      });
    }
    return result;
  }

  Future<Map<String, Object?>> _cashReconciliationCheckTx(
    Transaction tx, {
      required int stationId,
      required DateTime start,
      required DateTime endExclusive,
    }
  ) async {
    final targets = await _cashReconciliationTargetsTx(
      tx, stationId: stationId, endExclusive: endExclusive,
    );
    final rows = <Map<String, Object?>>[];
    final missing = <Map<String, Object?>>[];
    final mismatches = <Map<String, Object?>>[];
    for (final target in targets) {
      final code = '${target['account_code']}';
      if (target['account_exists'] != true || target['currency_conflict'] == true) {
        final invalid = {
          ...target,
          'reason': target['account_exists'] != true ? 'missing_ledger_account' : 'mixed_currency',
          'evidence_status': target['account_exists'] != true ? 'invalid_account' : 'mixed_currency',
        };
        rows.add(invalid);
        mismatches.add(invalid);
        continue;
      }
      final records = await tx.query(
        'cash_reconciliations',
        where: 'station_id=? AND period_start=? AND period_end_exclusive=? AND account_code=?',
        whereArgs: [stationId, start.toIso8601String(), endExclusive.toIso8601String(), code],
        orderBy: 'id DESC',
        limit: 1,
      );
      if (records.isEmpty) {
        missing.add(target);
        rows.add({...target, 'evidence_status': 'missing'});
        continue;
      }
      final saved = records.first;
      final storedBook = (saved['book_balance'] as num).round();
      final currentBook = (target['book_balance'] as num).round();
      final actual = (saved['actual_balance'] as num).round();
      final difference = actual - currentBook;
      final stale = storedBook != currentBook;
      final accepted = saved['status'] == 'matched' &&
          (saved['difference'] as num).round() == 0 && difference == 0 &&
          saved['approved_by'] != null && !stale;
      final checked = {
        ...target,
        'actual_balance': actual,
        'difference': difference,
        'stored_book_balance': storedBook,
        'reference': saved['reference'],
        'reconciled_at': saved['created_at'],
        'evidence_status': accepted ? 'matched' : stale ? 'stale' : 'variance',
      };
      rows.add(checked);
      if (!accepted) mismatches.add(checked);
    }
    return {
      'valid': missing.isEmpty && mismatches.isEmpty,
      'rows': rows,
      'missing': missing,
      'mismatches': mismatches,
    };
  }

  Future<List<Map<String, Object?>>> cashReconciliationTargets({
    required int stationId,
    required DateTime endExclusive,
  }) => database.transaction((tx) => _cashReconciliationTargetsTx(
    tx, stationId: stationId, endExclusive: endExclusive,
  ));

  /// يسجل لقطة العد النقدي/كشف الحساب لكل حساب مطلوب؛ لا ينشئ قيد تسوية تلقائيًا.
  Future<List<Map<String, Object?>>> recordCashReconciliations({
    required int stationId,
    required DateTime start,
    required DateTime endExclusive,
    required int userId,
    required List<Map<String, Object?>> entries,
  }) => database.transaction((tx) async {
    final user = await tx.query(
      'app_users', columns: ['role', 'active', 'station_id'], where: 'id=?', whereArgs: [userId], limit: 1,
    );
    if (user.isEmpty || user.first['active'] != 1 || user.first['role'] != 'manager') {
      throw StateError('مطابقة النقد والبنك واعتمادها متاحان للمدير النشط فقط');
    }
    final assignedStationId = user.first['station_id'] as num?;
    if (assignedStationId != null && assignedStationId.toInt() != stationId) {
      throw StateError('لا يملك هذا المدير صلاحية مطابقة حسابات محطة أخرى');
    }
    final rangeError = await _fiscalRangeError(tx, start, endExclusive);
    if (rangeError != null) throw StateError(rangeError);
    final targets = await _cashReconciliationTargetsTx(
      tx, stationId: stationId, endExclusive: endExclusive,
    );
    if (targets.isEmpty) throw StateError('لا توجد حسابات نقدية أو بنكية مطلوبة للمطابقة');
    final targetByCode = {for (final target in targets) '${target['account_code']}': target};
    final submittedCodes = entries.map((row) => '${row['account_code'] ?? ''}').toList();
    if (submittedCodes.toSet().length != submittedCodes.length ||
        submittedCodes.length != targetByCode.length ||
        !submittedCodes.toSet().containsAll(targetByCode.keys)) {
      throw StateError('أدخل رصيدًا فعليًا لكل حساب نقدي أو بنكي ظاهر في قائمة المطابقة، دون تكرار');
    }
    for (final target in targets) {
      if (target['account_exists'] != true) {
        throw StateError('الحساب ${target['account_code']} غير موجود في دليل الأستاذ');
      }
      if (target['currency_conflict'] == true) {
        throw StateError('الصناديق التابعة للحساب ${target['account_code']} تستخدم عملات مختلفة؛ افصل الحسابات قبل المطابقة');
      }
    }
    final createdAt = AppClock.now().toIso8601String();
    final result = <Map<String, Object?>>[];
    for (final entry in entries) {
      final code = '${entry['account_code']}';
      final target = targetByCode[code]!;
      final rawAmount = entry['actual_balance'];
      if (rawAmount is! num || rawAmount != rawAmount.round()) {
        throw ArgumentError('الرصيد الفعلي للحساب $code يجب أن يكون عددًا صحيحًا بوحدة العملة');
      }
      final actualBalance = rawAmount.round();
      final sourceType = '${target['source_type']}';
      if (sourceType == 'cash_count' && actualBalance < 0) {
        throw ArgumentError('لا يمكن أن يكون النقد المعدود سالبًا للحساب $code');
      }
      final reference = '${entry['reference'] ?? ''}'.trim();
      if (sourceType != 'cash_count' && reference.isEmpty) {
        throw ArgumentError('مرجع كشف الحساب مطلوب للحساب $code');
      }
      final bookBalance = (target['book_balance'] as num).round();
      final difference = actualBalance - bookBalance;
      final matched = difference == 0;
      final id = await tx.insert('cash_reconciliations', {
        'station_id': stationId,
        'period_start': start.toIso8601String(),
        'period_end_exclusive': endExclusive.toIso8601String(),
        'account_code': code,
        'account_name': target['account_name'],
        'currency': target['currency'],
        'source_type': sourceType,
        'book_balance': bookBalance,
        'actual_balance': actualBalance,
        'difference': difference,
        'reference': reference.isEmpty ? null : reference,
        'notes': '${entry['notes'] ?? ''}'.trim(),
        'status': matched ? 'matched' : 'variance',
        'created_by': userId,
        'approved_by': matched ? userId : null,
        'approved_at': matched ? createdAt : null,
        'created_at': createdAt,
      });
      await database.auditTx(
        tx,
        userId: userId,
        operation: 'cash_reconciliation',
        table: 'cash_reconciliations',
        recordId: id,
        newValues: {
          'station_id': stationId,
          'period_start': start.toIso8601String(),
          'period_end_exclusive': endExclusive.toIso8601String(),
          'account_code': code,
          'source_type': sourceType,
          'book_balance': bookBalance,
          'actual_balance': actualBalance,
          'difference': difference,
          'status': matched ? 'matched' : 'variance',
          'reference': reference,
        },
        reason: matched ? 'اعتماد مطابقة صفرية' : 'تسجيل فرق للمراجعة؛ لا ينشأ قيد تسوية تلقائيًا',
      );
      result.add({
        'id': id,
        'account_code': code,
        'book_balance': bookBalance,
        'actual_balance': actualBalance,
        'difference': difference,
        'status': matched ? 'matched' : 'variance',
      });
    }
    return result;
  });

  Future<Map<String, Object?>> _fiscalPreviewTx(
    Transaction tx, {required int stationId, required DateTime start, required DateTime endExclusive}
  ) async {
    final errors = <String>[];
    final rangeError = await _fiscalRangeError(tx, start, endExclusive);
    if (rangeError != null) errors.add(rangeError);
    final station = await tx.query('stations', where: 'id=? AND active=1', whereArgs: [stationId], limit: 1);
    if (station.isEmpty) errors.add('المحطة غير موجودة أو غير نشطة');
    final overlapping = await tx.rawQuery(
      "SELECT id FROM period_closures WHERE station_id=? AND status!='reopened' AND period_start<? AND ((period_end_exclusive IS NOT NULL AND period_end_exclusive>?) OR (period_end_exclusive IS NULL AND period_end>=?)) LIMIT 1",
      [stationId, endExclusive.toIso8601String(), start.toIso8601String(), start.toIso8601String()],
    );
    if (overlapping.isNotEmpty) errors.add('تتداخل هذه السنة مع فترة مغلقة سابقًا');
    final args = [stationId, start.toIso8601String(), endExclusive.toIso8601String()];
    final unassigned = await tx.rawQuery('SELECT COUNT(*) n FROM journal_entries WHERE station_id IS NULL AND date>=? AND date<?', [start.toIso8601String(), endExclusive.toIso8601String()]);
    final unassignedCount = (unassigned.first['n'] as num).toInt();
    if (unassignedCount > 0) errors.add('يوجد $unassignedCount قيدًا قديمًا غير منسوب إلى محطة؛ يلزم تصنيفه قبل الإقفال');
    final unposted = await tx.rawQuery("SELECT COUNT(*) n FROM journal_entries WHERE station_id=? AND date>=? AND date<? AND status!='posted'", args);
    final unpostedCount = (unposted.first['n'] as num).toInt();
    if (unpostedCount > 0) errors.add('توجد قيود غير مرحلة في الفترة');
    final unbalanced = await tx.rawQuery(
      "SELECT COUNT(*) n FROM (SELECT je.id FROM journal_entries je LEFT JOIN journal_lines jl ON jl.journal_entry_id=je.id WHERE je.station_id=? AND je.date>=? AND je.date<? AND je.status='posted' GROUP BY je.id HAVING COUNT(jl.id)=0 OR ROUND(SUM(jl.debit),2)<>ROUND(SUM(jl.credit),2))",
      args,
    );
    final unbalancedCount = (unbalanced.first['n'] as num).toInt();
    if (unbalancedCount > 0) errors.add('توجد قيود يومية غير متوازنة');
    final trialBalance = await tx.rawQuery(
      "SELECT a.type,COALESCE(SUM(jl.debit),0) debit,COALESCE(SUM(jl.credit),0) credit,COALESCE(SUM(jl.debit-jl.credit),0) debit_balance,COALESCE(SUM(jl.credit-jl.debit),0) credit_balance FROM journal_entries je JOIN journal_lines jl ON jl.journal_entry_id=je.id JOIN accounts a ON a.id=jl.account_id WHERE je.station_id=? AND je.date<? AND je.status='posted' GROUP BY a.type ORDER BY a.type",
      [stationId, endExclusive.toIso8601String()],
    );
    final tbDebit = trialBalance.fold<int>(0, (n, r) => n + (r['debit'] as num).round());
    final tbCredit = trialBalance.fold<int>(0, (n, r) => n + (r['credit'] as num).round());
    if (tbDebit != tbCredit) errors.add('ميزان المراجعة غير متوازن عند نهاية الفترة: مدين $tbDebit / دائن $tbCredit');

    // مطابقة الموجود الفعلي حاليًا مع دفاتر الأستاذ للصناديق التابعة لهذه المحطة.
    // لا نقارن النقد الحالي بتاريخ تاريخي؛ المقارنة تستخدم كامل حركة الأستاذ حتى الآن.
    final cashboxes = await tx.rawQuery(
      "SELECT COALESCE(NULLIF(c.ledger_account_code,''),(SELECT NULLIF(pm.ledger_account_code,'') FROM payment_methods pm WHERE pm.cashbox_id=c.id AND pm.active=1 ORDER BY pm.id LIMIT 1),'1000') code,COALESCE(SUM(c.current_balance),0) balance FROM cashboxes c WHERE c.station_id=? GROUP BY COALESCE(NULLIF(c.ledger_account_code,''),(SELECT NULLIF(pm.ledger_account_code,'') FROM payment_methods pm WHERE pm.cashbox_id=c.id AND pm.active=1 ORDER BY pm.id LIMIT 1),'1000')",
      [stationId],
    );
    final cashAccountCodes = <String>{'1000', '1100', '1120', ...cashboxes.map((r) => '${r['code']}')}.toList()..sort();
    final cashLedger = await tx.rawQuery(
      "SELECT a.code,COALESCE(SUM(jl.debit-jl.credit),0) balance FROM journal_entries je JOIN journal_lines jl ON jl.journal_entry_id=je.id JOIN accounts a ON a.id=jl.account_id WHERE je.station_id=? AND je.status='posted' AND a.code IN (${List.filled(cashAccountCodes.length, '?').join(',')}) GROUP BY a.code",
      [stationId, ...cashAccountCodes],
    );
    final cashByCode = <String, int>{for (final r in cashboxes) '${r['code']}': (r['balance'] as num).round()};
    final ledgerByCode = <String, int>{for (final r in cashLedger) '${r['code']}': (r['balance'] as num).round()};
    final cashCodes = {...cashByCode.keys, ...ledgerByCode.keys};
    final cashReconciliation = [
      for (final code in cashCodes.toList()..sort())
        {
          'code': code,
          'cashbox_balance': cashByCode[code] ?? 0,
          'ledger_balance': ledgerByCode[code] ?? 0,
          'difference': (cashByCode[code] ?? 0) - (ledgerByCode[code] ?? 0),
        },
    ];
    final cashMismatch = cashReconciliation.where((r) => r['difference'] != 0).toList();
    if (cashMismatch.isNotEmpty) {
      final details = cashMismatch.map((r) => "${r['code']}: فرق ${r['difference']}").join('، ');
      errors.add('أرصدة الصناديق الحالية لا تطابق حسابات النقد في الأستاذ ($details)؛ سوِّ الفروق قبل الإقفال');
    }

    final actualCashCheck = await _cashReconciliationCheckTx(
      tx, stationId: stationId, start: start, endExclusive: endExclusive,
    );
    final actualCashMissing = actualCashCheck['missing'] as List<Map<String, Object?>>;
    final actualCashMismatches = actualCashCheck['mismatches'] as List<Map<String, Object?>>;
    if (actualCashMissing.isNotEmpty) {
      final codes = actualCashMissing.map((r) => '${r['account_code']}').join('، ');
      errors.add('لم تُسجل مطابقة العد النقدي/كشوف الحسابات عند نهاية السنة للحسابات: $codes');
    }
    if (actualCashMismatches.isNotEmpty) {
      final details = actualCashMismatches.map((r) {
        final reason = switch ('${r['reason'] ?? r['evidence_status']}') {
          'stale' => 'تغير رصيد الدفاتر بعد المطابقة',
          'mixed_currency' => 'عملات مختلطة في الحساب نفسه',
          'missing_ledger_account' => 'الحساب غير موجود في دليل الأستاذ',
          _ => 'فرق ${r['difference'] ?? 'غير معتمد'}',
        };
        return '${r['account_code']}: $reason';
      }).join('، ');
      errors.add('مطابقة النقد والبنك غير مكتملة أو بها فروق ($details)؛ أعد المطابقة بعد التحقق');
    }

    final subledgerReconciliation = await _subledgerReconciliationTx(
      tx, stationId: stationId, endExclusive: endExclusive,
    );
    final subledgerMismatches = subledgerReconciliation.where((row) {
      final partyMismatches = row['mismatches'] as List?;
      return row['difference'] != 0 || (partyMismatches?.isNotEmpty ?? false);
    }).toList();
    if (subledgerMismatches.isNotEmpty) {
      final details = subledgerMismatches.map((row) {
        final label = switch ('${row['kind']}') {
          'beneficiaries' => 'المستفيدون',
          'workers' => 'العمال',
          'partners' => 'الشركاء',
          _ => '${row['kind']}',
        };
        final parties = (row['mismatches'] as List?)?.length ?? 0;
        return '$label: فرق ${row['difference']}${parties > 0 ? ' ($parties حسابات)' : ''}';
      }).join('، ');
      errors.add('توجد فروق بين الدفاتر الفرعية والأستاذ العام ($details)؛ عالجها قبل الإقفال');
    }

    final carryAccounts = await tx.rawQuery(
      "SELECT a.code,a.name,a.type,COALESCE(SUM(jl.debit),0) debit,COALESCE(SUM(jl.credit),0) credit,COALESCE(SUM(jl.credit-jl.debit),0) credit_balance FROM journal_entries je JOIN journal_lines jl ON jl.journal_entry_id=je.id JOIN accounts a ON a.id=jl.account_id WHERE je.station_id=? AND je.date<? AND je.status='posted' AND a.type IN ('asset','liability','equity') GROUP BY a.id,a.code,a.name,a.type HAVING ABS(COALESCE(SUM(jl.credit-jl.debit),0))>0 ORDER BY a.code",
      [stationId, endExclusive.toIso8601String()],
    );
    final warnings = <String>[
      'تقييم مخزون الديزل ماليًا غير مشمول بالإقفال؛ راجع قيمة المخزون وطريقة التقييم المعتمدة يدويًا قبل الاعتماد.',
      'توزيع أرباح الشركاء لا يتم تلقائيًا عند الإقفال؛ راجع سياسة التوزيع ونفّذها قبل إغلاق السنة إذا لزم.',
    ];
    final salaryWorkers = await tx.rawQuery(
      "SELECT COUNT(*) n FROM workers WHERE station_id=? AND active=1 AND pay_type='fixed' AND fixed_salary>0",
      [stationId],
    );
    final fixedSalaryWorkers = (salaryWorkers.first['n'] as num).toInt();
    if (fixedSalaryWorkers > 0) {
      warnings.add('يوجد $fixedSalaryWorkers عامل بأجر شهري ثابت. لا يحفظ النظام تاريخ التعيين أو تغيّر الأجر؛ راجع سجل استحقاقات الرواتب يدويًا قبل الاعتماد.');
    }
    final pnlRows = await tx.rawQuery(
      "SELECT a.id account_id,a.code,a.name,a.type,COALESCE(SUM(jl.debit),0) debit,COALESCE(SUM(jl.credit),0) credit,COALESCE(SUM(jl.credit-jl.debit),0) net FROM journal_entries je JOIN journal_lines jl ON jl.journal_entry_id=je.id JOIN accounts a ON a.id=jl.account_id WHERE je.station_id=? AND je.date>=? AND je.date<? AND je.status='posted' AND a.type IN ('revenue','expense') GROUP BY a.id,a.code,a.name,a.type HAVING ABS(COALESCE(SUM(jl.credit-jl.debit),0))>0 ORDER BY a.code",
      args,
    );
    var income = 0;
    var expenses = 0;
    for (final row in pnlRows) {
      final net = (row['net'] as num).round();
      if (row['type'] == 'revenue') income += net;
      if (row['type'] == 'expense') expenses -= net;
    }
    final entries = await tx.rawQuery("SELECT COUNT(*) n FROM journal_entries WHERE station_id=? AND date>=? AND date<? AND status='posted'", args);
    return {
      'valid': errors.isEmpty, 'errors': errors, 'station_id': stationId,
      'start': start.toIso8601String(), 'end_exclusive': endExclusive.toIso8601String(),
      'income': income, 'expenses': expenses, 'net_profit': income - expenses,
      'journal_entry_count': (entries.first['n'] as num).toInt(),
      'unassigned_count': unassignedCount, 'unposted_count': unpostedCount,
      'unbalanced_count': unbalancedCount, 'overlap': overlapping.isNotEmpty,
      'pnl_accounts': pnlRows,
      'trial_balance': trialBalance,
      'trial_balance_debit': tbDebit,
      'trial_balance_credit': tbCredit,
      'cashbox_reconciliation': cashReconciliation,
      'cashbox_reconciliation_as_of': AppClock.now().toIso8601String(),
      'cashbox_mismatches': cashMismatch,
      'actual_cash_reconciliation': actualCashCheck['rows'],
      'actual_cash_missing': actualCashMissing,
      'actual_cash_mismatches': actualCashMismatches,
      'actual_cash_reconciliation_valid': actualCashCheck['valid'],
      'subledger_reconciliation': subledgerReconciliation,
      'subledger_mismatches': subledgerMismatches,
      'carry_accounts': carryAccounts,
      'warnings': warnings,
      'fixed_salary_workers': fixedSalaryWorkers,
      'partner_distributions_automatic': false,
    };
  }

  Future<Map<String, Object?>> previewFiscalYear({required int stationId, required DateTime start, required DateTime endExclusive}) async =>
      database.transaction((tx) => _fiscalPreviewTx(tx, stationId: stationId, start: start, endExclusive: endExclusive));

  /// يقفل سنة كاملة؛ أرصدة الميزانية تبقى في دفتر الأستاذ المتصل ولا تُكرر بقيود افتتاحية.
  Future<int> closeFiscalYear({required int stationId, required DateTime start, required DateTime endExclusive, required int userId, String? notes}) async =>
      database.transaction((tx) async {
        final user = await tx.query('app_users', columns: ['role', 'active'], where: 'id=?', whereArgs: [userId], limit: 1);
        if (user.isEmpty || user.first['active'] != 1 || user.first['role'] != 'manager') throw StateError('إقفال السنة المالية متاح للمدير النشط فقط');
        final preview = await _fiscalPreviewTx(tx, stationId: stationId, start: start, endExclusive: endExclusive);
        if (preview['valid'] != true) throw StateError((preview['errors'] as List).join('؛ '));
        final closeDate = endExclusive.subtract(const Duration(microseconds: 1));
        final id = await tx.insert('period_closures', {
          'station_id': stationId, 'period_start': start.toIso8601String(),
          'period_end': closeDate.toIso8601String(), 'period_end_exclusive': endExclusive.toIso8601String(),
          'closed_at': AppClock.now().toIso8601String(), 'closed_by': userId,
          'opening_transfer': 0, 'net_profit': preview['net_profit'], 'status': 'closing', 'notes': notes,
          'reconciliation_json': jsonEncode({
            'journal_entry_count': preview['journal_entry_count'],
            'trial_balance': preview['trial_balance'],
            'trial_balance_debit': preview['trial_balance_debit'],
            'trial_balance_credit': preview['trial_balance_credit'],
            'cashbox_reconciliation': preview['cashbox_reconciliation'],
            'cashbox_reconciliation_as_of': preview['cashbox_reconciliation_as_of'],
            'actual_cash_reconciliation': preview['actual_cash_reconciliation'],
            'actual_cash_reconciliation_valid': preview['actual_cash_reconciliation_valid'],
            'subledger_reconciliation': preview['subledger_reconciliation'],
            'carry_accounts': preview['carry_accounts'],
            'income': preview['income'], 'expenses': preview['expenses'],
            'net_profit': preview['net_profit'],
            'warnings': preview['warnings'],
            'fixed_salary_workers': preview['fixed_salary_workers'],
            'partner_distributions_automatic': false,
          }),
        });
        final lines = <Map<String, Object?>>[];
        for (final account in preview['pnl_accounts'] as List<Map<String, Object?>>) {
          final net = (account['net'] as num).round();
          if (net != 0) lines.add({'account_id': account['account_id'], 'debit': net > 0 ? net : 0, 'credit': net < 0 ? -net : 0, 'memo': 'إقفال السنة المالية ${start.year}'});
        }
        final profit = (preview['net_profit'] as num).round();
        if (profit != 0) lines.add({'account_id': await _accountIdTx(tx, '3300'), 'debit': profit < 0 ? -profit : 0, 'credit': profit > 0 ? profit : 0, 'memo': 'صافي نتيجة السنة المالية ${start.year}'});
        int? closingEntryId;
        if (lines.isNotEmpty) {
          closingEntryId = await _entry(tx, description: 'إقفال السنة المالية ${start.year}', referenceType: 'year_close', referenceId: id, lines: lines, userId: userId, date: closeDate, stationId: stationId);
        }
        await tx.update('period_closures', {'status': 'closed', 'close_journal_entry_id': closingEntryId}, where: 'id=?', whereArgs: [id]);
        await database.auditTx(tx, userId: userId, operation: 'close_fiscal_year', table: 'period_closures', recordId: id,
          newValues: {'station_id': stationId, 'start': start.toIso8601String(), 'end_exclusive': endExclusive.toIso8601String(), 'income': preview['income'], 'expenses': preview['expenses'], 'net_profit': profit, 'closing_journal_entry_id': closingEntryId}, reason: notes);
        return id;
      });

  Future<void> reopenFiscalYear({required int closureId, required int userId, required String reason}) async {
    if (reason.trim().isEmpty) throw ArgumentError('سبب إعادة فتح السنة مطلوب');
    await database.transaction((tx) async {
      final user = await tx.query('app_users', columns: ['role', 'active'], where: 'id=?', whereArgs: [userId], limit: 1);
      if (user.isEmpty || user.first['active'] != 1 || user.first['role'] != 'manager') {
        throw StateError('إعادة فتح السنة المالية متاحة للمدير النشط فقط');
      }
      final rows = await tx.query('period_closures', where: 'id=?', whereArgs: [closureId], limit: 1);
      if (rows.isEmpty || rows.first['status'] != 'closed') throw StateError('الإقفال غير موجود أو سبق إعادة فتحه');
      final closure = rows.first;
      final stationId = (closure['station_id'] as num).toInt();
      final endExclusive = DateTime.parse('${closure['period_end_exclusive']}');
      final later = await tx.rawQuery(
        "SELECT id FROM period_closures WHERE station_id=? AND status='closed' AND period_start>=? LIMIT 1",
        [stationId, endExclusive.toIso8601String()],
      );
      if (later.isNotEmpty) throw StateError('لا يمكن إعادة فتح سنة تسبق سنة مالية مقفلة؛ أعد فتح الإقفالات الأحدث أولًا');

      int? reversalId;
      final closingEntryId = (closure['close_journal_entry_id'] as num?)?.toInt();
      if (closingEntryId != null) {
        final entry = await tx.query('journal_entries', where: 'id=?', whereArgs: [closingEntryId], limit: 1);
        if (entry.isEmpty || entry.first['status'] != 'posted') throw StateError('قيد الإقفال غير موجود أو غير مرحّل');
        final lines = await tx.query('journal_lines', where: 'journal_entry_id=?', whereArgs: [closingEntryId]);
        if (lines.isEmpty) throw StateError('قيد الإقفال لا يحتوي على أسطر قابلة للعكس');
        reversalId = await _entry(
          tx,
          description: 'عكس إقفال السنة ${DateTime.parse('${closure['period_start']}').year}: ${reason.trim()}',
          referenceType: 'year_close_reversal',
          referenceId: closureId,
          lines: [
            for (final line in lines)
              {
                'account_id': line['account_id'],
                'beneficiary_id': line['beneficiary_id'],
                'worker_id': line['worker_id'],
                'partner_id': line['partner_id'],
                'debit': line['credit'],
                'credit': line['debit'],
                'memo': 'عكس إقفال: ${line['memo'] ?? ''}',
              },
          ],
          userId: userId,
          date: DateTime.parse('${closure['period_end']}'),
          stationId: stationId,
        );
      }
      final now = AppClock.now().toIso8601String();
      await tx.update('period_closures', {
        'status': 'reopened',
        'reopened_at': now,
        'reopened_by': userId,
        'reopen_reason': reason.trim(),
        'reopen_journal_entry_id': reversalId,
      }, where: 'id=?', whereArgs: [closureId]);
      await database.auditTx(
        tx,
        userId: userId,
        operation: 'reopen_fiscal_year',
        table: 'period_closures',
        recordId: closureId,
        oldValues: {'status': 'closed', 'close_journal_entry_id': closingEntryId},
        newValues: {'status': 'reopened', 'reopen_journal_entry_id': reversalId},
        reason: reason.trim(),
      );
    });
  }

  /// قيد الرصيد الافتتاحي لعامل/شريك (الموجب = له على المحطة، السالب = عليه).
  /// له: مدين الأرصدة الافتتاحية 3000 / دائن حساب الطرف. عليه: العكس.
  Future<void> postPartyOpeningTx(
    Transaction tx, {
    required String kind,
    required int id,
    required String name,
    required int amount,
    int? userId,
  }) async {
    if (amount == 0) return;
    await _assertPeriodOpen(tx, AppClock.now());
    final isWorker = kind == 'worker';
    final liability = isWorker
        ? await _workerAccountIdTx(tx, id)
        : await _partnerAccountIdTx(tx, id);
    final equity = await _accountIdTx(tx, '3000');
    final owed = amount > 0;
    final abs = amount.abs();
    await _entry(
      tx,
      description:
          '${isWorker ? 'رصيد افتتاحي للعامل' : 'رصيد افتتاحي للشريك'} $name',
      referenceType: isWorker ? 'worker_opening' : 'partner_opening',
      referenceId: id,
      lines: [
        {
          'account_id': liability,
          if (isWorker) 'worker_id': id else 'partner_id': id,
          'debit': owed ? 0 : abs,
          'credit': owed ? abs : 0,
        },
        {
          'account_id': equity,
          'debit': owed ? abs : 0,
          'credit': owed ? 0 : abs,
        },
      ],
      userId: userId,
    );
  }

  Future<int> recordIrrigation({
    required int stationId,
    required int pumpId,
    int? beneficiaryId,
    int? workerId,
    int? operatorWorkerId,
    int? partnerId,
    String partyType = 'beneficiary',
    required DateTime start,
    required DateTime end,
    int? actualRuntimeMinutes,
    int minuteDiscount = 0,
    required String systemType,
    required int waterRate,
    required double litersPerHour,
    required int dieselPrice,
    required int solarRate,
    required int thirdRate,
    String? hybridSource,
    required int cloudMinutes,
    bool isQuick = false,
    int? agreedHourlyRate,
    List<Map<String, String>> cloudPeriods = const [],
    required int paidAmount,
    int? beneficiaryAmountOverride,
    int? partnerCalculationAmount,
    int? paymentMethodId,
    int? cashboxId,
    int? bookingId,
    int? queueId,
    int? sessionId,
    int? userId,
    bool overrideWaitingPeriod = false,
    String? overrideReason,
    String? notes,
  }) async {
    if ((partyType == 'beneficiary' && beneficiaryId == null) ||
        (partyType == 'worker' && workerId == null) ||
        (partyType == 'partner' && partnerId == null)) {
      throw ArgumentError('يجب تحديد صاحب حساب السقاية');
    }
    if (paidAmount < 0) throw ArgumentError('المبلغ المدفوع لا يمكن أن يكون سالبًا');
    if (beneficiaryAmountOverride != null && (partyType != 'beneficiary' || beneficiaryAmountOverride < 0)) throw ArgumentError('مبلغ الرعوي المخصص غير صالح');
    // الدفعة المرافقة للسقاية تخص المستفيد فقط؛ العامل/الشريك يُسدَّد حسابهما من شاشة الدفع.
    if (paidAmount > 0 && partyType != 'beneficiary') {
      throw ArgumentError('الدفعة المرافقة للسقاية متاحة للمستفيد فقط');
    }
    // الدور والحجز والجلسة تخص المستفيد فقط؛ سقاية عامل/شريك لا يجوز أن تُغلق دور مستفيد.
    if (partyType != 'beneficiary' &&
        (queueId != null || bookingId != null || sessionId != null)) {
      throw ArgumentError('الربط بالدور أو الحجز أو الجلسة متاح لسقاية المستفيد فقط');
    }
    final set = await settings();
    final configuredPumpId = int.tryParse(set['selected_pump_id'] ?? '');
    if (configuredPumpId == null) throw StateError('لا توجد مضخة محددة في الإعدادات');
    final pumpRows = await database.query(
      'SELECT id,station_id,active FROM pumps WHERE id=? LIMIT 1',
      args: [configuredPumpId],
    );
    if (pumpRows.isEmpty || pumpRows.first['active'] != 1) {
      throw StateError('المضخة المحددة في الإعدادات غير موجودة أو غير فعالة');
    }
    if (pumpRows.first['station_id'] != stationId) {
      throw StateError('المضخة المحددة لا تتبع المحطة الحالية');
    }
    if (pumpId != configuredPumpId) {
      throw StateError('يجب استخدام المضخة المحددة في الإعدادات فقط');
    }

    // نوع المنظومة مركزي: لا نثق بقيمة الشاشة أو المضخة القادمة من الواجهة.
    final effectiveType = set['system_type'] ?? 'diesel';
    const allowedTypes = {'diesel', 'solar', 'equivalent_hybrid'};
    if (!allowedTypes.contains(effectiveType)) {
      throw StateError('نوع المنظومة في الإعدادات غير صالح');
    }

    // الأسعار أيضًا تؤخذ من الإعدادات لحظة التسجيل حتى يكون السعر Snapshot موحدًا.
    final effectiveWaterRate = int.tryParse(set['diesel_hourly_water_rate'] ?? '0') ?? 0;
    final partyTable = const {'beneficiary':'beneficiaries', 'worker':'workers', 'partner':'partners'}[partyType]!;
    final ownerId = partyType == 'beneficiary' ? beneficiaryId : partyType == 'worker' ? workerId : partnerId;
    final ownerColumns = partyType == 'beneficiary'
        ? 'diesel_liters_per_hour,custom_hourly_rate,custom_solar_hourly_rate,custom_diesel_hourly_rate,partner_hourly_rate'
        : 'diesel_liters_per_hour,partner_hourly_rate';
    final owner = await database.query('SELECT $ownerColumns FROM $partyTable WHERE id=? AND station_id=?', args: [ownerId, stationId]);
    if (owner.isEmpty) {
      throw StateError('صاحب السقاية لا يتبع المحطة');
    }
    final dieselSourceSelected = effectiveType == 'diesel' ||
        (effectiveType == 'equivalent_hybrid' && hybridSource == 'diesel');
    final effectiveLiters = dieselSourceSelected
        ? PartyDieselRate.resolve(owner.first['diesel_liters_per_hour'], double.tryParse(set['diesel_liters_per_hour'] ?? '0') ?? 0)
        : 0.0;
    // Irrigation diesel is an in-kind quantity, not a billed fuel product.
    const effectiveDieselPrice = 0;
    final effectiveSolarRate = int.tryParse(set['solar_hourly_rate'] ?? '0') ?? 0;
    final effectiveHybridDieselRate = int.tryParse(set['hybrid_diesel_hourly_rate'] ?? '0') ?? 0;
    // Legacy rate remains read only for old records and legacy session paths.
    final effectiveThirdRate = int.tryParse(set['third_type_hourly_rate'] ?? '0') ?? 0;
    if (effectiveType == 'equivalent_hybrid' && !const {'diesel', 'solar'}.contains(hybridSource)) {
      throw StateError('حدد مصدر تشغيل السقاية: ديزل أو طاقة شمسية');
    }
    final allowMidnight = set['allow_midnight_crossing'] == 'true';
    // عبور منتصف الليل: تُنقل النهاية لليوم التالي قبل أي فحص أو حفظ، حتى لا يُحفظ
    // end_datetime أصغر من البداية فيفسد فحص التعارض والتقارير.
    final endDt = (allowMidnight && !end.isAfter(start))
        ? end.add(const Duration(days: 1))
        : end;
    if (SolarOperatingHours.shouldEnforce(
      systemType: effectiveType,
      hybridSource: hybridSource,
    )) {
      final solarError = SolarOperatingHours.validateIrrigation(
        start: start,
        end: endDt.add(Duration(minutes: minuteDiscount)),
        sunrise: set[SolarOperatingHours.sunriseKey] ??
            SolarOperatingHours.defaultSunrise,
        sunset: set[SolarOperatingHours.sunsetKey] ??
            SolarOperatingHours.defaultSunset,
      );
      if (solarError != null) throw ArgumentError(solarError);
    }
    if (minuteDiscount < 0) throw ArgumentError('خصم الدقائق لا يمكن أن يكون سالبًا');
    final runtimeEndDt = endDt.add(Duration(minutes: minuteDiscount));
    final solarOperation = effectiveType == 'solar' ||
        (effectiveType == 'equivalent_hybrid' && hybridSource == 'solar');
    if (solarOperation) {
      final solarError = SolarOperatingHours.validateIrrigation(
        start: start,
        end: endDt,
        sunrise: set[SolarOperatingHours.sunriseKey] ?? SolarOperatingHours.defaultSunrise,
        sunset: set[SolarOperatingHours.sunsetKey] ?? SolarOperatingHours.defaultSunset,
      );
      if (solarError != null) throw ArgumentError(solarError);
    }
    final runtimeMinutes = actualRuntimeMinutes ?? AccountingCalculations.minutesBetween(start, runtimeEndDt, allowMidnightCrossing: allowMidnight);
    if (runtimeMinutes <= 0 || minuteDiscount >= runtimeMinutes) throw ArgumentError('مدة السقاية بعد الخصم يجب أن تبقى أكبر من صفر');
    final normalizedCloudPeriods = <Map<String, Object?>>[];
    if ((effectiveType == 'solar' || (effectiveType == 'equivalent_hybrid' && hybridSource == 'solar')) && cloudPeriods.isNotEmpty) {
      final parsed = <Map<String, Object?>>[];
      for (final period in cloudPeriods) {
        final ps = DateTime.tryParse(period['start'] ?? '');
        final pe = DateTime.tryParse(period['end'] ?? '');
        if (ps == null || pe == null || !pe.isAfter(ps)) {
          throw ArgumentError('فترة الغيم يجب أن تحتوي وقت بداية ونهاية صحيحين');
        }
        if (ps.isBefore(start) || pe.isAfter(endDt)) {
          throw ArgumentError('فترة الغيم يجب أن تقع داخل وقت السقاية');
        }
        parsed.add({'start': ps, 'end': pe, 'minutes': pe.difference(ps).inMinutes});
      }
      parsed.sort((a,b) => (a['start'] as DateTime).compareTo(b['start'] as DateTime));
      for (var i=1; i<parsed.length; i++) {
        if ((parsed[i]['start'] as DateTime).isBefore(parsed[i-1]['end'] as DateTime)) {
          throw ArgumentError('فترات الغيم لا يجوز أن تتداخل');
        }
      }
      final totalCloud = parsed.fold<int>(0, (sum, x) => sum + (x['minutes'] as int));
      if (totalCloud > runtimeMinutes) {
        throw ArgumentError('إجمالي خصم الغيم لا يمكن أن يتجاوز مدة السقاية');
      }
      for (final x in parsed) {
        normalizedCloudPeriods.add({
          'start': (x['start'] as DateTime).toIso8601String(),
          'end': (x['end'] as DateTime).toIso8601String(),
          'minutes': x['minutes'],
        });
      }
    }
    // Cloud minutes are persisted for both non-diesel types, but only solar
    // discounts chargeable minutes. The third type retains its existing pricing.
    final cloudApplies = effectiveType == 'solar' ||
        (effectiveType == 'equivalent_hybrid' && hybridSource == 'solar');
    final effectiveCloud = cloudApplies
        ? (normalizedCloudPeriods.isNotEmpty
            ? normalizedCloudPeriods.fold<int>(0, (sum, x) => sum + (x['minutes'] as int))
            : cloudMinutes.clamp(0, runtimeMinutes))
        : 0;
    final rounding = set['rounding'] ?? 'nearest';
    final partialHour = set['partial_hour'] != 'false';
    final calc = effectiveType == 'diesel'
        ? AccountingCalculations.diesel(
            start: start,
            end: endDt,
            hourlyWaterRate: effectiveWaterRate,
            litersPerHour: effectiveLiters,
            dieselPrice: effectiveDieselPrice,
            cloudMinutes: 0,
            allowMidnightCrossing: allowMidnight,
            rounding: rounding,
            partialHour: partialHour,
            dieselRuntimeMinutes: runtimeMinutes,
          )
        : effectiveType == 'solar'
        ? AccountingCalculations.solar(
            start: start,
            end: endDt,
            hourlyRate: effectiveSolarRate,
            cloudMinutes: effectiveCloud,
            allowMidnightCrossing: allowMidnight,
            rounding: rounding,
            partialHour: partialHour,
          )
        : effectiveType == 'equivalent_hybrid' && hybridSource == 'solar'
            ? AccountingCalculations.solar(
                start: start, end: endDt, hourlyRate: effectiveSolarRate,
                cloudMinutes: effectiveCloud, allowMidnightCrossing: allowMidnight,
                rounding: rounding, partialHour: partialHour,
              )
            : effectiveType == 'equivalent_hybrid' && hybridSource == 'diesel'
            ? AccountingCalculations.diesel(
                start: start, end: endDt,
                hourlyWaterRate: effectiveHybridDieselRate,
                litersPerHour: effectiveLiters, dieselPrice: 0, cloudMinutes: 0,
                allowMidnightCrossing: allowMidnight,
                rounding: rounding, partialHour: partialHour,
                dieselRuntimeMinutes: runtimeMinutes,
              )
            : AccountingCalculations.equivalent(
            start: start,
            end: endDt,
            hourlyRate: effectiveThirdRate,
            allowMidnightCrossing: allowMidnight,
            rounding: rounding,
            partialHour: partialHour,
          );

    return _withAlerts(() => database.transaction((tx) async {
      await _assertPeriodOpen(tx, start, stationId: stationId);
      if (sessionId != null) {
        final sess = await tx.query(
          'irrigation_sessions',
          columns: ['status', 'beneficiary_id'],
          where: 'id=?',
          whereArgs: [sessionId],
          limit: 1,
        );
        if (sess.isEmpty || sess.first['status'] != 'running') {
          throw StateError('الجلسة غير موجودة أو ليست قيد التشغيل');
        }
        if (sess.first['beneficiary_id'] != beneficiaryId) {
          throw StateError('الجلسة المختارة تخص مستفيدًا آخر');
        }
      }
      if (queueId != null) {
        final q = await tx.query(
          'queue_entries',
          columns: ['status', 'beneficiary_id'],
          where: 'id=?',
          whereArgs: [queueId],
          limit: 1,
        );
        if (q.isEmpty) throw StateError('إدخال الدور غير موجود');
        if (q.first['beneficiary_id'] != beneficiaryId) {
          throw StateError('الدور المختار يخص مستفيدًا آخر');
        }
        if (!['waiting', 'postponed'].contains('${q.first['status']}')) {
          throw StateError('الدور المختار لم يعد قائمًا (تمت خدمته أو إلغاؤه)');
        }
      }
      if (bookingId != null) {
        final bk = await tx.query(
          'booking_requests',
          columns: ['status', 'beneficiary_id'],
          where: 'id=?',
          whereArgs: [bookingId],
          limit: 1,
        );
        if (bk.isEmpty) throw StateError('الحجز غير موجود');
        if (bk.first['beneficiary_id'] != beneficiaryId) {
          throw StateError('الحجز المختار يخص مستفيدًا آخر');
        }
        if (!['new', 'under_review', 'scheduled', 'accepted', 'notified']
            .contains('${bk.first['status']}')) {
          throw StateError('الحجز المختار لم يعد قائمًا (مكتمل أو ملغى)');
        }
      }
      final crossSourceOverlapEnabled = effectiveType == 'equivalent_hybrid' &&
          set['third_type_cross_source_overlap_enabled'] == 'true';
      final overlap = crossSourceOverlapEnabled
          ? await tx.rawQuery(
              "SELECT i.id,COALESCE(b.name,w.name,p.name,'غير محدد') party_name "
              "FROM irrigations i "
              "LEFT JOIN beneficiaries b ON b.id=i.beneficiary_id "
              "LEFT JOIN workers w ON w.id=i.worker_id "
              "LEFT JOIN partners p ON p.id=i.partner_id "
              "WHERE i.pump_id=? AND i.status!='cancelled' AND i.system_type='equivalent_hybrid' "
              "AND (i.hybrid_source=? OR i.hybrid_source IS NULL) "
              "AND i.start_datetime<? AND i.end_datetime>? LIMIT 1",
              [pumpId, hybridSource, endDt.toIso8601String(), start.toIso8601String()],
            )
          : await tx.rawQuery(
              "SELECT i.id,COALESCE(b.name,w.name,p.name,'غير محدد') party_name "
              "FROM irrigations i "
              "LEFT JOIN beneficiaries b ON b.id=i.beneficiary_id "
              "LEFT JOIN workers w ON w.id=i.worker_id "
              "LEFT JOIN partners p ON p.id=i.partner_id "
              "WHERE i.pump_id=? AND i.status!='cancelled' "
              "AND i.start_datetime<? AND i.end_datetime>? LIMIT 1",
              [pumpId, runtimeEndDt.toIso8601String(), start.toIso8601String()],
            );
      if (overlap.isNotEmpty) {
        final conflict = overlap.first;
        throw StateError(
          'لا يمكن تسجيل السقاية؛ يوجد تداخل مع سقاية ${conflict['party_name']} '
          '(رقم ${conflict['id']}). راجع وقت السقاية السابقة.',
        );
      }
      final minDays = int.tryParse(set['min_wait_days'] ?? '3') ?? 3;
      final override = partyType == 'beneficiary'
          ? await _checkWaiting(
              tx,
              beneficiaryId!,
              start,
              minDays: minDays,
              override: overrideWaitingPeriod,
              reason: overrideReason,
              userId: userId,
            )
          : (overrideWaitingPeriod ? 1 : 0);
      // In-kind diesel balance is measured only in liters.
      // Shortages become a quantity-only advance without financial debt.
      var shortageLiters = 0.0;
      if (partyType == 'beneficiary' &&
          dieselSourceSelected && calc.dieselLiters > 0) {
        final br = await tx.rawQuery(_beneficiaryDieselStockSql, [
          beneficiaryId, beneficiaryId, beneficiaryId,
        ]);
        final available = (br.first['stock'] as num?)?.toDouble() ?? 0;
        shortageLiters = (calc.dieselLiters - available)
            .clamp(0.0, calc.dieselLiters).toDouble();
      }
      final workPriceEnabled = partyType == 'beneficiary' &&
          set['work_price_difference_enabled'] == 'true';
      final workMinuteRate = int.tryParse(set['work_minute_rate'] ?? '0') ?? 0;
      if (workPriceEnabled && (workMinuteRate <= 0 || workMinuteRate > 1000000)) {
        throw StateError('اضبط سعر الدقيقة الخاص قبل تفعيل فارق العمل');
      }
      final legacyCustomHourly = partyType == 'beneficiary'
          ? (owner.first['custom_hourly_rate'] as num?)?.toInt()
          : null;
      final sourceCustomHourly = partyType == 'beneficiary' && effectiveType == 'equivalent_hybrid'
          ? ((hybridSource == 'diesel'
                  ? owner.first['custom_diesel_hourly_rate']
                  : owner.first['custom_solar_hourly_rate']) as num?)?.toInt() ?? legacyCustomHourly
          : legacyCustomHourly;
      final partnerCustomHourly = (owner.first['partner_hourly_rate'] as num?)?.toInt();
      final customHourly = sourceCustomHourly;
      final configuredQuickHourlyRate = effectiveType == 'diesel'
          ? effectiveWaterRate
          : effectiveType == 'solar' || hybridSource == 'solar'
              ? effectiveSolarRate
              : effectiveHybridDieselRate;
      final quickRate = agreedHourlyRate ?? configuredQuickHourlyRate;
      if (isQuick && (quickRate < 0 || quickRate > 100000000)) {
        throw ArgumentError('سعر الساعة المتفق عليه غير صالح');
      }
      if (customHourly != null && customHourly < 0) {
        throw StateError('السعر الخاص المحفوظ للمستفيد غير صالح');
      }
      final customPriceMode = customHourly == null ? 'station' : effectiveType == 'equivalent_hybrid' ? (hybridSource == 'diesel' ? 'diesel_hourly' : 'solar_hourly') : 'hourly';
      final customPriceValue = customHourly ?? 0;
      int amountAtHourlyRate(int rate) {
        if (rate <= 0 || calc.chargeableMinutes <= 0) return 0;
        final hours = partialHour
            ? calc.chargeableMinutes / 60.0
            : (calc.chargeableMinutes ~/ 60).toDouble();
        final raw = hours * rate;
        return switch (rounding) {
          'up' => raw.ceil(),
          'down' => raw.floor(),
          _ => raw.round(),
        };
      }
      final standardBilledWater = isQuick
          ? amountAtHourlyRate(quickRate)
          : customHourly != null
          ? amountAtHourlyRate(customHourly)
          : workPriceEnabled
              ? ReportMinutePricing.amountAtMinuteRate(
                  calc.chargeableMinutes, workMinuteRate)
              : calc.waterAmount;
      final billedWater = beneficiaryAmountOverride ?? standardBilledWater;
      final totalCharged = billedWater;
      // Partner/worker entitlements use the station tariff by default. The
      // per-party partner hourly rate overrides only this calculation basis;
      // beneficiary-specific tariffs and the amount billed remain independent.
      final partnerRateForBasis = partnerCustomHourly != null && partnerCustomHourly > 0
          ? partnerCustomHourly
          : null;
      final workBaseTotal = partnerRateForBasis == null
          ? calc.waterAmount.clamp(0, billedWater).toInt()
          : amountAtHourlyRate(partnerRateForBasis);
      final workDifference = billedWater - workBaseTotal;
      final now = AppClock.now().toIso8601String();
      final id = await tx.insert('irrigations', {
        'station_id': stationId,
        'pump_id': pumpId,
        'beneficiary_id': beneficiaryId,
        'worker_id': workerId,
        'operator_worker_id': operatorWorkerId,
        'partner_id': partnerId,
        'party_type': partyType,
        'booking_id': bookingId,
        'queue_entry_id': queueId,
        'session_id': sessionId,
        'date': start.toIso8601String().substring(0, 10),
        'start_datetime': start.toIso8601String(),
        'end_datetime': endDt.toIso8601String(),
        'minutes': calc.minutes,
        'system_type': effectiveType,
        'hybrid_source': effectiveType == 'equivalent_hybrid' ? hybridSource : null,
        'is_quick': isQuick ? 1 : 0,
        'agreed_hourly_rate_snapshot': isQuick ? quickRate : 0,
        'hybrid_diesel_hourly_rate_snapshot': effectiveType == 'equivalent_hybrid' && hybridSource == 'diesel' ? effectiveHybridDieselRate : 0,
        'water_hourly_rate_snapshot': effectiveWaterRate,
        'work_minute_rate_snapshot': partyType == 'beneficiary'
            ? workMinuteRate.clamp(0, 1000000).toInt() : 0,
        'work_price_enabled_snapshot': workPriceEnabled ? 1 : 0,
        'work_base_water_amount_snapshot': calc.waterAmount,
        'work_difference_snapshot': workDifference,
        'custom_price_profit_margin_snapshot': !isQuick && customHourly != null
            ? (billedWater - calc.waterAmount).clamp(0, 1000000000).toInt()
            : 0,
        'partner_calculation_amount_snapshot': workBaseTotal,
        'partner_hourly_rate_snapshot': partnerRateForBasis ?? 0,
        'beneficiary_amount_override_enabled_snapshot':
            beneficiaryAmountOverride == null ? 0 : 1,
        'partner_calculation_override_enabled_snapshot':
            partnerRateForBasis == null ? 0 : 1,
        'beneficiary_price_mode_snapshot': isQuick ? 'station' : customPriceMode,
        'beneficiary_price_value_snapshot': isQuick ? 0 : customPriceValue,
        'diesel_liters_per_hour_snapshot': effectiveLiters,
        'diesel_price_snapshot': effectiveDieselPrice,
        'solar_hourly_rate_snapshot': effectiveType == 'solar' || (effectiveType == 'equivalent_hybrid' && hybridSource == 'solar') ? effectiveSolarRate : 0,
        'third_type_hourly_rate_snapshot': effectiveType == 'equivalent_hybrid' && hybridSource == null ? effectiveThirdRate : effectiveType == 'equivalent_hybrid' ? 0 : effectiveThirdRate,
        'cloud_minutes': effectiveType == 'equivalent_hybrid' ? effectiveCloud : calc.cloudMinutes,
        'chargeable_minutes': calc.chargeableMinutes,
        'water_amount': billedWater,
        'diesel_amount': 0,
        'total_amount': totalCharged,
        'paid_amount': paidAmount,
        'status': 'posted',
        'override_waiting_period': override,
        'override_reason': overrideReason,
        'created_by': userId,
        'created_at': now,
        'updated_at': now,
        'notes': notes,
      });
      for (final period in normalizedCloudPeriods) {
        await tx.insert('cloud_periods', {
          'irrigation_id': id,
          'start_datetime': period['start'],
          'end_datetime': period['end'],
          'minutes': period['minutes'],
          'created_at': now,
        });
      }
      // حساب الطرف في الأستاذ يطابق كشفه الفرعي:
      // مستفيد → ذمم المستفيدين 1200، عامل → مستحقات العمال 2100، شريك → مستحقات الشركاء 2200.
      // (كان العامل/الشريك يُقيَّد على 1200 بينما كشفهما يخصم السقاية من 2100/2200).
      // A free irrigation is a valid operational event, but it has no
      // financial value to post. Do not send an all-zero journal to _entry:
      // that method correctly rejects empty/zero-value accounting entries.
      if (totalCharged > 0) {
        final receivable = partyType == 'worker'
            ? await _workerAccountIdTx(tx, workerId!)
            : partyType == 'partner'
            ? await _partnerAccountIdTx(tx, partnerId!)
            : await _accountIdTx(tx, '1200');
        final waterRevenue = await _accountIdTx(tx, '4000');
        final lines = <Map<String, Object?>>[
          {
            'account_id': receivable,
            'beneficiary_id': beneficiaryId,
            'worker_id': workerId,
            'partner_id': partnerId,
            'debit': totalCharged,
            'credit': 0,
            'memo': partyType == 'beneficiary' ? 'استحقاق سقاية' : 'خصم سقاية من مستحقات الطرف',
          },
          {
            'account_id': waterRevenue,
            'debit': 0,
            'credit': billedWater,
            'memo': 'إيراد السقي',
          },
        ];
        await _entry(
          tx,
          description: 'سقاية رقم $id',
          referenceType: 'irrigation',
          referenceId: id,
          lines: lines,
          userId: userId,
          date: start,
          stationId: stationId,
        );
      }
      // احتساب أجر كل عامل نشط أجره بالساعة أو بالنسبة تلقائيًا،
      // دون الاعتماد على اختيار عامل في شاشة السقاية أو على نوع صاحب السقاية.
      // كل استحقاق يُسجل مرة واحدة في كشف العامل والأستاذ.
      var totalWorkerEntitlement = 0;
      final wageWorkers = await tx.query(
        'workers',
        columns: ['id'],
        where: "station_id=? AND active=1 AND pay_type IN ('hourly', 'percentage')",
        whereArgs: [stationId],
        orderBy: 'id',
      );
      for (final wageWorker in wageWorkers) {
        final wageWorkerId = (wageWorker['id'] as num).toInt();
        totalWorkerEntitlement += await _accrueWorkerIrrigationTx(
          tx,
          workerId: wageWorkerId,
          irrigationId: id,
          amount: workBaseTotal,
          hours: calc.chargeableMinutes / 60.0,
          date: start,
          userId: userId,
        );
      }

      // الاستحقاقات المباشرة عند السقاية تكون بعد أجور العمال دائمًا،
      // بما فيها سقاية الشريك؛ ولا يجوز توزيع الإيراد الإجمالي قبل الأجور.
      final partnerPool =
          (workBaseTotal - totalWorkerEntitlement).clamp(0, workBaseTotal).toInt();
      if (partnerPool > 0) {
        await _accruePartnersFromIrrigationTx(
          tx,
          irrigationId: id,
          stationId: stationId,
          amount: partnerPool,
          date: start,
          userId: userId,
        );
      }
      if (partyType == 'worker') {
        await tx.insert('worker_transactions', {
          'worker_id': workerId,
          'date': start.toIso8601String(),
          'type': 'irrigation',
          'amount': totalCharged,
          'reference_type': 'irrigation',
          'reference_id': id,
          'notes': 'خصم قيمة سقاية من حساب العامل',
          'created_by': userId,
        });
      } else if (partyType == 'partner') {
        await tx.insert('partner_transactions', {
          'partner_id': partnerId,
          'date': start.toIso8601String(),
          'type': 'irrigation',
          'amount': totalCharged,
          'ownership_snapshot': null,
          'reference_type': 'irrigation',
          'reference_id': id,
          'notes': 'خصم قيمة سقاية من حساب الشريك',
          'created_by': userId,
        });
      }
      if (dieselSourceSelected && calc.dieselLiters > 0) {
        if (partyType == 'beneficiary' && shortageLiters > 0) {
          await tx.insert('diesel_movements', {
            'station_id': stationId,
            'beneficiary_id': beneficiaryId, 'irrigation_id': id,
            'kind': 'advance', 'liters': shortageLiters,
            'unit_price': 0, 'amount': 0,
            'date': start.toIso8601String(), 'created_by': userId,
            'notes': 'سلفة ديزل عينية تلقائية للسقاية (لترات فقط)',
          });
        }
        await tx.insert('diesel_movements', {
          'station_id': stationId,
          'beneficiary_id': beneficiaryId, 'irrigation_id': id,
          'kind': 'consumption', 'liters': calc.dieselLiters,
          'unit_price': 0, 'amount': 0,
          'date': start.toIso8601String(), 'created_by': userId,
          'notes': 'استهلاك ديزل عيني بالسقاية (لترات فقط)',
        });
        // No fuel income, expense or receivable entry for irrigation diesel.
      }
      if (paidAmount > 0) {
        final src = await resolvePaymentSource(
          tx,
          paymentMethodId: paymentMethodId,
          cashboxId: cashboxId,
        );
        await _paymentInTx(
          tx,
          beneficiaryId: beneficiaryId,
          amount: paidAmount,
          paymentMethodId: src['method']!,
          cashboxId: src['cashbox']!,
          userId: userId,
          referenceNumber: 'IRR-$id',
          irrigationId: id,
        );
      }
      if (sessionId != null) {
        // إنهاء الجلسة داخل نفس المعاملة: إن فشل أي جزء تبقى الجلسة «تعمل» ويمكن إعادة المحاولة.
        final st = await tx.rawQuery(_stationDieselStockSql, [stationId]);
        await tx.update(
          'irrigation_sessions',
          {
            'actual_end': endDt.toIso8601String(),
            'timer_stopped_at': endDt.toIso8601String(),
            'status': 'completed',
            'diesel_after': (st.first['stock'] as num?)?.toDouble() ?? 0,
          },
          where: 'id=?',
          whereArgs: [sessionId],
        );
      }
      if (queueId != null) {
        final qt = await tx.rawQuery(
          "SELECT value FROM settings WHERE key='queue_type' LIMIT 1",
        );
        final circular =
            (qt.isEmpty ? 'circular' : '${qt.first['value']}') == 'circular';
        await completeQueueEntryTx(tx, queueId, now, circular: circular);
        // A smart-queue dispatch is completed by the actual irrigation
        // transaction (not by the manual "served without irrigation" action).
        final dispatches = await tx.query(
          'smart_queue_dispatches',
          where: 'queue_entry_id=?',
          whereArgs: [queueId],
          limit: 1,
        );
        if (dispatches.isNotEmpty) {
          final dispatch = dispatches.single;
          // recordIrrigation receives the authoritative beneficiary ID.
          // Do not recover it through smart_queue_entries: the dispatch mapping
          // may outlive or point at a locally changed queue entry.
          final party = await tx.query(
            'beneficiaries',
            columns: ['name'],
            where: 'id=? AND station_id=?',
            whereArgs: [beneficiaryId, dispatch['station_id']],
            limit: 1,
          );
          if (party.isNotEmpty) {
            await tx.insert('smart_queue_dispatch_history', {
              'station_id': dispatch['station_id'],
              'event_key': const Uuid().v4(),
              'dispatch_key': dispatch['dispatch_key'] ?? const Uuid().v4(),
              'party_type': 'beneficiary',
              'party_id': beneficiaryId,
              'party_name_snapshot': party.first['name'],
              'dispatch_mode': 'queue',
              'action': 'served',
              'status': 'served',
              'original_position': dispatch['original_position'],
              'queue_entry_id': queueId,
              'occurred_at': now,
              'details': 'تم تسجيل السقاية الفعلية',
            });
          }
          final nextSmartPosition = await tx.rawQuery(
            'SELECT COALESCE(MAX(position),0)+1 next_position FROM smart_queue_entries WHERE station_id=?',
            [dispatch['station_id']],
          );
          await tx.update(
            'smart_queue_entries',
            {
              'enabled': 1,
              'position': (nextSmartPosition.first['next_position'] as num).toInt(),
              'manual_order': 0,
              'last_served_at': now,
              'updated_at': now,
            },
            where: 'id=? AND station_id=?',
            whereArgs: [dispatch['smart_queue_entry_id'], dispatch['station_id']],
          );
          await tx.delete(
            'smart_queue_dispatches',
            where: 'id=?',
            whereArgs: [dispatch['id']],
          );
        }
      }
      // بعض السقايات تُسجّل من شاشة الإدارة دون queueId أو bookingId.
      // في هذه الحالة نعتمد ربط النقل المحفوظ في جداول dispatch، وننهيه
      // بعد السقاية الفعلية حتى يعود الاسم إلى آخر الدور بدل بقائه مخفياً.
      if (queueId == null && bookingId == null && partyType == 'beneficiary' && beneficiaryId != null) {
        final pendingQueueDispatches = await tx.rawQuery(
          'SELECT d.* FROM smart_queue_dispatches d '
          'JOIN smart_queue_entries q ON q.id=d.smart_queue_entry_id '
          'WHERE d.station_id=? AND q.party_type=? AND q.party_id=?',
          [stationId, partyType, beneficiaryId],
        );
        final pendingBookingDispatches = await tx.rawQuery(
          'SELECT d.* FROM smart_queue_booking_dispatches d '
          'JOIN smart_queue_entries q ON q.id=d.smart_queue_entry_id '
          'WHERE d.station_id=? AND q.party_type=? AND q.party_id=?',
          [stationId, partyType, beneficiaryId],
        );
        for (final dispatch in [...pendingQueueDispatches, ...pendingBookingDispatches]) {
          final nameRows = await tx.query(
            'beneficiaries', columns: ['name'],
            where: 'id=? AND station_id=?',
            whereArgs: [beneficiaryId, stationId], limit: 1,
          );
          if (nameRows.isNotEmpty) {
            await tx.insert('smart_queue_dispatch_history', {
              'station_id': stationId,
              'event_key': const Uuid().v4(),
              'dispatch_key': dispatch['dispatch_key'] ?? const Uuid().v4(),
              'party_type': partyType,
              'party_id': beneficiaryId,
              'party_name_snapshot': nameRows.first['name'],
              'dispatch_mode': pendingQueueDispatches.contains(dispatch) ? 'queue' : 'booking',
              'action': 'served',
              'status': 'served',
              'original_position': dispatch['original_position'],
              'queue_entry_id': dispatch['queue_entry_id'],
              'booking_id': dispatch['booking_id'],
              'occurred_at': now,
              'details': 'تم تسجيل السقاية الفعلية من شاشة الإدارة',
            });
          }
          final nextPosition = await tx.rawQuery(
            'SELECT COALESCE(MAX(position),0)+1 n FROM smart_queue_entries WHERE station_id=? AND enabled=1',
            [stationId],
          );
          await tx.update(
            'smart_queue_entries',
            {
              'enabled': 1,
              'position': (nextPosition.first['n'] as num).toInt(),
              'manual_order': 0,
              'last_served_at': now,
              'updated_at': now,
            },
            where: 'id=? AND station_id=?',
            whereArgs: [dispatch['smart_queue_entry_id'], stationId],
          );
        }
        if (pendingQueueDispatches.isNotEmpty) {
          await tx.delete('smart_queue_dispatches', where: 'station_id=? AND id IN (${List.filled(pendingQueueDispatches.length, '?').join(',')})', whereArgs: [stationId, ...pendingQueueDispatches.map((x) => x['id'])]);
        }
        if (pendingBookingDispatches.isNotEmpty) {
          await tx.delete('smart_queue_booking_dispatches', where: 'station_id=? AND id IN (${List.filled(pendingBookingDispatches.length, '?').join(',')})', whereArgs: [stationId, ...pendingBookingDispatches.map((x) => x['id'])]);
        }
      }
      // الدور الذكي مستقل عن طابور الجلسات القديم: لا يغيّر إلا صاحب
      // السقاية الموجود فعلًا في قائمته، ولا يُدخل أصحاب السقايات الخارجية.
      final smartPartyId = partyType == 'beneficiary'
          ? beneficiaryId
          : partyType == 'worker' ? workerId : partnerId;
      if (smartPartyId != null) {
        final smartRows = await tx.query(
          'smart_queue_entries',
          columns: ['id'],
          where: 'station_id=? AND party_type=? AND party_id=? AND enabled=1',
          whereArgs: [stationId, partyType, smartPartyId],
          limit: 1,
        );
        if (smartRows.isNotEmpty) {
          final nextPosition = await tx.rawQuery(
            'SELECT COALESCE(MAX(position),0)+1 next_position FROM smart_queue_entries WHERE station_id=? AND enabled=1',
            [stationId],
          );
          await tx.update(
            'smart_queue_entries',
            {
              'position': (nextPosition.first['next_position'] as num).toInt(),
              'manual_order': 0,
              'last_served_at': now,
              'updated_at': now,
            },
            where: 'id=?',
            whereArgs: [smartRows.first['id']],
          );
        }
      }
      if (bookingId != null) {
        await tx.update(
          'booking_requests',
          {'status': 'completed', 'reviewed_at': now},
          where: 'id=?',
          whereArgs: [bookingId],
        );
        final bookingDispatches = await tx.query(
          'smart_queue_booking_dispatches',
          where: 'booking_id=?',
          whereArgs: [bookingId],
          limit: 1,
        );
        if (bookingDispatches.isNotEmpty) {
          final dispatch = bookingDispatches.single;
          // recordIrrigation receives the authoritative beneficiary ID.
          // Do not recover it through smart_queue_entries: the dispatch mapping
          // may outlive or point at a locally changed queue entry.
          final party = await tx.query(
            'beneficiaries',
            columns: ['name'],
            where: 'id=? AND station_id=?',
            whereArgs: [beneficiaryId, dispatch['station_id']],
            limit: 1,
          );
          if (party.isNotEmpty) {
            await tx.insert('smart_queue_dispatch_history', {
              'station_id': dispatch['station_id'],
              'event_key': const Uuid().v4(),
              'dispatch_key': dispatch['dispatch_key'] ?? const Uuid().v4(),
              'party_type': 'beneficiary',
              'party_id': beneficiaryId,
              'party_name_snapshot': party.first['name'],
              'dispatch_mode': 'booking',
              'action': 'served',
              'status': 'served',
              'original_position': dispatch['original_position'],
              'booking_id': bookingId,
              'occurred_at': now,
              'details': 'تم تسجيل السقاية الفعلية من الحجز',
            });
          }
          final nextSmartPosition = await tx.rawQuery(
            'SELECT COALESCE(MAX(position),0)+1 next_position FROM smart_queue_entries WHERE station_id=?',
            [dispatch['station_id']],
          );
          await tx.update(
            'smart_queue_entries',
            {
              'enabled': 1,
              'position': (nextSmartPosition.first['next_position'] as num).toInt(),
              'manual_order': 0,
              'last_served_at': now,
              'updated_at': now,
            },
            where: 'id=? AND station_id=?',
            whereArgs: [dispatch['smart_queue_entry_id'], dispatch['station_id']],
          );
          await tx.delete(
            'smart_queue_booking_dispatches',
            where: 'id=?',
            whereArgs: [dispatch['id']],
          );
        }
      }
      return id;
    }, captureSyncTables: const {'irrigations', 'payments'}));
  }

  Future<int> _paymentInTx(
    Transaction tx, {
    int? beneficiaryId,
    int? partnerId,
    int? workerId,
    required int amount,
    required int paymentMethodId,
    required int cashboxId,
    int? userId,
    int? irrigationId,
    int? replacesPaymentId,
    String? referenceNumber,
    String? notes,
    bool sendNotification = true,
    DateTime? paymentDate,
  }) async {
    if (amount <= 0) throw ArgumentError('المبلغ يجب أن يكون أكبر من صفر');
    final now = AppClock.now().toIso8601String();
    final effectivePaymentDate = paymentDate ?? AppClock.now();
    await _assertPeriodOpen(tx, effectivePaymentDate);
    // الصندوق تابع للطريقة؛ أي تعارض بينهما يُرفض هنا قبل أي كتابة.
    final src = await resolvePaymentSource(
      tx,
      paymentMethodId: paymentMethodId,
      cashboxId: cashboxId,
    );
    paymentMethodId = src['method']!;
    cashboxId = src['cashbox']!;
    final station = await _selectedStationIdTx(tx);
    final partyIds = {'beneficiaries':beneficiaryId,'workers':workerId,'partners':partnerId};
    if (partyIds.values.where((v)=>v!=null).length != 1) throw ArgumentError('يجب تحديد طرف واحد للسند');
    for (final entry in {...partyIds,'cashboxes':cashboxId,'payment_methods':paymentMethodId}.entries) {
      if (entry.value != null && (await tx.rawQuery('SELECT id FROM ${entry.key} WHERE id=? AND station_id=?',[entry.value,station])).isEmpty) throw StateError('مرجع السند لا يتبع المحطة');
    }
    final currency = (await tx.query('cashboxes',columns:['currency'],where:'id=?',whereArgs:[cashboxId])).single['currency'];
    if (currency is! String || currency.trim().isEmpty) throw StateError('عملة الصندوق غير محددة');
    final isOutgoing = beneficiaryId == null;
    if (isOutgoing) {
      await _assertCashboxCanSpend(tx, cashboxId, amount);
    }
    final id = await tx.insert('payments', {
      // Always stamp the owning station. The global financial report and all
      // station-scoped payment queries rely on this value.
      'station_id': station,
      'beneficiary_id': beneficiaryId,
      'partner_id': partnerId,
      'worker_id': workerId,
      'amount': amount,
      'date': effectivePaymentDate.toIso8601String(),
      'payment_method_id': paymentMethodId,
      'cashbox_id': cashboxId,
      'reference_number': referenceNumber,
      'irrigation_id': irrigationId,
      'replaces_payment_id': replacesPaymentId,
      'currency': currency,
      'notes': notes,
      'status': 'posted',
      'created_by': userId,
    });
    // قبض من مستفيد = دخول نقد (+). دفع لعامل/شريك = خروج نقد (−).
    await tx.rawUpdate(
      'UPDATE cashboxes SET current_balance=current_balance${isOutgoing ? '-' : '+'}? WHERE id=?',
      [amount, cashboxId],
    );
    // حساب الأستاذ يُشتق من الصندوق نفسه (مصدر واحد لكل العمليات).
    final cash = await _accountIdTx(tx, await _cashboxLedgerCode(tx, cashboxId));
    final partyAccount = beneficiaryId != null
        ? await _accountIdTx(tx, '1200')
        : partnerId != null
        ? await _partnerAccountIdTx(tx, partnerId)
        : await _workerAccountIdTx(tx, workerId!);
    await _entry(
      tx,
      description: isOutgoing ? 'دفع لطرف رقم $id' : 'قبض من مستفيد رقم $id',
      // كل قيد دفعة مرتبط بالدفعة نفسها ليمكن عكسه منفردًا عند إلغاء الدفعة.
      referenceType: 'payment',
      referenceId: id,
      // قبض: مدين الصندوق / دائن حساب الطرف. دفع: مدين حساب الطرف / دائن الصندوق.
      lines: [
        {
          'account_id': cash,
          'debit': isOutgoing ? 0 : amount,
          'credit': isOutgoing ? amount : 0,
        },
        {
          'account_id': partyAccount,
          'beneficiary_id': beneficiaryId,
          'partner_id': partnerId,
          'worker_id': workerId,
          'debit': isOutgoing ? amount : 0,
          'credit': isOutgoing ? 0 : amount,
        },
      ],
      userId: userId,
    );
    if (beneficiaryId != null && sendNotification) {
      final templates = await tx.query(
        'settings',
        columns: ['key', 'value'],
        where:
            "key IN ('notification_payment_title','notification_payment_body')",
      );
      final map = {
        for (final x in templates) x['key'] as String: x['value'] as String,
      };
      final title = map['notification_payment_title'] ?? 'تسجيل دفعة';
      final body =
          (map['notification_payment_body'] ??
                  'تم تسجيل دفعة بمبلغ {amount} ريال')
              .replaceAll('{amount}', '$amount');
      await tx.insert('notifications', {
        'beneficiary_id': beneficiaryId,
        'type': 'payment',
        'title': title,
        'body': body,
        'created_at': now,
      });
      _pendingAlerts.add(AppAlert(title, body));
    }
    return id;
  }

  Future<int> receivePayment({
    required int beneficiaryId,
    required int amount,
    required int paymentMethodId,
    required int cashboxId,
    int? userId,
    String? referenceNumber,
    String? notes,
  }) => _withAlerts(
    () => database.transaction(
      (tx) => _paymentInTx(
        tx,
        beneficiaryId: beneficiaryId,
        amount: amount,
        paymentMethodId: paymentMethodId,
        cashboxId: cashboxId,
        userId: userId,
        referenceNumber: referenceNumber,
        notes: notes,
      ),
      // قبض المستفيد هو أمر مالي واحد؛ الصندوق والقيود آثار مشتقة ينشئها
      // الخادم عند تطبيق الأمر، فلا تُرسل كأحداث مستقلة.
      captureSyncTables: const {'payments'},
    ),
  );
  Future<int> payWorker({
    required int workerId,
    required int amount,
    required int paymentMethodId,
    required int cashboxId,
    int? userId,
    String? referenceNumber,
    String? notes,
  }) => database.transaction((tx) async {
    final id = await _paymentInTx(
      tx,
      workerId: workerId,
      amount: amount,
      paymentMethodId: paymentMethodId,
      cashboxId: cashboxId,
      userId: userId,
      referenceNumber: referenceNumber,
      notes: notes,
    );
    await tx.insert('worker_transactions', {
      'worker_id': workerId,
      'date': AppClock.now().toIso8601String(),
      'type': 'payment',
      'amount': amount,
      'cashbox_id': cashboxId,
      'reference_type': 'payment',
      'reference_id': id,
      'notes': notes,
      'created_by': userId,
    });
    return id;
  }, captureSyncTables: const {'payments'});
  Future<int> payPartner({
    required int partnerId,
    required int amount,
    required int paymentMethodId,
    required int cashboxId,
    int? userId,
    String? referenceNumber,
    String? notes,
  }) => database.transaction((tx) async {
    final id = await _paymentInTx(
      tx,
      partnerId: partnerId,
      amount: amount,
      paymentMethodId: paymentMethodId,
      cashboxId: cashboxId,
      userId: userId,
      referenceNumber: referenceNumber,
      notes: notes,
    );
    await tx.insert('partner_transactions', {
      'partner_id': partnerId,
      'date': AppClock.now().toIso8601String(),
      'type': 'payment',
      'amount': amount,
      'reference_type': 'payment',
      'reference_id': id,
      'notes': notes,
      'created_by': userId,
    });
    return id;
  }, captureSyncTables: const {'payments'});

  /// سلفة نقدية للعامل أو الشريك: تُصرف من الصندوق عبر أمر P2 المالي
  /// المعتمد، وتُخصم من رصيد الطرف المستحق دون إنشاء قيد مكرر.
  /// المبلغ الزائد عن المستحق يظهر رصيداً مديناً للطرف (سلفة مستردة لاحقاً).
  Future<int> recordPartyCashAdvance({
    required String partyType,
    required int partyId,
    required int amount,
    required int paymentMethodId,
    required int cashboxId,
    int? userId,
    String? referenceNumber,
    String? notes,
  }) {
    if (amount <= 0) throw ArgumentError('مبلغ السلفة يجب أن يكون موجباً');
    final memo = 'سلفة نقدية | ${(notes ?? '').trim()}'.trim();
    if (partyType == 'worker') {
      return payWorker(workerId: partyId, amount: amount,
        paymentMethodId: paymentMethodId, cashboxId: cashboxId,
        userId: userId, referenceNumber: referenceNumber, notes: memo);
    }
    if (partyType == 'partner') {
      return payPartner(partnerId: partyId, amount: amount,
        paymentMethodId: paymentMethodId, cashboxId: cashboxId,
        userId: userId, referenceNumber: referenceNumber, notes: memo);
    }
    throw ArgumentError('السلفة النقدية متاحة للعامل أو الشريك فقط');
  }

  /// تسوية نقدية لمستحقات قائمة. لا تسمح بتجاوز المستحق؛ السلف
  /// التي تتجاوز المستحق تُسجّل حصراً عبر recordPartyCashAdvance.
  /// يستخدم نفس مسار سندات P2 الذري والعكس والاستبدال والمزامنة.
  Future<int> settlePartyPayable({
    required String partyType,
    required int partyId,
    required int amount,
    required int paymentMethodId,
    required int cashboxId,
    int? userId,
    String? referenceNumber,
    String? notes,
  }) async {
    if (amount <= 0) throw ArgumentError('مبلغ التسوية يجب أن يكون موجباً');
    if (partyType != 'worker' && partyType != 'partner') {
      throw ArgumentError('التسوية النقدية متاحة للعامل أو الشريك فقط');
    }
    final balance = partyType == 'worker'
        ? await workerBalance(partyId) : await partnerBalance(partyId);
    if (amount > (balance['due'] ?? 0)) {
      throw StateError('مبلغ التسوية يتجاوز المستحق؛ استخدم السلفة للمبلغ الزائد');
    }
    final memo = 'تسوية مستحقات | ${(notes ?? '').trim()}'.trim();
    return partyType == 'worker'
        ? payWorker(workerId: partyId, amount: amount,
            paymentMethodId: paymentMethodId, cashboxId: cashboxId,
            userId: userId, referenceNumber: referenceNumber, notes: memo)
        : payPartner(partnerId: partyId, amount: amount,
            paymentMethodId: paymentMethodId, cashboxId: cashboxId,
            userId: userId, referenceNumber: referenceNumber, notes: memo);
  }

  /// عكس سلفة أو تسوية نقدية دون حذف سندها أو قيدها الأصلي.
  /// ينفذ أمر الإلغاء P2 نفسه، بما فيه القيد العكسي ومزامنة خادم Shelf
  /// ومنع تطبيق الحدث مرتين بواسطة معرف العملية العالمي.
  Future<void> reversePartyCashMovement({
    required int paymentId,
    required int userId,
    required String reason,
  }) async {
    if (reason.trim().isEmpty) throw ArgumentError('سبب العكس مطلوب');
    final rows = await database.query(
      'payments', where: 'id=?', whereArgs: [paymentId], limit: 1,
    );
    if (rows.isEmpty) throw StateError('سند السلفة أو التسوية غير موجود');
    final payment = rows.single;
    if (payment['worker_id'] == null && payment['partner_id'] == null) {
      throw StateError('السند ليس سند عامل أو شريك');
    }
    final memo = '${payment['notes'] ?? ''}';
    if (!memo.startsWith('سلفة نقدية |') &&
        !memo.startsWith('تسوية مستحقات |')) {
      throw StateError('السند ليس سلفة أو تسوية مسجلة عبر P3e');
    }
    await cancelPayment(paymentId, userId, reason.trim());
  }

  /// Posts any missing daily category accruals through addExpense, so each
  /// posting creates exactly one cashbox movement and one journal entry.
  /// The category/date unique key and the expense partial unique index make
  /// retries safe after app restarts or temporary sync failures.
  static Future<int>? _dailyAccrualInFlight;

  Future<int> processDailyExpenseAccruals({DateTime? throughDate, int? userId}) {
    final running = _dailyAccrualInFlight;
    if (running != null) return running;
    final task = _processDailyExpenseAccruals(throughDate: throughDate, userId: userId);
    _dailyAccrualInFlight = task;
    return task.whenComplete(() {
      if (identical(_dailyAccrualInFlight, task)) _dailyAccrualInFlight = null;
    });
  }

  Future<int> _processDailyExpenseAccruals({DateTime? throughDate, int? userId}) async {
    final stationId = await currentStationId();
    final end = throughDate ?? AppClock.now();
    final categories = await database.query(
      'SELECT * FROM expense_categories WHERE station_id=? AND active=1 AND input_type=? ORDER BY id',
      args: [stationId, 'daily'],
    );
    var posted = 0;
    for (final category in categories) {
      final amount = (category['daily_amount'] as num?)?.toInt() ?? 0;
      final methodId = (category['payment_method_id'] as num?)?.toInt();
      final cashboxId = (category['cashbox_id'] as num?)?.toInt();
      if (amount <= 0 || methodId == null || cashboxId == null) {
        throw StateError('إعداد الاستحقاق اليومي غير مكتمل للفئة: ${category['name']}');
      }
      // The user-selected accrual start day is independent of the
      // category's record creation timestamp. Legacy rows are backfilled
      // from created_at by the local schema repair.
      final accrualStart = DateTime.tryParse(
        '${category['accrual_start_date'] ?? category['created_at'] ?? ''}',
      ) ?? end;
      var day = DateTime(accrualStart.year, accrualStart.month, accrualStart.day);
      final lastDay = DateTime(end.year, end.month, end.day);
      while (!day.isAfter(lastDay)) {
        final dayText = day.toIso8601String().substring(0, 10);
        final exists = await database.query(
          'SELECT id FROM expense_category_accruals WHERE station_id=? AND category_id=? AND accrual_date=? LIMIT 1',
          args: [stationId, category['id'], dayText],
        );
        if (exists.isEmpty) {
          int? irrigationId;
          final rule = '${category['daily_rule'] ?? 'always'}';
          if (rule == 'if_irrigation') {
            final dayStart = day.toIso8601String();
            final nextDay = DateTime(day.year, day.month, day.day + 1).toIso8601String();
            final irrigations = await database.query(
              "SELECT id FROM irrigations WHERE station_id=? AND status!='cancelled' AND start_datetime>=? AND start_datetime<? ORDER BY start_datetime DESC,id DESC LIMIT 1",
              args: [stationId, dayStart, nextDay],
            );
            if (irrigations.isNotEmpty) irrigationId = (irrigations.first['id'] as num).toInt();
          }
          if (rule == 'always' || irrigationId != null) {
            final categoryId = (category['id'] as num).toInt();
            // A category may have arrived through an inbox/restore path that
            // predates local identity backfilling. Repair its identity before
            // deriving the stable category/day expense UUID.
            await GlobalIdentity.ensureRecord(
              await database.db,
              'expense_categories',
              categoryId,
            );
            final categoryIdentity = await database.query(
              'SELECT global_id FROM sync_global_identities WHERE table_name=? AND local_id=? LIMIT 1',
              args: ['expense_categories', categoryId],
            );
            if (categoryIdentity.isEmpty ||
                (categoryIdentity.first['global_id'] as String?)?.isNotEmpty != true) {
              throw StateError('تعذر إنشاء الهوية العالمية لفئة المصروف: ${category['name']}');
            }
            // All devices use the same global expense identity for this
            // category/day pair. This lets the central server accept a
            // concurrent retry as the same posting rather than a second cost.
            final dailyExpenseGlobalId = Uuid().v5(
              Uuid.NAMESPACE_URL,
              'saqia-daily-expense:${categoryIdentity.first['global_id']}:$dayText',
            );
            await addExpense(
              category: 'other',
              title: 'استحقاق يومي - ${category['name']}',
              amount: amount,
              date: day,
              paymentMethodId: methodId,
              cashboxId: cashboxId,
              userId: userId,
              categoryId: categoryId,
              categoryNameSnapshot: '${category['name']}',
              calculationTypeSnapshot: 'daily',
              unitRateSnapshot: amount,
              accrualDate: day,
              accrualRuleSnapshot: rule,
              accrualIrrigationId: irrigationId,
              afterPosting: (tx, expenseId) async {
                await tx.insert('sync_global_identities', {
                  'table_name': 'expenses',
                  'local_id': expenseId,
                  'global_id': dailyExpenseGlobalId,
                  'created_at': AppClock.now().toUtc().toIso8601String(),
                }, conflictAlgorithm: ConflictAlgorithm.ignore);
                await tx.insert('expense_category_accruals', {
                  'station_id': stationId,
                  'category_id': categoryId,
                  'accrual_date': dayText,
                  'expense_id': expenseId,
                  'created_at': AppClock.now().toIso8601String(),
                });
              },
            );
            posted++;
          }
        }
        day = day.add(const Duration(days: 1));
      }
    }
    return posted;
  }
  /// يوزّع المصروف العام على الشركاء بحسب أوزان الملكية السارية في تاريخ المصروف.
  /// القيد المقابل على 3200 يوازن تخفيض مستحقات الشركاء دون عكس المصروف التشغيلي.
  Future<List<Map<String, Object?>>> _sharedExpenseAllocationLinesTx(
    Transaction tx, {
    required int amount,
    required DateTime expenseDate,
    required int stationId,
    required String title,
  }) async {
    final dateText = expenseDate.toIso8601String();
    final partners = await tx.rawQuery(
      """SELECT p.*,
        COALESCE(p.entitlement_start_date,(SELECT MIN(al.created_at)
          FROM audit_logs al WHERE al.table_name='partners'
            AND al.record_id=p.id AND al.operation='create'),?) eligible_from
        FROM partners p
        WHERE p.station_id=? AND p.active=1
        ORDER BY p.id""",
      [dateText, stationId],
    );
    final eligible = partners.where((partner) {
      final eligibleFrom = DateTime.tryParse('${partner['eligible_from'] ?? ''}');
      return eligibleFrom == null || !eligibleFrom.isAfter(expenseDate);
    }).toList();
    if (eligible.isEmpty) return const [];

    final allocations = AccountingCalculations.partnerDistributionAmounts(
      distributable: amount,
      partners: eligible,
    );
    final equity = await _accountIdTx(tx, '3200');
    final lines = <Map<String, Object?>>[];
    for (final entry in allocations.entries) {
      final partnerId = entry.key;
      final share = entry.value;
      if (share <= 0) continue;
      final payable = await _partnerAccountIdTx(tx, partnerId);
      final memo = 'نصيب الشريك من المصروف المشترك: $title';
      lines.add({
        'account_id': payable,
        'partner_id': partnerId,
        'debit': share,
        'credit': 0,
        'memo': memo,
      });
      lines.add({
        'account_id': equity,
        'partner_id': partnerId,
        'debit': 0,
        'credit': share,
        'memo': memo,
      });
    }
    return lines;
  }

  Future<bool> _hasPostedDistributionForExpenseTx(
    Transaction tx, {
    required int stationId,
    required DateTime expenseDate,
  }) async {
    final rows = await tx.rawQuery(
      """SELECT DISTINCT pt.notes FROM partner_transactions pt
        JOIN partners p ON p.id=pt.partner_id
        WHERE p.station_id=? AND pt.reference_type='profit_distribution'
          AND pt.type='share_accrual'""",
      [stationId],
    );
    for (final row in rows) {
      final notes = '${row['notes'] ?? ''}';
      const marker = 'P3D_RANGE:';
      final index = notes.lastIndexOf(marker);
      if (index < 0) continue;
      final bounds = notes.substring(index + marker.length).split(':');
      if (bounds.length != 2) continue;
      final start = DateTime.tryParse(bounds[0]);
      final end = DateTime.tryParse(bounds[1]);
      if (start == null || end == null) continue;
      if (!expenseDate.isBefore(start) && expenseDate.isBefore(end)) return true;
    }
    return false;
  }

  /// ترحيل آمن للمصروفات العامة القديمة التي لم تُحمّل على حسابات الشركاء.
  /// لا يعيد تحميل فترة سبق توزيع أرباحها؛ فمصروفاتها كانت داخلة في التوزيع القديم.
  /// يمكن استدعاؤه أكثر من مرة دون تكرار القيود.
  Future<int> ensureSharedExpensePartnerAllocations() async {
    final stationId = await currentStationId();
    return database.transaction((tx) async {
      // التقط المصروفات العامة القديمة، بما فيها المصروف الملغى الذي له قيد عكسي.
      // نضيف سطور التحميل المتوازنة إلى القيد الأصلي نفسه حتى تبقى هوية القيد
      // وعدد القيود ثابتين ومتوافقين مع إسقاطات المزامنة بين الأجهزة.
      final sources = await tx.rawQuery(
        """SELECT je.id,je.reference_type,je.reference_id,je.date,je.description,
            COALESCE(SUM(jl.debit-jl.credit),0) amount
          FROM journal_entries je
          JOIN journal_lines jl ON jl.journal_entry_id=je.id
          JOIN accounts a ON a.id=jl.account_id
          WHERE je.station_id=? AND je.status='posted'
            AND COALESCE(je.reference_type,'') NOT IN
              ('year_close','year_close_reversal','reversal')
            AND a.type='expense' AND a.code NOT IN ('5000','5040','5050')
            AND (je.reference_type!='expense' OR EXISTS(
              SELECT 1 FROM expenses e WHERE e.id=je.reference_id
                AND e.status IN ('posted','cancelled')
                AND COALESCE(e.partner_id,0)<=0 AND COALESCE(e.worker_id,0)<=0
                AND COALESCE(e.beneficiary_id,0)<=0))
            AND NOT EXISTS(
              SELECT 1 FROM journal_entries allocated
              JOIN journal_lines allocated_line
                ON allocated_line.journal_entry_id=allocated.id
              JOIN accounts allocated_account
                ON allocated_account.id=allocated_line.account_id
              WHERE allocated.station_id=je.station_id
                AND allocated.reference_type=je.reference_type
                AND allocated.reference_id=je.reference_id
                AND allocated.status='posted'
                AND allocated_line.partner_id IS NOT NULL
                AND allocated_account.code LIKE '2200.P%'
                AND allocated_line.debit>0)
          GROUP BY je.id
          HAVING COALESCE(SUM(jl.debit-jl.credit),0)>0
          ORDER BY je.date ASC,je.id ASC""",
        [stationId],
      );
      var updated = 0;
      for (final source in sources) {
        final sourceEntryId = (source['id'] as num).toInt();
        final referenceType = '${source['reference_type'] ?? ''}';
        final referenceId = (source['reference_id'] as num?)?.toInt();
        if (referenceType.isEmpty || referenceId == null) continue;
        final expenseDate = DateTime.parse('${source['date']}');
        if (await _hasPostedDistributionForExpenseTx(
          tx, stationId: stationId, expenseDate: expenseDate,
        )) {
          continue;
        }
        final existing = await tx.rawQuery(
          """SELECT 1 FROM journal_entries je
            JOIN journal_lines jl ON jl.journal_entry_id=je.id
            JOIN accounts a ON a.id=jl.account_id
            WHERE je.station_id=? AND je.reference_type=?
              AND je.reference_id=? AND je.status='posted'
              AND jl.partner_id IS NOT NULL AND a.code LIKE '2200.P%'
              AND jl.debit>0 LIMIT 1""",
          [stationId, referenceType, referenceId],
        );
        if (existing.isNotEmpty) continue;
        try {
          await _assertPeriodOpen(tx, expenseDate, stationId: stationId);
        } on StateError {
          // لا نغيّر قيود فترة مقفلة؛ يلزم اعتماد تسوية في فترة مفتوحة.
          continue;
        }
        final amount = (source['amount'] as num).round();
        final lines = await _sharedExpenseAllocationLinesTx(
          tx,
          amount: amount,
          expenseDate: expenseDate,
          stationId: stationId,
          title: '${source['description'] ?? 'مصروف عام'}',
        );
        if (lines.isEmpty) continue;

        for (final line in lines) {
          await tx.insert('journal_lines', {
            ...line,
            'journal_entry_id': sourceEntryId,
          });
        }
        // إذا كان المصروف ملغى مسبقًا، نضيف سطور العكس المقابلة إلى
        // قيده العكسي أيضًا حتى لا يظهر خصم صافٍ على حساب الشريك.
        final reversals = await tx.query(
          'journal_entries',
          where: "reference_type='reversal' AND reference_id=? AND status='posted'",
          whereArgs: [sourceEntryId],
        );
        for (final reversal in reversals) {
          final reversalId = (reversal['id'] as num).toInt();
          for (final line in lines) {
            final reversalMemo = 'عكس: ${line['memo'] ?? ''}';
            final alreadyReversed = await tx.rawQuery(
              """SELECT 1 FROM journal_lines
                WHERE journal_entry_id=? AND account_id=? AND partner_id=?
                  AND debit=? AND credit=? AND memo=? LIMIT 1""",
              [reversalId,line['account_id'],line['partner_id'],
                line['credit'],line['debit'],reversalMemo],
            );
            if (alreadyReversed.isNotEmpty) continue;
            await tx.insert('journal_lines', {
              'journal_entry_id': reversalId,
              'account_id': line['account_id'],
              'partner_id': line['partner_id'],
              'debit': line['credit'],
              'credit': line['debit'],
              'memo': reversalMemo,
            });
          }
        }
        updated++;
      }
      return updated;
    }, captureSync: false);
  }

  Future<int> addExpense({
    required String category,
    required String title,
    required int amount,
    required DateTime date,
    required int paymentMethodId,
    required int cashboxId,
    int? beneficiaryId,
    int? workerId,
    int? partnerId,
    int? userId,
    String? attachmentPath,
    String? notes,
    String expenseSystemType = 'shared',
    int? categoryId,
    String? categoryNameSnapshot,
    String? calculationTypeSnapshot,
    int? unitRateSnapshot,
    int? quantityHoursSnapshot,
    int? quantityMinutesSnapshot,
    DateTime? accrualDate,
    String? accrualRuleSnapshot,
    int? accrualIrrigationId,
    Future<void> Function(Transaction tx, int expenseId)? afterPosting,
  }) async => database.transaction((tx) async {
    await _assertPeriodOpen(tx, date);
    if (amount <= 0) {
      throw ArgumentError('قيمة المصروف يجب أن تكون أكبر من صفر');
    }
    if (!const ['solar','diesel','shared'].contains(expenseSystemType)) {
      throw ArgumentError('تصنيف النظام للمصروف غير صالح');
    }
    if (calculationTypeSnapshot != null &&
        !const {'hourly','manual','daily'}.contains(calculationTypeSnapshot)) {
      throw ArgumentError('طريقة احتساب الفئة غير صالحة');
    }
    if (unitRateSnapshot != null && unitRateSnapshot < 0) {
      throw ArgumentError('سعر الفئة لا يمكن أن يكون سالبًا');
    }
    if ((quantityHoursSnapshot ?? 0) < 0 ||
        (quantityMinutesSnapshot ?? 0) < 0 ||
        (quantityMinutesSnapshot ?? 0) > 59) {
      throw ArgumentError('مدة المصروف غير صالحة');
    }
    if (accrualDate != null && categoryId == null) {
      throw ArgumentError('الفئة مطلوبة لتسجيل الاستحقاق اليومي');
    }
    // رواتب وأجور العاملين تُسجل من سجل العامل كاستحقاق ثم تُسوّى بالدفع.
    // منع تسجيلها كمصروف نقدي عام يحمي من احتساب الأجر مرتين.
    if (partnerId == null && category == 'workers') {
      throw ArgumentError('أجور العاملين تُسجل من شاشة العمال كاستحقاق، ثم تُدفع من حساب العامل؛ لا تسجلها كمصروف عام مرة أخرى.');
    }
    // الصندوق تابع للطريقة المختارة (يُرفض أي تعارض).
    final src = await resolvePaymentSource(
      tx,
      paymentMethodId: paymentMethodId,
      cashboxId: cashboxId,
    );
    paymentMethodId = src['method']!;
    cashboxId = src['cashbox']!;
    await _assertCashboxCanSpend(tx, cashboxId, amount);
    final stationId = await _selectedStationIdTx(tx);
    var expenseAccountCode = _expenseAccount(category);
    if (categoryId != null) {
      final categoryRows = await tx.query('expense_categories',
        columns: ['name','input_type','expense_account_code','active'],
        where: 'id=? AND station_id=?', whereArgs: [categoryId, stationId], limit: 1);
      if (categoryRows.isEmpty || (categoryRows.first['active'] as num?)?.toInt() != 1) {
        throw StateError('فئة المصروف غير موجودة أو غير نشطة في المحطة الحالية');
      }
      final savedCategory = categoryRows.first;
      if (categoryNameSnapshot != null && categoryNameSnapshot != savedCategory['name']) {
        throw StateError('اسم الفئة تغير قبل حفظ المصروف؛ أعد المحاولة');
      }
      if (calculationTypeSnapshot != null && calculationTypeSnapshot != savedCategory['input_type']) {
        throw StateError('طريقة احتساب الفئة تغيرت قبل حفظ المصروف؛ أعد المحاولة');
      }
      expenseAccountCode = (savedCategory['expense_account_code'] ?? '5030').toString();
    }
    final id = await tx.insert('expenses', {
      'station_id': stationId,
      'category': category,
      'title': title,
      'amount': amount,
      'date': date.toIso8601String(),
      'payment_method_id': paymentMethodId,
      'cashbox_id': cashboxId,
      'beneficiary_id': beneficiaryId,
      'worker_id': workerId,
      'partner_id': partnerId,
      'attachment_path': attachmentPath,
      'notes': notes,
      'status': 'posted',
      'created_by': userId,
      'expense_system_type': expenseSystemType,
      'category_id': categoryId,
      'category_name_snapshot': categoryNameSnapshot,
      'calculation_type_snapshot': calculationTypeSnapshot,
      'unit_rate_snapshot': unitRateSnapshot,
      'quantity_hours_snapshot': quantityHoursSnapshot,
      'quantity_minutes_snapshot': quantityMinutesSnapshot,
      'accrual_date': accrualDate == null
          ? null
          : DateTime(accrualDate.year, accrualDate.month, accrualDate.day)
              .toIso8601String().substring(0, 10),
      'accrual_rule_snapshot': accrualRuleSnapshot,
      'accrual_irrigation_id': accrualIrrigationId,
    });
    await tx.rawUpdate(
      'UPDATE cashboxes SET current_balance=current_balance-? WHERE id=?',
      [amount, cashboxId],
    );
    final cash = await _accountIdTx(tx, await _cashboxLedgerCode(tx, cashboxId));
    // المصروف الشخصي المدفوع نيابة عن العامل/الشريك يُحمّل على حساب الطرف
    // (ذمة/مستحق) ولا يُحسب كمصروف تشغيل للمحطة مرة أخرى في صافي الربح.
    // المصروف العام فقط يذهب إلى حساب المصروف التشغيلي.
    final debitAccount = partnerId != null
        ? await _partnerAccountIdTx(tx, partnerId)
        : workerId != null
        ? await _workerAccountIdTx(tx, workerId)
        : beneficiaryId != null
        ? await _accountIdTx(tx, '1200')
        : await _accountIdTx(tx, expenseAccountCode);
    final entryLines = <Map<String, Object?>>[
      {
        'account_id': debitAccount,
        if (partnerId != null) 'partner_id': partnerId,
        if (beneficiaryId != null) 'beneficiary_id': beneficiaryId,
        'debit': amount,
        'credit': 0,
      },
      {'account_id': cash, 'debit': 0, 'credit': amount},
    ];
    // المصروف العام يُحمّل على الشركاء بحسب الملكية؛ المصروف الشخصي
    // يبقى محملاً على الشريك/العامل/المستفيد المحدد فقط.
    if (partnerId == null && workerId == null && beneficiaryId == null) {
      entryLines.addAll(await _sharedExpenseAllocationLinesTx(
        tx,
        amount: amount,
        expenseDate: date,
        stationId: stationId,
        title: title,
      ));
    }
    await _entry(
      tx,
      description: partnerId == null ? title : '$title (مصروف خاص بالشريك)',
      referenceType: 'expense',
      referenceId: id,
      lines: entryLines,
      userId: userId,
      date: date,
      stationId: stationId,
    );
    if (afterPosting != null) await afterPosting(tx, id);
    return id;
  }, captureSyncTables: const {'expenses'});

  String _expenseAccount(String category) => switch (category) {
    'workers' => '5000',
    // التصنيف العام «الشركاء» ليس استحقاقًا للعامل.
    'partners' => '5030',
    'fuel' || 'diesel' => '5010',
    'oil' || 'grease' => '5020',
    'maintenance' || 'parts' => '5030',
    _ => '5030',
  };

  Future<void> cancelExpense(int id, int userId, String reason, {Future<void> Function(Transaction tx)? beforeCancellation}) async {
    if (reason.trim().isEmpty) throw ArgumentError('سبب الإلغاء مطلوب');
    // حمّل المصروفات القديمة قبل عكس القيد حتى يطابق العكس إسقاط المزامنة.
    await ensureSharedExpensePartnerAllocations();
    await database.transaction((tx) async {
      if (beforeCancellation != null) await beforeCancellation(tx);
      final r = await tx.query(
        'expenses',
        where: 'id=?',
        whereArgs: [id],
        limit: 1,
      );
      if (r.isEmpty || r.first['status'] != 'posted') {
        throw StateError('المصروف غير قابل للإلغاء');
      }
      await _assertPeriodOpen(tx, DateTime.parse('${r.first['date']}'));
      await tx.update(
        'expenses',
        {
          'status': 'cancelled',
          'cancel_reason': reason.trim(),
          'cancelled_at': AppClock.now().toIso8601String(),
          'notes': '${r.first['notes'] ?? ''}\nإلغاء: $reason',
        },
        where: 'id=?',
        whereArgs: [id],
      );
      // إعادة المبلغ إلى الصندوق + قيد عكسي (بدل ترك الأستاذ والصندوق على حالهما).
      final cb = r.first['cashbox_id'] as int?;
      if (cb != null) {
        await tx.rawUpdate(
          'UPDATE cashboxes SET current_balance=current_balance+? WHERE id=?',
          [(r.first['amount'] as num).round(), cb],
        );
      }
      await _reverseEntriesTx(
        tx,
        referenceType: 'expense',
        referenceId: id,
        reason: reason,
        userId: userId,
      );
      // داخل المعاملة: يجب استعمال auditTx لا audit (الأخيرة تستعمل الاتصال الخارجي).
      await database.auditTx(
        tx,
        userId: userId,
        operation: 'cancel',
        table: 'expenses',
        recordId: id,
        oldValues: r.first,
        reason: reason,
      );
    }, captureSyncTables: const {'expenses'});
  }

  Future<void> addDieselMovement({
    int? beneficiaryId,
    int? irrigationId,
    int? replacesPaymentId,
    required String kind,
    required double liters,
    required int unitPrice,
    required DateTime date,
    int? cashboxId,
    int? userId,
    String? notes,
  }) async {
    if (!liters.isFinite || liters <= 0) {
      throw ArgumentError('كمية الديزل يجب أن تكون رقمًا موجبًا وصالحًا');
    }
    if (unitPrice < 0) {
      throw ArgumentError('سعر لتر الديزل لا يمكن أن يكون سالبًا');
    }
    if (!{'receipt', 'delivery', 'advance', 'consumption', 'correction', 'opening_balance'}.contains(kind)) {
      throw ArgumentError('نوع حركة الديزل غير صالح');
    }
    if ((kind == 'correction' || kind == 'opening_balance') && beneficiaryId != null) {
      throw ArgumentError('تصحيح ورصيد مخزون الديزل الافتتاحي يخص مخزون المحطة ولا يُسجل على مستفيد');
    }
    // قراءة الإعدادات خارج المعاملة لتفادي تعليق sqflite (استعلام على الاتصال أثناء معاملة مفتوحة).
    final financialCredit = await _settingBool(
      'diesel_delivery_financial_credit',
    );
    final stationId = await currentStationId();
    await database.transaction((tx) async {
      await _assertPeriodOpen(tx, date, stationId: stationId);
      if (beneficiaryId != null) {
        final party = await tx.query('beneficiaries',
            columns: ['id'], where: 'id=? AND station_id=?',
            whereArgs: [beneficiaryId, stationId], limit: 1);
        if (party.isEmpty) throw StateError('المستفيد لا يتبع المحطة الحالية');
      }
      if (cashboxId != null) {
        final box = await tx.query('cashboxes', columns: ['id'],
            where: 'id=? AND station_id=?',
            whereArgs: [cashboxId, stationId], limit: 1);
        if (box.isEmpty) throw StateError('الصندوق لا يتبع المحطة الحالية');
      }
      final amount = (liters * unitPrice).round();
      if ((kind == 'correction' || kind == 'opening_balance') && amount <= 0) {
        throw ArgumentError('تصحيح المخزون والرصيد الافتتاحي يتطلبان قيمة مالية موجبة');
      }
      final stock = await tx.rawQuery(_stationDieselStockSql, [stationId]);
      final current = (stock.first['stock'] as num?)?.toDouble() ?? 0;
      if ((kind == 'delivery' ||
              kind == 'consumption' ||
              (kind == 'advance' && irrigationId == null)) &&
          liters > current) {
        throw StateError('كمية الديزل المطلوبة أكبر من المخزون المتاح');
      }
      if (kind == 'receipt' && cashboxId != null) {
        if (unitPrice < 0) {
          throw ArgumentError('سعر لتر الديزل لا يمكن أن يكون سالبًا');
        }
        await _assertCashboxCanSpend(tx, cashboxId, amount);
      }
      final id = await tx.insert('diesel_movements', {
        'station_id': stationId,
        'beneficiary_id': beneficiaryId,
        'irrigation_id': irrigationId,
        'cashbox_id': cashboxId,
        'kind': kind,
        'liters': liters,
        'unit_price': unitPrice,
        'amount': amount,
        'date': date.toIso8601String(),
        'notes': notes,
        'created_by': userId,
      });
      if (kind == 'receipt' && cashboxId != null) {
        await tx.rawUpdate(
          'UPDATE cashboxes SET current_balance=current_balance-? WHERE id=?',
          [amount, cashboxId],
        );
        final inventory = await _accountIdTx(tx, '1300');
        final cash = await _accountIdTx(
          tx,
          await _cashboxLedgerCode(tx, cashboxId),
        );
        await _entry(
          tx,
          description: 'شراء/إضافة ديزل للمخزون',
          referenceType: 'diesel_receipt',
          referenceId: id,
          lines: [
            {'account_id': inventory, 'debit': amount, 'credit': 0},
            {'account_id': cash, 'debit': 0, 'credit': amount},
          ],
          userId: userId,
          date: date,
        );
      }
      if (kind == 'consumption') {
        final fuelExpense = await _accountIdTx(tx, '5010');
        final inventory = await _accountIdTx(tx, '1300');
        final lines = <Map<String, Object?>>[
          {'account_id': fuelExpense, 'debit': amount, 'credit': 0},
          {'account_id': inventory, 'debit': 0, 'credit': amount},
        ];
        if (irrigationId == null) {
          lines.addAll(await _sharedExpenseAllocationLinesTx(
            tx,
            amount: amount,
            expenseDate: date,
            stationId: stationId,
            title: 'استهلاك ديزل',
          ));
        }
        await _entry(
          tx,
          description: 'استهلاك ديزل',
          referenceType: 'diesel_consumption',
          referenceId: id,
          lines: lines,
          userId: userId,
          date: date,
        );
      }
      if (kind == 'correction') {
        final inventory = await _accountIdTx(tx, '1300');
        final fuelExpense = await _accountIdTx(tx, '5010');
        await _entry(
          tx,
          description: 'تصحيح زيادة مخزون الديزل',
          referenceType: 'diesel_correction',
          referenceId: id,
          lines: [
            {'account_id': inventory, 'debit': amount, 'credit': 0},
            {'account_id': fuelExpense, 'debit': 0, 'credit': amount},
          ],
          userId: userId,
          date: date,
        );
      }
      if (kind == 'opening_balance') {
        final inventory = await _accountIdTx(tx, '1300');
        final equity = await _accountIdTx(tx, '3000');
        await _entry(
          tx,
          description: 'رصيد افتتاحي لمخزون الديزل',
          referenceType: 'diesel_opening_balance',
          referenceId: id,
          lines: [
            {'account_id': inventory, 'debit': amount, 'credit': 0},
            {'account_id': equity, 'debit': 0, 'credit': amount},
          ],
          userId: userId,
          date: date,
        );
      }
      if (kind == 'delivery' && beneficiaryId != null && financialCredit) {
        // تسليم الديزل رصيد مالي «له»: مدين مخزون الديزل / دائن ذمة المستفيد
        // (نفس اتجاه كشف الحساب الذي يطرحه من الرصيد).
        final rec = await _accountIdTx(tx, '1200'),
            inventory = await _accountIdTx(tx, '1300');
        await _entry(
          tx,
          description: 'تسليم ديزل من المستفيد (رصيد مالي)',
          referenceType: 'diesel',
          referenceId: id,
          lines: [
            {'account_id': inventory, 'debit': amount, 'credit': 0},
            {
              'account_id': rec,
              'beneficiary_id': beneficiaryId,
              'debit': 0,
              'credit': amount,
            },
          ],
          userId: userId,
          date: date,
        );
      }
      if (kind == 'advance' && beneficiaryId != null) {
        // سلفة ديزل عينية: لا خروج نقد، بل خروج من مخزون الديزل.
        final rec = await _accountIdTx(tx, '1200'),
            inventory = await _accountIdTx(tx, '1300');
        await _entry(
          tx,
          description: 'سلفة ديزل للمستفيد',
          referenceType: 'diesel_advance',
          referenceId: id,
          lines: [
            {
              'account_id': rec,
              'beneficiary_id': beneficiaryId,
              'debit': amount,
              'credit': 0,
            },
            {'account_id': inventory, 'debit': 0, 'credit': amount},
          ],
          userId: userId,
          date: date,
        );
      }
    }, captureSyncTables: const {'diesel_movements'});
  }

  Future<double> dieselStock() async {
    final stationId = await currentStationId();
    final r = await database.query(_stationDieselStockSql, args: [stationId]);
    return (r.first['stock'] as num?)?.toDouble() ?? 0;
  }

  /// كود حساب الأستاذ الذي يمثل الصندوق. هو المصدر الوحيد لكل العمليات (دفعات، مصروفات،
  /// ديزل، تحويلات). للصناديق القديمة بلا قيمة محفوظة يُشتق من أول طريقة دفع مفعّلة مرتبطة بها.
  Future<String> _cashboxLedgerCode(DatabaseExecutor ex, int cashboxId) async {
    final c = await ex.query(
      'cashboxes',
      columns: ['ledger_account_code'],
      where: 'id=?',
      whereArgs: [cashboxId],
      limit: 1,
    );
    if (c.isEmpty) throw StateError('الصندوق غير موجود');
    final own = c.first['ledger_account_code'] as String?;
    if (own != null && own.isNotEmpty) return own;
    final m = await ex.query(
      'payment_methods',
      columns: ['ledger_account_code', 'type'],
      where: 'cashbox_id=? AND active=1',
      whereArgs: [cashboxId],
      orderBy: 'id',
      limit: 1,
    );
    if (m.isEmpty) return '1000';
    final code = m.first['ledger_account_code'] as String?;
    if (code != null && code.isNotEmpty) return code;
    return switch (m.first['type'] as String?) {
      'bank_transfer' => '1100',
      'wallet' => '1120',
      _ => '1000',
    };
  }

  static const Set<String> _cashLedgerCodes = {'1000', '1100', '1120'};

  /// إنشاء صندوق. الرصيد الافتتاحي يُقيَّد (مدين حساب الصندوق / دائن الأرصدة الافتتاحية 3000)
  /// في نفس المعاملة، فلا يبقى رصيد في الصندوق بلا أثر في الأستاذ.
  Future<int> createCashbox({
    required String name,
    int openingBalance = 0,
    String currency = 'YER',
    String ledgerAccountCode = '1000',
    int? userId,
  }) async {
    if (name.trim().isEmpty) throw ArgumentError('اسم الصندوق مطلوب');
    if (openingBalance < 0) {
      throw ArgumentError('الرصيد الافتتاحي لا يمكن أن يكون سالبًا');
    }
    if (!_cashLedgerCodes.contains(ledgerAccountCode)) {
      throw ArgumentError('حساب الصندوق غير صالح');
    }
    final stationId = await currentStationId();
    return database.transaction((tx) async {
      final now = AppClock.now();
      if (openingBalance > 0) await _assertPeriodOpen(tx, now);
      final id = await tx.insert('cashboxes', {
        'station_id': stationId,
        'name': name.trim(),
        'opening_balance': openingBalance,
        'current_balance': openingBalance,
        'currency': currency,
        'ledger_account_code': ledgerAccountCode,
        'active': 1,
      });
      if (openingBalance > 0) {
        await _entry(
          tx,
          description: 'رصيد افتتاحي للصندوق ${name.trim()}',
          referenceType: 'cashbox_opening',
          referenceId: id,
          lines: [
            {
              'account_id': await _accountIdTx(tx, ledgerAccountCode),
              'debit': openingBalance,
              'credit': 0,
            },
            {
              'account_id': await _accountIdTx(tx, '3000'),
              'debit': 0,
              'credit': openingBalance,
            },
          ],
          userId: userId,
          date: now,
        );
      }
      await database.auditTx(
        tx,
        userId: userId,
        operation: 'create',
        table: 'cashboxes',
        recordId: id,
        newValues: {
          'name': name,
          'opening_balance': openingBalance,
          'ledger_account_code': ledgerAccountCode,
        },
      );
      return id;
    });
  }

  Future<void> transferCash({
    required int from,
    required int to,
    required int amount,
    required DateTime date,
    int? userId,
    bool opening = false,
    String? reference,
  }) async => database.transaction((tx) async {
    await _assertPeriodOpen(tx, date);
    if (amount <= 0) {
      throw ArgumentError('قيمة التحويل يجب أن تكون أكبر من صفر');
    }
    if (from == to) throw ArgumentError('لا يمكن التحويل إلى نفس الصندوق');
    final target = await tx.query(
      'cashboxes',
      columns: ['id'],
      where: 'id=? AND active=1',
      whereArgs: [to],
      limit: 1,
    );
    if (target.isEmpty) throw StateError('صندوق الوجهة غير موجود أو غير مفعّل');
    if (!opening) {
      final r = await tx.query(
        'cashboxes',
        columns: ['id'],
        where: 'id=? AND active=1',
        whereArgs: [from],
        limit: 1,
      );
      if (r.isEmpty) throw StateError('صندوق المصدر غير موجود أو غير مفعّل');
    }
    final id = await tx.insert('cashbox_transfers', {
      'from_cashbox_id': opening ? null : from,
      'to_cashbox_id': to,
      'amount': amount,
      'date': date.toIso8601String(),
      'is_opening_transfer': opening ? 1 : 0,
      'reference': reference,
      'created_by': userId,
    });
    if (!opening) {
      await tx.rawUpdate(
        'UPDATE cashboxes SET current_balance=current_balance-? WHERE id=?',
        [amount, from],
      );
    }
    await tx.rawUpdate(
      'UPDATE cashboxes SET current_balance=current_balance+? WHERE id=?',
      [amount, to],
    );
    // حساب كل صندوق يُشتق من الصندوق نفسه، بنفس الدالة المستعملة في الدفعات والمصروفات.
    final toAccount = await _accountIdTx(tx, await _cashboxLedgerCode(tx, to));
    // التحويل الافتتاحي: يقابله حساب الأرصدة الافتتاحية (3000) لا صندوق آخر،
    // لأن رصيد المصدر لا ينقص فيه.
    final fromAccount = opening
        ? await _accountIdTx(tx, '3000')
        : await _accountIdTx(tx, await _cashboxLedgerCode(tx, from));
    await _entry(
      tx,
      description: opening ? 'تحويل افتتاحي' : 'تحويل بين الصناديق',
      referenceType: 'cashbox_transfer',
      referenceId: id,
      lines: [
        {'account_id': toAccount, 'debit': amount, 'credit': 0},
        {'account_id': fromAccount, 'debit': 0, 'credit': amount},
      ],
      userId: userId,
      date: date,
    );
  }, captureSyncTables: const {'cashbox_transfers'});

  /// Transfer funds between two payment methods without recording income or expense.
  /// The method-level movement is stored in cashbox_transfers so it is synced with
  /// the existing transfer stream and can be shown from both method statements.
  Future<void> transferBetweenPaymentMethods({
    required int fromPaymentMethodId,
    required int toPaymentMethodId,
    required int amount,
    required DateTime date,
    int? userId,
    String? reference,
    String? notes,
  }) async => database.transaction((tx) async {
    await _assertPeriodOpen(tx, date);
    if (amount <= 0) throw ArgumentError('قيمة التحويل يجب أن تكون أكبر من صفر');
    if (fromPaymentMethodId == toPaymentMethodId) {
      throw ArgumentError('لا يمكن التحويل إلى طريقة الدفع نفسها');
    }
    final stationId = await _selectedStationIdTx(tx);
    final methods = await tx.rawQuery(
      'SELECT id,name,cashbox_id FROM payment_methods WHERE station_id=? AND active=1 AND id IN (?,?)',
      [stationId, fromPaymentMethodId, toPaymentMethodId],
    );
    if (methods.length != 2) {
      throw StateError('طريقة الدفع المصدر أو الوجهة غير موجودة أو غير مفعّلة');
    }
    Map<String, Object?>? source;
    Map<String, Object?>? target;
    for (final method in methods) {
      if ((method['id'] as num).toInt() == fromPaymentMethodId) source = method;
      if ((method['id'] as num).toInt() == toPaymentMethodId) target = method;
    }
    if (source == null || target == null) throw StateError('تعذر تحديد طريقتي الدفع');
    final fromCashbox = (source['cashbox_id'] as num?)?.toInt();
    final toCashbox = (target['cashbox_id'] as num?)?.toInt();
    if ((fromCashbox == null) != (toCashbox == null)) {
      throw StateError('اربط طريقتي الدفع بصندوقين أو اتركهما دون ربط قبل التحويل');
    }
    if (fromCashbox != null && toCashbox != null && fromCashbox != toCashbox) {
      await _assertCashboxCanSpend(tx, fromCashbox, amount);
      final fromRows = await tx.query(
        'cashboxes', columns: ['id','currency','active'],
        where: 'id=? AND station_id=?', whereArgs: [fromCashbox, stationId], limit: 1,
      );
      final toRows = await tx.query(
        'cashboxes', columns: ['id','currency','active'],
        where: 'id=? AND station_id=?', whereArgs: [toCashbox, stationId], limit: 1,
      );
      if (fromRows.isEmpty || toRows.isEmpty ||
          (fromRows.first['active'] as num?)?.toInt() != 1 ||
          (toRows.first['active'] as num?)?.toInt() != 1) {
        throw StateError('الصندوق المرتبط بإحدى طريقتي الدفع غير متاح');
      }
      if ('${fromRows.first['currency']}' != '${toRows.first['currency']}') {
        throw StateError('لا يمكن التحويل بين صندوقين بعملتين مختلفتين');
      }
    }
    final transferId = await tx.insert('cashbox_transfers', {
      'station_id': stationId,
      'from_cashbox_id': fromCashbox,
      'to_cashbox_id': toCashbox,
      'from_payment_method_id': fromPaymentMethodId,
      'to_payment_method_id': toPaymentMethodId,
      'amount': amount,
      'date': date.toIso8601String(),
      'is_opening_transfer': 0,
      'reference': reference,
      'notes': notes,
      'created_by': userId,
    });
    if (fromCashbox != null && toCashbox != null && fromCashbox != toCashbox) {
      await tx.rawUpdate(
        'UPDATE cashboxes SET current_balance=current_balance-? WHERE id=?',
        [amount, fromCashbox],
      );
      await tx.rawUpdate(
        'UPDATE cashboxes SET current_balance=current_balance+? WHERE id=?',
        [amount, toCashbox],
      );
      final toAccount = await _accountIdTx(tx, await _cashboxLedgerCode(tx, toCashbox));
      final fromAccount = await _accountIdTx(tx, await _cashboxLedgerCode(tx, fromCashbox));
      await _entry(
        tx,
        description: 'تحويل بين طريقتي الدفع: ${source['name']} إلى ${target['name']}',
        referenceType: 'cashbox_transfer',
        referenceId: transferId,
        lines: [
          {'account_id': toAccount, 'debit': amount, 'credit': 0},
          {'account_id': fromAccount, 'debit': 0, 'credit': amount},
        ],
        userId: userId,
        date: date,
      );
    }
  }, captureSyncTables: const {'cashbox_transfers'});

  Future<String> _workerExpenseCodeTx(Transaction tx, int workerId) async {
    final settings = await tx.rawQuery("SELECT value FROM settings WHERE key='system_type' LIMIT 1");
    if (settings.isEmpty || '${settings.first['value']}' != 'equivalent_hybrid') return '5000';
    final rows = await tx.query('workers', columns: ['source_affiliation'], where: 'id=?', whereArgs: [workerId], limit: 1);
    if (rows.isEmpty) throw StateError('العامل غير موجود');
    return switch ('${rows.first['source_affiliation'] ?? 'shared'}') { 'solar' => '5040', 'diesel' => '5050', _ => '5000' };
  }

  Future<int> _accrueWorkerIrrigationTx(Transaction tx, {required int workerId, required int irrigationId,
    required int amount, required double hours, required DateTime date, int? userId}) async {
    final w = await tx.query('workers', columns: ['pay_type','hourly_rate','percentage_rate','source_affiliation','entitlement_start_date','solar_pay_type','solar_hourly_rate','solar_percentage_rate','diesel_pay_type','diesel_hourly_rate','diesel_percentage_rate'], where: 'id=?', whereArgs: [workerId], limit: 1);
    if (w.isEmpty) throw StateError('العامل المنفّذ غير موجود');
    final system = await tx.rawQuery("SELECT value FROM settings WHERE key='system_type' LIMIT 1");
    if (system.isNotEmpty && '${system.first['value']}' == 'equivalent_hybrid') {
      final irrigation = await tx.query('irrigations', columns: ['hybrid_source'], where: 'id=?', whereArgs: [irrigationId], limit: 1);
      final affiliation = '${w.first['source_affiliation'] ?? 'shared'}';
      final source = irrigation.isEmpty ? '' : '${irrigation.first['hybrid_source'] ?? ''}';
      if ((affiliation == 'solar' && source != 'solar') || (affiliation == 'diesel' && source != 'diesel')) return 0;
    }
    var payType = '${w.first['pay_type']}';
    var hourlyRate = (w.first['hourly_rate'] as num?)?.round() ?? 0;
    var percentageRate = (w.first['percentage_rate'] as num?)?.toDouble() ?? 0;
    if (system.isNotEmpty && '${system.first['value']}' == 'equivalent_hybrid') {
      final sourceRows = await tx.query('irrigations', columns: ['hybrid_source'], where: 'id=?', whereArgs: [irrigationId], limit: 1);
      final diesel = sourceRows.isNotEmpty && '${sourceRows.first['hybrid_source']}' == 'diesel';
      payType = '${w.first[diesel ? 'diesel_pay_type' : 'solar_pay_type'] ?? payType}';
      hourlyRate = (w.first[diesel ? 'diesel_hourly_rate' : 'solar_hourly_rate'] as num?)?.round() ?? hourlyRate;
      percentageRate = (w.first[diesel ? 'diesel_percentage_rate' : 'solar_percentage_rate'] as num?)?.toDouble() ?? percentageRate;
      if (payType == 'fixed') payType = 'hybrid_fixed';
    }
    final startDate = DateTime.tryParse(w.first['entitlement_start_date']?.toString() ?? '');
    if ((payType.contains('hourly') || payType.contains('percentage')) &&
        !PartyEntitlementDate.isEligible(startDate: startDate, transactionDate: date)) return 0;
    final entitlement = AccountingCalculations.workerIrrigationEntitlement(payType: payType,
      irrigationAmount: amount, hours: hours, hourlyRate: hourlyRate, percentageRate: percentageRate);
    // لا يجوز أن يتجاوز أجر العامل قيمة السقاية أو يجعل حصة الشركاء سالبة.
    final payableEntitlement = entitlement.clamp(0, amount).toInt();
    if (payableEntitlement <= 0) return 0;
    final id = await tx.insert('worker_transactions', {'worker_id': workerId, 'date': date.toIso8601String(),
      'type': 'irrigation', 'hours': hours, 'rate_snapshot': hourlyRate,
      'percentage_snapshot': percentageRate, 'amount': payableEntitlement, 'reference_type': 'irrigation',
      'reference_id': irrigationId, 'notes': payType == 'hourly' ? 'استحقاق بالساعة من السقاية' : 'استحقاق نسبة من السقاية', 'created_by': userId});
    final exp = await _accountIdTx(tx, await _workerExpenseCodeTx(tx, workerId)), payable = await _workerAccountIdTx(tx, workerId);
    await _entry(tx, description: 'أجر العامل عن السقاية $irrigationId', referenceType: 'worker', referenceId: id,
      userId: userId, date: date, lines: [{'account_id': exp, 'worker_id': workerId, 'debit': payableEntitlement, 'credit': 0},
      {'account_id': payable, 'worker_id': workerId, 'debit': 0, 'credit': payableEntitlement}]);
    return payableEntitlement;
  }

  Future<void> _accruePartnersFromIrrigationTx(Transaction tx, {required int irrigationId, required int stationId,
    required int amount, required DateTime date, int? userId}) async {
    final partners = await tx.query(
      'partners',
      where: 'station_id=? AND active=1',
      whereArgs: [stationId],
      orderBy: 'id',
    );
    if (partners.isEmpty || amount <= 0) return;
    // Use the shared allocation routine so independent percentage rounding
    // cannot allocate more than the irrigation pool (for example 3 x 33.33%
    // of a very small amount). The same rules are used by final distribution.
    final eligiblePartners = partners.where((partner) => PartyEntitlementDate.isEligible(
      startDate: DateTime.tryParse(partner['entitlement_start_date']?.toString() ?? ''),
      transactionDate: date,
    )).toList();
    if (eligiblePartners.isEmpty) return;
    final allocations = AccountingCalculations.partnerDistributionAmounts(
      distributable: amount,
      partners: eligiblePartners,
    );
    for (final p in eligiblePartners) {
      final pid = (p['id'] as num).toInt();
      final mode = '${p['ownership_mode']}';
      final value = allocations[pid] ?? 0;
      if (value <= 0) continue;
      final id = await tx.insert('partner_transactions', {
        'partner_id': pid,
        'date': date.toIso8601String(),
        'type': 'share_accrual',
        'amount': value,
        'ownership_snapshot': mode == 'percentage' ? p['ownership_percentage'] : p['shares_count'],
        'reference_type': 'irrigation_profit',
        'reference_id': irrigationId,
        'created_by': userId,
      });
      final equity = await _accountIdTx(tx, '3200');
      final payable = await _partnerAccountIdTx(tx, pid);
      await _entry(tx, description: 'نصيب الشريك من صافي السقاية $irrigationId',
        referenceType: 'partner', referenceId: id, userId: userId, date: date, lines: [
          {'account_id': equity, 'partner_id': pid, 'debit': value, 'credit': 0},
          {'account_id': payable, 'partner_id': pid, 'debit': 0, 'credit': value},
        ]);
    }
  }

  Future<int> accrueMonthlySalaries({required DateTime month, int? userId}) async {
    final start = DateTime(month.year, month.month, 1), end = DateTime(month.year, month.month + 1, 1);
    // راتب الشهر الجاري يُثبت بتاريخ الترحيل ليظهر ضمن فترة الشهر حتى لو لم
    // ينتهِ الشهر بعد؛ أما الأشهر السابقة فتُثبت في آخر يوم من الشهر.
    final now = AppClock.now();
    final accrualDate = month.year == now.year && month.month == now.month
        ? now
        : end.subtract(const Duration(seconds: 1));
    final rootIds = <String, Set<int>>{'worker_transactions': <int>{}};
    return database.transaction((tx) async {
      final stationId = await _selectedStationIdTx(tx);
      await _assertPeriodOpen(tx, accrualDate, stationId: stationId);
      var count = 0;
      final workers = await tx.query(
        'workers',
        where: "station_id=? AND active=1 AND ((pay_type='fixed' AND fixed_salary>0) OR (solar_pay_type LIKE '%fixed%' AND solar_fixed_salary>0) OR (diesel_pay_type LIKE '%fixed%' AND diesel_fixed_salary>0))",
        whereArgs: [stationId],
      );
      for (final w in workers) {
        final wid = w['id'] as int;
        final monthKey = month.year * 100 + month.month;
        // مرجع الشهر في سجل العامل هو مفتاح منع التكرار الأساسي؛ فحص الأستاذ
        // أدناه يبقى لتجاوز الرواتب القديمة التي سُجلت قبل حفظ المرجع.
        final recorded = await tx.rawQuery(
          "SELECT 1 FROM worker_transactions WHERE worker_id=? AND reference_type='monthly_salary' AND reference_id=? LIMIT 1",
          [wid, monthKey],
        );
        if (recorded.isNotEmpty) continue;
        // Fixed-salary batches and monthly payroll are two UIs for the same
        // worker entitlement; never accrue twice for overlapping periods.
        final batches = await tx.rawQuery(
          "SELECT date,notes,reference_type FROM worker_transactions WHERE worker_id=? AND (reference_type='fixed_salary_batch' OR notes LIKE '%استحقاق راتب ثابت للفترة%')",
          [wid],
        );
        var alreadyInBatch = false;
        for (final batch in batches) {
          final notes = (batch['notes'] ?? '').toString();
          const marker = ' | P3C_RANGE:';
          final mark = notes.lastIndexOf(marker);
          if (mark >= 0) {
            final bounds = notes.substring(mark + marker.length).split(':');
            if (bounds.length == 2) {
              final from = DateTime.tryParse(bounds[0]);
              final to = DateTime.tryParse(bounds[1]);
              if (from != null && to != null &&
                  from.isBefore(end) && to.isAfter(start)) {
                alreadyInBatch = true;
                break;
              }
            }
          } else {
            final posted = DateTime.tryParse((batch['date'] ?? '').toString());
            if (posted != null && !posted.isBefore(start) && posted.isBefore(end)) {
              alreadyInBatch = true;
              break;
            }
          }
        }
        if (alreadyInBatch) continue;
        final exists = await tx.rawQuery("SELECT 1 FROM journal_entries je JOIN journal_lines jl ON jl.journal_entry_id=je.id WHERE je.station_id=? AND je.reference_type='worker' AND je.description='راتب العامل الشهري' AND jl.worker_id=? AND je.date>=? AND je.date<? LIMIT 1", [stationId, wid, start.toIso8601String(), end.toIso8601String()]);
        if (exists.isNotEmpty) continue;
        // حفظ نسخة الراتب وقت الاستحقاق؛ تعديل راتب العامل لاحقًا لا يغيّر التاريخ.
        final systemRows = await tx.query('settings', columns:['value'], where:"key='system_type'", limit:1);
        final hybrid = systemRows.isNotEmpty && '${systemRows.first['value']}' == 'equivalent_hybrid';
        final amount = hybrid
          ? switch ('${w['source_affiliation'] ?? 'shared'}') {
              'solar' => '${w['solar_pay_type']}'.contains('fixed')
                  ? (w['solar_fixed_salary'] as num? ?? 0).round() : 0,
              'diesel' => '${w['diesel_pay_type']}'.contains('fixed')
                  ? (w['diesel_fixed_salary'] as num? ?? 0).round() : 0,
              _ => (('${w['solar_pay_type']}'.contains('fixed')
                      ? (w['solar_fixed_salary'] as num? ?? 0).round() : 0) +
                  ('${w['diesel_pay_type']}'.contains('fixed')
                      ? (w['diesel_fixed_salary'] as num? ?? 0).round() : 0)),
            }
          : (w['fixed_salary'] as num).round();
        if (amount <= 0) continue;
        final id = await tx.insert('worker_transactions', {
          'worker_id': wid,
          'date': accrualDate.toIso8601String(),
          'type': 'worker_entitlement',
          'amount': amount,
          'rate_snapshot': amount,
          'reference_type': 'monthly_salary',
          'reference_id': monthKey,
          'notes': 'راتب شهري مستحق لشهر ${month.year}/${month.month.toString().padLeft(2, '0')}؛ الراتب المحفوظ وقت الترحيل: $amount',
          'created_by': userId,
        });
        if (rootIds['worker_transactions']!.isEmpty) {
          rootIds['worker_transactions']!.add(id);
        }
        final exp = await _accountIdTx(tx, await _workerExpenseCodeTx(tx, wid)), payable = await _workerAccountIdTx(tx, wid);
        await _entry(tx, description: 'راتب العامل الشهري', referenceType: 'worker', referenceId: id, userId: userId, date: accrualDate, stationId: stationId, lines: [{'account_id': exp, 'worker_id': wid, 'debit': amount, 'credit': 0}, {'account_id': payable, 'worker_id': wid, 'debit': 0, 'credit': amount}]);
        count++;
      }
      return count;
    }, captureSyncTables: const {'worker_transactions'},
       captureSyncRecordIds: rootIds);
  }

  /// Preview the exact partner eligibility segments used by the posting command.
  /// This prevents the preview from allocating revenue dated before a partner's
  /// registration audit event to that partner.
  Future<Map<int, int>> previewPartnerProfitAllocations({
    required DateTime from,
    required DateTime to,
  }) async {
    final start = DateTime(from.year, from.month, from.day);
    final endExclusive = DateTime(to.year, to.month, to.day + 1);
    if (!endExclusive.isAfter(start)) {
      throw ArgumentError('نهاية فترة التوزيع يجب أن تكون بعد بدايتها');
    }
    return database.transaction((tx) async {
      final stationId = await _selectedStationIdTx(tx);
      final partners = await tx.query(
        'partners',
        where: 'station_id=? AND active=1',
        whereArgs: [stationId],
      );
      final creationRows = await tx.rawQuery(
        """SELECT p.id,
          COALESCE(p.entitlement_start_date,(SELECT MIN(al.created_at) FROM audit_logs al
            WHERE al.table_name='partners' AND al.record_id=p.id
              AND al.operation='create'),?) partner_created_at
          FROM partners p WHERE p.station_id=?""",
        [start.toIso8601String(), stationId],
      );
      final createdAt = <int, DateTime>{
        for (final row in creationRows)
          (row['id'] as num).toInt():
              (DateTime.tryParse(row['partner_created_at']?.toString() ?? '') ?? start),
      };
      final boundaries = <DateTime>{start};
      for (final date in createdAt.values) {
        if (date.isAfter(start) && date.isBefore(endExclusive)) boundaries.add(date);
      }
      final sorted = boundaries.toList()..sort();
      final result = <int, int>{};
      Future<int> sum(String sql, List<Object?> args) async {
        final rows = await tx.rawQuery(sql, args);
        return (rows.first['n'] as num?)?.round() ?? 0;
      }
      for (var index = 0; index < sorted.length; index++) {
        final segmentStart = sorted[index];
        final segmentEnd = index + 1 < sorted.length ? sorted[index + 1] : endExclusive;
        if (!segmentEnd.isAfter(segmentStart)) continue;
        final args = [stationId, segmentStart.toIso8601String(), segmentEnd.toIso8601String()];
        final revenue = await sum(
          "SELECT COALESCE(SUM(CASE WHEN a.type='revenue' THEN jl.credit-jl.debit ELSE 0 END),0) n FROM journal_lines jl JOIN journal_entries je ON je.id=jl.journal_entry_id JOIN accounts a ON a.id=jl.account_id WHERE je.station_id=? AND je.status='posted' AND COALESCE(je.reference_type,'') NOT IN ('year_close','year_close_reversal') AND je.date>=? AND je.date<?",
          args,
        );
        final wages = await sum(
          "SELECT COALESCE(SUM(CASE WHEN a.code IN ('5000','5040','5050') THEN jl.debit-jl.credit ELSE 0 END),0) n FROM journal_lines jl JOIN journal_entries je ON je.id=jl.journal_entry_id JOIN accounts a ON a.id=jl.account_id WHERE je.station_id=? AND je.status='posted' AND COALESCE(je.reference_type,'') NOT IN ('year_close','year_close_reversal') AND je.date>=? AND je.date<?",
          args,
        );
        final difference = await sum(
          "SELECT COALESCE(SUM(CASE WHEN COALESCE(partner_calculation_override_enabled_snapshot,0)=1 THEN COALESCE(water_amount,0)-COALESCE(partner_calculation_amount_snapshot,0) ELSE COALESCE(work_difference_snapshot,0) END),0) n FROM irrigations WHERE station_id=? AND status!='cancelled' AND start_datetime>=? AND start_datetime<?",
          args,
        );
        final distributable = AccountingCalculations.distributableProfit(
          totalRevenue: revenue - difference,
          // المصروفات العامة تُحمّل منفصلة على حسابات الشركاء؛ لا نخصمها
          // هنا مرة ثانية من وعاء الأرباح الذي ستُخصم منه حصصهم.
          generalExpenses: 0,
          workerEntitlements: wages,
        );
        if (distributable <= 0) continue;
        final eligible = partners.where((partner) {
          final id = (partner['id'] as num).toInt();
          return !(createdAt[id] ?? start).isAfter(segmentStart);
        }).toList();
        final amounts = AccountingCalculations.partnerDistributionAmounts(
          distributable: distributable,
          partners: eligible,
        );
        for (final entry in amounts.entries) {
          result[entry.key] = (result[entry.key] ?? 0) + entry.value;
        }
      }
      return result;
    }, captureSync: false);
  }

  Future<int> distributePartnerProfits({required DateTime from, required DateTime to, int? userId}) async {
    await ensureSharedExpensePartnerAllocations();
    final start = DateTime(from.year, from.month, from.day);
    final endExclusive = DateTime(to.year, to.month, to.day + 1);
    if (!endExclusive.isAfter(start)) throw ArgumentError('نهاية فترة التوزيع يجب أن تكون بعد بدايتها');
    final syncRootIds = <String, Set<int>>{'partner_transactions': <int>{}};
    return database.transaction((tx) async {
      final stationId = await _selectedStationIdTx(tx);
      await _assertPeriodRangeOpen(tx, start, endExclusive, stationId: stationId);
      final args = [stationId, start.toIso8601String(), endExclusive.toIso8601String()];
      // Calculate each time segment against partners registered by that
      // segment. The immutable create audit event provides the registration
      // timestamp; legacy partners without one remain eligible from period start.
      final ps = await tx.query(
        'partners', where: 'station_id=? AND active=1', whereArgs: [stationId],
      );
      final partnerCreationRows = await tx.rawQuery(
        """SELECT p.id,
          COALESCE(p.entitlement_start_date,(SELECT MIN(al.created_at) FROM audit_logs al
            WHERE al.table_name='partners' AND al.record_id=p.id
              AND al.operation='create'),?) partner_created_at
          FROM partners p WHERE p.station_id=?""",
        [start.toIso8601String(), stationId],
      );
      final createdAtByPartner = <int, DateTime>{
        for (final row in partnerCreationRows)
          (row['id'] as num).toInt():
            (DateTime.tryParse(row['partner_created_at']?.toString() ?? '') ?? start),
      };
      final boundaries = <DateTime>{start};
      for (final created in createdAtByPartner.values) {
        if (created.isAfter(start) && created.isBefore(endExclusive)) {
          boundaries.add(created);
        }
      }
      final orderedBoundaries = boundaries.toList()..sort();
      var profit = 0;
      final segmentAllocations = <int, int>{};
      Future<int> totalFor(String sql, List<Object?> args) async {
        final result = await tx.rawQuery(sql, args);
        return (result.first['n'] as num?)?.round() ?? 0;
      }
      for (var index = 0; index < orderedBoundaries.length; index++) {
        final segmentStart = orderedBoundaries[index];
        final segmentEnd = index + 1 < orderedBoundaries.length
            ? orderedBoundaries[index + 1] : endExclusive;
        if (!segmentEnd.isAfter(segmentStart)) continue;
        final segmentArgs = [
          stationId, segmentStart.toIso8601String(),
          segmentEnd.toIso8601String(),
        ];
        final revenue = await totalFor(
          "SELECT COALESCE(SUM(CASE WHEN a.type='revenue' THEN jl.credit-jl.debit ELSE 0 END),0) n FROM journal_lines jl JOIN journal_entries je ON je.id=jl.journal_entry_id JOIN accounts a ON a.id=jl.account_id WHERE je.station_id=? AND je.status='posted' AND COALESCE(je.reference_type,'') NOT IN ('year_close','year_close_reversal') AND je.date>=? AND je.date<?",
          segmentArgs,
        );
        final wages = await totalFor(
          "SELECT COALESCE(SUM(CASE WHEN a.code IN ('5000','5040','5050') THEN jl.debit-jl.credit ELSE 0 END),0) n FROM journal_lines jl JOIN journal_entries je ON je.id=jl.journal_entry_id JOIN accounts a ON a.id=jl.account_id WHERE je.station_id=? AND je.status='posted' AND COALESCE(je.reference_type,'') NOT IN ('year_close','year_close_reversal') AND je.date>=? AND je.date<?",
          segmentArgs,
        );
        final workDifference = await totalFor(
          "SELECT COALESCE(SUM(CASE WHEN COALESCE(partner_calculation_override_enabled_snapshot,0)=1 THEN COALESCE(water_amount,0)-COALESCE(partner_calculation_amount_snapshot,0) ELSE COALESCE(work_difference_snapshot,0) END),0) n FROM irrigations WHERE station_id=? AND status!='cancelled' AND start_datetime>=? AND start_datetime<?",
          segmentArgs,
        );
        final segmentProfit = AccountingCalculations.distributableProfit(
          totalRevenue: revenue - workDifference,
          generalExpenses: 0,
          workerEntitlements: wages,
        );
        profit += segmentProfit;
        if (segmentProfit <= 0) continue;
        final eligible = ps.where((partner) {
          final id = (partner['id'] as num).toInt();
          final registered = createdAtByPartner[id] ?? start;
          return !registered.isAfter(segmentStart);
        }).toList();
        final segmentShares = AccountingCalculations.partnerDistributionAmounts(
          distributable: segmentProfit,
          partners: eligible,
        );
        for (final entry in segmentShares.entries) {
          segmentAllocations[entry.key] =
              (segmentAllocations[entry.key] ?? 0) + entry.value;
        }
      }
      // Use the same whole-period profit basis as the financial summary for
      // the final cap. Segment allocations still preserve partner registration
      // dates, but they must never make the distributable total differ from
      // the authoritative period summary (notably work-price differences).
      final periodRevenue = await totalFor(
        "SELECT COALESCE(SUM(CASE WHEN a.type='revenue' THEN jl.credit-jl.debit ELSE 0 END),0) n FROM journal_lines jl JOIN journal_entries je ON je.id=jl.journal_entry_id JOIN accounts a ON a.id=jl.account_id WHERE je.station_id=? AND je.status='posted' AND COALESCE(je.reference_type,'') NOT IN ('year_close','year_close_reversal') AND je.date>=? AND je.date<?",
        args,
      );
      final periodWages = await totalFor(
        "SELECT COALESCE(SUM(CASE WHEN a.code IN ('5000','5040','5050') THEN jl.debit-jl.credit ELSE 0 END),0) n FROM journal_lines jl JOIN journal_entries je ON je.id=jl.journal_entry_id JOIN accounts a ON a.id=jl.account_id WHERE je.station_id=? AND je.status='posted' AND COALESCE(je.reference_type,'') NOT IN ('year_close','year_close_reversal') AND je.date>=? AND je.date<?",
        args,
      );
      final periodWorkDifference = await totalFor(
        "SELECT COALESCE(SUM(CASE WHEN COALESCE(partner_calculation_override_enabled_snapshot,0)=1 THEN COALESCE(water_amount,0)-COALESCE(partner_calculation_amount_snapshot,0) ELSE COALESCE(work_difference_snapshot,0) END),0) n FROM irrigations WHERE station_id=? AND status!='cancelled' AND start_datetime>=? AND start_datetime<?",
        args,
      );
      profit = AccountingCalculations.distributableProfit(
        totalRevenue: periodRevenue - periodWorkDifference,
        // المصروفات العامة تُرحّل كخصم مستقل على حساب كل شريك.
        generalExpenses: 0,
        workerEntitlements: periodWages,
      );

      final distributionRef = start.millisecondsSinceEpoch;
      final already = await tx.rawQuery(
        "SELECT pt.id FROM partner_transactions pt JOIN partners p ON p.id=pt.partner_id WHERE p.station_id=? AND pt.reference_type='profit_distribution' AND pt.reference_id=? LIMIT 1",
        [stationId, distributionRef],
      );
      if (already.isNotEmpty) throw StateError('تم ترحيل توزيع الأرباح لهذه الفترة مسبقاً');

      // تسوية الاستحقاقات المباشرة القديمة عند السقاية قبل أي توزيع جديد.
      // تُستبعد السقايات الملغاة، ويُعكس الفائض بقيد جديد لا بتعديل قيد مرحّل.
      final directRows = await tx.rawQuery(
        "SELECT pt.id,pt.partner_id,pt.amount,COALESCE((SELECT SUM(adj.amount) FROM partner_transactions adj WHERE adj.reference_type='partner_profit_adjustment' AND adj.reference_id=pt.id AND adj.type='share_adjustment'),0) adjusted FROM partner_transactions pt JOIN partners p ON p.id=pt.partner_id JOIN irrigations i ON i.id=pt.reference_id WHERE p.station_id=? AND pt.reference_type='irrigation_profit' AND COALESCE(i.status,'')!='cancelled' AND pt.date>=? AND pt.date<? ORDER BY pt.id DESC",
        args,
      );
      var directTotal = 0;
      for (final row in directRows) {
        final original = (row['amount'] as num).round();
        final adjusted = (row['adjusted'] as num).round();
        directTotal += (original - adjusted).clamp(0, original).toInt();
      }
      if (directTotal > profit) {
        final excess = directTotal - profit;
        final equity = await _accountIdTx(tx, '3200');
        final reductionAmounts = AccountingCalculations.proportionalReductions(
          target: excess,
          rows: [
            for (final row in directRows)
              {
                'id': (row['id'] as num).toInt(),
                'amount': ((row['amount'] as num).round() -
                    (row['adjusted'] as num).round()).clamp(0, (row['amount'] as num).round()),
              },
          ],
        );
        for (final row in directRows) {
          final original = (row['amount'] as num).round();
          final adjusted = (row['adjusted'] as num).round();
          final available = (original - adjusted).clamp(0, original).toInt();
          final correction = reductionAmounts[(row['id'] as num).toInt()] ?? 0;
          if (correction <= 0 || available <= 0) continue;
          final partnerId = (row['partner_id'] as num).toInt();
          final adjustmentId = await tx.insert('partner_transactions', {
            'partner_id': partnerId,
            'date': endExclusive.subtract(const Duration(microseconds: 1)).toIso8601String(),
            'type': 'share_adjustment',
            'amount': correction,
            'reference_type': 'partner_profit_adjustment',
            'reference_id': (row['id'] as num).toInt(),
            'notes': 'تسوية فائض استحقاق مباشر حتى لا يتجاوز صافي ربح الفترة | P3D_RANGE:${start.toIso8601String().substring(0, 10)}:${endExclusive.toIso8601String().substring(0, 10)}',
            'created_by': userId,
          });
          if (syncRootIds['partner_transactions']!.isEmpty) {
            syncRootIds['partner_transactions']!.add(adjustmentId);
          }
          final payable = await _partnerAccountIdTx(tx, partnerId);
          await _entry(
            tx,
            description: 'تسوية فائض حصة أرباح مباشرة',
            referenceType: 'partner_profit_adjustment',
            referenceId: adjustmentId,
            userId: userId,
            date: endExclusive.subtract(const Duration(microseconds: 1)),
            stationId: stationId,
            lines: [
              {'account_id': payable, 'partner_id': partnerId, 'debit': correction, 'credit': 0},
              {'account_id': equity, 'partner_id': partnerId, 'debit': 0, 'credit': correction},
            ],
          );
        }
        directTotal = profit;
      }
      // Remove direct irrigation entitlements from segmented allocations while
      // preserving each partner's post-registration eligibility window.
      final allocationTotal = segmentAllocations.values.fold<int>(0, (sum, value) => sum + value);
      final remainingProfitForAllocations = (profit - directTotal).clamp(0, profit).toInt();
      final reductionTarget = (allocationTotal - remainingProfitForAllocations)
          .clamp(0, allocationTotal).toInt();
      final allocationReductions = AccountingCalculations.proportionalReductions(
        target: reductionTarget,
        rows: [
          for (final entry in segmentAllocations.entries)
            {'id': entry.key, 'amount': entry.value},
        ],
      );
      final allocations = <int, int>{
        for (final entry in segmentAllocations.entries)
          entry.key: (entry.value - (allocationReductions[entry.key] ?? 0))
              .clamp(0, entry.value).toInt(),
      };
      final distributionDate = endExclusive.subtract(const Duration(microseconds: 1));
      var count = 0;
      for (final p in ps) {
        final partnerId = (p['id'] as num).toInt();
        final amount = allocations[partnerId] ?? 0;
        if (amount <= 0) continue;
        final id = await tx.insert('partner_transactions', {
          'partner_id': partnerId,
          'date': distributionDate.toIso8601String(),
          'type': 'share_accrual',
          'amount': amount,
          'ownership_snapshot': p['ownership_mode'] == 'percentage'
              ? p['ownership_percentage']
              : p['shares_count'],
          'reference_type': 'profit_distribution',
          'reference_id': distributionRef,
          'notes': 'P3D_RANGE:${start.toIso8601String().substring(0, 10)}:${endExclusive.toIso8601String().substring(0, 10)}',
          'created_by': userId,
        });
        if (syncRootIds['partner_transactions']!.isEmpty) {
          syncRootIds['partner_transactions']!.add(id);
        }
        final eq = await _accountIdTx(tx, '3200');
        final payable = await _partnerAccountIdTx(tx, partnerId);
        await _entry(
          tx,
          description: 'توزيع صافي الربح للشريك',
          referenceType: 'partner',
          referenceId: id,
          userId: userId,
          date: distributionDate,
          stationId: stationId,
          lines: [
            {'account_id': eq, 'partner_id': partnerId, 'debit': amount, 'credit': 0},
            {'account_id': payable, 'partner_id': partnerId, 'debit': 0, 'credit': amount},
          ],
        );
        count++;
      }
      return count;
    }, captureSyncTables: const {'partner_transactions'},
       captureSyncRecordIds: syncRootIds);
  }

  /// يسجل استحقاقات العمال الثابتة دفعة واحدة داخل معاملة واحدة لمنع الترحيل الجزئي.
  Future<int> createWorkerAccrualBatch({
    required Map<int, int> amounts,
    required DateTime from,
    required DateTime to,
    required DateTime date,
    required String periodKey,
    required String periodLabel,
    int? userId,
  }) async {
    final start = DateTime(from.year, from.month, from.day);
    final endExclusive = DateTime(to.year, to.month, to.day + 1);
    final accrualDate = DateTime(date.year, date.month, date.day, 23, 59, 59);
    if (endExclusive.isBefore(start) || !endExclusive.isAfter(start)) {
      throw ArgumentError('تاريخ بداية الفترة يجب ألا يتجاوز تاريخ نهايتها');
    }
    if (periodKey.trim().isEmpty || periodKey.length > 120 ||
        periodKey.contains('|') || periodKey.contains('%') ||
        periodKey.contains('_') || periodLabel.trim().isEmpty ||
        periodLabel.length > 120 || periodLabel.contains('|')) {
      throw ArgumentError('مفتاح أو وصف فترة الاستحقاق غير صالح');
    }
    if (amounts.values.any((amount) => amount < 0)) {
      throw ArgumentError('مبالغ الاستحقاق يجب ألا تكون سالبة');
    }
    final positiveAmounts = Map<int, int>.fromEntries(
      amounts.entries.where((entry) => entry.value > 0),
    );
    if (positiveAmounts.isEmpty) return 0;
    // The first movement is the only Outbox root; all others are derived
    // children of the same all-or-nothing batch command.
    final rootIds = <String, Set<int>>{'worker_transactions': <int>{}};
    return database.transaction((tx) async {
      final stationId = await _selectedStationIdTx(tx);
      await _assertPeriodRangeOpen(tx, start, endExclusive, stationId: stationId);
      await _assertPeriodOpen(tx, accrualDate, stationId: stationId);
      final workerRows = await tx.query(
        'workers',
        where: "station_id=? AND active=1 AND (pay_type='fixed' OR solar_pay_type LIKE '%fixed%' OR diesel_pay_type LIKE '%fixed%')",
        whereArgs: [stationId],
      );
      final workersById = <int, Map<String, Object?>>{
        for (final worker in workerRows) (worker['id'] as num).toInt(): worker,
      };
      for (final entry in positiveAmounts.entries) {
        if (!workersById.containsKey(entry.key)) {
          throw StateError('أحد العمال المحددين غير نشط أو ليس من فئة الراتب الثابت؛ لم يتم ترحيل أي مبلغ.');
        }
        final duplicate = await tx.rawQuery(
          "SELECT 1 FROM worker_transactions WHERE worker_id=? AND (notes LIKE ? OR ((reference_type IN ('monthly_salary','fixed_salary_batch') OR notes LIKE '%استحقاق راتب ثابت للفترة%') AND date>=? AND date<?)) LIMIT 1",
          [entry.key, '%$periodKey%', start.toIso8601String(), endExclusive.toIso8601String()],
        );
        if (duplicate.isNotEmpty) {
          final name = workersById[entry.key]?['name'] ?? 'العامل';
          throw StateError('يوجد استحقاق مرحّل مسبقًا للعامل $name ضمن الفترة المحددة؛ لم يتم ترحيل أي مبالغ جديدة.');
        }
        // An authorized posting date may differ from the entitlement period.
        // Compare stored period ranges, not just a mutable batch label/date.
        final earlier = await tx.rawQuery(
          "SELECT notes FROM worker_transactions WHERE worker_id=? AND reference_type='fixed_salary_batch'",
          [entry.key],
        );
        for (final row in earlier) {
          final note = (row['notes'] ?? '').toString();
          const marker = ' | P3C_RANGE:';
          final at = note.lastIndexOf(marker);
          if (at < 0) continue; // legacy rows still covered by period-key check
          final bounds = note.substring(at + marker.length).split(':');
          if (bounds.length != 2) continue;
          final previousStart = DateTime.tryParse(bounds[0]);
          final previousEnd = DateTime.tryParse(bounds[1]);
          if (previousStart != null && previousEnd != null &&
              previousStart.isBefore(endExclusive) &&
              previousEnd.isAfter(start)) {
            throw StateError('تتداخل فترة الاستحقاق مع دفعة عامل مرحّلة مسبقًا');
          }
        }
      }
      final ordered = positiveAmounts.entries.toList()..sort((a,b) => a.key.compareTo(b.key));
      var count = 0;
      for (final entry in ordered) {
        final workerId = entry.key;
        final amount = entry.value;
        final id = await tx.insert('worker_transactions', {
          'worker_id': workerId,
          'date': accrualDate.toIso8601String(),
          'type': 'accrual',
          'reference_type': 'fixed_salary_batch',
          'hours': 0,
          'rate_snapshot': amount,
          'percentage_snapshot': 0,
          'amount': amount,
          'notes': '$periodKey | استحقاق راتب ثابت للفترة $periodLabel | العامل: ${workersById[workerId]?['name'] ?? ''} | P3C_RANGE:${start.toIso8601String().substring(0, 10)}:${endExclusive.toIso8601String().substring(0, 10)}',
          'created_by': userId,
        });
        if (rootIds['worker_transactions']!.isEmpty) {
          rootIds['worker_transactions']!.add(id);
        }
        final expenseAccount = await _accountIdTx(tx, await _workerExpenseCodeTx(tx, workerId));
        final payableAccount = await _workerAccountIdTx(tx, workerId);
        await _entry(
          tx,
          description: 'استحقاق راتب ثابت للعامل',
          referenceType: 'worker',
          referenceId: id,
          userId: userId,
          date: accrualDate,
          stationId: stationId,
          lines: [
            {'account_id': expenseAccount, 'worker_id': workerId, 'debit': amount, 'credit': 0},
            {'account_id': payableAccount, 'worker_id': workerId, 'debit': 0, 'credit': amount},
          ],
        );
        count++;
      }
      return count;
    }, captureSyncTables: const {'worker_transactions'},
       captureSyncRecordIds: rootIds);
  }

  Future<void> createWorkerAccrual({
    required int workerId,
    required int amount,
    required DateTime date,
    double hours = 0,
    int rateSnapshot = 0,
    double percentageSnapshot = 0,
    int? userId,
    String? memo,
  }) async => database.transaction((tx) async {
    if (amount <= 0) {
      throw ArgumentError('قيمة استحقاق العامل يجب أن تكون أكبر من صفر');
    }
    if (hours < 0 || !hours.isFinite || rateSnapshot < 0 ||
        !percentageSnapshot.isFinite || percentageSnapshot < 0 ||
        percentageSnapshot > 100) {
      throw ArgumentError('لقطات استحقاق العامل غير صالحة');
    }
    final stationId = await _selectedStationIdTx(tx);
    await _assertPeriodOpen(tx, date, stationId: stationId);
    final worker = await tx.query(
      'workers',
      columns: ['id'],
      where: 'id=? AND station_id=? AND active=1',
      whereArgs: [workerId, stationId],
      limit: 1,
    );
    if (worker.isEmpty) throw StateError('العامل غير نشط أو لا يتبع المحطة');
    final id = await tx.insert('worker_transactions', {
      'worker_id': workerId,
      'date': date.toIso8601String(),
      'type': 'accrual',
      'reference_type': 'standalone_accrual',
      'hours': hours,
      'rate_snapshot': rateSnapshot,
      'percentage_snapshot': percentageSnapshot,
      'amount': amount,
      'notes': memo,
      'created_by': userId,
    });
    final exp = await _accountIdTx(tx, await _workerExpenseCodeTx(tx, workerId)),
        payable = await _workerAccountIdTx(tx, workerId);
    await _entry(
      tx,
      description: 'استحقاق عامل',
      referenceType: 'worker',
      referenceId: id,
      lines: [
        {
          'account_id': exp,
          'worker_id': workerId,
          'debit': amount,
          'credit': 0,
        },
        {
          'account_id': payable,
          'worker_id': workerId,
          'debit': 0,
          'credit': amount,
        },
      ],
      userId: userId,
      date: date,
    );
  }, captureSyncTables: const {'worker_transactions'});

  Future<void> createPartnerShare({
    required int partnerId,
    required int amount,
    required DateTime date,
    double? percentage,
    double? ownershipSnapshot,
    String? notes,
    int? userId,
  }) async => database.transaction((tx) async {
    if (amount <= 0) {
      throw ArgumentError('قيمة حصة الشريك يجب أن تكون أكبر من صفر');
    }
    if (percentage != null && (!percentage.isFinite || percentage < 0 ||
        percentage > 100)) {
      throw ArgumentError('لقطة نسبة الشريك غير صالحة');
    }
    final stationId = await _selectedStationIdTx(tx);
    await _assertPeriodOpen(tx, date, stationId: stationId);
    final partner = await tx.query(
      'partners',
      columns: ['id'],
      where: 'id=? AND station_id=? AND active=1',
      whereArgs: [partnerId, stationId],
      limit: 1,
    );
    if (partner.isEmpty) throw StateError('الشريك غير نشط أو لا يتبع المحطة');
    final id = await tx.insert('partner_transactions', {
      'partner_id': partnerId,
      'date': date.toIso8601String(),
      'type': 'share_accrual',
      'reference_type': 'standalone_share',
      'amount': amount,
      'ownership_snapshot': ownershipSnapshot ?? percentage,
      'notes': notes?.trim().isEmpty == true ? null : notes?.trim(),
      'created_by': userId,
    });
    // حصة الشريك من الأرباح توزيع على الملكية (حقوق ملكية 3200) وليست مصروف عمال 5000.
    final expense = await _accountIdTx(tx, '3200'),
        payable = await _partnerAccountIdTx(tx, partnerId);
    await _entry(
      tx,
      description: 'حصة شريك من النشاط',
      referenceType: 'partner',
      referenceId: id,
      lines: [
        {
          'account_id': expense,
          'partner_id': partnerId,
          'debit': amount,
          'credit': 0,
        },
        {
          'account_id': payable,
          'partner_id': partnerId,
          'debit': 0,
          'credit': amount,
        },
      ],
      userId: userId,
      date: date,
    );
  }, captureSyncTables: const {'partner_transactions'});

  /// Balance suitable for messages sent to a worker or partner.
  /// Excludes unliquidated earnings; official balances and profit reports stay unchanged.
  Future<int> partyOperationalMessageBalance({
    required String partyType,
    required int partyId,
    DateTime? before,
  }) async {
    if (partyId <= 0 || !const {'worker', 'partner'}.contains(partyType)) {
      throw ArgumentError('نوع الطرف أو رقمه غير صالح');
    }
    final stationId = await currentStationId();
    final isWorker = partyType == 'worker';
    final personalCode = isWorker ? '2100.W$partyId' : '2200.P$partyId';
    final legacyCode = isWorker ? '2100' : '2200';
    final partyColumn = isWorker ? 'worker_id' : 'partner_id';
    final transactionTable = isWorker ? 'worker_transactions' : 'partner_transactions';
    final partyReference = isWorker ? 'worker' : 'partner';
    final profitTypes = isWorker
        ? "('accrual','salary','worker_entitlement')"
        : "('share_accrual','share_adjustment','share_adjustment_reversal')";
    final transactionAlias = isWorker ? 'wt' : 'pt';
    final excludedEarning = isWorker
        ? "wt.type IN $profitTypes OR (wt.type='irrigation' AND COALESCE(wt.notes,'') LIKE 'استحقاق%')"
        : "pt.type IN $profitTypes";
    final rows = await database.query(
      "SELECT COUNT(jl.id) entry_count,COALESCE(SUM(jl.credit-jl.debit),0) balance "
      "FROM journal_lines jl JOIN journal_entries je ON je.id=jl.journal_entry_id "
      "JOIN accounts a ON a.id=jl.account_id "
      "WHERE je.station_id=? AND je.status='posted' "
      "AND (? IS NULL OR je.date<?) "
      "AND (a.code=? OR (a.code=? AND jl.$partyColumn=?)) "
      "AND NOT EXISTS (SELECT 1 FROM $transactionTable $transactionAlias "
      "WHERE $transactionAlias.$partyColumn=? AND $transactionAlias.id=CASE "
      "WHEN je.reference_type='$partyReference' THEN je.reference_id "
      "WHEN je.reference_type='reversal' THEN (SELECT original.reference_id "
      "FROM journal_entries original WHERE original.id=je.reference_id "
      "AND original.reference_type='$partyReference') ELSE NULL END "
      "AND ($excludedEarning))",
      args: [stationId, before?.toIso8601String(), before?.toIso8601String(), personalCode, legacyCode, partyId, partyId],
    );
    final hasLedger = ((rows.first['entry_count'] as num?)?.toInt() ?? 0) > 0;
    var balance = (rows.first['balance'] as num?)?.round() ?? 0;
    if (!hasLedger) {
      final legacyRows = await database.query(transactionTable,
        where: before == null ? '$partyColumn=?' : '$partyColumn=? AND date<?',
        whereArgs: before == null ? [partyId] : [partyId, before.toIso8601String()],
        orderBy: 'date,id');
      balance = 0;
      for (final row in legacyRows) {
        final type = '${row['type'] ?? ''}';
        final amount = (row['amount'] as num?)?.round() ?? 0;
        final notes = '${row['notes'] ?? ''}';
        if (isWorker) {
          if (const {'accrual','salary','worker_entitlement'}.contains(type) ||
              (type == 'irrigation' && notes.startsWith('استحقاق'))) continue;
          balance += switch (type) {
            'opening_balance' => amount,
            'previous_receivable' || 'payment' || 'irrigation' => -amount,
            'payment_reversal' => amount,
            'irrigation_reversal' => notes.startsWith('عكس استحقاق العامل') ? 0 : amount,
            _ => 0,
          };
        } else {
          if (const {'share_accrual','share_adjustment','share_adjustment_reversal'}.contains(type)) continue;
          balance += switch (type) {
            'opening_balance' || 'contribution' => amount,
            'previous_receivable' || 'payment' || 'irrigation' => -amount,
            'payment_reversal' => amount,
            'irrigation_reversal' => notes.startsWith('عكس سقاية الشريك') ? amount : 0,
            _ => 0,
          };
        }
      }
    }
    // المصروف الشخصي للعامل أو الشريك يُرحّل إلى حسابه الشخصي؛
    // يظهر مرة واحدة في رصيد الرسالة من الأستاذ ولا نخصمه من جدول المصروفات مجددًا.
    return balance;
  }
  Future<int> beneficiaryBalanceAsOf(int id, DateTime before) async {
    // Prefer the dated subledger in the general ledger: reversal entries are
    // dated when the reversal happened, so a later cancellation cannot rewrite
    // the balance that existed before this irrigation.
    final ledger = await database.query(
      "SELECT COUNT(jl.id) entry_count,COALESCE(SUM(jl.debit-jl.credit),0) balance "
      "FROM journal_lines jl JOIN journal_entries je ON je.id=jl.journal_entry_id "
      "JOIN accounts a ON a.id=jl.account_id "
      "WHERE je.status='posted' AND "
      "(CASE "
      "WHEN je.reference_type='irrigation' THEN COALESCE((SELECT i.start_datetime FROM irrigations i WHERE i.id=je.reference_id),je.date) "
      "WHEN je.reference_type='payment' THEN COALESCE((SELECT p.date FROM payments p WHERE p.id=je.reference_id),je.date) "
      "ELSE je.date END)<? "
      "AND a.code='1200' AND jl.beneficiary_id=?",
      args: [before.toIso8601String(), id],
    );
    if (((ledger.first['entry_count'] as num?)?.toInt() ?? 0) > 0) {
      return (ledger.first['balance'] as num?)?.round() ?? 0;
    }
    // Compatibility for legacy beneficiaries without posted journal lines.
    final r = await database.query(
      "SELECT ${BalanceSql.beneficiaryAsOf('b', before)} balance FROM beneficiaries b WHERE b.id=?",
      args: [id],
    );
    return r.isEmpty ? 0 : (r.first['balance'] as num?)?.round() ?? 0;
  }
  Future<Map<String, int>> beneficiaryBalance(int id) async {
    final r = await database.query(
      'SELECT ${BalanceSql.beneficiary('b')} balance FROM beneficiaries b WHERE b.id=?',
      args: [id],
    );
    final balance = r.isEmpty ? 0 : (r.first['balance'] as num?)?.round() ?? 0;
    return {
      'balance': balance,
      'due': balance > 0 ? balance : 0,
      'credit': balance < 0 ? -balance : 0,
    };
  }

  Future<Map<String, int>> workerBalance(int id) async {
    final r = await database.query(
      "SELECT COUNT(jl.id) entry_count,COALESCE(SUM(CASE WHEN jl.credit>0 THEN jl.credit ELSE -jl.debit END),0) balance "
      "FROM journal_lines jl JOIN journal_entries je ON je.id=jl.journal_entry_id "
      "JOIN accounts a ON a.id=jl.account_id "
      "WHERE je.status='posted' AND (a.code=? OR (a.code='2100' AND jl.worker_id=?))",
      args: ['2100.W$id', id],
    );
    var v = (r.first['balance'] as num?)?.round() ?? 0;
    if (((r.first['entry_count'] as num?)?.toInt() ?? 0) == 0) {
      // Legacy worker transactions may predate general-ledger posting. Use them
      // only when there are no personal-account journal lines, never alongside GL.
      final rows = await database.query(
        "SELECT wt.*,i.party_type irrigation_party_type FROM worker_transactions wt "
        "LEFT JOIN irrigations i ON wt.reference_type='irrigation' AND i.id=wt.reference_id "
        "WHERE wt.worker_id=? ORDER BY wt.date,wt.id",
        args: [id],
      );
      v = 0;
      for (final row in rows) {
        final type = '${row['type'] ?? ''}';
        final amount = (row['amount'] as num?)?.round() ?? 0;
        final notes = '${row['notes'] ?? ''}';
        final signed = switch (type) {
          'accrual' || 'salary' || 'worker_entitlement' || 'opening_balance' => amount,
          'previous_receivable' => -amount,
          'payment' => -amount,
          'payment_reversal' => amount,
          'irrigation' => notes.startsWith('خصم قيمة سقاية')
              ? -amount
              : notes.startsWith('استحقاق') || row['irrigation_party_type'] != 'worker'
                  ? amount
                  : -amount,
          'irrigation_reversal' => notes.startsWith('عكس استحقاق العامل')
              ? -amount
              : amount,
          _ => 0,
        };
        v += signed;
      }
    }
    return {'balance': v, 'due': v > 0 ? v : 0, 'credit': v < 0 ? -v : 0};
  }

  Future<Map<String, int>> partnerBalance(int id) async {
    await ensureSharedExpensePartnerAllocations();
    final r = await database.query(
      "SELECT COUNT(jl.id) entry_count,COALESCE(SUM(CASE WHEN jl.credit>0 THEN jl.credit ELSE -jl.debit END),0) balance "
      "FROM journal_lines jl JOIN journal_entries je ON je.id=jl.journal_entry_id "
      "JOIN accounts a ON a.id=jl.account_id "
      "WHERE je.status='posted' AND (a.code=? OR (a.code='2200' AND jl.partner_id=?))",
      args: ['2200.P$id', id],
    );
    var v = (r.first['balance'] as num?)?.round() ?? 0;
    if (((r.first['entry_count'] as num?)?.toInt() ?? 0) == 0) {
      // Same legacy-only fallback as the partner statement. The note distinguishes
      // a reversed personal irrigation debit from a reversed profit accrual.
      final rows = await database.query(
        'SELECT type,amount,notes FROM partner_transactions WHERE partner_id=? ORDER BY date,id',
        args: [id],
      );
      v = 0;
      for (final row in rows) {
        final type = '${row['type'] ?? ''}';
        final amount = (row['amount'] as num?)?.round() ?? 0;
        final notes = '${row['notes'] ?? ''}';
        final signed = switch (type) {
          'share_accrual' || 'opening_balance' || 'contribution' => amount,
          'previous_receivable' => -amount,
          'payment' || 'irrigation' || 'share_adjustment' => -amount,
          'payment_reversal' || 'share_adjustment_reversal' => amount,
          'irrigation_reversal' => notes.startsWith('عكس سقاية الشريك')
              ? amount
              : -amount,
          _ => 0,
        };
        v += signed;
      }
    }
    return {'balance': v, 'due': v > 0 ? v : 0, 'credit': v < 0 ? -v : 0};
  }



  /// يعدّل السقاية ويعيد احتساب القيود والحركات التابعة داخل معاملة واحدة.
  /// الفترات المقفلة والتعارضات الزمنية تُرفض صراحةً لحماية الإقفال وسجل تشغيل المضخة.
  Future<void> _reverseIrrigationDieselTx(Transaction tx, int irrigationId, int? userId, String reason) async {
    final moves = await tx.rawQuery("SELECT d.* FROM diesel_movements d WHERE d.irrigation_id=? AND d.reversal_of IS NULL AND NOT EXISTS (SELECT 1 FROM diesel_movements r WHERE r.reversal_of=d.id) ORDER BY d.id", [irrigationId]);
    for (final move in moves) {
      final movementId = (move['id'] as num).toInt();
      await _reverseEntriesTx(tx,
        referenceType: move['kind'] == 'consumption'
            ? 'diesel_consumption' : 'diesel_advance',
        referenceId: movementId, reason: reason, userId: userId);
      await tx.insert('diesel_movements', {
        'station_id': move['station_id'], 'beneficiary_id': move['beneficiary_id'],
        'irrigation_id': irrigationId, 'kind': move['kind'],
        'liters': -(move['liters'] as num).toDouble(), 'unit_price': move['unit_price'],
        'amount': -(move['amount'] as num).toInt(), 'date': AppClock.now().toIso8601String(),
        'notes': 'عكس حركة ${move['id']}: $reason', 'created_by': userId, 'reversal_of': move['id'],
      });
    }
  }

  Future<int> updateIrrigationBasic({
    required int id,
    required DateTime start,
    required DateTime end,
    int? cloudMinutesOverride,
    int? beneficiaryAmountOverride,
    int? partnerCalculationAmount,
    bool updateAmountOverrides = false,
    bool updateBeneficiaryAmount = false,
    bool updatePartnerBasis = false,
    int? userId,
    Future<void> Function(Transaction tx)? beforeChange,
  }) async {
    if (!end.isAfter(start)) throw ArgumentError('وقت النهاية يجب أن يكون بعد البداية');
    return database.transaction((tx) async {
      if (beforeChange != null) await beforeChange(tx);
      final rows = await tx.query('irrigations', where: 'id=?', whereArgs: [id], limit: 1);
      if (rows.isEmpty || rows.first['status'] != 'posted') {
        throw StateError('السقاية غير موجودة أو ملغاة/غير مرحّلة');
      }
      final old = rows.first;
      final type = '${old['system_type']}';
      if (type == 'diesel' && ((old['diesel_amount'] as num?)?.round() ?? 0) != 0) {
        throw StateError('السقاية القديمة تحمل قيمة مالية للديزل؛ لا يمكن إعادة تسعيرها ضمن سياسة اللترات فقط دون تسوية محاسبية موثقة. يمكن إلغاؤها بالقيد العكسي.');
      }
      final oldStart = DateTime.parse('${old['start_datetime']}');
      final oldEnd = DateTime.parse('${old['end_datetime']}');
      try {
        await _assertPeriodRangeOpen(tx, oldStart, oldEnd,
          stationId: (old['station_id'] as num).toInt());
        await _assertPeriodRangeOpen(tx, start, end,
          stationId: (old['station_id'] as num).toInt());
      } on StateError {
        throw StateError('لا يمكن تعديل السقاية داخل فترة محاسبية مقفلة. أعد فتح الفترة من شاشة الإقفال مع تسجيل السبب، ثم أعد التعديل؛ لم تُغيّر أي بيانات.');
      }
      final cfgRows = await tx.query('settings', columns: ['key','value']);
      final cfg = {for (final row in cfgRows) row['key'] as String: row['value'] as String};
      final crossSourceOverlapEnabled = type == 'equivalent_hybrid' &&
          cfg['third_type_cross_source_overlap_enabled'] == 'true';
      final hybridSource = '${old['hybrid_source'] ?? ''}';
      final overlap = crossSourceOverlapEnabled
          ? await tx.rawQuery(
              "SELECT i.id,i.start_datetime,i.end_datetime,COALESCE(b.name,w.name,p.name,'غير محدد') party_name "
              "FROM irrigations i "
              "LEFT JOIN beneficiaries b ON b.id=i.beneficiary_id "
              "LEFT JOIN workers w ON w.id=i.worker_id "
              "LEFT JOIN partners p ON p.id=i.partner_id "
              "WHERE i.id<>? AND i.pump_id=? AND i.status!='cancelled' "
              "AND i.system_type='equivalent_hybrid' AND (i.hybrid_source=? OR i.hybrid_source IS NULL) "
              "AND i.start_datetime<? AND i.end_datetime>? LIMIT 1",
              [id, old['pump_id'], hybridSource, end.toIso8601String(), start.toIso8601String()],
            )
          : await tx.rawQuery(
              "SELECT i.id,i.start_datetime,i.end_datetime,COALESCE(b.name,w.name,p.name,'غير محدد') party_name "
              "FROM irrigations i "
              "LEFT JOIN beneficiaries b ON b.id=i.beneficiary_id "
              "LEFT JOIN workers w ON w.id=i.worker_id "
              "LEFT JOIN partners p ON p.id=i.partner_id "
              "WHERE i.id<>? AND i.pump_id=? AND i.status!='cancelled' "
              "AND i.start_datetime<? AND i.end_datetime>? LIMIT 1",
              [id, old['pump_id'], end.toIso8601String(), start.toIso8601String()],
            );
      if (overlap.isNotEmpty) {
        final conflict = overlap.first;
        throw StateError(
          'يتعارض الوقت المحدد مع سقاية ${conflict['party_name']} '
          '(رقم ${conflict['id']}) من ${conflict['start_datetime']} '
          'إلى ${conflict['end_datetime']}. اختر وقتًا آخر.',
        );
      }
      final rounding = cfg['rounding'] ?? 'nearest';
      final partialHour = cfg['partial_hour'] != 'false';
      final oldCloudPeriods = await tx.query('cloud_periods',
        where: 'irrigation_id=?', whereArgs: [id], orderBy: 'start_datetime,id');
      var cloud = ((old['cloud_minutes'] as num?)?.toInt() ?? 0);
      final shiftedCloudPeriods = <Map<String, Object?>>[];
      if (oldCloudPeriods.isNotEmpty) {
        final shift = start.difference(oldStart);
        var cloudSum = 0;
        for (final period in oldCloudPeriods) {
          final originalStart = DateTime.parse('${period['start_datetime']}');
          final originalEnd = DateTime.parse('${period['end_datetime']}');
          var shiftedStart = originalStart.add(shift);
          var shiftedEnd = originalEnd.add(shift);
          if (shiftedStart.isBefore(start)) shiftedStart = start;
          if (shiftedEnd.isAfter(end)) shiftedEnd = end;
          if (!shiftedEnd.isAfter(shiftedStart)) {
            shiftedCloudPeriods.add({'id': period['id'], 'delete': true, 'old': period});
            continue;
          }
          final mins = shiftedEnd.difference(shiftedStart).inMinutes;
          cloudSum += mins;
          shiftedCloudPeriods.add({'id': period['id'], 'start_datetime': shiftedStart.toIso8601String(),
            'end_datetime': shiftedEnd.toIso8601String(), 'minutes': mins, 'old': period});
        }
        cloud = cloudSum.clamp(0, end.difference(start).inMinutes).toInt();
      } else {
        // Older irrigation rows may store only a total cloud-minute value.
        // Clamp it to the edited duration just as recordIrrigation does.
        cloud = cloud.clamp(0, end.difference(start).inMinutes).toInt();
      }
      if (cloudMinutesOverride != null) {
        if (type != 'solar' && !(type == 'equivalent_hybrid' && old['hybrid_source'] == 'solar')) {
          throw ArgumentError('تعديل الغيم متاح للسقاية الشمسية فقط');
        }
        if (cloudMinutesOverride < 0 || cloudMinutesOverride > end.difference(start).inMinutes) {
          throw ArgumentError('دقائق الغيم يجب أن تكون بين صفر ومدة السقاية');
        }
        cloud = cloudMinutesOverride;
      }
      // Cloud stoppage affects standalone solar and hybrid irrigations selected as solar.
      final hybridSolar = type == 'equivalent_hybrid' && hybridSource == 'solar';
      final hybridDiesel = type == 'equivalent_hybrid' && hybridSource == 'diesel';
      final effectiveCloud = type == 'solar' || hybridSolar ? cloud : 0;
      final allowMidnight = cfg['allow_midnight_crossing'] == 'true';
      var result = type == 'diesel'
          ? AccountingCalculations.diesel(
              start: start, end: end,
              hourlyWaterRate: (old['water_hourly_rate_snapshot'] as num?)?.toInt() ?? 0,
              litersPerHour: (old['diesel_liters_per_hour_snapshot'] as num?)?.toDouble() ?? 0,
              dieselPrice: (old['diesel_price_snapshot'] as num?)?.toInt() ?? 0,
              cloudMinutes: effectiveCloud,
              allowMidnightCrossing: allowMidnight,
              rounding: rounding, partialHour: partialHour,
            )
          : type == 'solar' || hybridSolar
              ? AccountingCalculations.solar(
                  start: start, end: end,
                  hourlyRate: (old['solar_hourly_rate_snapshot'] as num?)?.toInt() ?? 0,
                  cloudMinutes: cloud,
                  allowMidnightCrossing: allowMidnight,
                  rounding: rounding, partialHour: partialHour,
                )
              : hybridDiesel
              ? AccountingCalculations.diesel(
                  start: start, end: end,
                  hourlyWaterRate: (old['hybrid_diesel_hourly_rate_snapshot'] as num?)?.toInt() ?? 0,
                  litersPerHour: (old['diesel_liters_per_hour_snapshot'] as num?)?.toDouble() ?? 0,
                  dieselPrice: 0, cloudMinutes: 0,
                  allowMidnightCrossing: allowMidnight,
                  rounding: rounding, partialHour: partialHour,
                )
              : AccountingCalculations.equivalent(
                  start: start, end: end,
                  hourlyRate: (old['third_type_hourly_rate_snapshot'] as num?)?.toInt() ?? 0,
                  allowMidnightCrossing: allowMidnight,
                  rounding: rounding, partialHour: partialHour,
                );
      // Fuel remains a physical quantity with no price or journal.
      var shortageLiters = 0.0;
      final partyTypeForDiesel = '${old['party_type'] ?? 'beneficiary'}';
      final dieselBeneficiaryId = (old['beneficiary_id'] as num?)?.toInt();
      if ((type == 'diesel' || hybridDiesel) && partyTypeForDiesel == 'beneficiary' && result.dieselLiters > 0) {
        final stockRows = await tx.rawQuery(_beneficiaryDieselStockSql, [
          dieselBeneficiaryId, dieselBeneficiaryId, dieselBeneficiaryId,
        ]);
        var stockWithoutThisIrrigation = (stockRows.first['stock'] as num?)?.toDouble() ?? 0;
        final oldMoves = await tx.query('diesel_movements',
          where: 'irrigation_id=?', whereArgs: [id]);
        for (final move in oldMoves) {
          final liters = (move['liters'] as num?)?.toDouble() ?? 0;
          if ('${move['kind']}' == 'advance') stockWithoutThisIrrigation -= liters;
          if ('${move['kind']}' == 'consumption') stockWithoutThisIrrigation += liters;
        }
        shortageLiters = (result.dieselLiters - stockWithoutThisIrrigation).clamp(0, result.dieselLiters).toDouble();
      }
      final partyType = '${old['party_type'] ?? 'beneficiary'}';
      final beneficiaryId = (old['beneficiary_id'] as num?)?.toInt();
      final workerId = (old['worker_id'] as num?)?.toInt();
      final partnerId = (old['partner_id'] as num?)?.toInt();
      if (partyType == 'beneficiary' && beneficiaryId == null ||
          partyType == 'worker' && workerId == null ||
          partyType == 'partner' && partnerId == null) {
        throw StateError('بيانات صاحب حساب السقاية غير مكتملة؛ لم تُغيّر أي بيانات');
      }
      if (!{'beneficiary', 'worker', 'partner'}.contains(partyType)) {
        throw StateError('نوع صاحب حساب السقاية غير مدعوم؛ لم تُغيّر أي بيانات');
      }

      // Edits preserve the original price mode and minute rate, not the
      // current switch setting. Financial journals are reversed below.
      final oldWorkPriceEnabled =
          (old['work_price_enabled_snapshot'] as num?)?.toInt() == 1;
      final oldWorkMinuteRate =
          (old['work_minute_rate_snapshot'] as num?)?.toInt() ?? 0;
      if (oldWorkPriceEnabled &&
          (partyType != 'beneficiary' ||
           oldWorkMinuteRate <= 0 || oldWorkMinuteRate > 1000000)) {
        throw StateError('لقطة فارق العمل غير صالحة؛ يلزم مراجعة السجل');
      }
      final savedCustomMode = '${old['beneficiary_price_mode_snapshot'] ?? 'station'}';
      final savedCustomValue =
          (old['beneficiary_price_value_snapshot'] as num?)?.toInt() ?? 0;
      final oldIsQuick = (old['is_quick'] as num?)?.toInt() == 1;
      final savedAgreedHourlyRate =
          (old['agreed_hourly_rate_snapshot'] as num?)?.toInt() ?? 0;
      final oldBilledWater = (old['water_amount'] as num?)?.toInt() ?? 0;
      final savedPartnerHourlyRate =
          (old['partner_hourly_rate_snapshot'] as num?)?.toInt() ?? 0;
      final oldBaseWaterSnapshot =
          (old['work_base_water_amount_snapshot'] as num?)?.toInt();
      // Zero is the migration default for legacy rows, not a saved basis.
      final oldBaseWater = oldBaseWaterSnapshot == null ||
              (oldBaseWaterSnapshot == 0 && !oldWorkPriceEnabled)
          ? oldBilledWater
          : oldBaseWaterSnapshot;
      int amountAtHourlyRate(int rate, int minutes) {
        if (rate <= 0 || minutes <= 0) return 0;
        final hours = partialHour
            ? minutes / 60.0
            : (minutes ~/ 60).toDouble();
        final raw = hours * rate;
        return switch (rounding) {
          'up' => raw.ceil(),
          'down' => raw.floor(),
          _ => raw.round(),
        };
      }

      final customHourlyMode = const {
        'hourly', 'solar_hourly', 'diesel_hourly', 'partner_hourly',
      }.contains(savedCustomMode);
      final oldChargeableMinutes =
          (old['chargeable_minutes'] as num?)?.toInt() ??
          (old['minutes'] as num?)?.toInt() ?? 0;
      final expectedOldBilledWater = savedCustomMode == 'flat'
          ? savedCustomValue
          : customHourlyMode
              ? amountAtHourlyRate(savedCustomValue, oldChargeableMinutes)
              : oldIsQuick && savedAgreedHourlyRate > 0
                  ? amountAtHourlyRate(savedAgreedHourlyRate, oldChargeableMinutes)
                  : oldWorkPriceEnabled
                      ? ReportMinutePricing.amountAtMinuteRate(
                          oldChargeableMinutes, oldWorkMinuteRate)
                      : oldBaseWater;
      // A manually entered beneficiary amount is stored in water_amount. When
      // it differs from the saved tariff result, retain it on time edits.
      final changeBeneficiaryAmount = updateAmountOverrides || updateBeneficiaryAmount;
      final hasManualBeneficiaryAmount = changeBeneficiaryAmount
          ? beneficiaryAmountOverride != null
          : (old['beneficiary_amount_override_enabled_snapshot'] as num?)?.toInt() == 1 ||
              (partyType == 'beneficiary' &&
                  savedCustomMode != 'flat' &&
                  oldBilledWater != expectedOldBilledWater);
      final calculatedEditedBilledWater = savedCustomMode == 'flat'
          ? savedCustomValue
          : customHourlyMode
              ? amountAtHourlyRate(savedCustomValue, result.chargeableMinutes)
              : oldIsQuick && savedAgreedHourlyRate > 0
                  ? amountAtHourlyRate(savedAgreedHourlyRate, result.chargeableMinutes)
                  : oldWorkPriceEnabled
                      ? ReportMinutePricing.amountAtMinuteRate(
                          result.chargeableMinutes, oldWorkMinuteRate)
                      : result.waterAmount;
      final editedBilledWater = changeBeneficiaryAmount && beneficiaryAmountOverride != null
          ? beneficiaryAmountOverride
          : changeBeneficiaryAmount
              ? calculatedEditedBilledWater
              : savedCustomMode == 'flat'
                  ? savedCustomValue
                  : hasManualBeneficiaryAmount
                      ? oldBilledWater
                      : customHourlyMode
                          ? amountAtHourlyRate(savedCustomValue, result.chargeableMinutes)
                          : oldIsQuick && savedAgreedHourlyRate > 0
                              ? amountAtHourlyRate(savedAgreedHourlyRate, result.chargeableMinutes)
                              : oldWorkPriceEnabled
                                  ? ReportMinutePricing.amountAtMinuteRate(
                                      result.chargeableMinutes, oldWorkMinuteRate)
                                  : result.waterAmount;
      // Preserve the historical per-party revenue rate independently from
      // the billed tariff. Time edits recalculate the partner basis from the
      // saved rate, never from a subsequently changed party profile.
      final editedWorkBase = savedPartnerHourlyRate > 0
          ? amountAtHourlyRate(savedPartnerHourlyRate, result.chargeableMinutes)
          : result.waterAmount.clamp(0, editedBilledWater).toInt();
      final editedDifference = editedBilledWater - editedWorkBase;
      final editedTotal = editedBilledWater + result.dieselAmount;

      // Reverse linked wage and partner accrual rows without deleting history.
      final workerRows = await tx.query(
        'worker_transactions',
        where: "reference_type='irrigation' AND reference_id=? AND type='irrigation' AND NOT EXISTS (SELECT 1 FROM worker_transactions rev WHERE rev.reference_type='irrigation_edit' AND rev.reference_id=worker_transactions.id AND rev.type='irrigation_reversal')",
        whereArgs: [id],
      );
      for (final item in workerRows) {
        final transactionId = (item['id'] as num).toInt();
        await _reverseEntriesTx(tx, referenceType: 'worker', referenceId: transactionId,
          reason: 'إعادة احتساب السقاية رقم $id', userId: userId, date: oldStart);
        final reversesPersonalIrrigation = '${item['notes'] ?? ''}'.startsWith('خصم قيمة سقاية');
        await tx.insert('worker_transactions', {
          'worker_id': item['worker_id'], 'date': oldStart.toIso8601String(),
          'type': 'irrigation_reversal', 'amount': (item['amount'] as num).round(),
          'reference_type': 'irrigation_edit', 'reference_id': transactionId,
          'notes': '${reversesPersonalIrrigation ? 'عكس سقاية العامل' : 'عكس استحقاق العامل'} لإعادة احتساب السقاية رقم $id',
          'created_by': userId,
        });
      }
      final directPartnerRows = await tx.query(
        'partner_transactions',
        where: "reference_type='irrigation' AND reference_id=? AND type='irrigation' AND NOT EXISTS (SELECT 1 FROM partner_transactions rev WHERE rev.reference_type='irrigation_edit' AND rev.reference_id=partner_transactions.id AND rev.type='irrigation_reversal')",
        whereArgs: [id],
      );
      for (final item in directPartnerRows) {
        await tx.insert('partner_transactions', {
          'partner_id': item['partner_id'], 'date': oldStart.toIso8601String(),
          'type': 'irrigation_reversal', 'amount': (item['amount'] as num).round(),
          'reference_type': 'irrigation_edit', 'reference_id': (item['id'] as num).toInt(),
          'notes': 'عكس سقاية الشريك: خصم سابق من السقاية رقم $id لإعادة احتسابها',
          'created_by': userId,
        });
      }
      final partnerRows = await tx.query(
        'partner_transactions',
        where: "reference_type='irrigation_profit' AND reference_id=? AND type='share_accrual' AND NOT EXISTS (SELECT 1 FROM partner_transactions rev WHERE rev.reference_type='irrigation_edit' AND rev.reference_id=partner_transactions.id AND rev.type='irrigation_reversal')",
        whereArgs: [id],
      );
      for (final item in partnerRows) {
        final transactionId = (item['id'] as num).toInt();
        final priorAdjustments = await tx.query(
          'partner_transactions',
          where: "reference_type='partner_profit_adjustment' AND reference_id=? AND type='share_adjustment' AND NOT EXISTS (SELECT 1 FROM partner_transactions rev WHERE rev.reference_type='partner_profit_adjustment_cancel' AND rev.reference_id=partner_transactions.id AND rev.type='share_adjustment_reversal')",
          whereArgs: [transactionId],
        );
        for (final adjustment in priorAdjustments) {
          final adjustmentId = (adjustment['id'] as num).toInt();
          await _reverseEntriesTx(tx, referenceType: 'partner_profit_adjustment', referenceId: adjustmentId,
            reason: 'إعادة احتساب السقاية رقم $id', userId: userId, date: oldStart);
          await tx.insert('partner_transactions', {
            'partner_id': adjustment['partner_id'], 'date': oldStart.toIso8601String(),
            'type': 'share_adjustment_reversal', 'amount': (adjustment['amount'] as num).round(),
            'reference_type': 'partner_profit_adjustment_cancel', 'reference_id': adjustmentId,
            'notes': 'عكس تسوية حصة الشريك بسبب تعديل السقاية رقم $id', 'created_by': userId,
          });
        }
        await _reverseEntriesTx(tx, referenceType: 'partner', referenceId: transactionId,
          reason: 'إعادة احتساب السقاية رقم $id', userId: userId, date: oldStart);
        await tx.insert('partner_transactions', {
          'partner_id': item['partner_id'], 'date': oldStart.toIso8601String(),
          'type': 'irrigation_reversal', 'amount': (item['amount'] as num).round(),
          'reference_type': 'irrigation_edit', 'reference_id': transactionId,
          'notes': 'عكس حصة الشريك السابقة من السقاية رقم $id لإعادة احتسابها',
          'created_by': userId,
        });
      }
      await _reverseEntriesTx(
        tx, referenceType: 'irrigation', referenceId: id,
        reason: 'تصحيح بيانات السقاية رقم $id', userId: userId, date: oldStart,
      );
      final waterRevenue = await _accountIdTx(tx, '4000');
      final receivable = partyType == 'worker'
          ? await _workerAccountIdTx(tx, workerId!)
          : partyType == 'partner'
              ? await _partnerAccountIdTx(tx, partnerId!)
              : await _accountIdTx(tx, '1200');
      final lines = <Map<String, Object?>>[
        {'account_id': receivable, 'beneficiary_id': beneficiaryId,
         'worker_id': workerId, 'partner_id': partnerId,
         'debit': editedTotal, 'credit': 0,
         'memo': partyType == 'beneficiary' ? 'استحقاق سقاية بعد التعديل' : 'خصم سقاية من مستحقات الطرف بعد التعديل'},
      ];
      if (editedBilledWater > 0) {
        lines.add({'account_id': waterRevenue, 'debit': 0,
          'credit': editedBilledWater, 'memo': 'إيراد السقي بعد التعديل'});
      }
      if (editedTotal > 0) {
        await _entry(tx,
          description: 'تعديل سقاية رقم $id',
          referenceType: 'irrigation', referenceId: id,
          lines: lines, userId: userId, date: start,
          stationId: (old['station_id'] as num).toInt());
      }
      final now = AppClock.now().toIso8601String();
      final values = <String, Object?>{
        'date': start.toIso8601String().substring(0, 10),
        'start_datetime': start.toIso8601String(),
        'end_datetime': end.toIso8601String(),
        'minutes': result.minutes,
        // Keep third-type cloud notes when the irrigation time is edited.
        // The equivalent-system tariff still uses un-discounted duration.
        'cloud_minutes': type == 'equivalent_hybrid' ? cloud : result.cloudMinutes,
        'chargeable_minutes': result.chargeableMinutes,
        'water_amount': editedBilledWater,
        'work_price_enabled_snapshot': oldWorkPriceEnabled ? 1 : 0,
        'work_minute_rate_snapshot': oldWorkMinuteRate,
        'work_base_water_amount_snapshot': result.waterAmount,
        'work_difference_snapshot': editedDifference,
        'partner_calculation_amount_snapshot': editedWorkBase,
        'partner_hourly_rate_snapshot': savedPartnerHourlyRate,
        'beneficiary_amount_override_enabled_snapshot':
            hasManualBeneficiaryAmount ? 1 : 0,
        'partner_calculation_override_enabled_snapshot':
            savedPartnerHourlyRate > 0 ? 1 : 0,
        'custom_price_profit_margin_snapshot': customHourlyMode
            ? (editedBilledWater - result.waterAmount).clamp(0, 1000000000).toInt()
            : 0,
        'beneficiary_price_mode_snapshot': savedCustomMode,
        'beneficiary_price_value_snapshot': savedCustomValue,
        'diesel_amount': result.dieselAmount,
        'total_amount': editedTotal,
        'updated_at': now,
      };
      await tx.update('irrigations', values, where: 'id=?', whereArgs: [id]);

      // An explicit total-minute override replaces the detailed intervals;
      // otherwise their sum would disagree with the edited invoice.
      if (cloudMinutesOverride != null) {
        await tx.delete('cloud_periods', where: 'irrigation_id=?', whereArgs: [id]);
      }
      // Keep detailed cloud intervals aligned with the edited irrigation window.
      for (final period in cloudMinutesOverride == null ? shiftedCloudPeriods : <Map<String, Object?>>[]) {
        final periodId = (period['id'] as num).toInt();
        if (period['delete'] == true) {
          await tx.update('cloud_periods', {'start_datetime': start.toIso8601String(),
            'end_datetime': start.toIso8601String(), 'minutes': 0}, where: 'id=?', whereArgs: [periodId]);
        } else {
          await tx.update('cloud_periods', {
            'start_datetime': period['start_datetime'],
            'end_datetime': period['end_datetime'],
            'minutes': period['minutes'],
          }, where: 'id=?', whereArgs: [periodId]);
        }
      }

      // Keep original stock movements and append signed, linked reversals.
      final oldDieselMoves = await tx.query('diesel_movements',
        where: 'irrigation_id=?', whereArgs: [id], orderBy: 'id');
      await _reverseIrrigationDieselTx(tx, id, userId, 'تعديل السقاية');
      if ((type == 'diesel' || hybridDiesel) && result.dieselLiters > 0) {
        if (partyType == 'beneficiary' && shortageLiters > 0) {
          await tx.insert('diesel_movements', {
            'station_id': old['station_id'],
            'beneficiary_id': beneficiaryId, 'irrigation_id': id,
            'kind': 'advance', 'liters': shortageLiters,
            'unit_price': 0, 'amount': 0,
            'date': start.toIso8601String(), 'created_by': userId,
            'notes': 'سلفة ديزل عينية بعد تعديل السقاية (لترات فقط)',
          });
        }
        await tx.insert('diesel_movements', {
          'station_id': old['station_id'],
          'beneficiary_id': beneficiaryId, 'irrigation_id': id,
          'kind': 'consumption', 'liters': result.dieselLiters,
          'unit_price': 0, 'amount': 0,
          'date': start.toIso8601String(), 'created_by': userId,
          'notes': 'استهلاك ديزل عيني بعد التعديل (لترات فقط)',
        });
      }
      // Capture the persisted post-recalculation state, not the planning list:
      // this makes deleted/updated/inserted records reviewable from the audit log.
      final newCloudPeriods = await tx.query('cloud_periods',
        where: 'irrigation_id=?', whereArgs: [id], orderBy: 'start_datetime,id');
      final newDieselMoves = await tx.query('diesel_movements',
        where: 'irrigation_id=?', whereArgs: [id], orderBy: 'id');
      Map<int, Map<String, Object?>> indexById(List<Map<String, Object?>> rows) => {
        for (final row in rows)
          if (row['id'] is num) (row['id'] as num).toInt(): row,
      };
      final oldCloudById = indexById(oldCloudPeriods);
      final newCloudById = indexById(newCloudPeriods);
      final oldDieselById = indexById(oldDieselMoves);
      final newDieselById = indexById(newDieselMoves);
      final cloudChanges = <Map<String, Object?>>[
        for (final before in oldCloudPeriods)
          {
            'action': newCloudById.containsKey((before['id'] as num).toInt())
                ? (newCloudById[(before['id'] as num).toInt()].toString() == before.toString()
                    ? 'retained' : 'updated')
                : 'deleted',
            'id': before['id'],
            'old': before,
            if (newCloudById.containsKey((before['id'] as num).toInt()))
              'new': newCloudById[(before['id'] as num).toInt()],
          },
        for (final after in newCloudPeriods)
          if (!oldCloudById.containsKey((after['id'] as num).toInt()))
            {'action': 'inserted', 'id': after['id'], 'new': after},
      ];
      final dieselChanges = <Map<String, Object?>>[
        for (final before in oldDieselMoves)
          {
            'action': newDieselById.containsKey((before['id'] as num).toInt())
                ? (newDieselById[(before['id'] as num).toInt()].toString() == before.toString()
                    ? 'retained' : 'updated')
                : 'deleted',
            'id': before['id'],
            'old': before,
            if (newDieselById.containsKey((before['id'] as num).toInt()))
              'new': newDieselById[(before['id'] as num).toInt()],
          },
        for (final after in newDieselMoves)
          if (!oldDieselById.containsKey((after['id'] as num).toInt()))
            {'action': 'inserted', 'id': after['id'], 'new': after},
      ];
      if (oldCloudPeriods.isNotEmpty || oldDieselMoves.isNotEmpty ||
          newCloudPeriods.isNotEmpty || newDieselMoves.isNotEmpty) {
        await database.auditTx(tx, userId: userId, operation: 'update',
          table: 'irrigation_related_movements', recordId: id,
          oldValues: {
            'cloud_periods': oldCloudPeriods,
            'diesel_movements': oldDieselMoves,
          },
          newValues: {
            'cloud_periods': newCloudPeriods,
            'diesel_movements': newDieselMoves,
            'cloud_period_changes': cloudChanges,
            'diesel_movement_changes': dieselChanges,
            'diesel_liters': result.dieselLiters,
            'diesel_shortage_liters': shortageLiters,
            'diesel_amount': result.dieselAmount,
          },
          reason: 'إعادة احتساب الحركات التابعة للسقاية؛ يتضمن السجل حالة كل حركة (محتفظ بها/معدلة/محذوفة/مضافة) والقيم قبل وبعد');
      }

      // Recreate wage accruals and partner allocations from the edited amount.
      var totalWorkerEntitlement = 0;
      final wageWorkers = await tx.query('workers',
        columns: ['id'],
        where: "station_id=? AND active=1 AND pay_type IN ('hourly', 'percentage')",
        whereArgs: [(old['station_id'] as num).toInt()], orderBy: 'id');
      for (final wageWorker in wageWorkers) {
        totalWorkerEntitlement += await _accrueWorkerIrrigationTx(
          tx, workerId: (wageWorker['id'] as num).toInt(), irrigationId: id,
          amount: editedWorkBase, hours: result.chargeableMinutes / 60.0,
          date: start, userId: userId);
      }
      if (partyType == 'worker') {
        await tx.insert('worker_transactions', {
          'worker_id': workerId, 'date': start.toIso8601String(), 'type': 'irrigation',
          'amount': editedTotal, 'reference_type': 'irrigation', 'reference_id': id,
          'notes': 'خصم قيمة سقاية من حساب العامل', 'created_by': userId,
        });
      } else if (partyType == 'partner') {
        await tx.insert('partner_transactions', {
          'partner_id': partnerId, 'date': start.toIso8601String(), 'type': 'irrigation',
          'amount': editedTotal, 'ownership_snapshot': null,
          'reference_type': 'irrigation', 'reference_id': id,
          'notes': 'خصم قيمة سقاية من حساب الشريك', 'created_by': userId,
        });
      }
      final partnerPool = (editedWorkBase - totalWorkerEntitlement).clamp(0, editedWorkBase).toInt();
      if (partnerPool > 0) {
        await _accruePartnersFromIrrigationTx(tx,
          irrigationId: id, stationId: (old['station_id'] as num).toInt(),
          amount: partnerPool, date: start, userId: userId);
      }
      await database.auditTx(tx, userId: userId, operation: 'update',
        table: 'irrigations', recordId: id, oldValues: old,
        newValues: values, reason: 'تعديل وقت ومبالغ السقاية وإعادة ترحيل قيودها واستحقاقاتها');
      return editedTotal;
    }, captureSyncTables: const {'irrigations'});
  }

  Future<void> cancelIrrigation(int id, int userId, String reason, {Future<void> Function(Transaction tx)? beforeChange}) async {
    if (reason.trim().isEmpty) throw ArgumentError('سبب إلغاء السقاية مطلوب');
    await database.transaction((tx) async {
      if (beforeChange != null) await beforeChange(tx);
      final rows = await tx.query(
        'irrigations',
        where: 'id=?',
        whereArgs: [id],
        limit: 1,
      );
      if (rows.isEmpty || rows.first['status'] == 'cancelled') {
        throw StateError('السقاية غير موجودة أو ملغاة مسبقًا');
      }
      final old = rows.first;
      final cancelledAt = AppClock.now().toIso8601String();
      await _assertPeriodRangeOpen(tx, DateTime.parse('${old['start_datetime']}'), DateTime.parse('${old['end_datetime']}'), stationId: (old['station_id'] as num).toInt());
      await _assertPeriodOpen(tx, AppClock.now(), stationId: (old['station_id'] as num).toInt());
      await tx.update(
        'irrigations',
        {
          'status': 'cancelled',
          'cancel_reason': reason.trim(),
          'cancelled_at': cancelledAt,
          'notes': '${old['notes'] ?? ''}\nإلغاء: $reason',
          'updated_at': cancelledAt,
        },
        where: 'id=?',
        whereArgs: [id],
      );
      // 1) عكس الدفعات المرتبطة (إن وُجدت). يُسمح برصيد صندوق سالب
      final pays = await tx.query(
        'payments',
        where: "(irrigation_id=? OR (irrigation_id IS NULL AND reference_number=?)) AND status='posted'",
        whereArgs: [id, 'IRR-$id'],
      );
      for (final pay in pays) {
        await _cancelPaymentRowTx(tx, pay, reason: reason, userId: userId);
      }
      // 2) قيود عكسية لباقي قيود السقاية (الاستحقاق، وقيود الدفعات القديمة المربوطة بالسقاية)
      await _reverseEntriesTx(
        tx,
        referenceType: 'irrigation',
        referenceId: id,
        reason: reason,
        userId: userId,
      );
      await _reverseIrrigationDieselTx(tx, id, userId, reason);
      // 4) عكس كل استحقاقات الأطراف المرتبطة بالسقاية (العامل والشركاء).
      // لا نحذف الحركة الأصلية حتى يبقى كشف الحساب قابلاً للتدقيق.
      final workerAccruals = await tx.query(
        'worker_transactions',
        where: "reference_type='irrigation' AND reference_id=? AND type='irrigation' AND NOT EXISTS (SELECT 1 FROM worker_transactions rev WHERE rev.reference_type='irrigation_edit' AND rev.reference_id=worker_transactions.id AND rev.type='irrigation_reversal')",
        whereArgs: [id],
      );
      for (final item in workerAccruals) {
        await _reverseEntriesTx(
          tx,
          referenceType: 'worker',
          referenceId: (item['id'] as num).toInt(),
          reason: reason,
          userId: userId,
        );
        final originalNotes = '${item['notes'] ?? ''}';
        final reversesPersonalIrrigation = originalNotes.startsWith('خصم قيمة سقاية');
        await tx.insert('worker_transactions', {
          'worker_id': item['worker_id'],
          'date': AppClock.now().toIso8601String(),
          'type': 'irrigation_reversal',
          'amount': (item['amount'] as num).round(),
          'reference_type': 'irrigation_cancel',
          'reference_id': id,
          'notes': reversesPersonalIrrigation
              ? 'عكس سقاية العامل من السقاية رقم $id: $reason'
              : 'عكس استحقاق العامل من السقاية رقم $id: $reason',
          'created_by': userId,
        });
      }
      final directPartnerIrrigations = await tx.query(
        'partner_transactions',
        where: "reference_type='irrigation' AND reference_id=? AND type='irrigation' AND NOT EXISTS (SELECT 1 FROM partner_transactions rev WHERE rev.reference_type='irrigation_edit' AND rev.reference_id=partner_transactions.id AND rev.type='irrigation_reversal')",
        whereArgs: [id],
      );
      for (final item in directPartnerIrrigations) {
        await tx.insert('partner_transactions', {
          'partner_id': item['partner_id'],
          'date': AppClock.now().toIso8601String(),
          'type': 'irrigation_reversal',
          'amount': (item['amount'] as num).round(),
          'reference_type': 'irrigation_cancel',
          'reference_id': id,
          'notes': 'عكس سقاية الشريك رقم $id: $reason',
          'created_by': userId,
        });
      }
      final partnerAccruals = await tx.query(
        'partner_transactions',
        where: "reference_type='irrigation_profit' AND reference_id=? AND type='share_accrual' AND NOT EXISTS (SELECT 1 FROM partner_transactions rev WHERE rev.reference_type='irrigation_edit' AND rev.reference_id=partner_transactions.id AND rev.type='irrigation_reversal')",
        whereArgs: [id],
      );
      for (final item in partnerAccruals) {
        final accrualId = (item['id'] as num).toInt();
        await _reverseEntriesTx(
          tx,
          referenceType: 'partner',
          referenceId: accrualId,
          reason: reason,
          userId: userId,
        );
        // إذا سُوّي فائض هذه الحصة عند توزيع أرباح الفترة، نعكس التسوية أيضًا
        // حتى لا يبقى خصم من حساب الشريك بعد إلغاء السقاية الأصلية.
        final adjustments = await tx.query(
          'partner_transactions',
          where: "reference_type='partner_profit_adjustment' AND reference_id=? AND type='share_adjustment' AND NOT EXISTS (SELECT 1 FROM partner_transactions rev WHERE rev.reference_type='partner_profit_adjustment_cancel' AND rev.reference_id=partner_transactions.id)",
          whereArgs: [accrualId],
        );
        for (final adjustment in adjustments) {
          final adjustmentId = (adjustment['id'] as num).toInt();
          await _reverseEntriesTx(
            tx,
            referenceType: 'partner_profit_adjustment',
            referenceId: adjustmentId,
            reason: 'إلغاء السقاية الأصلية: $reason',
            userId: userId,
          );
          await tx.insert('partner_transactions', {
            'partner_id': item['partner_id'],
            'date': AppClock.now().toIso8601String(),
            'type': 'share_adjustment_reversal',
            'amount': (adjustment['amount'] as num).round(),
            'reference_type': 'partner_profit_adjustment_cancel',
            'reference_id': adjustmentId,
            'notes': 'عكس تسوية حصة الشريك بسبب إلغاء السقاية رقم $id',
            'created_by': userId,
          });
        }
        await tx.insert('partner_transactions', {
          'partner_id': item['partner_id'],
          'date': AppClock.now().toIso8601String(),
          'type': 'irrigation_reversal',
          'amount': (item['amount'] as num).round(),
          'reference_type': 'irrigation_cancel',
          'reference_id': id,
          'notes': 'عكس نصيب الشريك من السقاية رقم $id: $reason',
          'created_by': userId,
        });
      }
      // Daily expenses conditioned on an irrigation are reversed only when
      // this was the last active irrigation for that station/day. If another
      // irrigation remains, move the causal link instead of cancelling costs.
      final irrigationDay = DateTime.parse('${old['start_datetime']}');
      final irrigationDayText =
          irrigationDay.toIso8601String().substring(0, 10);
      // Resolve by station/day identity as well as the causal pointer:
      // the pointer can be reassigned when same-day irrigations change.
      final linkedDailyExpenses = await tx.query(
        'expenses',
        where: "station_id=? AND accrual_date=? AND accrual_rule_snapshot='if_irrigation' AND status='posted'",
        whereArgs: [old['station_id'], irrigationDayText],
      );
      for (final expense in linkedDailyExpenses) {
        final dayStart = DateTime(
          irrigationDay.year, irrigationDay.month, irrigationDay.day,
        ).toIso8601String();
        final nextDay = DateTime(
          irrigationDay.year, irrigationDay.month, irrigationDay.day + 1,
        ).toIso8601String();
        final remainingIrrigations = await tx.query(
          'irrigations',
          columns: ['id'],
          where: "station_id=? AND id!=? AND status!='cancelled' AND start_datetime>=? AND start_datetime<?",
          whereArgs: [old['station_id'], id, dayStart, nextDay],
          orderBy: 'start_datetime DESC,id DESC',
          limit: 1,
        );
        final expenseId = (expense['id'] as num).toInt();
        if (remainingIrrigations.isNotEmpty) {
          await tx.update('expenses', {
            'accrual_irrigation_id': remainingIrrigations.first['id'],
          }, where: 'id=?', whereArgs: [expenseId]);
          continue;
        }
        await _assertPeriodOpen(tx, DateTime.parse('${expense['date']}'),
          stationId: (expense['station_id'] as num).toInt());
        await tx.update('expenses', {
          'status': 'cancelled',
          'cancel_reason': 'إلغاء آخر سقاية في يوم الاستحقاق: $reason',
          'cancelled_at': cancelledAt,
          'notes': '${expense['notes'] ?? ''}\nإلغاء تلقائي بسبب إلغاء السقاية: $reason',
        }, where: 'id=? AND status=?', whereArgs: [expenseId, 'posted']);
        final expenseCashbox = (expense['cashbox_id'] as num?)?.toInt();
        if (expenseCashbox != null) {
          await tx.rawUpdate(
            'UPDATE cashboxes SET current_balance=current_balance+? WHERE id=?',
            [(expense['amount'] as num).round(), expenseCashbox],
          );
        }
        await _reverseEntriesTx(
          tx, referenceType: 'expense', referenceId: expenseId,
          reason: 'إلغاء آخر سقاية في يوم الاستحقاق: $reason', userId: userId,
        );
        // Keep the category/day idempotency marker after reversal. A cancelled
        // daily accrual must not be recreated repeatedly on the same day.
        await database.auditTx(
          tx, userId: userId, operation: 'cancel',
          table: 'expenses', recordId: expenseId,
          oldValues: expense, reason: 'إلغاء تلقائي بسبب إلغاء السقاية: $reason',
        );
      }
      await database.auditTx(
        tx,
        userId: userId,
        operation: 'cancel',
        table: 'irrigations',
        recordId: id,
        oldValues: old,
        reason: reason,
      );
    }, captureSyncTables: const {'irrigations','expenses'});
  }

  /// يلغي دفعة واحدة داخل معاملة قائمة: يغيّر حالتها، يعدّل رصيد الصندوق (ويُسمح بالسالب)،
  /// يعكس قيدها المحاسبي، ويضيف حركة عكسية لحساب العامل/الشريك.
  Future<void> _cancelPaymentRowTx(
    Transaction tx,
    Map<String, Object?> pay, {
    required String reason,
    int? userId,
  }) async {
    final payId = (pay['id'] as num).toInt();
    // حارس إضافي داخل المعاملة: لا نسمح بعكس الدفعة إذا لم تعد مرحّلة.
    // يمنع تكرار تعديل الصندوق أو إنشاء حركة عكسية للطرف عند استدعاء المساعد
    // من مسار آخر أو تمرير سجل قديم.
    final currentPayment = await tx.query(
      'payments',
      columns: ['status'],
      where: 'id=?',
      whereArgs: [payId],
      limit: 1,
    );
    if (currentPayment.isEmpty || currentPayment.first['status'] != 'posted') {
      throw StateError('الدفعة غير موجودة أو عُكست مسبقًا');
    }
    final amount = (pay['amount'] as num).round();
    final cashboxId = (pay['cashbox_id'] as num).toInt();
    final incoming = pay['beneficiary_id'] != null;
    await tx.update(
      'payments',
      {
        'status': 'cancelled',
        'cancel_reason': reason.trim(),
        'cancelled_at': AppClock.now().toIso8601String(),
        'notes': '${pay['notes'] ?? ''}\nإلغاء: $reason',
      },
      where: 'id=?',
      whereArgs: [payId],
    );
    if (incoming) {
      // عكس القبض يُخرج المبلغ من الصندوق؛ يُسمح بالرصيد السالب حسب سياسة الصراف.
      await tx.rawUpdate(
        'UPDATE cashboxes SET current_balance=current_balance-? WHERE id=?',
        [amount, cashboxId],
      );
    } else {
      await tx.rawUpdate(
        'UPDATE cashboxes SET current_balance=current_balance+? WHERE id=?',
        [amount, cashboxId],
      );
    }
    // القيد: الحديث مرتبط بالدفعة نفسها؛ القديم كان مرتبطًا بالسقاية بنفس وصف القيد.
    var n = await _reverseEntriesTx(
      tx,
      referenceType: 'payment',
      referenceId: payId,
      reason: reason,
      userId: userId,
    );
    final refNo = '${pay['reference_number'] ?? ''}';
    if (n == 0 && refNo.startsWith('IRR-')) {
      final irrId = int.tryParse(refNo.substring(4));
      if (irrId != null) {
        n = await _reverseEntriesTx(
          tx,
          referenceType: 'irrigation',
          referenceId: irrId,
          reason: reason,
          userId: userId,
          descriptionEquals: 'قبض من مستفيد رقم $payId',
        );
      }
    }
    if (refNo.startsWith('IRR-')) {
      final irrId = int.tryParse(refNo.substring(4));
      if (irrId != null) {
        await tx.rawUpdate(
          'UPDATE irrigations SET paid_amount=MAX(paid_amount-?,0) WHERE id=?',
          [amount, irrId],
        );
      }
    }
    final now = AppClock.now().toIso8601String();
    if (pay['worker_id'] != null) {
      await tx.insert('worker_transactions', {
        'worker_id': pay['worker_id'],
        'date': now,
        'type': 'payment_reversal',
        'amount': amount,
        'cashbox_id': cashboxId,
        'reference_type': 'payment_cancel',
        'reference_id': payId,
        'notes': 'إلغاء دفعة رقم $payId: $reason',
        'created_by': userId,
      });
    }
    if (pay['partner_id'] != null) {
      await tx.insert('partner_transactions', {
        'partner_id': pay['partner_id'],
        'date': now,
        'type': 'payment_reversal',
        'amount': amount,
        'reference_type': 'payment_cancel',
        'reference_id': payId,
        'notes': 'إلغاء دفعة رقم $payId: $reason',
        'created_by': userId,
      });
    }
    await database.auditTx(
      tx,
      userId: userId,
      operation: 'cancel',
      table: 'payments',
      recordId: payId,
      oldValues: pay,
      reason: reason,
    );
  }

  /// تعديل سند قبض/صرف بطريقة قابلة للتتبع: يُعكس السند السابق ويُنشأ البديل
  /// داخل المعاملة نفسها؛ عند أي فشل تُلغى العمليتان معًا.
  /// السندات المرتبطة بالسقايات تُعدّل من شاشة السقايات حتى لا ينفصل paid_amount.
  Future<int> replacePayment({
    required int id,
    required int userId,
    required String reason,
    int? beneficiaryId,
    int? partnerId,
    int? workerId,
    required int amount,
    required int paymentMethodId,
    required int cashboxId,
    String? referenceNumber,
    String? notes,
  }) async {
    if (reason.trim().isEmpty) throw ArgumentError('سبب تعديل السند مطلوب');
    final partyCount = [beneficiaryId, partnerId, workerId]
        .where((value) => value != null).length;
    if (partyCount != 1) throw ArgumentError('يجب تحديد طرف واحد فقط للسند');
    if (amount <= 0) throw ArgumentError('المبلغ يجب أن يكون أكبر من صفر');
    return database.transaction((tx) async {
      final rows = await tx.query('payments', where: 'id=?', whereArgs: [id], limit: 1);
      if (rows.isEmpty || rows.first['status'] != 'posted') {
        throw StateError('السند غير موجود أو ملغى مسبقًا');
      }
      final old = rows.first;
      final oldReference = '${old['reference_number'] ?? ''}';
      if (old['irrigation_id'] != null || oldReference.startsWith('IRR-')) {
        throw StateError('هذا السند مرتبط بسقاية؛ عدّل السقاية من شاشة فواتير السقايات حتى يبقى رصيدها صحيحًا.');
      }
      await _assertPeriodOpen(tx, DateTime.parse('${old['date']}'));
      await _assertPeriodOpen(tx, AppClock.now());
      if (old['currency']==null) throw StateError('عملة السند التاريخي غير مثبتة؛ يلزم مراجعة قبل الاستبدال');
      final newBox = (await tx.query('cashboxes',where:'id=?',whereArgs:[cashboxId])).single;
      final oldBox = (await tx.query('cashboxes',where:'id=?',whereArgs:[old['cashbox_id']])).single;
      if (newBox['currency'] != (old['currency'] ?? oldBox['currency'])) throw StateError('لا يسمح بتغيير عملة السند عند الاستبدال');
      await _cancelPaymentRowTx(tx, old,
        reason: 'تعديل السند: ${reason.trim()}', userId: userId);
      final replacementId = await _paymentInTx(
        tx, beneficiaryId: beneficiaryId, partnerId: partnerId, workerId: workerId,
        amount: amount, paymentMethodId: paymentMethodId, cashboxId: cashboxId,
        userId: userId, referenceNumber: referenceNumber, notes: notes,
        sendNotification: false, replacesPaymentId: id,
        paymentDate: DateTime.parse('${old['date']}'),
      );
      // Keep the party-specific subledgers in sync just as payWorker/payPartner do.
      if (workerId != null) {
        await tx.insert('worker_transactions', {
          'worker_id': workerId,
          'date': DateTime.parse('${old['date']}').toIso8601String(),
          'type': 'payment',
          'amount': amount,
          'cashbox_id': cashboxId,
          'reference_type': 'payment',
          'reference_id': replacementId,
          'notes': notes,
          'created_by': userId,
        });
      }
      if (partnerId != null) {
        await tx.insert('partner_transactions', {
          'partner_id': partnerId,
          'date': DateTime.parse('${old['date']}').toIso8601String(),
          'type': 'payment',
          'amount': amount,
          'reference_type': 'payment',
          'reference_id': replacementId,
          'notes': notes,
          'created_by': userId,
        });
      }
      final replacementRows = await tx.query('payments',
        where: 'id=?', whereArgs: [replacementId], limit: 1);
      await database.auditTx(tx, userId: userId, operation: 'replace',
        table: 'payments', recordId: replacementId,
        oldValues: {'replaced_payment_id': id, 'payment': old},
        newValues: {
          'replacement_payment_id': replacementId,
          'payment': replacementRows.isEmpty ? null : replacementRows.first,
        },
        reason: reason.trim());
      return replacementId;
    }, captureSyncTables: const {'payments'}, captureSyncRecordIds: {'payments':{id}});
  }

  Future<void> updatePaymentDetails({required int id, required int userId, String? referenceNumber, String? notes}) async {
    await database.transaction((tx) async {
      final rows=await tx.query('payments',where:'id=?',whereArgs:[id]);
      if(rows.length!=1 || rows.single['status']!='posted') throw StateError('السند غير موجود أو ملغى');
      final old=rows.single;
      if(old['irrigation_id']!=null && referenceNumber!=old['reference_number']) throw StateError('مرجع قبض السقاية ثابت');
      await _assertPeriodOpen(tx,DateTime.parse('${old['date']}'));
      await _assertPeriodOpen(tx,AppClock.now());
      final values={'reference_number':referenceNumber,'notes':notes,'updated_at':AppClock.now().toIso8601String()};
      await tx.update('payments',values,where:'id=?',whereArgs:[id]);
      await database.auditTx(tx,userId:userId,operation:'update',table:'payments',recordId:id,oldValues:old,newValues:values);
    },captureSyncTables:const {'payments'});
  }

  /// إلغاء دفعة (قبض من مستفيد أو دفع لعامل/شريك) مع عكس أثرها كاملًا.
  Future<void> cancelPayment(int id, int userId, String reason) async {
    if (reason.trim().isEmpty) throw ArgumentError('سبب إلغاء الدفعة مطلوب');
    await database.transaction((tx) async {
      final r = await tx.query(
        'payments',
        where: 'id=?',
        whereArgs: [id],
        limit: 1,
      );
      if (r.isEmpty || r.first['status'] != 'posted') {
        throw StateError('الدفعة غير موجودة أو ملغاة مسبقًا');
      }
      if (r.first['irrigation_id']==null && '${r.first['reference_number']??''}'.startsWith('IRR-')) throw StateError('ربط القبض القديم غير مثبت؛ يلزم مراجعة صريحة');
      await _assertPeriodOpen(tx, DateTime.parse('${r.first['date']}'));
      await _assertPeriodOpen(tx, AppClock.now());
      await _cancelPaymentRowTx(tx, r.first, reason: reason, userId: userId);
    }, captureSyncTables: const {'payments'});
  }

  /// إلغاء حركة ديزل يدوية (شراء/تسليم/سلفة/استهلاك/تصحيح): تُعكس قيودها ويُردّ أثرها على
  /// الصندوق، ثم تُحذف الحركة وتُحفظ قيمها في سجل التدقيق. حركات السقاية لا تُلغى من هنا
  /// بل بإلغاء السقاية نفسها. يُمنع الإلغاء إن كان سيجعل مخزون المحطة سالبًا.
  Future<void> cancelDieselMovement(int id, int userId, String reason) async {
    if (reason.trim().isEmpty) throw ArgumentError('سبب الإلغاء مطلوب');
    await database.transaction((tx) async {
      final r = await tx.query(
        'diesel_movements',
        where: 'id=?',
        whereArgs: [id],
        limit: 1,
      );
      if (r.isEmpty) throw StateError('حركة الديزل غير موجودة');
      final m = r.first;
      if (m['irrigation_id'] != null) {
        throw StateError('هذه الحركة مرتبطة بسقاية؛ تُلغى بإلغاء السقاية');
      }
      await _assertPeriodOpen(tx, DateTime.parse('${m['date']}'),
          stationId: (m['station_id'] as num?)?.toInt());
      final kind = '${m['kind']}';
      if (m['party_receipt'] == 1) {
        await _assertPeriodOpen(tx, AppClock.now(), stationId: m['station_id'] as int);
        await DieselDeliveryService(database).cancelOn(tx, m, userId, reason);
        return;
      }
      final liters = (m['liters'] as num).toDouble();
      // أثر الحركة على مخزون المحطة، وبعد إلغائها يجب ألا يصبح سالبًا.
      final delta = switch (kind) {
        'receipt' => liters,
        'opening_balance' || 'correction' =>
          m['beneficiary_id'] == null ? liters : 0.0,
        'delivery' || 'consumption' => -liters,
        'advance' => m['irrigation_id'] == null ? -liters : 0.0,
        _ => 0.0,
      };
      final stationId = (m['station_id'] as num?)?.toInt();
      if (stationId == null) {
        throw StateError('ملكية محطة حركة الديزل غير محددة؛ يلزم تدقيق السجل قبل الإلغاء');
      }
      final st = await tx.rawQuery(_stationDieselStockSql, [stationId]);
      final stock = (st.first['stock'] as num?)?.toDouble() ?? 0;
      if (delta > 0 && stock - delta < -0.0005) {
        throw StateError('لا يمكن الإلغاء: سيصبح مخزون الديزل سالبًا');
      }
      final refType = switch (kind) {
        'receipt' => 'diesel_receipt',
        'consumption' => 'diesel_consumption',
        'delivery' => 'diesel',
        'advance' => 'diesel_advance',
        'correction' => 'diesel_correction',
        'opening_balance' => 'diesel_opening_balance',
        _ => null,
      };
      if (refType != null) {
        await _reverseEntriesTx(
          tx,
          referenceType: refType,
          referenceId: id,
          reason: reason,
          userId: userId,
        );
      }
      final cb = (m['cashbox_id'] as num?)?.toInt();
      if (kind == 'receipt' && cb != null) {
        await tx.rawUpdate(
          'UPDATE cashboxes SET current_balance=current_balance+? WHERE id=?',
          [(m['amount'] as num).round(), cb],
        );
      }
      await tx.delete('diesel_movements', where: 'id=?', whereArgs: [id]);
      await database.auditTx(
        tx,
        userId: userId,
        operation: 'cancel',
        table: 'diesel_movements',
        recordId: id,
        oldValues: m,
        reason: reason,
      );
    });
  }

  /// تعديل ملاحظات حركة ديزل فقط؛ الكمية والسعر والنوع تُصحَّح بإلغاء الحركة وإعادة إدخالها
  /// حتى لا يتباعد المخزون والقيود عن بعضهما.
  Future<void> updateDieselNotes(int id, String notes, int? userId) async {
    final r = await database.query(
      'SELECT notes FROM diesel_movements WHERE id=?',
      args: [id],
    );
    if (r.isEmpty) throw StateError('حركة الديزل غير موجودة');
    await database.update('diesel_movements', {'notes': notes}, 'id=?', [id]);
    await database.audit(
      userId: userId,
      operation: 'update',
      table: 'diesel_movements',
      recordId: id,
      oldValues: {'notes': r.first['notes']},
      newValues: {'notes': notes},
    );
  }

  /// يضيف مديونية سابقة غير مسجلة للمستفيد كسند مستقل.
  /// القيد: مدين ذمم المستفيدين 1200 / دائن الأرصدة المرحلة 3100.
  /// لا ينشئ حركة صندوق أو إيراداً، ويظهر ضمن الرصيد الموحد وكشف الحساب.
  Future<int> addBeneficiaryDebt({
    required int beneficiaryId,
    required int amount,
    required DateTime date,
    required String notes,
    bool partyOwesStation = true,
    int? userId,
  }) async {
    if (amount <= 0) throw ArgumentError('قيمة المديونية يجب أن تكون أكبر من صفر');
    if (notes.trim().isEmpty) throw ArgumentError('بيان المديونية مطلوب');
    return database.transaction((tx) async {
      final stationId = await _selectedStationIdTx(tx);
      await _assertPeriodOpen(tx, date, stationId: stationId);
      final rows = await tx.query(
        'beneficiaries',
        columns: ['id', 'name', 'status', 'station_id'],
        where: "id=? AND station_id=? AND status='active'",
        whereArgs: [beneficiaryId, stationId],
        limit: 1,
      );
      if (rows.isEmpty) throw StateError('المستفيد غير موجود أو غير نشط');
      final now = AppClock.now().toIso8601String();
      final debtId = await tx.insert('beneficiary_manual_debts', {
        'beneficiary_id': beneficiaryId,
        'date': date.toIso8601String(),
        'amount': amount,
        'party_owes_station': partyOwesStation ? 1 : 0,
        'notes': notes.trim(),
        'status': 'posted',
        'created_by': userId,
        'created_at': now,
      });
      final receivable = await _accountIdTx(tx, '1200');
      final carried = await _accountIdTx(tx, '3100');
      final entryId = await _entry(
        tx,
        description: partyOwesStation
            ? 'مديونية سابقة على المستفيد: ${rows.first['name']}'
            : 'مستحقات سابقة للمستفيد: ${rows.first['name']}',
        referenceType: 'beneficiary_manual_debt',
        referenceId: debtId,
        date: date,
        stationId: stationId,
        userId: userId,
        lines: [
          {'account_id': receivable, 'beneficiary_id': beneficiaryId, 'debit': partyOwesStation ? amount : 0, 'credit': partyOwesStation ? 0 : amount, 'memo': notes.trim()},
          {'account_id': carried, 'debit': partyOwesStation ? 0 : amount, 'credit': partyOwesStation ? amount : 0, 'memo': 'مقابل رصيد سابق للمستفيد'},
        ],
      );
      await tx.update(
        'beneficiary_manual_debts',
        {'journal_entry_id': entryId},
        where: 'id=?',
        whereArgs: [debtId],
      );
      await database.auditTx(
        tx,
        userId: userId,
        operation: 'create',
        table: 'beneficiary_manual_debts',
        recordId: debtId,
        newValues: {
          'beneficiary_id': beneficiaryId,
          'amount': amount,
          'date': date.toIso8601String(),
          'notes': notes.trim(),
          'journal_entry_id': entryId,
          'party_owes_station': partyOwesStation,
        },
        reason: partyOwesStation
            ? 'مديونية سابقة مستحقة للمحطة، دون قبض نقدي أو إثبات إيراد جديد'
            : 'مستحقات سابقة للمستفيد على المحطة دون حركة نقدية',
      );
      return debtId;
    }, captureSyncTables: {'beneficiary_manual_debts'});
  }

  /// إضافة مديونية سابقة من مركز المدفوعات دون أي حركة صندوق.
  /// يدعم العامل والشريك والمستفيد اتجاهَي الرصيد وفق اختيار النموذج.
  Future<int> addPreviousPartyDebt({
    required String partyType,
    required int partyId,
    required int amount,
    required DateTime date,
    required String notes,
    bool partyOwesStation = true,
    int? userId,
  }) async {
    if (amount <= 0) throw ArgumentError('قيمة المديونية يجب أن تكون أكبر من صفر');
    if (notes.trim().isEmpty) throw ArgumentError('بيان المديونية مطلوب');
    if (partyType == 'beneficiary') {
      return addBeneficiaryDebt(
        beneficiaryId: partyId,
        amount: amount,
        date: date,
        notes: notes,
        partyOwesStation: partyOwesStation,
        userId: userId,
      );
    }
    if (partyType != 'worker' && partyType != 'partner') {
      throw ArgumentError('نوع الطرف غير صالح لإضافة المديونية');
    }
    final isWorker = partyType == 'worker';
    final transactionTable = isWorker ? 'worker_transactions' : 'partner_transactions';
    return database.transaction((tx) async {
      final stationId = await _selectedStationIdTx(tx);
      await _assertPeriodOpen(tx, date, stationId: stationId);
      final table = isWorker ? 'workers' : 'partners';
      final partyRows = await tx.query(
        table,
        columns: ['id', 'name', 'station_id', 'active'],
        where: 'id=? AND station_id=?',
        whereArgs: [partyId, stationId],
        limit: 1,
      );
      if (partyRows.isEmpty ||
          (partyRows.first['active'] != null &&
              (partyRows.first['active'] as num).toInt() != 1)) {
        throw StateError('الطرف المحدد غير موجود أو لا يتبع محطة العمل الحالية');
      }
      final name = '${partyRows.first['name'] ?? ''}';
      final partyAccount = isWorker
          ? await _workerAccountIdTx(tx, partyId)
          : await _partnerAccountIdTx(tx, partyId);
      final openingEquity = await _accountIdTx(tx, '3000');
      final partyPayable = !partyOwesStation;
      final partyLabel = isWorker ? 'العامل' : 'الشريك';
      final entryId = await _entry(
        tx,
        description: partyPayable
            ? 'مستحقات سابقة لـ$partyLabel $name'
            : 'مديونية سابقة على $partyLabel $name',
        referenceType: isWorker ? 'worker_opening' : 'partner_opening',
        referenceId: partyId,
        date: date,
        stationId: stationId,
        userId: userId,
        lines: [
          {
            'account_id': partyAccount,
            if (isWorker) 'worker_id': partyId else 'partner_id': partyId,
            'debit': partyPayable ? 0 : amount,
            'credit': partyPayable ? amount : 0,
            'memo': notes.trim(),
          },
          {
            'account_id': openingEquity,
            'debit': partyPayable ? amount : 0,
            'credit': partyPayable ? 0 : amount,
            'memo': partyPayable
                ? 'مقابل مستحقات سابقة للطرف'
                : 'مقابل مديونية سابقة على الطرف',
          },
        ],
      );
      if (isWorker) {
        await tx.insert('worker_transactions', {
          'worker_id': partyId,
          'station_id': stationId,
          'date': date.toIso8601String(),
          'type': partyPayable ? 'opening_balance' : 'previous_receivable',
          'hours': 0,
          'rate_snapshot': 0,
          'percentage_snapshot': 0,
          'amount': amount,
          'reference_type': 'previous_debt',
          'reference_id': entryId,
          'notes': notes.trim(),
          'created_by': userId,
        });
      } else {
        await tx.insert('partner_transactions', {
          'partner_id': partyId,
          'station_id': stationId,
          'date': date.toIso8601String(),
          'type': partyPayable ? 'opening_balance' : 'previous_receivable',
          'amount': amount,
          'ownership_snapshot': null,
          'reference_type': 'previous_debt',
          'reference_id': entryId,
          'notes': notes.trim(),
          'created_by': userId,
        });
      }
      await database.auditTx(
        tx,
        userId: userId,
        operation: 'create',
        table: 'journal_entries',
        recordId: entryId,
        newValues: {
          'party_type': partyType,
          'party_id': partyId,
          'amount': amount,
          'date': date.toIso8601String(),
          'notes': notes.trim(),
          'balance_direction': partyPayable
              ? (isWorker ? 'station_owes_worker' : 'station_owes_partner')
              : 'party_owes_station',
          'reference_type': isWorker ? 'worker_opening' : 'partner_opening',
        },
        reason: partyPayable
            ? 'إثبات مستحقات سابقة للطرف دون حركة نقدية'
            : 'إضافة مديونية سابقة على الطرف دون حركة نقدية',
      );
      return entryId;
    }, captureSyncTables: {transactionTable});
  }


  /// Corrects the beneficiary debt with an audited reversal and a fresh
  /// posting in ONE transaction. The original journal remains immutable.
  Future<void> reviseBeneficiaryDebt({
    required int debtId,
    required int amount,
    required String notes,
    int? userId,
  }) async {
    if (amount <= 0) throw ArgumentError('قيمة المديونية يجب أن تكون أكبر من صفر');
    if (notes.trim().isEmpty) throw ArgumentError('بيان المديونية مطلوب');
    await database.transaction((tx) async {
      final station = await _selectedStationIdTx(tx);
      final now = AppClock.now();
      await _assertPeriodOpen(tx, now, stationId: station);
      final rows = await tx.rawQuery(
        """SELECT md.*,b.name FROM beneficiary_manual_debts md
           JOIN beneficiaries b ON b.id=md.beneficiary_id
           WHERE md.id=? AND b.station_id=? AND md.status='posted' LIMIT 1""",
        [debtId, station],
      );
      if (rows.isEmpty) throw StateError('المديونية غير موجودة أو ملغاة');
      final original = rows.single;
      final oldAmount = (original['amount'] as num).toInt();
      final oldNotes = '${original['notes'] ?? ''}';
      final partyOwesStation = (original['party_owes_station'] as num?)?.toInt() != 0;
      if (oldAmount == amount && oldNotes == notes.trim()) {
        throw StateError('لم تتغير بيانات المديونية');
      }
      final originalJournal = (original['journal_entry_id'] as num?)?.toInt();
      if (originalJournal == null) throw StateError('القيد المحاسبي للمديونية مفقود');
      final journal = await tx.query('journal_entries',
        where: 'id=? AND station_id=? AND reference_type=? AND reference_id=? AND status=?',
        whereArgs: [originalJournal, station, 'beneficiary_manual_debt', debtId, 'posted'],
        limit: 1);
      if (journal.isEmpty) throw StateError('القيد المحاسبي غير مرتبط بالمديونية');
      if ((await tx.query('journal_entries',
        where: 'reference_type=? AND reference_id=?',
        whereArgs: ['reversal', originalJournal],limit: 1)).isNotEmpty) {
        throw StateError('القيد سبق عكسه');
      }
      final lines = await tx.query('journal_lines',
        where: 'journal_entry_id=?',whereArgs: [originalJournal]);
      if (lines.length != 2 ||
          lines.fold<int>(0,(n,l)=>n+(l['debit'] as num).toInt()) != oldAmount ||
          lines.fold<int>(0,(n,l)=>n+(l['credit'] as num).toInt()) != oldAmount) {
        throw StateError('القيد الأصلي غير متوازن');
      }
      await _entry(tx, description: 'عكس المديونية رقم $debtId بغرض التصحيح',
        referenceType: 'reversal', referenceId: originalJournal,
        stationId: station, userId: userId, date: now,
        lines: [
          for (final line in lines)
            {
              'account_id': line['account_id'],
              'beneficiary_id': line['beneficiary_id'],
              'worker_id': line['worker_id'],
              'partner_id': line['partner_id'],
              'debit': line['credit'],
              'credit': line['debit'],
              'memo': 'تصحيح: ${line['memo'] ?? ''}',
            },
        ]);
      final receivable = await _accountIdTx(tx, '1200');
      final carried = await _accountIdTx(tx, '3100');
      final correctedJournal = await _entry(tx,
        description: 'مديونية مصححة للمستفيد: ${original['name']}',
        referenceType: 'beneficiary_manual_debt',referenceId: debtId,
        stationId: station,userId: userId,date: now,
        lines: [
          {'account_id': receivable, 'beneficiary_id': original['beneficiary_id'],
            'debit': partyOwesStation ? amount : 0, 'credit': partyOwesStation ? 0 : amount, 'memo': notes.trim()},
          {'account_id': carried, 'debit': partyOwesStation ? 0 : amount, 'credit': partyOwesStation ? amount : 0,
            'memo': 'مقابل تصحيح رصيد سابق'},
        ]);
      final changed = await tx.update('beneficiary_manual_debts',
        {'amount': amount,'notes': notes.trim(),'journal_entry_id': correctedJournal},
        where: 'id=? AND status=?',whereArgs: [debtId,'posted']);
      if (changed != 1) throw StateError('تعذر حفظ تصحيح المديونية');
      await database.auditTx(tx,userId: userId,operation: 'update',
        table: 'beneficiary_manual_debts',recordId: debtId,
        oldValues: original,
        newValues: {'amount': amount,'notes': notes.trim(),
          'journal_entry_id': correctedJournal},
        reason: 'تصحيح مديونية مستفيد بقيد عكسي وقيد بديل');
    }, captureSyncTables: {'beneficiary_manual_debts'});
  }

  /// Revises/cancels a worker or partner receivable. Only debts created by
  /// the new "previous_receivable" flow may be changed; old payable opening
  /// balances and all unrelated transactions remain untouched.
  Future<void> revisePreviousPartyDebt({
    required String partyType,
    required int transactionId,
    int? amount,
    String? notes,
    String? cancellationReason,
    int? userId,
  }) async {
    if (partyType != 'worker' && partyType != 'partner') {
      throw ArgumentError('نوع الطرف غير صالح');
    }
    final cancel = cancellationReason != null;
    if (cancel) {
      if (cancellationReason.trim().isEmpty) throw ArgumentError('سبب الإلغاء مطلوب');
    } else {
      if (amount == null || amount <= 0 || notes == null || notes.trim().isEmpty) {
        throw ArgumentError('المبلغ والبيان مطلوبان للتعديل');
      }
    }
    final isWorker = partyType == 'worker';
    final table = isWorker ? 'worker_transactions' : 'partner_transactions';
    final partyCol = isWorker ? 'worker_id' : 'partner_id';
    final reference = isWorker ? 'worker_opening' : 'partner_opening';
    await database.transaction((tx) async {
      final station = await _selectedStationIdTx(tx);
      final now = AppClock.now();
      await _assertPeriodOpen(tx, now, stationId: station);
      final found = await tx.rawQuery(
        'SELECT t.* FROM $table t JOIN ${isWorker ? 'workers' : 'partners'} p '
        'ON p.id=t.$partyCol AND p.station_id=t.station_id '
        "WHERE t.id=? AND t.station_id=? AND t.reference_type='previous_debt' "
        "AND t.type='previous_receivable' LIMIT 1",
        [transactionId, station]);
      if (found.isEmpty) throw StateError('المديونية غير موجودة أو معدلة/ملغاة مسبقاً');
      final original = found.single;
      final id = (original[partyCol] as num).toInt();
      final oldAmount = (original['amount'] as num).toInt();
      final oldNotes = '${original['notes'] ?? ''}';
      if (!cancel && oldAmount == amount && oldNotes == notes!.trim()) {
        throw StateError('لم تتغير بيانات المديونية');
      }
      final oldJournalId = (original['reference_id'] as num?)?.toInt();
      if (oldJournalId == null) throw StateError('قيد المديونية مفقود');
      final journal = await tx.query('journal_entries',
        where:'id=? AND station_id=? AND reference_type=? AND reference_id=? AND status=?',
        whereArgs:[oldJournalId,station,reference,id,'posted'],limit: 1);
      if (journal.isEmpty ||
          !'${journal.single['description']}'.startsWith('مديونية سابقة على ') &&
          !'${journal.single['description']}'.startsWith('مديونية مصححة على ')) {
        throw StateError('قيد المديونية الأصلي غير صالح');
      }
      if ((await tx.query('journal_entries',
        where:'reference_type=? AND reference_id=?',
        whereArgs:['reversal',oldJournalId],limit: 1)).isNotEmpty) {
        throw StateError('القيد سبق عكسه');
      }
      final lines = await tx.query('journal_lines',
        where:'journal_entry_id=?',whereArgs:[oldJournalId]);
      if (lines.length != 2 ||
          lines.fold<int>(0,(n,l)=>n+(l['debit'] as num).toInt())!=oldAmount ||
          lines.fold<int>(0,(n,l)=>n+(l['credit'] as num).toInt())!=oldAmount) {
        throw StateError('القيد غير متوازن أو لا يطابق المديونية');
      }
      await _entry(tx,description: cancel
          ? 'إلغاء مديونية سابقة على $partyType رقم $transactionId: ${cancellationReason.trim()}'
          : 'عكس مديونية سابقة على $partyType رقم $transactionId للتعديل',
        referenceType:'reversal',referenceId:oldJournalId,
        stationId:station,date:now,userId:userId,
        lines: [
          for(final line in lines)
            {
              'account_id':line['account_id'],
              'beneficiary_id':line['beneficiary_id'],
              'worker_id':line['worker_id'],
              'partner_id':line['partner_id'],
              'debit':line['credit'],'credit':line['debit'],
              'memo':'عكس: ${line['memo'] ?? ''}',
            },
        ]);
      if (cancel) {
        final cancellationNote = 'إلغاء مديونية: ${cancellationReason.trim()} | البيان الأصلي: $oldNotes';
        final changed = await tx.update(table,
          {'type':'previous_receivable_cancelled','notes':cancellationNote},
          where:"id=? AND type='previous_receivable'",whereArgs:[transactionId]);
        if (changed!=1) throw StateError('تعذر إلغاء المديونية');
      } else {
        final account = isWorker
            ? await _workerAccountIdTx(tx,id)
            : await _partnerAccountIdTx(tx,id);
        final equity = await _accountIdTx(tx,'3000');
        final newJournal = await _entry(tx,
          description:'مديونية مصححة على ${isWorker ? 'العامل' : 'الشريك'} رقم $id',
          referenceType:reference,referenceId:id,
          stationId:station,date:now,userId:userId,
          lines:[
            {'account_id':account,partyCol:id,'debit':amount!,'credit':0,'memo':notes!.trim()},
            {'account_id':equity,'debit':0,'credit':amount,'memo':'مقابل تصحيح المديونية'},
          ]);
        final changed = await tx.update(table,
          {'amount':amount,'notes':notes.trim(),'reference_id':newJournal},
          where:"id=? AND type='previous_receivable'",whereArgs:[transactionId]);
        if (changed!=1) throw StateError('تعذر حفظ تصحيح المديونية');
      }
      await database.auditTx(tx,userId:userId,operation:cancel?'cancel':'update',
        table:table,recordId:transactionId,oldValues:original,
        newValues:cancel
          ? {'type':'previous_receivable_cancelled','cancel_reason':cancellationReason}
          : {'amount':amount,'notes':notes},
        reason:cancel?'إلغاء مديونية على الطرف بقيد عكسي':'تصحيح مديونية على الطرف بقيد عكسي وقيد بديل');
    },captureSyncTables:{table});
  }

  /// يلغي سند مديونية سابقاً بعكس قيده مع إبقاء السند الأصلي للتدقيق.
  Future<void> cancelBeneficiaryDebt(
    int debtId,
    int? userId,
    String reason,
  ) async {
    if (reason.trim().isEmpty) throw ArgumentError('سبب الإلغاء مطلوب');
    await database.transaction((tx) async {
      final stationId = await _selectedStationIdTx(tx);
      final rows = await tx.rawQuery(
        """SELECT md.* FROM beneficiary_manual_debts md
           JOIN beneficiaries b ON b.id=md.beneficiary_id
           WHERE md.id=? AND b.station_id=? AND md.status='posted' LIMIT 1""",
        [debtId, stationId],
      );
      if (rows.isEmpty) throw StateError('سند المديونية غير موجود أو ملغى مسبقاً');
      final debt = rows.first;
      await _assertPeriodOpen(tx, AppClock.now(), stationId: stationId);
      final reversed = await _reverseEntriesTx(
        tx,
        referenceType: 'beneficiary_manual_debt',
        referenceId: debtId,
        reason: reason.trim(),
        userId: userId,
      );
      if (reversed == 0) throw StateError('لم يُعثر على قيد أصلي قابل للعكس');
      await tx.update(
        'beneficiary_manual_debts',
        {
          'status': 'cancelled',
          'cancelled_at': AppClock.now().toIso8601String(),
          'cancel_reason': reason.trim(),
        },
        where: 'id=? AND status=?',
        whereArgs: [debtId, 'posted'],
      );
      await database.auditTx(
        tx,
        userId: userId,
        operation: 'cancel',
        table: 'beneficiary_manual_debts',
        recordId: debtId,
        oldValues: debt,
        newValues: {'status': 'cancelled'},
        reason: reason.trim(),
      );
    }, captureSyncTables: {'beneficiary_manual_debts'});
  }

  /// يقيّد الفرق بين الأرصدة الافتتاحية/المرحَّلة القديمة والجديدة للمستفيد في الأستاذ:
  /// موجب (عليه) = مدين ذمم المستفيدين / دائن 3000 (أو 3100 للمرحَّل)، والسالب بالعكس.
  /// يُستدعى عند الإنشاء (القديم = 0) وعند التعديل، فلا يتغير رصيد المستفيد دون قيد.
  Future<void> postBeneficiaryBalanceDeltaTx(
    Transaction tx,
    int beneficiaryId,
    String name, {
    int oldOpening = 0,
    required int newOpening,
    int oldCarried = 0,
    required int newCarried,
    int? userId,
  }) async {
    final specs = [
      ('beneficiary_opening', newOpening - oldOpening, '3000', 'تعديل رصيد افتتاحي للمستفيد'),
      ('beneficiary_carried', newCarried - oldCarried, '3100', 'تعديل رصيد مرحَّل للمستفيد'),
    ];
    for (final spec in specs) {
      final delta = spec.$2;
      if (delta == 0) continue;
      await _assertPeriodOpen(tx, AppClock.now());
      final ar = await _accountIdTx(tx, '1200');
      final eq = await _accountIdTx(tx, spec.$3);
      final owes = delta > 0;
      final abs = delta.abs();
      await _entry(
        tx,
        description: '${spec.$4} $name',
        referenceType: spec.$1,
        referenceId: beneficiaryId,
        lines: [
          {
            'account_id': ar,
            'beneficiary_id': beneficiaryId,
            'debit': owes ? abs : 0,
            'credit': owes ? 0 : abs,
          },
          {
            'account_id': eq,
            'debit': owes ? 0 : abs,
            'credit': owes ? abs : 0,
          },
        ],
        userId: userId,
      );
    }
  }

  /// جداول النسخة المحمولة (JSON) مرتّبة بحيث تسبق الجداولُ الأمُّ جداولَها التابعة
  /// (تُدرج بهذا الترتيب وتُحذف بعكسه، فلا تنتهك المفاتيح الأجنبية).
  static const List<String> portableTables = [
    // app_users is referenced by audit/creator columns in multiple tables.
    // Keep it first so insertion creates parents first and reverse deletion
    // removes every dependent row before deleting its user.
    'app_users',
    'stations',
    'pumps',
    'beneficiaries',
    'partners',
    'workers',
    'queue_entries',
    'booking_requests',
    'irrigation_sessions',
    'irrigations',
    'cloud_periods',
    'diesel_movements',
    'payment_methods',
    'cashboxes',
    'cashbox_transfers',
    'payments',
    'expenses',
    'worker_transactions',
    'partner_transactions',
    'general_accounts',
    'general_account_transactions',
    'accounts',
    'journal_entries',
    'journal_lines',
    'audit_logs',
    'settings',
    'notifications',
    'backup_records',
    'sync_queue',
    'accountant_reconciliation_months',
    'cash_reconciliations',
    'period_closures',
    'beneficiary_auth_codes',
    'beneficiary_sessions',
    'beneficiary_manual_debts',
    'notification_templates',
  ];

  /// جداول أُضيفت للنسخة لاحقًا؛ قد لا توجد في ملفات JSON القديمة.
  static const List<String> optionalPortableTables = [
    'cloud_periods',
    'cash_reconciliations',
    'period_closures',
    'beneficiary_auth_codes',
    'beneficiary_sessions',
    'beneficiary_manual_debts',
    'notification_templates',
    'general_accounts',
    'general_account_transactions',
    'accountant_reconciliation_months',
  ];

  Future<String> exportStateJson() async {
    final d = await database.db;
    final out = <String, dynamic>{
      '_meta': {
        'format_version': 2,
        'exported_at': AppClock.now().toIso8601String(),
      },
    };
    for (final t in portableTables) {
      out[t] = await d.query(t);
    }
    return jsonEncode(out);
  }
}
