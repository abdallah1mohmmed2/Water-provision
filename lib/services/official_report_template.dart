import 'dart:convert';
import 'dart:io';
import 'package:flutter/services.dart';
import '../data/repositories/repositories.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'report_pdf_preview_service.dart';

/// نموذج بيانات البطاقة الإحصائية العلوية.
class StatBoxData {
  final String number;
  final String title;
  final String value;
  final bool isBlueTint;
  final bool isLarge;

  const StatBoxData({
    required this.number,
    required this.title,
    this.value = '',
    this.isBlueTint = false,
    this.isLarge = false,
  });
}

class OfficialReportTableSection {
  final String title;
  final List<String> columns;
  final List<List<String>> rows;
  const OfficialReportTableSection({required this.title, required this.columns, required this.rows});
}

/// قالب التقرير المالي والإحصائي الرسمي، مستقل عن قالب الطباعة الحالي.
///
/// يعتمد على خطوط المشروع المحلية لتجنب تنزيل الخطوط من الإنترنت وقت الطباعة.
class OfficialReportTemplate {
  OfficialReportTemplate._();

  static const PdfColor blueCardBg = PdfColor.fromInt(0xFFD6E6F2);
  static const PdfColor greyCardBg = PdfColor.fromInt(0xFFE5E6E8);
  static const PdfColor blueBorder = PdfColor.fromInt(0xFF6B9AC4);
  static const PdfColor greyBorder = PdfColor.fromInt(0xFF8C8C8C);
  static const PdfColor tableHeaderBg = PdfColor.fromInt(0xFFC5D5E4);
  static const PdfColor innerBoxBg = PdfColor.fromInt(0xFFF5F5F5);

  // Shared typography baseline: every PDF report uses the same readable
  // table size as the Global Financial Report.
  static const double standardTableFontSize = 11.5;
  static const double standardTableVerticalPadding = 6.0;
  static const bool standardLargeText = true;

  static Future<pw.Font> _loadFont(String assetPath) async {
    final data = await rootBundle.load(assetPath);
    return pw.Font.ttf(data);
  }

