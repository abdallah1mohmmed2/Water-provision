import '../../core/app_clock.dart';
import 'dart:convert';
import 'dart:async';
import 'global_identity.dart';
import 'business_sync_payload.dart';
import 'package:uuid/uuid.dart';
import 'package:flutter/foundation.dart';
import 'package:workmanager/workmanager.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:sqflite_common_ffi_web/sqflite_ffi_web.dart';

class AppDatabase {
  static final AppDatabase instance = AppDatabase._();
  AppDatabase._();
  final _irrigationChanges = StreamController<void>.broadcast();
  Stream<void> get irrigationChanges => _irrigationChanges.stream;
  Database? _db;
  Future<Database>? _opening;
  Future<void>? _closing;

  /// Share a single open operation between concurrent UI/background callers.
  /// The previous getter could launch multiple openDatabase calls while _db was
  /// still null, then retain a handle closed by a backup/restore operation.
  Completer<void>? _maintenanceGate;

  Future<Database> get db => _getDatabase(waitForMaintenance: true);

  /// Bypasses the maintenance gate only for the exclusive restore operation.
  Future<Database> get maintenanceDb => _getDatabase(waitForMaintenance: false);

  Future<Database> _getDatabase({required bool waitForMaintenance}) async {
    if (waitForMaintenance) {
      while (_maintenanceGate != null) {
        await _maintenanceGate!.future;
      }
    }
    final closing = _closing;
    if (closing != null) await closing;
    // Maintenance may have started while this caller was awaiting a close.
    // Re-check before returning or opening a handle.
    if (waitForMaintenance) {
      while (_maintenanceGate != null) {
        await _maintenanceGate!.future;
      }
    }
    final current = _db;
    if (current != null && current.isOpen) return current;

    final pending = _opening;
    if (pending != null) return pending;

    final opening = _openDatabase();
    _opening = opening;
    try {
      final opened = await opening;
      _db = opened;
      return opened;
    } finally {
      if (identical(_opening, opening)) _opening = null;
    }
  }

  /// Prevents new app/background callers from opening the database while a
  /// file-level restore closes and replaces it.
  Future<T> runExclusiveMaintenance<T>(Future<T> Function() action) async {
    while (_maintenanceGate != null) {
      await _maintenanceGate!.future;
    }
    final gate = Completer<void>();
    _maintenanceGate = gate;
    try {
      final opening = _opening;
      if (opening != null) {
        try {
          await opening;
        } catch (_) {
          // The maintenance action will report any subsequent open failure.
        }
      }
      return await action();
    } finally {
      if (identical(_maintenanceGate, gate)) _maintenanceGate = null;
      if (!gate.isCompleted) gate.complete();
    }
  }

  Future<Database> _openDatabase() async {
    if (kIsWeb) {
      databaseFactory = databaseFactoryFfiWeb;
    } else if (defaultTargetPlatform == TargetPlatform.windows ||
        defaultTargetPlatform == TargetPlatform.linux ||
        defaultTargetPlatform == TargetPlatform.macOS) {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
    }
    final dir = await getDatabasesPath();
    final path = p.join(dir, 'saqia_station_v2.db');
    return openDatabase(
      path,
      version: 52,
      // المفاتيح الأجنبية تُعطَّل أثناء الإنشاء/الترقية لأن SQLite لا يسمح بتغيير
      // PRAGMA foreign_keys داخل معاملة الترقية، وتُفعَّل في onOpen بعد انتهائها.
      onConfigure: (d) async => d.execute('PRAGMA foreign_keys=OFF'),
      onCreate: (d, v) async => _create(d),
      onUpgrade: (d, oldV, newV) async => _upgrade(d, oldV, newV),
      onOpen: (d) async {
        await d.execute('PRAGMA foreign_keys=ON');
        // SQLite backups may come from an installation whose user_version is
        // already current while a newer station-scoped table is absent.
        // Repair this idempotently on every open before any repository writes.
        await _ensureStationSettingsSchema(d);
        await _ensureBeneficiarySourcePriceSchema(d);
        await _ensureQuickIrrigationSchema(d);
        await _ensurePaymentMethodTransferSchema(d);
        await _ensurePartyEntitlementStartDateSchema(d);
        await _ensurePartnerHourlyRateSchema(d);
        await _ensurePartyPerformanceIndexes(d);
        await _ensureExpenseCategorySchema(d);
        await _ensureSmartQueueSchema(d);
        await _ensureSyncSchema(d);
        await GlobalIdentity.ensure(d);
      },
    );
  }

  /// Station-scoped custom expense categories and immutable calculation snapshots.
  /// Idempotent so restored databases with an already-current user_version are repaired.
  Future<void> _ensureExpenseCategorySchema(DatabaseExecutor d) async {
    await d.execute('''
      CREATE TABLE IF NOT EXISTS expense_categories (
        id INTEGER PRIMARY KEY,
        station_id INTEGER NOT NULL REFERENCES stations(id) ON DELETE CASCADE,
        name TEXT NOT NULL,
        input_type TEXT NOT NULL CHECK(input_type IN ('hourly','manual','daily')),
        hourly_rate INTEGER CHECK(hourly_rate IS NULL OR hourly_rate>=0),
        daily_rule TEXT CHECK(daily_rule IS NULL OR daily_rule IN ('always','if_irrigation')),
        expense_account_code TEXT NOT NULL DEFAULT '5030',
        active INTEGER NOT NULL DEFAULT 1 CHECK(active IN (0,1)),
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        UNIQUE(station_id,name)
      )
    ''');
    final categoryColumns = await d.rawQuery('PRAGMA table_info(expense_categories)');
    const categoryAdditions = <String, String>{
      'daily_amount': 'INTEGER CHECK(daily_amount IS NULL OR daily_amount>0)',
      'payment_method_id': 'INTEGER REFERENCES payment_methods(id) ON DELETE SET NULL',
      'cashbox_id': 'INTEGER REFERENCES cashboxes(id) ON DELETE SET NULL',
      'accrual_start_date': 'TEXT',
    };
    for (final entry in categoryAdditions.entries) {
      if (!categoryColumns.any((row) => row['name'] == entry.key)) {
        await d.execute('ALTER TABLE expense_categories ADD COLUMN ${entry.key} ${entry.value}');
      }
    }
    // Preserve legacy behavior for existing categories: start from their
    // original creation day unless the user explicitly selects another day.
    await d.execute("UPDATE expense_categories SET accrual_start_date=substr(created_at,1,10) WHERE accrual_start_date IS NULL OR accrual_start_date=''");
    await d.execute('''
      CREATE TABLE IF NOT EXISTS expense_category_accruals (
        id INTEGER PRIMARY KEY,
        station_id INTEGER NOT NULL REFERENCES stations(id) ON DELETE CASCADE,
        category_id INTEGER NOT NULL REFERENCES expense_categories(id),
        accrual_date TEXT NOT NULL,
        expense_id INTEGER NOT NULL REFERENCES expenses(id),
        created_at TEXT NOT NULL,
        UNIQUE(station_id,category_id,accrual_date),
        UNIQUE(expense_id)
      )
    ''');
    final columns = await d.rawQuery('PRAGMA table_info(expenses)');
    const additions = <String, String>{
      'category_id': 'INTEGER REFERENCES expense_categories(id) ON DELETE SET NULL',
      'category_name_snapshot': 'TEXT',
      'calculation_type_snapshot': 'TEXT',
      'unit_rate_snapshot': 'INTEGER',
      'quantity_hours_snapshot': 'INTEGER',
      'quantity_minutes_snapshot': 'INTEGER',
      'accrual_date': 'TEXT',
      'accrual_rule_snapshot': 'TEXT',
      'accrual_irrigation_id': 'INTEGER',
    };
    for (final entry in additions.entries) {
      if (!columns.any((row) => row['name'] == entry.key)) {
        await d.execute('ALTER TABLE expenses ADD COLUMN ${entry.key} ${entry.value}');
      }
    }
    await d.execute('CREATE INDEX IF NOT EXISTS idx_expense_categories_station_active ON expense_categories(station_id,active,name)');
    await d.execute('DROP INDEX IF EXISTS idx_expense_daily_accrual_unique');
    await d.execute("CREATE UNIQUE INDEX idx_expense_daily_accrual_unique ON expenses(station_id,category_id,accrual_date) WHERE category_id IS NOT NULL AND accrual_date IS NOT NULL AND status='posted'");
  }

  Future<void> _ensureSmartQueueSchema(DatabaseExecutor d) async {
    await d.execute('''
      CREATE TABLE IF NOT EXISTS smart_queue_entries (
        id INTEGER PRIMARY KEY,
        station_id INTEGER NOT NULL REFERENCES stations(id) ON DELETE CASCADE,
        party_type TEXT NOT NULL CHECK(party_type IN ('beneficiary','worker','partner')),
        party_id INTEGER NOT NULL,
        position INTEGER NOT NULL DEFAULT 0,
        enabled INTEGER NOT NULL DEFAULT 1 CHECK(enabled IN (0,1)),
        auto_managed INTEGER NOT NULL DEFAULT 0 CHECK(auto_managed IN (0,1)),
        manual_order INTEGER NOT NULL DEFAULT 0 CHECK(manual_order IN (0,1)),
        last_served_at TEXT,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        UNIQUE(station_id,party_type,party_id)
      )
    ''');
    final queueColumns = await d.rawQuery('PRAGMA table_info(smart_queue_entries)');
    if (!queueColumns.any((row) => row['name'] == 'auto_managed')) {
      await d.execute('ALTER TABLE smart_queue_entries ADD COLUMN auto_managed INTEGER NOT NULL DEFAULT 0 CHECK(auto_managed IN (0,1))');
    }
    await d.execute('CREATE INDEX IF NOT EXISTS idx_smart_queue_station_order ON smart_queue_entries(station_id,enabled,position,id)');
    // Keep an append-only local audit of smart-queue membership decisions.
    // Irrigation history remains authoritative in the irrigations table.
    await d.execute('''
      CREATE TABLE IF NOT EXISTS smart_queue_history (
        id INTEGER PRIMARY KEY,
        station_id INTEGER NOT NULL REFERENCES stations(id) ON DELETE CASCADE,
        party_type TEXT NOT NULL CHECK(party_type IN ('beneficiary','worker','partner')),
        party_id INTEGER NOT NULL,
        party_name_snapshot TEXT NOT NULL,
        action TEXT NOT NULL CHECK(action IN ('auto_added','manually_enabled','manually_disabled')),
        happened_at TEXT NOT NULL,
        position_snapshot INTEGER
      )
    ''');
    await d.execute('CREATE INDEX IF NOT EXISTS idx_smart_queue_history_station_time ON smart_queue_history(station_id,happened_at DESC,id DESC)');
    // Connect a smart-queue entry to the temporary queue/booking item it was
    // dispatched into. Keeping the original position makes a no-service return
    // deterministic and prevents automatic discovery from duplicating it.
    await d.execute('''
      CREATE TABLE IF NOT EXISTS smart_queue_dispatches (
        id INTEGER PRIMARY KEY,
        station_id INTEGER NOT NULL REFERENCES stations(id) ON DELETE CASCADE,
        smart_queue_entry_id INTEGER NOT NULL REFERENCES smart_queue_entries(id) ON DELETE CASCADE,
        queue_entry_id INTEGER NOT NULL UNIQUE REFERENCES queue_entries(id) ON DELETE CASCADE,
        original_position INTEGER NOT NULL,
        created_at TEXT NOT NULL
      )
    ''');
    await d.execute('CREATE INDEX IF NOT EXISTS idx_smart_queue_dispatch_entry ON smart_queue_dispatches(station_id,smart_queue_entry_id)');
    await d.execute('''
      CREATE TABLE IF NOT EXISTS smart_queue_booking_dispatches (
        id INTEGER PRIMARY KEY,
        station_id INTEGER NOT NULL REFERENCES stations(id) ON DELETE CASCADE,
        smart_queue_entry_id INTEGER NOT NULL REFERENCES smart_queue_entries(id) ON DELETE CASCADE,
        booking_id INTEGER NOT NULL UNIQUE REFERENCES booking_requests(id) ON DELETE CASCADE,
        original_position INTEGER NOT NULL,
        created_at TEXT NOT NULL
      )
    ''');
    await d.execute('CREATE INDEX IF NOT EXISTS idx_smart_queue_booking_dispatch_entry ON smart_queue_booking_dispatches(station_id,smart_queue_entry_id)');
    for (final table in const ['smart_queue_dispatches', 'smart_queue_booking_dispatches']) {
      final columns = await d.rawQuery('PRAGMA table_info($table)');
      if (!columns.any((row) => row['name'] == 'dispatch_key')) {
        await d.execute('ALTER TABLE $table ADD COLUMN dispatch_key TEXT');
      }
    }
    // Append-only lifecycle journal. Unlike dispatch mappings, these rows are
    // never deleted when a queue/booking cycle finishes and can be synced.
    await d.execute('''
      CREATE TABLE IF NOT EXISTS smart_queue_dispatch_history (
        id INTEGER PRIMARY KEY,
        station_id INTEGER NOT NULL REFERENCES stations(id) ON DELETE CASCADE,
        event_key TEXT NOT NULL UNIQUE,
        dispatch_key TEXT NOT NULL,
        party_type TEXT NOT NULL CHECK(party_type IN ('beneficiary','worker','partner')),
        party_id INTEGER NOT NULL,
        party_name_snapshot TEXT NOT NULL,
        dispatch_mode TEXT NOT NULL CHECK(dispatch_mode IN ('queue','booking')),
        action TEXT NOT NULL CHECK(action IN ('dispatched','served','returned','cancelled','reactivated')),
        status TEXT NOT NULL CHECK(status IN ('active','served','not_served','cancelled','reactivated')),
        original_position INTEGER NOT NULL DEFAULT 0,
        queue_entry_id INTEGER,
        booking_id INTEGER,
        occurred_at TEXT NOT NULL,
        details TEXT
      )
    ''');
    await d.execute('CREATE INDEX IF NOT EXISTS idx_smart_queue_dispatch_history_station_time ON smart_queue_dispatch_history(station_id,occurred_at DESC,id DESC)');
    await d.execute('CREATE INDEX IF NOT EXISTS idx_smart_queue_dispatch_history_dispatch ON smart_queue_dispatch_history(station_id,dispatch_key,occurred_at,id)');


  }

