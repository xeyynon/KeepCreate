import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:encrypt/encrypt.dart' as enc;

class CryptoService {
  /// Derives a 32-byte (256-bit) AES key from a PIN code using SHA-256.
  static enc.Key deriveKey(String pin) {
    final bytes = utf8.encode(pin);
    final digest = sha256.convert(bytes);
    return enc.Key(Uint8List.fromList(digest.bytes));
  }

  /// Generates a secure random 16-byte Initialization Vector (IV).
  static enc.IV generateIv() {
    final random = Random.secure();
    final bytes = Uint8List(16);
    for (int i = 0; i < 16; i++) {
      bytes[i] = random.nextInt(256);
    }
    return enc.IV(bytes);
  }

  /// Encrypts bytes using AES-256-CTR (SIC) mode.
  /// Preserves exact size (no padding).
  ///
  /// v1 only, unauthenticated (B-07). Nothing new may be written with it:
  /// new data uses KCRT v2 (kcrt_format.dart). Kept for old tests/tools.
  @Deprecated('v1 AES-CTR is unauthenticated (B-07). Write KCRT v2 with Kcrt.encrypt instead.')
  static List<int> encrypt(List<int> plaintext, enc.Key key, enc.IV iv) {
    final encrypter = enc.Encrypter(enc.AES(key, mode: enc.AESMode.sic, padding: null));
    final encrypted = encrypter.encryptBytes(plaintext, iv: iv);
    return encrypted.bytes;
  }

  /// Decrypts bytes using AES-256-CTR (SIC) mode.
  static List<int> decrypt(List<int> ciphertext, enc.Key key, enc.IV iv) {
    final encrypter = enc.Encrypter(enc.AES(key, mode: enc.AESMode.sic, padding: null));
    final decrypted = encrypter.decryptBytes(enc.Encrypted(Uint8List.fromList(ciphertext)), iv: iv);
    return decrypted;
  }

  /// Decrypts a slice of ciphertext starting at a specific byte offset.
  /// Adjusts the CTR counter block accordingly.
  static List<int> decryptRange(List<int> encryptedBytes, enc.Key key, enc.IV iv, int startByte) {
    final blockIndex = startByte ~/ 16;
    final blockOffset = startByte % 16;

    // Adjust IV by adding the block index to the counter bytes
    final adjustedIvBytes = _addBlockIndexToIv(iv.bytes, blockIndex);
    final adjustedIv = enc.IV(adjustedIvBytes);

    // Decrypt the bytes starting at blockIndex
    final encrypter = enc.Encrypter(enc.AES(key, mode: enc.AESMode.sic, padding: null));
    final decrypted = encrypter.decryptBytes(
      enc.Encrypted(Uint8List.fromList(encryptedBytes)),
      iv: adjustedIv,
    );

    // Slice off any offset if the request wasn't aligned to 16-byte boundaries
    if (blockOffset > 0 && decrypted.length > blockOffset) {
      return decrypted.sublist(blockOffset);
    }
    return decrypted;
  }

  /// Math helper: Treats the 16-byte IV as a big-endian counter and adds [blockIndex] to it.
  static Uint8List _addBlockIndexToIv(Uint8List ivBytes, int blockIndex) {
    final counter = Uint8List.fromList(ivBytes);
    int carry = blockIndex;
    for (int i = 15; i >= 0; i--) {
      if (carry == 0) break;
      final val = counter[i] + carry;
      counter[i] = val & 0xFF;
      carry = val >> 8;
    }
    return counter;
  }
}