  /// معاينة وطباعة التقرير بصيغة PDF.
  static Future<Uint8List> preview({
    String rightHeader1 = 'الجمهورية اليمنية',
    String rightHeader2 = 'وزارة ... / ..............',
    String rightHeader3 = 'المؤسسة العامة ...',
    String date = '.... / .... / 202م',
    String refNumber = '........................',
    String attachments = '........................',
    required String reportTitle,
    required List<StatBoxData> summaryBoxes,
    required List<String> columns,
    required List<List<String>> rows,
    List<String>? footerTotalRow,
    List<double>? columnWidthWeights,
    List<OfficialReportTableSection> additionalSections = const [],
    Uint8List? emblemImageBytes,
    String thirdSignatureLabel = 'اعتماد وتوقيع مدير المحطة: ....................',
    String? fileName,
    int minTableRows = 7,
    PdfPageFormat pageFormat = PdfPageFormat.a4,
    int preferredRowsPerPage = 30,
    bool printAfterGenerate = true,
    bool cardsOnly = false,
    bool largeText = standardLargeText,
  }) async {
    if (columns.isEmpty && !cardsOnly) {
      throw ArgumentError.value(columns, 'columns', 'يجب توفير عمود واحد على الأقل.');
    }
    if (minTableRows < 0) {
      throw ArgumentError.value(minTableRows, 'minTableRows', 'لا يمكن أن يكون سالبًا.');
    }

    final normalizedRows = rows
        .map((row) => _fitRow(row, columns.length))
        .toList(growable: true);
    while (normalizedRows.length < minTableRows) {
      normalizedRows.add(List<String>.filled(columns.length, ''));
    }
    // Retain preferredRowsPerPage for existing callers, but never let a
    // report-specific density setting shrink its font below the shared size.
    final cellFontSize = standardTableFontSize;
    final cellVerticalPadding = standardTableVerticalPadding;

    final arabicFont = await _loadFont(
      'assets/fonts/NotoNaskhArabic-Regular.ttf',
    );
    final arabicBold = await _loadFont(
      'assets/fonts/NotoNaskhArabic-Bold.ttf',
    );
    // Central station identity: all PDF reports consume the same settings,
    // instead of each report hard-coding its own header/logo.
    Map<String, String> stationSettings = {};
    try {
      stationSettings = await StationRepository().settings();
    } catch (_) {
      // Preserve the template's authored fallback headers if settings are unavailable.
    }
    final stationName = (stationSettings['station_name'] ?? '').trim();
    final organizationName = (stationSettings['organization_name'] ?? '').trim();
    final stationAddress = (stationSettings['address'] ?? '').trim();
    final stationPhone = (stationSettings['phone'] ?? '').trim();
    final stationCurrency = (stationSettings['currency'] ?? '').trim();
    final identityLine = [
      if (stationAddress.isNotEmpty) stationAddress,
      if (stationPhone.isNotEmpty) 'هاتف: $stationPhone',
      if (stationCurrency.isNotEmpty) 'العملة: $stationCurrency',
    ].join(' • ');
    Uint8List? customLogoBytes;
    final logoPath = (stationSettings['station_logo_path'] ?? '').trim();
    if (logoPath.isNotEmpty) {
      try {
        final logoFile = File(logoPath);
        if (await logoFile.exists()) customLogoBytes = await logoFile.readAsBytes();
      } catch (_) {
        // Missing/permission-limited custom logos fall back to the default emblem.
      }
    }
    Uint8List? managerSignatureBytes;
    final signaturePath = (stationSettings['pdf_signature_path'] ?? '').trim();
    if (signaturePath.isNotEmpty) {
      try {
        final signatureFile = File(signaturePath);
        if (await signatureFile.exists()) managerSignatureBytes = await signatureFile.readAsBytes();
      } catch (_) {
        // Missing custom signature leaves the text-only signature line intact.
      }
    }
    final defaultEmblemBytes = emblemImageBytes ?? customLogoBytes ??
        base64Decode((await rootBundle.loadString('assets/images/report_logo.png.b64')).trim());
    final header1 = stationName.isNotEmpty ? stationName : rightHeader1;
    final header2 = organizationName.isNotEmpty ? organizationName : rightHeader2;
    final header3 = identityLine.isNotEmpty ? identityLine : rightHeader3;
    // Replace the legacy hard-coded currency label in PDF content with the
    // station's configured currency. Apply this to all report families centrally.
    final currencyLabel = stationCurrency.isNotEmpty ? stationCurrency : 'ريال';
    String localizeCurrency(String value) =>
        stationCurrency.isEmpty ? value : value.replaceAll('ريال', currencyLabel);
    final localizedBoxes = summaryBoxes.map((box) => StatBoxData(
      number: box.number,
      title: localizeCurrency(box.title),
      value: localizeCurrency(box.value),
      isBlueTint: box.isBlueTint,
      isLarge: box.isLarge,
    )).toList();
    final localizedColumns = columns.map(localizeCurrency).toList();
    final localizedRows = normalizedRows.map((row) => row.map(localizeCurrency).toList()).toList();
    final localizedFooter = footerTotalRow?.map(localizeCurrency).toList();
    final localizedSections = additionalSections.map((section) => OfficialReportTableSection(
      title: localizeCurrency(section.title),
      columns: section.columns.map(localizeCurrency).toList(),
      rows: section.rows.map((row) => row.map(localizeCurrency).toList()).toList(),
    )).toList();
    final document = pw.Document();

    document.addPage(
      pw.MultiPage(
        pageFormat: pageFormat,
        textDirection: pw.TextDirection.rtl,
        margin: const pw.EdgeInsets.symmetric(horizontal: 28, vertical: 24),
        footer: (context) => pw.Container(
          alignment: pw.Alignment.center,
          padding: const pw.EdgeInsets.only(top: 6),
          child: pw.Column(
            mainAxisSize: pw.MainAxisSize.min,
            children: [
              pw.Text(
                'صفحة ${context.pageNumber} / ${context.pagesCount}',
                style: pw.TextStyle(
                  font: arabicFont,
                  fontSize: largeText ? 9 : 8,
                  color: PdfColors.grey700,
                ),
              ),
            ],
          ),
        ),
        theme: pw.ThemeData.withFont(
          base: arabicFont,
          bold: arabicBold,
          // Arabic font lacks some Latin punctuation used by references and dates.
          fontFallback: [pw.Font.helvetica()],
        ),
        build: (context) => [
          _buildOfficialHeader(
            right1: header1,
            right2: header2,
            right3: header3,
            date: date,
            refNumber: refNumber,
            attachments: localizeCurrency(attachments),
            emblemBytes: defaultEmblemBytes,
            boldFont: arabicBold,
            largeText: largeText,
          ),
          pw.SizedBox(height: 14),
          pw.Center(
            child: pw.Text(
              localizeCurrency(reportTitle),
              textAlign: pw.TextAlign.center,
              style: pw.TextStyle(fontFallback: [pw.Font.helvetica()], 
                font: arabicBold,
                fontSize: largeText ? 21 : 19,
                color: PdfColors.black,
              ),
            ),
          ),
          pw.SizedBox(height: 14),
          if (localizedBoxes.isNotEmpty) ...[
            _buildStatsGrid(localizedBoxes, arabicFont, arabicBold, largeText: largeText),
            pw.SizedBox(height: 18),
          ],          if (!cardsOnly) _buildOfficialTable(
              columns: localizedColumns,
              rows: localizedRows.map((row) => _fitRow(row, localizedColumns.length)).toList(),
              footerRow: localizedFooter,
              columnWidthWeights: columnWidthWeights,
              font: arabicFont,
              boldFont: arabicBold,
              cellFontSize: cellFontSize,
              cellVerticalPadding: cellVerticalPadding,
            ),
if (!cardsOnly) ...localizedSections.expand((section) => [
            pw.SizedBox(height: 12),
            pw.Text(section.title, textDirection: pw.TextDirection.rtl, style: pw.TextStyle(font: arabicBold, fontSize: largeText ? 16.5 : 15)),
            pw.SizedBox(height: 6),
            _buildOfficialTable(columns: section.columns, rows: section.rows.map((row) => _fitRow(row, section.columns.length)).toList(), footerRow: null, font: arabicFont, boldFont: arabicBold, cellFontSize: cellFontSize, cellVerticalPadding: cellVerticalPadding),
          ]),
          if (!cardsOnly) pw.SizedBox(height: 35),
          if (!cardsOnly)
            _buildOfficialSignatures(
              arabicBold,
              managerName: stationSettings['manager_name'] ?? '',
              thirdLabel: localizeCurrency(thirdSignatureLabel),
              signatureBytes: managerSignatureBytes,
              largeText: largeText,
            ),
        ],
      ),
    );

    final bytes = await document.save();
    if (printAfterGenerate) {
      // The document bytes/layout are unchanged: only the UI opened after
      // generation switches to the common pinch-zoom PDF reader.
      await ReportPdfPreviewService.open(
        bytes: bytes,
        suggestedName:
            fileName == null || fileName.trim().isEmpty ? reportTitle : fileName,
      );
    }
    return bytes;
  }