  Future<void> _ensurePaymentMethodTransferSchema(Database d) async {
    final existing = await d.rawQuery(
      "SELECT name FROM sqlite_master WHERE type='table' AND name='cashbox_transfers'",
    );
    if (existing.isEmpty) return;
    final columns = await d.rawQuery('PRAGMA table_info(cashbox_transfers)');
    for (final entry in const {
      'from_payment_method_id': 'INTEGER REFERENCES payment_methods(id)',
      'to_payment_method_id': 'INTEGER REFERENCES payment_methods(id)',
    }.entries) {
      if (!columns.any((row) => row['name'] == entry.key)) {
        await d.execute('ALTER TABLE cashbox_transfers ADD COLUMN ${entry.key} ${entry.value}');
      }
    }
    await d.execute(
      'CREATE INDEX IF NOT EXISTS idx_method_transfers_from ON cashbox_transfers(from_payment_method_id,date,id)',
    );
    await d.execute(
      'CREATE INDEX IF NOT EXISTS idx_method_transfers_to ON cashbox_transfers(to_payment_method_id,date,id)',
    );
  }

  /// Index the party lookups used by worker/beneficiary/partner lists.
  /// These queries run whenever a party list is opened and must remain bounded
  /// as irrigation, diesel and journal history grows.
  Future<void> _ensurePartyPerformanceIndexes(Database d) async {
    await d.execute(
      'CREATE INDEX IF NOT EXISTS idx_journal_lines_worker_entry ON journal_lines(worker_id,journal_entry_id)',
    );
    await d.execute(
      'CREATE INDEX IF NOT EXISTS idx_irrigations_worker_station_date ON irrigations(worker_id,station_id,date)',
    );
    for (final column in const ['beneficiary_id', 'worker_id', 'partner_id']) {
      await d.execute(
        'CREATE INDEX IF NOT EXISTS idx_diesel_station_${column}_irrigation ON diesel_movements(station_id,${column},irrigation_id)',
      );
    }
  }

  Future<void> _ensurePartnerHourlyRateSchema(Database d) async {
    for (final table in const ['beneficiaries', 'workers', 'partners']) {
      final columns = await d.rawQuery('PRAGMA table_info($table)');
      if (!columns.any((row) => row['name'] == 'partner_hourly_rate')) {
        await d.execute('ALTER TABLE $table ADD COLUMN partner_hourly_rate INTEGER CHECK(partner_hourly_rate IS NULL OR partner_hourly_rate>=0)');
      }
    }
  }

  Future<void> _ensurePartyEntitlementStartDateSchema(Database d) async {
    for (final table in ['workers', 'partners']) {
      final columns = await d.rawQuery('PRAGMA table_info($table)');
      if (!columns.any((row) => row['name'] == 'entitlement_start_date')) {
        await d.execute('ALTER TABLE $table ADD COLUMN entitlement_start_date TEXT');
      }
    }
  }

  Future<void> _ensureStationSettingsSchema(Database d) async {
    final existing = await d.rawQuery(
      "SELECT name FROM sqlite_master WHERE type='table' AND name='station_settings'",
    );
    final wasMissing = existing.isEmpty;

    await d.execute(
      'CREATE TABLE IF NOT EXISTS station_settings (station_id INTEGER NOT NULL REFERENCES stations(id) ON DELETE CASCADE, key TEXT NOT NULL, value TEXT NOT NULL, updated_at TEXT NOT NULL, PRIMARY KEY(station_id,key))',
    );
    await d.execute(
      'CREATE INDEX IF NOT EXISTS idx_station_settings_station ON station_settings(station_id)',
    );
    // Copy legacy values only when recovering a missing table. Never replace
    // station-specific values or overwrite the legacy settings table.
    if (wasMissing) {
      await d.execute(
        'INSERT OR IGNORE INTO station_settings(station_id,key,value,updated_at) SELECT 1,key,value,updated_at FROM settings WHERE EXISTS (SELECT 1 FROM stations WHERE id=1)',
      );
    }
  }

  Future<void> _ensureBeneficiarySourcePriceSchema(Database d) async {
    final cols = await d.rawQuery('PRAGMA table_info(beneficiaries)');
    for (final item in const {
      'custom_solar_hourly_rate': 'INTEGER CHECK(custom_solar_hourly_rate IS NULL OR custom_solar_hourly_rate>=0)',
      'custom_diesel_hourly_rate': 'INTEGER CHECK(custom_diesel_hourly_rate IS NULL OR custom_diesel_hourly_rate>=0)',
    }.entries) {
      if (!cols.any((row) => row['name'] == item.key)) {
        await d.execute('ALTER TABLE beneficiaries ADD COLUMN ${item.key} ${item.value}');
      }
    }
    final irrigationCols = await d.rawQuery('PRAGMA table_info(irrigations)');
    for (final item in const {
      'partner_calculation_amount_snapshot': 'INTEGER NOT NULL DEFAULT 0',
      'partner_hourly_rate_snapshot': 'INTEGER NOT NULL DEFAULT 0',
      'custom_price_profit_margin_snapshot': 'INTEGER NOT NULL DEFAULT 0',
      'beneficiary_amount_override_enabled_snapshot': 'INTEGER NOT NULL DEFAULT 0',
      'partner_calculation_override_enabled_snapshot': 'INTEGER NOT NULL DEFAULT 0',
    }.entries) {
      if (!irrigationCols.any((row) => row['name'] == item.key)) {
        await d.execute('ALTER TABLE irrigations ADD COLUMN ${item.key} ${item.value}');
      }
    }
  }

  Future<void> _ensureQuickIrrigationSchema(Database d) async {
    final columns = await d.rawQuery('PRAGMA table_info(irrigations)');
    const additions = {
      'is_quick': 'INTEGER NOT NULL DEFAULT 0',
      'agreed_hourly_rate_snapshot': 'INTEGER NOT NULL DEFAULT 0',
    };
    for (final entry in additions.entries) {
      if (!columns.any((row) => row['name'] == entry.key)) {
        await d.execute('ALTER TABLE irrigations ADD COLUMN ${entry.key} ${entry.value}');
      }
    }
  }

  @visibleForTesting
  static Future<void> repairStationSettingsSchemaForTest(Database database) =>
      instance._ensureStationSettingsSchema(database);

  Future<void> _create(Database d) async {
    final sql = await rootBundle.loadString('assets/db/001_initial.sql');
    for (final statement in sql.split(';')) {
      final s = statement.trim();
      if (s.isNotEmpty) await d.execute(s);
    }
    await _createHelpers(d);
    await _ensureQuickIrrigationSchema(d);
    await _ensureExpenseCategorySchema(d);
    await _ensurePaymentMethodTransferSchema(d);
    await _ensureSmartQueueSchema(d);
    await d.execute('CREATE TABLE IF NOT EXISTS downtime_records (id INTEGER PRIMARY KEY, station_id INTEGER NOT NULL REFERENCES stations(id), start_datetime TEXT NOT NULL, end_datetime TEXT NOT NULL, notes TEXT, created_at TEXT NOT NULL, updated_at TEXT NOT NULL)');
    await d.execute('CREATE INDEX IF NOT EXISTS idx_downtime_station_start ON downtime_records(station_id,start_datetime,id)');
    await d.execute('CREATE TABLE IF NOT EXISTS station_settings (station_id INTEGER NOT NULL REFERENCES stations(id) ON DELETE CASCADE, key TEXT NOT NULL, value TEXT NOT NULL, updated_at TEXT NOT NULL, PRIMARY KEY(station_id,key))');
    await d.execute('CREATE INDEX IF NOT EXISTS idx_station_settings_station ON station_settings(station_id)');
    await d.execute('CREATE INDEX IF NOT EXISTS idx_journal_station_date ON journal_entries(station_id,date)');
    await d.execute('CREATE INDEX IF NOT EXISTS idx_period_station_range ON period_closures(station_id,period_start,period_end)');
    await _seed(d);
    await _ensureSyncSchema(d);
  }

