/// Display-only sizing for the individual partner account statement PDF.
/// The description column intentionally retains its existing flex width.
double partnerStatementPdfColumnWidth(String field) {
  switch (field) {
    case 'date': return 0.75;
    case 'description': return 0.85;
    case 'lah':
    case 'alayh': return 0.85;
    case 'balance': return 0.95;
    default: return 1.0;
  }
}

List<double> partnerStatementPdfColumnWidths(List<String> fields) =>
    fields.map(partnerStatementPdfColumnWidth).toList(growable: false);