  static List<String> _fitRow(List<String> row, int columnCount) {
    return List<String>.generate(
      columnCount,
      (index) => index < row.length ? row[index] : '',
      growable: false,
    );
  }

  static pw.Widget _buildOfficialHeader({
    required String right1,
    required String right2,
    required String right3,
    required String date,
    required String refNumber,
    required String attachments,
    required Uint8List? emblemBytes,
    required pw.Font boldFont,
    required bool largeText,
  }) {
    final headerTextStyle = pw.TextStyle(fontFallback: [pw.Font.helvetica()], font: boldFont, fontSize: largeText ? 12 : 11);

    pw.Widget headerColumn(List<String> lines) => pw.Expanded(
          child: pw.Column(
            crossAxisAlignment: pw.CrossAxisAlignment.start,
            children: [
              for (final line in lines) ...[
                pw.Text(line, style: headerTextStyle),
                pw.SizedBox(height: 3),
              ],
              pw.SizedBox(height: 3),
              pw.Container(height: 1, color: PdfColors.black),
            ],
          ),
        );

    return pw.Row(
      crossAxisAlignment: pw.CrossAxisAlignment.end,
      children: [
        headerColumn([right1, right2, right3]),
        pw.SizedBox(width: 8),
        pw.Container(
          width: 76,
          height: 88,
          alignment: pw.Alignment.center,
          child: emblemBytes != null
              ? pw.Image(pw.MemoryImage(emblemBytes), fit: pw.BoxFit.contain)
              : pw.Container(
                  width: 50,
                  height: 50,
                  alignment: pw.Alignment.center,
                  decoration: pw.BoxDecoration(
                    shape: pw.BoxShape.circle,
                    border: pw.Border.all(
                      color: PdfColors.grey600,
                      width: 1.2,
                    ),
                  ),
                  child: pw.Text(
                    'الشعار',
                    textAlign: pw.TextAlign.center,
                    style: pw.TextStyle(fontFallback: [pw.Font.helvetica()], 
                      font: boldFont,
                      fontSize: 9,
                      color: PdfColors.grey700,
                    ),
                  ),
                ),
        ),
        pw.SizedBox(width: 8),
        headerColumn([
          'التاريخ: $date',
          'الرقم: $refNumber',
          'المرفقات: $attachments',
        ]),
      ],
    );
  }