  Future<void> _upgrade(Database d, int oldV, int newV) async {
    await _createHelpers(d);
    // Repair backups whose user_version is newer than v23 but whose schema
    // is incomplete. This MUST run before v40 writes station_settings.
    await _ensureStationSettingsSchema(d);
    await _ensureQuickIrrigationSchema(d);
    await _ensureExpenseCategorySchema(d);
    await _ensurePaymentMethodTransferSchema(d);
    await _ensureSmartQueueSchema(d);
    await d.execute('CREATE TABLE IF NOT EXISTS downtime_records (id INTEGER PRIMARY KEY, station_id INTEGER NOT NULL REFERENCES stations(id), start_datetime TEXT NOT NULL, end_datetime TEXT NOT NULL, notes TEXT, created_at TEXT NOT NULL, updated_at TEXT NOT NULL)');
    await d.execute('CREATE INDEX IF NOT EXISTS idx_downtime_station_start ON downtime_records(station_id,start_datetime,id)');
    await _ensureSyncSchema(d);
    // Backfill configurable solar operating hours for existing installations.
    final solarDefaults = {'solar_operating_sunrise': '05:00', 'solar_operating_sunset': '18:30'};
    final solarNow = AppClock.now().toIso8601String();
    for (final entry in solarDefaults.entries) {
      await d.insert('settings', {'key': entry.key, 'value': entry.value, 'updated_at': solarNow}, conflictAlgorithm: ConflictAlgorithm.ignore);
    }
    final stationRows = await d.query('stations', columns: ['id']);
    for (final stationRow in stationRows) {
      for (final entry in solarDefaults.entries) {
        await d.insert('station_settings', {'station_id': stationRow['id'], 'key': entry.key, 'value': entry.value, 'updated_at': solarNow}, conflictAlgorithm: ConflictAlgorithm.ignore);
      }
    }
    if (oldV < 2) {
      await d.execute(
        'CREATE INDEX IF NOT EXISTS idx_sessions_status ON irrigation_sessions(status)',
      );
      await d.execute(
        'CREATE INDEX IF NOT EXISTS idx_bookings_status ON booking_requests(status)',
      );
    }
    if (oldV < 3) {
      await d.execute(
        'CREATE INDEX IF NOT EXISTS idx_sync_status ON sync_queue(status)',
      );
    }
    if (oldV < 4) {
      await d.execute(
        'CREATE TABLE IF NOT EXISTS beneficiary_auth_codes (id INTEGER PRIMARY KEY, beneficiary_id INTEGER NOT NULL REFERENCES beneficiaries(id), code_hash TEXT NOT NULL, expires_at TEXT NOT NULL, used_at TEXT, attempts INTEGER NOT NULL DEFAULT 0, created_at TEXT NOT NULL)',
      );
      await d.execute(
        'CREATE TABLE IF NOT EXISTS period_closures (id INTEGER PRIMARY KEY, station_id INTEGER NOT NULL, period_start TEXT NOT NULL, period_end TEXT NOT NULL, period_end_exclusive TEXT, closed_at TEXT NOT NULL, closed_by INTEGER NOT NULL, opening_transfer INTEGER NOT NULL DEFAULT 0, close_journal_entry_id INTEGER, net_profit INTEGER NOT NULL DEFAULT 0, status TEXT NOT NULL DEFAULT \'locked\', reconciliation_json TEXT, reopened_at TEXT, reopened_by INTEGER, reopen_reason TEXT, reopen_journal_entry_id INTEGER, notes TEXT)',
      );
      await d.execute(
        'CREATE TABLE IF NOT EXISTS beneficiary_sessions (id INTEGER PRIMARY KEY, beneficiary_id INTEGER NOT NULL REFERENCES beneficiaries(id), token_hash TEXT UNIQUE NOT NULL, expires_at TEXT NOT NULL, created_at TEXT NOT NULL, revoked_at TEXT)',
      );
      await d.execute(
        'CREATE INDEX IF NOT EXISTS idx_beneficiary_sessions_token ON beneficiary_sessions(token_hash)',
      );
    }
    if (oldV < 5) {
      await d.execute(
        'CREATE INDEX IF NOT EXISTS idx_irrigations_status ON irrigations(status)',
      );
      await d.execute(
        'CREATE INDEX IF NOT EXISTS idx_payments_beneficiary ON payments(beneficiary_id,date)',
      );
      await d.execute(
        'CREATE INDEX IF NOT EXISTS idx_diesel_beneficiary ON diesel_movements(beneficiary_id,date)',
      );
      await d.execute(
        'CREATE INDEX IF NOT EXISTS idx_journal_lines_account ON journal_lines(account_id,journal_entry_id)',
      );
    }
    if (oldV < 6) {
      await d.execute(
        'ALTER TABLE payment_methods ADD COLUMN ledger_account_code TEXT',
      );
      await d.execute(
        "UPDATE payment_methods SET ledger_account_code=CASE type WHEN 'cash' THEN '1000' WHEN 'bank_transfer' THEN '1100' WHEN 'wallet' THEN '1120' ELSE '1000' END WHERE ledger_account_code IS NULL",
      );
      await d.execute(
        "INSERT OR IGNORE INTO accounts(id,code,name,type) VALUES(17,'1120','المحافظ الإلكترونية','asset')",
      );
      await d.execute(
        'CREATE INDEX IF NOT EXISTS idx_payments_date ON payments(date)',
      );
      await d.execute(
        'CREATE INDEX IF NOT EXISTS idx_expenses_date ON expenses(date)',
      );
      await d.execute(
        'CREATE INDEX IF NOT EXISTS idx_diesel_date ON diesel_movements(date)',
      );
    }
    if (oldV < 7) {
      await d.execute(
        'ALTER TABLE notifications ADD COLUMN snoozed_until TEXT',
      );
      await d.execute(
        'CREATE INDEX IF NOT EXISTS idx_notifications_beneficiary ON notifications(beneficiary_id,created_at)',
      );
    }
    if (oldV < 8) {
      for (final table in [
        'beneficiaries',
        'partners',
        'workers',
        'cashboxes',
        'payment_methods',
      ]) {
        try {
          await d.execute(
            'ALTER TABLE $table ADD COLUMN station_id INTEGER NOT NULL DEFAULT 1 REFERENCES stations(id)',
          );
        } catch (_) {}
        await d.execute(
          'CREATE INDEX IF NOT EXISTS idx_${table}_station ON $table(station_id)',
        );
      }
    }
    if (oldV < 9) {
      // إصلاح قواعد البيانات المنشأة بإصدارات أقدم: بعض الأعمدة كانت موجودة في المخطط الجديد
      // لكنها لم تكن تضاف عند الترقية، مما كان يؤدي إلى خطأ carried_diesel_liters.
      for (final item in [
        ['beneficiaries', 'opening_diesel_liters', 'REAL NOT NULL DEFAULT 0'],
        ['beneficiaries', 'carried_diesel_liters', 'REAL NOT NULL DEFAULT 0'],
        ['cashboxes', 'station_id', 'INTEGER NOT NULL DEFAULT 1 REFERENCES stations(id)'],
        ['payment_methods', 'station_id', 'INTEGER NOT NULL DEFAULT 1 REFERENCES stations(id)'],
        ['partners', 'station_id', 'INTEGER NOT NULL DEFAULT 1 REFERENCES stations(id)'],
        ['workers', 'station_id', 'INTEGER NOT NULL DEFAULT 1 REFERENCES stations(id)'],
      ]) {
        try {
          final info = await d.rawQuery("PRAGMA table_info(${item[0]})");
          final exists = info.any((x) => x['name'] == item[1]);
          if (!exists) await d.execute("ALTER TABLE ${item[0]} ADD COLUMN ${item[1]} ${item[2]}");
        } catch (_) {}
      }
      await d.insert('settings', {
        'key': 'selected_pump_id',
        'value': '1',
        'updated_at': AppClock.now().toIso8601String(),
      }, conflictAlgorithm: ConflictAlgorithm.ignore);
    }
    if (oldV < 10) {
      // إضافة صاحب حساب السقاية للعامل أو الشريك مع الحفاظ على السجلات القديمة.
      // نبني الجدول الجديد باسم مؤقت ثم نحذف القديم ونعيد التسمية؛ إعادة تسمية الجدول القديم
      // كانت تُحوّل مراجع المفاتيح الأجنبية في الجداول التابعة إلى اسم محذوف.
      // المفاتيح الأجنبية معطّلة هنا (انظر onConfigure) فلا تُفعَّل حذوفات ضمنية عند DROP.
      await d.execute('''CREATE TABLE irrigations_new (id INTEGER PRIMARY KEY, station_id INTEGER NOT NULL REFERENCES stations(id), pump_id INTEGER NOT NULL REFERENCES pumps(id), beneficiary_id INTEGER REFERENCES beneficiaries(id), worker_id INTEGER REFERENCES workers(id), partner_id INTEGER REFERENCES partners(id), party_type TEXT NOT NULL DEFAULT 'beneficiary' CHECK(party_type IN ('beneficiary','worker','partner')), booking_id INTEGER REFERENCES booking_requests(id), queue_entry_id INTEGER REFERENCES queue_entries(id), session_id INTEGER REFERENCES irrigation_sessions(id), date TEXT NOT NULL, start_datetime TEXT NOT NULL, end_datetime TEXT NOT NULL, minutes INTEGER NOT NULL, system_type TEXT NOT NULL, water_hourly_rate_snapshot INTEGER NOT NULL DEFAULT 0, diesel_liters_per_hour_snapshot REAL NOT NULL DEFAULT 0, diesel_price_snapshot INTEGER NOT NULL DEFAULT 0, solar_hourly_rate_snapshot INTEGER NOT NULL DEFAULT 0, third_type_hourly_rate_snapshot INTEGER NOT NULL DEFAULT 0, cloud_minutes INTEGER NOT NULL DEFAULT 0, chargeable_minutes INTEGER NOT NULL, water_amount INTEGER NOT NULL DEFAULT 0, diesel_amount INTEGER NOT NULL DEFAULT 0, total_amount INTEGER NOT NULL DEFAULT 0, paid_amount INTEGER NOT NULL DEFAULT 0, status TEXT NOT NULL, override_waiting_period INTEGER NOT NULL DEFAULT 0, override_reason TEXT, notes TEXT, created_by INTEGER, created_at TEXT NOT NULL, updated_at TEXT NOT NULL)''');
      await d.execute('''INSERT INTO irrigations_new (id,station_id,pump_id,beneficiary_id,booking_id,queue_entry_id,session_id,date,start_datetime,end_datetime,minutes,system_type,water_hourly_rate_snapshot,diesel_liters_per_hour_snapshot,diesel_price_snapshot,solar_hourly_rate_snapshot,third_type_hourly_rate_snapshot,cloud_minutes,chargeable_minutes,water_amount,diesel_amount,total_amount,paid_amount,status,override_waiting_period,override_reason,notes,created_by,created_at,updated_at) SELECT id,station_id,pump_id,beneficiary_id,booking_id,queue_entry_id,session_id,date,start_datetime,end_datetime,minutes,system_type,water_hourly_rate_snapshot,diesel_liters_per_hour_snapshot,diesel_price_snapshot,solar_hourly_rate_snapshot,third_type_hourly_rate_snapshot,cloud_minutes,chargeable_minutes,water_amount,diesel_amount,total_amount,paid_amount,status,override_waiting_period,override_reason,notes,created_by,created_at,updated_at FROM irrigations''');
      await d.execute('DROP TABLE irrigations');
      await d.execute('ALTER TABLE irrigations_new RENAME TO irrigations');
      await d.execute('CREATE INDEX IF NOT EXISTS idx_irrigations_beneficiary_date ON irrigations(beneficiary_id,date)');
      await d.execute('CREATE INDEX IF NOT EXISTS idx_irrigations_pump_time ON irrigations(pump_id,start_datetime,end_datetime)');
    }
    if (oldV < 11) {
      await d.execute('''CREATE TABLE IF NOT EXISTS cloud_periods (id INTEGER PRIMARY KEY, irrigation_id INTEGER NOT NULL REFERENCES irrigations(id) ON DELETE CASCADE, start_datetime TEXT NOT NULL, end_datetime TEXT NOT NULL, minutes INTEGER NOT NULL, created_at TEXT NOT NULL)''');
      await d.execute('CREATE INDEX IF NOT EXISTS idx_cloud_periods_irrigation ON cloud_periods(irrigation_id,start_datetime,end_datetime)');
    }
    if (oldV < 12) {
      // إصلاح قواعد رُقّيت سابقًا من إصدار أقدم من 10 بالتسلسل المعطوب، حيث بقيت مراجع
      // المفاتيح الأجنبية تشير إلى irrigations_old_v10 المحذوف فتفشل الإدخالات في الجداول التابعة.
      try {
        final bad = await d.rawQuery(
            "SELECT name FROM sqlite_master WHERE sql LIKE '%irrigations_old_v10%'");
        if (bad.isNotEmpty) {
          final sv = Sqflite.firstIntValue(await d.rawQuery('PRAGMA schema_version')) ?? 0;
          await d.execute('PRAGMA writable_schema=ON');
          await d.execute(
              "UPDATE sqlite_master SET sql=replace(replace(sql,'\"irrigations_old_v10\"','irrigations'),'irrigations_old_v10','irrigations') WHERE sql LIKE '%irrigations_old_v10%'");
          await d.execute('PRAGMA schema_version=${sv + 1}');
          await d.execute('PRAGMA writable_schema=OFF');
        }
      } catch (_) {
        // لا نمنع فتح التطبيق إن لم يسمح النظام بتعديل المخطط؛ تبقى القاعدة كما هي.
      }
    }
    if (oldV < 13) {
      await _migrateV13(d);
    }
    if (oldV < 14) {
      await _migrateV14(d);
    }
    if (oldV < 15) {
      await _migrateV15(d);
    }
    if (oldV < 16) {
      await _migrateV16(d);
    }
    if (oldV < 17) {
      await _migrateV17(d);
    }
    if (oldV < 18) {
      await d.execute(
        'CREATE TABLE IF NOT EXISTS cash_reconciliations (id INTEGER PRIMARY KEY, station_id INTEGER NOT NULL REFERENCES stations(id), period_start TEXT NOT NULL, period_end_exclusive TEXT NOT NULL, account_code TEXT NOT NULL, account_name TEXT NOT NULL, currency TEXT NOT NULL, source_type TEXT NOT NULL CHECK(source_type IN (\'cash_count\',\'bank_statement\',\'wallet_statement\',\'other\')), book_balance INTEGER NOT NULL, actual_balance INTEGER NOT NULL, difference INTEGER NOT NULL, reference TEXT, notes TEXT, status TEXT NOT NULL CHECK(status IN (\'matched\',\'variance\')), created_by INTEGER NOT NULL REFERENCES app_users(id), approved_by INTEGER REFERENCES app_users(id), approved_at TEXT, created_at TEXT NOT NULL)',
      );
      await d.execute(
        'CREATE INDEX IF NOT EXISTS idx_cash_rec_period ON cash_reconciliations(station_id,period_start,period_end_exclusive,account_code,id)',
      );
    }
    if (oldV < 23) {
      await d.execute('CREATE TABLE IF NOT EXISTS station_settings (station_id INTEGER NOT NULL REFERENCES stations(id) ON DELETE CASCADE, key TEXT NOT NULL, value TEXT NOT NULL, updated_at TEXT NOT NULL, PRIMARY KEY(station_id,key))');
      await d.execute('CREATE INDEX IF NOT EXISTS idx_station_settings_station ON station_settings(station_id)');
      // Preserve the global legacy table and copy values only to the historical default station.
      await d.execute('INSERT OR IGNORE INTO station_settings(station_id,key,value,updated_at) SELECT 1,key,value,updated_at FROM settings WHERE EXISTS (SELECT 1 FROM stations WHERE id=1)');
    }
    if (oldV < 24) {
      await _migrateV24(d);
    }
    if (oldV < 32) {
      await _migrateSpecialReportRateV32(d);
    }
    if (oldV < 33) {
      await _migrateWorkDifferenceV33(d);
    }
    if (oldV < 36) {
      final columns = await d.rawQuery('PRAGMA table_info(irrigations)');
      if (!columns.any((row) => row['name'] == 'hybrid_source')) {
        await d.execute('ALTER TABLE irrigations ADD COLUMN hybrid_source TEXT');
      }
      if (!columns.any((row) => row['name'] == 'hybrid_diesel_hourly_rate_snapshot')) {
        await d.execute('ALTER TABLE irrigations ADD COLUMN hybrid_diesel_hourly_rate_snapshot INTEGER NOT NULL DEFAULT 0');
      }
    }
    if (oldV < 37) {
      final columns = await d.rawQuery('PRAGMA table_info(workers)');
      if (!columns.any((row) => row['name'] == 'source_affiliation')) await d.execute("ALTER TABLE workers ADD COLUMN source_affiliation TEXT NOT NULL DEFAULT 'shared'");
      await d.execute("UPDATE workers SET source_affiliation='shared' WHERE source_affiliation IS NULL OR source_affiliation NOT IN ('solar','diesel','shared')");
    }
    if (oldV < 43) {
      final workerColumns = await d.rawQuery('PRAGMA table_info(workers)');
      const payColumns = {'solar_pay_type': "TEXT NOT NULL DEFAULT 'hourly'", 'solar_fixed_salary': 'INTEGER NOT NULL DEFAULT 0', 'solar_hourly_rate': 'INTEGER NOT NULL DEFAULT 0', 'solar_percentage_rate': 'REAL NOT NULL DEFAULT 0', 'diesel_pay_type': "TEXT NOT NULL DEFAULT 'hourly'", 'diesel_fixed_salary': 'INTEGER NOT NULL DEFAULT 0', 'diesel_hourly_rate': 'INTEGER NOT NULL DEFAULT 0', 'diesel_percentage_rate': 'REAL NOT NULL DEFAULT 0'};
      for (final entry in payColumns.entries) { if (!workerColumns.any((row) => row['name'] == entry.key)) await d.execute('ALTER TABLE workers ADD COLUMN ${entry.key} ${entry.value}'); }
      await d.execute("UPDATE workers SET solar_pay_type=pay_type,solar_fixed_salary=COALESCE(fixed_salary,0),solar_hourly_rate=COALESCE(hourly_rate,0),solar_percentage_rate=COALESCE(percentage_rate,0),diesel_pay_type=pay_type,diesel_fixed_salary=COALESCE(fixed_salary,0),diesel_hourly_rate=COALESCE(hourly_rate,0),diesel_percentage_rate=COALESCE(percentage_rate,0)");
    }
    if (oldV < 40) {
      // Solar operating-hours defaults migrate without overwriting custom values.
      final now = AppClock.now().toIso8601String();
      final defaults = {
        'solar_operating_sunrise': '05:00',
        'solar_operating_sunset': '18:30',
      };
      final selectedPumpRows = await d.query('settings', columns: ['value'], where: "key='selected_pump_id'", limit: 1);
      final selectedPumpId = int.tryParse(selectedPumpRows.isEmpty ? '1' : '${selectedPumpRows.first['value']}') ?? 1;
      final stationRows = await d.query('pumps', columns: ['station_id'], where: 'id=?', whereArgs: [selectedPumpId], limit: 1);
      final stationId = stationRows.isEmpty ? 1 : (stationRows.first['station_id'] as num).toInt();
      for (final entry in defaults.entries) {
        await d.insert('settings', {
          'key': entry.key,
          'value': entry.value,
          'updated_at': now,
        }, conflictAlgorithm: ConflictAlgorithm.ignore);
        await d.insert('station_settings', {
          'station_id': stationId,
          'key': entry.key,
          'value': entry.value,
          'updated_at': now,
        }, conflictAlgorithm: ConflictAlgorithm.ignore);
      }
    }
    if (oldV < 39) {
      // Previous false was the legacy default, so enable crossing once on upgrade.
      await d.update('settings', {'value': 'true'}, where: "key='allow_midnight_crossing' AND value='false'");
      final stationSettings = await d.rawQuery("SELECT name FROM sqlite_master WHERE type='table' AND name='station_settings'");
      if (stationSettings.isNotEmpty) {
        await d.update('station_settings', {'value': 'true'}, where: "key='allow_midnight_crossing' AND value='false'");
      }
    }
    if (oldV < 38) {
      final columns = await d.rawQuery('PRAGMA table_info(expenses)');
      if (!columns.any((row) => row['name'] == 'expense_system_type')) {
        await d.execute("ALTER TABLE expenses ADD COLUMN expense_system_type TEXT NOT NULL DEFAULT 'shared'");
      }
      await d.execute("UPDATE expenses SET expense_system_type='shared' WHERE expense_system_type IS NULL OR expense_system_type NOT IN ('solar','diesel','shared')");
    }
    if (oldV < 19) {
      await d.execute(
        "CREATE TABLE IF NOT EXISTS general_accounts (id INTEGER PRIMARY KEY, station_id INTEGER NOT NULL DEFAULT 1 REFERENCES stations(id), name TEXT NOT NULL, phone TEXT, address TEXT, opening_balance INTEGER NOT NULL DEFAULT 0, notes TEXT, active INTEGER NOT NULL DEFAULT 1, created_at TEXT NOT NULL, updated_at TEXT NOT NULL)",
      );
      await d.execute(
        "CREATE TABLE IF NOT EXISTS general_account_transactions (id INTEGER PRIMARY KEY, station_id INTEGER NOT NULL DEFAULT 1 REFERENCES stations(id), account_id INTEGER NOT NULL REFERENCES general_accounts(id), date TEXT NOT NULL, type TEXT NOT NULL CHECK(type IN ('receipt','payment')), amount INTEGER NOT NULL CHECK(amount > 0), reference_number TEXT, notes TEXT, created_by INTEGER REFERENCES app_users(id), created_at TEXT NOT NULL)",
      );
      await d.execute('CREATE INDEX IF NOT EXISTS idx_general_accounts_station_name ON general_accounts(station_id,name)');
      await d.execute('CREATE INDEX IF NOT EXISTS idx_general_account_transactions_account_date ON general_account_transactions(account_id,date,id)');
    }
    if (oldV < 50) {
      final columns = await d.rawQuery('PRAGMA table_info(irrigations)');
      if (!columns.any((row) => row['name'] == 'partner_hourly_rate_snapshot')) {
        await d.execute('ALTER TABLE irrigations ADD COLUMN partner_hourly_rate_snapshot INTEGER NOT NULL DEFAULT 0');
      }
    }
    // Re-run after all historical migrations so newly-created tables receive capture triggers.
    await _ensureSyncSchema(d);
  }

