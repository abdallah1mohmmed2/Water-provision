import 'dart:io';

import 'package:flutter/material.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:saqia_station/data/local/database.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:saqia_station/data/repositories/repositories.dart';
import 'package:saqia_station/features/app.dart';
import 'package:saqia_station/services/report_service.dart';
import 'package:saqia_station/services/diesel_report_columns.dart';

class InvoiceRepository extends StationRepository {
  final List<Map<String, Object?>> records;
  final String systemType;
  final int standaloneReceipts;
  InvoiceRepository(this.records, {this.systemType = 'solar', this.standaloneReceipts = 0});

  @override
  Future<int> invoiceStandaloneReceiptsTotal({DateTime? from, DateTime? to}) async =>
      standaloneReceipts;

  @override
  Future<Map<String, String>> settings() async => {'system_type': systemType};

  @override
  Future<List<Map<String, Object?>>> report(String key, {
    DateTime? from, DateTime? to, int? beneficiaryId, int? workerId,
    int? partnerId, String? systemType, int? cashboxId,
    int? paymentMethodId, String? category, String? status,
    String? expenseSystemType,
  }) async => records;
}

Map<String, Object?> invoice(String name, String type, int cloud) => {
  'party_name': name, 'system_type': type,
  if (type == 'equivalent_hybrid') 'hybrid_source': 'solar',
  'minutes': 60,
  'cloud_minutes': cloud, 'chargeable_minutes': 60 - cloud,
  'total_amount': 6000, 'paid_amount': 1000, 'notes': 'بيان $name',
  'start_datetime': '2026-11-17T08:00:00',
  'end_datetime': '2026-11-17T09:00:00',
  'diesel_consumption_liters': 2.5,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory databaseDir;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    databaseDir = await Directory.systemTemp.createTemp(
      'invoice-cloud-column-',
    );
    await databaseFactory.setDatabasesPath(databaseDir.path);
    // The invoice page also reads the station id and downtime table while its
    // report data is supplied by the fake repository. Open the isolated test
    // database here so those asynchronous reads complete before widget settling.
    await AppDatabase.instance.db;
  });

  tearDownAll(() async {
    await AppDatabase.instance.close();
    await databaseDir.delete(recursive: true);
  });

  // The report page contains repeating visual animations, so pumpAndSettle
  // cannot be used here. Wait for either the table or the page's explicit error
  // state; surface the original load error instead of masking it as a timeout.
  Future<void> pumpUntilInvoiceTable(WidgetTester tester) async {
    for (var i = 0; i < 100; i++) {
      // The report performs real SQLite FFI reads after its fake-repository
      // calls. Widget-test fake time alone does not advance those I/O tasks;
      // briefly yield to the real event loop, then render their completion.
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
      if (find.byType(DataTable).evaluate().isNotEmpty) return;
      final error = find.byType(ErrorBox);
      if (error.evaluate().isNotEmpty) {
        fail(
          'InvoicesReportPage failed to load: '
          '${tester.widget<ErrorBox>(error).text}',
        );
      }
    }
    final error = find.byType(ErrorBox);
    if (error.evaluate().isNotEmpty) {
      fail(
        'InvoicesReportPage failed to load: '
        '${tester.widget<ErrorBox>(error).text}',
      );
    }
    fail('InvoicesReportPage remained in its loading state for 5 seconds');
  }

  testWidgets('invoice cloud column preserves adjacent cells and sort mapping', (tester) async {
    tester.view.physicalSize = const Size(2200, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final repo = InvoiceRepository([
      invoice('شمسي', 'solar', 5), invoice('ديزل', 'diesel', 0),
    ]);
    await tester.pumpWidget(MaterialApp(home: InvoicesReportPage(repo, autoSelectPeriod: false)));
    await pumpUntilInvoiceTable(tester);
    DataTable table() => tester.widget<DataTable>(find.byType(DataTable));
    expect(table().columns.length, 10);
    expect((table().columns[5].label as Text).data, 'الغيم (دقيقة)');
    for (final row in table().rows) {
      expect(row.cells.length, table().columns.length);
      final name = (row.cells[1].child as Text).data;
      expect((row.cells[4].child as Text).data, name == 'شمسي' ? '55' : '60');
      expect((row.cells[5].child as Text).data, name == 'شمسي' ? '5' : '—');
      expect((row.cells[6].child as Text).data, '6,000');
      expect((row.cells[7].child as Text).data, '1,000');
      expect(row.cells[8].child, isA<SizedBox>());
      expect(row.cells[9].child, isA<IconButton>());
    }
    table().columns[5].onSort!(5, true);
    await tester.pump();
    expect(table().sortColumnIndex, 5);
    expect((table().rows.first.cells[1].child as Text).data, 'ديزل');
    table().columns[6].onSort!(6, true);
    await tester.pump();
    expect(table().sortColumnIndex, 6);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  for (final type in ['solar', 'equivalent_hybrid', 'diesel']) {
    testWidgets('$type invoice columns keep amount paid notes and edit aligned', (tester) async {
      tester.view.physicalSize = const Size(2200, 2400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final showCloud = type != 'diesel';
      final repo = InvoiceRepository([invoice('شخص', type, showCloud ? 5 : 0)], systemType: type);
      await tester.pumpWidget(MaterialApp(home: InvoicesReportPage(repo, autoSelectPeriod: false)));
      await pumpUntilInvoiceTable(tester);
      DataTable table() => tester.widget<DataTable>(find.byType(DataTable));
      final hybrid = type == 'equivalent_hybrid';
      final sourceOffset = hybrid ? 1 : 0;
      expect(table().columns.length, (showCloud ? 10 : 9) + sourceOffset);
      expect(find.text('المصدر'), hybrid ? findsOneWidget : findsNothing);
      expect(find.text('الغيم (دقيقة)'), showCloud ? findsOneWidget : findsNothing);
      final amountIndex = (showCloud ? 6 : 5) + sourceOffset;
      final row = table().rows.single;
      expect(row.cells.length, table().columns.length);
      if (hybrid) expect((row.cells[2].child as Text).data, '☀️ شمسي');
      if (showCloud) {
        expect((row.cells[5 + sourceOffset].child as Text).data, '5');
      }
      expect((row.cells[amountIndex].child as Text).data, '6,000');
      expect((row.cells[amountIndex + 1].child as Text).data, '1,000');
      expect(row.cells[amountIndex + 2].child, isA<SizedBox>());
      expect(row.cells[amountIndex + 3].child, isA<IconButton>());
      table().columns[amountIndex].onSort!(amountIndex, true);
      await tester.pump();
      expect(table().sortColumnIndex, amountIndex);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('invoice delivered card includes independent receipts without duplicating irrigation payments', (tester) async {
    tester.view.physicalSize = const Size(2200, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final repo = InvoiceRepository(
      [invoice('مستفيد', 'solar', 0)],
      standaloneReceipts: 2500,
    );
    await tester.pumpWidget(MaterialApp(home: InvoicesReportPage(repo, autoSelectPeriod: false)));
    await pumpUntilInvoiceTable(tester);
    expect(find.text('3,500 ريال'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  test('invoice cloud visibility follows solar hybrid and diesel including empty reports', () {
    for (final type in ['solar', 'equivalent_hybrid', 'diesel']) {
      final showCloud = type != 'diesel';
      expect(DieselReportColumns.invoiceHasCloud([invoice('شخص', type, 5)], 'diesel'), showCloud);
      expect(DieselReportColumns.invoiceHasCloud([], type), showCloud);
    }
    expect(DieselReportColumns.invoiceHasCloud([
      invoice('شمس', 'solar', 5), invoice('ديزل', 'diesel', 0),
    ], 'diesel'), isTrue);
  });

  test('invoice PDF builds with cloud column for solar diesel mixed and empty rows', () async {
    final solar = invoice('شمسي', 'solar', 5);
    final diesel = invoice('ديزل', 'diesel', 0);
    final hybrid = invoice('هجين', 'equivalent_hybrid', 5);
    for (final rows in [[solar], [hybrid], [diesel], [solar, diesel], <Map<String, Object?>>[]]) {
      final type = rows.isEmpty ? 'diesel' : rows.first['system_type'] as String;
      final bytes = await ReportService(InvoiceRepository(rows, systemType: type)).invoicesPdf(rows: rows);
      expect(String.fromCharCodes(bytes.take(5)), '%PDF-');
      expect(bytes.length, greaterThan(1000));
    }
    expect(solar['cloud_minutes'], 5);
    expect(solar['minutes'], 60);
    expect(solar['total_amount'], 6000);
  }, timeout: const Timeout(Duration(minutes: 5)));
}
