import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import 'crypto_service.dart';
import 'drive_keys.dart';
import 'kcrt_format.dart';

/// Argon2id cost for the device wrap. Stored inside every wrap, so it can be
/// raised later without breaking existing wraps.
class Argon2Params {
  const Argon2Params({required this.memoryKiB, required this.iterations, required this.parallelism});

  final int memoryKiB;
  final int iterations;
  final int parallelism;

  /// m = 32 MiB, t = 2, p = 1 (above the OWASP floor of 19 MiB, t=2, p=1).
  /// Measured 2026-12-11 on the dev PC (Windows 11, pure Dart, JIT):
  /// - `dart` CLI, warm, one derivation: 180-250 ms (19 MiB/t=2: 105-115 ms;
  ///   64 MiB/t=3: 550-670 ms).
  /// - flutter test key_ring_test.dart (incl. isolate spawn, other tests
  ///   running in parallel): unwrap 257-465 ms, wrap 384-624 ms.
  /// Phone timing is UNTESTED; this leaves ~3x headroom under 1.5 s on the PC.
  /// The wrap never leaves the device and verifyPin has an attempt limit.
  static const standard = Argon2Params(memoryKiB: 32768, iterations: 2, parallelism: 1);

  /// Bounds accepted when reading a stored wrap (guards against a tampered
  /// wrap asking for gigabytes of memory).
  bool get isSane =>
      memoryKiB >= 8 && memoryKiB <= 1024 * 1024 && iterations >= 1 && iterations <= 20 && parallelism >= 1 && parallelism <= 8;
}

/// The stored wrap exists but can't be read (damaged, unknown version).
/// Not a wrong PIN, and never counted as one.
class WrapFormatException implements Exception {
  WrapFormatException(this.detail);
  final String detail;
  @override
  String toString() => 'WrapFormatException: $detail';
}

/// Master-key lifecycle and the PIN wrap that keeps it on this device.
///
/// Wrap (JSON, in secure storage): {v, kdf, m, t, p, salt, nonce, ct}.
/// key = Argon2id(PIN, salt 16 B, m/t/p) -> 32 bytes; ct = AES-256-GCM(key,
/// nonce 12 B, plaintext = master(32) [+ legacy(32)], AAD = the header
/// fields), MAC appended. A wrong PIN fails the GCM check: never garbage.
class KeyRing {
  KeyRing._();

  static const int wrapVersion = 1;
  static final AesGcm _aes = AesGcm.with256bits();

  static Uint8List newMasterKey() => Kcrt.newMasterKey();

  /// New-drive PINs: 6 to 32 digits.
  static bool isValidNewPin(String pin) => RegExp(r'^[0-9]{6,32}$').hasMatch(pin);

  /// The old app's AES key for v1 files: SHA-256(PIN) (B-04). Read-only use.
  static Uint8List legacyKey(String oldPin) => Uint8List.fromList(CryptoService.deriveKey(oldPin).bytes);

  /// Hex of [legacyKey]: what the old app stored as its "PIN hash".
  static String legacyPinHashHex(String oldPin) => hex(legacyKey(oldPin));

  static Future<String> keyIdHex(List<int> masterKey) async => hex(await Kcrt.keyId(masterKey));

