import 'package:flutter_test/flutter_test.dart';
import 'package:saqia_station/services/backup_account_scope.dart';

void main() {
  group('resolveFirebaseBackupUid', () {
    test('uses the currently authenticated UID for a fresh task', () {
      expect(
        resolveFirebaseBackupUid(currentUid: 'uid-current', queuedUid: null),
        'uid-current',
      );
    });

    test('accepts a queued UID only when it matches the current session', () {
      expect(
        resolveFirebaseBackupUid(
          currentUid: 'uid-current',
          queuedUid: 'uid-current',
        ),
        'uid-current',
      );
    });

    test('rejects a stale queued UID after the user changes account', () {
      expect(
        () => resolveFirebaseBackupUid(
          currentUid: 'uid-new',
          queuedUid: 'uid-old',
        ),
        throwsStateError,
      );
    });

    test('does not upload to a queued UID when the current session is absent', () {
      expect(
        () => resolveFirebaseBackupUid(
          currentUid: null,
          queuedUid: 'uid-old',
        ),
        throwsStateError,
      );
    });

    test('returns null when neither current nor queued UID exists', () {
      expect(
        resolveFirebaseBackupUid(currentUid: null, queuedUid: null),
        isNull,
      );
    });
  });
}
