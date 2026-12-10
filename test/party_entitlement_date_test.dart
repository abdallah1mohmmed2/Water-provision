import 'package:flutter_test/flutter_test.dart';
import 'package:saqia_station/domain/accounting/party_entitlement_date.dart';

void main() {
  group('PartyEntitlementDate', () {
    test('keeps legacy records eligible when no start date exists', () {
      expect(PartyEntitlementDate.isEligible(startDate: null, transactionDate: DateTime(2020, 1, 1)), isTrue);
    });
    test('rejects transactions before the selected start date', () {
      expect(PartyEntitlementDate.isEligible(startDate: DateTime(2026, 12, 10), transactionDate: DateTime(2026, 12, 9, 23, 59)), isFalse);
    });
    test('allows transactions on the selected start date regardless of time', () {
      expect(PartyEntitlementDate.isEligible(startDate: DateTime(2026, 12, 10), transactionDate: DateTime(2026, 12, 10, 23, 59)), isTrue);
    });
  });
}