  static String hex(List<int> b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

  static bool constantTimeEquals(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    var d = 0;
    for (var i = 0; i < a.length; i++) {
      d |= a[i] ^ b[i];
    }
    return d == 0;
  }

  static List<int> _aad(int m, int t, int p, String saltB64) =>
      utf8.encode('keepcrate pin wrap v$wrapVersion|argon2id|$m|$t|$p|$saltB64');

  /// Argon2id off the UI isolate (pure Dart, CPU bound).
  static Future<Uint8List> deriveWrapKey(String pin, List<int> salt, Argon2Params params) {
    final m = params.memoryKiB, t = params.iterations, p = params.parallelism;
    final s = List<int>.of(salt);
    return Isolate.run(() async {
      final kdf = Argon2id(parallelism: p, memory: m, iterations: t, hashLength: 32);
      final k = await kdf.deriveKey(secretKey: SecretKey(utf8.encode(pin)), nonce: s);
      return Uint8List.fromList(await k.extractBytes());
    });
  }

  /// Wraps [keys] under [pin]. Returns the JSON to store.
  static Future<String> wrap(DriveKeys keys, String pin, {Argon2Params params = Argon2Params.standard}) async {
    final salt = Kcrt.randomBytes(16);
    final nonce = Kcrt.randomBytes(12);
    final saltB64 = base64Encode(salt);
    final wk = await deriveWrapKey(pin, salt, params);
    final plain = Uint8List(keys.legacyKey == null ? 32 : 64)..setAll(0, keys.masterKey);
    if (keys.legacyKey != null) plain.setAll(32, keys.legacyKey!);
    try {
      final box = await _aes.encrypt(
        plain,
        secretKey: SecretKey(wk),
        nonce: nonce,
        aad: _aad(params.memoryKiB, params.iterations, params.parallelism, saltB64),
      );
      return jsonEncode({
        'v': wrapVersion,
        'kdf': 'argon2id',
        'm': params.memoryKiB,
        't': params.iterations,
        'p': params.parallelism,
        'salt': saltB64,
        'nonce': base64Encode(nonce),
        'ct': base64Encode([...box.cipherText, ...box.mac.bytes]),
      });
    } finally {
      plain.fillRange(0, plain.length, 0);
      wk.fillRange(0, wk.length, 0);
    }
  }

  /// Opens a wrap. Returns null when the PIN is wrong (GCM check fails).
  /// Throws [WrapFormatException] when the wrap itself is unreadable.
  static Future<DriveKeys?> unwrap(String wrapJson, String pin) async {
    late final int m, t, p;
    late final String saltB64;
    late final List<int> salt, nonce, ct;
    try {
      final j = jsonDecode(wrapJson) as Map<String, dynamic>;
      if (j['v'] != wrapVersion || j['kdf'] != 'argon2id') throw const FormatException('version');
      m = j['m'] as int;
      t = j['t'] as int;
      p = j['p'] as int;
      saltB64 = j['salt'] as String;
      salt = base64Decode(saltB64);
      nonce = base64Decode(j['nonce'] as String);
      ct = base64Decode(j['ct'] as String);
    } catch (e) {
      throw WrapFormatException('unparseable wrap (${e.runtimeType})');
    }
    final params = Argon2Params(memoryKiB: m, iterations: t, parallelism: p);
    if (!params.isSane || salt.length != 16 || nonce.length != 12 || (ct.length != 48 && ct.length != 80)) {
      throw WrapFormatException('wrap fields out of range');
    }
    final wk = await deriveWrapKey(pin, salt, params);
    try {
      final plain = await _aes.decrypt(
        SecretBox(ct.sublist(0, ct.length - 16), nonce: nonce, mac: Mac(ct.sublist(ct.length - 16))),
        secretKey: SecretKey(wk),
        aad: _aad(m, t, p, saltB64),
      );
      final bytes = Uint8List.fromList(plain);
      final keys = DriveKeys(
        masterKey: Uint8List.fromList(bytes.sublist(0, 32)),
        legacyKey: bytes.length == 64 ? Uint8List.fromList(bytes.sublist(32, 64)) : null,
      );
      bytes.fillRange(0, bytes.length, 0);
      return keys;
    } on SecretBoxAuthenticationError {
      return null;
    } finally {
      wk.fillRange(0, wk.length, 0);
    }
  }

  // ---- wrap under a raw 32-byte key (biometric unlock, round 7) -----------

  static List<int> _keyAad(List<int> context) => [...utf8.encode('keepcrate key wrap v1|'), ...context];

  /// Wraps [keys] under a random 32-byte [key] with AES-256-GCM. [context]
  /// is bound as AAD (e.g. a hash of the passcode wrap, so a new passcode
  /// wrap makes this one unusable).
  static Future<String> wrapWithKey(DriveKeys keys, List<int> key, List<int> context) async {
    if (key.length != 32) throw ArgumentError('key must be 32 bytes');
    final nonce = Kcrt.randomBytes(12);
    final plain = Uint8List(keys.legacyKey == null ? 32 : 64)..setAll(0, keys.masterKey);
    if (keys.legacyKey != null) plain.setAll(32, keys.legacyKey!);
    try {
      final box = await _aes.encrypt(plain, secretKey: SecretKey(List<int>.of(key)), nonce: nonce, aad: _keyAad(context));
      return jsonEncode({
        'v': 1,
        'kind': 'key',
        'nonce': base64Encode(nonce),
        'ct': base64Encode([...box.cipherText, ...box.mac.bytes]),
      });
    } finally {
      plain.fillRange(0, plain.length, 0);
    }
  }

  /// Opens a [wrapWithKey] wrap. Null when the key or [context] is wrong;
  /// throws [WrapFormatException] when the wrap is unreadable.
  static Future<DriveKeys?> unwrapWithKey(String json, List<int> key, List<int> context) async {
    List<int> nonce, ct;
    try {
      final j = jsonDecode(json) as Map<String, dynamic>;
      if (j['v'] != 1 || j['kind'] != 'key') throw const FormatException('version');
      nonce = base64Decode(j['nonce'] as String);
      ct = base64Decode(j['ct'] as String);
    } catch (e) {
      throw WrapFormatException('unparseable key wrap (${e.runtimeType})');
    }
    if (key.length != 32 || nonce.length != 12 || (ct.length != 48 && ct.length != 80)) {
      throw WrapFormatException('key wrap fields out of range');
    }
    try {
      final plain = Uint8List.fromList(await _aes.decrypt(
        SecretBox(ct.sublist(0, ct.length - 16), nonce: nonce, mac: Mac(ct.sublist(ct.length - 16))),
        secretKey: SecretKey(List<int>.of(key)),
        aad: _keyAad(context),
      ));
      final keys = DriveKeys(
        masterKey: Uint8List.fromList(plain.sublist(0, 32)),
        legacyKey: plain.length == 64 ? Uint8List.fromList(plain.sublist(32, 64)) : null,
      );
      plain.fillRange(0, plain.length, 0);
      return keys;
    } on SecretBoxAuthenticationError {
      return null;
    }
  }
}

/// Passcode attempt limit (security review S5). Never wipes anything.
/// - 5 free tries, then a lockout of 30 s that doubles with every further
///   wrong passcode (capped at 24 h).
/// - [total] counts every wrong passcode on this device; at [maxTotal] the
///   passcode is refused and only the recovery words unlock (cumulative cap,
///   so moving the clock forward to skip lockouts buys at most 20 guesses).
/// - [lastSeen]: the latest time this counter saw. If the clock is set back,
///   time stands still at [lastSeen], so a lock can't be shortened that way.
/// Persisted as JSON {"f", "n", "u", "s"} (ms since epoch).
class PinAttempts {
  const PinAttempts({this.failures = 0, this.total = 0, this.lockedUntil, this.lastSeen});