  /// V32: Add a report-only immutable price snapshot; no ledger mutation.
  /// For old irrigations the historical price is unknown. Use the configured
  /// price once, and never silently recalculate it on later setting changes.
  Future<void> _migrateSpecialReportRateV32(Database d) async {
    final cols = await d.rawQuery('PRAGMA table_info(irrigations)');
    if (!cols.any((row) => row['name'] == 'work_minute_rate_snapshot')) {
      await d.execute('ALTER TABLE irrigations ADD COLUMN work_minute_rate_snapshot INTEGER NOT NULL DEFAULT 0');
    }
    final rateRows = await d.query('settings',
        columns: ['value'], where: 'key=?', whereArgs: ['work_minute_rate'], limit: 1);
    final rate = rateRows.isEmpty
        ? 0 : int.tryParse('${rateRows.first['value'] ?? ''}') ?? 0;
    if (rate > 0 && rate <= 1000000) {
      await d.rawUpdate("""
        UPDATE irrigations SET work_minute_rate_snapshot=?
        WHERE beneficiary_id IS NOT NULL AND COALESCE(work_minute_rate_snapshot,0)<=0
      """, [rate]);
    }
  }

  /// V33: The original work-price branch stores the financial invoice and
  /// hourly profit base separately. Add immutable snapshots without changing
  /// any existing posted invoice, ledger entry, or partner entitlement.
  Future<void> _migrateWorkDifferenceV33(Database d) async {
    final columns = await d.rawQuery('PRAGMA table_info(irrigations)');
    for (final column in const [
      ['work_price_enabled_snapshot', 'INTEGER NOT NULL DEFAULT 0'],
      ['work_base_water_amount_snapshot', 'INTEGER NOT NULL DEFAULT 0'],
      ['work_difference_snapshot', 'INTEGER NOT NULL DEFAULT 0'],
    ]) {
      if (!columns.any((row) => row['name'] == column[0])) {
        await d.execute('ALTER TABLE irrigations ADD COLUMN ${column[0]} ${column[1]}');
      }
    }
    // Older invoices are not retrospectively declared special-rate.
    // Their hourly base equals the original saved water amount.
    await d.rawUpdate("""
      UPDATE irrigations SET work_base_water_amount_snapshot=water_amount
      WHERE COALESCE(work_price_enabled_snapshot,0)=0
        AND COALESCE(work_base_water_amount_snapshot,0)=0
    """);
    await d.insert('settings', {
      'key': 'work_price_difference_enabled',
      'value': 'false',
      'updated_at': AppClock.now().toIso8601String(),
    }, conflictAlgorithm: ConflictAlgorithm.ignore);
  }

