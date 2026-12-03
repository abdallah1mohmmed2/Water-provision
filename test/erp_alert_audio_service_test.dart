import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:saqia_station/services/erp_alert_audio_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(ErpAlertAudioService.resetForTesting);

  group('first-launch promotion', () {
    test('retries welcome after an older version recorded a failed attempt', () async {
      final temp = await Directory.systemTemp.createTemp('saqia_erp_audio_test');
      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, (call) async => temp.path);
      final markerFolder = Directory('${temp.path}/erp_alert_audio_state');
      await markerFolder.create(recursive: true);
      await File('${markerFolder.path}/welcome_promo_v1').writeAsString('played');
      var playerCalls = 0;
      ErpAlertAudioService.playerForTesting = (clips) async {
        playerCalls++;
        expect(clips, ['welcome_promo']);
        return true;
      };
      try {
        expect(await ErpAlertAudioService.welcomeOnce(enabled: true), isTrue);
        expect(playerCalls, 1);
        expect(await File('${markerFolder.path}/welcome_promo_v3').readAsString(), 'played');
      } finally {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
        await temp.delete(recursive: true);
      }
    });

    test('retries after failed playback and ignores stale v2 marker', () async {
      final temp = await Directory.systemTemp.createTemp('saqia_erp_audio_test');
      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, (call) async => temp.path);
      final markerFolder = Directory('${temp.path}/erp_alert_audio_state');
      await markerFolder.create(recursive: true);
      await File('${markerFolder.path}/welcome_promo_v2').writeAsString('played');
      var attempts = 0;
      ErpAlertAudioService.playerForTesting = (clips) async {
        attempts++;
        expect(clips, ['welcome_promo']);
        return attempts > 1;
      };
      try {
        expect(await ErpAlertAudioService.welcomeOnce(enabled: true), isFalse);
        expect(await File('${markerFolder.path}/welcome_promo_v3').exists(), isFalse);
        expect(await ErpAlertAudioService.welcomeOnce(enabled: true), isTrue);
        expect(attempts, 2);
        expect(await File('${markerFolder.path}/welcome_promo_v3').readAsString(), 'played');
      } finally {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
        await temp.delete(recursive: true);
      }
    });

    test('concurrent startup calls play the promotion only once', () async {
      final temp = await Directory.systemTemp.createTemp('saqia_erp_audio_test');
      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, (call) async => temp.path);
      var playerCalls = 0;
      ErpAlertAudioService.playerForTesting = (clips) async {
        playerCalls++;
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(clips, ['welcome_promo']);
        return true;
      };
      try {
        final results = await Future.wait([
          ErpAlertAudioService.welcomeOnce(enabled: true),
          ErpAlertAudioService.welcomeOnce(enabled: true),
        ]);
        expect(playerCalls, 1);
        expect(results.where((played) => played).length, 1);
        expect(await ErpAlertAudioService.welcomeOnce(enabled: true), isFalse);
      } finally {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
        await temp.delete(recursive: true);
      }
    });
  });

  group('ERP number clip sequences', () {
    test('uses recorded 1..99 clips', () {
      expect(ErpAlertAudioService.numberClips(1), ['num_1']);
      expect(ErpAlertAudioService.numberClips(99), ['num_99']);
    });

    test('uses hundred clips and remainder', () {
      expect(ErpAlertAudioService.numberClips(100), ['hundred_1']);
      expect(ErpAlertAudioService.numberClips(105), ['hundred_1', 'num_5']);
      expect(ErpAlertAudioService.numberClips(999), ['hundred_9', 'num_99']);
    });

    test('uses special thousand clips and remainder', () {
      expect(ErpAlertAudioService.numberClips(1000), ['thousand_1']);
      expect(ErpAlertAudioService.numberClips(2000), ['thousand_2']);
      expect(ErpAlertAudioService.numberClips(3000), ['num_3', 'thousand_unit']);
      expect(ErpAlertAudioService.numberClips(1234), ['thousand_1', 'hundred_2', 'num_34']);
      expect(ErpAlertAudioService.numberClips(12000), ['num_12', 'thousand_unit']);
      expect(ErpAlertAudioService.numberClips(100000), ['hundred_1', 'thousand_unit']);
    });

    test('large values use TTS segment', () {
      expect(ErpAlertAudioService.numberClips(1000000), ['tts:1000000']);
    });
  });

  group('oil reminder interval', () {
    final base = DateTime(2026, 11, 29, 9);

    test('first reminder and exact three-hour boundary are due', () {
      expect(ErpAlertAudioService.isOilReminderDue(null, base), isTrue);
      expect(
        ErpAlertAudioService.isOilReminderDue(base, base.add(const Duration(hours: 3))),
        isTrue,
      );
    });

    test('reminder is suppressed before three hours and after clock rollback', () {
      expect(
        ErpAlertAudioService.isOilReminderDue(base, base.add(const Duration(hours: 2, minutes: 59))),
        isFalse,
      );
      expect(
        ErpAlertAudioService.isOilReminderDue(base, base.subtract(const Duration(minutes: 5))),
        isFalse,
      );
    });
  });

  group('ERP alert phrase sequences', () {
    test('diesel remaining amount and liter unit', () {
      expect(ErpAlertAudioService.dieselRemainingSequence(23), [
        'diesel_rem_prefix', 'num_23', 'liter',
      ]);
    });

    test('fractional diesel stock is read through TTS fallback', () {
      expect(ErpAlertAudioService.dieselRemainingSequence(2.5), [
        'diesel_rem_prefix', 'tts:2.5', 'liter',
      ]);
    });

    test('irrigation duration includes only nonzero units', () {
      expect(ErpAlertAudioService.irrigationDurationSequence(65), [
        'total_duration_prefix', 'num_1', 'hour_unit', 'num_5', 'minute_unit',
      ]);
      expect(ErpAlertAudioService.irrigationDurationSequence(45), [
        'total_duration_prefix', 'num_45', 'minute_unit',
      ]);
      expect(ErpAlertAudioService.irrigationDurationSequence(120), [
        'total_duration_prefix', 'num_2', 'hour_unit',
      ]);
    });

    test('receipt and expense read the amount with correct prefix', () {
      expect(ErpAlertAudioService.moneySequence(receipt: true, amount: 120), [
        'receipt_prefix', 'hundred_1', 'num_20', 'riyal',
      ]);
      expect(ErpAlertAudioService.moneySequence(receipt: false, amount: 45), [
        'expense_prefix', 'num_45', 'riyal',
      ]);
      expect(ErpAlertAudioService.moneySequence(receipt: true, amount: 0), [
        'receipt_prefix', 'tts:0', 'riyal',
      ]);
    });

    test('player receives clip list and sound-disabled alerts are skipped', () async {
      List<String>? received;
      ErpAlertAudioService.playerForTesting = (clips) async {
        received = clips;
        return true;
      };
      expect(await ErpAlertAudioService.conflictOwner(enabled: true), isTrue);
      expect(received, ['conflict_owner']);
      expect(await ErpAlertAudioService.endBeforeStart(enabled: false), isFalse);
    });

    test('each ERP alert can be independently muted without invoking playback', () async {
      var playerCalls = 0;
      ErpAlertAudioService.playerForTesting = (clips) async {
        playerCalls++;
        return true;
      };

      expect(await ErpAlertAudioService.announceDieselRemaining(20, enabled: false), isFalse);
      expect(await ErpAlertAudioService.announceDuration(60, enabled: false), isFalse);
      expect(await ErpAlertAudioService.conflictOwner(enabled: false), isFalse);
      expect(await ErpAlertAudioService.endBeforeStart(enabled: false), isFalse);
      expect(await ErpAlertAudioService.announceReceipt(100, enabled: false), isFalse);
      expect(await ErpAlertAudioService.announceDisbursement(100, enabled: false), isFalse);
      expect(await ErpAlertAudioService.announceExpense(100, enabled: false), isFalse);
      expect(await ErpAlertAudioService.workerSalaryRequired(enabled: false), isFalse);
      expect(await ErpAlertAudioService.partnerShareRequired(enabled: false), isFalse);
      expect(await ErpAlertAudioService.oilChangeAlert(enabled: false), isFalse);
      expect(await ErpAlertAudioService.welcomeOnce(enabled: false), isFalse);
      expect(playerCalls, 0);
    });
  });
}