  static pw.Widget _buildStatsGrid(
    List<StatBoxData> boxes,
    pw.Font font,
    pw.Font boldFont, {
    required bool largeText,
  }) {
    final widgets = <pw.Widget>[];
    for (var i = 0; i < boxes.length; i += 3) {
      final chunk = boxes.skip(i).take(3).toList();
      widgets.add(
        pw.Padding(
          padding: const pw.EdgeInsets.only(bottom: 10),
          child: pw.Row(
            crossAxisAlignment: pw.CrossAxisAlignment.center,
            children: [
              for (var j = 0; j < 3; j++) ...[
                if (j > 0) pw.SizedBox(width: 12),
                pw.Expanded(
                  child: j < chunk.length
                      ? _buildSingleStatCard(chunk[j], font, boldFont, largeText: largeText)
                      : pw.SizedBox(),
                ),
              ],
            ],
          ),
        ),
      );
    }
    return pw.Column(children: widgets);
  }

  static pw.Widget _buildSingleStatCard(
    StatBoxData data,
    pw.Font font,
    pw.Font boldFont, {
    required bool largeText,
  }) {
    final bgColor = data.isBlueTint ? blueCardBg : greyCardBg;
    final borderColor = data.isBlueTint ? blueBorder : greyBorder;
    final cardHeight = data.isLarge ? 76.0 : 60.0;

    return pw.Stack(
      children: [
        pw.Container(
          height: cardHeight,
          width: double.infinity,
          margin: const pw.EdgeInsets.only(top: 5),
          padding: const pw.EdgeInsets.symmetric(horizontal: 6, vertical: 6),
          decoration: pw.BoxDecoration(
            color: bgColor,
            borderRadius: const pw.BorderRadius.all(pw.Radius.circular(8)),
            border: pw.Border.all(
              color: borderColor,
              width: data.isLarge ? 1.5 : 0.9,
            ),
          ),
          child: pw.Column(
            mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
            children: [
              pw.Padding(
                padding: const pw.EdgeInsets.only(right: 14),
                child: pw.Text(
                  data.title,
                  textAlign: pw.TextAlign.center,
                  maxLines: 2,
                  style: pw.TextStyle(fontFallback: [pw.Font.helvetica()], 
                    font: boldFont,
                    fontSize: largeText ? (data.isLarge ? 11 : 11.5) : (data.isLarge ? 10 : 10.5),
                    height: 1.15,
                  ),
                ),
              ),
              pw.Container(
                width: 82,
                height: 22,
                alignment: pw.Alignment.center,
                decoration: pw.BoxDecoration(
                  color: innerBoxBg,
                  borderRadius: const pw.BorderRadius.all(pw.Radius.circular(4)),
                  border: pw.Border.all(color: PdfColors.grey700, width: 0.8),
                ),
                child: pw.FittedBox(
                  fit: pw.BoxFit.scaleDown,
                  child: pw.Text(
                    data.value,
                    style: pw.TextStyle(fontFallback: [pw.Font.helvetica()], font: boldFont, fontSize: 11),
                  ),
                ),
              ),
            ],
          ),
        ),
        pw.Positioned(
          top: 0,
          right: data.isLarge ? 50 : 6,
          child: pw.Container(
            width: 17,
            height: 17,
            alignment: pw.Alignment.center,
            decoration: pw.BoxDecoration(
              color: bgColor,
              borderRadius: const pw.BorderRadius.all(pw.Radius.circular(3)),
              border: pw.Border.all(color: PdfColors.grey800, width: 0.9),
            ),
            child: pw.Text(
              data.number,
              style: pw.TextStyle(fontFallback: [pw.Font.helvetica()], font: boldFont, fontSize: largeText ? 11 : 10),
            ),
          ),
        ),
      ],
    );
  }