  /// V24: أضف ملكية محطة صريحة للمعاملات المالية، مع إسناد تاريخي محافظ.
  Future<void> _migrateV24(Database d) async {
    const tables = ['payments','expenses','diesel_movements','cashbox_transfers','worker_transactions','partner_transactions'];
    for (final table in tables) {
      final cols = await d.rawQuery('PRAGMA table_info($table)');
      if (cols.isNotEmpty && !cols.any((x) => x['name'] == 'station_id')) {
        await d.execute('ALTER TABLE $table ADD COLUMN station_id INTEGER REFERENCES stations(id)');
      }
    }
    await d.execute("""UPDATE payments SET station_id=(SELECT station_id FROM cashboxes WHERE id=payments.cashbox_id)
      WHERE station_id IS NULL AND (SELECT station_id FROM cashboxes WHERE id=payments.cashbox_id) IS NOT NULL
      AND (SELECT station_id FROM payment_methods WHERE id=payments.payment_method_id)=(SELECT station_id FROM cashboxes WHERE id=payments.cashbox_id)
      AND ((beneficiary_id IS NOT NULL AND (SELECT station_id FROM beneficiaries WHERE id=payments.beneficiary_id)=(SELECT station_id FROM cashboxes WHERE id=payments.cashbox_id))
        OR (worker_id IS NOT NULL AND (SELECT station_id FROM workers WHERE id=payments.worker_id)=(SELECT station_id FROM cashboxes WHERE id=payments.cashbox_id))
        OR (partner_id IS NOT NULL AND (SELECT station_id FROM partners WHERE id=payments.partner_id)=(SELECT station_id FROM cashboxes WHERE id=payments.cashbox_id)))""");
    await d.execute("""UPDATE expenses SET station_id=(SELECT station_id FROM cashboxes WHERE id=expenses.cashbox_id)
      WHERE station_id IS NULL AND cashbox_id IS NOT NULL AND payment_method_id IS NOT NULL
      AND (SELECT station_id FROM cashboxes WHERE id=expenses.cashbox_id) IS NOT NULL
      AND (SELECT station_id FROM payment_methods WHERE id=expenses.payment_method_id)=(SELECT station_id FROM cashboxes WHERE id=expenses.cashbox_id)
      AND (beneficiary_id IS NULL OR (SELECT station_id FROM beneficiaries WHERE id=expenses.beneficiary_id)=(SELECT station_id FROM cashboxes WHERE id=expenses.cashbox_id))
      AND (worker_id IS NULL OR (SELECT station_id FROM workers WHERE id=expenses.worker_id)=(SELECT station_id FROM cashboxes WHERE id=expenses.cashbox_id))
      AND (partner_id IS NULL OR (SELECT station_id FROM partners WHERE id=expenses.partner_id)=(SELECT station_id FROM cashboxes WHERE id=expenses.cashbox_id))""");
    await d.execute("""UPDATE diesel_movements SET station_id=COALESCE((SELECT station_id FROM irrigations WHERE id=diesel_movements.irrigation_id),(SELECT station_id FROM beneficiaries WHERE id=diesel_movements.beneficiary_id),(SELECT station_id FROM cashboxes WHERE id=diesel_movements.cashbox_id))
      WHERE station_id IS NULL AND (irrigation_id IS NOT NULL OR beneficiary_id IS NOT NULL OR cashbox_id IS NOT NULL)
      AND (irrigation_id IS NULL OR (SELECT station_id FROM irrigations WHERE id=diesel_movements.irrigation_id) IS NOT NULL)
      AND (beneficiary_id IS NULL OR (SELECT station_id FROM beneficiaries WHERE id=diesel_movements.beneficiary_id) IS NOT NULL)
      AND (cashbox_id IS NULL OR (SELECT station_id FROM cashboxes WHERE id=diesel_movements.cashbox_id) IS NOT NULL)
      AND (SELECT COUNT(DISTINCT station_id) FROM (SELECT station_id FROM irrigations WHERE id=diesel_movements.irrigation_id AND diesel_movements.irrigation_id IS NOT NULL UNION ALL SELECT station_id FROM beneficiaries WHERE id=diesel_movements.beneficiary_id AND diesel_movements.beneficiary_id IS NOT NULL UNION ALL SELECT station_id FROM cashboxes WHERE id=diesel_movements.cashbox_id AND diesel_movements.cashbox_id IS NOT NULL))=1""");
    await d.execute("""UPDATE cashbox_transfers SET station_id=(SELECT station_id FROM cashboxes WHERE id=cashbox_transfers.to_cashbox_id)
      WHERE station_id IS NULL AND to_cashbox_id IS NOT NULL AND (SELECT station_id FROM cashboxes WHERE id=cashbox_transfers.to_cashbox_id) IS NOT NULL
      AND (from_cashbox_id IS NULL OR (SELECT station_id FROM cashboxes WHERE id=cashbox_transfers.from_cashbox_id)=(SELECT station_id FROM cashboxes WHERE id=cashbox_transfers.to_cashbox_id))""");
    await d.execute("""UPDATE worker_transactions SET station_id=(SELECT station_id FROM workers WHERE id=worker_transactions.worker_id)
      WHERE station_id IS NULL AND (SELECT station_id FROM workers WHERE id=worker_transactions.worker_id) IS NOT NULL
      AND (cashbox_id IS NULL OR (SELECT station_id FROM cashboxes WHERE id=worker_transactions.cashbox_id)=(SELECT station_id FROM workers WHERE id=worker_transactions.worker_id))""");
    await d.execute("""UPDATE partner_transactions SET station_id=(SELECT station_id FROM partners WHERE id=partner_transactions.partner_id)
      WHERE station_id IS NULL AND (SELECT station_id FROM partners WHERE id=partner_transactions.partner_id) IS NOT NULL""");
    for (final table in tables) { await d.execute('CREATE INDEX IF NOT EXISTS idx_${table}_station_date ON $table(station_id,date)'); }
  }
  Future<void> _migrateV15(Database d) async {
    final cols = await d.rawQuery('PRAGMA table_info(irrigations)');
    if (!cols.any((x) => x['name'] == 'operator_worker_id')) {
      await d.execute('ALTER TABLE irrigations ADD COLUMN operator_worker_id INTEGER REFERENCES workers(id)');
    }
    await d.execute('CREATE INDEX IF NOT EXISTS idx_irrigations_operator_worker ON irrigations(operator_worker_id,date)');
  }

  /// V16: ربط قيود الأستاذ بالمحطة وإضافة بيانات الإقفال الختامي.
  Future<void> _migrateV16(Database d) async {
    final journalCols = await d.rawQuery('PRAGMA table_info(journal_entries)');
    if (!journalCols.any((x) => x['name'] == 'station_id')) {
      await d.execute('ALTER TABLE journal_entries ADD COLUMN station_id INTEGER REFERENCES stations(id)');
    }
    final closureCols = await d.rawQuery('PRAGMA table_info(period_closures)');
    for (final c in const [
      ['period_end_exclusive', 'TEXT'],
      ['close_journal_entry_id', 'INTEGER'],
      ['net_profit', 'INTEGER NOT NULL DEFAULT 0'],
      ['status', "TEXT NOT NULL DEFAULT 'locked'"],
    ]) {
      if (!closureCols.any((x) => x['name'] == c[0])) {
        await d.execute('ALTER TABLE period_closures ADD COLUMN ${c[0]} ${c[1]}');
      }
    }
    final stations = await d.rawQuery('SELECT id FROM stations ORDER BY id');
    if (stations.length == 1) {
      await d.rawUpdate('UPDATE journal_entries SET station_id=? WHERE station_id IS NULL', [stations.first['id']]);
    }
    await d.execute('CREATE INDEX IF NOT EXISTS idx_journal_station_date ON journal_entries(station_id,date)');
    await d.execute('CREATE INDEX IF NOT EXISTS idx_period_station_range ON period_closures(station_id,period_start,period_end)');
    await d.insert('accounts', {'code': '3300', 'name': 'الأرباح المبقاة', 'type': 'equity'}, conflictAlgorithm: ConflictAlgorithm.ignore);
  }

  Future<void> _migrateV17(Database d) async {
    final cols = await d.rawQuery('PRAGMA table_info(period_closures)');
    for (final c in const [
      ['reconciliation_json', 'TEXT'],
      ['reopened_at', 'TEXT'],
      ['reopened_by', 'INTEGER'],
      ['reopen_reason', 'TEXT'],
      ['reopen_journal_entry_id', 'INTEGER'],
    ]) {
      if (!cols.any((x) => x['name'] == c[0])) {
        await d.execute('ALTER TABLE period_closures ADD COLUMN ${c[0]} ${c[1]}');
      }
    }
  }

  /// V14: ربط حركات الشريك بأصلها (مرجع + منفّذ) كحركات العامل، وحساب مستقل لحصص الشركاء.
  Future<void> _migrateV14(Database d) async {
    final cols = await d.rawQuery('PRAGMA table_info(partner_transactions)');
    for (final c in const [
      ['reference_type', 'TEXT'],
      ['reference_id', 'INTEGER'],
      ['created_by', 'INTEGER'],
    ]) {
      if (!cols.any((x) => x['name'] == c[0])) {
        await d.execute('ALTER TABLE partner_transactions ADD COLUMN ${c[0]} ${c[1]}');
      }
    }
    await d.insert('accounts', {
      'code': '3200',
      'name': 'حصص الشركاء من الأرباح',
      'type': 'equity',
    }, conflictAlgorithm: ConflictAlgorithm.ignore);
    // قيود الحصص السابقة كانت على 5000 «مصروف العمال»؛ تُنقل إلى 3200 مع قيود عكسها.
    final a5000 = await _acc(d, '5000');
    final a3200 = await _acc(d, '3200');
    if (a5000 != null && a3200 != null) {
      await d.execute(
        "UPDATE journal_lines SET account_id=? WHERE account_id=? AND journal_entry_id IN (SELECT id FROM journal_entries WHERE reference_type='partner' OR (reference_type='reversal' AND description LIKE '%حصة شريك%'))",
        [a3200, a5000],
      );
    }
  }

  /// V13: توحيد اشتقاق حساب الصندوق، وقيود الأرصدة الافتتاحية، وفصل «عكس سقاية الشريك».
  Future<void> _migrateV13(Database d) async {
    final cols = await d.rawQuery('PRAGMA table_info(cashboxes)');
    if (!cols.any((x) => x['name'] == 'ledger_account_code')) {
      await d.execute('ALTER TABLE cashboxes ADD COLUMN ledger_account_code TEXT');
    }
    // حساب الصندوق = حساب أول طريقة دفع مفعّلة مرتبطة به (نفس ما كان يفعله التحويل)، وإلا الصندوق النقدي.
    await d.execute(
      "UPDATE cashboxes SET ledger_account_code=COALESCE((SELECT COALESCE(NULLIF(pm.ledger_account_code,''),CASE pm.type WHEN 'bank_transfer' THEN '1100' WHEN 'wallet' THEN '1120' ELSE '1000' END) FROM payment_methods pm WHERE pm.cashbox_id=cashboxes.id AND pm.active=1 ORDER BY pm.id LIMIT 1),'1000') WHERE ledger_account_code IS NULL OR ledger_account_code=''",
    );
    // طريقة الدفع المرتبطة بصندوق ترث حسابه، فلا يتباعد القيد عن الصندوق.
    await d.execute(
      "UPDATE payment_methods SET ledger_account_code=(SELECT c.ledger_account_code FROM cashboxes c WHERE c.id=payment_methods.cashbox_id) WHERE cashbox_id IS NOT NULL AND EXISTS (SELECT 1 FROM cashboxes c WHERE c.id=payment_methods.cashbox_id)",
    );
    // عكس سقاية الشريك كان يُسجَّل «مساهمة» فتتضخم الأرباح؛ يصبح نوعًا مستقلًا.
    await d.execute(
      "UPDATE partner_transactions SET type='irrigation_reversal' WHERE type='contribution' AND notes LIKE 'عكس سقاية رقم%'",
    );
    // قيمة «keep» القديمة في سياسة الغياب تُوحَّد مع القيمة الافتراضية.
    await d.execute("UPDATE settings SET value='keep_order' WHERE key='absence_policy' AND value='keep'");
    await _backfillOpeningEntries(d);
  }

  Future<int?> _acc(Database d, String code) async {
    final r = await d.rawQuery('SELECT id FROM accounts WHERE code=?', [code]);
    return r.isEmpty ? null : (r.first['id'] as num).toInt();
  }

  /// يرحّل قيدًا لكل رصيد افتتاحي/مرحّل قائم لم يُقيَّد من قبل (صناديق ومستفيدون).
  Future<void> _backfillOpeningEntries(Database d) async {
    final now = AppClock.now().toIso8601String();
    final eq3000 = await _acc(d, '3000');
    final eq3100 = await _acc(d, '3100');
    final ar = await _acc(d, '1200');
    if (eq3000 == null || eq3100 == null || ar == null) return;

    Future<void> post(String refType, int refId, String desc, String date,
        List<Map<String, Object?>> lines) async {
      final id = await d.insert('journal_entries', {
        'date': date,
        'reference_type': refType,
        'reference_id': refId,
        'description': desc,
        'status': 'posted',
        'created_by': null,
        'created_at': now,
      });
      for (final l in lines) {
        await d.insert('journal_lines', {...l, 'journal_entry_id': id});
      }
    }

    final boxes = await d.rawQuery(
      "SELECT c.id,c.name,c.opening_balance,c.ledger_account_code FROM cashboxes c WHERE c.opening_balance>0 AND NOT EXISTS (SELECT 1 FROM journal_entries je WHERE je.reference_type='cashbox_opening' AND je.reference_id=c.id)",
    );
    for (final b in boxes) {
      final cash = await _acc(d, '${b['ledger_account_code'] ?? '1000'}') ?? await _acc(d, '1000');
      if (cash == null) continue;
      final amt = (b['opening_balance'] as num).round();
      await post('cashbox_opening', (b['id'] as num).toInt(), 'رصيد افتتاحي للصندوق ${b['name']}', now, [
        {'account_id': cash, 'debit': amt, 'credit': 0},
        {'account_id': eq3000, 'debit': 0, 'credit': amt},
      ]);
    }

    final bens = await d.rawQuery('SELECT id,name,opening_balance,carried_balance,created_at FROM beneficiaries');
    for (final b in bens) {
      final id = (b['id'] as num).toInt();
      final date = '${b['created_at'] ?? now}';
      for (final spec in [
        ('beneficiary_opening', (b['opening_balance'] as num?)?.round() ?? 0, eq3000, 'رصيد افتتاحي للمستفيد'),
        ('beneficiary_carried', (b['carried_balance'] as num?)?.round() ?? 0, eq3100, 'رصيد مرحَّل للمستفيد'),
      ]) {
        final amt = spec.$2;
        if (amt == 0) continue;
        final exists = await d.rawQuery(
          'SELECT 1 FROM journal_entries WHERE reference_type=? AND reference_id=? LIMIT 1',
          [spec.$1, id],
        );
        if (exists.isNotEmpty) continue;
        // موجب = عليه: مدين ذمم المستفيدين. سالب = له: دائن ذمم المستفيدين.
        final owes = amt > 0;
        final abs = amt.abs();
        await post(spec.$1, id, '${spec.$4} ${b['name']}', date, [
          {'account_id': ar, 'beneficiary_id': id, 'debit': owes ? abs : 0, 'credit': owes ? 0 : abs},
          {'account_id': spec.$3, 'debit': owes ? 0 : abs, 'credit': owes ? abs : 0},
        ]);
      }
    }
  }

