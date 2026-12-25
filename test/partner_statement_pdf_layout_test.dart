import 'package:flutter_test/flutter_test.dart';
import 'package:saqia_station/services/partner_statement_pdf_layout.dart';

void main() {
  group('partner statement PDF column layout', () {
    test('keeps description width unchanged and trims date slightly', () {
      expect(partnerStatementPdfColumnWidth('description'), 0.85);
      expect(partnerStatementPdfColumnWidth('date'), 0.75);
    });

    test('allocates enough relative width for seven-digit money values', () {
      final widths = partnerStatementPdfColumnWidths(
        ['date', 'description', 'lah', 'alayh', 'balance'],
      );
      expect(widths, [0.75, 0.85, 0.85, 0.85, 0.95]);
      expect(widths[4], greaterThan(widths[2]));
      final numericShare = (widths[2] + widths[3] + widths[4]) /
          widths.reduce((sum, width) => sum + width);
      expect(numericShare, lessThan(0.63));
    });
  });
}
