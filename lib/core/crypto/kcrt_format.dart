// Keepcrate storage format v2 ("KCRT"). Spec: FORMAT.md at the repo root.
//
// Design goals (MD/recovery_design.md):
// - Authenticated encryption: a wrong key, a flipped byte, swapped or missing
//   segments, or a part moved into another file all FAIL instead of
//   producing garbage (fixes B-07).
// - Self-describing parts: every stored part carries a header naming its
//   file, position and key, so the file list can be rebuilt from the parts
//   alone (layer 3).
// - Files are encrypted with a random master key; the recovery key is that
//   key written as 24 BIP-39 words (layer 4).
// - Every stored part stays under Telegram's 20 MB bot download limit (B-01),
//   and the sizes are written into each part (B-20).
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as hash;
import 'package:cryptography/cryptography.dart';

import 'bip39_english.dart';

/// Why a KCRT blob could not be opened.
enum KcrtProblem {
  /// Not a KCRT blob at all (wrong magic or version).
  notKcrt,

  /// Made with a different master key (key id mismatch).
  wrongKey,

  /// Authentication failed, data is truncated, or the layout is invalid.
  corrupted,
}

class KcrtException implements Exception {
  KcrtException(this.problem, this.detail);
  final KcrtProblem problem;
  final String detail;
  @override
  String toString() => 'KcrtException(${problem.name}): $detail';
}

/// What a blob holds.
enum KcrtKind { filePart, fileList }

class Kcrt {
  Kcrt._();

  static const List<int> magic = [0x4B, 0x43, 0x52, 0x54]; // "KCRT"
  static const int version = 2;
  static const int headerLength = 76;
  static const int tagLength = 16;
  static const int noncePrefixLength = 7;

  /// Plaintext bytes per segment.
  static const int segmentSize = 1024 * 1024;

  /// Plaintext bytes per stored part: 19 segments. The stored part is then
  /// 19,922,944 + 19 x 16 + 76 + metadata bytes, under 20,000,000.
  static const int partPlainSize = 19 * segmentSize;

  /// Telegram Bot API download limit, with the unit read as 20,000,000 bytes
  /// (the smaller reading of "20MB").
  static const int maxStoredPartBytes = 20000000;

  /// Metadata (name, folder, type, dates) is capped so a part can never
  /// exceed [maxStoredPartBytes].
  static const int maxMetadataBytes = 16 * 1024;

  static const String _infoPartKey = 'keepcrate v2 part key';
  static const String _infoKeyId = 'keepcrate v2 key id';

  static final AesGcm _aes = AesGcm.with256bits();
  static final Random _rng = Random.secure();

  static Uint8List randomBytes(int n) {
    final b = Uint8List(n);
    for (var i = 0; i < n; i++) {
      b[i] = _rng.nextInt(256);
    }
    return b;
  }

  /// A new random 256-bit master key.
  static Uint8List newMasterKey() => randomBytes(32);

  /// 8-byte key identifier: HKDF-SHA256(master, salt = 32 zero bytes,
  /// info = "keepcrate v2 key id"). It reveals nothing about the key and lets
  /// the app tell "different key" apart from "damaged data".
  static Future<Uint8List> keyId(List<int> masterKey) =>
      _hkdf(masterKey, Uint8List(32), _infoKeyId, 8);

  static Future<Uint8List> _hkdf(List<int> ikm, List<int> salt, String info, int length) async {
    final hkdf = Hkdf(hmac: Hmac.sha256(), outputLength: length);
    final key = await hkdf.deriveKey(
      secretKey: SecretKey(List<int>.of(ikm)),
      nonce: salt,
      info: utf8.encode(info),
    );
    return Uint8List.fromList(await key.extractBytes());
  }

  static Uint8List _nonce(List<int> prefix, int segment, {required bool last}) {
    final n = Uint8List(12);
    n.setRange(0, noncePrefixLength, prefix);
    ByteData.sublistView(n).setUint32(7, segment, Endian.big);
    n[11] = last ? 1 : 0;
    return n;
  }

