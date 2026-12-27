import '../../core/party_diesel_rate.dart';
import '../../domain/accounting/report_minute_pricing.dart';
import '../../services/solar_operating_hours.dart';
import 'dart:async';

import '../../api/api_client.dart';
import '../../core/app_clock.dart';
import '../../core/app_prefs.dart';
import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';
import '../local/database.dart';
import '../local/queue_rotation.dart';
import '../../domain/accounting/accounting_service.dart';
import '../../domain/maintenance/diesel_oil_service.dart';
import '../../domain/accounting/balance_sql.dart';
import '../../domain/accounting/calculations.dart';
import '../../services/sync_coordinator.dart';

class StationRepository {
  final AppDatabase db;
  late final AccountingService accounting;
  bool beneficiariesFromServer = false;
  bool get serverSessionActive => SyncCoordinator.instance.apiClient != null;

  StationRepository([AppDatabase? database])
    : db = database ?? AppDatabase.instance {
    accounting = AccountingService(db);
  }

  // يبني شرط البحث الجزئي باستخدام أسماء أعمدة ثابتة من داخل الشيفرة فقط.
  // القيم المدخلة تبقى معاملات SQL ولا تُدمج في نص الاستعلام.
  String _partialSearchClause(
    String search,
    List<String> columns,
    List<Object?> args,
  ) {
    final term = search.trim();
    if (term.isEmpty || columns.isEmpty) return '';
    args.addAll(List<Object?>.filled(columns.length, '%$term%'));
    return '(${columns.map((column) => "COALESCE($column,'') LIKE ?").join(' OR ')})';
  }

  // البحث الجزئي يحافظ على مطابقة أي جزء من الاسم والهاتف ورقم الجربة والموقع.
  // عند خلو النص نتجنب شروط LIKE المتعددة غير الضرورية.
  bool _matchesBeneficiary(Map<String, Object?> row, String term) {
    if (term.isEmpty) return true;
    final needle = term.toLowerCase();
    return ['name', 'phone', 'jerba_number', 'location'].any(
      (key) => '${row[key] ?? ''}'.toLowerCase().contains(needle),
    );
  }

  Future<List<Map<String, Object?>>> _localBeneficiaries(String term) async {
    final balance = BalanceSql.beneficiary('b');
    final args = <Object?>[];
    var where = "b.status='active'";
    if (term.isNotEmpty) {
      final pattern = '%$term%';
      where += " AND (b.name LIKE ? OR COALESCE(b.phone,'') LIKE ?"
          " OR COALESCE(b.jerba_number,'') LIKE ? OR COALESCE(b.location,'') LIKE ?)";
      args.addAll([pattern, pattern, pattern, pattern]);
    }
    return db.rawQuery(
      '''SELECT b.*, ($balance) balance,
        (SELECT MAX(date(COALESCE(NULLIF(i.date,''),i.start_datetime)))
         FROM irrigations i WHERE i.beneficiary_id=b.id
           AND i.station_id=b.station_id AND i.status!='cancelled') last_irrigation_date,
        (SELECT MAX(date(p.date)) FROM payments p
         WHERE p.beneficiary_id=b.id AND (p.station_id=b.station_id OR p.station_id IS NULL)
           AND p.status='posted' AND p.amount>0) last_cash_receipt_date
        FROM beneficiaries b WHERE $where ORDER BY b.name''',
      args,
    );
  }

  Future<List<Map<String, Object?>>> _cacheServerBeneficiaries(
    List<dynamic> records,
    String term,
  ) async {
    final database = await db.db;
    final remoteIds = <String>{};
    final results = <Map<String, Object?>>[];
    await database.transaction((tx) async {
      for (final item in records) {
        if (item is! Map) {
          throw StateError('استجابة المستفيدين من الخادم تحتوي سجلاً غير صالح.');
        }
        final remote = Map<String, Object?>.from(item);
        final globalId = '${remote['_global_id'] ?? ''}'.trim();
        if (globalId.isEmpty || !remoteIds.add(globalId)) {
          throw StateError('الخادم أعاد هوية عالمية مفقودة أو مكررة لمستفيد.');
        }
        final identity = await tx.query(
          'sync_global_identities',
          columns: ['local_id'],
          where: "table_name='beneficiaries' AND global_id=?",
          whereArgs: [globalId],
          limit: 1,
        );
        final now = DateTime.now().toUtc().toIso8601String();
        final values = <String, Object?>{
          for (final key in const [
            'name', 'phone', 'address', 'location', 'jerba_number', 'area',
            'is_needy', 'opening_balance', 'carried_balance',
            'opening_diesel_liters', 'notes', 'status', 'created_at', 'updated_at',
          ])
            if (remote.containsKey(key) && remote[key] != null) key: remote[key],
          if (remote.containsKey('diesel_liters_per_hour'))
            'diesel_liters_per_hour': remote['diesel_liters_per_hour'],
          'created_at': remote['created_at'] ?? now,
          'updated_at': remote['updated_at'] ?? now,
        };
        final int localId;
        var hasPendingLocalWrite = false;
        if (identity.isEmpty) {
          localId = await tx.insert('beneficiaries', {
            ...values,
            'status': values['status'] ?? 'active',
          });
          await tx.insert('sync_global_identities', {
            'table_name': 'beneficiaries',
            'local_id': localId,
            'global_id': globalId,
            'created_at': DateTime.now().toUtc().toIso8601String(),
          });
        } else {
          localId = (identity.single['local_id'] as num).toInt();
          final pending = await tx.query(
            'sync_queue',
            columns: ['id'],
            where: "table_name='beneficiaries' AND record_id=? AND status IN ('pending','sending','conflict')",
            whereArgs: [localId],
            limit: 1,
          );
          hasPendingLocalWrite = pending.isNotEmpty;
          if (!hasPendingLocalWrite) {
            await tx.update(
              'beneficiaries',
              values,
              where: 'id=?',
              whereArgs: [localId],
            );
          }
        }
        // Cache writes must not be re-captured as new business events.
        await tx.delete(
          'sync_change_log',
          where: "table_name='beneficiaries' AND record_id=?",
          whereArgs: [localId],
        );
        final localRows = await tx.query(
          'beneficiaries',
          where: 'id=?',
          whereArgs: [localId],
          limit: 1,
        );
        if (localRows.isEmpty) {
          throw StateError('تعذر تثبيت نسخة المستفيد المحلية.');
        }
        final localBalanceRows = hasPendingLocalWrite
            ? await tx.rawQuery(
                "SELECT ${BalanceSql.beneficiary('b')} AS balance FROM beneficiaries b WHERE b.id=?",
                [localId],
              )
            : const <Map<String, Object?>>[];
        final result = <String, Object?>{
          ...localRows.single,
          'id': localId,
          'balance': hasPendingLocalWrite
              ? (localBalanceRows.first['balance'] as num?)?.round() ?? 0
              : (remote['balance'] as num?)?.round() ?? 0,
          '_global_id': globalId,
          '_source': hasPendingLocalWrite ? 'local_pending' : 'server',
        };
        if (_matchesBeneficiary(result, term)) results.add(result);
      }

      // Preserve optimistic local creates that have not reached Shelf yet.
      final pendingRows = await tx.rawQuery("""
        SELECT b.*,g.global_id AS _global_id
        FROM beneficiaries b
        JOIN sync_global_identities g
          ON g.table_name='beneficiaries' AND g.local_id=b.id
        WHERE b.status='active'
          AND EXISTS (
            SELECT 1 FROM sync_queue q
            WHERE q.table_name='beneficiaries' AND q.record_id=b.id
              AND q.status IN ('pending','sending','conflict')
          )
      """);
      for (final row in pendingRows) {
        final globalId = '${row['_global_id']}';
        if (remoteIds.contains(globalId)) continue;
        final result = Map<String, Object?>.from(row)
          ..['_source'] = 'local_pending';
        if (_matchesBeneficiary(result, term)) results.add(result);
      }
    });
    // Fetch activity dates in bounded batches instead of issuing one SQL
    // round-trip per beneficiary. This is read-only and preserves the exact
    // station/status filters used by the former per-row query.
    const activityBatchSize = 500;
    for (var offset = 0; offset < results.length; offset += activityBatchSize) {
      final batch = results.skip(offset).take(activityBatchSize).toList();
      final ids = batch.map((row) => (row['id'] as num).toInt()).toList();
      final placeholders = List.filled(ids.length, '?').join(',');
      final activities = await db.rawQuery('''
        SELECT b.id,
          (SELECT MAX(date(COALESCE(NULLIF(i.date,''),i.start_datetime)))
           FROM irrigations i
           WHERE i.beneficiary_id=b.id AND i.station_id=b.station_id
             AND i.status!='cancelled') last_irrigation_date,
          (SELECT MAX(date(p.date)) FROM payments p
           WHERE p.beneficiary_id=b.id
             AND (p.station_id=b.station_id OR p.station_id IS NULL)
             AND p.status='posted' AND p.amount>0) last_cash_receipt_date
        FROM beneficiaries b
        WHERE b.id IN ($placeholders)
      ''', ids);
      final activityById = <int, Map<String, Object?>>{
        for (final activity in activities)
          (activity['id'] as num).toInt(): activity,
      };
      for (final row in batch) {
        final id = (row['id'] as num).toInt();
        final activity = activityById[id];
        if (activity != null) {
          row.addAll({
            'last_irrigation_date': activity['last_irrigation_date'],
            'last_cash_receipt_date': activity['last_cash_receipt_date'],
          });
        }
      }
    }
    results.sort((a, b) => '${a['name']}'.compareTo('${b['name']}'));
    return results;
  }

  Future<List<Map<String, Object?>>> beneficiaries([String q = '']) async {
    final term = q.trim();
    final api = SyncCoordinator.instance.apiClient;
    if (api != null) {
      try {
        final response = await api.get('/beneficiaries${term.isEmpty ? '' : '?q=${Uri.encodeQueryComponent(term)}'}');
        if (response is! List) {
          throw StateError('استجابة قائمة المستفيدين من الخادم غير صالحة.');
        }
        final rows = await _cacheServerBeneficiaries(response, term);
        beneficiariesFromServer = true;
        return rows;
      } on ApiConnectionException {
        // Only transport failures may fall back to the local offline cache.
        beneficiariesFromServer = false;
        return _localBeneficiaries(term);
      }
    }
    beneficiariesFromServer = false;
    return _localBeneficiaries(term);
  }

  Future<int> createBeneficiary({
    required String name,
    String? phone,
    String? address,
    String? location,
    String? jerba,
    String? area,
    bool needy = false,
    int opening = 0,
    int carried = 0,
    double openingDiesel = 0,
    String? notes,
    int? userId,
    double? dieselLitersPerHour,
    int? customHourlyRate,
    int? customSolarHourlyRate,
    int? customDieselHourlyRate,
    int? partnerHourlyRate,
  }) async {
    PartyDieselRate.validate(dieselLitersPerHour);
    if (customHourlyRate != null && customHourlyRate < 0) throw ArgumentError('سعر الساعة الخاص لا يمكن أن يكون سالبًا');
    if (partnerHourlyRate != null && partnerHourlyRate < 0) throw ArgumentError('سعر الساعة الخاص بالشركاء لا يمكن أن يكون سالبًا');
    if (name.trim().isEmpty) throw ArgumentError('اسم المستفيد مطلوب');
    if (serverSessionActive &&
        (opening != 0 || carried != 0 || openingDiesel != 0)) {
      throw StateError(
        'إضافة الأرصدة الافتتاحية للمستفيد عبر الاتصال بالخادم متوقفة مؤقتاً حتى تفعيل المعالج المحاسبي المركزي.',
      );
    }
    final now = AppClock.now().toIso8601String();
    final id = await db.transaction((tx) async {
      final newId = await tx.insert('beneficiaries', {
        'name': name.trim(),
        'diesel_liters_per_hour': dieselLitersPerHour,
        'phone': phone,
        'address': address,
        'location': location,
        'jerba_number': jerba,
        'area': area,
        'custom_hourly_rate': customHourlyRate,
        'custom_solar_hourly_rate': customSolarHourlyRate,
        'custom_diesel_hourly_rate': customDieselHourlyRate,
        'partner_hourly_rate': partnerHourlyRate,
        'is_needy': needy ? 1 : 0,
        'opening_balance': opening,
        'carried_balance': carried,
        'opening_diesel_liters': openingDiesel,
        'notes': notes,
        'status': 'active',
        'created_at': now,
        'updated_at': now,
      });
      await accounting.postBeneficiaryBalanceDeltaTx(
        tx,
        newId,
        name.trim(),
        newOpening: opening,
        newCarried: carried,
        userId: userId,
      );
      return newId;
    });
    // openingDiesel belongs to the beneficiary's own carried stock. It is
    // already stored in beneficiaries.opening_diesel_liters and must not be
    // inserted as a station inventory movement.
    await db.audit(
      userId: userId,
      operation: 'create',
      table: 'beneficiaries',
      recordId: id,
      newValues: {
        'name': name,
        'opening_balance': opening,
        'carried_balance': carried,
        'opening_diesel_liters': openingDiesel,
      },
    );
    if (serverSessionActive) SyncCoordinator.instance.requestSync();
    return id;
  }

  static const Set<String> _beneficiaryEditable = {
    'diesel_liters_per_hour',
    'custom_hourly_rate',
    'custom_solar_hourly_rate',
    'custom_diesel_hourly_rate',
    'partner_hourly_rate',
    'name',
    'phone',
    'address',
    'location',
    'jerba_number',
    'area',
    'is_needy',
    'notes',
    'opening_balance',
    'carried_balance',
  };

  Future<void> updateBeneficiary(
    int id,
    Map<String, Object?> values,
    int? userId,
  ) async {
    if (values.containsKey('diesel_liters_per_hour')) {
      PartyDieselRate.validate(values['diesel_liters_per_hour']);
    }
    for (final key in const ['custom_hourly_rate', 'custom_solar_hourly_rate', 'custom_diesel_hourly_rate', 'partner_hourly_rate']) {
      final value = values[key];
      if (values.containsKey(key) && value != null && (value is! num || value < 0 || value != value.roundToDouble())) {
        throw ArgumentError('السعر الخاص يجب أن يكون عددًا صحيحًا موجبًا أو صفرًا');
      }
    }
    final unknown = values.keys.where((k) => k != 'updated_at' && !_beneficiaryEditable.contains(k));
    if (unknown.isNotEmpty) {
      throw ArgumentError('حقول غير قابلة للتعديل: ${unknown.join('، ')}');
    }
    if (values.containsKey('name') && '${values['name']}'.trim().isEmpty) {
      throw ArgumentError('اسم المستفيد مطلوب');
    }
    if (serverSessionActive &&
        (values.containsKey('opening_balance') || values.containsKey('carried_balance'))) {
      final currentRows = await db.query(
        'SELECT opening_balance,carried_balance FROM beneficiaries WHERE id=? LIMIT 1',
        args: [id],
      );
      if (currentRows.isEmpty) throw StateError('المستفيد غير موجود');
      for (final key in const ['opening_balance', 'carried_balance']) {
        if (values.containsKey(key) &&
            (values[key] as num?)?.round() !=
                (currentRows.first[key] as num?)?.round()) {
          throw StateError(
            'تعديل الأرصدة الافتتاحية عبر الاتصال بالخادم متوقف حتى تفعيل المعالج المحاسبي المركزي.',
          );
        }
      }
      values = Map<String, Object?>.from(values)
        ..remove('opening_balance')
        ..remove('carried_balance');
    }
    final now = AppClock.now().toIso8601String();
    int balanceValue(Object? value, String label) {
      if (value == null) return 0;
      if (value is! num || value != value.roundToDouble()) {
        throw ArgumentError('$label يجب أن يكون مبلغًا صحيحًا دون كسور');
      }
      return value.round();
    }

    await db.transaction((tx) async {
      final rows = await tx.query(
        'beneficiaries',
        where: 'id=?',
        whereArgs: [id],
        limit: 1,
      );
      if (rows.isEmpty) throw StateError('المستفيد غير موجود');
      final old = rows.first;
      final oldOpening = balanceValue(old['opening_balance'], 'الرصيد الافتتاحي الحالي');
      final oldCarried = balanceValue(old['carried_balance'], 'الرصيد المرحّل الحالي');
      final newOpening = values.containsKey('opening_balance')
          ? balanceValue(values['opening_balance'], 'الرصيد الافتتاحي')
          : oldOpening;
      final newCarried = values.containsKey('carried_balance')
          ? balanceValue(values['carried_balance'], 'الرصيد المرحّل')
          : oldCarried;
      final newValues = {...values, 'updated_at': now};
      await tx.update('beneficiaries', newValues, where: 'id=?', whereArgs: [id]);
      await accounting.postBeneficiaryBalanceDeltaTx(
        tx,
        id,
        '${newValues['name'] ?? old['name']}',
        oldOpening: oldOpening,
        newOpening: newOpening,
        oldCarried: oldCarried,
        newCarried: newCarried,
        userId: userId,
      );
      await db.auditTx(
        tx,
        userId: userId,
        operation: 'update',
        table: 'beneficiaries',
        recordId: id,
        oldValues: old,
        newValues: newValues,
      );
    });
    if (serverSessionActive) SyncCoordinator.instance.requestSync();
  }

  Future<void> deleteBeneficiary(int id, int? userId, String reason) async {
    if (reason.trim().isEmpty) throw ArgumentError('سبب الحذف المنطقي مطلوب');
    final now = AppClock.now().toIso8601String();
    await db.transaction((tx) async {
      final rows = await tx.query(
        'beneficiaries',
        where: 'id=?',
        whereArgs: [id],
        limit: 1,
      );
      if (rows.isEmpty) throw StateError('المستفيد غير موجود');
      final old = rows.first;
      final balanceRows = await tx.rawQuery(
        'SELECT ${BalanceSql.beneficiary('b')} balance FROM beneficiaries b WHERE b.id=?',
        [id],
      );
      final bal = balanceRows.isEmpty
          ? 0
          : (balanceRows.first['balance'] as num?)?.round() ?? 0;
      if (bal != 0) {
        throw StateError(
          'لا يمكن حذف مستفيد رصيده ${AccountingCalculations.balanceLabel(bal)}؛ سوِّ الرصيد أولًا ثم احذفه',
        );
      }
      final dieselRows = await tx.rawQuery(
        "SELECT COALESCE((SELECT opening_diesel_liters FROM beneficiaries WHERE id=?),0)+COALESCE((SELECT carried_diesel_liters FROM beneficiaries WHERE id=?),0)+COALESCE((SELECT SUM(CASE WHEN (kind='delivery' OR (kind='receipt' AND party_receipt=1)) THEN liters WHEN kind='advance' AND irrigation_id IS NULL THEN liters WHEN kind='consumption' THEN -liters ELSE 0 END) FROM diesel_movements WHERE beneficiary_id=?),0) stock",
        [id, id, id],
      );
      final dieselBalance = (dieselRows.first['stock'] as num?)?.toDouble() ?? 0;
      if (dieselBalance.abs() > 0.0005) {
        throw StateError(
          'لا يمكن حذف مستفيد لديه رصيد ديزل ${dieselBalance.toStringAsFixed(3)} لتر؛ سوِّ رصيد الديزل أولًا',
        );
      }
      final running = await tx.query(
        'irrigation_sessions',
        columns: ['id'],
        where: "beneficiary_id=? AND status='running'",
        whereArgs: [id],
        limit: 1,
      );
      if (running.isNotEmpty) {
        throw StateError('لا يمكن حذف مستفيد لديه جلسة سقي قيد التشغيل');
      }
      await tx.update(
        'beneficiaries',
        {'status': 'deleted', 'updated_at': now},
        where: 'id=?',
        whereArgs: [id],
      );
      await tx.update(
        'queue_entries',
        {'status': 'cancelled', 'updated_at': now, 'skip_reason': 'حذف المستفيد'},
        where: "beneficiary_id=? AND status IN ('waiting','postponed')",
        whereArgs: [id],
      );
      await tx.update(
        'booking_requests',
        {'status': 'cancelled', 'cancel_reason': 'حذف المستفيد', 'reviewed_at': now},
        where: "beneficiary_id=? AND status IN ('new','under_review','scheduled','accepted','notified')",
        whereArgs: [id],
      );
      await db.auditTx(
        tx,
        userId: userId,
        operation: 'logical_delete',
        table: 'beneficiaries',
        recordId: id,
        oldValues: old,
        reason: reason,
      );
    });
    if (serverSessionActive) SyncCoordinator.instance.requestSync();
  }
  Future<Map<String, Object?>> beneficiaryDetails(int id) async {
    final api = SyncCoordinator.instance.apiClient;
    if (api != null) {
      final identities = await db.query(
        "SELECT global_id FROM sync_global_identities WHERE table_name='beneficiaries' AND local_id=? LIMIT 1",
        args: [id],
      );
      // A local optimistic create has no server identity yet; retain its local
      // details until the Outbox has been accepted by Shelf.
      if (identities.isNotEmpty) {
        final globalId = Uri.encodeComponent('${identities.first['global_id']}');
        try {
          final remote = await api.get('/beneficiaries/$globalId');
          if (remote is! Map) {
            throw StateError('استجابة تفاصيل المستفيد من الخادم غير صالحة.');
          }
          return Map<String, Object?>.from(remote)
            ..['id'] = id
            ..['_source'] = 'server';
        } on ApiConnectionException {
          // A transport outage may use the last local snapshot. HTTP errors
          // (including 401/403/404/500) must remain visible to the caller.
        }
      }
    }
    final rows = await db.rawQuery(
      'SELECT * FROM beneficiaries WHERE id=?',
      [id],
    );
    if (rows.isEmpty) throw StateError('المستفيد غير موجود محلياً.');
    final b = rows.first;
    return {...b, 'balance': await accounting.beneficiaryBalance(id), '_source': 'local'};
  }

  Future<List<Map<String, Object?>>> beneficiaryStatement(
    int id, {
    DateTime? from,
    DateTime? to,
  }) async {
    final api = SyncCoordinator.instance.apiClient;
    if (api != null) {
      final identities = await db.query(
        "SELECT global_id FROM sync_global_identities WHERE table_name='beneficiaries' AND local_id=? LIMIT 1",
        args: [id],
      );
      if (identities.isNotEmpty) {
        final globalId = Uri.encodeComponent('${identities.first['global_id']}');
        final query = <String,String>{
          if (from != null) 'from': from.toIso8601String(),
          if (to != null) 'to': to.toIso8601String(),
        };
        final suffix = query.isEmpty ? '' : '?${Uri(queryParameters: query).query}';
        try {
          final remote = await api.get(
            '/beneficiaries/$globalId/statement$suffix',
          );
          if (remote is! List) {
            throw StateError('استجابة كشف حساب المستفيد من الخادم غير صالحة.');
          }
          return remote
              .map((row) => Map<String,Object?>.from(row as Map)
                ..['_source'] = 'server')
              .toList();
        } on ApiConnectionException {
          // Use the local ledger only for a transport outage. HTTP failures
          // remain visible so stale balances are never presented as current.
        }
      }
    }
    final baseRows = await db.rawQuery(
      'SELECT opening_balance,carried_balance FROM beneficiaries WHERE id=?',
      [id],
    );
    if (baseRows.isEmpty) return <Map<String, Object?>>[];
    final opening = (baseRows.first['opening_balance'] as num?)?.round() ?? 0;
    final carried = (baseRows.first['carried_balance'] as num?)?.round() ?? 0;
    final initialBalance = opening + carried;
    final creditDelivery =
        (await settings())['diesel_delivery_financial_credit'] == 'true';
    // Display-only values. A beneficiary's statement always uses the
    // immutable special minute-rate snapshot where one exists, regardless
    // of the optional "فارق العمل" invoices switch.
    final irrigationPrices = await db.rawQuery(
      "SELECT id,COALESCE(chargeable_minutes,minutes,0) chargeable_minutes,"
      "COALESCE(work_minute_rate_snapshot,0) minute_rate,"
      "COALESCE(diesel_amount,0) diesel_amount,"
      "COALESCE(total_amount,0) saved_total, "
      "(SELECT COALESCE(SUM(dm.liters),0) FROM diesel_movements dm WHERE dm.irrigation_id=i.id AND dm.station_id=i.station_id AND dm.kind='consumption') diesel_consumption_liters "
      "FROM irrigations i WHERE beneficiary_id=? AND status!='cancelled'",
      [id],
    );
    final irrigationFuel = <int, Object?>{
      for (final row in irrigationPrices) (row['id'] as num).toInt(): row['diesel_consumption_liters'],
    };
    final displayedIrrigationTotals = <int,int>{
      for (final irrigation in irrigationPrices)
        (irrigation['id'] as num).toInt():
          ((irrigation['minute_rate'] as num).toInt() > 0
            ? ReportMinutePricing.amountAtMinuteRate(
                (irrigation['chargeable_minutes'] as num).toInt(),
                (irrigation['minute_rate'] as num).toInt(),
              ) + (irrigation['diesel_amount'] as num).toInt()
            : (irrigation['saved_total'] as num).toInt()),
    };
    final events = await db.rawQuery(
      "SELECT i.id,i.date,CASE WHEN COALESCE(i.is_quick,0)=1 THEN NULL ELSE i.start_datetime END start_datetime,CASE WHEN COALESCE(i.is_quick,0)=1 THEN NULL ELSE i.end_datetime END end_datetime,i.system_type,i.minutes,i.cloud_minutes,i.chargeable_minutes,i.total_amount,i.paid_amount,'s' type,i.total_amount debit,0 credit,0 lah,i.total_amount alayh,'سقاية' description,'posted' status,i.notes notes FROM irrigations i WHERE i.beneficiary_id=? AND i.status!='cancelled' "
      "UNION ALL SELECT p.id,p.date,p.date,p.date,'payment',0,0,0,0,-p.amount,'p',0,p.amount,p.amount,0,'قبض - '||COALESCE((SELECT pm.name FROM payment_methods pm WHERE pm.id=p.payment_method_id),'غير محددة'),'posted',p.notes FROM payments p WHERE p.beneficiary_id=? AND p.status='posted' "
       "UNION ALL SELECT e.id,e.date,e.date,e.date,'expense',0,0,0,0,0,'expense',e.amount,0,0,e.amount,'مصروف - طريقة الدفع: '||COALESCE(pm.name,'غير محددة'),'posted',e.notes FROM expenses e LEFT JOIN payment_methods pm ON pm.id=e.payment_method_id WHERE e.beneficiary_id=? AND e.status='posted' "
      "UNION ALL SELECT d.id,d.date,d.date,d.date,'diesel_advance',0,0,0,0,0,'a',d.amount,0,0,d.amount,'سلفة ديزل','posted',d.notes FROM diesel_movements d WHERE d.beneficiary_id=? AND d.kind='advance' AND d.irrigation_id IS NULL "
      "UNION ALL SELECT md.id,md.date,md.date,md.date,'manual_debt',0,0,0,0,0,'manual_debt',CASE WHEN COALESCE(md.party_owes_station,1)=1 THEN md.amount ELSE 0 END,CASE WHEN COALESCE(md.party_owes_station,1)=0 THEN md.amount ELSE 0 END,CASE WHEN COALESCE(md.party_owes_station,1)=0 THEN md.amount ELSE 0 END,CASE WHEN COALESCE(md.party_owes_station,1)=1 THEN md.amount ELSE 0 END,CASE WHEN COALESCE(md.party_owes_station,1)=1 THEN 'مديونية سابقة على المستفيد' ELSE 'مستحقات سابقة للمستفيد' END,md.status,md.notes FROM beneficiary_manual_debts md WHERE md.beneficiary_id=? "
      "UNION ALL SELECT -md.id,md.cancelled_at,md.cancelled_at,md.cancelled_at,'manual_debt_reversal',0,0,0,0,0,'manual_debt_reversal',CASE WHEN COALESCE(md.party_owes_station,1)=0 THEN md.amount ELSE 0 END,CASE WHEN COALESCE(md.party_owes_station,1)=1 THEN md.amount ELSE 0 END,CASE WHEN COALESCE(md.party_owes_station,1)=1 THEN md.amount ELSE 0 END,CASE WHEN COALESCE(md.party_owes_station,1)=0 THEN md.amount ELSE 0 END,'إلغاء مديونية','cancelled',md.cancel_reason FROM beneficiary_manual_debts md WHERE md.beneficiary_id=? AND md.status='cancelled' AND md.cancelled_at IS NOT NULL "
      "${creditDelivery ? "UNION ALL SELECT d.id,d.date,d.date,d.date,'diesel_delivery',0,0,0,0,0,'d',0,d.amount,d.amount,0,'تسليم ديزل','posted',d.notes FROM diesel_movements d WHERE d.beneficiary_id=? AND d.kind='delivery' " : ''}"
      "ORDER BY date,id",
      [id, id, id, id, id, id, if (creditDelivery) id],
    );

    final fromDay = from == null
        ? null
        : DateTime(from.year, from.month, from.day);
    final toExclusive = to == null
        ? null
        : DateTime(to.year, to.month, to.day).add(const Duration(days: 1));
    var running = initialBalance;
    var periodOpeningBalance = initialBalance;
    final result = <Map<String, Object?>>[];

    for (final raw in events) {
      final isIrrigation = raw['type'] == 's';
      final savedDebit = (raw['debit'] as num?)?.round() ?? 0;
      final debit = isIrrigation
          ? displayedIrrigationTotals[(raw['id'] as num).toInt()] ?? savedDebit
          : savedDebit;
      final credit = (raw['credit'] as num?)?.round() ?? 0;
      running += debit - credit;
      final date = DateTime.tryParse('${raw['date'] ?? ''}');

      // الحركات السابقة للفترة تدخل في الرصيد الافتتاحي، ولا تظهر كحركات
      // داخل الفترة. نحتفظ بالرصيد الجاري التاريخي لكل حركة.
      if (fromDay != null && (date == null || date.isBefore(fromDay))) {
        periodOpeningBalance = running;
        continue;
      }
      if (toExclusive != null && (date == null || !date.isBefore(toExclusive))) {
        continue;
      }
      final note = '${raw['notes'] ?? ''}'.trim();
      final description = '${raw['description'] ?? ''}'.trim();
      result.add({
        ...raw,
        if (isIrrigation) 'diesel_consumption_liters': irrigationFuel[(raw['id'] as num).toInt()] ?? 0,
        if (isIrrigation) 'total_amount': debit,
        if (isIrrigation) 'debit': debit,
        if (isIrrigation) 'alayh': debit,
        'description': note.isEmpty || description.isEmpty ? description : '$description - $note',
        'balance': running,
      });
    }

    if (fromDay != null) {
      result.insert(0, {
        'id': -3,
        'date': fromDay.toIso8601String(),
        'type': 'opening_balance',
        'description': 'الرصيد المرحّل قبل الفترة',
        'debit': periodOpeningBalance > 0 ? periodOpeningBalance : 0,
        'credit': periodOpeningBalance < 0 ? -periodOpeningBalance : 0,
        'lah': periodOpeningBalance < 0 ? -periodOpeningBalance : 0,
        'alayh': periodOpeningBalance > 0 ? periodOpeningBalance : 0,
        'balance': periodOpeningBalance,
      });
    } else {
      // عند عرض الكشف الكامل فقط، نظهر الرصيدين الافتتاحي والمرحّل
      // منفصلين؛ ولا نكررهما عند طلب فترة محددة.
      if (opening != 0) {
        result.insert(0, {
          'id': -1,
          'date': null,
          'type': 'opening_balance',
          'description': 'رصيد افتتاحي',
          'debit': opening > 0 ? opening : 0,
          'credit': opening < 0 ? -opening : 0,
          'lah': opening < 0 ? -opening : 0,
          'alayh': opening > 0 ? opening : 0,
          'balance': opening,
        });
      }
      if (carried != 0) {
        result.insert(opening != 0 ? 1 : 0, {
          'id': -2,
          'date': null,
          'type': 'carried_balance',
          'description': 'رصيد مرحّل',
          'debit': carried > 0 ? carried : 0,
          'credit': carried < 0 ? -carried : 0,
          'lah': carried < 0 ? -carried : 0,
          'alayh': carried > 0 ? carried : 0,
          'balance': initialBalance,
        });
      }
    }
    return result;
  }