  static const int freeTries = 5;
  static const int maxTotal = 20;
  static const Duration firstLock = Duration(seconds: 30);
  static const Duration maxLock = Duration(hours: 24);

  final int failures;
  final int total;
  final DateTime? lockedUntil;
  final DateTime? lastSeen;

  /// Throws [FormatException] when [json] can't be parsed; callers must
  /// then use [PinAttempts.unreadable] (fail closed).
  factory PinAttempts.parse(String? json) {
    if (json == null) return const PinAttempts();
    try {
      final j = jsonDecode(json) as Map<String, dynamic>;
      DateTime? t(Object? v) => v == null ? null : DateTime.fromMillisecondsSinceEpoch(v as int);
      final f = (j['f'] as int?) ?? 0;
      final n = (j['n'] as int?) ?? f;
      if (f < 0 || n < 0) throw const FormatException('negative');
      return PinAttempts(failures: f, total: n, lockedUntil: t(j['u']), lastSeen: t(j['s']));
    } on FormatException {
      rethrow;
    } catch (e) {
      throw FormatException('attempt counter: ${e.runtimeType}');
    }
  }

  /// A counter that could not be read: locked for the first backoff, and
  /// counted as a full round of wrong tries. Never a fresh 5 tries.
  factory PinAttempts.unreadable(DateTime now) => PinAttempts(
        failures: freeTries,
        total: freeTries,
        lockedUntil: now.add(firstLock),
        lastSeen: now,
      );

  String toJson() => jsonEncode({
        'f': failures,
        'n': total,
        'u': lockedUntil?.millisecondsSinceEpoch,
        's': lastSeen?.millisecondsSinceEpoch,
      });

  /// N3: a clock set forward and then back leaves [lastSeen] in the future,
  /// and freezing time there would stop lockouts counting down. A backwards
  /// jump larger than the current lock length (or any jump with no lock but
  /// failures on record) restarts from [now] with one first-length lock
  /// (30 s). Smaller jumps keep the freeze. Returns this when nothing changes.
  PinAttempts normalize(DateTime now) {
    final seen = lastSeen;
    if (seen == null || !now.isBefore(seen)) return this;
    final jump = seen.difference(now);
    final lockLen =
        (lockedUntil != null && lockedUntil!.isAfter(seen)) ? lockedUntil!.difference(seen) : Duration.zero;
    if (jump <= lockLen) return this;
    if (failures == 0 && lockLen == Duration.zero) {
      return PinAttempts(total: total, lastSeen: now);
    }
    return PinAttempts(failures: failures, total: total, lockedUntil: now.add(firstLock), lastSeen: now);
  }

  /// [now], but never earlier than [lastSeen] (clock set back).
  DateTime effectiveNow(DateTime now) => (lastSeen != null && now.isBefore(lastSeen!)) ? lastSeen! : now;

  bool isLocked(DateTime now) => lockedUntil != null && effectiveNow(now).isBefore(lockedUntil!);

  /// How long the lock still lasts, by the counter's own time.
  Duration remaining(DateTime now) =>
      isLocked(now) ? lockedUntil!.difference(effectiveNow(now)) : Duration.zero;

  bool get capReached => total >= maxTotal;

  /// Tries left before the next lockout.
  int get attemptsLeft => failures < freeTries ? freeTries - failures : 1;

  PinAttempts afterFailure(DateTime now) {
    final at = effectiveNow(now);
    final f = failures + 1;
    if (f < freeTries) return PinAttempts(failures: f, total: total + 1, lastSeen: at);
    final shift = f - freeTries;
    var lock = shift >= 12 ? maxLock : firstLock * (1 << shift);
    if (lock > maxLock) lock = maxLock;
    return PinAttempts(failures: f, total: total + 1, lockedUntil: at.add(lock), lastSeen: at);
  }

  /// Right passcode: the run of failures ends and [total] resets; [lastSeen]
  /// stays. The cap therefore means "[maxTotal] wrong passcodes with no right
  /// one in between", which bounds a guessing attack (an attacker never enters
  /// the right one) without forcing the recovery words on someone who just
  /// mistypes now and then over the years (manager decision 2026-12-11).
  PinAttempts afterSuccess(DateTime now) => PinAttempts(lastSeen: effectiveNow(now));
}