  /// Nonce for the metadata block: segment number 0xFFFFFFFF, final byte 2.
  /// No data segment can use it (data segments end in 0 or 1).
  static Uint8List _metaNonce(List<int> prefix) {
    final n = Uint8List(12);
    n.setRange(0, noncePrefixLength, prefix);
    ByteData.sublistView(n).setUint32(7, 0xFFFFFFFF, Endian.big);
    n[11] = 2;
    return n;
  }

  /// Encrypts one stored part (or a whole file list) into a KCRT blob.
  ///
  /// [plaintext] must be at most [partPlainSize] bytes. [metadata] (JSON-
  /// encodable) is encrypted into the blob; put the file's name, folder and
  /// type there on part 0 so the drive can be rebuilt without the list.
  static Future<Uint8List> encrypt({
    required List<int> masterKey,
    required KcrtKind kind,
    required List<int> fileUid,
    required int partIndex,
    required int partCount,
    required List<int> plaintext,
    Map<String, Object?>? metadata,
  }) async {
    if (fileUid.length != 16) throw ArgumentError('fileUid must be 16 bytes');
    if (partIndex < 0 || partIndex >= partCount) throw ArgumentError('bad part index');
    if (plaintext.length > partPlainSize) throw ArgumentError('part too large');

    final metaPlain = metadata == null ? null : utf8.encode(jsonEncode(metadata));
    if (metaPlain != null && metaPlain.length > maxMetadataBytes) {
      throw ArgumentError('metadata too large');
    }

    final salt = randomBytes(16);
    final prefix = randomBytes(noncePrefixLength);
    final header = PartHeader(
      kind: kind,
      hasMetadata: metaPlain != null,
      keyId: await keyId(masterKey),
      fileUid: Uint8List.fromList(fileUid),
      partIndex: partIndex,
      partCount: partCount,
      segmentSize: segmentSize,
      plainLength: plaintext.length,
      salt: salt,
      noncePrefix: prefix,
    );
    final headerBytes = header.toBytes();
    final key = SecretKey(await _hkdf(masterKey, salt, _infoPartKey, 32));

    final out = BytesBuilder(copy: false)..add(headerBytes);

    if (metaPlain != null) {
      final box = await _aes.encrypt(metaPlain, secretKey: key, nonce: _metaNonce(prefix), aad: headerBytes);
      final sealed = [...box.cipherText, ...box.mac.bytes];
      final len = ByteData(4)..setUint32(0, sealed.length, Endian.big);
      out
        ..add(len.buffer.asUint8List())
        ..add(sealed);
    }

    final segments = header.segmentCount;
    for (var i = 0; i < segments; i++) {
      final start = i * segmentSize;
      final end = min(start + segmentSize, plaintext.length);
      final chunk = plaintext.sublist(start, end);
      final box = await _aes.encrypt(
        chunk,
        secretKey: key,
        nonce: _nonce(prefix, i, last: i == segments - 1),
        aad: headerBytes,
      );
      out
        ..add(box.cipherText)
        ..add(box.mac.bytes);
    }

    final bytes = out.toBytes();
    assert(kind != KcrtKind.filePart || bytes.length <= maxStoredPartBytes);
    return bytes;
  }

  /// Reads just the header (no key needed). Use it to regroup parts when
  /// rebuilding the file list.
  static PartHeader readHeader(List<int> blob) => PartHeader.parse(blob);