  Future<List<Map<String, Object?>>> wateringTotals({
    DateTime? from,
    DateTime? to,
    int? beneficiaryId,
    String? systemType,
  }) async {
    final currentType = (await settings())['system_type'] ?? 'diesel';
    systemType = currentType;
    final args = <Object?>[];
    var w = "i.status!='cancelled'";
    if (from != null) {
      w += ' AND i.start_datetime>=?';
      args.add(from.toIso8601String());
    }
    if (to != null) {
      w += ' AND i.start_datetime<=?';
      args.add(to.toIso8601String());
    }
    if (beneficiaryId != null) {
      w += ' AND i.beneficiary_id=?';
      args.add(beneficiaryId);
    }
    if (systemType != 'all') {
      w += ' AND i.system_type=?';
      args.add(systemType);
    }
    return db.rawQuery(
      "SELECT substr(i.date,1,10) day,substr(i.date,1,7) month,substr(i.date,1,4) year,COALESCE(SUM(i.minutes),0) minutes,ROUND(COALESCE(SUM(i.minutes),0)/60.0,2) hours,COUNT(*) sessions,COALESCE(SUM(i.total_amount),0) total FROM irrigations i WHERE $w GROUP BY day,month,year ORDER BY day DESC",
      args,
    );
  }

  // تم التصحيح: استبدال args بـ whereArgs في دالة query النظامية
  Future<List<Map<String, Object?>>> cloudPeriods(int irrigationId) async =>
      db.query('cloud_periods', where: 'irrigation_id=?', whereArgs: [irrigationId], orderBy: 'start_datetime');

  Future<List<Map<String, Object?>>> irrigations({
    DateTime? from,
    DateTime? to,
    String? systemType,
    int? beneficiaryId,
  }) async {
    final currentType = (await settings())['system_type'] ?? 'diesel';
    // In type 3, include historical records written before the hybrid source
    // field/system type was consistently used. This is a display/query rule;
    // overlap permission must never hide previously recorded irrigations.
    final includeHybridHistory =
        systemType == null && currentType == 'equivalent_hybrid';
    systemType ??= currentType;
    final args = <Object?>[];
    var w = "i.status!='cancelled'";
    if (from != null) {
      w += ' AND COALESCE(date(i.date),date(i.start_datetime))>=date(?)';
      args.add(from.toIso8601String());
    }
    if (to != null) {
      w += ' AND COALESCE(date(i.date),date(i.start_datetime))<=date(?)';
      args.add(to.toIso8601String());
    }
    if (includeHybridHistory) {
      w += " AND i.system_type IN ('equivalent_hybrid','diesel','solar')";
    } else if (systemType != 'all') {
      w += ' AND i.system_type=?';
      args.add(systemType);
    }
    if (beneficiaryId != null) {
      w += ' AND i.beneficiary_id=?';
      args.add(beneficiaryId);
    }
    return db.rawQuery(
      '''SELECT i.*,
                COALESCE(b.name,w.name,pt.name,'غير محدد') beneficiary_name,
                COALESCE(b.name,w.name,pt.name,'غير محدد') party_name,
                b.phone beneficiary_phone,
                p.name pump_name,
                COALESCE(i.cloud_minutes,0) cloud_minutes,
                CASE WHEN COALESCE(i.cloud_minutes,0)>0 THEN 'discounted' ELSE 'none' END cloud_status
         FROM irrigations i
         LEFT JOIN beneficiaries b ON b.id=i.beneficiary_id
         LEFT JOIN workers w ON w.id=i.worker_id
         LEFT JOIN partners pt ON pt.id=i.partner_id
         JOIN pumps p ON p.id=i.pump_id
         WHERE $w ORDER BY i.start_datetime DESC''',
      args,
    );
  }

  Future<List<Map<String, Object?>>> queue() => db.rawQuery(
    "SELECT q.*,b.name beneficiary_name,b.phone FROM queue_entries q JOIN beneficiaries b ON b.id=q.beneficiary_id WHERE q.status IN ('waiting','postponed') ORDER BY q.position,q.cycle_number,q.created_at",
  );

  Future<int> enqueue(int beneficiaryId, {int? position, int? userId}) async {
    final rows = await db.rawQuery(
      "SELECT COALESCE(MAX(position),0)+1 n FROM queue_entries WHERE status IN ('waiting','postponed')",
    );
    final pos = position ?? ((rows.first['n'] as num?)?.toInt() ?? 1);
    final now = AppClock.now().toIso8601String();
    final id = await db.insert('queue_entries', {
      'beneficiary_id': beneficiaryId,
      'position': pos,
      'cycle_number': 1,
      'status': 'waiting',
      'created_at': now,
      'updated_at': now,
    });
    await db.audit(
      userId: userId,
      operation: 'enqueue',
      table: 'queue_entries',
      recordId: id,
      newValues: {'beneficiary_id': beneficiaryId, 'position': pos},
    );
    return id;
  }

  Future<void> postponeQueue(int id, String reason, {int? userId}) async {
    if (reason.trim().isEmpty) throw ArgumentError('سبب التأجيل مطلوب');
    var policy = (await settings())['absence_policy'] ?? 'keep_order';
    if (policy == 'keep') policy = 'keep_order';
    if (!const {'postpone', 'keep_order', 'cancel'}.contains(policy)) policy = 'keep_order';
    await db.transaction((tx) async {
      final rows = await tx.query(
        'queue_entries',
        where: 'id=?',
        whereArgs: [id],
        limit: 1,
      );
      if (rows.isEmpty) throw StateError('الدور غير موجود');
      final q = rows.first;
      if (!const {'waiting', 'postponed'}.contains('${q['status']}')) {
        throw StateError('لا يمكن تأجيل دور حالته ليست «منتظر» أو «مؤجل»');
      }
      final now = AppClock.now().toIso8601String();
      final count = ((q['postponed_count'] as num?)?.toInt() ?? 0) + 1;
      if (policy == 'postpone') {
        final max =
            (await tx.rawQuery(
                  "SELECT COALESCE(MAX(position),0)+1 n FROM queue_entries WHERE status IN ('waiting','postponed') AND id<>?",
                  [id],
                )).first['n']
                as num;
        await tx.update(
          'queue_entries',
          {
            'status': 'postponed',
            'position': max.toInt(),
            'postponed_count': count,
            'skip_reason': reason,
            'updated_at': now,
          },
          where: 'id=?',
          whereArgs: [id],
        );
      } else if (policy == 'cancel') {
        await tx.update(
          'queue_entries',
          {
            'status': 'cancelled',
            'postponed_count': count,
            'skip_reason': reason,
            'updated_at': now,
          },
          where: 'id=?',
          whereArgs: [id],
        );
      } else {
        await tx.update(
          'queue_entries',
          {'postponed_count': count, 'skip_reason': reason, 'updated_at': now},
          where: 'id=?',
          whereArgs: [id],
        );
      }
      await db.auditTx(
        tx,
        userId: userId,
        operation: 'postpone:$policy',
        table: 'queue_entries',
        recordId: id,
        oldValues: q,
        reason: reason,
      );
      // Restore in the same transaction as the no-service decision.
      if (policy != 'cancel') {
        await _restoreSmartQueueDispatchTx(tx, id, served: false);
      }
    });
  }

  Future<void> serveSpecific(int id, int userId, String reason) async {
    if (reason.trim().isEmpty) throw ArgumentError('سبب تجاوز الدور مطلوب');
    await db.update(
      'queue_entries',
      {
        'position': 0,
        'status': 'waiting',
        'skip_reason': reason,
        'updated_at': AppClock.now().toIso8601String(),
      },
      'id=?',
      [id],
    );
    await db.audit(
      userId: userId,
      operation: 'queue_override',
      table: 'queue_entries',
      recordId: id,
      reason: reason,
    );
  }

  Future<void> completeQueue(int id, {int? userId}) async {
    final old = (await db.rawQuery(
      'SELECT * FROM queue_entries WHERE id=?',
      [id],
    )).first;
    final dispatch = await db.query(
      'smart_queue_dispatches',
      columns: ['id'],
      where: 'queue_entry_id=?',
      whereArgs: [id],
      limit: 1,
    );
    final isSmartDispatch = dispatch.isNotEmpty;
    final circular = ((await settings())['queue_type'] ?? 'circular') == 'circular';
    final now = AppClock.now().toIso8601String();
    await db.transaction((tx) async {
      // Smart-queue dispatches leave the temporary queue after processing;
      // ordinary circular entries continue to rotate as before.
      await completeQueueEntryTx(
        tx,
        id,
        now,
        circular: circular && !isSmartDispatch,
      );
      if (isSmartDispatch) {
        await _restoreSmartQueueDispatchTx(tx, id, served: true);
      }
      await db.auditTx(
        tx,
        userId: userId,
        operation: 'serve',
        table: 'queue_entries',
        recordId: id,
        oldValues: old,
      );
    });
  }