  // RTL documents need LTR isolation for numeric dates and clocks.
  static final RegExp _dateTimeCellPattern = RegExp(
    r'^(?:[0-9]{4}[-/][0-9]{1,2}[-/][0-9]{1,2}|[0-9]{1,2}[-/][0-9]{1,2}[-/][0-9]{4})(?:[ T][0-9]{1,2}:[0-9]{2}(?::[0-9]{2})?)?$',
  );

  static bool isDateTimeCell(String value) =>
      _dateTimeCellPattern.hasMatch(value.trim());

  static pw.Widget _tableValueText(
    String cell, {
    required pw.Font font,
    required double fontSize,
  }) {
    final text = pw.Text(
      cell,
      textAlign: pw.TextAlign.center,
      style: pw.TextStyle(
        fontFallback: [pw.Font.helvetica()],
        font: font,
        fontSize: fontSize,
      ),
    );
    // Keep financial values (including a leading له/عليه balance label)
    // on one line. Scale only when the actual cell width requires it.
    final numericText = cell
        .replaceAll('له', '')
        .replaceAll('عليه', '')
        .replaceAll('ريال', '')
        .replaceAll(',', '')
        .trim();
    final numericCell = numericText.isNotEmpty &&
        double.tryParse(numericText) != null;
    final content = isDateTimeCell(cell)
        ? pw.Directionality(textDirection: pw.TextDirection.ltr, child: text)
        : text;
    return numericCell
        ? pw.FittedBox(fit: pw.BoxFit.scaleDown, child: content)
        : content;
  }

