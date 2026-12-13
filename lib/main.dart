import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import 'features/app.dart';
import 'services/automatic_drive_backup.dart';
import 'firebase/station_firebase_config.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Firebase activation uses only this station build configuration.
  // Missing/failed configuration leaves the Android access gate locked.
  if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
    final options = StationFirebaseConfig.androidOptions;
    if (options != null) {
      try {
        await Firebase.initializeApp(options: options);
      } catch (_) {
        // Render the locked gate with a recovery message instead of crashing.
      }
    }
  }

  if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
    try {
      await AutomaticDriveBackupScheduler.initializeAndSchedule();
    } catch (_) {
      // A scheduler initialization issue must not lock users out of the local app.
    }
  }

  runApp(const SaqiaApp());
}
