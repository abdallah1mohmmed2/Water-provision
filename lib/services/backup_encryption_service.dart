import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

/// Password-portable authenticated package for a SQLite snapshot.
///
/// Format v1 is a fixed metadata header followed by independent AES-256-GCM
/// chunks. Chunking avoids loading the entire station database into RAM.
class BackupEncryptionService {
  BackupEncryptionService({Random? random}) : _random = random ?? Random.secure();

  final Random _random;
  static const magic = 'SAQIAE01';
  static const formatVersion = 1;

  /// Detects legacy encrypted backups while new backups use plain SQLite.
  static Future<bool> isEncryptedBackup(File file) async {
    if (!await file.exists() || await file.length() < magic.length) return false;
    final handle = await file.open(mode: FileMode.read);
    try {
      final prefix = await handle.read(magic.length);
      return prefix.length == magic.length && utf8.decode(prefix, allowMalformed: true) == magic;
    } finally { await handle.close(); }
  }
  static const iterations = 310000;
  static const chunkSize = 1024 * 1024;
  static const minimumPasswordLength = 12;
  static const _saltLength = 16;

  final AesGcm _aes = AesGcm.with256bits();
  final Pbkdf2 _kdf = Pbkdf2(
    macAlgorithm: Hmac.sha256(),
    iterations: iterations,
    bits: 256,
  );

  Uint8List _randomBytes(int length) =>
      Uint8List.fromList(List<int>.generate(length, (_) => _random.nextInt(256)));

  Uint8List _uint16(int value) {
    final data = ByteData(2)..setUint16(0, value, Endian.big);
    return data.buffer.asUint8List();
  }

  Uint8List _uint32(int value) {
    final data = ByteData(4)..setUint32(0, value, Endian.big);
    return data.buffer.asUint8List();
  }

  Uint8List _uint64(int value) {
    final data = ByteData(8)..setUint64(0, value, Endian.big);
    return data.buffer.asUint8List();
  }

  int _readUint(List<int> bytes) {
    final data = ByteData.sublistView(Uint8List.fromList(bytes));
    switch (bytes.length) {
      case 2:
        return data.getUint16(0, Endian.big);
      case 4:
        return data.getUint32(0, Endian.big);
      case 8:
        return data.getUint64(0, Endian.big);
      default:
        throw StateError('حقل رقمي غير صالح في حزمة النسخة');
    }
  }

  Future<SecretKey> _derive(String password, List<int> salt) =>
      _kdf.deriveKeyFromPassword(password: password, nonce: salt);

  Future<Map<String, Object>> encryptDatabase({
    required File source,
    required File destination,
    required String password,
    required String stationUuid,
    required String systemType,
  }) async {
    _validatePassword(password);
    const allowedTypes = {'diesel', 'solar', 'equivalent_hybrid'};
    if (!allowedTypes.contains(systemType)) {
      throw StateError('نوع المنظومة غير صالح لتشفير النسخة');
    }
    final uuidBytes = utf8.encode(stationUuid);
    final typeBytes = utf8.encode(systemType);
    if (uuidBytes.isEmpty || uuidBytes.length > 65535 || typeBytes.length > 255) {
      throw StateError('بيانات هوية النسخة غير صالحة');
    }
    if (!await source.exists()) throw StateError('ملف SQLite الأصلي غير موجود');
    final totalLength = await source.length();
    if (totalLength <= 0) throw StateError('ملف SQLite فارغ');

    final salt = _randomBytes(_saltLength);
    final iterationBytes = _uint32(iterations);
    final uuidLength = _uint16(uuidBytes.length);
    final typeLength = Uint8List.fromList([typeBytes.length]);
    final totalBytes = _uint64(totalLength);
    final chunkBytes = _uint32(chunkSize);
    final headerBuilder = BytesBuilder(copy: false)
      ..add(utf8.encode(magic))
      ..add(salt)
      ..add(iterationBytes)
      ..add(uuidLength)
      ..add(uuidBytes)
      ..add(typeLength)
      ..add(typeBytes)
      ..add(totalBytes)
      ..add(chunkBytes);
    final header = headerBuilder.takeBytes();
    final key = await _derive(password, salt);

    final input = await source.open(mode: FileMode.read);
    final output = await destination.open(mode: FileMode.write);
    var remaining = totalLength;
    var index = 0;
    var successful = false;
    try {
      await output.writeFrom(header);
      while (remaining > 0) {
        final clear = await input.read(min(chunkSize, remaining));
        if (clear.isEmpty) throw StateError('انتهى ملف SQLite قبل اكتمال قراءته');
        final aad = Uint8List.fromList([
          ...header,
          ..._uint64(index),
          ..._uint32(clear.length),
        ]);
        final box = await _aes.encrypt(
          clear,
          secretKey: key,
          nonce: _aes.newNonce(),
          aad: aad,
        );
        await output.writeFrom(_uint32(clear.length));
        await output.writeFrom(box.concatenation());
        remaining -= clear.length;
        index++;
      }
      await output.flush();
      successful = true;
    } finally {
      await input.close();
      await output.close();
      if (!successful && await destination.exists()) await destination.delete();
    }
    return {
      'station_uuid': stationUuid,
      'system_type': systemType,
      'plain_bytes': totalLength,
      'encrypted_bytes': await destination.length(),
      'format_version': formatVersion,
      'chunk_count': index,
    };
  }