  static pw.Widget _buildOfficialTable({
    required List<String> columns,
    required List<List<String>> rows,
    List<String>? footerRow,
    List<double>? columnWidthWeights,
    required pw.Font font,
    required pw.Font boldFont,
    required double cellFontSize,
    required double cellVerticalPadding,
  }) {
    final visualWidths = columnWidthWeights == null
        ? null
        : columnWidthWeights.reversed.toList(growable: false);
    return pw.Table(
      columnWidths: visualWidths == null
          ? null
          : {
              for (var i = 0; i < visualWidths.length && i < columns.length; i++)
                i: pw.FlexColumnWidth(visualWidths[i]),
            },
      border: pw.TableBorder.all(color: PdfColors.black, width: 0.8),
      defaultVerticalAlignment: pw.TableCellVerticalAlignment.middle,
      children: [
        pw.TableRow(
          repeat: true,
          decoration: const pw.BoxDecoration(color: tableHeaderBg),
          // PDF Table lays out its children from left to right even when
          // the surrounding document text direction is RTL. Reverse the
          // display order here so the first logical column appears at the
          // right edge of the printed table.
          children: columns
              .reversed
              .map(
                (col) => pw.Container(
                  constraints: const pw.BoxConstraints(minHeight: 32),
                  padding: pw.EdgeInsets.symmetric(
                    horizontal: 3,
                    vertical: cellVerticalPadding,
                  ),
                  alignment: pw.Alignment.center,
                  child: pw.Text(
                    col,
                    textAlign: pw.TextAlign.center,
                    style: pw.TextStyle(fontFallback: [pw.Font.helvetica()], 
                      font: boldFont,
                      fontSize: cellFontSize,
                      height: 1.15,
                    ),
                  ),
                ),
              )
              .toList(),
        ),
        ...rows.map(
          (row) => pw.TableRow(
            // Keep each cell attached to its original heading while rendering
            // the table visually from right to left.
            children: row
                .reversed
                .map(
                  (cell) => pw.Container(
                    constraints: const pw.BoxConstraints(minHeight: 24),
                    padding: pw.EdgeInsets.symmetric(
                      horizontal: 3,
                      vertical: cellVerticalPadding,
                    ),
                    alignment: pw.Alignment.center,
                    child: _tableValueText(cell, font: font, fontSize: cellFontSize),
                  ),
                )
                .toList(),
          ),
        ),
        if (footerRow != null)
          pw.TableRow(
            decoration: const pw.BoxDecoration(color: tableHeaderBg),
            children: List.generate(
              columns.length,
              (index) => pw.Container(
                constraints: const pw.BoxConstraints(minHeight: 24),
                padding: pw.EdgeInsets.symmetric(
                  horizontal: 3,
                  vertical: cellVerticalPadding,
                ),
                alignment: pw.Alignment.center,
                child: _tableValueText(
                  index < footerRow.length
                      ? footerRow[footerRow.length - 1 - index]
                      : '',
                  font: boldFont,
                  fontSize: cellFontSize,
                ),
              ),
            ),
          ),
      ],
    );
  }

