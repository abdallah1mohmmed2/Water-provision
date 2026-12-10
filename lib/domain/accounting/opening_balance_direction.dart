/// Converts the person's opening-balance direction into the existing ledger sign.
/// Beneficiary balances are positive when the beneficiary owes the station;
/// worker/partner balances are positive when the station owes the person.
int signedOpeningBalanceForParty({
  required String partyKind,
  required int amount,
  required String direction,
}) {
  if (amount < 0) throw ArgumentError('مبلغ الرصيد الافتتاحي لا يمكن أن يكون سالبًا');
  if (!{'له', 'عليه'}.contains(direction)) {
    throw ArgumentError('طبيعة الرصيد الافتتاحي غير صالحة');
  }
  if (!{'beneficiary', 'worker', 'partner'}.contains(partyKind)) {
    throw ArgumentError('نوع الحساب غير مدعوم');
  }
  if (amount == 0) return 0;
  final personIsCreditor = direction == 'له';
  final positive = partyKind == 'beneficiary' ? !personIsCreditor : personIsCreditor;
  return positive ? amount : -amount;
}
