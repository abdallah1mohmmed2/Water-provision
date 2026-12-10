import 'package:flutter/foundation.dart';

/// Defines when a pending business-data backup becomes eligible for upload.
/// Eligibility is deliberately separate from upload/authentication so the
/// persisted dirty marker survives offline periods and process restarts.
@immutable
class AutomaticBackupPolicy {
  const AutomaticBackupPolicy({
    this.interval = const Duration(hours: 3),
  });

  final Duration interval;

  bool isDue({
    required DateTime? dirtySinceUtc,
    required DateTime nowUtc,
  }) {
    if (dirtySinceUtc == null) return false;
    final dirty = dirtySinceUtc.toUtc();
    final now = nowUtc.toUtc();
    if (now.isBefore(dirty)) return false;
    return now.difference(dirty) >= interval;
  }
}