  static pw.Widget _buildOfficialSignatures(
    pw.Font boldFont, {
    required String managerName,
    required String thirdLabel,
    Uint8List? signatureBytes,
    required bool largeText,
  }) {
    final style = pw.TextStyle(
      fontFallback: [pw.Font.helvetica()],
      font: boldFont,
      fontSize: largeText ? 12.5 : 11.5,
    );
    final reviewer = managerName.trim().isEmpty
        ? 'مراجعة المدير: ....................'
        : 'مراجعة المدير: ${managerName.trim()}';
    return pw.Row(
      crossAxisAlignment: pw.CrossAxisAlignment.start,
      children: [
        pw.Expanded(
          child: pw.Text('إعداد تطبيق منظومة.', style: style),
        ),
        pw.Expanded(
          child: pw.Text(
            reviewer,
            textDirection: pw.TextDirection.rtl,
            style: style,
          ),
        ),
        pw.Expanded(
          child: pw.Row(
            mainAxisSize: pw.MainAxisSize.min,
            crossAxisAlignment: pw.CrossAxisAlignment.center,
            children: [
              pw.Flexible(child: pw.Text(thirdLabel, style: style)),
              if (signatureBytes != null && signatureBytes.isNotEmpty) ...[
                pw.SizedBox(width: 5),
                pw.Image(
                  pw.MemoryImage(signatureBytes),
                  width: 58,
                  height: 34,
                  fit: pw.BoxFit.contain,
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}
,
    ).hasMatch(cell.trim());
    final content = isDateTimeCell(cell)
        ? pw.Directionality(textDirection: pw.TextDirection.ltr, child: text)
        : text;
    return numericCell
        ? pw.FittedBox(fit: pw.BoxFit.scaleDown, child: content)
        : content;
  }

  static pw.Widget _buildOfficialTable({
    required List<String> columns,
    required List<List<String>> rows,
    List<String>? footerRow,
    List<double>? columnWidthWeights,
    required pw.Font font,
    required pw.Font boldFont,
    required double cellFontSize,
    required double cellVerticalPadding,
  }) {
    final visualWidths = columnWidthWeights == null
        ? null
        : columnWidthWeights.reversed.toList(growable: false);
    return pw.Table(
      columnWidths: visualWidths == null
          ? null
          : {
              for (var i = 0; i < visualWidths.length && i < columns.length; i++)
                i: pw.FlexColumnWidth(visualWidths[i]),
            },
      border: pw.TableBorder.all(color: PdfColors.black, width: 0.8),
      defaultVerticalAlignment: pw.TableCellVerticalAlignment.middle,
      children: [
        pw.TableRow(
          repeat: true,
          decoration: const pw.BoxDecoration(color: tableHeaderBg),
          // PDF Table lays out its children from left to right even when
          // the surrounding document text direction is RTL. Reverse the
          // display order here so the first logical column appears at the
          // right edge of the printed table.
          children: columns
              .reversed
              .map(
                (col) => pw.Container(
                  constraints: const pw.BoxConstraints(minHeight: 32),
                  padding: pw.EdgeInsets.symmetric(
                    horizontal: 3,
                    vertical: cellVerticalPadding,
                  ),
                  alignment: pw.Alignment.center,
                  child: pw.Text(
                    col,
                    textAlign: pw.TextAlign.center,
                    style: pw.TextStyle(fontFallback: [pw.Font.helvetica()], 
                      font: boldFont,
                      fontSize: cellFontSize,
                      height: 1.15,
                    ),
                  ),
                ),
              )
              .toList(),
        ),
        ...rows.map(
          (row) => pw.TableRow(
            // Keep each cell attached to its original heading while rendering
            // the table visually from right to left.
            children: row
                .reversed
                .map(
                  (cell) => pw.Container(
                    constraints: const pw.BoxConstraints(minHeight: 24),
                    padding: pw.EdgeInsets.symmetric(
                      horizontal: 3,
                      vertical: cellVerticalPadding,
                    ),
                    alignment: pw.Alignment.center,
                    child: _tableValueText(cell, font: font, fontSize: cellFontSize),
                  ),
                )
                .toList(),
          ),
        ),
        if (footerRow != null)
          pw.TableRow(
            decoration: const pw.BoxDecoration(color: tableHeaderBg),
            children: List.generate(
              columns.length,
              (index) => pw.Container(
                constraints: const pw.BoxConstraints(minHeight: 24),
                padding: pw.EdgeInsets.symmetric(
                  horizontal: 3,
                  vertical: cellVerticalPadding,
                ),
                alignment: pw.Alignment.center,
                child: _tableValueText(
                  index < footerRow.length
                      ? footerRow[footerRow.length - 1 - index]
                      : '',
                  font: boldFont,
                  fontSize: cellFontSize,
                ),
              ),
            ),
          ),
      ],
    );
  }

  static pw.Widget _buildOfficialSignatures(
    pw.Font boldFont, {
    required String managerName,
    required String thirdLabel,
    Uint8List? signatureBytes,
    required bool largeText,
  }) {
    final style = pw.TextStyle(
      fontFallback: [pw.Font.helvetica()],
      font: boldFont,
      fontSize: largeText ? 12.5 : 11.5,
    );
    final reviewer = managerName.trim().isEmpty
        ? 'مراجعة المدير: ....................'
        : 'مراجعة المدير: ${managerName.trim()}';
    return pw.Row(
      crossAxisAlignment: pw.CrossAxisAlignment.start,
      children: [
        pw.Expanded(
          child: pw.Text('إعداد تطبيق منظومة.', style: style),
        ),
        pw.Expanded(
          child: pw.Text(
            reviewer,
            textDirection: pw.TextDirection.rtl,
            style: style,
          ),
        ),
        pw.Expanded(
          child: pw.Row(
            mainAxisSize: pw.MainAxisSize.min,
            crossAxisAlignment: pw.CrossAxisAlignment.center,
            children: [
              pw.Flexible(child: pw.Text(thirdLabel, style: style)),
              if (signatureBytes != null && signatureBytes.isNotEmpty) ...[
                pw.SizedBox(width: 5),
                pw.Image(
                  pw.MemoryImage(signatureBytes),
                  width: 58,
                  height: 34,
                  fit: pw.BoxFit.contain,
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}