  /// Opens a whole blob: checks the key id, authenticates every segment and
  /// the metadata, and checks nothing is missing or extra.
  static Future<OpenedPart> decrypt({required List<int> masterKey, required List<int> blob}) async {
    final header = PartHeader.parse(blob);
    final myId = await keyId(masterKey);
    if (!_equal(myId, header.keyId)) {
      throw KcrtException(KcrtProblem.wrongKey, 'made with a different master key');
    }
    final headerBytes = Uint8List.fromList(blob.sublist(0, headerLength));
    final key = SecretKey(await _hkdf(masterKey, header.salt, _infoPartKey, 32));

    var offset = headerLength;
    Map<String, Object?>? metadata;
    if (header.hasMetadata) {
      if (blob.length < offset + 4) throw KcrtException(KcrtProblem.corrupted, 'truncated metadata length');
      final metaLen = ByteData.sublistView(Uint8List.fromList(blob.sublist(offset, offset + 4))).getUint32(0, Endian.big);
      offset += 4;
      if (metaLen < tagLength || metaLen > maxMetadataBytes + tagLength || blob.length < offset + metaLen) {
        throw KcrtException(KcrtProblem.corrupted, 'bad metadata length');
      }
      final sealed = blob.sublist(offset, offset + metaLen);
      offset += metaLen;
      final plain = await _open(key, sealed, _metaNonce(header.noncePrefix), headerBytes, 'metadata');
      try {
        metadata = (jsonDecode(utf8.decode(plain)) as Map).cast<String, Object?>();
      } catch (e) {
        throw KcrtException(KcrtProblem.corrupted, 'metadata is not JSON');
      }
    }

    final segments = header.segmentCount;
    final expectedEnd = offset + header.plainLength + segments * tagLength;
    if (blob.length != expectedEnd) {
      throw KcrtException(KcrtProblem.corrupted,
          'length ${blob.length} != expected $expectedEnd (truncated or extra data)');
    }

    final out = BytesBuilder(copy: false);
    for (var i = 0; i < segments; i++) {
      final plainLen = min(segmentSize, header.plainLength - i * segmentSize);
      final sealed = blob.sublist(offset, offset + plainLen + tagLength);
      offset += plainLen + tagLength;
      out.add(await _open(key, sealed, _nonce(header.noncePrefix, i, last: i == segments - 1), headerBytes, 'segment $i'));
    }
    return OpenedPart(header: header, metadata: metadata, plaintext: out.toBytes());
  }

  static Future<List<int>> _open(SecretKey key, List<int> sealed, List<int> nonce, List<int> aad, String what) async {
    final cipher = sealed.sublist(0, sealed.length - tagLength);
    final tag = sealed.sublist(sealed.length - tagLength);
    try {
      return await _aes.decrypt(SecretBox(cipher, nonce: nonce, mac: Mac(tag)), secretKey: key, aad: aad);
    } on SecretBoxAuthenticationError {
      throw KcrtException(KcrtProblem.corrupted, '$what failed authentication');
    }
  }

  static bool _equal(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a[i] ^ b[i];
    }
    return diff == 0;
  }
}

/// The 76-byte header at the start of every KCRT blob. All of it is
/// authenticated: every segment and the metadata use it as associated data.
class PartHeader {
  PartHeader({
    required this.kind,
    required this.hasMetadata,
    required this.keyId,
    required this.fileUid,
    required this.partIndex,
    required this.partCount,
    required this.segmentSize,
    required this.plainLength,
    required this.salt,
    required this.noncePrefix,
  });

  final KcrtKind kind;
  final bool hasMetadata;
  final Uint8List keyId; // 8
  final Uint8List fileUid; // 16
  final int partIndex;
  final int partCount;
  final int segmentSize;
  final int plainLength;
  final Uint8List salt; // 16
  final Uint8List noncePrefix; // 7

  int get segmentCount => plainLength == 0 ? 1 : (plainLength + segmentSize - 1) ~/ segmentSize;

  String get fileUidHex => fileUid.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

  Uint8List toBytes() {
    final b = Uint8List(Kcrt.headerLength);
    final d = ByteData.sublistView(b);
    b.setRange(0, 4, Kcrt.magic);
    b[4] = Kcrt.version;
    b[5] = kind == KcrtKind.filePart ? 1 : 2;
    b[6] = hasMetadata ? 1 : 0;
    b[7] = 0;
    b.setRange(8, 16, keyId);
    b.setRange(16, 32, fileUid);
    d.setUint32(32, partIndex, Endian.big);
    d.setUint32(36, partCount, Endian.big);
    d.setUint32(40, segmentSize, Endian.big);
    // Two 32-bit halves instead of setUint64: ByteData's 64-bit accessors
    // are not supported when compiled to JavaScript (web).
    d.setUint32(44, plainLength ~/ 0x100000000, Endian.big);
    d.setUint32(48, plainLength % 0x100000000, Endian.big);
    b.setRange(52, 68, salt);
    b.setRange(68, 75, noncePrefix);
    b[75] = 0;
    return b;
  }