  Future<void> _restoreSmartQueueDispatchTx(
    Transaction tx,
    int queueEntryId, {
    required bool served,
  }) async {
    final rows = await tx.query(
      'smart_queue_dispatches',
      where: 'queue_entry_id=?',
      whereArgs: [queueEntryId],
      limit: 1,
    );
    if (rows.isEmpty) return;
    final dispatch = rows.single;
    final smart = await tx.query('smart_queue_entries', columns: ['party_type','party_id'], where: 'id=? AND station_id=?', whereArgs: [dispatch['smart_queue_entry_id'], dispatch['station_id']], limit: 1);
    if (smart.isNotEmpty) {
      final partyType = '${smart.first['party_type']}';
      final partyTable = switch (partyType) {'beneficiary' => 'beneficiaries', 'worker' => 'workers', _ => 'partners'};
      final party = await tx.query(partyTable, columns: ['name'], where: 'id=? AND station_id=?', whereArgs: [smart.first['party_id'], dispatch['station_id']], limit: 1);
      if (party.isNotEmpty) {
        final eventNow = AppClock.now().toIso8601String();
        await tx.insert('smart_queue_dispatch_history', {
          'station_id': dispatch['station_id'],
          'event_key': const Uuid().v4(),
          'dispatch_key': dispatch['dispatch_key'] ?? const Uuid().v4(),
          'party_type': partyType,
          'party_id': smart.first['party_id'],
          'party_name_snapshot': party.first['name'],
          'dispatch_mode': 'queue',
          // Manual queue completion is not proof of an actual irrigation.
          // Only recordIrrigation() may mark a dispatch as served.
          'action': 'returned',
          'status': 'not_served',
          'original_position': dispatch['original_position'],
          'queue_entry_id': queueEntryId,
          'occurred_at': eventNow,
          'details': served ? 'إنهاء الطابور دون تسجيل سقاية فعلية' : 'تأجيل أو عدم تقديم الخدمة',
        });
      }
    }
    var position = (dispatch['original_position'] as num).toInt();
    if (served) {
      final next = await tx.rawQuery(
        'SELECT COALESCE(MAX(position),0)+1 n FROM smart_queue_entries WHERE station_id=?',
        [dispatch['station_id']],
      );
      position = (next.first['n'] as num).toInt();
    }
    final now = AppClock.now().toIso8601String();
    if (!served) {
      // The no-service visit is closed, not left as an active queue row;
      // otherwise a later dispatch would be blocked as a duplicate.
      await tx.update(
        'queue_entries',
        {'status': 'cancelled', 'updated_at': now},
        where: 'id=?',
        whereArgs: [queueEntryId],
      );
    }
    await tx.update(
      'smart_queue_entries',
      {
        'enabled': 1,
        'position': position,
        'manual_order': served ? 0 : 1,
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

  Future<void> rotateCircularQueue(int servedId) => db.transaction(
    (tx) => completeQueueEntryTx(
      tx,
      servedId,
      AppClock.now().toIso8601String(),
      circular: true,
    ),
  );

  Future<List<Map<String, Object?>>> bookings([String? status]) => db.rawQuery(
    "SELECT br.*,b.name beneficiary_name,b.phone FROM booking_requests br JOIN beneficiaries b ON b.id=br.beneficiary_id ${status == null ? '' : 'WHERE br.status=?'} ORDER BY br.created_at",
    status == null ? [] : [status],
  );

  Future<int> createBooking(
    int beneficiaryId,
    String notes, {
    int? userId,
  }) async {
    final now = AppClock.now().toIso8601String();
    final id = await db.insert('booking_requests', {
      'beneficiary_id': beneficiaryId,
      'created_at': now,
      'status': 'new',
      'notes': notes,
    });
    await db.audit(
      userId: userId,
      operation: 'booking_create',
      table: 'booking_requests',
      recordId: id,
      newValues: {'beneficiary_id': beneficiaryId, 'notes': notes},
    );
    return id;
  }

  Future<void> _restoreSmartQueueBookingDispatch(
    int bookingId, {
    required bool served,
  }) async {
    await db.transaction((tx) async {
      final rows = await tx.query(
        'smart_queue_booking_dispatches',
        where: 'booking_id=?',
        whereArgs: [bookingId],
        limit: 1,
      );
      if (rows.isEmpty) return;
      final dispatch = rows.single;
      final smart = await tx.query('smart_queue_entries', columns: ['party_type','party_id'], where: 'id=? AND station_id=?', whereArgs: [dispatch['smart_queue_entry_id'], dispatch['station_id']], limit: 1);
      if (smart.isNotEmpty) {
        final partyType = '${smart.first['party_type']}';
        final partyTable = switch (partyType) {'beneficiary' => 'beneficiaries', 'worker' => 'workers', _ => 'partners'};
        final party = await tx.query(partyTable, columns: ['name'], where: 'id=? AND station_id=?', whereArgs: [smart.first['party_id'], dispatch['station_id']], limit: 1);
        if (party.isNotEmpty) {
          final eventNow = AppClock.now().toIso8601String();
          await tx.insert('smart_queue_dispatch_history', {
            'station_id': dispatch['station_id'],
            'event_key': const Uuid().v4(),
            'dispatch_key': dispatch['dispatch_key'] ?? const Uuid().v4(),
            'party_type': partyType,
            'party_id': smart.first['party_id'],
            'party_name_snapshot': party.first['name'],
            'dispatch_mode': 'booking',
            'action': served ? 'served' : 'cancelled',
            'status': served ? 'served' : 'cancelled',
            'original_position': dispatch['original_position'],
            'booking_id': bookingId,
            'occurred_at': eventNow,
            'details': served ? 'إنهاء الحجز' : 'إلغاء الحجز وإعادة المستفيد للدور',
          });
        }
      }
      var position = (dispatch['original_position'] as num).toInt();
      if (served) {
        final next = await tx.rawQuery(
          'SELECT COALESCE(MAX(position),0)+1 n FROM smart_queue_entries WHERE station_id=?',
          [dispatch['station_id']],
        );
        position = (next.first['n'] as num).toInt();
      }
      await tx.update(
        'smart_queue_entries',
        {
          'enabled': 1,
          'position': position,
          'manual_order': served ? 0 : 1,
          if (served) 'last_served_at': AppClock.now().toIso8601String(),
          'updated_at': AppClock.now().toIso8601String(),
        },
        where: 'id=? AND station_id=?',
        whereArgs: [dispatch['smart_queue_entry_id'], dispatch['station_id']],
      );
      await tx.delete(
        'smart_queue_booking_dispatches',
        where: 'id=?',
        whereArgs: [dispatch['id']],
      );
    });
  }

  Future<void> reviewBooking(
    int id, {
    required String status,
    DateTime? start,
    DateTime? end,
    int? reviewer,
    String? reason,
  }) async {
    final rows = await db.rawQuery(
      'SELECT * FROM booking_requests WHERE id=?',
      [id],
    );
    if (rows.isEmpty) throw StateError('الحجز غير موجود');
    final old = rows.first;
    if (const {'completed', 'cancelled'}.contains('${old['status']}')) {
      throw StateError('لا يمكن تعديل حجز ${old['status'] == 'completed' ? 'مكتمل' : 'ملغى'}');
    }
    if (status == 'cancelled' && (reason ?? '').trim().isEmpty) {
      throw ArgumentError('سبب إلغاء الحجز مطلوب');
    }
    await db.update(
      'booking_requests',
      {
        'status': status,
        'scheduled_date': start?.toIso8601String().substring(0, 10),
        'scheduled_start': start?.toIso8601String(),
        'scheduled_end': end?.toIso8601String(),
        'reviewed_by': reviewer,
        'reviewed_at': AppClock.now().toIso8601String(),
        'cancel_reason': reason,
      },
      'id=?',
      [id],
    );
    await db.audit(
      userId: reviewer,
      operation: 'booking_update',
      table: 'booking_requests',
      recordId: id,
      oldValues: old,
      newValues: {
        'status': status,
        'scheduled_start': start?.toIso8601String(),
        'scheduled_end': end?.toIso8601String(),
      },
      reason: reason,
    );
    if (status == 'cancelled') {
      await _restoreSmartQueueBookingDispatch(id, served: false);
    }
    if ((status == 'scheduled' || status == 'accepted') &&
        old['beneficiary_id'] != null) {
      final dateText = start == null
          ? 'سيتم تحديد الموعد لاحقًا'
          : '${start.year}/${start.month.toString().padLeft(2, '0')}/${start.day.toString().padLeft(2, '0')} ${start.hour.toString().padLeft(2, '0')}:${start.minute.toString().padLeft(2, '0')}';
      await notify(
        beneficiaryId: old['beneficiary_id'] as int,
        type: 'appointment',
        title: 'موعد السقي',
        body: 'تم تحديد موعد السقي: $dateText',
      );
    }
  }

  Future<void> updateBookingNotes(int id, String notes, {int? userId}) async {
    final rows = await db.rawQuery('SELECT * FROM booking_requests WHERE id=?', [id]);
    if (rows.isEmpty) throw StateError('الحجز غير موجود');
    if (const {'completed', 'cancelled'}.contains('${rows.first['status']}')) {
      throw StateError('لا يمكن تعديل حجز مكتمل أو ملغى');
    }
    await db.update('booking_requests', {'notes': notes}, 'id=?', [id]);
    await db.audit(
      userId: userId,
      operation: 'booking_update',
      table: 'booking_requests',
      recordId: id,
      oldValues: {'notes': rows.first['notes']},
      newValues: {'notes': notes},
    );
  }

  Future<List<Map<String, Object?>>> sessions({String search = ''}) {
    final args = <Object?>[];
    final clause = _partialSearchClause(search, ['b.name', 'p.name'], args);
    final where = clause.isEmpty ? '' : ' WHERE $clause';
    return db.rawQuery(
      'SELECT s.*,b.name beneficiary_name,p.name pump_name FROM irrigation_sessions s JOIN beneficiaries b ON b.id=s.beneficiary_id JOIN pumps p ON p.id=s.pump_id$where ORDER BY COALESCE(s.actual_start,s.planned_start) DESC',
      args,
    );
  }

  Future<int> startSession({
    required int beneficiaryId,
    required int pumpId,
    int? queueId,
    int? bookingId,
  }) async {
    final set = await settings();
    final configuredPumpId = int.tryParse(set['selected_pump_id'] ?? '');
    if (configuredPumpId == null || configuredPumpId != pumpId) {
      throw StateError('يجب استخدام المضخة المحددة في الإعدادات فقط');
    }
    final active = await db.rawQuery(
      "SELECT id FROM irrigation_sessions WHERE pump_id=? AND status='running' LIMIT 1",
      [pumpId],
    );
    if (active.isNotEmpty) throw StateError('المضخة لديها جلسة سقي فعالة');
    if ((set['queue_type'] ?? 'circular') == 'booking') {
      if (bookingId == null) {
        throw StateError('لا يمكن بدء جلسة عشوائية في وضع الحجز');
      }
      final booking = await db.rawQuery(
        "SELECT * FROM booking_requests WHERE id=? AND beneficiary_id=?",
        [bookingId, beneficiaryId],
      );
      if (booking.isEmpty ||
          ![
            'scheduled',
            'accepted',
            'notified',
          ].contains('${booking.first['status']}')) {
        throw StateError('الحجز غير مجدول أو لا يخص المستفيد المحدد');
      }
    }
    if (queueId != null) {
      final q = await db.rawQuery(
        "SELECT * FROM queue_entries WHERE id=? AND beneficiary_id=? AND status IN ('waiting', 'postponed')",
        [queueId, beneficiaryId],
      );
      if (q.isEmpty) throw StateError('دور الطابور غير صالح للمستفيد المحدد');
    }
    final now = AppClock.now().toIso8601String();
    final stock = set['system_type'] == 'diesel' ? await accounting.dieselStock() : 0.0;
    return db.insert('irrigation_sessions', {
      'beneficiary_id': beneficiaryId,
      'queue_entry_id': queueId,
      'booking_id': bookingId,
      'pump_id': pumpId,
      'planned_start': now,
      'actual_start': now,
      'timer_started_at': now,
      'status': 'running',
      'diesel_before': stock,
    });
  }

  Future<int> stopSession(
    int sessionId, {
    int cloudMinutes = 0,
    int? operatorWorkerId,
    int? userId,
    String? hybridSource,
  }) async {
    final s = (await db.rawQuery(
      'SELECT * FROM irrigation_sessions WHERE id=?',
      [sessionId],
    )).first;
    if (s['status'] != 'running') throw StateError('الجلسة ليست قيد التشغيل');
    final end = AppClock.now();
    final pumpId = s['pump_id'] as int;
    final p = (await db.rawQuery(
      'SELECT * FROM pumps WHERE id=?',
      [pumpId],
    )).first;
    final set = await settings();
    final beneficiaryId = s['beneficiary_id'] as int;
    final previousBalance = (await accounting.beneficiaryBalance(beneficiaryId))['balance'] ?? 0;
    final id = await accounting.recordIrrigation(
      stationId: p['station_id'] as int,
      pumpId: pumpId,
      beneficiaryId: s['beneficiary_id'] as int,
      operatorWorkerId: operatorWorkerId,
      start: DateTime.parse(s['actual_start'] as String),
      end: end,
      systemType: set['system_type'] ?? 'diesel',
      waterRate: int.tryParse(set['diesel_hourly_water_rate'] ?? '0') ?? 0,
      litersPerHour: double.tryParse(set['diesel_liters_per_hour'] ?? '0') ?? 0,
      dieselPrice: int.tryParse(set['diesel_price_per_liter'] ?? '0') ?? 0,
      solarRate: int.tryParse(set['solar_hourly_rate'] ?? '0') ?? 0,
      thirdRate: int.tryParse(set['third_type_hourly_rate'] ?? '0') ?? 0,
      hybridSource: hybridSource,
      cloudMinutes: cloudMinutes,
      paidAmount: 0,
      queueId: s['queue_entry_id'] as int?,
      bookingId: s['booking_id'] as int?,
      sessionId: sessionId,
      userId: userId,
    );

    // أرسل إشعارًا ماليًا كاملًا بعد نجاح حفظ السقاية وتحديث الأستاذ.
    try {
      final irrigationRows = await db.rawQuery(
        'SELECT i.*,b.name beneficiary_name,p.name pump_name FROM irrigations i '
        'LEFT JOIN beneficiaries b ON b.id=i.beneficiary_id '
        'LEFT JOIN pumps p ON p.id=i.pump_id WHERE i.id=?',
        [id],
      );
      final row = irrigationRows.isEmpty ? <String, Object?>{} : irrigationRows.first;
      final currentBalance = (await accounting.beneficiaryBalance(beneficiaryId))['balance'] ?? 0;
      String balanceText(int value) => value > 0
          ? 'عليه $value ريال'
          : value < 0
              ? 'له ${value.abs()} ريال'
              : 'متوازن (0 ريال)';
      String timeText(Object? value) {
        final raw = '${value ?? ''}'.replaceFirst('T', ' ');
        return raw.length >= 16 ? raw.substring(0, 16) : raw;
      }
      final system = switch ('${row['system_type'] ?? set['system_type'] ?? ''}') {
        'diesel' => 'ديزل',
        'solar' => 'شمسي',
        'equivalent_hybrid' => 'النوع الثالث',
        _ => 'غير محدد',
      };
      final startText = timeText(row['start_datetime'] ?? s['actual_start']);
      final endText = timeText(row['end_datetime'] ?? end.toIso8601String());
      final minutes = (row['minutes'] as num?)?.round() ?? 0;
      final cloud = (row['cloud_minutes'] as num?)?.round() ?? 0;
      final water = (row['water_amount'] as num?)?.round() ?? 0;
      final diesel = (row['diesel_amount'] as num?)?.round() ?? 0;
      final total = (row['total_amount'] as num?)?.round() ?? 0;
      final paid = (row['paid_amount'] as num?)?.round() ?? 0;
      await notify(
        beneficiaryId: beneficiaryId,
        type: 'irrigation',
        title: 'تفاصيل السقاية والرصيد',
        body: [
          'المستفيد: ${row['beneficiary_name'] ?? 'غير محدد'}',
          'المضخة: ${row['pump_name'] ?? p['name'] ?? 'غير محددة'}',
          'نوع المنظومة: $system',
          'وقت السقاية: $startText إلى $endText',
          'مدة السقاية: $minutes دقيقة (خصم الغيم: $cloud دقيقة)',
          'قيمة المياه: $water ريال',
          if (system == 'ديزل') 'قيمة الديزل المحتسبة: $diesel ريال',
          'الرصيد السابق: ${balanceText(previousBalance)}',
          'قيمة السقاية الحالية: $total ريال',
          'المدفوع: $paid ريال',
          'الرصيد بعد السقاية: ${balanceText(currentBalance)}',
        ].join('\n'),
      );
    } catch (_) {
      // لا نُظهر فشل إيقاف السقاية بعد أن تكون العملية المالية قد حُفظت بالفعل.
    }
    return id;
  }

  Future<void> postponeSession(
    int sessionId,
    String reason, {
    int? userId,
  }) async {
    if (reason.trim().isEmpty) throw ArgumentError('سبب تأجيل الجلسة مطلوب');
    final cur = await db.rawQuery(
      'SELECT status FROM irrigation_sessions WHERE id=?',
      [sessionId],
    );
    if (cur.isEmpty) throw StateError('الجلسة غير موجودة');
    if (cur.first['status'] != 'running') {
      throw StateError('لا يمكن تأجيل جلسة حالتها ليست «قيد التشغيل»');
    }
    await db.update(
      'irrigation_sessions',
      {'status': 'postponed', 'postponement_reason': reason},
      'id=?',
      [sessionId],
    );
    await db.audit(
      userId: userId,
      operation: 'session_postpone',
      table: 'irrigation_sessions',
      recordId: sessionId,
      reason: reason,
    );
  }

  Future<Map<String, Object?>> dieselWarning({double? stock}) async {
    final set = await settings();
    final warning =
        double.tryParse(set['diesel_warning_percent'] ?? '20') ?? 20;
    // Reuse a stock value already loaded by the caller when available.
    final currentStock = stock ?? await accounting.dieselStock();
    final capacity =
        double.tryParse(set['diesel_tank_capacity_liters'] ?? '0') ?? 0;
    final percent = capacity > 0 ? currentStock / capacity * 100 : 100;
    return {
      'stock': currentStock,
      'capacity': capacity,
      'percent': percent,
      'warning': capacity > 0 && percent <= warning,
      'snoozed_until': set['diesel_warning_snoozed_until'],
    };
  }

  Future<double> dieselStock() => accounting.dieselStock();
  Future<List<Map<String, Object?>>> diesel({String search = ''}) async {
    final stationId = await accounting.currentStationId();
    final searchArgs = <Object?>[];
    final clause = _partialSearchClause(
      search, ['b.name', 'w.name', 'p.name', 'dm.kind', 'dm.notes'], searchArgs,
    );
    // Legacy null-station movements may only be displayed when there is
    // exactly one station; never attribute ambiguous old rows in multi-station DBs.
    const stationFilter = "(dm.station_id=? OR (dm.station_id IS NULL AND (SELECT COUNT(*) FROM stations)=1))";
    final where = clause.isEmpty
        ? ' WHERE $stationFilter'
        : ' WHERE $stationFilter AND ($clause)';
    return db.rawQuery(
      "SELECT dm.*,COALESCE(b.name,w.name,p.name) beneficiary_name,EXISTS(SELECT 1 FROM diesel_movements r WHERE r.reversal_of=dm.id) cancelled FROM diesel_movements dm LEFT JOIN beneficiaries b ON b.id=dm.beneficiary_id LEFT JOIN workers w ON w.id=dm.worker_id LEFT JOIN partners p ON p.id=dm.partner_id$where ORDER BY dm.date DESC,dm.id DESC",
      [stationId, ...searchArgs],
    );
  }
  Future<List<Map<String, Object?>>> payments() => db.rawQuery(
    '''SELECT p.*,COALESCE(b.name,COALESCE(w.name,pt.name)) party_name,
              pm.name method_name,c.name cashbox_name,
              CASE WHEN p.beneficiary_id IS NOT NULL THEN 'receipt' ELSE 'payment' END movement_type
       FROM payments p LEFT JOIN beneficiaries b ON b.id=p.beneficiary_id
       LEFT JOIN workers w ON w.id=p.worker_id LEFT JOIN partners pt ON pt.id=p.partner_id
       JOIN payment_methods pm ON pm.id=p.payment_method_id
       JOIN cashboxes c ON c.id=p.cashbox_id ORDER BY p.date DESC''',
  );
  Future<List<Map<String, Object?>>> expenses({String search = ''}) {
    final args = <Object?>[];
    final clause = _partialSearchClause(search, ['title', 'category', 'category_name_snapshot'], args);
    final where = clause.isEmpty ? '' : ' WHERE $clause';
    return db.rawQuery(
      'SELECT * FROM expenses$where ORDER BY date DESC',
      args,
    );
  }

  /// Station-scoped custom expense categories. Mutations pass through the
  /// transaction wrapper so global identities and sync outbox events are atomic.
  Future<List<Map<String, Object?>>> expenseCategories({bool includeInactive = true}) async {
    final stationId = await accounting.currentStationId();
    return db.rawQuery(
      'SELECT * FROM expense_categories WHERE station_id=? ${includeInactive ? '' : 'AND active=1'} ORDER BY active DESC,name',
      [stationId],
    );
  }

  Future<int> createExpenseCategory({
    required String name,
    required String inputType,
    int? hourlyRate,
    String? dailyRule,
    int? dailyAmount,
    int? paymentMethodId,
    int? cashboxId,
    DateTime? accrualStartDate,
    String expenseAccountCode = '5030',
  }) async {
    final cleanName = name.trim();
    if (cleanName.isEmpty) throw ArgumentError('اسم الفئة مطلوب');
    if (!const {'hourly','manual','daily'}.contains(inputType)) throw ArgumentError('طريقة احتساب الفئة غير صالحة');
    if (hourlyRate != null && hourlyRate < 0) throw ArgumentError('السعر لا يمكن أن يكون سالبًا');
    if (inputType == 'daily' && !const {'always','if_irrigation'}.contains(dailyRule)) throw ArgumentError('شرط الاستحقاق اليومي مطلوب');
    if (inputType == 'daily' && ((dailyAmount ?? 0) <= 0 || paymentMethodId == null || cashboxId == null)) throw ArgumentError('مبلغ الاستحقاق وطريقة الدفع والصندوق مطلوبة');
    final stationId = await accounting.currentStationId();
    final now = DateTime.now().toUtc().toIso8601String();
    return db.transaction((tx) async {
      final duplicate = await tx.query('expense_categories', columns: ['id'],
        where: 'station_id=? AND name=?', whereArgs: [stationId, cleanName], limit: 1);
      if (duplicate.isNotEmpty) throw StateError('اسم الفئة مستخدم مسبقًا');
      return tx.insert('expense_categories', {
        'station_id': stationId, 'name': cleanName, 'input_type': inputType,
        'hourly_rate': inputType == 'hourly' ? hourlyRate : null,
        'daily_rule': inputType == 'daily' ? dailyRule : null,
        'daily_amount': inputType == 'daily' ? dailyAmount : null,
        'payment_method_id': inputType == 'daily' ? paymentMethodId : null,
        'cashbox_id': inputType == 'daily' ? cashboxId : null,
        'accrual_start_date': inputType == 'daily'
            ? (accrualStartDate ?? DateTime.now()).toIso8601String().substring(0, 10)
            : null,
        'expense_account_code': expenseAccountCode, 'active': 1,
        'created_at': now, 'updated_at': now,
      });
    }, captureSyncTables: const {'expense_categories'});
  }

  Future<void> updateExpenseCategory(
    int id, {
    required String name,
    required String inputType,
    int? hourlyRate,
    String? dailyRule,
    int? dailyAmount,
    int? paymentMethodId,
    int? cashboxId,
    DateTime? accrualStartDate,
    required String expenseAccountCode,
    required bool active,
  }) async {
    final cleanName = name.trim();
    if (cleanName.isEmpty) throw ArgumentError('اسم الفئة مطلوب');
    if (!const {'hourly','manual','daily'}.contains(inputType)) throw ArgumentError('طريقة احتساب الفئة غير صالحة');
    if (hourlyRate != null && hourlyRate < 0) throw ArgumentError('السعر لا يمكن أن يكون سالبًا');
    if (inputType == 'daily' && !const {'always','if_irrigation'}.contains(dailyRule)) throw ArgumentError('شرط الاستحقاق اليومي مطلوب');
    if (inputType == 'daily' && ((dailyAmount ?? 0) <= 0 || paymentMethodId == null || cashboxId == null)) throw ArgumentError('مبلغ الاستحقاق وطريقة الدفع والصندوق مطلوبة');
    final stationId = await accounting.currentStationId();
    await db.transaction((tx) async {
      final existing = await tx.query('expense_categories',
        where: 'id=? AND station_id=?', whereArgs: [id, stationId], limit: 1);
      if (existing.isEmpty) throw StateError('فئة المصروف غير موجودة في المحطة الحالية');
      final duplicate = await tx.query('expense_categories', columns: ['id'],
        where: 'station_id=? AND name=? AND id!=?', whereArgs: [stationId, cleanName, id], limit: 1);
      if (duplicate.isNotEmpty) throw StateError('اسم الفئة مستخدم مسبقًا');
      await tx.update('expense_categories', {
        'name': cleanName, 'input_type': inputType,
        'hourly_rate': inputType == 'hourly' ? hourlyRate : null,
        'daily_rule': inputType == 'daily' ? dailyRule : null,
        'daily_amount': inputType == 'daily' ? dailyAmount : null,
        'payment_method_id': inputType == 'daily' ? paymentMethodId : null,
        'cashbox_id': inputType == 'daily' ? cashboxId : null,
        'accrual_start_date': inputType == 'daily'
            ? (accrualStartDate ??
                DateTime.tryParse('${existing.first['accrual_start_date'] ?? existing.first['created_at']}') ??
                DateTime.now()).toIso8601String().substring(0, 10)
            : null,
        'expense_account_code': expenseAccountCode, 'active': active ? 1 : 0,
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      }, where: 'id=? AND station_id=?', whereArgs: [id, stationId]);
    }, captureSyncTables: const {'expense_categories'});
  }
  
  Future<List<Map<String, Object?>>> expenseDetails({DateTime? from, DateTime? to, String? category, String? status, String? expenseSystemType}) async {
    final args=<Object?>[];var w='1=1';
    final stationType = (await settings())['system_type'] ?? 'diesel';
    if(from!=null){w+=' AND e.date>=?';args.add(from.toIso8601String());}
    if(to!=null){w+=' AND e.date<?';args.add(to.add(const Duration(days:1)).toIso8601String());}
    if(category!=null){w+=' AND e.category=?';args.add(category);}
    if(status!=null){w+=' AND e.status=?';args.add(status);}
    // In diesel/solar-only stations expenses are stored as shared because
    // there is no second station source; source report means station expenses.
    // In hybrid stations include explicitly selected source costs plus legacy
    // shared/null rows so the detail cards do not silently show zero.
    if(expenseSystemType!=null && expenseSystemType!='all' && stationType=='equivalent_hybrid'){
      w+=' AND (e.expense_system_type=? OR e.expense_system_type=\'shared\' OR e.expense_system_type IS NULL)';
      args.add(expenseSystemType);
    }
    return db.rawQuery('SELECT e.*,pm.name method_name,c.name cashbox_name FROM expenses e LEFT JOIN payment_methods pm ON pm.id=e.payment_method_id LEFT JOIN cashboxes c ON c.id=e.cashbox_id WHERE $w ORDER BY e.date DESC,e.id DESC',args);
  }
  
  Future<List<Map<String, Object?>>> workers({bool includeInactive = false, String search = ''}) {
    final args = <Object?>[];
    final clauses = <String>[];
    if (!includeInactive) clauses.add('w.active=1');
    final searchClause = _partialSearchClause(search, ['w.name', 'w.phone'], args);
    if (searchClause.isNotEmpty) clauses.add(searchClause);
    final where = clauses.isEmpty ? '' : 'WHERE ${clauses.join(' AND ')}';
    return db.rawQuery(
      """SELECT w.*, ${BalanceSql.workerPersonal('w')} balance,
        (SELECT MAX(date(COALESCE(NULLIF(i.date,''),i.start_datetime)))
         FROM irrigations i WHERE i.worker_id=w.id
           AND i.station_id=w.station_id AND i.status!='cancelled') last_irrigation_date
        FROM workers w $where ORDER BY w.name""",
      args,
    );
  }

  // تم التصحيح: إزالة args:
  Future<Map<String, Object?>> partyFinancialSummary(String kind, int id) async {
    if (kind == 'beneficiary') {
      final rows = await db.rawQuery('''
        SELECT
          COALESCE((SELECT SUM(i.minutes) FROM irrigations i
            WHERE i.beneficiary_id=? AND i.status!='cancelled'),0) irrigation_minutes,
          COALESCE((SELECT SUM(i.total_amount) FROM irrigations i
            WHERE i.beneficiary_id=? AND i.status!='cancelled'),0) irrigation_total,
          0 earnings,
          COALESCE((SELECT SUM(p.amount) FROM payments p
            WHERE p.beneficiary_id=? AND p.status='posted'),0) paid,
          (${BalanceSql.beneficiary('b')}) balance
        FROM beneficiaries b WHERE b.id=?
      ''', [id, id, id, id]);
      if (rows.isEmpty) {
        return {'irrigation_minutes': 0, 'irrigation_total': 0, 'earnings': 0, 'paid': 0, 'balance': 0};
      }
      return rows.first;
    }
    final isWorker = kind == 'worker';
    if (!isWorker && kind != 'partner') throw ArgumentError('نوع الطرف غير مدعوم: $kind');
    final table = isWorker ? 'workers' : 'partners';
    final idColumn = isWorker ? 'i.worker_id' : 'i.partner_id';
    final earningTypes = isWorker
        ? "('worker','worker_entitlement')"
        : "('partner','share_accrual','partner_profit_adjustment')";
    final personalAccountWhere = isWorker
        ? "(a.code='2100.W'||x.id OR (a.code='2100' AND jl.worker_id=x.id))"
        : "(a.code='2200.P'||x.id OR (a.code='2200' AND jl.partner_id=x.id))";
    final paymentPartyColumn = isWorker ? 'p.worker_id' : 'p.partner_id';
    final rows = await db.rawQuery('''
      SELECT
        COALESCE((SELECT SUM(i.minutes) FROM irrigations i WHERE $idColumn=? AND i.status!='cancelled'),0) irrigation_minutes,
        COALESCE((SELECT SUM(i.total_amount) FROM irrigations i WHERE $idColumn=? AND i.status!='cancelled'),0) irrigation_total,
        COALESCE((SELECT SUM(jl.credit-jl.debit)
          FROM journal_lines jl
          JOIN journal_entries je ON je.id=jl.journal_entry_id
          JOIN accounts a ON a.id=jl.account_id
          LEFT JOIN journal_entries original ON je.reference_type='reversal' AND je.reference_id=original.id
          WHERE $personalAccountWhere AND je.status='posted'
            AND (je.reference_type IN $earningTypes
              OR (je.reference_type='reversal' AND original.reference_type IN $earningTypes))),0) earnings,
        COALESCE((SELECT SUM(p.amount) FROM payments p
          WHERE p.status='posted' AND $paymentPartyColumn=x.id),0) paid,
        COALESCE((SELECT SUM(jl.credit-jl.debit)
          FROM journal_lines jl JOIN journal_entries je ON je.id=jl.journal_entry_id JOIN accounts a ON a.id=jl.account_id
          WHERE $personalAccountWhere AND je.status='posted'),0) balance
      FROM $table x WHERE x.id=?
    ''', [id, id, id]);
    if (rows.isEmpty) return {'irrigation_minutes': 0, 'irrigation_total': 0, 'earnings': 0, 'paid': 0, 'balance': 0};
    // Keep the summary aligned with the party balance service, including legacy
    // subledger-only databases. Cancelled payments/accruals must not remain in totals.
    final personalCode = isWorker ? '2100.W$id' : '2200.P$id';
    final legacyCode = isWorker ? '2100' : '2200';
    final partyColumn = isWorker ? 'worker_id' : 'partner_id';
    final glCountRows = await db.rawQuery(
      "SELECT COUNT(jl.id) n FROM journal_lines jl JOIN journal_entries je ON je.id=jl.journal_entry_id JOIN accounts a ON a.id=jl.account_id WHERE je.status='posted' AND (a.code=? OR (a.code=? AND jl.$partyColumn=?))",
      [personalCode, legacyCode, id],
    );
    final hasLedger = ((glCountRows.first['n'] as num?)?.toInt() ?? 0) > 0;
    var earnings = (rows.first['earnings'] as num?)?.round() ?? 0;
    var paid = (rows.first['paid'] as num?)?.round() ?? 0;
    if (!hasLedger && isWorker) {
      final legacy = await db.rawQuery(
        "SELECT wt.*,i.party_type irrigation_party_type FROM worker_transactions wt LEFT JOIN irrigations i ON wt.reference_type='irrigation' AND i.id=wt.reference_id WHERE wt.worker_id=?",
        [id],
      );
      earnings = 0;
      paid = 0;
      for (final row in legacy) {
        final type = '${row['type'] ?? ''}';
        final amount = (row['amount'] as num?)?.round() ?? 0;
        final notes = '${row['notes'] ?? ''}';
        if (['accrual', 'salary', 'worker_entitlement'].contains(type)) {
          earnings += amount;
        } else if (type == 'irrigation' &&
            !notes.startsWith('خصم قيمة سقاية') &&
            (notes.startsWith('استحقاق') || row['irrigation_party_type'] != 'worker')) {
          earnings += amount;
        } else if (type == 'irrigation_reversal' && notes.startsWith('عكس استحقاق العامل')) {
          earnings -= amount;
        }
        if (type == 'payment') paid += amount;
        if (type == 'payment_reversal') paid -= amount;
      }
    } else if (!hasLedger && !isWorker) {
      final legacy = await db.query(
        'partner_transactions',
        where: 'partner_id=?',
        whereArgs: [id],
      );
      earnings = 0;
      paid = 0;
      for (final row in legacy) {
        final type = '${row['type'] ?? ''}';
        final amount = (row['amount'] as num?)?.round() ?? 0;
        final notes = '${row['notes'] ?? ''}';
        if (type == 'share_accrual' || type == 'contribution') earnings += amount;
        if (type == 'share_adjustment') earnings -= amount;
        if (type == 'share_adjustment_reversal') earnings += amount;
        if (type == 'irrigation_reversal' && notes.startsWith('عكس نصيب الشريك')) {
          earnings -= amount;
        }
        if (type == 'payment') paid += amount;
        if (type == 'payment_reversal') paid -= amount;
      }
    }
    final currentBalance = isWorker
        ? (await accounting.workerBalance(id))['balance'] ?? 0
        : (await accounting.partnerBalance(id))['balance'] ?? 0;
    return {
      ...rows.first,
      'earnings': earnings,
      'paid': paid,
      'balance': currentBalance,
    };
  }

  // تم التصحيح: استخدام rawQuery وحذف args:
  Future<List<Map<String, Object?>>> partyIrrigations(String kind, int id) async {
    final where = switch (kind) {
      'worker' => 'i.worker_id=?',
      'partner' => 'i.partner_id=?',
      _ => 'i.beneficiary_id=?',
    };
    return db.rawQuery('''
      SELECT i.id,i.date,CASE WHEN COALESCE(i.is_quick,0)=1 THEN NULL ELSE i.start_datetime END start_datetime,
             CASE WHEN COALESCE(i.is_quick,0)=1 THEN NULL ELSE i.end_datetime END end_datetime,
             i.minutes,i.cloud_minutes,i.chargeable_minutes,i.total_amount,i.paid_amount,i.system_type,
             COALESCE(NULLIF(i.hybrid_source,''),CASE
               WHEN i.system_type='diesel' THEN 'diesel'
               WHEN i.system_type='solar' THEN 'solar'
               ELSE NULL END) hybrid_source,
             i.party_type,i.status,
             COALESCE(b.name,w.name,p.name) party_name,
             COALESCE(i.notes,'') notes
      FROM irrigations i
      LEFT JOIN beneficiaries b ON b.id=i.beneficiary_id
      LEFT JOIN workers w ON w.id=i.worker_id
      LEFT JOIN partners p ON p.id=i.partner_id
      WHERE $where AND i.status!='cancelled'
      ORDER BY i.start_datetime DESC''', [id]);
  }

  Future<List<Map<String, Object?>>> workerTransactions(int id) async {
    final ledgerRows = await _ledgerPartyTransactions(
      accountCode: '2100.W$id',
      partyColumn: null,
      id: id,
      legacyAccountCode: '2100',
    );
    if (ledgerRows.isNotEmpty) {
      final debtRows = await db.query('worker_transactions',
        columns: ['id','reference_id','amount','notes'],
        where: "worker_id=? AND reference_type='previous_debt' AND type='previous_receivable'",
        whereArgs: [id]);
      final activeDebts = <int, Map<String,Object?>>{
        for (final debt in debtRows)
          if (debt['reference_id'] is num)
            (debt['reference_id'] as num).toInt(): debt,
      };
      return ledgerRows.map((row) {
        final currentDebt = activeDebts[(row['journal_entry_id'] as num?)?.toInt()];
        final detail = <String,Object?>{
          ...row,
          if (currentDebt != null) 'previous_debt_transaction_id': currentDebt['id'],
          if (currentDebt != null) 'previous_debt_amount': currentDebt['amount'],
          if (currentDebt != null) 'previous_debt_notes': currentDebt['notes'],
        };
        final note = '${row['payment_notes'] ?? row['transaction_notes'] ?? row['notes'] ?? row['memo'] ?? ''}'.trim();
        final methodName = '${row['payment_method_name'] ?? ''}'.trim();
        final isPayment = row['type'] == 'payment' || row['type'] == 'worker_payment';
        if (!isPayment) return detail;
        final paymentDescription = [
          if (note.isNotEmpty) note,
          if (methodName.isNotEmpty) 'طريقة الدفع: $methodName',
        ].join(' — ');
        if (paymentDescription.isNotEmpty) {
          return {
            ...detail,
            'type': note.isNotEmpty ? 'payment_note' : 'payment',
            'notes': note,
            'description': 'صرف - $paymentDescription',
          };
        }
        return {...detail, 'type': 'payment', 'description': 'صرف'};
      }).toList();
    }

    final sourceRows = await db.rawQuery(
      "SELECT wt.*,i.party_type irrigation_party_type FROM worker_transactions wt "
      "LEFT JOIN irrigations i ON wt.reference_type='irrigation' AND i.id=wt.reference_id "
      "WHERE wt.worker_id=? ORDER BY wt.date ASC,wt.id ASC",
      [id],
    );
    final rows = <Map<String, Object?>>[];
    var running = 0;
    for (final row in sourceRows) {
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
      running += signed;
      rows.add({
        ...row,
        'journal_entry_id': null,
        'journal_line_id': null,
        'type': type == 'payment' && notes.trim().isNotEmpty
            ? 'payment_note'
            : type,
        'description': type == 'previous_receivable'
            ? (notes.trim().isEmpty
                ? 'إضافة مديونية سابقة'
                : 'إضافة مديونية سابقة - ${notes.trim()}')
            : type == 'payment'
                ? (notes.trim().isNotEmpty ? 'صرف - ${notes.trim()}' : 'صرف')
                : notes.trim().isNotEmpty
                ? notes.trim()
                : switch (type) {
                'accrual' || 'salary' || 'worker_entitlement' => 'استحقاق عامل',
                'payment' => 'صرف',
                'payment_reversal' => 'عكس صرف عامل',
                'irrigation' => 'حركة سقاية للعامل',
                'irrigation_reversal' => 'عكس حركة سقاية',
                'opening_balance' => 'رصيد افتتاحي للعامل',
                _ => 'حركة عامل',
              },
        'amount': signed.abs(),
        'signed_amount': signed,
        'balance': running,
        'lah': signed > 0 ? signed : 0,
        'alayh': signed < 0 ? -signed : 0,
      });
    }
    return rows.reversed.toList();
  }

  Future<List<Map<String, Object?>>> partnerTransactions(int id) async {
    await accounting.ensureSharedExpensePartnerAllocations();
    final ledgerRows = await _ledgerPartyTransactions(
      accountCode: '2200.P$id',
      partyColumn: null,
      id: id,
      legacyAccountCode: '2200',
      legacyPartyColumn: 'partner_id',
    );
    // بعض قواعد البيانات القديمة تحتوي حركات الشريك التشغيلية قبل اكتمال
    // ترحيلها إلى الأستاذ. لا نخلط المصدرين إذا كان الأستاذ يحتوي حركات؛
    // نستخدم السجل التشغيلي فقط كمسار استعادة عندما يكون كشف الأستاذ فارغًا.
    if (ledgerRows.isNotEmpty) {
      final debtRows = await db.query('partner_transactions',
        columns: ['id','reference_id','amount','notes'],
        where: "partner_id=? AND reference_type='previous_debt' AND type='previous_receivable'",
        whereArgs: [id]);
      final activeDebts = <int, Map<String,Object?>>{
        for (final debt in debtRows)
          if (debt['reference_id'] is num)
            (debt['reference_id'] as num).toInt(): debt,
      };
      return ledgerRows.map((row) {
        final currentDebt = activeDebts[(row['journal_entry_id'] as num?)?.toInt()];
        final detail = <String,Object?>{
          ...row,
          if (currentDebt != null) 'previous_debt_transaction_id': currentDebt['id'],
          if (currentDebt != null) 'previous_debt_amount': currentDebt['amount'],
          if (currentDebt != null) 'previous_debt_notes': currentDebt['notes'],
        };
        if (row['type'] != 'payment') return detail;
        final note = '${row['payment_notes'] ?? row['memo'] ?? row['notes'] ?? ''}'.trim();
        final methodName = '${row['payment_method_name'] ?? ''}'.trim();
        final details = [
          if (note.isNotEmpty) note,
          if (methodName.isNotEmpty) 'طريقة الدفع: $methodName',
        ].join(' — ');
        return {...detail, 'description': details.isEmpty ? 'صرف' : 'صرف - $details'};
      }).toList();
    }

    final sourceRows = await db.rawQuery('''
      SELECT pt.id, pt.date, pt.type, pt.amount, pt.reference_type,
             pt.reference_id, pt.notes,
             CASE WHEN pt.type='irrigation_reversal'
                       AND COALESCE(pt.notes,'') LIKE 'عكس سقاية الشريك%'
                  THEN 1 ELSE 0 END reversal_of_direct_irrigation
      FROM partner_transactions pt
      WHERE pt.partner_id=?
      ORDER BY pt.date ASC, pt.id ASC
    ''', [id]);
    final rows = <Map<String, Object?>>[];
    var running = 0;
    for (final row in sourceRows) {
      final type = '${row['type'] ?? ''}';
      final amount = (row['amount'] as num?)?.round() ?? 0;
      final signed = switch (type) {
        'share_accrual' || 'opening_balance' || 'contribution' || 'share_adjustment_reversal' => amount,
        'previous_receivable' => -amount,
        'payment' || 'irrigation' || 'share_adjustment' => -amount,
        'irrigation_reversal' =>
          (row['reversal_of_direct_irrigation'] as num?)?.toInt() == 1
              ? amount
              : -amount,
        _ => 0,
      };
      running += signed;
      final note = '${row['notes'] ?? ''}'.trim();
      final partnerShareReversal = type == 'irrigation_reversal' &&
          (note.startsWith('عكس نصيب الشريك') ||
           note.startsWith('عكس حصة الشريك السابقة'));
      rows.add({
        ...row,
        'journal_entry_id': null,
        'journal_line_id': null,
        'description': type == 'previous_receivable'
            ? (note.isEmpty
                ? 'إضافة مديونية سابقة'
                : 'إضافة مديونية سابقة - $note')
            : type == 'payment'
                ? (note.isEmpty ? 'صرف' : 'صرف - $note')
                : note.isNotEmpty ? note : switch (type) {
          'share_accrual' => 'استحقاق أرباح',
          'payment' => 'صرف',
          'irrigation' => 'سقاية على حساب الشريك',
          'share_adjustment' => 'تسوية حصة الشريك',
          'share_adjustment_reversal' => 'عكس تسوية حصة الشريك',
          'irrigation_reversal' => 'عكس سقاية',
          _ => 'حركة شريك',
        },
        'amount': signed.abs(),
        'signed_amount': signed,
        'partner_share_reversal': partnerShareReversal,
        'balance': running,
        'lah': signed > 0 ? signed : 0,
        'alayh': signed < 0 ? -signed : 0,
      });
    }
    return rows.reversed.toList();
  }

  Future<List<Map<String, Object?>>> _ledgerPartyTransactions({required String accountCode, required String? partyColumn, required int id, String? legacyAccountCode, String? legacyPartyColumn}) async {
    final partyFilter = partyColumn == null
        ? "(a.code=? OR (a.code=? AND jl.${legacyPartyColumn ?? 'worker_id'}=?))"
        : "a.code=? AND jl.$partyColumn=?";
    final args = partyColumn == null ? [accountCode, legacyAccountCode, id] : [accountCode, id];
    final rows = await db.rawQuery('''
      SELECT je.id journal_entry_id,jl.id journal_line_id,je.date,je.description,je.reference_type,je.reference_id,jl.debit,jl.credit,jl.memo,p.notes payment_notes,pm.name payment_method_name,pt.reference_type partner_tx_reference_type,pt.type partner_tx_type,pt.ownership_snapshot partner_ownership_snapshot,pt.notes partner_transaction_notes,original_je.reference_id original_partner_tx_id,
        (SELECT rev_pt.type FROM partner_transactions rev_pt
         JOIN partner_transactions original_pt
           ON original_pt.id=original_je.reference_id
         WHERE je.reference_type='reversal' AND rev_pt.partner_id=jl.partner_id
           AND rev_pt.type='irrigation_reversal'
           AND (
             (rev_pt.reference_type='irrigation_edit'
               AND rev_pt.reference_id=original_pt.id)
             OR
             (rev_pt.reference_type='irrigation_cancel'
               AND rev_pt.reference_id=original_pt.reference_id)
           )
         ORDER BY rev_pt.id DESC LIMIT 1) partner_reversal_tx_type,
        (SELECT rev_pt.notes FROM partner_transactions rev_pt
         JOIN partner_transactions original_pt
           ON original_pt.id=original_je.reference_id
         WHERE je.reference_type='reversal' AND rev_pt.partner_id=jl.partner_id
           AND rev_pt.type='irrigation_reversal'
           AND (
             (rev_pt.reference_type='irrigation_edit'
               AND rev_pt.reference_id=original_pt.id)
             OR
             (rev_pt.reference_type='irrigation_cancel'
               AND rev_pt.reference_id=original_pt.reference_id)
           )
         ORDER BY rev_pt.id DESC LIMIT 1) partner_reversal_notes,
        CASE WHEN EXISTS (SELECT 1 FROM journal_entries rev WHERE rev.reference_type='reversal' AND rev.reference_id=je.id AND rev.status='posted') THEN 1 ELSE 0 END is_reversed
      FROM journal_entries je JOIN journal_lines jl ON jl.journal_entry_id=je.id JOIN accounts a ON a.id=jl.account_id
      LEFT JOIN partner_transactions pt ON je.reference_type='partner' AND pt.id=je.reference_id
      LEFT JOIN journal_entries original_je ON je.reference_type='reversal' AND original_je.id=je.reference_id
      LEFT JOIN payments p ON p.id=je.reference_id AND je.reference_type IN ('payment','worker_payment')
      LEFT JOIN expenses exp ON exp.id=je.reference_id AND je.reference_type IN ('expense','petty_expense')
      LEFT JOIN expenses original_exp ON original_exp.id=original_je.reference_id
        AND original_je.reference_type IN ('expense','petty_expense')
      LEFT JOIN payment_methods pm ON pm.id=COALESCE(p.payment_method_id,exp.payment_method_id)
      WHERE $partyFilter AND je.status='posted'
        AND NOT (
          (je.reference_type IN ('expense','petty_expense') AND exp.status='cancelled')
          OR (je.reference_type='reversal'
            AND original_je.reference_type IN ('expense','petty_expense')
            AND original_exp.status='cancelled')
        )
      ORDER BY je.date ASC,je.id ASC,jl.id ASC''', args);
    var running=0; final out=<Map<String,Object?>>[];
    for (final row in rows) {
      final debit=(row['debit'] as num?)?.round() ?? 0, credit=(row['credit'] as num?)?.round() ?? 0, signed=credit-debit;
      running += signed; final ref='${row['reference_type']}';
      final originalDescription = '${row['description'] ?? ''}';
      final correctedDebt = originalDescription.startsWith('مديونية مصححة على ');
      // Partner opening entitlements are posted as partner_opening entries
      // with a credit balance and the description "مستحقات سابقة لـالشريك".
      // Treat them as prior-period partner entitlements, not generic opening
      // balances, so statement totals include the credit movement.
      final priorPartnerEntitlement =
          originalDescription.startsWith('مستحقات سابقة لـالشريك ');
      final priorDebt = originalDescription.startsWith('مديونية سابقة على ') ||
          correctedDebt || priorPartnerEntitlement;
      final standaloneShare = ref == 'partner' && row['partner_tx_reference_type'] == 'standalone_share';
      final memo = '${row['memo'] ?? ''}'.trim();
      final partnerNote = '${row['partner_transaction_notes'] ?? ''}'.trim();
      final isLinkedPartnerShareReversal =
          ref == 'reversal' &&
          row['partner_reversal_tx_type'] == 'irrigation_reversal';
      // The linked transaction reference is authoritative; notes are display
      // text and must not determine whether a posted reversal is recognized.
      final partnerShareReversal =
          (ref == 'partner' &&
              row['partner_tx_type'] == 'irrigation_reversal') ||
          isLinkedPartnerShareReversal;
      final type = partnerShareReversal
          ? 'irrigation_reversal'
          : switch(ref){'payment'=>'payment','worker_payment'=>'payment','worker'=>'accrual','partner'=>'share_accrual','worker_opening'||'partner_opening'=> priorDebt ? 'previous_receivable' : 'opening_balance',_=>ref};
      final baseDescription = type == 'previous_receivable'
          ? '${priorPartnerEntitlement ? 'مستحقات سابقة للشريك' : correctedDebt ? 'تصحيح مديونية سابقة' : 'إضافة مديونية سابقة'}${memo.isEmpty ? '' : ' - $memo'}'
          : '${row['memo'] ?? row['description'] ?? ''}';
      final methodName = '${row['payment_method_name'] ?? ''}'.trim();
      final description = methodName.isEmpty ? baseDescription : '$baseDescription — طريقة الدفع: $methodName';
      out.add({...row,'type':type,'standalone_share':standaloneShare,'partner_ownership_snapshot':row['partner_ownership_snapshot'],'amount':signed.abs(),'signed_amount':signed,'description':standaloneShare && partnerNote.isNotEmpty ? partnerNote : description,'notes':standaloneShare ? partnerNote : memo,'partner_share_reversal':partnerShareReversal,'balance':running,'lah':signed>0?signed:0,'alayh':signed<0?-signed:0});
    }
    return out.reversed.toList();
  }

  Future<int> createWorker({
    required String name,
    required String payType,
    int fixedSalary = 0,
    int hourlyRate = 0,
    double percentageRate = 0,
    String? phone,
    String? title,
    int opening = 0,
    int? userId,
    double? dieselLitersPerHour,
    String sourceAffiliation = 'shared',
    String? solarPayType,
    int? solarFixedSalary,
    int? solarHourlyRate,
    double? solarPercentageRate,
    String? dieselPayType,
    int? dieselFixedSalary,
    int? dieselHourlyRate,
    double? dieselPercentageRate,
    String? jerba,
    DateTime? entitlementStartDate,
    int? partnerHourlyRate,
  }) async {
    PartyDieselRate.validate(dieselLitersPerHour);
    if (partnerHourlyRate != null && partnerHourlyRate < 0) throw ArgumentError('سعر الساعة الخاص بالشركاء لا يمكن أن يكون سالبًا');
    if (name.trim().isEmpty) throw ArgumentError('اسم العامل مطلوب');
    if (!{'fixed', 'hourly', 'percentage'}.contains(payType)) {
      throw ArgumentError('نوع أجر العامل غير صالح');
    }
    if (fixedSalary < 0 || hourlyRate < 0) {
      throw ArgumentError('الراتب الثابت وأجر الساعة لا يمكن أن يكونا سالبين');
    }
    if (percentageRate < 0 || percentageRate > 100) {
      throw ArgumentError('نسبة أجر العامل يجب أن تكون بين صفر و100');
    }
    if (!{'solar', 'diesel', 'shared'}.contains(sourceAffiliation)) throw ArgumentError('مصدر استحقاق العامل غير صالح');
      // Existing callers that only provide legacy wage fields retain the old
      // validation contract. The hybrid UI sends source-specific fields for
      // both solar and diesel, so validate each independent wage configuration.
      final hasSourceSpecificWages = solarPayType != null ||
          solarFixedSalary != null || solarHourlyRate != null ||
          solarPercentageRate != null || dieselPayType != null ||
          dieselFixedSalary != null || dieselHourlyRate != null ||
          dieselPercentageRate != null;
      if (hasSourceSpecificWages) {
        for (final src in ['solar','diesel']) {
          final mode = src == 'solar' ? (solarPayType ?? payType) : (dieselPayType ?? payType);
          final fixed = src == 'solar' ? (solarFixedSalary ?? fixedSalary) : (dieselFixedSalary ?? fixedSalary);
          final hourly = src == 'solar' ? (solarHourlyRate ?? hourlyRate) : (dieselHourlyRate ?? hourlyRate);
          final pct = src == 'solar' ? (solarPercentageRate ?? percentageRate) : (dieselPercentageRate ?? percentageRate);
          if (!{'fixed','hourly','percentage','hourly_percentage','hourly_fixed','percentage_fixed'}.contains(mode)) throw ArgumentError('نوع أجر $src غير صالح');
          if (mode.contains('fixed') && fixed <= 0) throw ArgumentError('راتب $src الثابت يجب أن يكون موجبًا');
          if (mode.contains('hourly') && hourly <= 0) throw ArgumentError('سعر $src بالساعة يجب أن يكون موجبًا');
          if (mode.contains('percentage') && (pct <= 0 || pct > 100)) throw ArgumentError('نسبة $src يجب أن تكون بين صفر و100');
        }
      }

    final stationId = await accounting.currentStationId();
    final id = await db.transaction((tx) async {
      final newId = await tx.insert('workers', {
        'station_id': stationId,
        'name': name.trim(),
        'diesel_liters_per_hour': dieselLitersPerHour,
        'partner_hourly_rate': partnerHourlyRate,
        'phone': phone,
        'jerba_number': jerba,
        'job_title': title,
        'pay_type': payType,
        'source_affiliation': sourceAffiliation,
        'fixed_salary': fixedSalary,
        'hourly_rate': hourlyRate,
        'percentage_rate': percentageRate,
        'entitlement_start_date': entitlementStartDate?.toIso8601String(),
        'solar_pay_type': solarPayType ?? payType, 'solar_fixed_salary': solarFixedSalary ?? fixedSalary, 'solar_hourly_rate': solarHourlyRate ?? hourlyRate, 'solar_percentage_rate': solarPercentageRate ?? percentageRate,
        'diesel_pay_type': dieselPayType ?? payType, 'diesel_fixed_salary': dieselFixedSalary ?? fixedSalary, 'diesel_hourly_rate': dieselHourlyRate ?? hourlyRate, 'diesel_percentage_rate': dieselPercentageRate ?? percentageRate,
        'opening_balance': opening,
        'active': 1,
      });
      await accounting.postPartyOpeningTx(
        tx,
        kind: 'worker',
        id: newId,
        name: name.trim(),
        amount: opening,
        userId: userId,
      );
      return newId;
    });
    await db.audit(
      userId: userId,
      operation: 'create',
      table: 'workers',
      recordId: id,
      newValues: {'name': name, 'pay_type': payType},
    );
    return id;
  }

  static const Set<String> _workerEditable = {
    'diesel_liters_per_hour',
    'partner_hourly_rate',
    'jerba_number',
    'name', 'phone', 'job_title', 'pay_type', 'source_affiliation', 'fixed_salary', 'hourly_rate',
    'percentage_rate', 'solar_pay_type', 'solar_fixed_salary', 'solar_hourly_rate', 'solar_percentage_rate', 'diesel_pay_type', 'diesel_fixed_salary', 'diesel_hourly_rate', 'diesel_percentage_rate', 'notes',
  };
  static const Set<String> _partnerEditable = {
    'diesel_liters_per_hour',
    'partner_hourly_rate',
    'jerba_number',
    'name', 'phone', 'ownership_mode', 'shares_count', 'ownership_percentage',
    'notes',
  };

  Future<void> updateWorker(int id, Map<String,Object?> values, int? userId) async {
    if (values.containsKey('diesel_liters_per_hour')) {
      PartyDieselRate.validate(values['diesel_liters_per_hour']);
    }
    final partnerRate = values['partner_hourly_rate'];
    if (values.containsKey('partner_hourly_rate') && partnerRate != null && (partnerRate is! num || partnerRate < 0 || partnerRate != partnerRate.roundToDouble())) throw ArgumentError('سعر الساعة الخاص بالشركاء غير صالح');
    final unknown = values.keys.where((k) => !_workerEditable.contains(k));
    if (unknown.isNotEmpty) throw ArgumentError('حقول غير قابلة للتعديل: ${unknown.join('، ')}');
    if (values.containsKey('name') && '${values['name']}'.trim().isEmpty) {
      throw ArgumentError('اسم العامل مطلوب');
    }
    await db.transaction((tx) async {
      final found = await tx.query('workers', where: 'id=?', whereArgs: [id], limit: 1);
      if (found.isEmpty) throw StateError('العامل غير موجود');
      final old = found.first;
      final payType = '${values['pay_type'] ?? old['pay_type']}';
      final fixedSalary = (values['fixed_salary'] ?? old['fixed_salary'] ?? 0) as num;
      final hourlyRate = (values['hourly_rate'] ?? old['hourly_rate'] ?? 0) as num;
      final percentageRate = (values['percentage_rate'] ?? old['percentage_rate'] ?? 0) as num;
      if (!{'fixed', 'hourly', 'percentage'}.contains(payType)) {
        throw ArgumentError('نوع أجر العامل غير صالح');
      }
      final source = '${values['source_affiliation'] ?? old['source_affiliation'] ?? 'shared'}';
      if (!{'solar', 'diesel', 'shared'}.contains(source)) throw ArgumentError('مصدر استحقاق العامل غير صالح');
      if (fixedSalary < 0 || hourlyRate < 0) {
        throw ArgumentError('الراتب الثابت وأجر الساعة لا يمكن أن يكونا سالبين');
      }
      if (percentageRate < 0 || percentageRate > 100) {
        throw ArgumentError('نسبة أجر العامل يجب أن تكون بين صفر و100');
      }
      for (final src in ['solar','diesel']) {
        // Legacy non-hybrid edits don't submit source-specific fields; leave their wage validation untouched.
        if (!values.keys.any((key) => key.startsWith('${src}_'))) continue;
        final mode = '${values['${src}_pay_type'] ?? old['${src}_pay_type'] ?? payType}';
        final fixed = (values['${src}_fixed_salary'] ?? old['${src}_fixed_salary'] ?? fixedSalary) as num;
        final hourly = (values['${src}_hourly_rate'] ?? old['${src}_hourly_rate'] ?? hourlyRate) as num;
        final pct = (values['${src}_percentage_rate'] ?? old['${src}_percentage_rate'] ?? percentageRate) as num;
        // Keep legacy workers whose fixed-pay record predates independent source wages valid.
        // Such rows may carry zero source defaults until the owner configures this source.
        if (mode == payType && fixed == 0 && hourly == 0 && pct == 0) continue;
        if (!{'fixed','hourly','percentage','hourly_percentage','hourly_fixed','percentage_fixed'}.contains(mode)) throw ArgumentError('طريقة أجر $src غير صالحة');
        if (mode.contains('fixed') && fixed <= 0) throw ArgumentError('راتب $src الثابت يجب أن يكون موجبًا');
        if (mode.contains('hourly') && hourly <= 0) throw ArgumentError('سعر $src بالساعة يجب أن يكون موجبًا');
        if (mode.contains('percentage') && (pct <= 0 || pct > 100)) throw ArgumentError('نسبة $src يجب أن تكون بين صفر و100');
      }
      await tx.update('workers', values, where: 'id=?', whereArgs: [id]);
      await db.auditTx(
        tx,
        userId: userId,
        operation: 'update',
        table: 'workers',
        recordId: id,
        oldValues: old,
        newValues: values,
      );
    });
  }

  Future<void> deleteWorker(int id, int? userId, String reason) async {
    if (reason.trim().isEmpty) throw ArgumentError('سبب الحذف مطلوب');
    await db.transaction((tx) async {
      final rows = await tx.query('workers', where: 'id=?', whereArgs: [id], limit: 1);
      if (rows.isEmpty) throw StateError('العامل غير موجود');
      final balanceRows = await tx.rawQuery(
        "SELECT COUNT(jl.id) entry_count,COALESCE(SUM(CASE WHEN jl.credit>0 THEN jl.credit ELSE -jl.debit END),0) balance FROM journal_lines jl JOIN journal_entries je ON je.id=jl.journal_entry_id JOIN accounts a ON a.id=jl.account_id WHERE je.status='posted' AND (a.code=? OR (a.code='2100' AND jl.worker_id=?))",
        ['2100.W$id', id],
      );
      var bal = (balanceRows.first['balance'] as num?)?.round() ?? 0;
      if (((balanceRows.first['entry_count'] as num?)?.toInt() ?? 0) == 0) {
        final legacy = await tx.rawQuery(
          "SELECT wt.*,i.party_type irrigation_party_type FROM worker_transactions wt LEFT JOIN irrigations i ON wt.reference_type='irrigation' AND i.id=wt.reference_id WHERE wt.worker_id=? ORDER BY wt.date,wt.id",
          [id],
        );
        bal = 0;
        for (final row in legacy) {
          final type = '${row['type'] ?? ''}';
          final amount = (row['amount'] as num?)?.round() ?? 0;
          final notes = '${row['notes'] ?? ''}';
          bal += switch (type) {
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
        }
      }
      if (bal != 0) {
        throw StateError('لا يمكن حذف عامل رصيده ${AccountingCalculations.partyDueLabel(bal)}؛ سوِّ حسابه أولًا');
      }
      await tx.update('workers', {'active':0}, where: 'id=?', whereArgs: [id]);
      await db.auditTx(
        tx,
        userId: userId,
        operation: 'logical_delete',
        table: 'workers',
        recordId: id,
        oldValues: rows.first,
        reason: reason,
      );
    });
  }
  Future<int?> workerTransaction({
    required int workerId,
    required String type,
    required int amount,
    double hours = 0,
    int rateSnapshot = 0,
    double percentageSnapshot = 0,
    int? cashboxId,
    int? paymentMethodId,
    String? notes,
    int? userId,
  }) async {
    if (amount <= 0) throw ArgumentError('المبلغ يجب أن يكون أكبر من صفر');
    if (type == 'accrual' || type == 'salary') {
      await accounting.createWorkerAccrual(
        workerId: workerId,
        amount: amount,
        date: AppClock.now(),
        hours: hours,
        rateSnapshot: rateSnapshot,
        percentageSnapshot: percentageSnapshot,
        userId: userId,
        memo: notes,
      );
      return null;
    } else if (type == 'payment') {
      final src = await accounting.paymentSource(
        paymentMethodId: paymentMethodId,
        cashboxId: cashboxId,
      );
      return accounting.payWorker(
        workerId: workerId,
        amount: amount,
        paymentMethodId: src['method']!,
        cashboxId: src['cashbox']!,
        userId: userId,
        notes: notes,
      );
    } else {
      throw ArgumentError('نوع حركة العامل غير مدعوم: $type');
    }
  }

  Future<List<Map<String, Object?>>> partners({bool includeInactive = false, String search = ''}) async {
    await accounting.ensureSharedExpensePartnerAllocations();
    final stationId = await accounting.currentStationId();
    final args = <Object?>[stationId];
    final clauses = <String>['p.station_id=?'];
    if (!includeInactive) clauses.add('p.active=1');
    final searchClause = _partialSearchClause(search, ['p.name', 'p.phone'], args);
    if (searchClause.isNotEmpty) clauses.add(searchClause);
    return db.rawQuery(
      """SELECT p.*, ${BalanceSql.partnerPersonal('p')} balance,
        (SELECT MAX(date(COALESCE(NULLIF(i.date,''),i.start_datetime)))
         FROM irrigations i WHERE i.partner_id=p.id
           AND i.station_id=p.station_id AND i.status!='cancelled') last_irrigation_date
        FROM partners p WHERE ${clauses.join(' AND ')} ORDER BY p.name""",
      args,
    );
  }

  Future<int> createPartner({
    required String name,
    required String mode,
    double shares = 0,
    double percentage = 0,
    String? phone,
    int opening = 0,
    int? userId,
    double? dieselLitersPerHour,
    String? jerba,
    DateTime? entitlementStartDate,
    int? partnerHourlyRate,
  }) async {
    PartyDieselRate.validate(dieselLitersPerHour);
    if (partnerHourlyRate != null && partnerHourlyRate < 0) throw ArgumentError('سعر الساعة الخاص بالشركاء لا يمكن أن يكون سالبًا');
    if (name.trim().isEmpty) throw ArgumentError('اسم الشريك مطلوب');
    if (!{'shares','percentage'}.contains(mode)) throw ArgumentError('طريقة توزيع الشريك غير صالحة');
    if (mode == 'shares' &&
        (!shares.isFinite || shares <= 0 || percentage != 0)) {
      throw ArgumentError('عدد حصص الشريك يجب أن يكون رقمًا موجبًا، ويمكن أن يكون كسريًا، دون نسبة ملكية');
    }
    if (mode == 'percentage' && (percentage < 0 || percentage > 100 || shares != 0)) throw ArgumentError('اختر النسبة فقط بين صفر و100');
    final stationId = await accounting.currentStationId();
    final id = await db.transaction((tx) async {
      if (mode == 'percentage') {
        final rows = await tx.rawQuery(
          "SELECT COALESCE(SUM(ownership_percentage),0) total FROM partners WHERE station_id=? AND active=1 AND ownership_mode='percentage'",
          [stationId],
        );
        final existing = (rows.first['total'] as num?)?.toDouble() ?? 0;
        if (existing + percentage > 100.0000001) {
          throw ArgumentError('مجموع نسب ملكية الشركاء النشطين لا يمكن أن يتجاوز 100%');
        }
      }
      final newId = await tx.insert('partners', {
        'station_id': stationId,
        'name': name.trim(),
        'diesel_liters_per_hour': dieselLitersPerHour,
        'partner_hourly_rate': partnerHourlyRate,
        'phone': phone,
        'jerba_number': jerba,
        'ownership_mode': mode,
        'shares_count': mode == 'shares' ? shares : 0,
        'ownership_percentage': mode == 'percentage' ? percentage : 0,
        'entitlement_start_date': entitlementStartDate?.toIso8601String(),
        'opening_balance': opening,
        'active': 1,
      });
      await accounting.postPartyOpeningTx(
        tx,
        kind: 'partner',
        id: newId,
        name: name.trim(),
        amount: opening,
        userId: userId,
      );
      return newId;
    });
    await db.audit(
      userId: userId,
      operation: 'create',
      table: 'partners',
      recordId: id,
      newValues: {'name': name, 'ownership_mode': mode},
    );
    return id;
  }

  Future<void> updatePartner(int id, Map<String,Object?> values, int? userId) async {
    if (values.containsKey('diesel_liters_per_hour')) {
      PartyDieselRate.validate(values['diesel_liters_per_hour']);
    }
    final partnerRate = values['partner_hourly_rate'];
    if (values.containsKey('partner_hourly_rate') && partnerRate != null && (partnerRate is! num || partnerRate < 0 || partnerRate != partnerRate.roundToDouble())) throw ArgumentError('سعر الساعة الخاص بالشركاء غير صالح');
    final unknown = values.keys.where((k) => !_partnerEditable.contains(k));
    if (unknown.isNotEmpty) throw ArgumentError('حقول غير قابلة للتعديل: ${unknown.join('، ')}');
    if (values.containsKey('name') && '${values['name']}'.trim().isEmpty) {
      throw ArgumentError('اسم الشريك مطلوب');
    }
    await db.transaction((tx) async {
      final found = await tx.query('partners', where: 'id=?', whereArgs: [id], limit: 1);
      if (found.isEmpty) throw StateError('الشريك غير موجود');
      final old = found.first;
      final mode = '${values['ownership_mode'] ?? old['ownership_mode']}';
      final shares = (values['shares_count'] ?? old['shares_count'] ?? 0) as num;
      final percentage = (values['ownership_percentage'] ?? old['ownership_percentage'] ?? 0) as num;
      if (!{'shares', 'percentage'}.contains(mode)) {
        throw ArgumentError('طريقة توزيع الشريك غير صالحة');
      }
      if (mode == 'shares' &&
          (!shares.isFinite || shares <= 0 || percentage != 0)) {
        throw ArgumentError('عدد حصص الشريك يجب أن يكون رقمًا موجبًا، ويمكن أن يكون كسريًا، دون نسبة ملكية');
      }
      if (mode == 'percentage' &&
          (percentage < 0 || percentage > 100 || shares != 0)) {
        throw ArgumentError('طريقة النسبة لا تقبل حصصًا، ويجب أن تكون النسبة بين صفر و100');
      }
      if (old['active'] == 1 && mode == 'percentage') {
        final rows = await tx.rawQuery(
          "SELECT COALESCE(SUM(ownership_percentage),0) total FROM partners WHERE station_id=? AND active=1 AND ownership_mode='percentage' AND id<>?",
          [old['station_id'], id],
        );
        final existing = (rows.first['total'] as num?)?.toDouble() ?? 0;
        if (existing + percentage > 100.0000001) {
          throw ArgumentError('مجموع نسب ملكية الشركاء النشطين لا يمكن أن يتجاوز 100%');
        }
      }
      await tx.update('partners', values, where: 'id=?', whereArgs: [id]);
      await db.auditTx(
        tx,
        userId: userId,
        operation: 'update',
        table: 'partners',
        recordId: id,
        oldValues: old,
        newValues: values,
      );
    });
  }

  Future<void> deletePartner(int id, int? userId, String reason) async {
    if (reason.trim().isEmpty) throw ArgumentError('سبب الحذف مطلوب');
    await db.transaction((tx) async {
      final rows = await tx.query('partners', where: 'id=?', whereArgs: [id], limit: 1);
      if (rows.isEmpty) throw StateError('الشريك غير موجود');
      final balanceRows = await tx.rawQuery(
        "SELECT COUNT(jl.id) entry_count,COALESCE(SUM(CASE WHEN jl.credit>0 THEN jl.credit ELSE -jl.debit END),0) balance FROM journal_lines jl JOIN journal_entries je ON je.id=jl.journal_entry_id JOIN accounts a ON a.id=jl.account_id WHERE je.status='posted' AND (a.code=? OR (a.code='2200' AND jl.partner_id=?))",
        ['2200.P$id', id],
      );
      var bal = (balanceRows.first['balance'] as num?)?.round() ?? 0;
      if (((balanceRows.first['entry_count'] as num?)?.toInt() ?? 0) == 0) {
        final legacy = await tx.query(
          'partner_transactions',
          where: 'partner_id=?',
          whereArgs: [id],
          orderBy: 'date,id',
        );
        bal = 0;
        for (final row in legacy) {
          final type = '${row['type'] ?? ''}';
          final amount = (row['amount'] as num?)?.round() ?? 0;
          final notes = '${row['notes'] ?? ''}';
          bal += switch (type) {
            'share_accrual' || 'opening_balance' || 'contribution' => amount,
            'previous_receivable' => -amount,
            'payment' || 'irrigation' || 'share_adjustment' => -amount,
            'payment_reversal' => amount,
            'irrigation_reversal' => notes.startsWith('عكس سقاية الشريك')
                ? amount
                : -amount,
            _ => 0,
          };
        }
      }
      if (bal != 0) {
        throw StateError('لا يمكن حذف شريك رصيده ${AccountingCalculations.partyDueLabel(bal)}؛ سوِّ حسابه أولًا');
      }
      await tx.update('partners', {'active':0}, where: 'id=?', whereArgs: [id]);
      await db.auditTx(
        tx,
        userId: userId,
        operation: 'logical_delete',
        table: 'partners',
        recordId: id,
        oldValues: rows.first,
        reason: reason,
      );
    });
  }
  Future<List<Map<String, Object?>>> paymentMethods() => db.rawQuery(
    'SELECT pm.*,c.name cashbox_name FROM payment_methods pm LEFT JOIN cashboxes c ON c.id=pm.cashbox_id WHERE pm.active=1 ORDER BY pm.name',
  );

  Future<List<Map<String, Object?>>> cashboxes() =>
      db.rawQuery('SELECT * FROM cashboxes WHERE active=1 ORDER BY name');

  Future<int> createCashbox({
    required String name,
    int openingBalance = 0,
    String currency = 'YER',
    String ledgerAccountCode = '1000',
    int? userId,
  }) => accounting.createCashbox(
    name: name,
    openingBalance: openingBalance,
    currency: currency,
    ledgerAccountCode: ledgerAccountCode,
    userId: userId,
  );

  Future<void> updateCashbox(int id, {required String name, int? userId}) async {
    if (name.trim().isEmpty) throw ArgumentError('اسم الصندوق مطلوب');
    final rows = await db.rawQuery('SELECT * FROM cashboxes WHERE id=?', [id]);
    if (rows.isEmpty) throw StateError('الصندوق غير موجود');
    await db.update('cashboxes', {'name': name.trim()}, 'id=?', [id]);
    await db.audit(
      userId: userId,
      operation: 'update',
      table: 'cashboxes',
      recordId: id,
      oldValues: {'name': rows.first['name']},
      newValues: {'name': name.trim()},
    );
  }

  Future<void> deleteCashbox(int id, int? userId, String reason) async {
    if (reason.trim().isEmpty) throw ArgumentError('سبب الحذف مطلوب');
    final rows = await db.rawQuery('SELECT * FROM cashboxes WHERE id=? AND active=1', [id]);
    if (rows.isEmpty) throw StateError('الصندوق غير موجود');
    final bal = (rows.first['current_balance'] as num?)?.round() ?? 0;
    if (bal != 0) {
      throw StateError('لا يمكن حذف صندوق رصيده $bal؛ حوِّل رصيده إلى صندوق آخر أولًا');
    }
    final methods = await db.rawQuery(
      'SELECT name FROM payment_methods WHERE cashbox_id=? AND active=1',
      [id],
    );
    if (methods.isNotEmpty) {
      throw StateError('الصندوق مرتبط بطرق دفع مفعّلة (${methods.map((m) => m['name']).join('، ')})؛ احذفها أو انقلها أولًا');
    }
    final others = await db.rawQuery('SELECT COUNT(*) n FROM cashboxes WHERE active=1 AND id<>?', [id]);
    if (((others.first['n'] as num?)?.toInt() ?? 0) == 0) {
      throw StateError('لا يمكن حذف آخر صندوق مفعّل');
    }
    await db.update('cashboxes', {'active': 0}, 'id=?', [id]);
    await db.audit(
      userId: userId,
      operation: 'logical_delete',
      table: 'cashboxes',
      recordId: id,
      oldValues: rows.first,
      reason: reason,
    );
  }

  Future<int> createPaymentMethod({
    required String name,
    required String type,
    int? cashboxId,
    String? accountNumber,
    String? bankName,
    int? userId,
  }) async {
    if (name.trim().isEmpty) throw ArgumentError('اسم طريقة الدفع مطلوب');
    final code = await _methodLedgerCode(type, cashboxId);
    final stationId = await accounting.currentStationId();
    final id = await db.insert('payment_methods', {
      'station_id': stationId,
      'name': name.trim(),
      'type': type,
      'cashbox_id': cashboxId,
      'account_number': accountNumber,
      'bank_name': bankName,
      'ledger_account_code': code,
      'active': 1,
    });
    await db.audit(
      userId: userId,
      operation: 'create',
      table: 'payment_methods',
      recordId: id,
      newValues: {'name': name, 'type': type, 'cashbox_id': cashboxId},
    );
    return id;
  }

  Future<String> _methodLedgerCode(String type, int? cashboxId) async {
    if (cashboxId != null) {
      final c = await db.rawQuery(
        'SELECT ledger_account_code FROM cashboxes WHERE id=? AND active=1',
        [cashboxId],
      );
      if (c.isEmpty) throw ArgumentError('الصندوق المرتبط غير موجود أو غير مفعّل');
      final code = c.first['ledger_account_code'] as String?;
      if (code != null && code.isNotEmpty) return code;
    }
    return switch (type) {
      'bank_transfer' => '1100',
      'wallet' => '1120',
      _ => '1000',
    };
  }

  Future<void> updatePaymentMethod(
    int id, {
    required String name,
    required String type,
    int? cashboxId,
    String? accountNumber,
    String? bankName,
    int? userId,
  }) async {
    if (name.trim().isEmpty) throw ArgumentError('اسم طريقة الدفع مطلوب');
    final rows = await db.rawQuery('SELECT * FROM payment_methods WHERE id=?', [id]);
    if (rows.isEmpty) throw StateError('طريقة الدفع غير موجودة');
    final code = await _methodLedgerCode(type, cashboxId);
    final values = {
      'name': name.trim(),
      'type': type,
      'cashbox_id': cashboxId,
      'account_number': accountNumber,
      'bank_name': bankName,
      'ledger_account_code': code,
    };
    await db.update('payment_methods', values, 'id=?', [id]);
    await db.audit(
      userId: userId,
      operation: 'update',
      table: 'payment_methods',
      recordId: id,
      oldValues: rows.first,
      newValues: values,
    );
  }

  Future<void> deletePaymentMethod(int id, int? userId, String reason) async {
    if (reason.trim().isEmpty) throw ArgumentError('سبب الحذف مطلوب');
    final rows = await db.rawQuery('SELECT * FROM payment_methods WHERE id=? AND active=1', [id]);
    if (rows.isEmpty) throw StateError('طريقة الدفع غير موجودة');
    final others = await db.rawQuery('SELECT COUNT(*) n FROM payment_methods WHERE active=1 AND id<>?', [id]);
    if (((others.first['n'] as num?)?.toInt() ?? 0) == 0) {
      throw StateError('لا يمكن حذف آخر طريقة دفع مفعّلة');
    }
    await db.update('payment_methods', {'active': 0}, 'id=?', [id]);
    await db.audit(
      userId: userId,
      operation: 'logical_delete',
      table: 'payment_methods',
      recordId: id,
      oldValues: rows.first,
      reason: reason,
    );
  }

  Future<List<Map<String, Object?>>> transfers() => db.rawQuery(
    'SELECT t.*,f.name from_cashbox,tb.name to_cashbox FROM cashbox_transfers t LEFT JOIN cashboxes f ON f.id=t.from_cashbox_id LEFT JOIN cashboxes tb ON tb.id=t.to_cashbox_id WHERE (t.from_payment_method_id IS NULL AND t.to_payment_method_id IS NULL) OR (t.from_cashbox_id IS NOT NULL AND t.to_cashbox_id IS NOT NULL AND t.from_cashbox_id<>t.to_cashbox_id) ORDER BY t.date DESC',
  );

  Future<List<Map<String, Object?>>> journal({
    DateTime? from,
    DateTime? to,
    String? accountCode,
  }) async {
    final args = <Object?>[];
    var w = '1=1';
    if (from != null) {
      w += ' AND je.date>=?';
      args.add(from.toIso8601String());
    }
    if (to != null) {
      w += ' AND je.date<?';
      args.add(DateTime(to.year, to.month, to.day).add(const Duration(days: 1)).toIso8601String());
    }
    if (accountCode != null) {
      if (accountCode == '2100' || accountCode == '2200') {
        w += " AND (a.code=? OR a.parent_id=(SELECT id FROM accounts WHERE code=?))";
        args..add(accountCode)..add(accountCode);
      } else {
        w += ' AND a.code=?';
        args.add(accountCode);
      }
    }
    return db.rawQuery(
      'SELECT je.*,je.id journal_id,jl.id line_id,a.code account_code,a.name account_name,a.type account_type,'
      'jl.debit,jl.credit,jl.beneficiary_id,jl.worker_id,jl.partner_id,jl.memo,'
      'COALESCE(b.name,w.name,p.name) party_name '
      'FROM journal_entries je '
      'JOIN journal_lines jl ON jl.journal_entry_id=je.id '
      'JOIN accounts a ON a.id=jl.account_id '
      'LEFT JOIN beneficiaries b ON b.id=jl.beneficiary_id '
      'LEFT JOIN workers w ON w.id=jl.worker_id '
      'LEFT JOIN partners p ON p.id=jl.partner_id '
      'WHERE $w AND je.status=\'posted\' AND COALESCE(je.reference_type,\'\')!=\'reversal\' ORDER BY je.date,je.id,jl.id',
      args,
    );
  }

  Future<List<Map<String, Object?>>> ledger(
    String accountCode, {
    DateTime? from,
    DateTime? to,
  }) => journal(from: from, to: to, accountCode: accountCode);

  Future<Map<String, Object?>> partyLedgerStatementData({
    required String kind,
    int? id,
    DateTime? from,
    DateTime? to,
  }) async {
    // Keep the account/party filters separate from the period filters so the
    // opening balance can be calculated from posted ledger entries before the
    // selected period, using the exact same subledger scope.
    final args = <Object?>[];
    final where = <String>["je.status='posted'"];
    final periodWhere = <String>[];
    final periodArgs = <Object?>[];
    final periodStart = from == null ? null : DateTime(from.year, from.month, from.day);
    if (periodStart != null) {
      periodWhere.add('je.date>=?');
      periodArgs.add(periodStart.toIso8601String());
    }
    if (to != null) {
      periodWhere.add('je.date<?');
      periodArgs.add(DateTime(to.year, to.month, to.day).add(const Duration(days: 1)).toIso8601String());
    }
    String? movementJoin;
    String? cashAccountCode;
    if (kind == 'cashbox' && id != null) {
      final box = await db.rawQuery('SELECT ledger_account_code FROM cashboxes WHERE id=? LIMIT 1', [id]);
      cashAccountCode = box.isEmpty ? null : box.first['ledger_account_code'] as String?;
      if (cashAccountCode == null || cashAccountCode.isEmpty) {
        final method = await db.rawQuery('SELECT ledger_account_code,type FROM payment_methods WHERE cashbox_id=? AND active=1 ORDER BY id LIMIT 1', [id]);
        cashAccountCode = method.isEmpty ? '1000' : (method.first['ledger_account_code'] as String?);
        if (cashAccountCode == null || cashAccountCode.isEmpty) cashAccountCode = '1000';
      }
    }
    switch (kind) {
      case 'beneficiary':
        if (id == null) return {'opening_balance': 0, 'total_lah': 0, 'total_alayh': 0, 'net_movement': 0, 'closing_balance': 0, 'rows': <Map<String, Object?>>[]};
        where.add('jl.beneficiary_id=?');
        args.add(id);
        break;
      case 'worker':
        if (id == null) return {'opening_balance': 0, 'total_lah': 0, 'total_alayh': 0, 'net_movement': 0, 'closing_balance': 0, 'rows': <Map<String, Object?>>[]};
        where.add("(a.code=? OR (a.code='2100' AND jl.worker_id=?))");
        args..add('2100.W$id')..add(id);
        break;
      case 'partner':
        if (id == null) return {'opening_balance': 0, 'total_lah': 0, 'total_alayh': 0, 'net_movement': 0, 'closing_balance': 0, 'rows': <Map<String, Object?>>[]};
        where.add("(a.code=? OR (a.code='2200' AND jl.partner_id=?))");
        args..add('2200.P$id')..add(id);
        break;
      case 'expenses':
        where.add("je.reference_type IN ('expense','petty_expense')");
        break;
      case 'receipts':
        movementJoin = 'JOIN payments pay ON pay.id=je.reference_id';
        where.add("je.reference_type='payment' AND pay.beneficiary_id IS NOT NULL");
        break;
      case 'payments':
        movementJoin = 'JOIN payments pay ON pay.id=je.reference_id';
        where.add("je.reference_type='payment' AND (pay.worker_id IS NOT NULL OR pay.partner_id IS NOT NULL OR pay.beneficiary_id IS NULL)");
        break;
      case 'cashbox':
        if (id == null) return {'opening_balance': 0, 'total_lah': 0, 'total_alayh': 0, 'net_movement': 0, 'closing_balance': 0, 'rows': <Map<String, Object?>>[]};
        where.add('a.code=?');
        args.add(cashAccountCode ?? '1000');
        movementJoin = 'LEFT JOIN payments pay ON pay.id=je.reference_id LEFT JOIN expenses exp ON exp.id=je.reference_id LEFT JOIN cashbox_transfers tr ON tr.id=je.reference_id';
        where.add("((je.reference_type='payment' AND pay.cashbox_id=?) OR (je.reference_type IN ('expense','petty_expense') AND exp.cashbox_id=?) OR (je.reference_type='cashbox_transfer' AND (tr.from_cashbox_id=? OR tr.to_cashbox_id=?)))");
        args..add(id)..add(id)..add(id)..add(id);
        break;
      default:
        throw ArgumentError('نوع كشف الأستاذ غير مدعوم: $kind');
    }
    final rows = await db.rawQuery('''
      SELECT je.id journal_id,je.date,je.description,je.reference_type,je.reference_id,
             a.code account_code,a.name account_name,a.type account_type,
             jl.debit,jl.credit,jl.memo,jl.beneficiary_id,jl.worker_id,jl.partner_id,
             COALESCE(b.name,w.name,p.name) party_name,pm.name payment_method_name
      FROM journal_entries je
      JOIN journal_lines jl ON jl.journal_entry_id=je.id
      JOIN accounts a ON a.id=jl.account_id
      ${movementJoin ?? ''}
      LEFT JOIN payments payment_detail ON payment_detail.id=je.reference_id AND je.reference_type IN ('payment','worker_payment')
      LEFT JOIN expenses expense_detail ON expense_detail.id=je.reference_id AND je.reference_type IN ('expense','petty_expense')
      LEFT JOIN payment_methods pm ON pm.id=COALESCE(payment_detail.payment_method_id,expense_detail.payment_method_id)
      LEFT JOIN beneficiaries b ON b.id=jl.beneficiary_id
      LEFT JOIN workers w ON w.id=jl.worker_id
      LEFT JOIN partners p ON p.id=jl.partner_id
      WHERE ${[...where, ...periodWhere].join(' AND ')}
      ORDER BY je.date ASC,je.id ASC,jl.id ASC
    ''', [...args, ...periodArgs]);

    var opening = 0;
    if (periodStart != null) {
      final openingRows = await db.rawQuery('''
        SELECT COALESCE(SUM(
          CASE WHEN ? = 1 THEN jl.credit - jl.debit
               ELSE jl.debit - jl.credit END
        ),0) opening
        FROM journal_entries je
        JOIN journal_lines jl ON jl.journal_entry_id=je.id
        JOIN accounts a ON a.id=jl.account_id
        ${movementJoin ?? ''}
        LEFT JOIN beneficiaries b ON b.id=jl.beneficiary_id
        LEFT JOIN workers w ON w.id=jl.worker_id
        LEFT JOIN partners p ON p.id=jl.partner_id
        WHERE ${[...where, 'je.date<?'].join(' AND ')}
      ''', [
        kind == 'worker' || kind == 'partner' ? 1 : 0,
        ...args,
        periodStart.toIso8601String(),
      ]);
      opening = (openingRows.first['opening'] as num?)?.round() ?? 0;
    }

    var running = opening;
    final statementRows = rows.map((row) {
      final debit = (row['debit'] as num?)?.round() ?? 0;
      final credit = (row['credit'] as num?)?.round() ?? 0;
      final partyPerspective = kind == 'worker' || kind == 'partner';
      final lah = partyPerspective ? credit : debit;
      final alayh = partyPerspective ? debit : credit;
      running += lah - alayh;
      final methodName = '${row['payment_method_name'] ?? ''}'.trim();
      final baseDescription = '${row['description'] ?? ''}';
      return <String, Object?>{
        ...row,
        if (methodName.isNotEmpty)
          'description': '$baseDescription — طريقة الدفع: $methodName',
        'lah': lah,
        'alayh': alayh,
        'balance': running,
        'amount': lah + alayh,
        'statement_kind': kind,
      };
    }).toList();
    final calculatedClosing = running;
    final totalLah = statementRows.fold<int>(0, (sum, row) => sum + ((row['lah'] as num?)?.round() ?? 0));
    final totalAlayh = statementRows.fold<int>(0, (sum, row) => sum + ((row['alayh'] as num?)?.round() ?? 0));
    final closingWhere = <String>[...where];
    final closingArgs = <Object?>[
      kind == 'worker' || kind == 'partner' ? 1 : 0,
      ...args,
    ];
    if (to != null) {
      closingWhere.add('je.date<?');
      closingArgs.add(DateTime(to.year, to.month, to.day).add(const Duration(days: 1)).toIso8601String());
    }
    final closingRows = await db.rawQuery('''
      SELECT COALESCE(SUM(
        CASE WHEN ? = 1 THEN jl.credit - jl.debit
             ELSE jl.debit - jl.credit END
      ),0) closing
      FROM journal_entries je
      JOIN journal_lines jl ON jl.journal_entry_id=je.id
      JOIN accounts a ON a.id=jl.account_id
      ${movementJoin ?? ''}
      LEFT JOIN beneficiaries b ON b.id=jl.beneficiary_id
      LEFT JOIN workers w ON w.id=jl.worker_id
      LEFT JOIN partners p ON p.id=jl.partner_id
      WHERE ${closingWhere.join(' AND ')}
    ''', closingArgs);
    final closing = (closingRows.first['closing'] as num?)?.round() ?? 0;
    final netMovement = totalLah - totalAlayh;
    final reconciles = opening + netMovement == closing;
    final displayedRows = statementRows.map((row) => <String, Object?>{
      ...row,
      'opening_balance': opening,
      'closing_balance': closing,
    }).toList().reversed.toList();
    return {
      'opening_balance': opening,
      'total_lah': totalLah,
      'total_alayh': totalAlayh,
      'net_movement': netMovement,
      'closing_balance': closing,
      'calculated_closing_balance': calculatedClosing,
      'reconciles': reconciles,
      'difference': closing - calculatedClosing,
      'rows': displayedRows,
    };
  }

  Future<List<Map<String, Object?>>> partyLedgerStatement({
    required String kind,
    int? id,
    DateTime? from,
    DateTime? to,
  }) async {
    final data = await partyLedgerStatementData(kind: kind, id: id, from: from, to: to);
    return (data['rows'] as List).cast<Map<String, Object?>>();
  }

    /// حسابات الأستاذ مع بيانات الأب حتى يمكن عرض الحسابات الفرعية ضمن شجرتها.
  Future<List<Map<String, Object?>>> accounts() => db.rawQuery(
        'SELECT a.id,a.parent_id,a.code,a.name,a.type,p.code parent_code '
        'FROM accounts a LEFT JOIN accounts p ON p.id=a.parent_id ORDER BY a.code',
      );

  /// تدقيق بنية شجرة الحسابات دون تغيير بياناتها.
  /// يكشف البيانات القديمة غير السليمة حتى لو كانت قيود المفاتيح الأجنبية معطلة.
  Future<List<String>> accountTreeIssues() async {
    const allowedTypes = {'asset', 'liability', 'equity', 'revenue', 'expense'};
    final rows = await db.rawQuery('SELECT id,parent_id,code,name,type FROM accounts ORDER BY code');
    final byId = <int, Map<String, Object?>>{
      for (final row in rows) (row['id'] as num).toInt(): row,
    };
    final issues = <String>[];
    for (final row in rows) {
      final id = (row['id'] as num).toInt();
      final code = '${row['code']}';
      final type = '${row['type']}';
      if (!allowedTypes.contains(type)) issues.add('نوع حساب غير صالح: $code ($type)');
      final rawParent = row['parent_id'];
      if (rawParent != null && !byId.containsKey((rawParent as num).toInt())) {
        issues.add('حساب أب غير موجود: $code');
      }
      final path = <int>{id};
      var parent = rawParent == null ? null : (rawParent as num).toInt();
      while (parent != null && byId.containsKey(parent)) {
        if (!path.add(parent)) {
          issues.add('حلقة في شجرة الحسابات عند: $code');
          break;
        }
        final next = byId[parent]!['parent_id'];
        parent = next == null ? null : (next as num).toInt();
      }
    }
    return issues;
  }

  Future<Map<String, Object?>> ledgerStatement(
    String accountCode, {
    DateTime? from,
    DateTime? to,
  }) async {
    final f = from == null ? null : DateTime(from.year, from.month, from.day);
    var opening = 0;
    if (f != null) {
      final r = await db.rawQuery(
        'SELECT COALESCE(SUM(jl.debit),0) d,COALESCE(SUM(jl.credit),0) c '
        'FROM journal_lines jl JOIN journal_entries je ON je.id=jl.journal_entry_id '
        "JOIN accounts a ON a.id=jl.account_id WHERE ${(accountCode == '2100' || accountCode == '2200') ? '(a.code=? OR a.parent_id=(SELECT id FROM accounts WHERE code=?))' : 'a.code=?'} AND je.status='posted' AND je.date<?",
        (accountCode == '2100' || accountCode == '2200')
            ? [accountCode, accountCode, f.toIso8601String()]
            : [accountCode, f.toIso8601String()],
      );
      opening = ((r.first['d'] as num?)?.round() ?? 0) -
          ((r.first['c'] as num?)?.round() ?? 0);
    }
    final lines = await journal(from: f, to: to, accountCode: accountCode);
    var running = opening, totalDebit = 0, totalCredit = 0;
    final rows = <Map<String, Object?>>[];
    for (final x in lines) {
      final d = (x['debit'] as num?)?.round() ?? 0;
      final c = (x['credit'] as num?)?.round() ?? 0;
      totalDebit += d;
      totalCredit += c;
      running += d - c;
      rows.add({...x, 'balance': running});
    }
    return {
      'opening': opening,
      'total_debit': totalDebit,
      'total_credit': totalCredit,
      'closing': running,
      'rows': rows,
    };
  }

  // Large binary settings (for example the Base64 PDF signature) must be
  // fetched individually. Including them in this general query can exceed
  // Android's SQLite CursorWindow and prevent unrelated settings screens
  // from loading.
  Future<Map<String, String>> settings() => db
      .rawQuery("SELECT key,value FROM settings WHERE key!='pdf_signature_data'")
      .then(
        (r) => {for (final x in r) x['key'] as String: x['value'] as String},
      );

  Future<String?> settingValue(String key) async {
    // A single SQLite TEXT value can still exceed Android CursorWindow's
    // per-row limit. Read the Base64 signature in bounded ASCII chunks so
    // existing high-resolution signatures remain usable without rewriting
    // or deleting the value already stored on the station.
    if (key == 'pdf_signature_data') {
      final lengthRows = await db.rawQuery(
        'SELECT length(value) AS value_length FROM settings WHERE key=? LIMIT 1',
        [key],
      );
      if (lengthRows.isEmpty) return null;
      final totalLength =
          (lengthRows.first['value_length'] as num?)?.toInt() ?? 0;
      if (totalLength <= 0) return '';
      const chunkSize = 128 * 1024;
      final chunks = <String>[];
      for (var offset = 0; offset < totalLength; offset += chunkSize) {
        final rows = await db.rawQuery(
          'SELECT substr(value, ?, ?) AS value_chunk FROM settings WHERE key=? LIMIT 1',
          [offset + 1, chunkSize, key],
        );
        if (rows.isEmpty || rows.first['value_chunk'] == null) {
          throw StateError('تعذر قراءة بيانات توقيع مدير المحطة كاملة.');
        }
        chunks.add(rows.first['value_chunk'] as String);
      }
      final value = chunks.join();
      if (value.length != totalLength) {
        throw StateError('بيانات توقيع مدير المحطة المخزنة غير مكتملة.');
      }
      return value;
    }

    final rows = await db.rawQuery(
      'SELECT value FROM settings WHERE key=? LIMIT 1',
      [key],
    );
    return rows.isEmpty ? null : rows.first['value'] as String?;
  }

  /// قبض المستفيد المستقل خلال الفترة؛ يستبعد سندات السقايات لأنها محسوبة
  /// مسبقًا ضمن paid_amount في صف الفاتورة المرتبطة بها.
  Future<int> invoiceStandaloneReceiptsTotal({
    DateTime? from,
    DateTime? to,
  }) async {
    final stationId = await accounting.currentStationId();
    final where = <String>[
      'p.station_id=?',
      'p.beneficiary_id IS NOT NULL',
      "p.status='posted'",
      'p.irrigation_id IS NULL',
      "COALESCE(p.reference_number,'') NOT LIKE 'IRR-%'",
    ];
    final args = <Object?>[stationId];
    if (from != null) {
      where.add('date(p.date)>=date(?)');
      args.add(from.toIso8601String());
    }
    if (to != null) {
      where.add('date(p.date)<=date(?)');
      args.add(to.toIso8601String());
    }
    final rows = await db.rawQuery(
      'SELECT COALESCE(SUM(p.amount),0) total FROM payments p WHERE ${where.join(' AND ')}',
      args,
    );
    return (rows.first['total'] as num?)?.round() ?? 0;
  }

  Future<Map<String, Object?>> systemConfiguration() async {
    final set = await settings();
    final configuredPumpId = int.tryParse(set['selected_pump_id'] ?? '');
    final rows = configuredPumpId == null
        ? <Map<String, Object?>>[]
        : await db.rawQuery(
            'SELECT id,name,station_id,system_type,active FROM pumps WHERE id=? AND active=1 LIMIT 1',
            [configuredPumpId],
          );
    if (rows.isEmpty) {
      throw StateError('المضخة المحددة في الإعدادات غير موجودة أو غير فعالة');
    }
    final pump = rows.first;
    final type = set['system_type'] ?? 'diesel';
    const allowed = {'diesel', 'solar', 'equivalent_hybrid'};
    if (!allowed.contains(type)) throw StateError('نوع المنظومة في الإعدادات غير صالح');
    if (pump['system_type'] != type) {
      await db.update('pumps', {'system_type': type}, 'id=?', [pump['id']]);
      pump['system_type'] = type;
    }
    return {
      'system_type': type,
      'pump_id': pump['id'],
      'pump_name': pump['name'],
      'pump_system_type': pump['system_type'],
    };
  }

  Future<void> setSystemType(String type) async {
    const allowed = {'diesel', 'solar', 'equivalent_hybrid'};
    if (!allowed.contains(type)) throw ArgumentError('نوع المنظومة غير صالح');
    final set = await settings();
    final lockedType = set['system_type'];
    if (set['initial_setup_completed'] == 'true' && lockedType != null && lockedType != type) {
      throw StateError('نوع المنظومة ثابت منذ الإعداد الأولي ولا يمكن تغييره');
    }
    final pumpId = int.tryParse(set['selected_pump_id'] ?? '');
    await db.transaction((tx) async {
      await tx.insert('settings', {
        'key': 'system_type',
        'value': type,
        'updated_at': AppClock.now().toIso8601String(),
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      if (pumpId != null) {
        await tx.update(
          'pumps',
          {'system_type': type},
          where: 'id=?',
          whereArgs: [pumpId],
        );
      }
    });
  }

  Future<void> selectPump(int pumpId) async {
    final set = await settings();
    final pump = await db.rawQuery(
      'SELECT id,name FROM pumps WHERE id=? AND active=1',
      [pumpId],
    );
    if (pump.isEmpty) throw ArgumentError('المضخة غير موجودة أو غير مفعّلة');
    final now = AppClock.now().toIso8601String();
    await db.transaction((tx) async {
      await tx.insert('settings', {
        'key': 'selected_pump_id',
        'value': '$pumpId',
        'updated_at': now,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      await tx.insert('settings', {
        'key': 'pump_name',
        'value': '${pump.first['name']}',
        'updated_at': now,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      await tx.update(
        'pumps',
        {'system_type': set['system_type'] ?? 'diesel'},
        where: 'id=?',
        whereArgs: [pumpId],
      );
    });
  }

  /// One user-facing work-difference switch updates the operational mode
  /// and its default invoices display mode in the same local transaction.
  /// It never changes any historical irrigation, journal, or balance.
  Future<void> setWorkDifferenceEnabled(bool enabled) async {
    final config = await settings();
    final rate = int.tryParse(config['work_minute_rate'] ?? '0') ?? 0;
    if (enabled && (rate <= 0 || rate > 1000000)) {
      throw StateError('يجب ضبط سعر الدقيقة الخاص قبل تفعيل فارق العمل');
    }
    // The server is authoritative for financial commands when connected.
    // Push the station tariff first; on failure do not enable a divergent
    // local operational mode that could create an unpostable invoice.
    final api = SyncCoordinator.instance.apiClient;
    if (api != null) {
      await api.put('/settings', {
        'work_minute_rate': '$rate',
        'work_price_difference_enabled': enabled ? 'true' : 'false',
        'work_price_report_display_special_rate': enabled ? 'true' : 'false',
      });
    }
    final now = AppClock.now().toIso8601String();
    await db.transaction((tx) async {
      for (final key in const [
        'work_price_difference_enabled',
        'work_price_report_display_special_rate',
      ]) {
        await tx.insert('settings', {
          'key': key,
          'value': enabled ? 'true' : 'false',
          'updated_at': now,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      }
    });
  }

  Future<void> setSetting(String key, String value) async {
    if (const {SolarOperatingHours.sunriseKey, SolarOperatingHours.sunsetKey}.contains(key)) {
      final config = await settings();
      final sunrise = key == SolarOperatingHours.sunriseKey
          ? value
          : config[SolarOperatingHours.sunriseKey] ?? SolarOperatingHours.defaultSunrise;
      final sunset = key == SolarOperatingHours.sunsetKey
          ? value
          : config[SolarOperatingHours.sunsetKey] ?? SolarOperatingHours.defaultSunset;
      final validation = SolarOperatingHours.validateWindow(sunrise, sunset);
      if (validation != null) throw ArgumentError(validation);
    }
    if (const {'solar_hourly_rate','hybrid_diesel_hourly_rate'}.contains(key)) {
      final rate = int.tryParse(value);
      if (rate == null || rate < 0 || rate > 1000000) {
        throw ArgumentError('سعر ساعة التشغيل يجب أن يكون رقماً صحيحاً من صفر إلى مليون');
      }
    }
    if (key == 'work_minute_rate') {
      final rate = int.tryParse(value);
      if (rate == null || rate < 0 || rate > 1000000) {
        throw ArgumentError('سعر الدقيقة الخاص يجب أن يكون رقماً من صفر إلى مليون');
      }
      if (rate == 0 &&
          (await settings())['work_price_difference_enabled'] == 'true') {
        throw StateError('أوقف فارق العمل قبل حذف سعر الدقيقة الخاص');
      }
    }
    if (key == 'work_price_difference_enabled') {
      if (value != 'true' && value != 'false') {
        throw ArgumentError('حالة فارق العمل غير صحيحة');
      }
      if (value == 'true') {
        final config = await settings();
        final rate = int.tryParse(config['work_minute_rate'] ?? '0') ?? 0;
        if (rate <= 0) {
          throw StateError('اضبط سعر الدقيقة الخاص أولًا');
        }
      }
    }
    if (key == 'work_price_report_display_special_rate' && value == 'true') {
      final values = await settings();
      final rate = int.tryParse(values['work_minute_rate'] ?? '0') ?? 0;
      if (rate <= 0) {
        throw StateError('حدد سعر الدقيقة الخاص أولاً قبل تفعيل فارق العمل في الفواتير');
      }
    }
    if (key == 'system_type') {
      final set = await settings();
      if (set['initial_setup_completed'] == 'true' && set['system_type'] != value) {
        throw StateError('نوع المنظومة ثابت منذ الإعداد الأولي ولا يمكن تغييره');
      }
    }
    final api = SyncCoordinator.instance.apiClient;
    const serverPricingKeys = {
      'diesel_hourly_water_rate', 'diesel_liters_per_hour', 'diesel_price_per_liter',
      'solar_hourly_rate', 'third_type_hourly_rate', 'hybrid_diesel_hourly_rate',
      'rounding', 'partial_hour', 'allow_midnight_crossing',
      'work_minute_rate', 'work_price_difference_enabled',
      SolarOperatingHours.sunriseKey, SolarOperatingHours.sunsetKey,
    };
    if (api != null && serverPricingKeys.contains(key)) {
      final current = await settings();
      final changes = <String, String>{};
      for (final settingKey in serverPricingKeys) {
        final nextValue = settingKey == key ? value : current[settingKey];
        if (nextValue != null) changes[settingKey] = nextValue;
      }
      await api.put('/settings', changes);
    }
    await db.insert('settings', {
      'key': key,
      'value': value,
      'updated_at': AppClock.now().toIso8601String(),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<Map<String, Object?>> dashboard() async {
    final r = await db.rawQuery(
      "SELECT (SELECT value FROM settings WHERE key='system_type' LIMIT 1) system_type,(SELECT COUNT(*) FROM beneficiaries WHERE status='active') beneficiaries,(SELECT COUNT(*) FROM queue_entries WHERE status IN ('waiting','postponed')) queue,(SELECT COUNT(*) FROM booking_requests WHERE status IN ('new','under_review')) bookings,(SELECT COUNT(*) FROM irrigation_sessions WHERE status='running') running_sessions,(SELECT COALESCE(SUM(amount),0) FROM expenses WHERE status='posted') expenses,(SELECT COALESCE(SUM(total_amount),0) FROM irrigations WHERE status!='cancelled') revenue,(SELECT COALESCE(SUM(total_amount),0) FROM irrigations WHERE status!='cancelled' AND (system_type='solar' OR (system_type='equivalent_hybrid' AND hybrid_source='solar'))) solar_revenue,(SELECT COALESCE(SUM(total_amount),0) FROM irrigations WHERE status!='cancelled' AND (system_type='diesel' OR (system_type='equivalent_hybrid' AND hybrid_source='diesel'))) diesel_revenue,(SELECT COALESCE(SUM(amount),0) FROM payments WHERE status='posted' AND beneficiary_id IS NOT NULL) paid,(SELECT COALESCE(SUM(bal),0) FROM (SELECT ${await _balanceSql()} bal FROM beneficiaries b WHERE b.status='active')) remaining,(SELECT COALESCE(SUM(total_amount),0) FROM irrigations WHERE status!='cancelled') due,(SELECT COUNT(*) FROM notifications WHERE read_at IS NULL) unread_notifications,(SELECT COALESCE(SUM(jl.credit-jl.debit),0) FROM journal_lines jl JOIN journal_entries je ON je.id=jl.journal_entry_id JOIN accounts a ON a.id=jl.account_id WHERE (a.code='2100' OR a.parent_id=(SELECT id FROM accounts WHERE code='2100')) AND je.status='posted') worker_due,(SELECT COALESCE(SUM(jl.credit-jl.debit),0) FROM journal_lines jl JOIN journal_entries je ON je.id=jl.journal_entry_id JOIN accounts a ON a.id=jl.account_id WHERE (a.code='2200' OR a.parent_id=(SELECT id FROM accounts WHERE code='2200')) AND je.status='posted') partner_due",
    );
    return r.first;
  }

  Future<Map<String, Object?>> currentSession() async {
    final r = await db.rawQuery(
      "SELECT s.*,b.name beneficiary_name,p.name pump_name FROM irrigation_sessions s JOIN beneficiaries b ON b.id=s.beneficiary_id JOIN pumps p ON p.id=s.pump_id WHERE s.status='running' ORDER BY s.actual_start LIMIT 1",
    );
    return r.isEmpty ? {} : r.first;
  }

  Future<List<Map<String, Object?>>> notifications({
    int? beneficiaryId,
  }) => db.rawQuery(
    'SELECT * FROM notifications ${beneficiaryId == null ? '' : 'WHERE beneficiary_id=?'} ORDER BY created_at DESC',
    beneficiaryId == null ? [] : [beneficiaryId],
  );

  Future<void> notify({
    int? beneficiaryId,
    required String type,
    required String title,
    required String body,
  }) async {
    await db.insert('notifications', {
      'beneficiary_id': beneficiaryId,
      'type': type,
      'title': title,
      'body': body,
      'created_at': AppClock.now().toIso8601String(),
    });
    AppAlerts.emit(title, body);
  }

  Future<void> markNotificationRead(int id) => db.update(
    'notifications',
    {'read_at': AppClock.now().toIso8601String()},
    'id=?',
    [id],
  );

  Future<void> snoozeNotification(int id, {int minutes = 10}) => db.update(
    'notifications',
    {
      'snoozed_until': AppClock.now()
          .add(Duration(minutes: minutes))
          .toIso8601String(),
    },
    'id=?',
    [id],
  );

  Future<List<Map<String, Object?>>> needyBeneficiaries() => db.rawQuery(
    "SELECT * FROM beneficiaries WHERE is_needy=1 AND status='active' ORDER BY name",
  );

  /// يقارن قيم السقايات الفعلية بقيود الإيراد المرحلة في الفترة نفسها.
  /// هذه دالة تدقيق للقراءة فقط؛ لا تُنشئ قيودًا ولا تغيّر الأرصدة.
  Future<Map<String, Object?>> auditIrrigationRevenue({
    required DateTime from,
    required DateTime to,
  }) async {
    final stationId = await accounting.currentStationId();
    final start = DateTime(from.year, from.month, from.day).toIso8601String();
    final endExclusive = DateTime(to.year, to.month, to.day + 1).toIso8601String();

    final irrigationTotals = await db.rawQuery(
      """SELECT COUNT(*) count,COALESCE(SUM(i.total_amount),0) total
         FROM irrigations i
         WHERE i.station_id=? AND i.status!='cancelled'
           AND COALESCE(date(i.date),date(i.start_datetime))>=date(?)
           AND COALESCE(date(i.date),date(i.start_datetime))<date(?)""",
      [stationId, start, endExclusive],
    );
    final ledgerTotals = await db.rawQuery(
      """SELECT COALESCE(SUM(jl.credit-jl.debit),0) total
         FROM journal_lines jl
         JOIN journal_entries je ON je.id=jl.journal_entry_id
         JOIN accounts a ON a.id=jl.account_id
         WHERE je.station_id=? AND je.status='posted' AND a.type='revenue'
           AND COALESCE(je.reference_type,'') NOT IN ('year_close','year_close_reversal')
           AND je.date>=? AND je.date<?""",
      [stationId, start, endExclusive],
    );
    final perIrrigation = await db.rawQuery(
      """SELECT i.id irrigation_id,i.date,i.total_amount irrigation_amount,
                COALESCE(SUM(CASE WHEN a.type='revenue' THEN jl.credit-jl.debit ELSE 0 END),0) ledger_amount,
                COUNT(DISTINCT je.id) posted_entries
         FROM irrigations i
         LEFT JOIN journal_entries je
           ON je.reference_type='irrigation' AND je.reference_id=i.id
              AND je.station_id=i.station_id AND je.status='posted'
         LEFT JOIN journal_lines jl ON jl.journal_entry_id=je.id
         LEFT JOIN accounts a ON a.id=jl.account_id
         WHERE i.station_id=? AND i.status!='cancelled'
           AND COALESCE(date(i.date),date(i.start_datetime))>=date(?)
           AND COALESCE(date(i.date),date(i.start_datetime))<date(?)
         GROUP BY i.id,i.date,i.total_amount
         HAVING COUNT(DISTINCT je.id)=0
            OR COALESCE(SUM(CASE WHEN a.type='revenue' THEN jl.credit-jl.debit ELSE 0 END),0)<>i.total_amount
         ORDER BY i.date,i.id""",
      [stationId, start, endExclusive],
    );
    final cancelled = await db.rawQuery(
      """SELECT COUNT(*) count,COALESCE(SUM(i.total_amount),0) total
         FROM irrigations i
         WHERE i.station_id=? AND i.status='cancelled'
           AND COALESCE(date(i.date),date(i.start_datetime))>=date(?)
           AND COALESCE(date(i.date),date(i.start_datetime))<date(?)""",
      [stationId, start, endExclusive],
    );
    final auditEvents = await db.rawQuery(
      """SELECT id,operation,record_id,created_at,reason
         FROM audit_logs
         WHERE table_name='irrigations'
           AND operation IN ('cancel','delete','logical_delete')
         ORDER BY id DESC LIMIT 50""",
    );
    final auditEventCount = await db.rawQuery(
      """SELECT COUNT(*) count FROM audit_logs
         WHERE table_name='irrigations'
           AND operation IN ('cancel','delete','logical_delete')""",
    );
    final irrigationTotal = (irrigationTotals.first['total'] as num?)?.round() ?? 0;
    final ledgerTotal = (ledgerTotals.first['total'] as num?)?.round() ?? 0;

    // Calculate net irrigation revenue using saved rates and chargeable minutes,
    // matching the invoice report's cloud deduction policy.
    final cloudRows = await db.rawQuery(
      """SELECT i.system_type,i.hybrid_source,i.minutes,i.cloud_minutes,
                i.chargeable_minutes,i.beneficiary_id,i.total_amount,i.diesel_amount,
                i.water_hourly_rate_snapshot,i.solar_hourly_rate_snapshot,
                i.third_type_hourly_rate_snapshot,i.hybrid_diesel_hourly_rate_snapshot,
                i.work_minute_rate_snapshot
         FROM irrigations i
         WHERE i.station_id=? AND i.status!='cancelled'
           AND COALESCE(date(i.date),date(i.start_datetime))>=date(?)
           AND COALESCE(date(i.date),date(i.start_datetime))<date(?)""",
      [stationId, start, endExclusive],
    );
    final currentSettings = await settings();
    final partialHour = currentSettings['partial_hour'] != 'false';
    final specialMinuteRate =
        currentSettings['work_price_report_display_special_rate'] == 'true';
    var irrigationNetTotal = 0;
    for (final row in cloudRows) {
      final type = '${row['system_type'] ?? ''}';
      final source = '${row['hybrid_source'] ?? ''}';
      final isSolar = type == 'solar' ||
          (type == 'equivalent_hybrid' && source == 'solar');
      final minutes = ((row['chargeable_minutes'] as num?)?.toInt() ??
              (((row['minutes'] as num?)?.toInt() ?? 0) -
                  ((row['cloud_minutes'] as num?)?.toInt() ?? 0)))
          .clamp(0, 100000000)
          .toInt();
      final originalMinutes =
          ((row['minutes'] as num?)?.toInt() ?? 0).clamp(0, 100000000).toInt();
      final rate = type == 'solar' || (type == 'equivalent_hybrid' && source == 'solar')
          ? ((row['solar_hourly_rate_snapshot'] as num?)?.toInt() ?? 0)
          : type == 'equivalent_hybrid'
              ? (source == 'diesel'
                  ? ((row['hybrid_diesel_hourly_rate_snapshot'] as num?)?.toInt() ?? 0)
                  : ((row['third_type_hourly_rate_snapshot'] as num?)?.toInt() ?? 0))
              : ((row['water_hourly_rate_snapshot'] as num?)?.toInt() ?? 0);
      final dieselAmount = (row['diesel_amount'] as num?)?.toInt() ?? 0;
      final savedMinuteRate =
          (row['work_minute_rate_snapshot'] as num?)?.toInt() ?? 0;
      int amount(int duration) {
        if (specialMinuteRate && row['beneficiary_id'] != null &&
            savedMinuteRate > 0) {
          return ReportMinutePricing.amountAtMinuteRate(duration, savedMinuteRate) +
              dieselAmount;
        }
        if (rate <= 0) return (row['total_amount'] as num?)?.toInt() ?? 0;
        return AccountingCalculations.amountForMinutes(
              duration, rate, 'up', partialHour,
            ) +
            dieselAmount;
      }
      irrigationNetTotal += amount(isSolar ? minutes : originalMinutes);
    }
    return {
      'station_id': stationId,
      'from': start,
      'to_exclusive': endExclusive,
      'irrigation_count': (irrigationTotals.first['count'] as num?)?.toInt() ?? 0,
      'irrigation_total': irrigationTotal,
      'irrigation_net_total': irrigationNetTotal,
      'cloud_deduction_total': (irrigationTotal - irrigationNetTotal).clamp(0, 1 << 62),
      'ledger_revenue_total': ledgerTotal,
      'difference': irrigationTotal - ledgerTotal,
      'cancelled_irrigation_count': (cancelled.first['count'] as num?)?.toInt() ?? 0,
      'cancelled_irrigation_total': (cancelled.first['total'] as num?)?.round() ?? 0,
      'irrigation_audit_event_count': (auditEventCount.first['count'] as num?)?.toInt() ?? 0,
      'irrigation_audit_events': auditEvents,
      'mismatched_irrigations': perIrrigation,
    };
  }

  Future<Map<String, Object?>> partnerProfitSummary({required DateTime from, required DateTime to}) async {
    final stationId = await accounting.currentStationId();
    final start = DateTime(from.year, from.month, from.day);
    final endExclusive = DateTime(to.year, to.month, to.day + 1);
    final args = [stationId, start.toIso8601String(), endExclusive.toIso8601String()];
    Future<int> value(String sql) async => ((await db.rawQuery(sql, args)).first['n'] as num?)?.round() ?? 0;
    Future<int> currentLiability(String code) async => ((await db.rawQuery(
      "SELECT COALESCE(SUM(jl.credit-jl.debit),0) n FROM journal_lines jl JOIN journal_entries je ON je.id=jl.journal_entry_id JOIN accounts a ON a.id=jl.account_id WHERE je.station_id=? AND je.status='posted' AND (a.code=? OR a.parent_id=(SELECT id FROM accounts WHERE code=?))",
      [stationId, code, code],
    )).first['n'] as num?)?.round() ?? 0;
    final revenue = await value("SELECT COALESCE(SUM(CASE WHEN a.type='revenue' THEN jl.credit-jl.debit ELSE 0 END),0) n FROM journal_lines jl JOIN journal_entries je ON je.id=jl.journal_entry_id JOIN accounts a ON a.id=jl.account_id WHERE je.station_id=? AND je.status='posted' AND COALESCE(je.reference_type,'') NOT IN ('year_close','year_close_reversal') AND je.date>=? AND je.date<?");
    final recordedDifference = await value(
      "SELECT COALESCE(SUM(CASE WHEN COALESCE(partner_calculation_override_enabled_snapshot,0)=1 THEN COALESCE(water_amount,0)-COALESCE(partner_calculation_amount_snapshot,0) ELSE COALESCE(work_difference_snapshot,0) END),0) n "
      "FROM irrigations WHERE station_id=? AND status!='cancelled' "
      "AND start_datetime>=? AND start_datetime<?",
    );
    final hourlyBaseRevenue = revenue - recordedDifference;
    final expenses = await value("SELECT COALESCE(SUM(CASE WHEN a.type='expense' AND a.code NOT IN ('5000','5040','5050') THEN jl.debit-jl.credit ELSE 0 END),0) n FROM journal_lines jl JOIN journal_entries je ON je.id=jl.journal_entry_id JOIN accounts a ON a.id=jl.account_id WHERE je.station_id=? AND je.status='posted' AND COALESCE(je.reference_type,'') NOT IN ('year_close','year_close_reversal') AND je.date>=? AND je.date<?");
    final workers = await value("SELECT COALESCE(SUM(CASE WHEN a.code IN ('5000','5040','5050') THEN jl.debit-jl.credit ELSE 0 END),0) n FROM journal_lines jl JOIN journal_entries je ON je.id=jl.journal_entry_id JOIN accounts a ON a.id=jl.account_id WHERE je.station_id=? AND je.status='posted' AND COALESCE(je.reference_type,'') NOT IN ('year_close','year_close_reversal') AND je.date>=? AND je.date<?");
    return {
      'revenue': revenue,
      'work_difference': recordedDifference,
      'hourly_base_revenue': hourlyBaseRevenue,
      'expenses': expenses,
      'workers': workers,
      'worker_due': await currentLiability('2100'),
      'partner_due': await currentLiability('2200'),
      'distributable': AccountingCalculations.distributableProfit(totalRevenue: hourlyBaseRevenue, generalExpenses: expenses, workerEntitlements: workers),
      'gross_distributable': AccountingCalculations.distributableProfit(totalRevenue: hourlyBaseRevenue, generalExpenses: 0, workerEntitlements: workers),
    };
  }

  Future<List<Map<String, Object?>>> report(
    String key, {
    DateTime? from,
    DateTime? to,
    int? beneficiaryId,
    int? workerId,
    int? partnerId,
    String? systemType,
    int? cashboxId,
    int? paymentMethodId,
    String? category,
    String? status,
    String? expenseSystemType,
  }) async {
    final args = <Object?>[];
    final currentSettings = await settings();
    final currentSystemType = currentSettings['system_type'] ?? 'diesel';
    if (key == 'diesel_inventory' &&
        !const ['diesel', 'equivalent_hybrid'].contains(currentSystemType)) {
      throw StateError('تقرير الديزل غير متاح لأن المنظومة الحالية ليست ديزل');
    }
    final allSystems = systemType == 'all';
    systemType ??= currentSystemType;
    String iw = "i.status!='cancelled'";
    if (from != null) {
      iw += ' AND i.start_datetime>=?';
      args.add(from.toIso8601String());
    }
    if (to != null) {
      iw += ' AND i.start_datetime<?';
      args.add(to.add(const Duration(days: 1)).toIso8601String());
    }
    if (beneficiaryId != null) {
      iw += ' AND i.beneficiary_id=?';
      args.add(beneficiaryId);
    }
    if (!allSystems) {
      iw += ' AND i.system_type=?';
      args.add(systemType);
    }
    switch (key) {
      case 'invoices':
        {
          final a = <Object?>[];
          final filters = <String>["i.status!='cancelled'"];
          if (from != null) {
            filters.add("COALESCE(date(i.date),date(i.start_datetime))>=date(?)");
            a.add(from.toIso8601String());
          }
          if (to != null) {
            filters.add("COALESCE(date(i.date),date(i.start_datetime))<=date(?)");
            a.add(to.toIso8601String());
          }
          if (beneficiaryId != null) {
            filters.add('i.beneficiary_id=?');
            a.add(beneficiaryId);
          }
          if (workerId != null) {
            filters.add('i.worker_id=?');
            a.add(workerId);
          }
          if (partnerId != null) {
            filters.add('i.partner_id=?');
            a.add(partnerId);
          }
          if (!allSystems) {
            filters.add('i.system_type=?');
            a.add(systemType);
          }
          return db.rawQuery(
            '''SELECT i.id invoice_id,
                      (SELECT COALESCE(SUM(dm.liters),0) FROM diesel_movements dm WHERE dm.irrigation_id=i.id AND dm.station_id=i.station_id AND dm.kind='consumption') diesel_consumption_liters,
                      i.beneficiary_id,i.worker_id,i.partner_id,
                      COALESCE(NULLIF(TRIM(b.name),''),NULLIF(TRIM(wk.name),''),NULLIF(TRIM(pt.name),''),'غير محدد') party_name,
                      CASE WHEN COALESCE(i.is_quick,0)=1 THEN NULL ELSE i.start_datetime END start_datetime,
                      CASE WHEN COALESCE(i.is_quick,0)=1 THEN NULL ELSE i.end_datetime END end_datetime,
                      COALESCE(i.is_quick,0) is_quick,
                      COALESCE(i.minutes,0) minutes,
                      COALESCE(i.cloud_minutes,0) cloud_minutes,
                      COALESCE(i.chargeable_minutes,i.minutes,0) chargeable_minutes,
                      i.system_type,
                      COALESCE(i.solar_hourly_rate_snapshot,0) solar_hourly_rate_snapshot,
                      COALESCE(i.water_hourly_rate_snapshot,0) water_hourly_rate_snapshot,
                      COALESCE(i.third_type_hourly_rate_snapshot,0) third_type_hourly_rate_snapshot,
                      COALESCE(i.hybrid_source,'') hybrid_source,
                      COALESCE(i.hybrid_diesel_hourly_rate_snapshot,0) hybrid_diesel_hourly_rate_snapshot,
                      COALESCE(i.agreed_hourly_rate_snapshot,0) agreed_hourly_rate_snapshot,
                      COALESCE(i.beneficiary_price_mode_snapshot,'station') beneficiary_price_mode_snapshot,
                      COALESCE(i.beneficiary_price_value_snapshot,0) beneficiary_price_value_snapshot,
                      COALESCE(i.work_minute_rate_snapshot,0) work_minute_rate_snapshot,
                      COALESCE(i.work_price_enabled_snapshot,0) work_price_enabled_snapshot,
                      COALESCE(i.work_base_water_amount_snapshot,0) work_base_water_amount_snapshot,
                      COALESCE(i.work_difference_snapshot,0) work_difference_snapshot,
                      COALESCE(i.partner_calculation_amount_snapshot,0) partner_calculation_amount_snapshot,
                      COALESCE(i.partner_hourly_rate_snapshot,0) partner_hourly_rate_snapshot,
                      COALESCE(i.beneficiary_amount_override_enabled_snapshot,0) beneficiary_amount_override_enabled_snapshot,
                      COALESCE(i.partner_calculation_override_enabled_snapshot,0) partner_calculation_override_enabled_snapshot,
                      COALESCE(i.water_amount,0) water_amount,
                      COALESCE(i.diesel_amount,0) diesel_amount,
                      COALESCE(i.total_amount,0) total_amount,
                      COALESCE(i.paid_amount,0) paid_amount,
                      COALESCE(i.notes,'') notes
               FROM irrigations i
               LEFT JOIN beneficiaries b ON b.id=i.beneficiary_id
               LEFT JOIN workers wk ON wk.id=i.worker_id
               LEFT JOIN partners pt ON pt.id=i.partner_id
               WHERE ${filters.join(' AND ')}
               ORDER BY i.start_datetime DESC''',
            a,
          );
        }
      case 'irrigations':
        {
          final a = <Object?>[];
          var w = "i.status!='cancelled'";
          // استخدم تاريخ العملية إن كان SQLite يستطيع قراءته، وإلا فارجع
          // إلى start_datetime. طبّق حدّي الفترة على التاريخ الفعلي نفسه.
          if (from != null) {
            w += ' AND COALESCE(date(i.date), date(i.start_datetime))>=date(?)';
            a.add(from.toIso8601String());
          }
          if (to != null) {
            w += ' AND COALESCE(date(i.date), date(i.start_datetime))<=date(?)';
            a.add(to.toIso8601String());
          }
          if (beneficiaryId != null) { w += ' AND i.beneficiary_id=?'; a.add(beneficiaryId); }
          if (workerId != null) {
            w += " AND (i.worker_id=? OR i.operator_worker_id=? OR EXISTS (SELECT 1 FROM worker_transactions wt WHERE wt.worker_id=? AND wt.reference_type='irrigation' AND wt.reference_id=i.id AND wt.type='irrigation'))";
            a.addAll([workerId, workerId, workerId]);
          }
          if (partnerId != null) { w += ' AND i.partner_id=?'; a.add(partnerId); }
          if (systemType != 'all') { w += ' AND i.system_type=?'; a.add(systemType); }
          return db.rawQuery(
            '''SELECT i.id irrigation_id,i.beneficiary_id,COALESCE(b.name,wk.name,pt.name,'غير محدد') party_name,
                      COALESCE(date(i.date), date(i.start_datetime)) date,
                      CASE WHEN COALESCE(i.is_quick,0)=1 THEN NULL ELSE i.start_datetime END start_datetime,
                      CASE WHEN COALESCE(i.is_quick,0)=1 THEN NULL ELSE i.end_datetime END end_datetime,
                      COALESCE(i.is_quick,0) is_quick,i.system_type,i.minutes,i.paid_amount,i.total_amount,
                      COALESCE(i.hybrid_source,'') hybrid_source,
                      (SELECT COALESCE(SUM(dm.liters),0) FROM diesel_movements dm WHERE dm.irrigation_id=i.id AND dm.station_id=i.station_id AND dm.kind='consumption') diesel_consumption_liters,
                      COALESCE(i.cloud_minutes,0) cloud_minutes,
                      CASE WHEN COALESCE(i.cloud_minutes,0)>0 THEN 'discounted' ELSE 'none' END cloud_status,
                      COALESCE(i.notes,'') notes,
                      COALESCE(i.beneficiary_price_mode_snapshot,'station') beneficiary_price_mode_snapshot,
                      COALESCE(i.beneficiary_price_value_snapshot,0) beneficiary_price_value_snapshot
               FROM irrigations i
               LEFT JOIN beneficiaries b ON b.id=i.beneficiary_id
               LEFT JOIN workers wk ON wk.id=i.worker_id
               LEFT JOIN partners pt ON pt.id=i.partner_id
               WHERE $w ORDER BY i.start_datetime DESC''', a);
        }
      case 'cash_flow':
        {
          final a = <Object?>[];
          final paymentWhere = <String>['p.status=\'posted\''];
          final expenseWhere = <String>["e.status='posted'"];
          if (from != null) { paymentWhere.add('p.date>=?'); expenseWhere.add('e.date>=?'); a.add(from.toIso8601String()); }
          if (to != null) { paymentWhere.add('p.date<?'); expenseWhere.add('e.date<?'); a.add(to.add(const Duration(days: 1)).toIso8601String()); }
          if (cashboxId != null) { paymentWhere.add('p.cashbox_id=?'); expenseWhere.add('e.cashbox_id=?'); a.add(cashboxId); }
          if (paymentMethodId != null) { paymentWhere.add('p.payment_method_id=?'); expenseWhere.add('e.payment_method_id=?'); a.add(paymentMethodId); }
          return db.rawQuery("SELECT date,kind,amount,title FROM (SELECT p.date,'payment' kind,CASE WHEN p.beneficiary_id IS NULL THEN -p.amount ELSE p.amount END amount,CASE WHEN p.beneficiary_id IS NULL THEN 'دفع' ELSE 'قبض' END title FROM payments p WHERE ${paymentWhere.join(' AND ')} UNION ALL SELECT e.date,'expense',-e.amount,e.title FROM expenses e WHERE ${expenseWhere.join(' AND ')}) ORDER BY date DESC", [...a, ...a]);
        }
      case 'time_comparison':
        {
          final q = "SELECT substr(i.date,1,7) month,i.system_type,SUM(i.minutes) minutes,SUM(i.chargeable_minutes) chargeable_minutes,COUNT(*) operations,SUM(i.total_amount) total FROM irrigations i WHERE $iw GROUP BY month,i.system_type ORDER BY month,i.system_type";
          return db.rawQuery(q, args);
        }
      case 'global_financial':
        return <Map<String,Object?>>[];
      case 'monthly_financial':
        {
          final stationId = await accounting.currentStationId();
          // SQL placeholder order: station context, scoped expense date range,
          // irrigation filters in months CTE, month expense date filters, then
          // the same irrigation filters in month_income CTE.
          final queryArgs = <Object?>[stationId];
          final scopedExpenseFilters = <String>[];
          if (from != null) {
            scopedExpenseFilters.add('e.date>=?');
            queryArgs.add(from.toIso8601String());
          }
          if (to != null) {
            scopedExpenseFilters.add('e.date<?');
            queryArgs.add(to.add(const Duration(days: 1)).toIso8601String());
          }
          final scopedExpenseWhere = scopedExpenseFilters.isEmpty
              ? ''
              : ' AND ${scopedExpenseFilters.join(' AND ')}';
          // Month list date filters: income, expenses, then collections.
          final expenseMonthFilters = <String>[];
          if (from != null) expenseMonthFilters.add('e.date>=?');
          if (to != null) expenseMonthFilters.add('e.date<?');
          final expenseMonthWhere = expenseMonthFilters.isEmpty
              ? ''
              : ' AND ${expenseMonthFilters.join(' AND ')}';
          final paymentMonthFilters = <String>[];
          if (from != null) paymentMonthFilters.add('p.date>=?');
          if (to != null) paymentMonthFilters.add('p.date<?');
          final paymentMonthWhere = paymentMonthFilters.isEmpty
              ? ''
              : ' AND ${paymentMonthFilters.join(' AND ')}';
          final collectionFilters = <String>[];
          if (from != null) collectionFilters.add('p.date>=?');
          if (to != null) collectionFilters.add('p.date<?');
          final collectionWhere = collectionFilters.isEmpty
              ? ''
              : ' AND ${collectionFilters.join(' AND ')}';
          // SQL placeholder order after the scoped expense filters:
          // irrigation month, expense month, payment month, collection dates,
          // then the repeated irrigation filter for month_income.
          queryArgs.addAll(args);
          queryArgs.addAll(expenseMonthFilters.map((filter) => filter.contains('>=') ? from!.toIso8601String() : to!.add(const Duration(days: 1)).toIso8601String()));
          queryArgs.addAll(paymentMonthFilters.map((filter) => filter.contains('>=') ? from!.toIso8601String() : to!.add(const Duration(days: 1)).toIso8601String()));
          queryArgs.addAll(collectionFilters.map((filter) => filter.contains('>=') ? from!.toIso8601String() : to!.add(const Duration(days: 1)).toIso8601String()));
          // Apply the exact same date, beneficiary, and system filters to the
          // income aggregation; otherwise a partial-month report allocates shared
          // expenses using revenue outside the selected range.
          final monthIncomeWhere = iw.replaceAll('i.', 'x.');
          queryArgs.addAll(args);
          return db.rawQuery(
            '''WITH station_context AS (SELECT ? AS station_id),
              scoped_irrigations AS (
                SELECT i.* FROM irrigations i CROSS JOIN station_context s
                WHERE i.station_id=s.station_id
              ),
              scoped_expenses AS (
                SELECT e.* FROM expenses e CROSS JOIN station_context s
                WHERE e.status='posted' AND e.partner_id IS NULL AND e.worker_id IS NULL AND e.beneficiary_id IS NULL
                  AND (e.station_id=s.station_id OR (e.station_id IS NULL AND EXISTS (
                    SELECT 1 FROM cashboxes cb WHERE cb.id=e.cashbox_id AND cb.station_id=s.station_id
                  )))$scopedExpenseWhere
              ),
              scoped_payments AS (
                SELECT p.* FROM payments p JOIN beneficiaries b ON b.id=p.beneficiary_id
                CROSS JOIN station_context s
                WHERE p.status='posted' AND b.station_id=s.station_id
              ),
              months AS (
                SELECT substr(i.date,1,7) AS month FROM scoped_irrigations i
                WHERE $iw GROUP BY substr(i.date,1,7)
                UNION
                SELECT substr(e.date,1,7) AS month FROM scoped_expenses e
                WHERE 1=1$expenseMonthWhere GROUP BY substr(e.date,1,7)
                UNION
                SELECT substr(p.date,1,7) AS month FROM scoped_payments p
                WHERE 1=1$paymentMonthWhere GROUP BY substr(p.date,1,7)
              ),
              month_collections AS (
                SELECT substr(p.date,1,7) month, SUM(p.amount) collections
                FROM scoped_payments p WHERE 1=1${collectionWhere} GROUP BY substr(p.date,1,7)
              ),
              month_receivables AS (
                SELECT m.month,
                  COALESCE((SELECT SUM(jl.debit-jl.credit)
                    FROM journal_lines jl
                    JOIN journal_entries je ON je.id=jl.journal_entry_id
                    JOIN accounts a ON a.id=jl.account_id
                    CROSS JOIN station_context s
                    WHERE je.station_id=s.station_id AND je.status='posted'
                      AND je.date<date(m.month||'-01','+1 month')
                      AND a.code='1200'),0) beneficiary_receivable
                FROM months m
              ),
              month_income AS (
                SELECT substr(x.date,1,7) month,
                  SUM(CASE WHEN x.hybrid_source='solar' THEN x.total_amount ELSE 0 END) solar_income,
                  SUM(CASE WHEN x.hybrid_source='diesel' THEN x.total_amount ELSE 0 END) diesel_income,
                  SUM(CASE WHEN x.hybrid_source IS NULL OR x.hybrid_source NOT IN ('solar','diesel') THEN x.total_amount ELSE 0 END) unknown_income,
                  SUM(x.total_amount) income
                FROM scoped_irrigations x WHERE $monthIncomeWhere GROUP BY substr(x.date,1,7)
              ),
              month_expenses AS (
                SELECT substr(e.date,1,7) month, SUM(e.amount) expenses,
                  SUM(CASE WHEN e.expense_system_type='solar' THEN e.amount ELSE 0 END) solar_direct_expenses,
                  SUM(CASE WHEN e.expense_system_type='diesel' THEN e.amount ELSE 0 END) diesel_direct_expenses,
                  SUM(CASE WHEN e.expense_system_type='shared' OR e.expense_system_type IS NULL THEN e.amount ELSE 0 END) shared_expenses
                FROM scoped_expenses e GROUP BY substr(e.date,1,7)
              )
              SELECT m.month, COALESCE(i.income,0) income, COALESCE(e.expenses,0) expenses,
                COALESCE(mc.collections,0) collections,
                COALESCE(i.income,0)-COALESCE(mc.collections,0) uncollected_difference,
                COALESCE(mr.beneficiary_receivable,0) beneficiary_receivable,
                COALESCE(i.solar_income,0) solar_income, COALESCE(i.diesel_income,0) diesel_income,
                COALESCE(i.unknown_income,0) unknown_income,
                COALESCE(e.solar_direct_expenses,0) solar_direct_expenses,
                COALESCE(e.diesel_direct_expenses,0) diesel_direct_expenses,
                COALESCE(e.shared_expenses,0) shared_expenses,
                CASE WHEN COALESCE(i.solar_income,0)+COALESCE(i.diesel_income,0)>0
                  THEN ROUND(COALESCE(e.shared_expenses,0)*COALESCE(i.solar_income,0)*1.0/
                    (COALESCE(i.solar_income,0)+COALESCE(i.diesel_income,0))) ELSE 0 END solar_shared_allocation,
                CASE WHEN COALESCE(i.solar_income,0)+COALESCE(i.diesel_income,0)>0
                  THEN COALESCE(e.shared_expenses,0)-ROUND(COALESCE(e.shared_expenses,0)*COALESCE(i.solar_income,0)*1.0/
                    (COALESCE(i.solar_income,0)+COALESCE(i.diesel_income,0))) ELSE 0 END diesel_shared_allocation,
                CASE WHEN COALESCE(i.solar_income,0)+COALESCE(i.diesel_income,0)=0
                  THEN COALESCE(e.shared_expenses,0) ELSE 0 END unallocated_shared_expenses
              FROM months m LEFT JOIN month_income i ON i.month=m.month
                LEFT JOIN month_expenses e ON e.month=m.month
                LEFT JOIN month_collections mc ON mc.month=m.month
                LEFT JOIN month_receivables mr ON mr.month=m.month
                ORDER BY m.month''',
            queryArgs,
          );
        }
      case 'income':
        {
          // Type 3 income is separated by irrigation source; preserve the
          // generic income grouping for every other station type.
          if (currentSystemType == 'equivalent_hybrid') {
            return _systemReportWithOverall(
              """SELECT
                CASE
                  WHEN COALESCE(i.hybrid_source,'')='solar' THEN 'solar'
                  WHEN COALESCE(i.hybrid_source,'')='diesel' THEN 'diesel'
                  ELSE 'unclassified'
                END system_type,
                COUNT(*) operations,
                SUM(i.water_amount) water_income,
                SUM(i.diesel_amount) diesel_income,
                SUM(i.total_amount) total
                FROM irrigations i WHERE $iw
                GROUP BY CASE
                  WHEN COALESCE(i.hybrid_source,'')='solar' THEN 'solar'
                  WHEN COALESCE(i.hybrid_source,'')='diesel' THEN 'diesel'
                  ELSE 'unclassified'
                END""",
              args,
            );
          }
          return _systemReportWithOverall(
            "SELECT i.system_type,COUNT(*) operations,SUM(i.water_amount) water_income,SUM(i.diesel_amount) diesel_income,SUM(i.total_amount) total FROM irrigations i WHERE $iw GROUP BY i.system_type",
            args,
          );
        }
      case 'payment_methods':
        {
          // Apply the same selected filters used by the preview and PDF export.
          // Keep LEFT JOIN so configured methods remain visible with zero totals
          // when a date/cashbox filter has no matching payments.
          final paymentJoin = <String>[
            "p.payment_method_id=pm.id",
            "p.status='posted'",
          ];
          final a = <Object?>[];
          if (from != null) {
            paymentJoin.add('date(p.date)>=date(?)');
            a.add(from.toIso8601String());
          }
          if (to != null) {
            paymentJoin.add('date(p.date)<=date(?)');
            a.add(to.toIso8601String());
          }
          if (cashboxId != null) {
            paymentJoin.add('p.cashbox_id=?');
            a.add(cashboxId);
          }
          final where = <String>[];
          if (paymentMethodId != null) {
            where.add('pm.id=?');
            a.add(paymentMethodId);
          }
          return db.rawQuery(
            '''SELECT pm.name method_name,pm.type,pm.account_number,pm.bank_name,
                      COALESCE(SUM(p.amount),0) total
               FROM payment_methods pm
               LEFT JOIN payments p ON ${paymentJoin.join(' AND ')}
               ${where.isEmpty ? '' : 'WHERE ${where.join(' AND ')}'}
               GROUP BY pm.id
               ORDER BY pm.name''',
            a,
          );
        }
      case 'expenses':
        {
          final a = <Object?>[];
          var w = '1=1';
          if (status != null && status.isNotEmpty) {
            w += ' AND status=?';
            a.add(status);
          } else {
            w += " AND status='posted'";
          }
          if (from != null) {
            w += ' AND date>=?';
            a.add(from.toIso8601String());
          }
          if (to != null) {
            w += ' AND date<?';
            a.add(to.add(const Duration(days: 1)).toIso8601String());
          }
          if (cashboxId != null) {
            w += ' AND cashbox_id=?';
            a.add(cashboxId);
          }
          if (paymentMethodId != null) {
            w += ' AND payment_method_id=?';
            a.add(paymentMethodId);
          }
          if (category != null) {
            w += ' AND category=?';
            a.add(category);
          }
          if (expenseSystemType != null &&
              expenseSystemType != 'all' &&
              currentSystemType == 'equivalent_hybrid') {
            // Hybrid source reports must also include legacy/unassigned shared
            // station expenses; regular diesel/solar stations have one source
            // and their records commonly carry the shared compatibility value.
            w += " AND (expense_system_type=? OR expense_system_type='shared' OR expense_system_type IS NULL)";
            a.add(expenseSystemType);
          }
          return db.rawQuery(
            'SELECT category,COUNT(*) count,COALESCE(SUM(amount),0) total FROM expenses WHERE $w GROUP BY category ORDER BY total DESC',
            a,
          );
        }
      case 'cashboxes':
        return db.rawQuery(
          "SELECT c.name,SUM(CASE WHEN t.to_cashbox_id=c.id THEN t.amount ELSE 0 END) incoming,SUM(CASE WHEN t.from_cashbox_id=c.id THEN t.amount ELSE 0 END) outgoing,c.current_balance FROM cashboxes c LEFT JOIN cashbox_transfers t ON t.to_cashbox_id=c.id OR t.from_cashbox_id=c.id GROUP BY c.id",
        );
      case 'queue_bookings':
        return db.rawQuery(
          "SELECT 'queue' source,b.name,q.status,q.created_at date FROM queue_entries q JOIN beneficiaries b ON b.id=q.beneficiary_id UNION ALL SELECT 'booking',b.name,br.status,br.created_at FROM booking_requests br JOIN beneficiaries b ON b.id=br.beneficiary_id ORDER BY date DESC",
        );
      case 'payment_log':
        {
          final a = <Object?>[];
          var w = 'p.status=\'posted\'';
          if (from != null) {
            w += ' AND p.date>=?';
            a.add(from.toIso8601String());
          }
          if (to != null) {
            w += ' AND p.date<?';
            a.add(to.add(const Duration(days: 1)).toIso8601String());
          }
          if (cashboxId != null) {
            w += ' AND p.cashbox_id=?';
            a.add(cashboxId);
          }
          if (paymentMethodId != null) {
            w += ' AND p.payment_method_id=?';
            a.add(paymentMethodId);
          }
          return db.rawQuery(
            'SELECT p.*,COALESCE(b.name,COALESCE(w.name,pt.name)) party_name,pm.name method_name,c.name cashbox_name FROM payments p LEFT JOIN beneficiaries b ON b.id=p.beneficiary_id LEFT JOIN workers w ON w.id=p.worker_id LEFT JOIN partners pt ON pt.id=p.partner_id LEFT JOIN payment_methods pm ON pm.id=p.payment_method_id LEFT JOIN cashboxes c ON c.id=p.cashbox_id WHERE $w ORDER BY p.date DESC',
            a,
          );
        }
      case 'beneficiary_statement':
      case 'beneficiary_detailed':
        {
          if (beneficiaryId != null) {
            final rows = await beneficiaryStatement(beneficiaryId, from: from, to: to);
            return rows.where((row) => !('${row['type'] ?? ''}'.contains('reversal'))).toList();
          }
          final allBeneficiaries = await db.rawQuery(
            "SELECT id,name FROM beneficiaries WHERE status='active' ORDER BY name",
          );
          final combined = <Map<String, Object?>>[];
          for (final beneficiary in allBeneficiaries) {
            final id = (beneficiary['id'] as num).toInt();
            final name = '${beneficiary['name'] ?? 'غير محدد'}';
            final statement = await beneficiaryStatement(id, from: from, to: to);
            for (final row in statement) {
              combined.add({
                ...row,
                // Movement IDs repeat across beneficiaries; use the party ID
                // to aggregate one closing balance per beneficiary.
                'beneficiary_id': id,
                'beneficiary_name': name,
                'description': '$name - ${row['description'] ?? ''}',
              });
            }
          }
          return combined;
        }
      case 'beneficiary_stats':
        if (currentSystemType == 'equivalent_hybrid') {
          return db.rawQuery(
            """SELECT b.id,b.name,
              COALESCE(SUM(CASE WHEN COALESCE(i.hybrid_source,'') IN ('solar','diesel') THEN 1 ELSE 0 END),0) irrigations,
              COALESCE(SUM(CASE WHEN COALESCE(i.hybrid_source,'') IN ('solar','diesel') THEN i.minutes ELSE 0 END),0) minutes,
              COALESCE(SUM(CASE WHEN COALESCE(i.hybrid_source,'') IN ('solar','diesel') THEN i.total_amount ELSE 0 END),0) total,
              SUM(CASE WHEN COALESCE(i.hybrid_source,'')='solar' THEN 1 ELSE 0 END) solar_irrigations,
              COALESCE(SUM(CASE WHEN COALESCE(i.hybrid_source,'')='solar' THEN i.minutes ELSE 0 END),0) solar_minutes,
              COALESCE(SUM(CASE WHEN COALESCE(i.hybrid_source,'')='solar' THEN i.total_amount ELSE 0 END),0) solar_total,
              SUM(CASE WHEN COALESCE(i.hybrid_source,'')='diesel' THEN 1 ELSE 0 END) diesel_irrigations,
              COALESCE(SUM(CASE WHEN COALESCE(i.hybrid_source,'')='diesel' THEN i.minutes ELSE 0 END),0) diesel_minutes,
              COALESCE(SUM(CASE WHEN COALESCE(i.hybrid_source,'')='diesel' THEN i.total_amount ELSE 0 END),0) diesel_total
              FROM beneficiaries b
              LEFT JOIN irrigations i ON i.beneficiary_id=b.id AND $iw
              GROUP BY b.id ORDER BY total DESC""",
            args,
          );
        }
        return db.rawQuery(
          "SELECT b.id,b.name,COUNT(i.id) irrigations,COALESCE(SUM(i.minutes),0) minutes,COALESCE(SUM(i.total_amount),0) total FROM beneficiaries b LEFT JOIN irrigations i ON i.beneficiary_id=b.id AND i.status!='cancelled' GROUP BY b.id ORDER BY total DESC",
        );
      case 'needy':
        return db.rawQuery(
          "SELECT b.id,b.name,b.phone,${await _balanceSql()} balance FROM beneficiaries b WHERE b.is_needy=1 AND b.status='active' ORDER BY b.name",
        );
      case 'diesel_inventory':
        {
          var rows = await diesel();
          if (from != null) rows = rows.where((x) => DateTime.tryParse('${x['date']}')?.isAfter(from.subtract(const Duration(seconds: 1))) ?? true).toList();
          if (to != null) rows = rows.where((x) => DateTime.tryParse('${x['date']}')?.isBefore(to.add(const Duration(days: 1))) ?? true).toList();
          return rows;
        }
      case 'activity_overview':
        {
          if (currentSystemType == 'equivalent_hybrid') {
            return _systemReportWithOverall(
              """SELECT
                CASE
                  WHEN COALESCE(i.hybrid_source,'')='solar' THEN 'solar'
                  WHEN COALESCE(i.hybrid_source,'')='diesel' THEN 'diesel'
                  ELSE 'unclassified'
                END system_type,
                COUNT(*) operations,
                SUM(i.minutes) minutes,
                SUM(i.total_amount) total,
                SUM(CASE WHEN COALESCE(i.hybrid_source,'')='diesel' THEN i.diesel_amount ELSE 0 END) diesel_cost
                FROM irrigations i WHERE $iw
                GROUP BY CASE
                  WHEN COALESCE(i.hybrid_source,'')='solar' THEN 'solar'
                  WHEN COALESCE(i.hybrid_source,'')='diesel' THEN 'diesel'
                  ELSE 'unclassified'
                END""",
              args,
            );
          }
          return _systemReportWithOverall(
            "SELECT i.system_type,COUNT(*) operations,SUM(i.minutes) minutes,SUM(i.total_amount) total FROM irrigations i WHERE $iw GROUP BY i.system_type",
            args,
          );
        }
      case 'oil_status':
        {
          // This is a maintenance-status report, not a total of unrelated
          // oil/grease expense categories. Read the station's active oil cycle.
          final stationId = await accounting.currentStationId();
          final status = await DieselOilService(db).load(stationId);
          final latest = status.history.where((row) => row['status'] == 'posted');
          final lastChange = latest.isEmpty ? null : latest.first['date'];
          return <Map<String, Object?>>[
            {
              'state': switch (status.state) {
                'unset' => 'غير مضبوط',
                'due' => 'حان موعد تغيير الزيت',
                'warning' => 'اقترب موعد تغيير الزيت',
                _ => 'الزيت ضمن المدة',
              },
              'used_minutes': status.usedMinutes,
              'remaining_minutes': status.remaining,
              'interval_minutes': status.interval,
              'last_change': lastChange,
              'cycle': status.cycle,
            },
          ];
        }
      case 'all_party_debts':
        {
          // Beneficiary debt keeps its existing display-only minute-rate rule.
          // This new combined view never feeds the profit/distribution summaries.
          final beneficiaryRows = await report('debts', to: to);
          final combined = <Map<String, Object?>>[
            for (final row in beneficiaryRows)
              {...row, 'party_type': 'beneficiary', 'party_id': row['id']},
          ];
          // Personal ledger convention: positive = owed TO worker/partner,
          // negative = owed BY them. In this unified debts report, positive
          // always means owed BY the person, just like beneficiary balances.
          final cutoff = to == null
              ? null
              : DateTime(to.year, to.month, to.day + 1);
          Future<int> asOfBalance(String kind, int id, int current) async {
            if (cutoff == null) return current;
            final history = kind == 'worker'
                ? await workerTransactions(id)
                : await partnerTransactions(id);
            var balance = 0;
            for (final movement in history) {
              final when = DateTime.tryParse('${movement['date'] ?? ''}');
              if (when == null || !when.isBefore(cutoff)) continue;
              balance += (movement['signed_amount'] as num?)?.round() ?? 0;
            }
            return balance;
          }

          for (final person in await workers()) {
            final id = (person['id'] as num).toInt();
            final actual = await asOfBalance(
              'worker', id, (person['balance'] as num?)?.round() ?? 0,
            );
            combined.add({
              'id': id,
              'party_id': id,
              'party_type': 'worker',
              'name': person['name'],
              'phone': person['phone'],
              'balance': -actual,
            });
          }
          for (final person in await partners()) {
            final id = (person['id'] as num).toInt();
            final actual = await asOfBalance(
              'partner', id, (person['balance'] as num?)?.round() ?? 0,
            );
            combined.add({
              'id': id,
              'party_id': id,
              'party_type': 'partner',
              'name': person['name'],
              'phone': person['phone'],
              'balance': -actual,
            });
          }
          combined.sort((a, b) {
            final first = ((a['balance'] as num?) ?? 0);
            final second = ((b['balance'] as num?) ?? 0);
            final byBalance = second.compareTo(first);
            if (byBalance != 0) return byBalance;
            final byKind = '${a['party_type']}'.compareTo('${b['party_type']}');
            if (byKind != 0) return byKind;
            return '${a['name'] ?? ''}'.compareTo('${b['name'] ?? ''}');
          });
          return combined;
        }
      case 'debts':
        {
          // The beneficiary statement/debts always display their saved
          // special-minute-rate snapshots. "فارق العمل" affects invoices only;
          // the posted journal, partner profit and stored amounts remain intact.
          final cutoff = to?.add(const Duration(days: 1)).toIso8601String();
          final balanceExpression = cutoff == null
              ? await _balanceSql()
              : """
                b.opening_balance+b.carried_balance
                +COALESCE((SELECT SUM(CASE WHEN COALESCE(md.party_owes_station,1)=1
                    THEN md.amount ELSE -md.amount END) FROM beneficiary_manual_debts md
                  WHERE md.beneficiary_id=b.id AND md.status='posted' AND md.date<?),0)
                +COALESCE((SELECT SUM(i.total_amount) FROM irrigations i
                  WHERE i.beneficiary_id=b.id AND i.status!='cancelled' AND i.date<?),0)
                +COALESCE((SELECT SUM(d.amount) FROM diesel_movements d
                  WHERE d.beneficiary_id=b.id AND d.kind='advance'
                    AND d.irrigation_id IS NULL AND d.date<?),0)
                -COALESCE((SELECT SUM(p.amount) FROM payments p
                  WHERE p.beneficiary_id=b.id AND p.status='posted' AND p.date<?),0)
                -CASE WHEN (SELECT value FROM settings
                  WHERE key='diesel_delivery_financial_credit')='true'
                  THEN COALESCE((SELECT SUM(d2.amount) FROM diesel_movements d2
                    WHERE d2.beneficiary_id=b.id AND d2.kind='delivery' AND d2.date<?),0)
                  ELSE 0 END
              """;
          final debtArgs = cutoff == null
              ? <Object?>[]
              : <Object?>[cutoff, cutoff, cutoff, cutoff, cutoff];
          final debtRows = await db.rawQuery(
            "SELECT b.id,b.name,b.phone,$balanceExpression balance FROM beneficiaries b WHERE b.status='active' ORDER BY balance DESC,b.name",
            debtArgs,
          );
          if (debtRows.isEmpty) return debtRows;

          final beneficiaryIds = debtRows
              .map((row) => (row['id'] as num).toInt())
              .toList();
          final placeholders = List.filled(beneficiaryIds.length, '?').join(',');
          final irrigationArgs = <Object?>[...beneficiaryIds];
          final dateFilter = cutoff == null ? '' : ' AND i.date<?';
          if (cutoff != null) irrigationArgs.add(cutoff);
          final irrigationRows = await db.rawQuery(
            """SELECT i.beneficiary_id,i.minutes,i.chargeable_minutes,i.system_type,
                      i.work_minute_rate_snapshot,i.water_hourly_rate_snapshot,
                      i.solar_hourly_rate_snapshot,i.third_type_hourly_rate_snapshot,
                      i.hybrid_source,i.hybrid_diesel_hourly_rate_snapshot,
                      i.diesel_amount,i.total_amount
               FROM irrigations i
               WHERE i.beneficiary_id IN ($placeholders)
                 AND i.status!='cancelled'$dateFilter""",
            irrigationArgs,
          );
          final adjustments = <int, int>{};
          for (final irrigation in irrigationRows) {
            final id = (irrigation['beneficiary_id'] as num?)?.toInt();
            if (id == null) continue;
            final minutes = (irrigation['chargeable_minutes'] as num?)?.round()
                ?? (irrigation['minutes'] as num?)?.round() ?? 0;
            final diesel = (irrigation['diesel_amount'] as num?)?.round() ?? 0;
            final savedAmount = (irrigation['total_amount'] as num?)?.round() ?? 0;
            final minuteSnapshot =
                (irrigation['work_minute_rate_snapshot'] as num?)?.round() ?? 0;
            final minuteRate = minuteSnapshot;
            final displayedWater = minuteRate > 0
                ? ReportMinutePricing.amountAtMinuteRate(minutes, minuteRate)
                : savedAmount - diesel;
            final displayedAmount = displayedWater + diesel;
            adjustments[id] = (adjustments[id] ?? 0) + displayedAmount - savedAmount;
          }
          final adjustedRows = debtRows.map((row) {
            final id = (row['id'] as num).toInt();
            return <String, Object?>{
              ...row,
              'balance': ((row['balance'] as num?)?.round() ?? 0) +
                  (adjustments[id] ?? 0),
            };
          }).toList();
          adjustedRows.sort((a, b) {
            final byBalance = ((b['balance'] as num?) ?? 0)
                .compareTo((a['balance'] as num?) ?? 0);
            if (byBalance != 0) return byBalance;
            return '${a['name'] ?? ''}'.compareTo('${b['name'] ?? ''}');
          });
          return adjustedRows;
        }
      case 'beneficiary_list':
        return beneficiaries();
      case 'revenue_comparison':
        return db.rawQuery(
          "SELECT substr(i.date,1,7) AS month,i.system_type,SUM(i.total_amount) AS total FROM irrigations i WHERE $iw GROUP BY substr(i.date,1,7),i.system_type ORDER BY month,i.system_type",
          args,
        );
      case 'system_comparison':
        {
          // Type 3 has two distinct irrigation sources. Compare them separately
          // instead of collapsing all hybrid irrigation into one system row.
          // Keep the existing comparison query unchanged for other station types.
          if (currentSystemType == 'equivalent_hybrid') {
            return _systemReportWithOverall(
              """SELECT
                CASE
                  WHEN COALESCE(i.hybrid_source,'')='solar' THEN 'solar'
                  WHEN COALESCE(i.hybrid_source,'')='diesel' THEN 'diesel'
                  ELSE 'unclassified'
                END system_type,
                COUNT(*) operations,
                SUM(i.minutes) minutes,
                SUM(i.total_amount) total,
                SUM(CASE WHEN COALESCE(i.hybrid_source,'')='diesel'
                  THEN COALESCE(i.diesel_amount,0) ELSE 0 END) diesel_cost
                FROM irrigations i WHERE $iw
                GROUP BY CASE
                  WHEN COALESCE(i.hybrid_source,'')='solar' THEN 'solar'
                  WHEN COALESCE(i.hybrid_source,'')='diesel' THEN 'diesel'
                  ELSE 'unclassified'
                END""",
              args,
            );
          }
          return _systemReportWithOverall(
            "SELECT i.system_type,COUNT(*) operations,SUM(i.minutes) minutes,SUM(i.total_amount) total,SUM(i.diesel_amount) diesel_cost FROM irrigations i WHERE $iw GROUP BY i.system_type",
            args,
          );
        }
      case 'journal':
        return journal(from: from, to: to);
      case 'ledger':
        return journal(from: from, to: to);
      case 'worker_transactions':
        {
          final rows = <Map<String, Object?>>[];
          final finalIncomeRows = <Map<String, Object?>>[];
          final selectedWorkers = <Map<String, Object?>>[];
          if (workerId != null && workerId > 0) {
            selectedWorkers.addAll(await db.rawQuery(
              "SELECT w.id,w.name,w.opening_balance,w.pay_type,${BalanceSql.workerPersonal('w')} balance FROM workers w WHERE w.id=? LIMIT 1",
              [workerId],
            ));
          } else {
            selectedWorkers.addAll(await workers(includeInactive: true));
          }

          final periodStart = from == null
              ? null
              : DateTime(from.year, from.month, from.day);
          final endExclusive = to == null
              ? null
              : DateTime(to.year, to.month, to.day).add(const Duration(days: 1));

          for (final worker in selectedWorkers) {
            final id = (worker['id'] as num).toInt();
            final name = '${worker['name'] ?? 'غير محدد'}';
            final transactions = await workerTransactions(id);
            bool inPeriod(Map<String, Object?> row) {
              final date = DateTime.tryParse('${row['date'] ?? ''}');
              if (date == null) return periodStart == null && endExclusive == null;
              if (periodStart != null && date.isBefore(periodStart)) return false;
              if (endExclusive != null && !date.isBefore(endExclusive)) return false;
              return true;
            }

            int openingBalance = 0;
            DateTime? latestPriorDate;
            if (periodStart != null) {
              for (final row in transactions) {
                final date = DateTime.tryParse('${row['date'] ?? ''}');
                if (date == null || !date.isBefore(periodStart)) continue;
                if (latestPriorDate == null || date.isAfter(latestPriorDate)) {
                  latestPriorDate = date;
                  openingBalance = (row['balance'] as num?)?.round() ?? 0;
                }
              }
              final configuredOpening =
                  (worker['opening_balance'] as num?)?.round() ?? 0;
              final hasOpeningEntry =
                  transactions.any((row) => row['type'] == 'opening_balance');
              if (!hasOpeningEntry) {
                // Older records may have transactions but no posted opening
                // journal entry; carry the configured opening into the period.
                openingBalance += configuredOpening;
              } else if (latestPriorDate == null) {
                openingBalance = configuredOpening;
              }
              rows.add({
                'date': periodStart.toIso8601String(),
                'worker_id': id,
                'worker_name': name,
                'description': 'الرصيد المرحل قبل الفترة',
                'type': 'opening_balance',
                'lah': openingBalance > 0 ? openingBalance : 0,
                'alayh': openingBalance < 0 ? -openingBalance : 0,
                'amount': openingBalance.abs(),
                'signed_amount': openingBalance,
                'balance': openingBalance,
                'statement_kind': 'worker',
              });
            } else if (!transactions.any((row) => row['type'] == 'opening_balance')) {
              final opening = (worker['opening_balance'] as num?)?.round() ?? 0;
              rows.add({
                'date': null,
                'worker_id': id,
                'worker_name': name,
                'description': 'الرصيد الافتتاحي',
                'type': 'opening_balance',
                'lah': opening > 0 ? opening : 0,
                'alayh': opening < 0 ? -opening : 0,
                'amount': opening.abs(),
                'signed_amount': opening,
                'balance': opening,
                'statement_kind': 'worker',
              });
            }

            // تُجمع استحقاقات العامل المرتبطة بالسقايات في صف إجمالي واحد،
            // ولا تُعرض تفاصيل السقايات الفردية ضمن كشف العامل.
            final periodTransactions = transactions.where(inPeriod).toList();
            // Net worker earnings from posted accruals and their linked
            // reversal entries. Counting accrual rows alone leaves cancelled or
            // edited irrigation wages in the statement total.
            final accrualEntryIds = transactions
                .where((row) => row['type'] == 'accrual')
                .map((row) => (row['journal_entry_id'] as num?)?.toInt())
                .whereType<int>()
                .toSet();
            int signedAmount(Map<String, Object?> row) =>
                (row['signed_amount'] as num?)?.round() ??
                (((row['lah'] as num?)?.round() ?? 0) -
                 ((row['alayh'] as num?)?.round() ?? 0));
            var income = 0;
            for (final row in periodTransactions) {
              final type = '${row['type'] ?? ''}';
              final notes = '${row['notes'] ?? row['description'] ?? ''}';
              if (type == 'accrual' || type == 'salary' ||
                  type == 'worker_entitlement') {
                income += signedAmount(row);
              } else if (type == 'reversal' &&
                  accrualEntryIds.contains((row['reference_id'] as num?)?.toInt())) {
                // Reversal signed_amount is opposite to the original posted wage.
                income += signedAmount(row);
              } else if (type == 'irrigation' &&
                  (notes.startsWith('استحقاق') ||
                   row['irrigation_party_type'] != 'worker')) {
                income += signedAmount(row);
              } else if (type == 'irrigation_reversal' &&
                  notes.startsWith('عكس استحقاق العامل')) {
                income += signedAmount(row);
              }
            }
            rows.addAll(periodTransactions
                .where((row) => row['type'] != 'accrual')
                .map((row) => {
                      ...row,
                      'worker_id': id,
                      'worker_name': name,
                      'description': row['reference_type'] == 'previous_debt' && '${row['notes'] ?? ''}'.trim().isNotEmpty ? '${row['notes']}' : row['type'] == 'opening_balance' ? 'الرصيد الافتتاحي' : '${row['description'] ?? ''}',
                      'statement_kind': 'worker',
                    }));

            // لا تُعرض السقايات المرتبطة بالعامل كسجلات مستقلة؛ يُضاف إجمالي دخله
            // بالساعة أو بالنسبة في صف واحد أدناه، مع إبقاء الحركات المالية الفعلية.

            // الرصيد الختامي للفترة: الرصيد قبل الفترة + صافي حركات الفترة.
            int closingBalance;
            if (periodStart != null) {
              closingBalance = openingBalance + periodTransactions.fold<int>(
                0,
                (sum, row) => sum + ((row['signed_amount'] as num?)?.round() ??
                    (((row['lah'] as num?)?.round() ?? 0) -
                     ((row['alayh'] as num?)?.round() ?? 0))),
              );
            } else {
              final eligible = transactions.where((row) {
                final date = DateTime.tryParse('${row['date'] ?? ''}');
                return date != null && (endExclusive == null || date.isBefore(endExclusive));
              }).toList();
              closingBalance = eligible.isNotEmpty
                  ? (eligible.first['balance'] as num?)?.round() ?? 0
                  : (worker['balance'] as num?)?.round() ?? 0;
            }
            final finalDate = to?.toIso8601String() ??
                (periodStart?.toIso8601String());
            finalIncomeRows.add({
              'date': finalDate,
              'worker_id': id,
              'worker_name': name,
              'description': 'إجمالي دخل العامل ${worker['pay_type'] == 'hourly' ? 'بالساعة' : worker['pay_type'] == 'percentage' ? 'بالنسبة' : 'بالراتب الثابت'}',
              'type': 'worker_income_total',
              'lah': income > 0 ? income : 0,
              'alayh': income < 0 ? -income : 0,
              'amount': income.abs(),
              'signed_amount': income,
              'balance': closingBalance,
              'statement_kind': 'worker',
            });
          }

          rows.sort((a, b) {
            final ad = DateTime.tryParse('${a['date'] ?? ''}');
            final bd = DateTime.tryParse('${b['date'] ?? ''}');
            if (ad == null && bd == null) {
              return ((a['worker_id'] as num?) ?? 0)
                  .compareTo((b['worker_id'] as num?) ?? 0);
            }
            if (ad == null) return 1;
            if (bd == null) return -1;
            final byDate = bd.compareTo(ad);
            if (byDate != 0) return byDate;
            final aMonthOrder = (a['statement_month_order'] as num?)?.toInt() ?? -1;
            final bMonthOrder = (b['statement_month_order'] as num?)?.toInt() ?? -1;
            if (aMonthOrder != bMonthOrder) return aMonthOrder.compareTo(bMonthOrder);
            final aOpening = a['type'] == 'opening_balance';
            final bOpening = b['type'] == 'opening_balance';
            // In a newest-first table, show the opening row after movements
            // on the first day of the period, since it is their starting balance.
            if (aOpening != bOpening) return aOpening ? 1 : -1;
            final byWorker = ((a['worker_id'] as num?) ?? 0)
                .compareTo((b['worker_id'] as num?) ?? 0);
            if (byWorker != 0) return byWorker;
            final byEntry = ((b['journal_entry_id'] as num?) ?? 0)
                .compareTo((a['journal_entry_id'] as num?) ?? 0);
            if (byEntry != 0) return byEntry;
            return ((b['journal_line_id'] as num?) ?? 0)
                .compareTo((a['journal_line_id'] as num?) ?? 0);
          });
          // يُضاف ملخص الدخل أخيرًا بعد ترتيب الحركات والسقايات.
          rows.addAll(finalIncomeRows);
          // Hide reversal lines in report previews; running/closing balances were computed from the full ledger.
          return rows.where((row) => !('${row['type'] ?? ''}'.contains('reversal'))).toList();
        }
      case 'partner_accounts':
        {
          await accounting.ensureSharedExpensePartnerAllocations();
          final rows = <Map<String, Object?>>[];
          final selectedPartners = <Map<String, Object?>>[];
          if (partnerId != null && partnerId > 0) {
            selectedPartners.addAll(await db.rawQuery(
              "SELECT p.id,p.name,${BalanceSql.partnerPersonal('p')} balance FROM partners p WHERE p.id=? LIMIT 1",
              [partnerId],
            ));
          } else {
            selectedPartners.addAll(await partners(includeInactive: true));
          }

          final periodStart = from == null
              ? null
              : DateTime(from.year, from.month, from.day);
          final endExclusive = to == null
              ? null
              : DateTime(to.year, to.month, to.day).add(const Duration(days: 1));

          // Monthly statement summaries are built from the posted partner ledger:
          // profit accruals become one monthly credit row and shared-expense
          // allocations become one monthly debit row. This keeps the statement
          // balance tied to the ledger without applying expenses twice.

          for (final partner in selectedPartners) {
            final id = (partner['id'] as num).toInt();
            final name = '${partner['name'] ?? 'غير محدد'}';
            final transactions = await partnerTransactions(id);
            final periodTransactions = transactions.where((row) {
              final date = DateTime.tryParse('${row['date'] ?? ''}');
              if (date == null) return periodStart == null && endExclusive == null;
              if (periodStart != null && date.isBefore(periodStart)) return false;
              if (endExclusive != null && !date.isBefore(endExclusive)) return false;
              return true;
            }).toList()
              // Rebuild the displayed period balance from the carried balance,
              // rather than reusing a full-history running balance and then
              // displaying the carried-balance row as if it were another movement.
              ..sort((a, b) {
                final ad = DateTime.tryParse('${a['date'] ?? ''}');
                final bd = DateTime.tryParse('${b['date'] ?? ''}');
                if (ad == null && bd == null) return 0;
                if (ad == null) return 1;
                if (bd == null) return -1;
                final byDate = ad.compareTo(bd);
                if (byDate != 0) return byDate;
                final byEntry = ((a['journal_entry_id'] as num?) ?? 0)
                    .compareTo((b['journal_entry_id'] as num?) ?? 0);
                if (byEntry != 0) return byEntry;
                return ((a['journal_line_id'] as num?) ?? 0)
                    .compareTo((b['journal_line_id'] as num?) ?? 0);
              });

            var openingBalance = 0;
            if (periodStart != null) {
              for (final row in transactions) {
                final date = DateTime.tryParse('${row['date'] ?? ''}');
                if (date == null || !date.isBefore(periodStart)) continue;
                openingBalance += (row['signed_amount'] as num?)?.round() ?? 0;
              }
              rows.add({
                'date': periodStart.toIso8601String(),
                'partner_id': id,
                'partner_name': name,
                'description': 'الرصيد المرحل قبل الفترة - $name',
                'type': 'opening_balance',
                'lah': openingBalance > 0 ? openingBalance : 0,
                'alayh': openingBalance < 0 ? -openingBalance : 0,
                'amount': openingBalance.abs(),
                'signed_amount': openingBalance,
                'balance': openingBalance,
                'statement_kind': 'partner',
              });
            } else if (transactions.isEmpty) {
              final balance = (partner['balance'] as num?)?.round() ?? 0;
              rows.add({
                'date': null,
                'partner_id': id,
                'partner_name': name,
                'description': '$name (الرصيد الحالي)',
                'type': 'current_balance',
                'lah': balance > 0 ? balance : 0,
                'alayh': balance < 0 ? -balance : 0,
                'amount': balance.abs(),
                'signed_amount': balance,
                'balance': balance,
                'statement_kind': 'partner',
              });
            }

            // The opening row is a starting point, not an extra transaction.
            // Recalculate each period movement from it so the displayed running
            // balance is not mixed with the full-history balance precomputed by
            // partnerTransactions(). Include profit accruals in the calculation
            // even though they are summarized in the visible statement.
            var displayedRunningBalance = openingBalance;
            for (final row in periodTransactions) {
              displayedRunningBalance += (row['signed_amount'] as num?)?.round() ?? 0;
              row['balance'] = displayedRunningBalance;
            }

            // Aggregate monthly earnings and shared expenses into two visible
            // movements. Individual irrigation profit accruals and shared-expense
            // allocation lines stay hidden to prevent duplication.
            final visibleLedgerRows = periodTransactions.where((row) {
              final memo = '${row['memo'] ?? ''} ${row['description'] ?? ''}';
              final isSharedExpense = memo.contains('نصيب الشريك من المصروف المشترك:');
              return row['reference_type'] != 'expense' &&
                  row['reference_type'] != 'petty_expense' &&
                  !isSharedExpense &&
                  row['partner_share_reversal'] != true &&
                  (row['type'] != 'share_accrual' ||
                      row['standalone_share'] == true ||
                      row['reference_type'] == 'standalone_share') &&
                  row['type'] != 'irrigation_profit';
            }).toList();

            rows.addAll(visibleLedgerRows.map((row) => {
              ...row,
              'partner_id': id,
              'partner_name': name,
              'description': '$name - ${row['description'] ?? ''}',
              'statement_kind': 'partner',
            }));

            final datedTransactions = transactions.where((row) =>
              DateTime.tryParse('${row['date'] ?? ''}') != null
            ).toList();
            final firstDate = periodStart ??
                (datedTransactions.isEmpty
                    ? DateTime.now()
                    : datedTransactions
                        .map((row) => DateTime.parse('${row['date']}'))
                        .reduce((a, b) => a.isBefore(b) ? a : b));
            final lastExclusive = endExclusive ?? DateTime(
              DateTime.now().year, DateTime.now().month, DateTime.now().day + 1,
            );
            var monthCursor = DateTime(firstDate.year, firstDate.month);
            while (monthCursor.isBefore(lastExclusive)) {
              final nextMonth = DateTime(monthCursor.year, monthCursor.month + 1);
              final monthFrom = periodStart != null && periodStart.isAfter(monthCursor)
                  ? periodStart : monthCursor;
              final monthToExclusive = endExclusive != null && endExclusive.isBefore(nextMonth)
                  ? endExclusive : nextMonth;
              final monthRows = periodTransactions.where((row) {
                final date = DateTime.tryParse('${row['date'] ?? ''}');
                return date != null &&
                    !date.isBefore(monthFrom) &&
                    date.isBefore(monthToExclusive);
              }).toList();
              // Net monthly profit accruals with their linked reversals. A
              // cancelled irrigation must not remain in the monthly total.
              var grossProfit = monthRows.where((row) =>
                // A posted reversal marks the original journal row as reversed.
                // Exclude that original accrual instead of adding a second
                // preview that would resurrect the cancelled irrigation profit.
                (row['is_reversed'] as num?)?.toInt() != 1 &&
                ((row['type'] == 'share_accrual' && row['standalone_share'] != true) ||
                 row['type'] == 'partner_profit_adjustment' ||
                 row['type'] == 'share_adjustment')
              ).fold<int>(0, (sum, row) =>
                sum + ((row['signed_amount'] as num?)?.round() ?? 0));

              // Use the monthly preview only when no posted distribution
              // covers this calendar month. A yearly distribution is stored
              // against its period start and posted at its period end; treating
              // each month inside that year as undistributed would allocate the
              // same annual profit repeatedly.
              final coveredDistributionRows = await db.rawQuery(
                """SELECT pt.reference_id FROM partner_transactions pt
                  JOIN partners p ON p.id=pt.partner_id
                  WHERE p.station_id=(SELECT station_id FROM partners WHERE id=?)
                    AND pt.reference_type='profit_distribution'
                    AND CAST(pt.reference_id AS INTEGER)<=?
                    AND pt.date>=?
                  LIMIT 1""",
                [
                  id,
                  monthFrom.millisecondsSinceEpoch,
                  monthToExclusive.subtract(const Duration(microseconds: 1)).toIso8601String(),
                ],
              );
              // A distribution whose reference period began before this
              // month (for example, an annual distribution posted in December)
              // needs its cumulative shared expenses added back to the profit
              // row. Monthly distributions keep the month-only movement.
              var sharedExpenseBalanceStart = monthFrom;
              for (final distributionRow in coveredDistributionRows) {
                final referenceMillis =
                    (distributionRow['reference_id'] as num?)?.toInt();
                if (referenceMillis == null) continue;
                final distributionStart =
                    DateTime.fromMillisecondsSinceEpoch(referenceMillis);
                if (distributionStart.isBefore(sharedExpenseBalanceStart)) {
                  sharedExpenseBalanceStart = distributionStart;
                }
              }
              final hasPostedProfitMovement = monthRows.any((row) =>
                (row['type'] == 'share_accrual' &&
                    row['standalone_share'] != true) ||
                row['type'] == 'partner_profit_adjustment' ||
                row['type'] == 'share_adjustment' ||
                row['type'] == 'share_adjustment_reversal' ||
                row['partner_share_reversal'] == true
              );
              // Preview only when the month has no posted partner-profit
              // ledger movement at all. A fully reversed accrual is still
              // authoritative (net zero); previewing the current irrigation
              // state here would resurrect the cancelled/edited old accrual.
              if (coveredDistributionRows.isEmpty &&
                  !hasPostedProfitMovement) {
                final monthlyDistribution = await report(
                  'partner_profit_distribution',
                  from: monthFrom,
                  to: monthToExclusive.subtract(const Duration(days: 1)),
                );
                grossProfit = monthlyDistribution
                    .where((row) => (row['id'] as num?)?.toInt() == id)
                    .fold<int>(0, (sum, row) =>
                      sum + ((row['gross_amount'] as num?)?.round() ?? 0));
              }
              // Use the same authoritative allocation calculation as the
              // distribution report. The payable balance may already include
              // these allocations inside the posted profit distribution, so
              // reading only journal-line memo text can incorrectly return zero.
              final monthlyDistributionForExpenses = await report(
                'partner_profit_distribution',
                from: monthFrom,
                to: monthToExclusive.subtract(const Duration(days: 1)),
              );
              final sharedExpenseAmount = monthlyDistributionForExpenses
                  .where((row) => (row['id'] as num?)?.toInt() == id)
                  .fold<int>(0, (sum, row) =>
                    sum + ((row['shared_expenses'] as num?)?.round() ?? 0));
              final sharedExpenseMovement = -sharedExpenseAmount;
              // Annual distributions are posted at the period end. Their
              // profit row must show the balance before all shared expenses
              // already allocated during that reporting period, not merely
              // expenses dated in the distribution month. Keep the monthly
              // movement above unchanged so each expense is still shown once.
              var sharedExpenseBalanceMovement = sharedExpenseMovement;
              if (sharedExpenseBalanceStart.isBefore(monthFrom)) {
                final cumulativeDistributionForExpenses = await report(
                  'partner_profit_distribution',
                  from: sharedExpenseBalanceStart,
                  to: monthToExclusive.subtract(const Duration(days: 1)),
                );
                final cumulativeSharedExpenseAmount = cumulativeDistributionForExpenses
                    .where((row) => (row['id'] as num?)?.toInt() == id)
                    .fold<int>(0, (sum, row) =>
                      sum + ((row['shared_expenses'] as num?)?.round() ?? 0));
                sharedExpenseBalanceMovement = -cumulativeSharedExpenseAmount;
              }
              final statementDate = monthToExclusive.subtract(const Duration(days: 1));
              final balanceRows = await db.rawQuery(
                """SELECT COALESCE(SUM(jl.credit-jl.debit),0) balance
                  FROM journal_entries je
                  JOIN journal_lines jl ON jl.journal_entry_id=je.id
                  JOIN accounts a ON a.id=jl.account_id
                  WHERE je.status='posted' AND je.station_id=(
                    SELECT station_id FROM partners WHERE id=?
                  ) AND a.code=? AND je.date<?""",
                [id, '2200.P$id', monthToExclusive.toIso8601String()],
              );
              final balanceAfterSharedExpense =
                  (balanceRows.first['balance'] as num?)?.round() ?? 0;
              // The visible monthly shared-expense row is the only place this
              // movement is shown. Derive the pre-expense balance from the
              // authoritative posted personal-account ledger balance.
              final balanceBeforeSharedExpense =
                  balanceAfterSharedExpense - sharedExpenseBalanceMovement;
              if (grossProfit != 0) {
                rows.add({
                  'date': statementDate.toIso8601String(),
                  'partner_id': id,
                  'partner_name': name,
                  'description': '$name - أرباح شهر ${monthCursor.month}/${monthCursor.year}',
                  'type': 'partner_monthly_profit',
                  'lah': grossProfit,
                  'alayh': 0,
                  'amount': grossProfit,
                  'signed_amount': grossProfit,
                  'balance': balanceBeforeSharedExpense,
                  'statement_month_order': 0,
                  'statement_kind': 'partner',
                });
              }
              if (sharedExpenseMovement != 0) {
                rows.add({
                  'date': statementDate.toIso8601String(),
                  'partner_id': id,
                  'partner_name': name,
                  'description': '$name - مصروفات عامة شهر ${monthCursor.month}/${monthCursor.year}',
                  'type': 'partner_monthly_shared_expense',
                  'lah': sharedExpenseMovement > 0 ? sharedExpenseMovement : 0,
                  'alayh': sharedExpenseMovement < 0 ? -sharedExpenseMovement : 0,
                  'amount': sharedExpenseMovement.abs(),
                  'signed_amount': sharedExpenseMovement,
                  'balance': balanceAfterSharedExpense,
                  'statement_month_order': 1,
                  'statement_kind': 'partner',
                });
              }
              monthCursor = nextMonth;
            }

            // Show partner-owned irrigation sessions as informational rows only
            // when the ledger has not already included that irrigation charge.
            final irrigationFilters = <String>[
              "i.party_type='partner'",
              "i.partner_id=?",
              "i.status!='cancelled'",
            ];
            final irrigationArgs = <Object?>[id];
            if (periodStart != null) {
              irrigationFilters.add("date(i.date)>=date(?)");
              irrigationArgs.add(periodStart.toIso8601String());
            }
            if (endExclusive != null) {
              irrigationFilters.add("date(i.date)<date(?)");
              irrigationArgs.add(endExclusive.toIso8601String());
            }
            final irrigationRows = await db.rawQuery('''
              SELECT i.id,i.date,i.start_datetime,i.minutes,i.chargeable_minutes,
                     i.total_amount
              FROM irrigations i
              WHERE ${irrigationFilters.join(' AND ')}
              ORDER BY i.date DESC,i.id DESC
            ''', irrigationArgs);
            final representedIrrigations = periodTransactions
                .where((row) => row['type'] == 'irrigation')
                .map((row) => (row['reference_id'] as num?)?.toInt())
                .whereType<int>()
                .toSet();
            for (final irrigation in irrigationRows) {
              final irrigationId = (irrigation['id'] as num).toInt();
              if (representedIrrigations.contains(irrigationId)) continue;
              final minutes = (irrigation['chargeable_minutes'] as num?)?.round()
                  ?? (irrigation['minutes'] as num?)?.round() ?? 0;
              rows.add({
                'date': irrigation['date'] ?? irrigation['start_datetime'],
                'partner_id': id,
                'partner_name': name,
                'description': 'سقاية خاصة بالشريك — المدة: $minutes دقيقة',
                'type': 'partner_irrigation_info',
                'reference_id': irrigationId,
                'lah': 0,
                'alayh': 0,
                'amount': 0,
                'signed_amount': 0,
                'statement_kind': 'partner',
              });
            }

          }

          rows.sort((a, b) {
            final ad = DateTime.tryParse('${a['date'] ?? ''}');
            final bd = DateTime.tryParse('${b['date'] ?? ''}');
            if (ad == null && bd == null) return 0;
            if (ad == null) return 1;
            if (bd == null) return -1;
            final byDate = bd.compareTo(ad);
            if (byDate != 0) return byDate;
            final aMonthOrder = a['statement_month_order'] as num?;
            final bMonthOrder = b['statement_month_order'] as num?;
            if (aMonthOrder != null || bMonthOrder != null) {
              if (aMonthOrder == null) return -1;
              if (bMonthOrder == null) return 1;
              final byMonthOrder = aMonthOrder.compareTo(bMonthOrder);
              if (byMonthOrder != 0) return byMonthOrder;
            }
            final aOpening = a['type'] == 'opening_balance';
            final bOpening = b['type'] == 'opening_balance';
            if (aOpening != bOpening) return aOpening ? -1 : 1;
            final byPartner = ((a['partner_id'] as num?) ?? 0)
                .compareTo((b['partner_id'] as num?) ?? 0);
            if (byPartner != 0) return byPartner;
            final byEntry = ((b['journal_entry_id'] as num?) ?? 0)
                .compareTo((a['journal_entry_id'] as num?) ?? 0);
            if (byEntry != 0) return byEntry;
            return ((b['journal_line_id'] as num?) ?? 0)
                .compareTo((a['journal_line_id'] as num?) ?? 0);
          });
          // Share reversals remain in the underlying ledger solely to net cancelled accruals;
          // they are excluded from visible statement rows. Other genuine reversal types stay visible.
          return rows.where((row) => row['partner_share_reversal'] != true).toList();
        }
      case 'partner_profit_distribution':
        {
          await accounting.ensureSharedExpensePartnerAllocations();
          final effectiveFrom = from ?? DateTime(2020, 1, 1);
          final effectiveTo = to ?? AppClock.now();
          final summary = await partnerProfitSummary(from: effectiveFrom, to: effectiveTo);
          final stationId = await accounting.currentStationId();
          final allPartners = await db.rawQuery(
            "SELECT * FROM partners WHERE station_id=? ORDER BY id",
            [stationId],
          );
          // التوزيع يُبنى على الربح قبل المصروفات العامة؛ فهي تُحمّل
          // مستقلة على حسابات الشركاء حتى لا تُخصم مرتين.
          final profit = (summary['gross_distributable'] as num?)?.round()
              ?? (summary['distributable'] as num?)?.round() ?? 0;
          final startDate = DateTime(
            effectiveFrom.year,
            effectiveFrom.month,
            effectiveFrom.day,
          );
          final start = startDate.toIso8601String();
          final endExclusive = DateTime(
            effectiveTo.year,
            effectiveTo.month,
            effectiveTo.day + 1,
          ).toIso8601String();
          final individualExpenses = await db.rawQuery(
            "SELECT partner_id,COALESCE(SUM(amount),0) total FROM expenses WHERE status='posted' AND partner_id IS NOT NULL AND date>=? AND date<? AND partner_id IN (SELECT id FROM partners WHERE station_id=?) GROUP BY partner_id",
            [start, endExclusive, stationId],
          );
          final personalExpensesByPartner = <int, int>{
            for (final row in individualExpenses)
              (row['partner_id'] as num).toInt(): (row['total'] as num).round(),
          };
          // هذه الأسطر تمثل تحميل المصروف العام على حساب الشريك، بما فيها
          // العكوس اللاحقة؛ تاريخها هو تاريخ قيد التحميل/العكس في دفتر الأستاذ.
          final sharedExpenseRows = await db.rawQuery(
            """SELECT jl.partner_id,COALESCE(SUM(jl.debit-jl.credit),0) total
              FROM journal_entries je
              JOIN journal_lines jl ON jl.journal_entry_id=je.id
              JOIN accounts a ON a.id=jl.account_id
              JOIN partners p ON p.id=jl.partner_id
              WHERE je.station_id=? AND je.status='posted'
                AND jl.partner_id IS NOT NULL AND p.station_id=?
                AND a.code=('2200.P'||jl.partner_id)
                AND jl.memo LIKE '%نصيب الشريك من المصروف المشترك:%'
                AND je.date>=? AND je.date<?
              GROUP BY jl.partner_id""",
            [stationId, stationId, start, endExclusive],
          );
          final sharedExpensesByPartner = <int, int>{
            for (final row in sharedExpenseRows)
              (row['partner_id'] as num).toInt(): (row['total'] as num).round(),
          };
          final expensesByPartner = <int, int>{
            for (final id in {...personalExpensesByPartner.keys, ...sharedExpensesByPartner.keys})
              id: (personalExpensesByPartner[id] ?? 0) + (sharedExpensesByPartner[id] ?? 0),
          };

          // الحصة المباشرة المسجلة عند السقاية تُقرأ كما هي بعد التسويات المرحّلة.
          final directRows = await db.rawQuery(
            "SELECT pt.id,pt.partner_id,pt.amount,COALESCE((SELECT SUM(adj.amount) FROM partner_transactions adj WHERE adj.reference_type='partner_profit_adjustment' AND adj.reference_id=pt.id AND adj.type='share_adjustment'),0) adjusted FROM partner_transactions pt JOIN partners p ON p.id=pt.partner_id JOIN irrigations i ON i.id=pt.reference_id WHERE p.station_id=? AND pt.reference_type='irrigation_profit' AND COALESCE(i.status,'')!='cancelled' AND pt.date>=? AND pt.date<? ORDER BY pt.id DESC",
            [stationId, start, endExclusive],
          );
          final directByPartner = <int, int>{};
          final adjustmentsByPartner = <int, int>{};
          var directTotal = 0;
          for (final row in directRows) {
            final original = ((row['amount'] as num?)?.round() ?? 0)
                .clamp(0, 1 << 62)
                .toInt();
            final adjusted = ((row['adjusted'] as num?)?.round() ?? 0)
                .clamp(0, original)
                .toInt();
            final partnerId = (row['partner_id'] as num).toInt();
            // تسوية فائض الحصة تخصم من استحقاق السقاية نفسه مرة واحدة.
            // تبقى مصروفات الشريك مستقلة وتُخصم لاحقًا من صافي الاستحقاق.
            final recognized = original - adjusted;
            directByPartner[partnerId] =
                (directByPartner[partnerId] ?? 0) + recognized;
            adjustmentsByPartner[partnerId] =
                (adjustmentsByPartner[partnerId] ?? 0) + adjusted;
            directTotal += recognized;
          }
          // إذا رُحّل توزيع هذه الفترة، فمصدر الحقيقة هو سجل الترحيل نفسه:
          // amount هو المبلغ الفعلي وownership_snapshot هو أساس الملكية وقت الترحيل.
          // لا نعيد توزيع الفترة التاريخية باستخدام نسب الشركاء الحالية.
          final distributionRef = startDate.millisecondsSinceEpoch;
          final postedDistributionRows = await db.rawQuery(
            "SELECT pt.partner_id,pt.amount,pt.ownership_snapshot FROM partner_transactions pt JOIN partners p ON p.id=pt.partner_id WHERE p.station_id=? AND pt.reference_type='profit_distribution' AND pt.reference_id=? AND pt.type='share_accrual' ORDER BY pt.id",
            [stationId, distributionRef],
          );
          final hasPostedDistribution = postedDistributionRows.isNotEmpty;
          // إذا تجاوزت الاستحقاقات المباشرة صافي الربح، نخفض مجموع كل شريك
          // بنسبة واحدة؛ لا نخصم من أقدم/أحدث سجل بالتتابع حتى لا يتضرر
          // شريك متساوٍ في الملكية بسبب ترتيب أرقام الحركات.
          if (!hasPostedDistribution && directTotal > profit) {
            directByPartner
              ..clear()
              ..addAll(AccountingCalculations.scaleAmountsToTotal(
                amounts: Map<int, int>.from(directByPartner),
                target: profit,
              ));
          }
          directTotal = directByPartner.values.fold<int>(
            0,
            (sum, amount) => sum + amount,
          );
          final postedShareByPartner = <int, int>{};
          final snapshotByPartner = <int, Object?>{};
          for (final row in postedDistributionRows) {
            final id = (row['partner_id'] as num).toInt();
            postedShareByPartner[id] =
                (postedShareByPartner[id] ?? 0) + ((row['amount'] as num?)?.round() ?? 0);
            snapshotByPartner[id] ??= row['ownership_snapshot'];
          }

          final allocations = hasPostedDistribution
              ? <int, int>{}
              : await accounting.previewPartnerProfitAllocations(
                  from: effectiveFrom,
                  to: effectiveTo,
                );
          if (!hasPostedDistribution) {
            final allocationTotal = allocations.values.fold<int>(
              0, (sum, amount) => sum + amount,
            );
            final reductions = AccountingCalculations.proportionalReductions(
              target: (allocationTotal - (profit - directTotal).clamp(0, profit))
                  .clamp(0, allocationTotal).toInt(),
              rows: [
                for (final entry in allocations.entries)
                  {'id': entry.key, 'amount': entry.value},
              ],
            );
            for (final entry in allocations.entries.toList()) {
              allocations[entry.key] =
                  (entry.value - (reductions[entry.key] ?? 0))
                      .clamp(0, entry.value).toInt();
            }
          }
          final reportPartners = allPartners.where((p) {
            final id = (p['id'] as num).toInt();
            return (p['active'] as num?)?.toInt() == 1 ||
                directByPartner.containsKey(id) ||
                expensesByPartner.containsKey(id) ||
                postedShareByPartner.containsKey(id);
          }).toList();
          return reportPartners.map((p) {
            final id = (p['id'] as num).toInt();
            final isActive = (p['active'] as num?)?.toInt() == 1;
            final shareOfRemaining = hasPostedDistribution
                ? (postedShareByPartner[id] ?? 0)
                : (isActive ? (allocations[id] ?? 0) : 0);
            final gross = (directByPartner[id] ?? 0) + shareOfRemaining;
            final personalExpenses = expensesByPartner[id] ?? 0;
            final snapshot = snapshotByPartner[id];
            return <String, Object?>{
              'id': id,
              'name': p['name'],
              'mode': p['ownership_mode'],
              'active': p['active'],
              'basis': snapshot ??
                  (p['ownership_mode'] == 'percentage'
                      ? p['ownership_percentage']
                      : p['shares_count']),
              'direct_amount': directByPartner[id] ?? 0,
              'share_amount': shareOfRemaining,
              'gross_amount': gross,
              'partner_expenses': personalExpensesByPartner[id] ?? 0,
              'shared_expenses': sharedExpensesByPartner[id] ?? 0,
              'share_adjustments': adjustmentsByPartner[id] ?? 0,
              'net_amount': gross - personalExpenses,
              'amount': gross - personalExpenses,
              'period_revenue': summary['revenue'],
              'period_expenses': summary['expenses'],
              'period_workers': summary['workers'],
              'distributable_profit': summary['distributable'],
              'gross_distributable_profit': profit,
            };
          }).toList();
        }
      default:
        throw StateError('نوع التقرير غير مدعوم: $key');
    }
  }

  Future<List<Map<String, Object?>>> _systemReportWithOverall(
    String sql,
    List<Object?> args,
  ) async {
    final rows = await db.rawQuery(sql, args);
    if (rows.isEmpty) return rows;
    int sumInt(String key) =>
        rows.fold<int>(0, (s, r) => s + ((r[key] as num?)?.round() ?? 0));
    final overall = <String, Object?>{'system_type': 'الإجمالي العام'};
    for (final key in [
      'minutes',
      'chargeable_minutes',
      'operations',
      'water_income',
      'diesel_income',
      'total',
      'diesel_cost',
    ]) {
      if (rows.first.containsKey(key)) overall[key] = sumInt(key);
    }
    return [...rows, overall];
  }

  Future<String> _balanceSql() => Future.value(BalanceSql.beneficiary('b'));
}
