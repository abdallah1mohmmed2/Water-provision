import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:saqia_station/services/backup_encryption_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  late BackupEncryptionService service;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('saqia_backup_crypto');
    service = BackupEncryptionService(random: Random(17));
  });

  tearDown(() async {
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  test('encrypted backup round-trips across multiple authenticated chunks', () async {
    final source = File('${temp.path}/station.db');
    final encrypted = File('${temp.path}/station.saqia');
    final restored = File('${temp.path}/restored.db');
    final original = List<int>.generate(
      BackupEncryptionService.chunkSize + 37,
      (i) => (i * 31) % 256,
    );
    await source.writeAsBytes(original);

    final metadata = await service.encryptDatabase(
      source: source,
      destination: encrypted,
      password: 'a long backup password 2026',
      stationUuid: 'station-test-uuid',
      systemType: 'equivalent_hybrid',
    );
    expect(metadata['chunk_count'], 2);
    expect(await encrypted.length(), greaterThan(await source.length()));

    final restoredMeta = await service.decryptDatabase(
      source: encrypted,
      destination: restored,
      password: 'a long backup password 2026',
      expectedStationUuid: 'station-test-uuid',
      expectedSystemType: 'equivalent_hybrid',
    );
    expect(restoredMeta['system_type'], 'equivalent_hybrid');
    expect(await restored.readAsBytes(), original);
    expect(await BackupEncryptionService.isEncryptedBackup(encrypted), isTrue);
    expect(await BackupEncryptionService.isEncryptedBackup(restored), isFalse);
  });

  test('wrong password rejects, but station UUID does not block restore on another device', () async {
    final source = File('${temp.path}/station.db');
    final encrypted = File('${temp.path}/station.saqia');
    final output = File('${temp.path}/plaintext.db');
    await source.writeAsBytes(List<int>.generate(4096, (i) => i % 255));
    await service.encryptDatabase(
      source: source,
      destination: encrypted,
      password: 'correct secure password',
      stationUuid: 'station-uuid-a',
      systemType: 'solar',
    );

    await expectLater(
      service.decryptDatabase(
        source: encrypted,
        destination: output,
        password: 'incorrect secure password',
        expectedStationUuid: 'station-uuid-a',
      ),
      throwsA(isA<StateError>()),
    );
    expect(await output.exists(), isFalse);

    final restored = await service.decryptDatabase(
      source: encrypted,
      destination: output,
      password: 'correct secure password',
      expectedStationUuid: 'station-uuid-b',
    );
    expect(restored['station_uuid'], 'station-uuid-a');
    expect(await output.exists(), isTrue);
  });

  test('tampered ciphertext is rejected by GCM authentication', () async {
    final source = File('${temp.path}/station.db');
    final encrypted = File('${temp.path}/station.saqia');
    final output = File('${temp.path}/plaintext.db');
    await source.writeAsBytes(List<int>.generate(3000, (i) => i % 251));
    await service.encryptDatabase(
      source: source,
      destination: encrypted,
      password: 'tamper test password',
      stationUuid: 'station-uuid',
      systemType: 'diesel',
    );
    final bytes = await encrypted.readAsBytes();
    bytes[bytes.length - 1] ^= 0x01;
    await encrypted.writeAsBytes(bytes);

    await expectLater(
      service.decryptDatabase(
        source: encrypted,
        destination: output,
        password: 'tamper test password',
        expectedStationUuid: 'station-uuid',
      ),
      throwsA(isA<StateError>()),
    );
    expect(await output.exists(), isFalse);
  });
}
