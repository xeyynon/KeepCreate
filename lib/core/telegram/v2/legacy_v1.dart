// Read-only support for the old v1 format (AES-256-CTR with the PIN-derived
// key, MD/work_plan_v2.md "dual-read"). Nothing is ever written in v1.
// Kept here, not in crypto_service.dart, so this lane does not depend on
// another lane's file.
import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:encrypt/encrypt.dart' as enc;

class LegacyV1 {
  LegacyV1._();

  /// Decrypts plaintext bytes [start]..[endInclusive] of a v1 part, given the
  /// WHOLE ciphertext of that part. AES-CTR keeps sizes, so byte i of the
  /// plaintext is byte i of the ciphertext; the counter block is moved to
  /// start ~/ 16 so only the requested slice is decrypted.
  static Uint8List decryptSlice(
    Uint8List wholeCipher,
    Uint8List key,
    Uint8List iv,
    int start,
    int endInclusive,
  ) {
    if (start < 0 || endInclusive >= wholeCipher.length || start > endInclusive) {
      throw RangeError('v1 slice $start-$endInclusive outside 0-${wholeCipher.length - 1}');
    }
    final aligned = start - start % 16;
    final counter = _addToCounter(iv, aligned ~/ 16);
    final encrypter = enc.Encrypter(enc.AES(enc.Key(key), mode: enc.AESMode.sic, padding: null));
    final plain = encrypter.decryptBytes(
      enc.Encrypted(Uint8List.sublistView(wholeCipher, aligned, endInclusive + 1)),
      iv: enc.IV(counter),
    );
    return Uint8List.fromList(plain.sublist(start - aligned));
  }

  /// The 16-byte IV as a big-endian 128-bit counter, plus [blocks].
  static Uint8List _addToCounter(Uint8List iv, int blocks) {
    final c = Uint8List.fromList(iv);
    var carry = blocks;
    for (var i = 15; i >= 0 && carry != 0; i--) {
      final v = c[i] + (carry & 0xFF);
      c[i] = v & 0xFF;
      carry = (carry >> 8) + (v >> 8);
    }
    return c;
  }

  /// Decodes a v1 file list: 16-byte IV || AES-CTR(JSON list) with
  /// [legacyKey]; or, from before encryption existed and only when
  /// [allowPlain], the raw JSON list. Returns null when neither works.
  static List<dynamic>? decodeList(List<int> bytes, Uint8List? legacyKey, {required bool allowPlain}) {
    if (legacyKey != null && bytes.length > 16) {
      try {
        final all = Uint8List.fromList(bytes);
        final iv = Uint8List.sublistView(all, 0, 16);
        final cipher = Uint8List.sublistView(all, 16);
        final encrypter = enc.Encrypter(enc.AES(enc.Key(legacyKey), mode: enc.AESMode.sic, padding: null));
        final plain = encrypter.decryptBytes(enc.Encrypted(cipher), iv: enc.IV(iv));
        final value = jsonDecode(utf8.decode(plain));
        if (value is List) return value;
      } catch (_) {}
    }
    if (!allowPlain) return null;
    try {
      final value = jsonDecode(utf8.decode(bytes));
      if (value is List) return value;
    } catch (_) {}
    return null;
  }
}

/// [LegacyV1.decryptSlice] in a background isolate (top-level so the
/// closure captures only these plain values).
Future<Uint8List> legacyDecryptSliceInBackground(
    Uint8List wholeCipher, Uint8List key, Uint8List iv, int start, int endInclusive) {
  return Isolate.run(() => LegacyV1.decryptSlice(wholeCipher, key, iv, start, endInclusive));
}