  Future<void> _createHelpers(Database d) async {
    await d.execute(
      'CREATE TABLE IF NOT EXISTS app_users (id INTEGER PRIMARY KEY, station_id INTEGER, name TEXT NOT NULL, phone TEXT, username TEXT UNIQUE NOT NULL, password_hash TEXT NOT NULL, role TEXT NOT NULL, active INTEGER NOT NULL DEFAULT 1, created_at TEXT NOT NULL)',
    );
    await d.execute(
      'CREATE TABLE IF NOT EXISTS notification_templates (key TEXT PRIMARY KEY, title TEXT NOT NULL, body TEXT NOT NULL, updated_at TEXT NOT NULL)',
    );
    await d.execute(
      'CREATE TABLE IF NOT EXISTS report_runs (id INTEGER PRIMARY KEY, report_key TEXT NOT NULL, filters_json TEXT NOT NULL, generated_at TEXT NOT NULL, row_count INTEGER NOT NULL DEFAULT 0, duration_ms INTEGER NOT NULL DEFAULT 0)',
    );
    await d.execute(
      'CREATE TABLE IF NOT EXISTS performance_metrics (id INTEGER PRIMARY KEY, screen TEXT NOT NULL, opened_at TEXT NOT NULL, open_ms INTEGER NOT NULL, query_ms INTEGER NOT NULL, pdf_ms INTEGER NOT NULL DEFAULT 0)',
    );
    await d.execute(
      'CREATE TABLE IF NOT EXISTS period_closures (id INTEGER PRIMARY KEY, station_id INTEGER NOT NULL, period_start TEXT NOT NULL, period_end TEXT NOT NULL, period_end_exclusive TEXT, closed_at TEXT NOT NULL, closed_by INTEGER NOT NULL, opening_transfer INTEGER NOT NULL DEFAULT 0, close_journal_entry_id INTEGER, net_profit INTEGER NOT NULL DEFAULT 0, status TEXT NOT NULL DEFAULT \'locked\', reconciliation_json TEXT, reopened_at TEXT, reopened_by INTEGER, reopen_reason TEXT, reopen_journal_entry_id INTEGER, notes TEXT)',
    );
    await d.execute(
      'CREATE TABLE IF NOT EXISTS cash_reconciliations (id INTEGER PRIMARY KEY, station_id INTEGER NOT NULL REFERENCES stations(id), period_start TEXT NOT NULL, period_end_exclusive TEXT NOT NULL, account_code TEXT NOT NULL, account_name TEXT NOT NULL, currency TEXT NOT NULL, source_type TEXT NOT NULL CHECK(source_type IN (\'cash_count\',\'bank_statement\',\'wallet_statement\',\'other\')), book_balance INTEGER NOT NULL, actual_balance INTEGER NOT NULL, difference INTEGER NOT NULL, reference TEXT, notes TEXT, status TEXT NOT NULL CHECK(status IN (\'matched\',\'variance\')), created_by INTEGER NOT NULL REFERENCES app_users(id), approved_by INTEGER REFERENCES app_users(id), approved_at TEXT, created_at TEXT NOT NULL)',
    );
    await d.execute(
      'CREATE INDEX IF NOT EXISTS idx_cash_rec_period ON cash_reconciliations(station_id,period_start,period_end_exclusive,account_code,id)',
    );
    await d.execute(
      'CREATE TABLE IF NOT EXISTS beneficiary_auth_codes (id INTEGER PRIMARY KEY, beneficiary_id INTEGER NOT NULL REFERENCES beneficiaries(id), code_hash TEXT NOT NULL, expires_at TEXT NOT NULL, used_at TEXT, attempts INTEGER NOT NULL DEFAULT 0, created_at TEXT NOT NULL)',
    );
    await d.execute(
      'CREATE TABLE IF NOT EXISTS period_closures (id INTEGER PRIMARY KEY, station_id INTEGER NOT NULL, period_start TEXT NOT NULL, period_end TEXT NOT NULL, period_end_exclusive TEXT, closed_at TEXT NOT NULL, closed_by INTEGER NOT NULL, opening_transfer INTEGER NOT NULL DEFAULT 0, close_journal_entry_id INTEGER, net_profit INTEGER NOT NULL DEFAULT 0, status TEXT NOT NULL DEFAULT \'locked\', reconciliation_json TEXT, reopened_at TEXT, reopened_by INTEGER, reopen_reason TEXT, reopen_journal_entry_id INTEGER, notes TEXT)',
    );
    await d.execute(
      "CREATE TABLE IF NOT EXISTS beneficiary_manual_debts (id INTEGER PRIMARY KEY, beneficiary_id INTEGER NOT NULL REFERENCES beneficiaries(id), date TEXT NOT NULL, amount INTEGER NOT NULL CHECK(amount>0), party_owes_station INTEGER NOT NULL DEFAULT 1 CHECK(party_owes_station IN (0,1)), notes TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'posted' CHECK(status IN ('posted','cancelled')), journal_entry_id INTEGER REFERENCES journal_entries(id), created_by INTEGER REFERENCES app_users(id), created_at TEXT NOT NULL, cancelled_at TEXT, cancel_reason TEXT)",
    );
    await d.execute(
      'CREATE INDEX IF NOT EXISTS idx_beneficiary_manual_debts_party_date ON beneficiary_manual_debts(beneficiary_id,date,id)',
    );
    // دفتر تسويات مستقل عن دفتر الأستاذ والصناديق وسجلات الأطراف الأصلية.
    await d.execute(
      "CREATE TABLE IF NOT EXISTS accountant_reconciliation_months (id INTEGER PRIMARY KEY, station_id INTEGER NOT NULL REFERENCES stations(id), month_key TEXT NOT NULL, opening_balance INTEGER NOT NULL DEFAULT 0, opening_details TEXT, manual_paid INTEGER NOT NULL DEFAULT 0 CHECK(manual_paid>=0), closing_balance INTEGER NOT NULL DEFAULT 0, created_by INTEGER REFERENCES app_users(id), updated_by INTEGER REFERENCES app_users(id), created_at TEXT NOT NULL, updated_at TEXT NOT NULL, UNIQUE(station_id,month_key))",
    );
    await d.execute(
      'CREATE INDEX IF NOT EXISTS idx_accountant_reconciliation_month ON accountant_reconciliation_months(station_id,month_key)',
    );
    final reconciliationCols = await d.rawQuery('PRAGMA table_info(accountant_reconciliation_months)');
    if (!reconciliationCols.any((x) => x['name'] == 'opening_details')) {
      await d.execute('ALTER TABLE accountant_reconciliation_months ADD COLUMN opening_details TEXT');
    }
    final manualDebtCols = await d.rawQuery('PRAGMA table_info(beneficiary_manual_debts)');
    if (!manualDebtCols.any((x) => x['name'] == 'party_owes_station')) {
      await d.execute('ALTER TABLE beneficiary_manual_debts ADD COLUMN party_owes_station INTEGER NOT NULL DEFAULT 1 CHECK(party_owes_station IN (0,1))');
    }
    if (!manualDebtCols.any((x) => x['name'] == 'cancelled_at')) {
      await d.execute('ALTER TABLE beneficiary_manual_debts ADD COLUMN cancelled_at TEXT');
    }
    if (!manualDebtCols.any((x) => x['name'] == 'cancel_reason')) {
      await d.execute('ALTER TABLE beneficiary_manual_debts ADD COLUMN cancel_reason TEXT');
    }
    await d.execute(
      'CREATE TABLE IF NOT EXISTS beneficiary_sessions (id INTEGER PRIMARY KEY, beneficiary_id INTEGER NOT NULL REFERENCES beneficiaries(id), token_hash TEXT UNIQUE NOT NULL, expires_at TEXT NOT NULL, created_at TEXT NOT NULL, revoked_at TEXT)',
    );
  }

