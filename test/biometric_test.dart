// Fingerprint / face unlock (round 7). A fake authenticator stands in for
// local_auth; the real prompt is not exercised here.
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:telegram_drive/core/crypto/drive_keys.dart';
import 'package:telegram_drive/core/crypto/kcrt_format.dart';
import 'package:telegram_drive/core/crypto/key_ring.dart';
import 'package:telegram_drive/core/providers.dart';
import 'package:telegram_drive/core/storage/key_vault.dart';
import 'package:telegram_drive/features/auth/auth_provider.dart';
import 'package:telegram_drive/features/auth/biometric_unlock.dart';

import 'auth_flow_test.dart' as flow;

const _token = '123456789:SECRETtokenVALUEabcdefghijklmnopq';
const _chat = '-1001234567890';

class FakeBio implements BiometricAuthenticator {
  bool available = true;
  BiometricResult next = BiometricResult.success;
  int prompts = 0;
  @override
  Future<bool> isAvailable() async => available;
  @override
  Future<BiometricResult> authenticate(String reason) async {
    prompts++;
    return next;
  }
}

class BioRig {
  BioRig({MemoryKeyVault? vault, flow.FakeClient? client, flow.Clock? clock})
      : vault = vault ?? MemoryKeyVault(),
        client = client ?? flow.FakeClient(),
        clock = clock ?? flow.Clock();
  final MemoryKeyVault vault;
  final flow.FakeClient client;
  final flow.Clock clock;
  final bio = FakeBio();
  late final ProviderContainer c = ProviderContainer(overrides: [
    keyVaultProvider.overrideWithValue(vault),
    telegramClientProvider.overrideWithValue(client),
    localStreamProxyProvider.overrideWithValue(flow.FakeProxy()),
    metadataCacheProvider.overrideWithValue(flow.FakeCache()),
    argon2ParamsProvider.overrideWithValue(const Argon2Params(memoryKiB: 64, iterations: 1, parallelism: 1)),
    authClockProvider.overrideWithValue(clock.call),
    biometricAuthenticatorProvider.overrideWithValue(bio),
  ]);
  AuthNotifier get n => c.read(authStateProvider.notifier);
  AuthState get s => c.read(authStateProvider);
}

BioRig _rig({MemoryKeyVault? vault, flow.FakeClient? client, flow.Clock? clock}) {
  final r = BioRig(vault: vault, client: client, clock: clock);
  addTearDown(r.c.dispose);
  return r;
}

/// A drive set up with passcode 123456, open.
Future<(BioRig, List<String>)> _drive() async {
  final r = _rig();
  await r.n.ready;
  final words = await r.n.createDrive(botToken: _token, chatId: _chat, pin: '123456');
  await r.n.finishSetup();
  return (r, words);
}

/// Same device, app restarted: requiresPin.
Future<BioRig> _restart(BioRig r) async {
  r.client.clearKeys(); // the old process is gone
  final r2 = _rig(vault: r.vault, client: r.client, clock: r.clock);
  await r2.n.ready;
  return r2;
}

