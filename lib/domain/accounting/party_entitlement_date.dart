class PartyEntitlementDate {
  const PartyEntitlementDate._();

  static bool isEligible({
    required DateTime? startDate,
    required DateTime transactionDate,
  }) {
    if (startDate == null) return true;
    final startDay = DateTime(startDate.year, startDate.month, startDate.day);
    final transactionDay = DateTime(
      transactionDate.year,
      transactionDate.month,
      transactionDate.day,
    );
    return !transactionDay.isBefore(startDay);
  }
}