  /// Durable local Outbox/Inbox protocol metadata. Existing queue rows are preserved.
  Future<void> _ensureSyncSchema(Database d) async {
    for (final table in const ['beneficiaries', 'workers', 'partners']) {
      final fields = await d.rawQuery('PRAGMA table_info($table)');
      if (!fields.any((row) => row['name'] == 'diesel_liters_per_hour')) {
        await d.execute('ALTER TABLE $table ADD COLUMN diesel_liters_per_hour REAL CHECK(diesel_liters_per_hour IS NULL OR diesel_liters_per_hour>0)');
      }
    }

    // V44: optional beneficiary tariffs plus immutable invoice snapshots.
    for (final item in const [
      ['beneficiaries', 'custom_irrigation_price', 'INTEGER CHECK(custom_irrigation_price IS NULL OR custom_irrigation_price>=0)'],
      ['beneficiaries', 'custom_hourly_rate', 'INTEGER CHECK(custom_hourly_rate IS NULL OR custom_hourly_rate>=0)'],
      ['partners', 'jerba_number', 'TEXT'],
      ['workers', 'jerba_number', 'TEXT'],
      ['irrigations', 'beneficiary_price_mode_snapshot', "TEXT NOT NULL DEFAULT 'station'"],
      ['irrigations', 'beneficiary_price_value_snapshot', 'INTEGER NOT NULL DEFAULT 0'],
    ]) {
      final cols = await d.rawQuery('PRAGMA table_info(${item[0]})');
      if (!cols.any((row) => row['name'] == item[1])) {
        await d.execute('ALTER TABLE ${item[0]} ADD COLUMN ${item[1]} ${item[2]}');
      }
    }

    final dieselColumns = await d.rawQuery('PRAGMA table_info(diesel_movements)');
    for (final item in const {'worker_id':'INTEGER REFERENCES workers(id)', 'partner_id':'INTEGER REFERENCES partners(id)', 'request_id':'TEXT', 'party_receipt':'INTEGER NOT NULL DEFAULT 0'}.entries) {
      if (!dieselColumns.any((c) => c['name'] == item.key)) await d.execute('ALTER TABLE diesel_movements ADD COLUMN ${item.key} ${item.value}');
    }
    await d.execute('CREATE UNIQUE INDEX IF NOT EXISTS idx_diesel_request ON diesel_movements(request_id) WHERE request_id IS NOT NULL');

    final columns = await d.rawQuery('PRAGMA table_info(sync_queue)');
    if (!columns.any((x) => x['name'] == 'event_id')) {
      await d.execute('ALTER TABLE sync_queue ADD COLUMN event_id TEXT');
    }
    if (!columns.any((x) => x['name'] == 'base_version')) {
      await d.execute('ALTER TABLE sync_queue ADD COLUMN base_version INTEGER NOT NULL DEFAULT 0');
    }
    if (!columns.any((x) => x['name'] == 'device_id')) {
      await d.execute('ALTER TABLE sync_queue ADD COLUMN device_id TEXT');
    }
    if (!columns.any((x) => x['name'] == 'conflict_version')) {
      await d.execute('ALTER TABLE sync_queue ADD COLUMN conflict_version INTEGER');
    }
    await d.execute('CREATE UNIQUE INDEX IF NOT EXISTS idx_sync_queue_event_id ON sync_queue(event_id) WHERE event_id IS NOT NULL');
    await d.execute('''CREATE TABLE IF NOT EXISTS sync_inbox (
      event_id TEXT PRIMARY KEY,
      server_sequence INTEGER NOT NULL UNIQUE,
      entity_type TEXT NOT NULL,
      entity_key TEXT NOT NULL,
      operation TEXT NOT NULL,
      payload_json TEXT NOT NULL,
      base_version INTEGER NOT NULL,
      server_version INTEGER NOT NULL,
      source_device TEXT NOT NULL,
      status TEXT NOT NULL DEFAULT 'pending' CHECK(status IN ('pending','applied','conflict','failed')),
      last_error TEXT,
      received_at TEXT NOT NULL,
      applied_at TEXT
    )''');
    await d.execute('CREATE INDEX IF NOT EXISTS idx_sync_inbox_status_sequence ON sync_inbox(status,server_sequence)');
    await d.execute('''CREATE TABLE IF NOT EXISTS sync_metadata (
      key TEXT PRIMARY KEY,
      value TEXT NOT NULL,
      updated_at TEXT NOT NULL
    )''');
    await d.execute('''CREATE TABLE IF NOT EXISTS sync_entity_versions (
      entity_type TEXT NOT NULL,
      entity_key TEXT NOT NULL,
      server_version INTEGER NOT NULL DEFAULT 0,
      updated_at TEXT NOT NULL,
      PRIMARY KEY(entity_type, entity_key)
    )''');
    await d.execute('''CREATE TABLE IF NOT EXISTS sync_change_log (
      table_name TEXT NOT NULL,
      record_id INTEGER NOT NULL,
      operation TEXT NOT NULL,
      PRIMARY KEY(table_name, record_id)
    )''');

    for (final item in const [
      ['payments', 'updated_at', 'TEXT'],
      ['payments', 'cancel_reason', 'TEXT'],
      ['payments', 'cancelled_at', 'TEXT'],
      ['payments', 'currency', 'TEXT'],
      ['payments', 'replaces_payment_id', 'INTEGER REFERENCES payments(id)'],
      ['irrigations', 'cancel_reason', 'TEXT'],
      ['irrigations', 'cancelled_at', 'TEXT'],
      ['diesel_movements', 'reversal_of', 'INTEGER REFERENCES diesel_movements(id)'],
      ['payments', 'irrigation_id', 'INTEGER REFERENCES irrigations(id)'],
    ]) {
      final columns = await d.rawQuery('PRAGMA table_info(${item[0]})');
      if (!columns.any((row) => row['name'] == item[1])) {
        await d.execute('ALTER TABLE ${item[0]} ADD COLUMN ${item[1]} ${item[2]}');
      }
    }
    await d.execute('CREATE UNIQUE INDEX IF NOT EXISTS idx_payment_replacement ON payments(replaces_payment_id) WHERE replaces_payment_id IS NOT NULL');
    await d.execute('CREATE UNIQUE INDEX IF NOT EXISTS idx_diesel_reversal ON diesel_movements(reversal_of) WHERE reversal_of IS NOT NULL');

    // Compatible storage for authoritative cancellation metadata (no row rewrite).
    for (final table in ['expenses', 'cashbox_transfers']) {
      final cols = (await d.rawQuery('PRAGMA table_info($table)')).map((r) => r['name']).toSet();
      for (final column in {'status': "TEXT NOT NULL DEFAULT 'posted'", 'notes': 'TEXT',
          'cancelled_at': 'TEXT', 'cancel_reason': 'TEXT'}.entries) {
        if (!cols.contains(column.key)) {
          await d.execute('ALTER TABLE $table ADD COLUMN ${column.key} ${column.value}');
        }
      }
    }

    // Capture business writes at the SQLite transaction boundary.
    const syncTables = [
      'pumps', 'beneficiaries', 'partners', 'workers', 'irrigations',
      'cloud_periods', 'diesel_movements', 'payment_methods', 'cashboxes',
      'cashbox_transfers', 'payments', 'expenses', 'expense_categories', 'worker_transactions',
      'partner_transactions', 'journal_entries', 'journal_lines', 'accounts',
      'queue_entries', 'booking_requests', 'irrigation_sessions',
      'beneficiary_manual_debts', 'general_accounts',
      'general_account_transactions', 'accountant_reconciliation_months',
      'period_closures', 'cash_reconciliations', 'downtime_records', 'smart_queue_dispatch_history',
    ];
    for (final table in syncTables) {
      final tableInfo = await d.rawQuery('PRAGMA table_info($table)');
      if (tableInfo.isEmpty || !tableInfo.any((row) => row['name'] == 'id')) {
        continue;
      }
      await d.execute('DROP TRIGGER IF EXISTS sync_${table}_insert');
      await d.execute('DROP TRIGGER IF EXISTS sync_${table}_update');
      await d.execute('DROP TRIGGER IF EXISTS sync_${table}_delete');
      await d.execute('''CREATE TRIGGER IF NOT EXISTS sync_${table}_insert
        AFTER INSERT ON $table BEGIN
          INSERT OR REPLACE INTO sync_change_log(table_name,record_id,operation)
          VALUES('$table',NEW.id,CASE
            WHEN EXISTS (SELECT 1 FROM sync_change_log WHERE table_name='$table' AND record_id=NEW.id AND operation='create') THEN 'create'
            WHEN EXISTS (SELECT 1 FROM sync_change_log WHERE table_name='$table' AND record_id=NEW.id AND operation='noop') THEN 'create'
            WHEN EXISTS (SELECT 1 FROM sync_change_log WHERE table_name='$table' AND record_id=NEW.id) THEN 'update'
            ELSE 'create' END);
        END''');
      await d.execute('''CREATE TRIGGER IF NOT EXISTS sync_${table}_update
        AFTER UPDATE ON $table BEGIN
          INSERT OR REPLACE INTO sync_change_log(table_name,record_id,operation)
          VALUES('$table',NEW.id,CASE
            WHEN EXISTS (SELECT 1 FROM sync_change_log WHERE table_name='$table' AND record_id=NEW.id AND operation='create') THEN 'create'
            ELSE 'update' END);
        END''');
      await d.execute('''CREATE TRIGGER IF NOT EXISTS sync_${table}_delete
        AFTER DELETE ON $table BEGIN
          INSERT OR REPLACE INTO sync_change_log(table_name,record_id,operation)
          VALUES('$table',OLD.id,CASE
            WHEN EXISTS (SELECT 1 FROM sync_change_log WHERE table_name='$table' AND record_id=OLD.id AND operation='create') THEN 'noop'
            ELSE 'delete' END);
        END''');
    }
  }