  Future<Map<String, Object>> decryptDatabase({
    required File source,
    required File destination,
    required String password,
    String? expectedStationUuid,
    String? expectedSystemType,
  }) async {
    _validatePassword(password);
    if (!await source.exists()) throw StateError('ملف النسخة المشفرة غير موجود');
    final input = await source.open(mode: FileMode.read);
    RandomAccessFile? output;
    var successful = false;
    try {
      final magicBytes = await _readExact(input, utf8.encode(magic).length);
      if (utf8.decode(magicBytes) != magic) {
        throw StateError('صيغة ملف النسخة المشفرة غير معروفة');
      }
      final salt = await _readExact(input, _saltLength);
      final iterationCount = _readUint(await _readExact(input, 4));
      if (iterationCount < 100000 || iterationCount > 2000000) {
        throw StateError('إعداد اشتقاق المفتاح في النسخة غير آمن أو غير صالح');
      }
      final uuidLength = _readUint(await _readExact(input, 2));
      if (uuidLength == 0 || uuidLength > 65535) throw StateError('هوية المحطة داخل النسخة غير صالحة');
      final uuidBytes = await _readExact(input, uuidLength);
      final typeLength = (await _readExact(input, 1)).single;
      if (typeLength == 0) throw StateError('نوع المنظومة داخل النسخة غير صالح');
      final typeBytes = await _readExact(input, typeLength);
      final totalLength = _readUint(await _readExact(input, 8));
      final storedChunkSize = _readUint(await _readExact(input, 4));
      if (totalLength <= 0 || storedChunkSize != chunkSize) {
        throw StateError('حجم أو تقسيم بيانات النسخة غير صالح');
      }
      final stationUuid = utf8.decode(uuidBytes);
      final systemType = utf8.decode(typeBytes);
      const allowedTypes = {'diesel', 'solar', 'equivalent_hybrid'};
      if (!allowedTypes.contains(systemType)) throw StateError('نوع المنظومة في النسخة غير معروف');
      // stationUuid is descriptive backup metadata only; it is not an
      // authorization gate and does not prevent restore on another device.
      if (expectedSystemType != null && systemType != expectedSystemType) {
        throw StateError('هذه النسخة تخص منظومة $systemType ولا تطابق $expectedSystemType');
      }

      final headerBuilder = BytesBuilder(copy: false)
        ..add(magicBytes)
        ..add(salt)
        ..add(_uint32(iterationCount))
        ..add(_uint16(uuidLength))
        ..add(uuidBytes)
        ..add(Uint8List.fromList([typeLength]))
        ..add(typeBytes)
        ..add(_uint64(totalLength))
        ..add(_uint32(storedChunkSize));
      final header = headerBuilder.takeBytes();
      final key = await Pbkdf2(
        macAlgorithm: Hmac.sha256(),
        iterations: iterationCount,
        bits: 256,
      ).deriveKeyFromPassword(password: password, nonce: salt);

      output = await destination.open(mode: FileMode.write);
      var remaining = totalLength;
      var index = 0;
      while (remaining > 0) {
        final blockLength = _readUint(await _readExact(input, 4));
        final expectedBlock = min(chunkSize, remaining);
        if (blockLength != expectedBlock) {
          throw StateError('تسلسل أجزاء النسخة المشفرة غير سليم');
        }
        final packed = await _readExact(input, _aes.nonceLength + blockLength + _aes.macAlgorithm.macLength);
        final box = SecretBox.fromConcatenation(
          packed,
          nonceLength: _aes.nonceLength,
          macLength: _aes.macAlgorithm.macLength,
          copy: false,
        );
        final aad = Uint8List.fromList([
          ...header,
          ..._uint64(index),
          ..._uint32(blockLength),
        ]);
        final clear = await _aes.decrypt(box, secretKey: key, aad: aad);
        if (clear.length != blockLength) throw StateError('حجم الجزء المفكوك غير مطابق');
        await output.writeFrom(clear);
        remaining -= clear.length;
        index++;
      }
      if (await input.position() != await input.length()) {
        throw StateError('النسخة المشفرة تحتوي بيانات زائدة أو ملحقة');
      }
      await output.flush();
      successful = true;
      return {
        'station_uuid': stationUuid,
        'system_type': systemType,
        'plain_bytes': totalLength,
        'format_version': formatVersion,
        'chunk_count': index,
      };
    } catch (e) {
      if (e is StateError) rethrow;
      throw StateError('فشل فك التشفير أو التحقق من كلمة المرور: $e');
    } finally {
      await output?.close();
      await input.close();
      if (!successful && await destination.exists()) await destination.delete();
    }
  }

  Future<Uint8List> _readExact(RandomAccessFile file, int length) async {
    final bytes = await file.read(length);
    if (bytes.length != length) throw StateError('ملف النسخة مبتور أو غير مكتمل');
    return bytes;
  }

  void _validatePassword(String password) {
    if (password.length < minimumPasswordLength) {
      throw StateError('كلمة مرور النسخة يجب أن تكون 12 حرفًا على الأقل');
    }
  }
}
