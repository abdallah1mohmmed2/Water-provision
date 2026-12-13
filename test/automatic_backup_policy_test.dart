import 'package:flutter_test/flutter_test.dart';
import 'package:saqia_station/services/automatic_backup_policy.dart';

void main() {
  const policy = AutomaticBackupPolicy();
  final now = DateTime.utc(2026, 12, 4, 12);

  test('no pending data means no automatic backup is due', () {
    expect(policy.isDue(dirtySinceUtc: null, nowUtc: now), isFalse);
  });

  test('waits three hours from the first unbacked change', () {
    final dirty = now.subtract(const Duration(hours: 3));
    expect(policy.isDue(dirtySinceUtc: dirty, nowUtc: now), isTrue);
    expect(
      policy.isDue(
        dirtySinceUtc: now.subtract(const Duration(hours: 2, minutes: 59)),
        nowUtc: now,
      ),
      isFalse,
    );
  });

  test('edits do not reset the persisted first-dirty timestamp', () {
    final firstChange = now.subtract(const Duration(hours: 4));
    // The policy receives the persisted first timestamp, not the latest edit.
    expect(policy.isDue(dirtySinceUtc: firstChange, nowUtc: now), isTrue);
  });

  test('clock moving before dirty timestamp is not due', () {
    expect(
      policy.isDue(
        dirtySinceUtc: now.add(const Duration(minutes: 1)),
        nowUtc: now,
      ),
      isFalse,
    );
  });
}
