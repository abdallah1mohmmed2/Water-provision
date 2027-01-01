/// Ensures a queued backup can only target the Firebase account currently
/// authenticated in this Android application instance.
String? resolveFirebaseBackupUid({
  required String? currentUid,
  required String? queuedUid,
}) {
  final current = currentUid?.trim();
  final queued = queuedUid?.trim();
  if (current == null || current.isEmpty) {
    if (queued != null && queued.isNotEmpty) {
      throw StateError(
        'Firebase session is unavailable; refusing to use a queued account UID.',
      );
    }
    return null;
  }
  if (queued != null && queued.isNotEmpty && queued != current) {
    throw StateError(
      'Firebase account changed after backup was queued; refusing cross-account upload.',
    );
  }
  return current;
}