  Future<void> _seed(Database d) async {
    final now = AppClock.now().toIso8601String();
    if ((await d.query('stations')).isEmpty) {
      await d.insert('stations', {
        'id': 1,
        'name': 'محطة ساقية',
        'address': '',
        'phone': '',
        'active': 1,
        'created_at': now,
        'updated_at': now,
      });
    }
    if ((await d.query('pumps')).isEmpty) {
      await d.insert('pumps', {
        'id': 1,
        'station_id': 1,
        'name': 'المضخة الرئيسية',
        'system_type': 'diesel',
        'active': 1,
      });
    }
    if ((await d.query('accounts')).isEmpty) {
      final accounts = [
        ['1000', 'الصندوق', 'asset'],
        ['1100', 'البنك والتحويلات', 'asset'],
        ['1200', 'ذمم المستفيدين', 'asset'],
        ['1300', 'مخزون الديزل', 'asset'],
        ['1400', 'سلف الديزل', 'asset'],
        ['2100', 'مستحقات العمال', 'liability'],
        ['2200', 'مستحقات الشركاء', 'liability'],
        ['4000', 'إيرادات السقي', 'revenue'],
        ['4010', 'إيرادات الديزل', 'revenue'],
        ['5000', 'مصروف العمال', 'expense'],
        ['5010', 'مصروف الوقود', 'expense'],
        ['5020', 'مصروف الزيت', 'expense'],
        ['5030', 'مصروف الصيانة', 'expense'],
        ['3000', 'الأرصدة الافتتاحية', 'equity'],
        ['3100', 'الأرصدة المرحلة', 'equity'],
        ['3990', 'الفروقات والتصحيحات', 'equity'],
        ['1120', 'المحافظ الإلكترونية', 'asset'],
        ['3200', 'حصص الشركاء من الأرباح', 'equity'],
        ['3300', 'الأرباح المبقاة', 'equity'],
      ];
      for (var i = 0; i < accounts.length; i++) {
        await d.insert('accounts', {
          'id': i + 1,
          'code': accounts[i][0],
          'name': accounts[i][1],
          'type': accounts[i][2],
        });
      }
    }
    if ((await d.query('cashboxes')).isEmpty) {
      await d.insert('cashboxes', {
        'id': 1,
        'station_id': 1,
        'name': 'الصندوق الرئيسي',
        'opening_balance': 0,
        'current_balance': 0,
        'currency': 'YER',
        'ledger_account_code': '1000',
        'active': 1,
      });
    }
    if ((await d.query('payment_methods')).isEmpty) {
      await d.insert('payment_methods', {
        'id': 1,
        'station_id': 1,
        'name': 'نقدي',
        'type': 'cash',
        'cashbox_id': 1,
        'ledger_account_code': '1000',
        'active': 1,
      });
    }
    await d.rawUpdate(
      "UPDATE payment_methods SET ledger_account_code=CASE type WHEN 'cash' THEN '1000' WHEN 'bank_transfer' THEN '1100' WHEN 'wallet' THEN '1120' ELSE COALESCE(ledger_account_code,'1000') END WHERE ledger_account_code IS NULL",
    );
    final defaults = {
      'station_name': 'محطة ساقية',
      'pump_name': 'المضخة الأولى',
      'selected_pump_id': '1',
      'address': '',
      'phone': '',
      'currency': 'ريال يمني',
      'timezone': 'Asia/Aden',
      'week_start': 'saturday',
      'financial_year_start': '01-01',
      'app_name': 'منظومة',
      'system_type': 'diesel',
      'queue_type': 'circular',
      'time_source': 'device',
      'server_url': '',
      'min_wait_days': '3',
      'manager_override_required': 'true',
      'absence_policy': 'keep_order',
      'allow_midnight_crossing': 'true',
      'diesel_warning_percent': '20',
      'diesel_warning_snoozed_until': '',
      'diesel_tank_capacity_liters': '0',
      'diesel_snooze_minutes': '10',
      'pdf_rows': '30',
      'solar_operating_sunrise': '05:00',
      'solar_operating_sunset': '18:30',
      'solar_hourly_rate': '0',
      'diesel_hourly_water_rate': '0',
      'diesel_liters_per_hour': '0',
      'diesel_price_per_liter': '0',
      'third_type_hourly_rate': '0',
      'hybrid_diesel_hourly_rate': '0',
      'rounding': 'nearest',
      'partial_hour': 'true',
      'diesel_delivery_financial_credit': 'false',
      'sound_notifications': 'true',
      'popup_notifications': 'true',
      'reduced_motion': 'false',
      'notification_appointment_title': 'موعد السقي',
      'notification_appointment_body': 'تم تحديد موعد السقي: {date}',
      'notification_payment_title': 'تسجيل دفعة',
      'notification_payment_body': 'تم تسجيل دفعة بمبلغ {amount} ريال',
      'notification_balance_title': 'تحديث الرصيد',
      'notification_balance_body': 'الرصيد الحالي: {balance}',
    };
    for (final e in defaults.entries) {
      await d.insert('settings', {
        'key': e.key,
        'value': e.value,
        'updated_at': now,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      await d.insert('station_settings', {
        'station_id': 1,
        'key': e.key,
        'value': e.value,
        'updated_at': now,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    }
    if ((await d.query('app_users')).isEmpty) {
      await d.insert('app_users', {
        'id': 1,
        'station_id': 1,
        'name': 'مدير النظام',
        'phone': '',
        'username': 'admin',
        'password_hash':
            '240be518fabd2724ddb6f04eeb1da5967448d7e831c08c8fa822809f74c720a9',
        'role': 'manager',
        'active': 1,
        'created_at': now,
      });
    }
  }

  /// Unified query API: accepts either raw SELECT/CTE SQL or a table name with
  /// sqflite-style filters. This keeps the UI/repository layer on one contract.
  Future<List<Map<String, Object?>>> query(
    String source, {
    List<Object?> args = const [],
    List<String>? columns,
    String? where,
    List<Object?>? whereArgs,
    String? orderBy,
    int? limit,
    int? offset,
  }) async {
    // \b بدل المسافة الحرفية: الاستعلامات متعددة الأسطر تبدأ بـ SELECT ثم سطر جديد.
    if (RegExp(r'^\s*(select|with|pragma)\b', caseSensitive: false)
        .hasMatch(source)) {
      return (await db).rawQuery(source, args);
    }
    return (await db).query(
      source,
      columns: columns,
      where: where,
      whereArgs: whereArgs,
      orderBy: orderBy,
      limit: limit,
      offset: offset,
    );
  }

  Future<List<Map<String, Object?>>> rawQuery(
    String sql, [
    List<Object?>? args,
  ]) async => (await db).rawQuery(sql, args);

  Future<int> insert(
    String table,
    Map<String, Object?> values, {
    ConflictAlgorithm? conflictAlgorithm,
  }) async => transaction(
    (tx) => tx.insert(table, values, conflictAlgorithm: conflictAlgorithm),
  );

  Future<int> update(
    String table,
    Map<String, Object?> values,
    String where,
    List<Object?> args,
  ) async => transaction(
    (tx) => tx.update(table, values, where: where, whereArgs: args),
  );

  Future<int> delete(String table, String where, List<Object?> args) async =>
      transaction((tx) => tx.delete(table, where: where, whereArgs: args));

  /// Clears a backup marker only when both the first-dirty timestamp and
  /// the latest-mutation revision still match the values captured for upload.
  /// The revision changes on every business edit without postponing the
  /// three-hour window, so edits during snapshot/upload cannot be lost.
  Future<bool> clearBackupDirtyIfUnchanged(
    String capturedUtc, {
    String? capturedRevisionUtc,
  }) async {
    final database = await db;
    return database.transaction((tx) async {
      final rows = await tx.query(
        'settings',
        columns: ['value'],
        where: 'key=?',
        whereArgs: ['backup_dirty_since_utc'],
        limit: 1,
      );
      if (rows.isEmpty || rows.first['value'] != capturedUtc) return false;
      if (capturedRevisionUtc != null) {
        final revisions = await tx.query(
          'settings',
          columns: ['value'],
          where: 'key=?',
          whereArgs: ['backup_dirty_revision_utc'],
          limit: 1,
        );
        if (revisions.isEmpty || revisions.first['value'] != capturedRevisionUtc) {
          return false;
        }
      }
      await tx.delete(
        'settings',
        where: 'key=? AND value=?',
        whereArgs: ['backup_dirty_since_utc', capturedUtc],
      );
      if (capturedRevisionUtc != null) {
        await tx.delete(
          'settings',
          where: 'key=? AND value=?',
          whereArgs: ['backup_dirty_revision_utc', capturedRevisionUtc],
        );
      }
      return true;
    });
  }

  /// The central destination has its own revision so a personal Drive success
  /// can never clear central work, or vice versa.
  Future<bool> clearCentralBackupDirtyIfUnchanged(
    String capturedUtc, {
    String? capturedRevisionUtc,
  }) async {
    final database = await db;
    return database.transaction((tx) async {
      final rows = await tx.query(
        'settings',
        columns: ['value'],
        where: 'key=?',
        whereArgs: ['central_backup_dirty_since_utc'],
        limit: 1,
      );
      if (rows.isEmpty || rows.first['value'] != capturedUtc) return false;
      if (capturedRevisionUtc != null) {
        final revisions = await tx.query(
          'settings',
          columns: ['value'],
          where: 'key=?',
          whereArgs: ['central_backup_revision_utc'],
          limit: 1,
        );
        if (revisions.isEmpty || revisions.first['value'] != capturedRevisionUtc) {
          return false;
        }
      }
      await tx.delete(
        'settings',
        where: 'key=? AND value=?',
        whereArgs: ['central_backup_dirty_since_utc', capturedUtc],
      );
      if (capturedRevisionUtc != null) {
        await tx.delete(
          'settings',
          where: 'key=? AND value=?',
          whereArgs: ['central_backup_revision_utc', capturedRevisionUtc],
        );
      }
      return true;
    });
  }

  /// Saves domain mutations and their Outbox events in one SQLite transaction.
  Future<T> transaction<T>(
    Future<T> Function(Transaction tx) action, {
    bool captureSync = true,
    Set<String>? captureSyncTables,
    Map<String, Set<int>>? captureSyncRecordIds,
  }) async {
    final database = await db;
    var irrigationChanged = false;
    var backupBecameDirty = false;
    final committed = await database.transaction((tx) async {
      await tx.delete('sync_change_log');
      final result = await action(tx);
      final changedRows = await tx.rawQuery("""
        SELECT 1 FROM sync_change_log
        WHERE operation!='noop'
          AND table_name NOT IN ('sync_queue','sync_change_log','sync_entity_versions',
            'sync_global_identities','audit_logs','backup_records')
        LIMIT 1
      """);
      // A business-data change starts a persistent backup-dirty window. Keep
      // the first timestamp until a verified cloud upload clears it, so
      // repeated edits do not postpone the three-hour backup indefinitely.
      if (changedRows.isNotEmpty) {
        final dirty = await tx.query(
          'settings',
          columns: ['value'],
          where: 'key=?',
          whereArgs: ['backup_dirty_since_utc'],
          limit: 1,
        );
        final changedAt = DateTime.now().toUtc().toIso8601String();
        if (dirty.isEmpty) {
          backupBecameDirty = true;
          await tx.insert('settings', {
            'key': 'backup_dirty_since_utc',
            'value': changedAt,
            'updated_at': changedAt,
          }, conflictAlgorithm: ConflictAlgorithm.ignore);
        }
        // Keep a separate pending marker for the central destination. A
        // successful personal Drive upload must not clear the central queue.
        final centralDirty = await tx.query(
          'settings',
          columns: ['value'],
          where: 'key=?',
          whereArgs: ['central_backup_dirty_since_utc'],
          limit: 1,
        );
        if (centralDirty.isEmpty) {
          await tx.insert('settings', {
            'key': 'central_backup_dirty_since_utc',
            'value': changedAt,
            'updated_at': changedAt,
          }, conflictAlgorithm: ConflictAlgorithm.ignore);
        }

        // Revisions advance on EVERY business mutation while first-dirty
        // timestamps remain stable. This closes the race where an edit during
        // upload used to be cleared together with the older snapshot.
        await tx.insert('settings', {
          'key': 'backup_dirty_revision_utc',
          'value': changedAt,
          'updated_at': changedAt,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
        await tx.insert('settings', {
          'key': 'central_backup_revision_utc',
          'value': changedAt,
          'updated_at': changedAt,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      }
      irrigationChanged = (await tx.rawQuery(
        "SELECT 1 FROM sync_change_log WHERE table_name='irrigations' AND operation!='noop' LIMIT 1",
      )).isNotEmpty;
      if (!captureSync) {
        await tx.delete('sync_change_log');
        return result;
      }
      final allChanges = await tx.query('sync_change_log', orderBy: 'rowid');
      final changes = captureSyncTables == null
          ? allChanges
          : allChanges
                .where((change) => captureSyncTables.contains('${change['table_name']}'))
                .toList();
      // Keep stable identities for derived rows too, even when their mutations
      // are intentionally excluded from Outbox. The server can then publish
      // those rows back as projections and the originating device updates its
      // existing local rows instead of creating duplicates.
      for (final change in allChanges) {
        if ('${change['operation']}' == 'noop') continue;
        await GlobalIdentity.ensureRecord(
          tx,
          '${change['table_name']}',
          (change['record_id'] as num).toInt(),
        );
      }
      final now = DateTime.now().toUtc().toIso8601String();
      for (final change in changes) {
        final table = '${change['table_name']}';
        final recordId = (change['record_id'] as num).toInt();
        final operation = '${change['operation']}';
        if (operation == 'noop') continue;
        if (captureSyncRecordIds?.containsKey(table) == true &&
            !captureSyncRecordIds![table]!.contains(recordId)) { continue; }

        await GlobalIdentity.ensureRecord(tx, table, recordId);
        Map<String, Object?> rawPayload = {'id': recordId};
        if (operation != 'delete') {
          final rows = await tx.query(
            table,
            where: 'id=?',
            whereArgs: [recordId],
            limit: 1,
          );
          if (rows.isEmpty) continue;
          rawPayload = Map<String, Object?>.from(rows.first);
        }
        var payload = await GlobalIdentity.decoratePayload(
          tx,
          table,
          rawPayload,
          recordId,
        );
        if (((operation == 'create' && (table == 'irrigations' || table == 'payments')) ||
             ((table == 'irrigations' || table == 'payments') && captureSyncTables?.contains(table) == true)) ||
            (captureSyncTables?.contains(table) == true &&
             BusinessSyncPayload.additionalCommands.contains(table)) ||
            (table == 'smart_queue_dispatch_history' && operation != 'delete')) {
          payload = await BusinessSyncPayload(tx).prepare(table, recordId, payload,
            changes: allChanges);
        }
        if (operation == 'delete') {
          await tx.update(
            'sync_global_identities',
            {'retired_at': now},
            where: 'table_name=? AND local_id=?',
            whereArgs: [table, recordId],
          );
        }

        final key = '$table:${payload['_global_id']}';
        final versionRows = await tx.query(
          'sync_entity_versions',
          columns: ['server_version'],
          where: 'entity_type=? AND entity_key=?',
          whereArgs: [table, key],
          limit: 1,
        );
        final serverVersion = versionRows.isEmpty
            ? 0
            : (versionRows.first['server_version'] as num).toInt();
        final pendingRows = await tx.rawQuery(
          "SELECT COUNT(*) AS n FROM sync_queue WHERE table_name=? AND record_id=? AND status IN ('pending','sending')",
          [table, recordId],
        );
        final pendingCount = (pendingRows.first['n'] as num?)?.toInt() ?? 0;
        await tx.insert('sync_queue', {
          'operation': operation,
          'table_name': table,
          'record_id': recordId,
          'payload': jsonEncode(payload),
          'event_id': const Uuid().v4(),
          'base_version': serverVersion + pendingCount,
          'status': 'pending',
          'attempts': 0,
          'created_at': now,
          'updated_at': now,
        });
      }
      await tx.delete('sync_change_log');
      return result;
    });
    // Publish only after COMMIT, never for reads or rolled-back writes.
    if (irrigationChanged) {
      _irrigationChanges.add(null);
    }
    // Schedule the first pending change exactly three hours later. The durable
    // SQLite marker remains the queue if WorkManager or the network is absent;
    // a periodic worker is also registered as a safety net on app startup.
    if (backupBecameDirty && !kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      try {
        await Workmanager().registerOneOffTask(
          'saqia-personal-drive-backup-every-3h',
          'saqia.automatic_personal_drive_backup',
          initialDelay: const Duration(hours: 3),
          constraints: Constraints(networkType: NetworkType.connected),
          existingWorkPolicy: ExistingWorkPolicy.keep,
          backoffPolicy: BackoffPolicy.exponential,
          backoffPolicyDelay: const Duration(minutes: 1),
        );
      } catch (_) {
        // Keep the SQLite queue intact; the periodic schedule retries later.
      }
    }
    return committed;
  }
  Future<void> close() async {
    final alreadyClosing = _closing;
    if (alreadyClosing != null) {
      await alreadyClosing;
      return;
    }
    final opening = _opening;
    if (opening != null) {
      try { await opening; } catch (_) {}
    }
    final d = _db;
    _db = null;
    if (d == null || !d.isOpen) return;

    final closing = d.close();
    _closing = closing;
    try {
      await closing;
    } finally {
      if (identical(_closing, closing)) _closing = null;
    }
  }

  Future<void> auditTx(
    Transaction tx, {
    int? userId,
    required String operation,
    required String table,
    int? recordId,
    Object? oldValues,
    Object? newValues,
    String? reason,
  }) async {
    await tx.insert('audit_logs', {
      'user_id': userId,
      'operation': operation,
      'table_name': table,
      'record_id': recordId,
      'old_values': oldValues == null ? null : jsonEncode(oldValues),
      'new_values': newValues == null ? null : jsonEncode(newValues),
      'reason': reason,
      'created_at': AppClock.now().toIso8601String(),
    });
  }

  Future<void> audit({
    int? userId,
    required String operation,
    required String table,
    int? recordId,
    Object? oldValues,
    Object? newValues,
    String? reason,
  }) async {
    await insert('audit_logs', {
      'user_id': userId,
      'operation': operation,
      'table_name': table,
      'record_id': recordId,
      'old_values': oldValues == null ? null : jsonEncode(oldValues),
      'new_values': newValues == null ? null : jsonEncode(newValues),
      'reason': reason,
      'created_at': AppClock.now().toIso8601String(),
    });
  }
}