void main() {
  test('enable needs the right passcode and one biometric check', () async {
    final (r, _) = await _drive();
    expect(await r.n.biometricAvailable(), isTrue);
    expect(await r.n.enableBiometric('000000'), isFalse);
    expect(r.s.biometricEnabled, isFalse);
    expect(r.s.errorMessage, contains('Wrong passcode'));
    expect(r.s.status, AuthStatus.authenticated, reason: 'a failed enable does not lock the drive');
    expect(r.vault.values.containsKey('kc_bio_key'), isFalse);

    r.bio.next = BiometricResult.canceled;
    expect(await r.n.enableBiometric('123456'), isFalse);
    expect(r.s.errorMessage, 'Fingerprint unlock is still off.');
    expect(r.vault.values.containsKey('kc_bio_key'), isFalse);

    r.bio.next = BiometricResult.success;
    expect(await r.n.enableBiometric('123456'), isTrue);
    expect(r.s.biometricEnabled, isTrue);
    expect(r.s.errorMessage, isNull);
    expect(r.vault.values['kc_bio_wrap'], isNot(contains(_token)));
  });

  test('enable is refused when the device has no fingerprint or face', () async {
    final (r, _) = await _drive();
    r.bio.available = false;
    expect(await r.n.biometricAvailable(), isFalse);
    expect(await r.n.enableBiometric('123456'), isFalse);
    expect(r.s.errorMessage, contains('cannot check a fingerprint'));
  });

  test('unlock works after a restart and loads the same keys', () async {
    final (r, words) = await _drive();
    await r.n.enableBiometric('123456');
    final r2 = await _restart(r);
    expect(r2.s.status, AuthStatus.requiresPin);
    expect(r2.s.biometricEnabled, isTrue);
    expect(await r2.n.unlockWithBiometric(), isTrue);
    expect(r2.s.status, AuthStatus.authenticated);
    expect(r2.client.keys!.masterKey, RecoveryWords.toMasterKey(words.join(' ')));
  });

  test('cancel leaves the state as it was; a failed match shows a plain message', () async {
    final (r, _) = await _drive();
    await r.n.enableBiometric('123456');
    final r2 = await _restart(r);
    final before = r2.s;
    r2.bio.next = BiometricResult.canceled;
    expect(await r2.n.unlockWithBiometric(), isFalse);
    expect(identical(r2.s, before), isTrue, reason: 'cancel changes nothing');
    r2.bio.next = BiometricResult.failed;
    expect(await r2.n.unlockWithBiometric(), isFalse);
    expect(r2.s.status, AuthStatus.requiresPin);
    expect(r2.s.errorMessage, contains('Enter your passcode'));
    expect(r2.client.keys, isNull);
    expect(r2.s.biometricEnabled, isTrue, reason: 'a failed match does not turn it off');
  });

  test('a passcode lockout blocks biometric unlock (no prompt)', () async {
    final (r, _) = await _drive();
    await r.n.enableBiometric('123456');
    await r.n.lock();
    for (var i = 0; i < 5; i++) {
      await r.n.verifyPin('000000');
    }
    expect(r.s.lockedUntil, isNotNull);
    final prompts = r.bio.prompts;
    expect(await r.n.unlockWithBiometric(), isFalse);
    expect(r.bio.prompts, prompts, reason: 'not even prompted');
    expect(r.s.errorMessage, contains('Too many wrong passcodes'));
    r.clock.now = r.clock.now.add(const Duration(seconds: 31));
    expect(await r.n.unlockWithBiometric(), isTrue);
  });

  test('the 20-wrong-passcode cap turns biometric unlock off', () async {
    final (r, _) = await _drive();
    await r.n.enableBiometric('123456');
    await r.n.lock();
    for (var i = 0; i < 20; i++) {
      r.clock.now = r.clock.now.add(const Duration(hours: 25));
      await r.n.verifyPin('000000');
    }
    expect(r.s.needsRecoveryWords, isTrue);
    expect(r.s.biometricEnabled, isFalse);
    expect(r.vault.values.containsKey('kc_bio_key'), isFalse);
    expect(await r.n.unlockWithBiometric(), isFalse);
    expect(r.client.keys, isNull);
  });

  test('disable wipes the biometric key and wrap', () async {
    final (r, _) = await _drive();
    await r.n.enableBiometric('123456');
    await r.n.disableBiometric();
    expect(r.s.biometricEnabled, isFalse);
    expect(r.vault.values.keys.where((k) => k.startsWith('kc_bio')), isEmpty);
    await r.n.lock();
    expect(await r.n.unlockWithBiometric(), isFalse);
  });

  test('logout and restore turn it off', () async {
    final (r, words) = await _drive();
    await r.n.enableBiometric('123456');
    await r.n.logout();
    expect(r.vault.values.keys.where((k) => k.startsWith('kc_bio')), isEmpty);
    expect(r.s.biometricEnabled, isFalse);

    final (r2, words2) = await _drive();
    await r2.n.enableBiometric('123456');
    final master = RecoveryWords.toMasterKey(words2.join(' '));
    r2.client
      ..probe = DriveProbe(DriveKind.v2, keyId: await Kcrt.keyId(master))
      ..driveMaster = master;
    expect(await r2.n.restoreCurrentDrive(words: words2.join(' '), pin: '654321'), isTrue);
    expect(r2.s.biometricEnabled, isFalse);
    expect(r2.vault.values.keys.where((k) => k.startsWith('kc_bio')), isEmpty);
    expect(words, isNot(words2));
  });

  test('a changed passcode wrap makes the old biometric wrap useless (AAD binding)', () async {
    final (r, _) = await _drive();
    await r.n.enableBiometric('123456');
    final bioKey = r.vault.values['kc_bio_key']!;
    final bioWrap = r.vault.values['kc_bio_wrap']!;
    // Someone swaps in another passcode wrap but keeps the old biometric pair.
    final other = await KeyRing.wrap(DriveKeys(masterKey: Kcrt.newMasterKey()), '999999',
        params: const Argon2Params(memoryKiB: 64, iterations: 1, parallelism: 1));
    r.vault.values['kc_pin_wrap_v1'] = other;
    r.vault.values['kc_bio_key'] = bioKey;
    r.vault.values['kc_bio_wrap'] = bioWrap;
    final r2 = await _restart(r);
    expect(r2.s.biometricEnabled, isTrue);
    expect(await r2.n.unlockWithBiometric(), isFalse);
    expect(r2.client.keys, isNull);
    expect(r2.s.biometricEnabled, isFalse, reason: 'turned off');
    expect(r2.s.errorMessage, contains('Fingerprint unlock is off'));
  });

  test('KeyRing.wrapWithKey: round trip, wrong key or context fails cleanly', () async {
    final keys = DriveKeys(masterKey: Kcrt.newMasterKey(), legacyKey: Kcrt.newMasterKey());
    final k = Kcrt.randomBytes(32);
    final w = await KeyRing.wrapWithKey(keys, k, [1, 2, 3]);
    final out = (await KeyRing.unwrapWithKey(w, k, [1, 2, 3]))!;
    expect(out.masterKey, keys.masterKey);
    expect(out.legacyKey, keys.legacyKey);
    expect(await KeyRing.unwrapWithKey(w, Kcrt.randomBytes(32), [1, 2, 3]), isNull);
    expect(await KeyRing.unwrapWithKey(w, k, [1, 2, 4]), isNull);
    expect(() => KeyRing.unwrapWithKey('nope', k, [1]), throwsA(isA<WrapFormatException>()));
  });
}
