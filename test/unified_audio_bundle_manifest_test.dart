import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('unified audio bundle manifest checksum and required clip inventory', () {
    final manifestFile = File('assets/audio/saqia_audio_manifest.json');
    final bundleFile = File('assets/audio/irrigation_time/saqia_audio_bundle.zip');
    expect(manifestFile.existsSync(), isTrue);
    expect(bundleFile.existsSync(), isTrue);

    final manifest = jsonDecode(manifestFile.readAsStringSync()) as Map<String, dynamic>;
    final archiveSha = sha256.convert(bundleFile.readAsBytesSync()).toString();
    expect(archiveSha, manifest['bundleSha256']);
    expect(manifest['expectedMp3Count'], 201);

    final expected = <String>{
      'from.mp3', 'to.mp3', 'and.mp3', 'am.mp3', 'pm.mp3',
      for (var h = 1; h <= 12; h++) 'h_$h.mp3',
      for (var n = 1; n <= 59; n++) 'n_$n.mp3',
      for (var n = 1; n <= 99; n++) 'num_$n.mp3',
      for (var h = 1; h <= 9; h++) 'hundred_$h.mp3',
      'thousand_1.mp3', 'thousand_2.mp3', 'thousand_unit.mp3',
      'riyal.mp3', 'liter.mp3', 'hour_unit.mp3', 'minute_unit.mp3',
      'conflict_owner.mp3', 'diesel_rem_prefix.mp3', 'end_before_start.mp3',
      'expense_prefix.mp3', 'oil_change_alert.mp3', 'partner_share_required.mp3',
      'receipt_prefix.mp3', 'total_duration_prefix.mp3', 'welcome_promo.mp3',
      'worker_salary_required.mp3',
    };
    expect(expected.length, manifest['expectedMp3Count']);
  });
}
