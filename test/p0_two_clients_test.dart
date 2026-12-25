import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:saqia_station/api/api_client.dart';
import 'package:saqia_station/data/local/database.dart';
import 'package:saqia_station/data/repositories/repositories.dart';
import 'package:saqia_station/domain/accounting/accounting_service.dart';
import 'package:saqia_station/services/sync_service.dart';
import 'package:saqia_station/services/sync_inbox_applier.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'P0 real Shelf and two clients preserve compound commands, reversals and identities',
    () async {
      HttpOverrides.global =
          null; // Real loopback HTTP, not the widget-test stub.
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      final root = await Directory.systemTemp.createTemp('saqia-p0-e2e-');
      final origin = await Directory('${root.path}/origin').create();
      final peer = await Directory('${root.path}/peer').create();
      final db = AppDatabase.instance;
      Process? process;
      final clients = <ApiClient>[];
      addTearDown(() async {
        for (final client in clients) {
          client.client.close();
        }
        if (process != null) {
          await process.stdin.close();
          await process!.exitCode.timeout(
            const Duration(seconds: 10),
            onTimeout: () {
              process!.kill();
              return -1;
            },
          );
        }
        await db.close();
        await root.delete(recursive: true);
      });
      await databaseFactory.setDatabasesPath(origin.path);
      await db.db;
      await db.transaction((tx) async {
        await tx.update('workers', {'active': 0});
        await tx.update('partners', {'active': 0});
        await tx.update('pumps', {'system_type': 'solar'}, where: 'id=1');
        for (final setting in {
          'system_type': 'solar',
          'solar_hourly_rate': '1000',
        }.entries) {
          await tx.update(
            'settings',
            {'value': setting.value},
            where: 'key=?',
            whereArgs: [setting.key],
          );
          await tx.update(
            'station_settings',
            {'value': setting.value},
            where: 'station_id=1 AND key=?',
            whereArgs: [setting.key],
          );
        }
      }, captureSync: false);
      final originalCash =
          (await db.query('cashboxes', where: 'id=1')).single['current_balance']
              as num;
      await db.close();
      final originalFile = File('${origin.path}/saqia_station_v2.db');
      final serverFile = await originalFile.copy(
        '${root.path}/p0-server-fixture.db',
      );
      await originalFile.copy('${peer.path}/saqia_station_v2.db');
      process = await Process.start('dart', [
        'run',
        'tool/p0_fixture_server.dart',
        serverFile.path,
      ], workingDirectory: '${Directory.current.path}/server');
      final ready = Completer<Map<String, dynamic>>();
      final errors = StringBuffer();
      process.stderr.transform(utf8.decoder).listen(errors.write);
      process.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((line) {
            if (line.startsWith('{') && !ready.isCompleted) {
              ready.complete(jsonDecode(line) as Map<String, dynamic>);
            }
          });
      process.exitCode.then((code) {
        if (!ready.isCompleted) {
          ready.completeError(StateError('fixture exited $code: $errors'));
        }
      });
      final connection = await ready.future.timeout(
        const Duration(seconds: 60),
      );
      ApiClient newClient() {
        final client = ApiClient(
          'http://127.0.0.1:${connection['port']}',
          token: connection['token'] as String,
        );
        clients.add(client);
        return client;
      }

      final originApi = newClient();
      final originSync = SyncService.withInboxHandler(
        originApi,
        database: db,
        applyIncoming: SyncInboxApplier.apply,
      );
      final now = DateTime(2099, 9, 1, 8);
      final beneficiaryId = await db.insert('beneficiaries', {
        'name': 'P0 actual origin party',
        'created_at': now.toIso8601String(),
        'updated_at': now.toIso8601String(),
      });
      await originSync.push();
      expect(
        await db.query("SELECT * FROM sync_queue WHERE status<>'acknowledged'"),
        isEmpty,
      );
      final irrigationId = await AccountingService(db).recordIrrigation(
        stationId: 1,
        pumpId: 1,
        beneficiaryId: beneficiaryId,
        start: now,
        end: now.add(const Duration(hours: 1)),
        systemType: 'solar',
        waterRate: 0,
        litersPerHour: 0,
        dieselPrice: 0,
        solarRate: 1000,
        thirdRate: 0,
        cloudMinutes: 0,
        paidAmount: 200,
        paymentMethodId: 1,
        cashboxId: 1,
        userId: 1,
      );
      final commands = [
        ...await db.query(
          "SELECT * FROM sync_queue WHERE status='pending' ORDER BY id",
        ),
      ];
      expect(commands.map((r) => r['table_name']).toList(), [
        'irrigations',
        'payments',
      ]);
      await originSync.push();
      expect(
        await db.query("SELECT * FROM sync_queue WHERE status<>'acknowledged'"),
        isEmpty,
      );
      final accounting = AccountingService(db);
      final workerId = await db.insert('workers', {
        'name': 'P0 worker',
        'pay_type': 'fixed',
      });
      final partnerId = await db.insert('partners', {
        'name': 'P0 partner',
        'ownership_mode': 'shares',
        'shares_count': 1,
        'active': 1,
        'entitlement_start_date': now.toIso8601String(),
      });
      final secondBox = await accounting.createCashbox(
        name: 'P0 second box',
        userId: 1,
      );
      await originSync.push();
      expect(
        await db.query(
          "SELECT table_name,last_error FROM sync_queue WHERE status<>'acknowledged'",
        ),
        isEmpty,
      );
      await accounting.transferCash(
        from: 1,
        to: secondBox,
        amount: 10,
        date: now,
        userId: 1,
      );
      await accounting.transferCash(
        from: 1,
        to: secondBox,
        amount: 15,
        date: now,
        userId: 1,
        opening: true,
      );
      await accounting.addPreviousPartyDebt(
        partyType: 'worker',
        partyId: workerId,
        amount: 50,
        date: now,
        notes: 'P0 worker debt',
        userId: 1,
      );
      await accounting.addPreviousPartyDebt(
        partyType: 'partner',
        partyId: partnerId,
        amount: 60,
        date: now,
        notes: 'P0 partner debt',
        userId: 1,
      );
      final expenseId = await accounting.addExpense(
        category: 'other',
        title: 'P0 expense',
        amount: 30,
        date: now,
        paymentMethodId: 1,
        cashboxId: 1,
        userId: 1,
      );
      await accounting.addDieselMovement(
        kind: 'opening_balance',
        liters: 10,
        unitPrice: 2,
        date: now,
        userId: 1,
      );
      await accounting.addDieselMovement(
        kind: 'receipt',
        liters: 5,
        unitPrice: 2,
        date: now,
        cashboxId: 1,
        userId: 1,
      );
      await accounting.addDieselMovement(
        kind: 'consumption',
        liters: 2,
        unitPrice: 2,
        date: now,
        userId: 1,
      );
      for (final kind in ['correction', 'delivery', 'advance']) {
        await accounting.addDieselMovement(
          kind: kind,
          liters: 1,
          unitPrice: 2,
          date: now,
          userId: 1,
          beneficiaryId: kind == 'correction' ? null : beneficiaryId,
        );
      }
      final debtId = await accounting.addBeneficiaryDebt(
        beneficiaryId: beneficiaryId,
        amount: 40,
        date: now,
        notes: 'P0 debt',
        userId: 1,
      );
      final extraCommands = await db.query(
        "SELECT * FROM sync_queue WHERE status='pending' ORDER BY id",
      );
      expect(extraCommands.map((r) => r['table_name']), [
        'cashbox_transfers',
        'cashbox_transfers',
        'worker_transactions',
        'partner_transactions',
        'expenses',
        'diesel_movements',
        'diesel_movements',
        'diesel_movements',
        'diesel_movements',
        'diesel_movements',
        'diesel_movements',
        'beneficiary_manual_debts',
      ]);
      commands.addAll(extraCommands);
      await originSync.push();
      expect(
        await db.query(
          "SELECT table_name,last_error FROM sync_queue WHERE status<>'acknowledged'",
        ),
        isEmpty,
      );
      // Posted debt corrections are one root update each: the original
      // journals are reversed and replacement journals stay auditable.
      final workerDebt = (await db.query('worker_transactions',
        where: "reference_type='previous_debt' AND worker_id=?",
        whereArgs: [workerId])).single;
      final partnerDebt = (await db.query('partner_transactions',
        where: "reference_type='previous_debt' AND partner_id=?",
        whereArgs: [partnerId])).single;
      await accounting.revisePreviousPartyDebt(
        partyType: 'worker',
        transactionId: (workerDebt['id'] as num).toInt(),
        amount: 75,
        notes: 'corrected worker debt',
        userId: 1,
      );
      await accounting.revisePreviousPartyDebt(
        partyType: 'partner',
        transactionId: (partnerDebt['id'] as num).toInt(),
        cancellationReason: 'partner debt entered in error',
        userId: 1,
      );
      await accounting.reviseBeneficiaryDebt(
        debtId: debtId, amount: 45, notes: 'corrected beneficiary debt', userId: 1,
      );
      expect((await accounting.workerBalance(workerId))['balance'], -75);
      // The partner's cancelled previous debt nets to zero; independent
      // shared expenses remain charged (30 expense + 4 diesel consumption).
      expect((await accounting.partnerBalance(partnerId))['balance'], -34);
      // Correcting an original debt must keep it in the ordinary statement
      // as an amount ON the worker, not turn it into opening credit.
      final correctedRows = await StationRepository(db).workerTransactions(workerId);
      final correctedDebt = correctedRows.singleWhere(
        (row) => row['type'] == 'previous_receivable' &&
            row['previous_debt_transaction_id'] == workerDebt['id'],
      );
      expect(correctedDebt['alayh'], 75);
      expect(correctedDebt['lah'], 0);
      expect('${correctedDebt['description']}', contains('تصحيح مديونية سابقة'));
      expect(correctedDebt['previous_debt_transaction_id'], workerDebt['id']);
      await expectLater(
        accounting.revisePreviousPartyDebt(
          partyType: 'partner',
          transactionId: (partnerDebt['id'] as num).toInt(),
          cancellationReason: 'duplicate cancellation',
          userId: 1,
        ),
        throwsA(isA<StateError>()),
      );
      final correctionEvents = await db.query(
        "SELECT * FROM sync_queue WHERE status='pending' ORDER BY id",
      );
      expect(correctionEvents.map((x) => x['table_name']).toList(), [
        'worker_transactions', 'partner_transactions', 'beneficiary_manual_debts',
      ]);
      commands.addAll(correctionEvents);
      await originSync.push();
      expect(await db.query("SELECT * FROM sync_queue WHERE status<>'acknowledged'"), isEmpty);
      await accounting.cancelExpense(expenseId, 1, 'P0 reversal');
      await accounting.cancelBeneficiaryDebt(debtId, 1, 'P0 reversal');
      commands.addAll(
        await db.query(
          "SELECT * FROM sync_queue WHERE status='pending' ORDER BY id",
        ),
      );
      await originSync.push();
      expect(
        await db.query(
          "SELECT table_name,last_error FROM sync_queue WHERE status<>'acknowledged'",
        ),
        isEmpty,
      );
      final originDevice = (await db.query(
        "SELECT value FROM sync_metadata WHERE key='device_id'",
      )).single['value'];
      // Replay exactly the saved HTTP events: no duplicate journal or balance.
      final replay =
          await originApi.post('/sync/events', {
                'device_id': originDevice,
                'events': [
                  for (final command in commands)
                    {
                      'event_id': command['event_id'],
                      'entity_type': command['table_name'],
                      'entity_key':
                          '${command['table_name']}:${(jsonDecode(command['payload'] as String) as Map)['_global_id']}',
                      'operation': command['operation'],
                      'base_version': command['base_version'],
                      'payload': jsonDecode(command['payload'] as String),
                    },
                ],
              })
              as Map;
      expect(
        (replay['results'] as List).map((r) => r['status']),
        everyElement('duplicate'),
      );
      await originSync.pull();
      while (await originSync.applyInbox() > 0) {}
      expect(
        await db.query("SELECT * FROM sync_inbox WHERE status<>'applied'"),
        isEmpty,
      );
      expect(
        (await db.query('cashboxes', where: 'id=1')).single['current_balance'],
        originalCash + 180,
      );
      final expectedAllJournals = await db.query(
        "SELECT reference_type,COUNT(*) n FROM journal_entries WHERE description<>'P0 unrelated local journal' GROUP BY reference_type ORDER BY reference_type",
      );
      final expectedTotals = await db.query(
        'SELECT SUM(debit) debit,SUM(credit) credit FROM journal_lines',
      );
      final expectedJournals = await db.query(
        "SELECT reference_type,COUNT(*) n FROM journal_entries WHERE reference_type IN ('payment','irrigation') GROUP BY reference_type ORDER BY reference_type",
      );
      await db.close();

      // A different local beneficiary ID proves references are resolved by UUID.
      await databaseFactory.setDatabasesPath(peer.path);
      await db.db;
      await db.transaction(
        (tx) => tx.insert('beneficiaries', {
          'name': 'peer local unrelated party',
          'created_at': now.toIso8601String(),
          'updated_at': now.toIso8601String(),
        }),
        captureSync: false,
      );
      await db.transaction((tx) async {
        await tx.insert('journal_entries', {
          'station_id': 1,
          'date': now.toIso8601String(),
          'description': 'P0 unrelated local journal',
          'status': 'draft',
          'created_at': now.toIso8601String(),
        });
        await tx.insert('workers', {
          'name': 'unrelated local worker',
          'pay_type': 'fixed',
        });
        await tx.insert('partners', {
          'name': 'unrelated local partner',
          'ownership_mode': 'shares',
          'shares_count': 1,
        });
      }, captureSync: false);
      final peerSync = SyncService.withInboxHandler(
        newClient(),
        database: db,
        applyIncoming: SyncInboxApplier.apply,
      );
      await peerSync.pull();
      // Stored Inbox survives close/reopen before application.
      await db.close();
      await db.db;
      while (await peerSync.applyInbox() > 0) {}
      await peerSync.retryDeferredInbox();
      while (await peerSync.applyInbox() > 0) {}
      final failures = await db.query(
        "SELECT entity_type,status,last_error FROM sync_inbox WHERE status<>'applied'",
      );
      expect(failures, isEmpty);
      final peerParty = (await db.query(
        'beneficiaries',
        where: 'name=?',
        whereArgs: ['P0 actual origin party'],
      )).single;
      expect(peerParty['id'], isNot(beneficiaryId));
      final peerIrrigation = (await db.query(
        'irrigations',
        where: 'beneficiary_id=?',
        whereArgs: [peerParty['id']],
      )).single;
      final peerPayment = (await db.query(
        'payments',
        where: 'beneficiary_id=?',
        whereArgs: [peerParty['id']],
      )).single;
      expect(peerIrrigation['total_amount'], 1000);
      expect(peerPayment['amount'], 200);
      expect(
        (await db.query('cashboxes', where: 'id=1')).single['current_balance'],
        originalCash + 180,
      );
      expect(
        await db.query(
          "SELECT reference_type,COUNT(*) n FROM journal_entries WHERE reference_type IN ('payment','irrigation') GROUP BY reference_type ORDER BY reference_type",
        ),
        expectedJournals,
      );
      for (final entry in await db.query(
        "SELECT * FROM journal_entries WHERE reference_type IN ('payment','irrigation')",
      )) {
        expect(
          entry['reference_id'],
          entry['reference_type'] == 'payment'
              ? peerPayment['id']
              : peerIrrigation['id'],
        );
        final sums = (await db.query(
          'SELECT SUM(debit) debit,SUM(credit) credit FROM journal_lines WHERE journal_entry_id=?',
          args: [entry['id']],
        )).single;
        expect(sums['debit'], sums['credit']);
        expect(sums['debit'], greaterThan(0));
      }
      expect(
        await db.query(
          "SELECT reference_type,COUNT(*) n FROM journal_entries WHERE description<>'P0 unrelated local journal' GROUP BY reference_type ORDER BY reference_type",
        ),
        expectedAllJournals,
      );
      expect(
        await db.query(
          'SELECT SUM(debit) debit,SUM(credit) credit FROM journal_lines',
        ),
        expectedTotals,
      );
      expect((await db.query('expenses')).single['status'], 'cancelled');
      final peerDebt = (await db.query('beneficiary_manual_debts')).single;
      expect(peerDebt['status'], 'cancelled');
      expect(peerDebt['amount'], 45);
      expect(peerDebt['notes'], 'corrected beneficiary debt');
      expect(peerDebt['journal_entry_id'], isNotNull);
      expect(
        (await db.query(
          'journal_entries',
          where: 'id=?',
          whereArgs: [peerDebt['journal_entry_id']],
        )).single['reference_id'],
        peerDebt['id'],
      );
      expect(
        (await db.query(
          'cashboxes',
          where: 'name=?',
          whereArgs: ['P0 second box'],
        )).single['current_balance'],
        25,
      );
      for (final type in ['worker', 'partner']) {
        final party = (await db.query(
          '${type}s',
          where: 'name=?',
          whereArgs: ['P0 $type'],
        )).single;
        expect(party['id'], isNot(type == 'worker' ? workerId : partnerId));
        final transaction = (await db.query(
          '${type}_transactions',
          where: 'reference_type=?',
          whereArgs: ['previous_debt'],
        )).single;
        expect(transaction['${type}_id'], party['id']);
        expect(transaction['type'],
            type == 'worker' ? 'previous_receivable' : 'previous_receivable_cancelled');
        expect(transaction['amount'], type == 'worker' ? 75 : 60);
        final peerBalance = type == 'worker'
            ? await AccountingService(db).workerBalance(party['id'] as int)
            : await AccountingService(db).partnerBalance(party['id'] as int);
        // The general expense was cancelled before the peer snapshot; only
        // the independent diesel consumption (4) remains on the partner.
        expect(peerBalance['balance'], type == 'worker' ? -75 : -4);
        final journal = (await db.query(
          'journal_entries',
          where: 'id=?',
          whereArgs: [transaction['reference_id']],
        )).single;
        expect(journal['reference_id'], party['id']);
        final lines = await db.query(
          'SELECT a.code FROM journal_lines jl JOIN accounts a ON a.id=jl.account_id WHERE jl.journal_entry_id=? AND jl.debit>0',
          args: [journal['id']],
        );
        expect(
          lines.single['code'],
          '${type == 'worker' ? '2100.W' : '2200.P'}${party['id']}',
        );
      }
      final reversals = await db.query(
        "SELECT original.reference_type FROM journal_entries r JOIN journal_entries original ON original.id=r.reference_id WHERE r.reference_type='reversal' ORDER BY original.reference_type",
      );
      expect(reversals.map((r) => r['reference_type']), [
        'beneficiary_manual_debt',
        'beneficiary_manual_debt',
        'expense',
        'partner_opening',
        'worker_opening',
      ]);
      expect(irrigationId, greaterThan(0));
      expect(await db.query('sync_queue'), isEmpty);
      await peerSync.pull();
      expect(await peerSync.applyInbox(), 0);
      expect(await db.query('sync_queue'), isEmpty);

      // Device B creates a local change while its network endpoint is unavailable.
      final peerOnlyId = await db.insert('beneficiaries', {
        'name': 'P0 peer offline then reconnect',
        'created_at': now.toIso8601String(),
        'updated_at': now.toIso8601String(),
      });
      final offlineSync = SyncService.withInboxHandler(
        ApiClient('http://127.0.0.1:1', token: connection['token'] as String),
        database: db,
        applyIncoming: SyncInboxApplier.apply,
      );
      await expectLater(offlineSync.push(), throwsA(anything));
      final queuedOffline = await db.query(
        "SELECT id,status,attempts,event_id FROM sync_queue WHERE table_name='beneficiaries' AND record_id=?",
        args: [peerOnlyId],
      );
      expect(queuedOffline, hasLength(1));
      expect(queuedOffline.single['status'], 'pending');
      expect(queuedOffline.single['attempts'], 1);
      final offlineEventId = queuedOffline.single['event_id'];

      // Reconnect: the exact durable event is accepted, not recreated.
      await peerSync.push();
      expect(await db.query("SELECT * FROM sync_queue WHERE status<>'acknowledged'"), isEmpty);
      final acknowledged = await db.query(
        'SELECT event_id,status FROM sync_queue WHERE id=?',
        args: [queuedOffline.single['id']],
      );
      expect(acknowledged.single['event_id'], offlineEventId);
      expect(acknowledged.single['status'], 'acknowledged');
      await peerSync.push();
      expect(await db.query("SELECT * FROM sync_queue WHERE status<>'acknowledged'"), isEmpty);

      // Device A pulls the peer's change and applies it to its own database.
      await db.close();
      await databaseFactory.setDatabasesPath(origin.path);
      await db.db;
      final originInboxSync = SyncService.withInboxHandler(
        newClient(),
        database: db,
        applyIncoming: SyncInboxApplier.apply,
      );
      await originInboxSync.pull();
      while (await originInboxSync.applyInbox() > 0) {}
      final returnedPeerRecord = await db.query(
        'beneficiaries',
        where: 'name=?',
        whereArgs: ['P0 peer offline then reconnect'],
      );
      expect(returnedPeerRecord, hasLength(1));
      expect(returnedPeerRecord.single['id'], isNot(peerOnlyId));
      expect(await db.query("SELECT * FROM sync_inbox WHERE status<>'applied'"), isEmpty);
      expect(await originInboxSync.pull(), 0);
      while (await originInboxSync.applyInbox() > 0) {}
      expect(
        await db.query('beneficiaries', where: 'name=?', whereArgs: ['P0 peer offline then reconnect']),
        hasLength(1),
      );
      // Device A updates the shared beneficiary while device B still holds v1.
      final originPartyId = (returnedPeerRecord.single['id'] as num).toInt();
      final originGlobalId = (await db.query(
        "SELECT global_id FROM sync_global_identities WHERE table_name='beneficiaries' AND local_id=?",
        args: [originPartyId],
      )).single['global_id'] as String;
      final originKnownVersionRows = await db.query(
        "SELECT server_version FROM sync_entity_versions WHERE entity_type='beneficiaries' AND entity_key=?",
        args: ['beneficiaries:$originGlobalId'],
      );
      expect(originKnownVersionRows, hasLength(1),
          reason: 'يجب أن يعرف الجهاز A إصدار السجل الذي سحبه قبل تعديله');
      final originBaseVersion =
          (originKnownVersionRows.single['server_version'] as num).toInt();
      await db.update(
        'beneficiaries',
        {'name': 'P0 newer edit from device A'},
        'id=?',
        [originPartyId],
      );
      // AppDatabase.update captures the SQL trigger change and writes one
      // durable Outbox event in the same transaction. Do not enqueue a second
      // copy manually: that duplicate would be accepted once, then correctly
      // rejected as stale by the server.
      final originPendingUpdates = await db.query(
        "SELECT id,base_version,status,payload FROM sync_queue "
        "WHERE table_name='beneficiaries' AND record_id=? AND status='pending' "
        "ORDER BY id",
        args: [originPartyId],
      );
      expect(originPendingUpdates, hasLength(1),
          reason: 'يجب أن ينتج تعديل الجهاز A حدث Outbox واحداً فقط');
      expect(originPendingUpdates.single['base_version'], originBaseVersion);
      await originSync.push();
      final originUpdateStatus = await db.query(
        "SELECT status FROM sync_queue WHERE table_name='beneficiaries' AND record_id=? ORDER BY id DESC LIMIT 1",
        args: [originPartyId],
      );
      final originDebug = await newClient().get(
        '/__test/sync-debug?entity_key=beneficiaries:$originGlobalId',
      );
      expect(originUpdateStatus.single['status'], 'acknowledged',
          reason: 'يجب قبول تعديل الجهاز A قبل اختبار تعديل الجهاز B القديم. '
              'baseVersion=$originBaseVersion; localVersion=$originKnownVersionRows; '
              'queue=$originUpdateStatus; server=$originDebug');
      final originVersion = await db.query(
        "SELECT server_version FROM sync_entity_versions WHERE entity_type='beneficiaries' AND entity_key=?",
        args: ['beneficiaries:$originGlobalId'],
      );
      final winningVersion =
          (originVersion.single['server_version'] as num).toInt();
      expect(winningVersion, originBaseVersion + 1);

      // Device B edits the same record from its stale v1 copy.
      await db.close();
      await databaseFactory.setDatabasesPath(peer.path);
      await db.db;
      final peerSharedParty = (await db.query(
        'beneficiaries',
        where: 'name=?',
        whereArgs: ['P0 peer offline then reconnect'],
      )).single;
      final peerSharedPartyId = (peerSharedParty['id'] as num).toInt();
      final peerKnownVersionRows = await db.query(
        "SELECT server_version FROM sync_entity_versions WHERE entity_type='beneficiaries' AND entity_key=?",
        args: ['beneficiaries:$originGlobalId'],
      );
      expect(peerKnownVersionRows, hasLength(1));
      final peerBaseVersion =
          (peerKnownVersionRows.single['server_version'] as num).toInt();
      expect(peerBaseVersion, lessThan(winningVersion),
          reason: 'يجب أن يحتفظ الجهاز B بنسخة أقدم من تعديل الجهاز A');
      await db.update(
        'beneficiaries',
        {'name': 'P0 stale edit from device B'},
        'id=?',
        [peerSharedPartyId],
      );
      // The database transaction already creates the durable Outbox event.
      // Assert its version instead of enqueueing a duplicate conflict event.
      final peerPendingUpdates = await db.query(
        "SELECT event_id,base_version,status,payload FROM sync_queue "
        "WHERE table_name='beneficiaries' AND record_id=? AND status='pending' "
        "ORDER BY id",
        args: [peerSharedPartyId],
      );
      expect(peerPendingUpdates, hasLength(1),
          reason: 'يجب أن ينتج تعديل الجهاز B حدث Outbox واحداً فقط');
      expect(peerPendingUpdates.single['base_version'], peerBaseVersion);
      await peerSync.push();
      final conflictRow = (await db.query(
        "SELECT event_id,status,base_version,conflict_version,last_error,payload FROM sync_queue WHERE table_name='beneficiaries' AND record_id=? ORDER BY id DESC LIMIT 1",
        args: [peerSharedPartyId],
      )).single;
      final peerConflictDebug = await newClient().get(
        '/__test/sync-debug?entity_key=beneficiaries:$originGlobalId',
      );
      expect(conflictRow['status'], 'conflict',
          reason: 'يجب رفض تعديل B بإصدار قديم. peerBaseVersion=$peerBaseVersion; '
              'winningVersion=$winningVersion; queue=$conflictRow; '
              'server=$peerConflictDebug');
      expect(conflictRow['conflict_version'], winningVersion);
      expect('${conflictRow['last_error']}', contains('تعارض'));

      // The winning event reaches B, but cannot overwrite B's unsaved edit.
      await peerSync.pull();
      expect(await peerSync.applyInbox(), 0);
      final heldLocalValue = await db.query(
        'beneficiaries',
        columns: ['name'],
        where: 'id=?',
        whereArgs: [peerSharedPartyId],
      );
      expect(heldLocalValue.single['name'], 'P0 stale edit from device B');
      final inboxConflict = await db.query(
        "SELECT status FROM sync_inbox WHERE entity_type='beneficiaries' AND entity_key=? ORDER BY server_sequence DESC LIMIT 1",
        args: ['beneficiaries:$originGlobalId'],
      );
      expect(inboxConflict.single['status'], 'conflict');

      // Explicitly merge the local intent with the winning server version.
      await peerSync.resolveConflict(
        conflictRow['event_id'] as String,
        resolvedPayload: {
          '_global_id': originGlobalId,
          'name': 'P0 merged edit from both devices',
        },
      );
      final mergePendingRows = await db.query(
        "SELECT event_id,base_version,status FROM sync_queue WHERE table_name='beneficiaries' AND record_id=? AND status='pending'",
        args: [peerSharedPartyId],
      );
      expect(
        mergePendingRows,
        hasLength(1),
        reason: 'حل التعارض يجب أن ينشئ حدث دمج واحداً فقط دون حدث Outbox تابع من تحديث السجل المحلي',
      );
      await peerSync.push();
      final mergedQueueDebug = await db.query(
        "SELECT event_id,status,base_version,conflict_version,last_error,payload FROM sync_queue WHERE table_name='beneficiaries' AND record_id=? ORDER BY id DESC LIMIT 1",
        args: [peerSharedPartyId],
      );
      final mergedVersionDebug = await db.query(
        "SELECT server_version FROM sync_entity_versions WHERE entity_type='beneficiaries' AND entity_key=?",
        args: ['beneficiaries:$originGlobalId'],
      );
      expect(
        mergedQueueDebug.single['status'],
        'acknowledged',
        reason: 'حدث الدمج لم يُقبل. winningVersion=$winningVersion; '
            'conflict=$conflictRow; mergedQueue=$mergedQueueDebug; '
            'localVersion=$mergedVersionDebug; '
            'payload=${mergedQueueDebug.single['payload']}',
      );

      // A receives the next version; both clients converge to the explicitly merged value.
      await db.close();
      await databaseFactory.setDatabasesPath(origin.path);
      await db.db;
      final activeOriginBeneficiaryQueue = await db.query(
        "SELECT id,event_id,record_id,status,payload FROM sync_queue WHERE table_name='beneficiaries' AND status IN ('pending','sending','conflict') ORDER BY id",
      );
      final mergedInboxCount = await originSync.pull();
      expect(mergedInboxCount, greaterThan(0),
          reason: 'يجب أن يصل حدث الدمج من الجهاز B إلى Inbox الجهاز A');
      while (await originSync.applyInbox() > 0) {}
      final mergedInboxRows = await db.query(
        "SELECT event_id,server_version,source_device,status,last_error FROM sync_inbox WHERE entity_type='beneficiaries' AND entity_key=? ORDER BY server_sequence",
        args: ['beneficiaries:$originGlobalId'],
      );
      final mergedServerVersion = await db.query(
        "SELECT server_version FROM sync_entity_versions WHERE entity_type='beneficiaries' AND entity_key=?",
        args: ['beneficiaries:$originGlobalId'],
      );
      expect(
        mergedInboxRows.where((row) => row['server_version'] == winningVersion + 1),
        hasLength(1),
        reason: 'يجب أن يصل حدث الدمج بالإصدار ${winningVersion + 1} إلى Inbox الجهاز A؛ الأحداث: $mergedInboxRows',
      );
      expect(
        mergedInboxRows.singleWhere((row) => row['server_version'] == winningVersion + 1)['status'],
        'applied',
        reason: 'يجب تطبيق حدث الدمج بالإصدار ${winningVersion + 1} على الجهاز A؛ الأحداث: $mergedInboxRows؛ طابور المستفيدين المحلي النشط: $activeOriginBeneficiaryQueue',
      );
      expect(mergedServerVersion.single['server_version'], winningVersion + 1,
          reason: 'يجب أن يثبت الجهاز A إصدار الدمج بعد استلامه');
      final convergedOrigin = await db.query(
        'beneficiaries',
        columns: ['name'],
        where: 'id=?',
        whereArgs: [originPartyId],
      );
      expect(convergedOrigin.single['name'], 'P0 merged edit from both devices');
      await db.close();
      await databaseFactory.setDatabasesPath(peer.path);
      await db.db;
      final convergedPeer = await db.query(
        'beneficiaries',
        columns: ['name'],
        where: 'id=?',
        whereArgs: [peerSharedPartyId],
      );
      expect(convergedPeer.single['name'], 'P0 merged edit from both devices');
      expect(await db.query('PRAGMA integrity_check').then((r) => r.single.values.single), 'ok');
      expect(await db.query('PRAGMA foreign_key_check'), isEmpty);
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
