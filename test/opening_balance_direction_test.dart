import 'package:flutter_test/flutter_test.dart';
import 'package:water_provision/domain/accounting/opening_balance_direction.dart';

void main() {
  group('signedOpeningBalanceForParty', () {
    test('beneficiary direction follows beneficiary balance convention', () {
      expect(signedOpeningBalanceForParty(partyKind: 'beneficiary', amount: 1200, direction: 'عليه'), 1200);
      expect(signedOpeningBalanceForParty(partyKind: 'beneficiary', amount: 1200, direction: 'له'), -1200);
    });

    test('worker and partner direction follows personal ledger convention', () {
      for (final kind in ['worker', 'partner']) {
        expect(signedOpeningBalanceForParty(partyKind: kind, amount: 850, direction: 'له'), 850);
        expect(signedOpeningBalanceForParty(partyKind: kind, amount: 850, direction: 'عليه'), -850);
      }
    });

    test('zero remains zero regardless of direction', () {
      for (final kind in ['beneficiary', 'worker', 'partner']) {
        expect(signedOpeningBalanceForParty(partyKind: kind, amount: 0, direction: 'له'), 0);
        expect(signedOpeningBalanceForParty(partyKind: kind, amount: 0, direction: 'عليه'), 0);
      }
    });

    test('rejects negative amounts and unsupported values', () {
      expect(() => signedOpeningBalanceForParty(partyKind: 'worker', amount: -1, direction: 'له'), throwsArgumentError);
      expect(() => signedOpeningBalanceForParty(partyKind: 'worker', amount: 1, direction: 'مدفوع'), throwsArgumentError);
      expect(() => signedOpeningBalanceForParty(partyKind: 'customer', amount: 1, direction: 'له'), throwsArgumentError);
    });
  });
}