  static PartHeader parse(List<int> blob) {
    if (blob.length < Kcrt.headerLength) {
      throw KcrtException(KcrtProblem.notKcrt, 'shorter than a header');
    }
    final b = Uint8List.fromList(blob.sublist(0, Kcrt.headerLength));
    for (var i = 0; i < 4; i++) {
      if (b[i] != Kcrt.magic[i]) throw KcrtException(KcrtProblem.notKcrt, 'no KCRT magic');
    }
    if (b[4] != Kcrt.version) throw KcrtException(KcrtProblem.notKcrt, 'unknown version ${b[4]}');
    if (b[5] != 1 && b[5] != 2) throw KcrtException(KcrtProblem.corrupted, 'unknown kind ${b[5]}');
    if ((b[6] & ~1) != 0 || b[7] != 0 || b[75] != 0) {
      throw KcrtException(KcrtProblem.corrupted, 'reserved bits set');
    }
    final d = ByteData.sublistView(b);
    final h = PartHeader(
      kind: b[5] == 1 ? KcrtKind.filePart : KcrtKind.fileList,
      hasMetadata: b[6] == 1,
      keyId: b.sublist(8, 16),
      fileUid: b.sublist(16, 32),
      partIndex: d.getUint32(32, Endian.big),
      partCount: d.getUint32(36, Endian.big),
      segmentSize: d.getUint32(40, Endian.big),
      plainLength: d.getUint32(44, Endian.big) * 0x100000000 + d.getUint32(48, Endian.big),
      salt: b.sublist(52, 68),
      noncePrefix: b.sublist(68, 75),
    );
    if (h.segmentSize != Kcrt.segmentSize || h.partCount == 0 || h.partIndex >= h.partCount ||
        h.plainLength > Kcrt.partPlainSize) {
      throw KcrtException(KcrtProblem.corrupted, 'impossible header values');
    }
    return h;
  }
}

class OpenedPart {
  OpenedPart({required this.header, required this.metadata, required this.plaintext});
  final PartHeader header;
  final Map<String, Object?>? metadata;
  final Uint8List plaintext;
}

/// The recovery key: the 256-bit master key written as 24 BIP-39 words
/// (with BIP-39's 8-bit checksum). Anyone holding the words holds the key.
class RecoveryWords {
  RecoveryWords._();

  static List<String> fromMasterKey(List<int> masterKey) {
    if (masterKey.length != 32) throw ArgumentError('master key must be 32 bytes');
    final checksum = hash.sha256.convert(masterKey).bytes.first;
    final bits = StringBuffer();
    for (final byte in [...masterKey, checksum]) {
      bits.write(byte.toRadixString(2).padLeft(8, '0'));
    }
    final s = bits.toString(); // 264 bits
    return [for (var i = 0; i < 24; i++) bip39English[int.parse(s.substring(i * 11, i * 11 + 11), radix: 2)]];
  }

  /// Turns 24 words back into the master key. Accepts any case and extra
  /// spaces. Throws [FormatException] naming the problem (unknown word,
  /// wrong count, or checksum mismatch, i.e. a typo).
  static Uint8List toMasterKey(String words) {
    final list = words.toLowerCase().trim().split(RegExp(r'\s+')).where((w) => w.isNotEmpty).toList();
    if (list.length != 24) throw FormatException('Expected 24 words, got ${list.length}.');
    final bits = StringBuffer();
    for (var i = 0; i < 24; i++) {
      final idx = bip39English.indexOf(list[i]);
      if (idx < 0) throw FormatException('Word ${i + 1} ("${list[i]}") is not in the word list.');
      bits.write(idx.toRadixString(2).padLeft(11, '0'));
    }
    final s = bits.toString();
    final key = Uint8List(32);
    for (var i = 0; i < 32; i++) {
      key[i] = int.parse(s.substring(i * 8, i * 8 + 8), radix: 2);
    }
    final checksum = int.parse(s.substring(256, 264), radix: 2);
    if (hash.sha256.convert(key).bytes.first != checksum) {
      throw const FormatException('These words do not form a valid recovery key. Check for a typo.');
    }
    return key;
  }
}
