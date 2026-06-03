// Key ring (MD/recovery_design.md layer 4): master key, Argon2id PIN wrap,
// attempt limit. Lane B, work_plan_v2.
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as hash;
import 'package:flutter_test/flutter_test.dart';
import 'package:telegram_drive/core/crypto/drive_keys.dart';
import 'package:telegram_drive/core/crypto/key_ring.dart';

const _fast = Argon2Params(memoryKiB: 64, iterations: 1, parallelism: 1);

Uint8List _bytes(int seed) => Uint8List.fromList(List<int>.generate(32, (i) => (i * 7 + seed) & 0xff));

void main() {
  test('wrap/unwrap round trip with the production Argon2 params (timing printed)', () async {
    final keys = DriveKeys(masterKey: _bytes(1));
    final sw = Stopwatch()..start();
    final wrap = await KeyRing.wrap(keys, '123456');
    final wrapMs = sw.elapsedMilliseconds;
    sw.reset();
    final out = await KeyRing.unwrap(wrap, '123456');
    final unwrapMs = sw.elapsedMilliseconds;
    // ignore: avoid_print
    print('Argon2id m=${Argon2Params.standard.memoryKiB} KiB t=${Argon2Params.standard.iterations} '
        'p=${Argon2Params.standard.parallelism}: wrap $wrapMs ms, unwrap $unwrapMs ms');
    expect(out, isNotNull);
    expect(out!.masterKey, keys.masterKey);
    expect(out.legacyKey, isNull);
    expect(unwrapMs, lessThan(1500), reason: 'PIN unlock must stay under ~1.5 s on the dev PC');

    final j = jsonDecode(wrap) as Map<String, dynamic>;
    expect(j.keys, containsAll(['v', 'kdf', 'm', 't', 'p', 'salt', 'nonce', 'ct']));
    expect(base64Decode(j['salt'] as String).length, 16);
    expect(wrap, isNot(contains(base64Encode(keys.masterKey))), reason: 'no plaintext key in the wrap');
  });

  test('round trip keeps the legacy key too', () async {
    final keys = DriveKeys(masterKey: _bytes(1), legacyKey: _bytes(2));
    final out = await KeyRing.unwrap(await KeyRing.wrap(keys, '654321', params: _fast), '654321');
    expect(out!.masterKey, _bytes(1));
    expect(out.legacyKey, _bytes(2));
  });

  test('wrong PIN fails cleanly: null, never garbage', () async {
    final wrap = await KeyRing.wrap(DriveKeys(masterKey: _bytes(3)), '111111', params: _fast);
    for (final pin in ['111112', '011111', '1111110', '']) {
      expect(await KeyRing.unwrap(wrap, pin), isNull, reason: 'PIN "$pin"');
    }
  });

  test('same keys and PIN give different wraps (random salt and nonce)', () async {
    final k = DriveKeys(masterKey: _bytes(4));
    expect(await KeyRing.wrap(k, '123456', params: _fast), isNot(await KeyRing.wrap(k, '123456', params: _fast)));
  });

  test('tampered ciphertext or parameters fail the GCM check', () async {
    final wrap = await KeyRing.wrap(DriveKeys(masterKey: _bytes(5)), '123456', params: _fast);
    final j = jsonDecode(wrap) as Map<String, dynamic>;
    final ct = base64Decode(j['ct'] as String)..[0] ^= 1;
    expect(await KeyRing.unwrap(jsonEncode({...j, 'ct': base64Encode(ct)}), '123456'), isNull);
    expect(await KeyRing.unwrap(jsonEncode({...j, 'm': 72}), '123456'), isNull, reason: 'params are in the AAD');
  });

  test('a damaged wrap is a format error, not a wrong PIN', () async {
    expect(() => KeyRing.unwrap('not json', '123456'), throwsA(isA<WrapFormatException>()));
    expect(() => KeyRing.unwrap(jsonEncode({'v': 9}), '123456'), throwsA(isA<WrapFormatException>()));
    final wrap = await KeyRing.wrap(DriveKeys(masterKey: _bytes(6)), '123456', params: _fast);
    final j = jsonDecode(wrap) as Map<String, dynamic>;
    expect(() => KeyRing.unwrap(jsonEncode({...j, 'm': 1 << 30}), '123456'), throwsA(isA<WrapFormatException>()),
        reason: 'a tampered wrap cannot ask for huge memory');
  });

  test('new-drive PINs need 6+ digits', () {
    expect(KeyRing.isValidNewPin('123456'), isTrue);
    expect(KeyRing.isValidNewPin('12345678'), isTrue);
    for (final bad in ['1234', '12345', '12345a', ' 123456', '', '１２３４５６']) {
      expect(KeyRing.isValidNewPin(bad), isFalse, reason: bad);
    }
  });

  test('legacy key equals the old app scheme: SHA-256(PIN), hex = stored "PIN hash"', () {
    final old = hash.sha256.convert(utf8.encode('1234'));
    expect(KeyRing.legacyKey('1234'), old.bytes);
    expect(KeyRing.legacyPinHashHex('1234'), old.toString());
  });

  test('attempt limit: 5 free tries, then 30 s doubling, capped', () {
    final t0 = DateTime(2026, 12, 11, 12);
    var a = const PinAttempts();
    for (var i = 0; i < 4; i++) {
      a = a.afterFailure(t0);
      expect(a.isLocked(t0), isFalse);
      expect(a.attemptsLeft, 4 - i);
    }
    a = a.afterFailure(t0);
    expect(a.lockedUntil, t0.add(const Duration(seconds: 30)));
    a = a.afterFailure(t0);
    expect(a.lockedUntil, t0.add(const Duration(seconds: 60)));
    a = a.afterFailure(t0);
    expect(a.lockedUntil, t0.add(const Duration(seconds: 120)));
    for (var i = 0; i < 40; i++) {
      a = a.afterFailure(t0);
    }
    expect(a.lockedUntil, t0.add(PinAttempts.maxLock));
    final back = PinAttempts.parse(a.toJson());
    expect(back.failures, a.failures);
    expect(back.total, a.total);
    expect(back.lockedUntil, a.lockedUntil);
    expect(back.lastSeen, a.lastSeen);
  });

  test('S5a: a damaged counter fails closed', () {
    final t0 = DateTime(2026, 12, 11, 12);
    expect(() => PinAttempts.parse('garbage'), throwsFormatException);
    expect(() => PinAttempts.parse('{"f": -3}'), throwsFormatException);
    expect(() => PinAttempts.parse('{"f": "x"}'), throwsFormatException);
    final c = PinAttempts.unreadable(t0);
    expect(c.isLocked(t0), isTrue);
    expect(c.isLocked(t0.add(const Duration(seconds: 29))), isTrue);
    expect(c.isLocked(t0.add(const Duration(seconds: 31))), isFalse);
    expect(c.afterFailure(t0.add(const Duration(seconds: 31))).isLocked(t0.add(const Duration(seconds: 32))), isTrue,
        reason: 'the next wrong try locks again, no fresh 5 tries');
  });

  test('S5b: setting the clock back keeps the lock and does not count time', () {
    final t0 = DateTime(2026, 12, 11, 12);
    var a = const PinAttempts();
    for (var i = 0; i < 5; i++) {
      a = a.afterFailure(t0);
    }
    final back = t0.subtract(const Duration(hours: 1));
    expect(a.isLocked(back), isTrue);
    expect(a.remaining(back), const Duration(seconds: 30));
    expect(a.isLocked(t0.add(const Duration(seconds: 31))), isFalse);
    // A failure while the clock is behind is stamped at lastSeen, not earlier.
    final b = PinAttempts(failures: 5, total: 5, lastSeen: t0).afterFailure(back);
    expect(b.lockedUntil, t0.add(const Duration(seconds: 60)));
  });

  test('N3: normalize after a large backwards jump', () {
    final t0 = DateTime(2026, 12, 11, 12);
    final future = t0.add(const Duration(days: 365));
    // Locked 30 s at +1 year, clock comes back: one 30 s lock from now.
    var a = const PinAttempts(failures: 4, total: 4).afterFailure(future);
    var n = a.normalize(t0);
    expect(n.lockedUntil, t0.add(PinAttempts.firstLock));
    expect(n.lastSeen, t0);
    expect(n.failures, a.failures);
    expect(n.isLocked(t0.add(const Duration(seconds: 31))), isFalse);
    // A jump shorter than the lock keeps the freeze.
    a = const PinAttempts(failures: 4, total: 4).afterFailure(t0);
    expect(identical(a.normalize(t0.subtract(const Duration(seconds: 10))), a), isTrue);
    // No failures on record: just rebase, no lock.
    n = PinAttempts(total: 3, lastSeen: future).normalize(t0);
    expect(n.isLocked(t0), isFalse);
    expect(n.total, 3);
    expect(n.lastSeen, t0);
  });

  test('S5c: 20 wrong passcodes with no right one reach the cap; a right one resets it', () {
    final t0 = DateTime(2026, 12, 11, 12);
    var a = const PinAttempts();
    for (var i = 0; i < 19; i++) {
      a = a.afterFailure(t0);
    }
    expect(a.capReached, isFalse);
    expect(a.total, 19);
    // An occasional typo by the owner, followed by the right passcode, resets
    // the count (manager decision 2026-12-11).
    expect(a.afterSuccess(t0).total, 0);
    a = a.afterFailure(t0);
    expect(a.capReached, isTrue, reason: 'a guessing attacker never enters the right passcode');
  });
}
