import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:saqia_station/data/local/database.dart';
import 'package:saqia_station/data/local/global_identity.dart';
import 'package:saqia_station/services/sync_inbox_applier.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase database;
  late Directory directory;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    directory = await Directory.systemTemp.createTemp('sync_inbox_applier_');
    await databaseFactory.setDatabasesPath(directory.path);
    await databaseFactory.deleteDatabase(
      '${await databaseFactory.getDatabasesPath()}/saqia_station_v2.db',
    );
    database = AppDatabase.instance;
    await database.db;
  });

  tearDownAll(() async {
    await database.close();
    await directory.delete(recursive: true);
  });

  setUp(() async {
    await database.delete('sync_queue', '1=1', const []);
    await database.delete('sync_inbox', '1=1', const []);
  });

  Map<String, dynamic> event({
    required String table,
    required String id,
    required String operation,
    required Map<String, dynamic> payload,
    required int version,
  }) => {
    'event_id': '11111111-1111-4111-8111-111111111111',
    'entity_type': table,
    'entity_key': '$table:$id',
    'operation': operation,
    'server_version': version,
    'payload': {'_global_id': id, ...payload},
  };

  test('applies a remote party and its dependent booking using global FK refs without outbox echo', () async {
    const beneficiaryGlobalId = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
    const bookingGlobalId = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';
    final now = DateTime.now().toUtc().toIso8601String();

    await database.transaction((tx) async {
      final party = event(
        table: 'beneficiaries',
        id: beneficiaryGlobalId,
        operation: 'create',
        version: 1,
        payload: {
          'id': 9001,
          'station_id': 77,
          'name': 'INBOX-REMOTE-BENEFICIARY',
          'status': 'active',
          'created_at': now,
          'updated_at': now,
        },
      );
      expect(await SyncInboxApplier.apply(tx, party), InboxApplyResult.applied);

      final booking = event(
        table: 'booking_requests',
        id: bookingGlobalId,
        operation: 'create',
        version: 1,
        payload: {
          'id': 8001,
          'beneficiary_id': 9001,
          'created_at': now,
          'status': 'pending',
          '_global_refs': {
            'beneficiary_id': {
              'table': 'beneficiaries',
              'global_id': beneficiaryGlobalId,
            },
          },
        },
      );
      expect(await SyncInboxApplier.apply(tx, booking), InboxApplyResult.applied);
    }, captureSync: false);

    final beneficiary = (await database.query(
      'beneficiaries',
      where: 'name=?',
      whereArgs: ['INBOX-REMOTE-BENEFICIARY'],
      limit: 1,
    )).single;
    final booking = (await database.query(
      'booking_requests',
      where: 'status=?',
      whereArgs: ['pending'],
      orderBy: 'id DESC',
      limit: 1,
    )).single;

    expect(booking['beneficiary_id'], beneficiary['id']);
    expect(beneficiary['station_id'], isNot(77));
    expect(await database.query('sync_queue'), isEmpty);
    expect(await database.query(
      'sync_global_identities',
      where: 'table_name=? AND global_id=?',
      whereArgs: ['booking_requests', bookingGlobalId],
    ), hasLength(1));
  });

  test('server projection updates the origin derived row and supersedes its legacy outbox event', () async {
    final now = DateTime.now().toUtc().toIso8601String();
    const start = '2099-08-01T08:00:00.000';
    const originalEnd = '2099-08-01T08:10:00.000';
    const projectedEnd = '2099-08-01T08:30:00.000';
    late int irrigationId;
    late int cloudPeriodId;
    late String irrigationGlobalId;
    late String cloudGlobalId;

    await database.transaction((tx) async {
      final beneficiaryId = await tx.insert('beneficiaries', {
        'name': 'INBOX-PROJECTION-BENEFICIARY',
        'status': 'active',
        'created_at': now,
        'updated_at': now,
      });
      await GlobalIdentity.ensureRecord(tx, 'beneficiaries', beneficiaryId);
      irrigationId = await tx.insert('irrigations', {
        'station_id': 1,
        'pump_id': 1,
        'beneficiary_id': beneficiaryId,
        'party_type': 'beneficiary',
        'date': start.substring(0, 10),
        'start_datetime': start,
        'end_datetime': '2099-08-01T09:00:00.000',
        'minutes': 60,
        'system_type': 'solar',
        'chargeable_minutes': 60,
        'total_amount': 1000,
        'status': 'posted',
        'created_at': now,
        'updated_at': now,
      });
      await GlobalIdentity.ensureRecord(tx, 'irrigations', irrigationId);
      irrigationGlobalId = (await tx.rawQuery(
        'SELECT global_id FROM sync_global_identities WHERE table_name=? AND local_id=?',
        ['irrigations', irrigationId],
      )).single['global_id'] as String;
    }, captureSync: false);

    cloudPeriodId = await database.insert('cloud_periods', {
      'irrigation_id': irrigationId,
      'start_datetime': start,
      'end_datetime': originalEnd,
      'minutes': 10,
      'created_at': now,
    });
    cloudGlobalId = (await database.query(
      'SELECT global_id FROM sync_global_identities WHERE table_name=? AND local_id=?',
      args: ['cloud_periods', cloudPeriodId],
    )).single['global_id'] as String;
    expect(
      await database.query(
        'sync_queue',
        where: 'table_name=? AND record_id=?',
        whereArgs: ['cloud_periods', cloudPeriodId],
      ),
      hasLength(1),
    );

    final projection = event(
      table: 'cloud_periods',
      id: cloudGlobalId,
      operation: 'update',
      version: 1,
      payload: {
        'irrigation_id': irrigationId,
        'start_datetime': start,
        'end_datetime': projectedEnd,
        'minutes': 30,
        'created_at': now,
        '_global_refs': {
          'irrigation_id': {
            'table': 'irrigations',
            'global_id': irrigationGlobalId,
          },
        },
      },
    )..['source_device'] = '__server_projection__';

    // A previously rejected child must remain auditable, and a bad incoming
    // projection must roll back the attempted resolution as well as the row.
    await database.update('sync_queue', {'status': 'failed', 'last_error': 'old failure'},
      'table_name=? AND record_id=?', ['cloud_periods', cloudPeriodId]);
    final invalid = Map<String, dynamic>.from(projection);
    invalid['payload'] = {...projection['payload'] as Map, 'unknown_column': 1};
    await expectLater(database.transaction(
      (tx) => SyncInboxApplier.apply(tx, invalid), captureSync: false),
      throwsA(isA<StateError>()));
    expect((await database.query('sync_queue',
      where: 'table_name=? AND record_id=?',
      whereArgs: ['cloud_periods', cloudPeriodId])).single['status'], 'failed');

    final result = await database.transaction(
      (tx) => SyncInboxApplier.apply(tx, projection),
      captureSync: false,
    );
    expect(result, InboxApplyResult.applied);
    final rows = await database.query(
      'cloud_periods',
      where: 'id=?',
      whereArgs: [cloudPeriodId],
    );
    expect(rows, hasLength(1));
    expect(rows.single['end_datetime'], projectedEnd);
    expect(rows.single['minutes'], 30);
    final retained = await database.query('sync_queue',
      where: 'table_name=? AND record_id=?',
      whereArgs: ['cloud_periods', cloudPeriodId]);
    expect(retained, hasLength(1));
    expect(retained.single['status'], 'resolved');
    expect(retained.single['last_error'], contains(projection['event_id']));
    expect(retained.single['payload'], contains(originalEnd));
  });

  test('applies station-owned irrigation session lifecycle and rejects reopening a completed session', () async {
    final now = DateTime.now().toUtc().toIso8601String();
    final beneficiaryId = await database.transaction((tx) async {
      final id = await tx.insert('beneficiaries', {
        'name': 'INBOX-SESSION-BENEFICIARY',
        'status': 'active',
        'created_at': now,
        'updated_at': now,
      });
      await GlobalIdentity.ensureRecord(tx, 'beneficiaries', id);
      return id;
    }, captureSync: false);
    final pump = (await database.query('pumps', where: 'id=?', whereArgs: [1], limit: 1)).single;
    final beneficiaryIdentity = (await database.query(
      'sync_global_identities',
      columns: ['global_id'],
      where: 'table_name=? AND local_id=?',
      whereArgs: ['beneficiaries', beneficiaryId],
      limit: 1,
    )).single['global_id'] as String;
    final pumpIdentity = (await database.query(
      'sync_global_identities',
      columns: ['global_id'],
      where: 'table_name=? AND local_id=?',
      whereArgs: ['pumps', pump['id']],
      limit: 1,
    )).single['global_id'] as String;
    const sessionId = 'abababab-1111-4111-8111-111111111111';
    const started = '2026-11-08T08:00:00.000';
    const ended = '2026-11-08T09:00:00.000';

    final created = await database.transaction(
      (tx) => SyncInboxApplier.apply(
        tx,
        event(
          table: 'irrigation_sessions',
          id: sessionId,
          operation: 'create',
          version: 1,
          payload: {
            'beneficiary_id': beneficiaryId,
            'pump_id': pump['id'],
            'actual_start': started,
            'timer_started_at': started,
            'status': 'running',
            '_global_refs': {
              'beneficiary_id': {'table': 'beneficiaries', 'global_id': beneficiaryIdentity},
              'pump_id': {'table': 'pumps', 'global_id': pumpIdentity},
            },
          },
        ),
      ),
      captureSync: false,
    );
    expect(created, InboxApplyResult.applied);
    await database.insert('sync_entity_versions', {
      'entity_type': 'irrigation_sessions',
      'entity_key': 'irrigation_sessions:$sessionId',
      'server_version': 1,
      'updated_at': now,
    });

    final localSession = (await database.query(
      'irrigation_sessions',
      where: 'status=?',
      whereArgs: ['running'],
      orderBy: 'id DESC',
      limit: 1,
    )).single;
    await database.transaction((tx) async {
      await tx.insert('irrigations', {
        'station_id': 1,
        'pump_id': pump['id'],
        'beneficiary_id': beneficiaryId,
        'party_type': 'beneficiary',
        'session_id': localSession['id'],
        'date': started.substring(0, 10),
        'start_datetime': started,
        'end_datetime': ended,
        'minutes': 60,
        'system_type': 'diesel',
        'chargeable_minutes': 60,
        'total_amount': 100,
        'status': 'posted',
        'created_at': now,
        'updated_at': now,
      });
    }, captureSync: false);

    final finished = await database.transaction(
      (tx) => SyncInboxApplier.apply(
        tx,
        event(
          table: 'irrigation_sessions',
          id: sessionId,
          operation: 'update',
          version: 2,
          payload: {
            'status': 'completed',
            'actual_end': ended,
            'timer_stopped_at': ended,
            'beneficiary_id': beneficiaryId,
            'pump_id': pump['id'],
            '_global_refs': {
              'beneficiary_id': {'table': 'beneficiaries', 'global_id': beneficiaryIdentity},
              'pump_id': {'table': 'pumps', 'global_id': pumpIdentity},
            },
          },
        ),
      ),
      captureSync: false,
    );
    expect(finished, InboxApplyResult.applied);
    await database.update('sync_entity_versions', {'server_version': 2}, 'entity_type=? AND entity_key=?', ['irrigation_sessions', 'irrigation_sessions:$sessionId']);
    expect((await database.query(
      'irrigation_sessions',
      where: 'id=?',
      whereArgs: [localSession['id']],
      limit: 1,
    )).single['status'], 'completed');

    await expectLater(
      database.transaction(
        (tx) => SyncInboxApplier.apply(
          tx,
          event(
            table: 'irrigation_sessions',
            id: sessionId,
            operation: 'update',
            version: 3,
            payload: {
              'status': 'running',
              'beneficiary_id': beneficiaryId,
              'pump_id': pump['id'],
              '_global_refs': {
                'beneficiary_id': {'table': 'beneficiaries', 'global_id': beneficiaryIdentity},
                'pump_id': {'table': 'pumps', 'global_id': pumpIdentity},
              },
            },
          ),
        ),
        captureSync: false,
      ),
      throwsA(isA<StateError>()),
    );
    expect(await database.query('sync_queue'), isEmpty);
  });

  test('does not overwrite a locally edited record with an unacknowledged outbox event', () async {
    final now = DateTime.now().toUtc().toIso8601String();
    final localId = await database.insert('beneficiaries', {
      'name': 'INBOX-LOCAL-PENDING',
      'status': 'active',
      'created_at': now,
      'updated_at': now,
    });
    final identity = (await database.query(
      'sync_global_identities',
      columns: ['global_id'],
      where: 'table_name=? AND local_id=?',
      whereArgs: ['beneficiaries', localId],
    )).single['global_id'] as String;

    final result = await database.transaction(
      (tx) => SyncInboxApplier.apply(
        tx,
        event(
          table: 'beneficiaries',
          id: identity,
          operation: 'update',
          version: 1,
          payload: {'name': 'REMOTE-OVERWRITE', 'status': 'active'},
        ),
      ),
      captureSync: false,
    );

    expect(result, InboxApplyResult.conflict);
    final row = (await database.query(
      'beneficiaries',
      where: 'id=?',
      whereArgs: [localId],
    )).single;
    expect(row['name'], 'INBOX-LOCAL-PENDING');
  });

  test('rejects invalid non-positive amounts in incoming financial records', () async {
    const paymentGlobalId = 'abababab-abab-4bab-8bab-abababababab';
    await expectLater(
      database.transaction(
        (tx) => SyncInboxApplier.apply(
          tx,
          event(
            table: 'payments',
            id: paymentGlobalId,
            operation: 'create',
            version: 1,
            payload: {'amount': -25},
          ),
        ),
        captureSync: false,
      ),
      throwsA(isA<StateError>()),
    );
    expect(
      await database.query(
        'payments',
        where: 'amount=?',
        whereArgs: [-25],
      ),
      isEmpty,
    );
  });

  test('financial ledger records cannot be deleted by remote tombstones', () async {
    const paymentGlobalId = 'cccccccc-cccc-4ccc-8ccc-cccccccccccc';
    final result = await database.transaction(
      (tx) => SyncInboxApplier.apply(
        tx,
        event(
          table: 'payments',
          id: paymentGlobalId,
          operation: 'delete',
          version: 1,
          payload: const {},
        ),
      ),
      captureSync: false,
    );
    expect(result, InboxApplyResult.conflict);
  });

  test('balanced remote journal lines promote the entry to posted', () async {
    const journalGlobalId = 'eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee';
    const debitLineGlobalId = 'ffffffff-ffff-4fff-8fff-ffffffffffff';
    const creditLineGlobalId = '99999999-9999-4999-8999-999999999999';
    final now = DateTime.now().toUtc().toIso8601String();

    final accounts = await database.query(
      'accounts',
      columns: ['id'],
      orderBy: 'id',
      limit: 2,
    );
    expect(accounts, hasLength(2));
    final accountRefs = <Map<String, String>>[];
    for (final account in accounts) {
      final identity = (await database.query(
        'sync_global_identities',
        columns: ['global_id'],
        where: 'table_name=? AND local_id=?',
        whereArgs: ['accounts', account['id']],
        limit: 1,
      )).single;
      accountRefs.add({
        'table': 'accounts',
        'global_id': identity['global_id'] as String,
      });
    }

    await database.transaction((tx) async {
      await SyncInboxApplier.apply(
        tx,
        event(
          table: 'journal_entries',
          id: journalGlobalId,
          operation: 'create',
          version: 1,
          payload: {
            'date': now,
            'description': 'INBOX-BALANCED-JOURNAL',
            'status': 'posted',
            'created_at': now,
          },
        ),
      );
      await SyncInboxApplier.apply(
        tx,
        event(
          table: 'journal_lines',
          id: debitLineGlobalId,
          operation: 'create',
          version: 1,
          payload: {
            'journal_entry_id': 7001,
            'account_id': accounts[0]['id'],
            'debit': 250,
            'credit': 0,
            '_global_refs': {
              'journal_entry_id': {
                'table': 'journal_entries',
                'global_id': journalGlobalId,
              },
              'account_id': accountRefs[0],
            },
          },
        ),
      );
      await SyncInboxApplier.apply(
        tx,
        event(
          table: 'journal_lines',
          id: creditLineGlobalId,
          operation: 'create',
          version: 1,
          payload: {
            'journal_entry_id': 7001,
            'account_id': accounts[1]['id'],
            'debit': 0,
            'credit': 250,
            '_global_refs': {
              'journal_entry_id': {
                'table': 'journal_entries',
                'global_id': journalGlobalId,
              },
              'account_id': accountRefs[1],
            },
          },
        ),
      );
    }, captureSync: false);

    final journal = (await database.query(
      'journal_entries',
      where: 'description=?',
      whereArgs: ['INBOX-BALANCED-JOURNAL'],
      limit: 1,
    )).single;
    expect(journal['status'], 'posted');
    expect(await database.query('sync_queue'), isEmpty);
  });

  test('projected party and journal rows resolve irrigation and transaction reference IDs globally', () async {
    final now = DateTime.now().toUtc().toIso8601String();
    late int beneficiaryId;
    late int workerId;
    late int partnerId;
    late int irrigationId;
    late int workerTransactionId;
    late int partnerTransactionId;
    late int workerJournalId;
    late int partnerJournalId;
    final ids = <String, String>{};

    await database.transaction((tx) async {
      beneficiaryId = await tx.insert('beneficiaries', {
        'name': 'INBOX-POLYMORPHIC-BENEFICIARY',
        'status': 'active',
        'created_at': now,
        'updated_at': now,
      });
      workerId = await tx.insert('workers', {
        'name': 'INBOX-POLYMORPHIC-WORKER',
        'pay_type': 'hourly',
        'hourly_rate': 100,
        'active': 1,
      });
      partnerId = await tx.insert('partners', {
        'name': 'INBOX-POLYMORPHIC-PARTNER',
        'ownership_mode': 'shares',
        'shares_count': 1,
        'active': 1,
      });
      irrigationId = await tx.insert('irrigations', {
        'station_id': 1,
        'pump_id': 1,
        'beneficiary_id': beneficiaryId,
        'party_type': 'beneficiary',
        'date': now.substring(0, 10),
        'start_datetime': now,
        'end_datetime': DateTime.parse(now).add(const Duration(hours: 1)).toIso8601String(),
        'minutes': 60,
        'system_type': 'solar',
        'chargeable_minutes': 60,
        'total_amount': 1000,
        'status': 'posted',
        'created_at': now,
        'updated_at': now,
      });
      workerTransactionId = await tx.insert('worker_transactions', {
        'worker_id': workerId,
        'date': now,
        'type': 'irrigation',
        'hours': 1,
        'rate_snapshot': 100,
        'percentage_snapshot': 0,
        'amount': 100,
        'reference_type': 'irrigation',
        'reference_id': irrigationId,
        'notes': 'worker entitlement',
        'created_by': 1,
      });
      partnerTransactionId = await tx.insert('partner_transactions', {
        'partner_id': partnerId,
        'date': now,
        'type': 'share_accrual',
        'amount': 900,
        'ownership_snapshot': 1,
        'reference_type': 'irrigation_profit',
        'reference_id': irrigationId,
        'notes': 'partner entitlement',
        'created_by': 1,
      });
      workerJournalId = await tx.insert('journal_entries', {
        'station_id': 1,
        'date': now,
        'reference_type': 'worker',
        'reference_id': workerTransactionId,
        'description': 'INBOX-WORKER-IRRIGATION-JOURNAL',
        'status': 'draft',
        'created_at': now,
      });
      partnerJournalId = await tx.insert('journal_entries', {
        'station_id': 1,
        'date': now,
        'reference_type': 'partner',
        'reference_id': partnerTransactionId,
        'description': 'INBOX-PARTNER-IRRIGATION-JOURNAL',
        'status': 'draft',
        'created_at': now,
      });
      for (final item in [
        ('beneficiaries', beneficiaryId),
        ('workers', workerId),
        ('partners', partnerId),
        ('irrigations', irrigationId),
        ('worker_transactions', workerTransactionId),
        ('partner_transactions', partnerTransactionId),
        ('journal_entries', workerJournalId),
        ('journal_entries', partnerJournalId),
      ]) {
        await GlobalIdentity.ensureRecord(tx, item.$1, item.$2);
        final identity = await tx.rawQuery(
          'SELECT global_id FROM sync_global_identities WHERE table_name=? AND local_id=?',
          [item.$1, item.$2],
        );
        ids['${item.$1}:${item.$2}'] = identity.single['global_id'] as String;
      }
    }, captureSync: false);

    final workerGlobalId = ids['workers:$workerId']!;
    final partnerGlobalId = ids['partners:$partnerId']!;
    final irrigationGlobalId = ids['irrigations:$irrigationId']!;
    final workerTransactionGlobalId = ids['worker_transactions:$workerTransactionId']!;
    final partnerTransactionGlobalId = ids['partner_transactions:$partnerTransactionId']!;

    await database.transaction((tx) async {
      expect(
        await SyncInboxApplier.apply(
          tx,
          event(
            table: 'worker_transactions',
            id: workerTransactionGlobalId,
            operation: 'update',
            version: 1,
            payload: {
              'worker_id': workerId,
              'date': now,
              'type': 'irrigation',
              'hours': 1,
              'rate_snapshot': 100,
              'percentage_snapshot': 0,
              'amount': 100,
              'reference_type': 'irrigation',
              'reference_id': irrigationId,
              'notes': 'server worker entitlement',
              '_global_refs': {
                'worker_id': {'table': 'workers', 'global_id': workerGlobalId},
                'reference_id': {'table': 'irrigations', 'global_id': irrigationGlobalId},
              },
            },
          ),
        ),
        InboxApplyResult.applied,
      );
      expect(
        await SyncInboxApplier.apply(
          tx,
          event(
            table: 'partner_transactions',
            id: partnerTransactionGlobalId,
            operation: 'update',
            version: 1,
            payload: {
              'partner_id': partnerId,
              'date': now,
              'type': 'share_accrual',
              'amount': 900,
              'ownership_snapshot': 1,
              'reference_type': 'irrigation_profit',
              'reference_id': irrigationId,
              'notes': 'server partner entitlement',
              '_global_refs': {
                'partner_id': {'table': 'partners', 'global_id': partnerGlobalId},
                'reference_id': {'table': 'irrigations', 'global_id': irrigationGlobalId},
              },
            },
          ),
        ),
        InboxApplyResult.applied,
      );
      expect(
        await SyncInboxApplier.apply(
          tx,
          event(
            table: 'journal_entries',
            id: ids['journal_entries:$workerJournalId']!,
            operation: 'update',
            version: 1,
            payload: {
              'date': now,
              'reference_type': 'worker',
              'reference_id': workerTransactionId,
              'description': 'INBOX-WORKER-IRRIGATION-JOURNAL',
              'status': 'draft',
              'created_at': now,
              '_global_refs': {
                'reference_id': {
                  'table': 'worker_transactions',
                  'global_id': workerTransactionGlobalId,
                },
              },
            },
          ),
        ),
        InboxApplyResult.applied,
      );
      expect(
        await SyncInboxApplier.apply(
          tx,
          event(
            table: 'journal_entries',
            id: ids['journal_entries:$partnerJournalId']!,
            operation: 'update',
            version: 1,
            payload: {
              'date': now,
              'reference_type': 'partner',
              'reference_id': partnerTransactionId,
              'description': 'INBOX-PARTNER-IRRIGATION-JOURNAL',
              'status': 'draft',
              'created_at': now,
              '_global_refs': {
                'reference_id': {
                  'table': 'partner_transactions',
                  'global_id': partnerTransactionGlobalId,
                },
              },
            },
          ),
        ),
        InboxApplyResult.applied,
      );
    }, captureSync: false);

    expect(
      (await database.query('SELECT reference_id FROM worker_transactions WHERE id=?', args: [workerTransactionId])).single['reference_id'],
      irrigationId,
    );
    expect(
      (await database.query('SELECT reference_id FROM partner_transactions WHERE id=?', args: [partnerTransactionId])).single['reference_id'],
      irrigationId,
    );
    expect(
      (await database.query('SELECT reference_id FROM journal_entries WHERE id=?', args: [workerJournalId])).single['reference_id'],
      workerTransactionId,
    );
    expect(
      (await database.query('SELECT reference_id FROM journal_entries WHERE id=?', args: [partnerJournalId])).single['reference_id'],
      partnerTransactionId,
    );
    expect(await database.query('sync_queue'), isEmpty);
  });

  test('new peer journal resolves remote reference ID to its local payment ID', () async {
    final now = DateTime.now().toUtc().toIso8601String();
    late int paymentId;
    late String paymentGlobalId;
    await database.transaction((tx) async {
      final beneficiaryId = await tx.insert('beneficiaries', {
        'name': 'INBOX-PEER-REFERENCE', 'created_at': now, 'updated_at': now,
      });
      paymentId = await tx.insert('payments', {
        'beneficiary_id': beneficiaryId,
        'amount': 125, 'date': now, 'status': 'posted',
        'payment_method_id': 1, 'cashbox_id': 1,
      });
      await GlobalIdentity.ensureRecord(tx, 'payments', paymentId);
      paymentGlobalId = (await tx.rawQuery(
        'SELECT global_id FROM sync_global_identities WHERE table_name=? AND local_id=?',
        ['payments', paymentId])).single['global_id'] as String;
    }, captureSync: false);
    const journalGlobalId = 'c0c0c0c0-1111-4111-8111-111111111111';
    final projection = event(table: 'journal_entries', id: journalGlobalId,
      operation: 'create', version: 1, payload: {
        'date': now, 'reference_type': 'payment', 'reference_id': 987654321,
        'description': 'INBOX-NEW-PEER-JOURNAL', 'status': 'posted', 'created_at': now,
        '_global_refs': {'reference_id': {'table': 'payments', 'global_id': paymentGlobalId}},
      })..['source_device'] = '__server_projection__';
    expect(await database.transaction((tx) => SyncInboxApplier.apply(tx, projection),
      captureSync: false), InboxApplyResult.applied);
    final row = (await database.query('journal_entries',
      where: 'description=?', whereArgs: ['INBOX-NEW-PEER-JOURNAL'])).single;
    expect(row['reference_id'], paymentId);
    expect(row['reference_id'], isNot(987654321));
    expect(await database.query('sync_queue'), isEmpty);
  });

  test('applies irrigation and receipt commands with derived projection identity metadata', () async {
    final now = DateTime.now().toUtc();
    final nowText = now.toIso8601String();
    late int beneficiaryId;
    late int pumpId;
    late int paymentMethodId;
    late int cashboxId;
    late String beneficiaryGlobalId;
    late String pumpGlobalId;
    late String paymentMethodGlobalId;
    late String cashboxGlobalId;

    await database.transaction((tx) async {
      beneficiaryId = await tx.insert('beneficiaries', {
        'name': 'INBOX-PROJECTION-METADATA-BENEFICIARY',
        'status': 'active',
        'created_at': nowText,
        'updated_at': nowText,
      });
      pumpId = ((await tx.query('pumps', columns: ['id'], orderBy: 'id', limit: 1)).single['id'] as num).toInt();
      paymentMethodId = ((await tx.query('payment_methods', columns: ['id'], orderBy: 'id', limit: 1)).single['id'] as num).toInt();
      cashboxId = ((await tx.query('cashboxes', columns: ['id'], orderBy: 'id', limit: 1)).single['id'] as num).toInt();
      for (final item in [
        ('beneficiaries', beneficiaryId),
        ('pumps', pumpId),
        ('payment_methods', paymentMethodId),
        ('cashboxes', cashboxId),
      ]) {
        await GlobalIdentity.ensureRecord(tx, item.$1, item.$2);
      }
    }, captureSync: false);

    Future<String> globalId(String table, int id) async =>
        (await database.query(
          'SELECT global_id FROM sync_global_identities WHERE table_name=? AND local_id=?',
          args: [table, id],
        )).single['global_id'] as String;

    beneficiaryGlobalId = await globalId('beneficiaries', beneficiaryId);
    pumpGlobalId = await globalId('pumps', pumpId);
    paymentMethodGlobalId = await globalId('payment_methods', paymentMethodId);
    cashboxGlobalId = await globalId('cashboxes', cashboxId);

    const irrigationId = 'abababab-abab-4bab-8bab-abababababab';
    final irrigationResult = await database.transaction(
      (tx) => SyncInboxApplier.apply(
        tx,
        event(
          table: 'irrigations',
          id: irrigationId,
          operation: 'create',
          version: 1,
          payload: {
            'pump_id': pumpId,
            'beneficiary_id': beneficiaryId,
            'party_type': 'beneficiary',
            'date': nowText.substring(0, 10),
            'start_datetime': nowText,
            'end_datetime': now.add(const Duration(hours: 1)).toIso8601String(),
            'minutes': 60,
            'system_type': 'solar',
            'chargeable_minutes': 60,
            'water_amount': 1000,
            'diesel_amount': 0,
            'total_amount': 1000,
            'paid_amount': 0,
            'status': 'posted',
            'created_at': nowText,
            'updated_at': nowText,
            'cloud_periods': const <Map<String, String>>[],
            '_derived_global_ids': {
              'cloud_periods': <String>[],
              'journal_entries': <String>[],
              'journal_lines': <String>[],
            },
            '_global_refs': {
              'pump_id': {'table': 'pumps', 'global_id': pumpGlobalId},
              'beneficiary_id': {'table': 'beneficiaries', 'global_id': beneficiaryGlobalId},
            },
          },
        ),
      ),
      captureSync: false,
    );
    expect(irrigationResult, InboxApplyResult.applied);
    expect(
      await database.query('irrigations', where: 'start_datetime=?', whereArgs: [nowText]),
      hasLength(1),
    );

    const paymentId = 'cdcdcdcd-cdcd-4dcd-8dcd-cdcdcdcdcdcd';
    final paymentResult = await database.transaction(
      (tx) => SyncInboxApplier.apply(
        tx,
        event(
          table: 'payments',
          id: paymentId,
          operation: 'create',
          version: 1,
          payload: {
            'beneficiary_id': beneficiaryId,
            'amount': 250,
            'date': nowText,
            'payment_method_id': paymentMethodId,
            'cashbox_id': cashboxId,
            'status': 'posted',
            '_derived_global_ids': {
              'journal_entries': <String>[],
              'journal_lines': <String>[],
              'cashboxes': <String>[cashboxGlobalId],
            },
            '_global_refs': {
              'beneficiary_id': {'table': 'beneficiaries', 'global_id': beneficiaryGlobalId},
              'payment_method_id': {'table': 'payment_methods', 'global_id': paymentMethodGlobalId},
              'cashbox_id': {'table': 'cashboxes', 'global_id': cashboxGlobalId},
            },
          },
        ),
      ),
      captureSync: false,
    );
    expect(paymentResult, InboxApplyResult.applied);
    expect(
      await database.query('payments', where: 'status=? AND amount=?', whereArgs: ['posted', 250]),
      hasLength(1),
    );

    final cashbox = (await database.query(
      'cashboxes',
      where: 'id=?',
      whereArgs: [cashboxId],
      limit: 1,
    )).single;
    final cashboxProjection = event(
      table: 'cashboxes',
      id: cashboxGlobalId,
      operation: 'update',
      version: 1,
      payload: {
        'name': cashbox['name'],
        'currency': cashbox['currency'],
        'opening_balance': cashbox['opening_balance'],
        'current_balance': 250,
        'active': cashbox['active'],
        'ledger_account_code': cashbox['ledger_account_code'],
      },
    )..['source_device'] = '__server_projection__';
    final waitingId = await database.insert('sync_queue', {
      'event_id': 'abcdabcd-1111-4111-8111-111111111111',
      'table_name': 'payments', 'record_id': 999999, 'operation': 'create',
      'payload': jsonEncode({'cashbox_id': cashboxId, '_global_refs': {
        'cashbox_id': {'table': 'cashboxes', 'global_id': cashboxGlobalId}}}),
      'status': 'pending', 'created_at': nowText, 'updated_at': nowText,
    });
    await expectLater(database.transaction((tx) => SyncInboxApplier.apply(tx, cashboxProjection),
      captureSync: false), throwsStateError);
    expect((await database.query('cashboxes', where: 'id=?', whereArgs: [cashboxId])).single['current_balance'], cashbox['current_balance']);
    await database.update('sync_queue', {'status': 'acknowledged'}, 'id=?', [waitingId]);
    final cashboxResult = await database.transaction(
      (tx) => SyncInboxApplier.apply(tx, cashboxProjection),
      captureSync: false,
    );
    expect(cashboxResult, InboxApplyResult.applied);
    expect(
      (await database.query(
        'cashboxes',
        columns: ['current_balance'],
        where: 'id=?',
        whereArgs: [cashboxId],
      )).single['current_balance'],
      250,
    );
  });

  test('journal entries remain draft until their lines balance', () async {
    const journalGlobalId = 'dddddddd-dddd-4ddd-8ddd-dddddddddddd';
    final now = DateTime.now().toUtc().toIso8601String();
    await database.transaction((tx) async {
      final result = await SyncInboxApplier.apply(
        tx,
        event(
          table: 'journal_entries',
          id: journalGlobalId,
          operation: 'create',
          version: 1,
          payload: {
            'date': now,
            'description': 'INBOX-UNBALANCED-JOURNAL',
            'status': 'posted',
            'created_at': now,
          },
        ),
      );
      expect(result, InboxApplyResult.applied);
    }, captureSync: false);

    final row = (await database.query(
      'journal_entries',
      where: 'description=?',
      whereArgs: ['INBOX-UNBALANCED-JOURNAL'],
      limit: 1,
    )).single;
    expect(row['status'], 'draft');
    expect(await database.query('sync_queue'), isEmpty);
  });
  test('applies a standalone downtime record with no party or financial references', () async {
    const downtimeGlobalId = 'cccccccc-cccc-4ccc-8ccc-cccccccccccc';
    final now = DateTime.now().toUtc().toIso8601String();
    await database.transaction((tx) async {
      final downtime = event(
        table: 'downtime_records',
        id: downtimeGlobalId,
        operation: 'create',
        version: 1,
        payload: {
          'id': 7001,
          'station_id': 999,
          'start_datetime': '2099-09-01T08:00:00.000',
          'end_datetime': '2099-09-01T09:15:00.000',
          'notes': 'INBOX-DOWNTIME-TEST',
          'created_at': now,
          'updated_at': now,
        },
      );
      expect(await SyncInboxApplier.apply(tx, downtime), InboxApplyResult.applied);
    }, captureSync: false);
    final records = await database.query('downtime_records',
      where: 'notes=?', whereArgs: ['INBOX-DOWNTIME-TEST']);
    expect(records, hasLength(1));
    expect(records.single['station_id'], isNot(999));
    expect(records.single['start_datetime'], '2099-09-01T08:00:00.000');
    expect(records.single['end_datetime'], '2099-09-01T09:15:00.000');
    expect(await database.query('sync_queue'), isEmpty);
    expect(await database.query('irrigations', where: 'start_datetime=?',
      whereArgs: ['2099-09-01T08:00:00.000']), isEmpty);
  });

  test('applies smart queue lifecycle history from a peer using the party global identity', () async {
    final now = DateTime.now().toUtc().toIso8601String();
    final partyId = await database.insert('beneficiaries', {
      'station_id': 1,
      'name': 'INBOX-TEST-smart-queue-party',
      'status': 'active',
      'created_at': now,
      'updated_at': now,
    });
    final partyIdentity = (await database.query(
      'sync_global_identities',
      columns: ['global_id'],
      where: 'table_name=? AND local_id=?',
      whereArgs: ['beneficiaries', partyId],
      limit: 1,
    )).single['global_id'] as String;
    const eventGlobal = 'a1a1a1a1-a1a1-41a1-81a1-a1a1a1a1a1a1';
    const dispatchGlobal = 'a2a2a2a2-a2a2-42a2-82a2-a2a2a2a2a2a2';
    final result = await database.transaction((tx) => SyncInboxApplier.apply(tx, {
      'event_id': 'a3a3a3a3-a3a3-43a3-83a3-a3a3a3a3a3a3',
      'entity_type': 'smart_queue_dispatch_history',
      'entity_key': 'smart_queue_dispatch_history:$eventGlobal',
      'operation': 'create',
      'server_version': 1,
      'payload': {
        '_global_id': eventGlobal,
        '_global_refs': {
          'party_id': {'table': 'beneficiaries', 'global_id': partyIdentity},
        },
        'event_key': eventGlobal,
        'dispatch_key': dispatchGlobal,
        'party_type': 'beneficiary',
        'party_id': 9999,
        'party_name_snapshot': 'INBOX-TEST-smart-queue-party',
        'dispatch_mode': 'queue',
        'action': 'dispatched',
        'status': 'active',
        'original_position': 3,
        'queue_entry_id': null,
        'booking_id': null,
        'occurred_at': now,
        'details': 'peer inbox test',
      },
    }), captureSync: false);
    expect(result, InboxApplyResult.applied);
    final saved = await database.query(
      'smart_queue_dispatch_history',
      where: 'event_key=?',
      whereArgs: [eventGlobal],
      limit: 1,
    );
    expect(saved, hasLength(1));
    expect(saved.single['party_id'], partyId);
    expect(saved.single['dispatch_key'], dispatchGlobal);
    expect(saved.single['station_id'], 1);
  });

}
