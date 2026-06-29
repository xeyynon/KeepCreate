// AuthNotifier flows (contract: MD/work_plan_v2.md). Runs against a fake
// TelegramClient and an in-memory vault; the real Bot API is not touched.
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as hash;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:telegram_drive/core/crypto/bip39_english.dart';
import 'package:telegram_drive/core/crypto/drive_keys.dart';
import 'package:telegram_drive/core/crypto/kcrt_format.dart';
import 'package:telegram_drive/core/crypto/key_ring.dart';
import 'package:telegram_drive/core/providers.dart';
import 'package:telegram_drive/core/proxy/local_stream_proxy.dart';
import 'package:telegram_drive/core/storage/key_vault.dart';
import 'package:telegram_drive/core/storage/metadata_cache.dart';
import 'package:telegram_drive/core/telegram/drive_errors.dart';
import 'package:telegram_drive/core/telegram/models.dart';
import 'package:telegram_drive/core/telegram/telegram_client.dart';
import 'package:telegram_drive/core/telegram/v2/setup_tools_api.dart';
import 'package:telegram_drive/features/auth/auth_provider.dart';
import 'package:telegram_drive/features/auth/auto_lock.dart';

const _token = '123456789:SECRETtokenVALUEabcdefghijklmnopq';
const _chat = '-1001234567890';

bool _same(List<int>? a, List<int>? b) => a != null && b != null && KeyRing.constantTimeEquals(a, b);

/// Fake drive: listFiles opens only with the right key for the drive kind.
class FakeClient implements TelegramClient {
  DriveProbe probe = const DriveProbe(DriveKind.empty);
  bool connectionOk = true;
  Uint8List? driveMaster; // v2 drives
  Uint8List? driveLegacy; // v1 drives
  Object? listError;

  /// A stale pointer on this device: listFiles fails with it until
  /// forgetDrivePointer is called.
  DriveReadException? stalePointer;
  int forgetCalls = 0;

  @override
  Future<void> forgetDrivePointer() async {
    forgetCalls++;
    stalePointer = null;
  }
  Object? findChatsError;
  DriveKeys? keys;
  int clearKeysCalls = 0;
  String? token;
  String? chatId;

  @override
  Future<void> initialize(String t, String c) async {
    token = t;
    chatId = c;
  }

  @override
  void setKeys(DriveKeys k) => keys = k;

  @override
  void clearKeys() {
    clearKeysCalls++;
    keys = null;
  }

  @override
  Future<bool> testConnection() async => connectionOk;

  @override
  Future<List<ChatCandidate>> findChats() async {
    if (findChatsError != null) throw findChatsError!;
    return const [ChatCandidate(id: _chat, title: 'My crate', type: 'channel')];
  }

  @override
  Future<DriveProbe> probeDrive() async => probe;

  @override
  Future<List<TgFile>> listFiles() async {
    if (listError != null) throw listError!;
    if (stalePointer != null) throw stalePointer!;
    switch (probe.kind) {
      case DriveKind.empty:
      case DriveKind.foreignPin:
        return [];
      case DriveKind.v2:
        if (_same(keys?.masterKey, driveMaster)) return [];
      case DriveKind.legacyV1:
        if (_same(keys?.legacyKey, driveLegacy)) return [];
    }
    throw DriveReadException(DriveReadProblem.locked, 'fake: wrong key');
  }

  /// What getMe answers; [usernameError] makes it throw (the real client
  /// never throws, but the notifier must survive one that does).
  String? username = 'keepcrate_test_bot';
  Object? usernameError;

  @override
  Future<String?> botUsername() async {
    if (usernameError != null) throw usernameError!;
    return username;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakeProxy implements LocalStreamProxy {
  int starts = 0, stops = 0;
  @override
  Future<void> start() async => starts++;
  @override
  Future<void> stop() async => stops++;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakeCache implements MetadataCache {
  bool cleared = false; // file deleted (logout)
  bool keyCleared = false; // key forgotten (lock)
  @override
  Future<void> clearCache() async => cleared = true;
  @override
  Future<void> clear() async => keyCleared = true;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class Clock {
  DateTime now = DateTime(2026, 12, 11, 12);
  DateTime call() => now;
}

class Rig {
  Rig({MemoryKeyVault? vault, FakeClient? client, Clock? clock})
      : vault = vault ?? MemoryKeyVault(),
        client = client ?? FakeClient(),
        clock = clock ?? Clock();
  final MemoryKeyVault vault;
  final FakeClient client;
  final Clock clock;
  final proxy = FakeProxy();
  final cache = FakeCache();
  late final ProviderContainer c = ProviderContainer(overrides: [
    keyVaultProvider.overrideWithValue(vault),
    telegramClientProvider.overrideWithValue(client),
    localStreamProxyProvider.overrideWithValue(proxy),
    metadataCacheProvider.overrideWithValue(cache),
    argon2ParamsProvider.overrideWithValue(const Argon2Params(memoryKiB: 64, iterations: 1, parallelism: 1)),
    authClockProvider.overrideWithValue(clock.call),
  ]);

  AuthNotifier get n => c.read(authStateProvider.notifier);
  AuthState get s => c.read(authStateProvider);

  /// Every error message seen, for the no-secrets check.
  final messages = <String>[];

  Future<AuthNotifier> start() async {
    final notifier = n;
    await notifier.ready;
    c.listen<AuthState>(authStateProvider, (_, next) {
      if (next.errorMessage != null) messages.add(next.errorMessage!);
    });
    return notifier;
  }

  void dispose() => c.dispose();
}

Rig _rig({MemoryKeyVault? vault, FakeClient? client, Clock? clock}) {
  final r = Rig(vault: vault, client: client, clock: clock);
  addTearDown(r.dispose);
  return r;
}

Future<Uint8List> _keyIdOf(Uint8List master) => Kcrt.keyId(master);

/// A new drive set up through createDrive + finishSetup with PIN 123456.
Future<(Rig, List<String>)> _setUpDrive() async {
  final r = _rig();
  final n = await r.start();
  final words = await n.createDrive(botToken: _token, chatId: _chat, pin: '123456');
  await n.finishSetup();
  return (r, words);
}

/// A client that also has the round-6 setup tools.
class SetupFakeClient extends FakeClient implements SetupTools {
  int waitCalls = 0;
  Duration? lastWait;
  bool selfTestFails = false;
  bool? hadKeysDuringSelfTest;
  Object? waitError;

  @override
  Future<List<ChatCandidate>> waitForChats({Duration wait = const Duration(seconds: 20)}) async {
    waitCalls++;
    lastWait = wait;
    if (waitError != null) throw waitError!;
    return const [ChatCandidate(id: '-100777', title: 'New channel', type: 'channel')];
  }

  @override
  Future<SelfTestResult> selfTest({void Function(SelfTestStep step)? onStep}) async {
    hadKeysDuringSelfTest = keys != null;
    if (keys == null) return const SelfTestResult(ok: false, failedAt: SelfTestStep.upload, message: 'no keys');
    for (final s in SelfTestStep.values) {
      onStep?.call(s);
    }
    if (selfTestFails) throw StateError('boom $_token');
    // The check leaves a v2 file list made with these keys.
    probe = DriveProbe(DriveKind.v2, keyId: await Kcrt.keyId(keys!.masterKey));
    return const SelfTestResult(ok: true);
  }
}

void main() {
  group('botUsername (one-tap channel link)', () {
    test('returns the real name, else null; never throws, never changes state', () async {
      final r = _rig();
      final n = await r.start();
      final before = r.s;
      expect(await n.botUsername(_token), 'keepcrate_test_bot');
      expect(r.client.token, _token);

      r.client.username = 'not a username!';
      expect(await n.botUsername(_token), isNull, reason: 'a malformed name is never shown');
      r.client.username = null;
      expect(await n.botUsername(_token), isNull);
      r.client
        ..username = 'keepcrate_test_bot'
        ..usernameError = DriveReadException(DriveReadProblem.network, 'fake');
      expect(await n.botUsername(_token), isNull);
      r.client.usernameError = null;
      r.client.token = null;
      expect(await n.botUsername('not-a-token'), isNull);
      expect(r.client.token, isNull, reason: 'a bad token is never sent');

      expect(identical(r.s, before), isTrue, reason: 'state is untouched');
      expect(r.messages, isEmpty);
    });
  });

  group('createDrive / finishSetup', () {
    test('refuses a chat that already holds a drive, and saves nothing', () async {
      for (final kind in [DriveKind.legacyV1, DriveKind.v2]) {
        final r = _rig();
        r.client.probe = DriveProbe(kind);
        final n = await r.start();
        await expectLater(n.createDrive(botToken: _token, chatId: _chat, pin: '123456'),
            throwsA(isA<AuthFailure>().having((e) => e.message, 'message', contains('already has a Keepcrate drive'))));
        expect(r.vault.values, isEmpty, reason: '$kind');
        expect(r.s.status, isNot(AuthStatus.authenticated));
      }
    });

    test('returns 24 valid words, does not sign in until finishSetup', () async {
      final r = _rig();
      final n = await r.start();
      final words = await n.createDrive(botToken: _token, chatId: _chat, pin: '123456');
      expect(words, hasLength(24));
      final master = RecoveryWords.toMasterKey(words.join(' '));
      expect(r.s.status, isNot(AuthStatus.authenticated));
      expect(r.vault.values, isEmpty, reason: 'nothing saved before finishSetup');
      expect(r.client.keys, isNull);

      await n.finishSetup();
      expect(r.s.status, AuthStatus.authenticated);
      expect(r.s.recoveryNotSaved, isTrue);
      expect(r.client.keys!.masterKey, master);
      expect(r.proxy.starts, 1);
      expect(r.vault.values['kc_drive_key_id'], KeyRing.hex(await _keyIdOf(master)));
      expect(await r.vault.getCredentials(), {'botToken': _token, 'chatId': _chat});

      await n.markRecoverySaved();
      expect(r.s.recoveryNotSaved, isFalse);
      expect(await r.vault.getRecoveryNotSaved(), isFalse);
    });

    test('rejects a PIN shorter than 6 digits', () async {
      final r = _rig();
      final n = await r.start();
      await expectLater(n.createDrive(botToken: _token, chatId: _chat, pin: '1234'),
          throwsA(isA<AuthFailure>().having((e) => e.message, 'message', contains('at least 6 digits'))));
      expect(r.vault.values, isEmpty);
    });

    test('finishSetup refuses if the chat stopped being empty', () async {
      final r = _rig();
      final n = await r.start();
      await n.createDrive(botToken: _token, chatId: _chat, pin: '123456');
      r.client.probe = const DriveProbe(DriveKind.v2);
      await expectLater(n.finishSetup(), throwsA(isA<AuthFailure>()));
      expect(r.vault.values, isEmpty);
    });
  });

  group('restoreDrive', () {
    late Uint8List master;
    late List<String> words;
    setUp(() {
      master = Kcrt.newMasterKey();
      words = RecoveryWords.fromMasterKey(master);
    });

    Future<Rig> v2Drive({bool withKeyId = true}) async {
      final r = _rig();
      r.client
        ..probe = DriveProbe(DriveKind.v2, keyId: withKeyId ? await _keyIdOf(master) : null)
        ..driveMaster = Uint8List.fromList(master);
      return r;
    }

    test('right words open the drive and set a new PIN', () async {
      final r = await v2Drive();
      final n = await r.start();
      final ok = await n.restoreDrive(botToken: _token, chatId: _chat, words: words.join('  ').toUpperCase(), pin: '246810');
      expect(ok, isTrue, reason: r.s.errorMessage);
      expect(r.s.status, AuthStatus.authenticated);
      expect(r.client.keys!.masterKey, master);

      // A fresh start on the same device unlocks with the new PIN.
      final r2 = _rig(vault: r.vault, client: r.client);
      final n2 = await r2.start();
      expect(r2.s.status, AuthStatus.requiresPin);
      expect(await n2.verifyPin('246810'), isTrue);
      expect(r2.client.keys!.masterKey, master);
    });

    test('words of another drive are rejected and nothing is saved', () async {
      final r = await v2Drive();
      final n = await r.start();
      final other = RecoveryWords.fromMasterKey(Kcrt.newMasterKey()).join(' ');
      expect(await n.restoreDrive(botToken: _token, chatId: _chat, words: other, pin: '246810'), isFalse);
      expect(r.s.errorMessage, 'These recovery words belong to a different drive. Keepcrate did not change anything.');
      expect(r.vault.values, isEmpty);
      expect(r.client.keys, isNull);
    });

    test('a typo is rejected: unknown word, wrong count, checksum', () async {
      final r = await v2Drive();
      final n = await r.start();
      final unknown = [...words]..[4] = 'notaword';
      expect(await n.restoreDrive(botToken: _token, chatId: _chat, words: unknown.join(' '), pin: '246810'), isFalse);
      expect(r.s.errorMessage, contains('Word 5'));
      expect(r.s.errorMessage, isNot(contains('notaword')), reason: 'never echo a word back');

      expect(await n.restoreDrive(botToken: _token, chatId: _chat, words: words.take(23).join(' '), pin: '246810'),
          isFalse);
      expect(r.s.errorMessage, contains('24'));

      // Swap one word for another valid word whose checksum fails (found, not assumed).
      final list = bip39English;
      late List<String> typo;
      for (final w in list) {
        final t = [...words]..[0] = w;
        if (w == words[0]) continue;
        try {
          RecoveryWords.toMasterKey(t.join(' '));
        } on FormatException {
          typo = t;
          break;
        }
      }
      expect(await n.restoreDrive(botToken: _token, chatId: _chat, words: typo.join(' '), pin: '246810'), isFalse);
      expect(r.s.errorMessage, contains('typo'));
      expect(r.vault.values, isEmpty);
    });

    test('v2 drive without a key id: listFiles is the gate', () async {
      final r = await v2Drive(withKeyId: false);
      final n = await r.start();
      final other = RecoveryWords.fromMasterKey(Kcrt.newMasterKey()).join(' ');
      expect(await n.restoreDrive(botToken: _token, chatId: _chat, words: other, pin: '246810'), isFalse);
      expect(r.s.errorMessage, contains('do not open this drive'));
      expect(r.vault.values, isEmpty);
    });

    test('a failed read saves nothing (B-29)', () async {
      final r = await v2Drive();
      r.client.listError = DriveReadException(DriveReadProblem.network, 'timeout');
      final n = await r.start();
      expect(await n.restoreDrive(botToken: _token, chatId: _chat, words: words.join(' '), pin: '246810'), isFalse);
      expect(r.s.errorMessage, 'Keepcrate could not connect to Telegram. Keepcrate did not change anything.');
      expect(r.vault.values, isEmpty);
    });

    test('refuses an empty chat and an old-format drive', () async {
      final r = _rig();
      final n = await r.start();
      expect(await n.restoreDrive(botToken: _token, chatId: _chat, words: words.join(' '), pin: '246810'), isFalse);
      expect(r.s.errorMessage, contains('no Keepcrate drive'));
      r.client.probe = const DriveProbe(DriveKind.legacyV1);
      expect(await n.restoreDrive(botToken: _token, chatId: _chat, words: words.join(' '), pin: '246810'), isFalse);
      expect(r.s.errorMessage, contains('old PIN'));
      expect(r.vault.values, isEmpty);
    });

    test('matching key id but unreadable list says "damaged", not "wrong words"', () async {
      final r = await v2Drive();
      r.client.driveMaster = Kcrt.newMasterKey(); // the list no longer opens
      final n = await r.start();
      expect(await n.restoreDrive(botToken: _token, chatId: _chat, words: words.join(' '), pin: '246810'), isFalse);
      expect(r.s.errorMessage, contains('are correct'));
      expect(r.s.errorMessage, contains('damaged'));
      expect(r.vault.values, isEmpty);
    });

    test('restoreCurrentDrive uses the saved bot and chat', () async {
      final (r, _) = await _setUpDrive();
      r.client
        ..probe = DriveProbe(DriveKind.v2, keyId: await _keyIdOf(master))
        ..driveMaster = Uint8List.fromList(master);
      r.client.token = null;
      expect(await r.n.restoreCurrentDrive(words: words.join(' '), pin: '112233'), isTrue, reason: r.s.errorMessage);
      expect(r.client.token, _token);
      expect(r.client.chatId, _chat);
      expect(r.client.keys!.masterKey, master);
      await r.n.lock();
      expect(await r.n.verifyPin('112233'), isTrue);
    });

    test('a failed restore while signed in keeps the user signed in, with the keys', () async {
      final (r, _) = await _setUpDrive();
      final liveMaster = Uint8List.fromList(r.client.keys!.masterKey);
      r.client.probe = DriveProbe(DriveKind.v2, keyId: await _keyIdOf(master));
      final other = RecoveryWords.fromMasterKey(Kcrt.newMasterKey()).join(' ');
      expect(await r.n.restoreDrive(botToken: _token, chatId: '-1009', words: other, pin: '246810'), isFalse);
      expect(r.s.status, AuthStatus.authenticated);
      expect(r.s.errorMessage, contains('different drive'));
      expect(r.client.keys!.masterKey, liveMaster, reason: 'the open drive still has its keys');
      expect(r.client.chatId, _chat, reason: 'the client points back at the saved chat');
    });
  });

  group('openLegacyDrive', () {
    String oldHash(String pin) => hash.sha256.convert(utf8.encode(pin)).toString();

    /// A device still set up by the old app (PIN 1234) on a v1 drive.
    Rig oldDevice() {
      final vault = MemoryKeyVault()
        ..values.addAll({
          'tg_bot_token': _token,
          'tg_chat_id': _chat,
          'app_pin_hash': oldHash('1234'),
          'app_has_pin': 'true',
        });
      final r = _rig(vault: vault);
      r.client
        ..probe = const DriveProbe(DriveKind.legacyV1)
        ..driveLegacy = KeyRing.legacyKey('1234');
      return r;
    }

    test('old-app device starts unauthenticated with legacyInstall set, and verifyPin does not use the old hash',
        () async {
      final r = oldDevice();
      final n = await r.start();
      expect(r.s.status, AuthStatus.unauthenticated);
      expect(r.s.legacyInstall, isTrue);
      expect(await n.verifyPin('1234'), isFalse);
      expect(r.client.keys, isNull);
    });

    test('wrong old PIN changes nothing', () async {
      final r = oldDevice();
      final before = Map.of(r.vault.values);
      final n = await r.start();
      expect(await n.openLegacyDrive(botToken: _token, chatId: _chat, oldPin: '9999', newPin: '123456'), isNull);
      expect(r.s.errorMessage, contains('does not open this drive'));
      expect(r.vault.values, before);

      // Reinstall case (no stored hash): the file list is the gate.
      final fresh = _rig(client: r.client);
      final n2 = await fresh.start();
      expect(await n2.openLegacyDrive(botToken: _token, chatId: _chat, oldPin: '9999', newPin: '123456'), isNull);
      expect(fresh.vault.values, isEmpty);
    });

    test('right old PIN upgrades, removes the old hash, keeps the legacy key', () async {
      final r = oldDevice();
      final n = await r.start();
      final words = await n.upgradeThisDevice(oldPin: '1234', newPin: '135790');
      expect(words, hasLength(24), reason: r.s.errorMessage);
      expect(r.vault.values['app_pin_hash'], isNotNull, reason: 'nothing changes before finishSetup');

      await n.finishSetup();
      expect(r.s.status, AuthStatus.authenticated);
      expect(r.vault.values.containsKey('app_pin_hash'), isFalse);
      expect(r.vault.values.containsKey('app_has_pin'), isFalse);
      expect(r.vault.values.values.any((v) => v.contains(oldHash('1234'))), isFalse,
          reason: 'the old key is stored nowhere in plaintext');
      expect(r.client.keys!.masterKey, RecoveryWords.toMasterKey(words!.join(' ')));
      expect(r.client.keys!.legacyKey, KeyRing.legacyKey('1234'));

      // Already upgraded: unlock loads both keys.
      final r2 = _rig(vault: r.vault, client: r.client);
      final n2 = await r2.start();
      await n2.lock();
      expect(await n2.verifyPin('135790'), isTrue);
      expect(r2.client.keys!.legacyKey, KeyRing.legacyKey('1234'));
      expect(r2.client.keys!.masterKey, RecoveryWords.toMasterKey(words.join(' ')));
    });

    test('new PIN must be 6+ digits', () async {
      final r = oldDevice();
      final n = await r.start();
      expect(await n.openLegacyDrive(botToken: _token, chatId: _chat, oldPin: '1234', newPin: '4321'), isNull);
      expect(r.s.errorMessage, contains('at least 6 digits'));
    });
  });

  group('verifyPin, lock, reveal', () {
    test('5 wrong PINs lock out; the lockout survives a restart; then backoff doubles', () async {
      final (r, _) = await _setUpDrive();
      await r.n.lock();
      for (var i = 1; i <= 4; i++) {
        expect(await r.n.verifyPin('000000'), isFalse);
        expect(r.s.attemptsLeft, 5 - i);
        expect(r.s.lockedUntil, isNull);
      }
      expect(await r.n.verifyPin('000000'), isFalse);
      expect(r.s.lockedUntil, r.clock.now.add(const Duration(seconds: 30)));
      expect(r.s.errorMessage, contains('Too many wrong passcodes'));
      expect(await r.n.verifyPin('123456'), isFalse, reason: 'even the right PIN waits out the lock');

      // Restart: a new notifier on the same device.
      final r2 = _rig(vault: r.vault, client: r.client, clock: r.clock);
      final n2 = await r2.start();
      expect(r2.s.status, AuthStatus.requiresPin);
      expect(r2.s.lockedUntil, r.clock.now.add(const Duration(seconds: 30)));
      expect(await n2.verifyPin('123456'), isFalse);

      r.clock.now = r.clock.now.add(const Duration(seconds: 31));
      expect(await n2.verifyPin('000000'), isFalse);
      expect(r2.s.lockedUntil, r.clock.now.add(const Duration(seconds: 60)));

      r.clock.now = r.clock.now.add(const Duration(seconds: 61));
      expect(await n2.verifyPin('123456'), isTrue);
      expect(r2.s.status, AuthStatus.authenticated);
      final after = PinAttempts.parse(r.vault.values['kc_pin_attempts']);
      expect(after.failures, 0, reason: 'a right passcode ends the run of failures');
      expect(after.total, 0, reason: 'and resets the total (decision 2026-12-11)');
      expect(r.vault.values.containsKey('kc_pin_wrap_v1'), isTrue, reason: 'never wipes data');
    });

    test('lock wipes the keys and calls clearKeys (B-19)', () async {
      final (r, _) = await _setUpDrive();
      final held = r.client.keys!;
      expect(held.masterKey.any((b) => b != 0), isTrue);
      final clearsBefore = r.client.clearKeysCalls;
      await r.n.lock();
      expect(r.client.clearKeysCalls, clearsBefore + 1);
      expect(r.client.keys, isNull);
      expect(held.masterKey.every((b) => b == 0), isTrue, reason: 'key bytes overwritten in memory');
      expect(r.s.status, AuthStatus.requiresPin);
      expect(r.s.recoveryNotSaved, isTrue, reason: 'the reminder survives a lock');
      expect(r.proxy.stops, 1);
    });

    test('revealRecoveryWords needs the correct PIN', () async {
      final (r, words) = await _setUpDrive();
      await expectLater(r.n.revealRecoveryWords('999999'), throwsA(isA<AuthFailure>()));
      expect(r.s.attemptsLeft, 4, reason: 'shares the attempt limit');
      expect(await r.n.revealRecoveryWords('123456'), words);
    });

    test('logout forgets the device; files are not touched', () async {
      final (r, _) = await _setUpDrive();
      await r.n.logout();
      expect(r.vault.values, isEmpty);
      expect(r.client.keys, isNull);
      expect(r.cache.cleared, isTrue);
      expect(r.s.status, AuthStatus.unauthenticated);
    });
  });

  test('findChats lists chats; a bad token shape fails before the network', () async {
    final r = _rig();
    final n = await r.start();
    expect((await n.findChats(_token)).single.id, _chat);
    await expectLater(n.findChats('nope'), throwsA(isA<AuthFailure>()));
    expect(r.client.token, _token, reason: 'the malformed token never reached the client');
  });

  test('no secret ever appears in errorMessage', () async {
    final master = Kcrt.newMasterKey();
    final words = RecoveryWords.fromMasterKey(master);
    final r = _rig();
    final n = await r.start();
    // Network errors that carry the token in their text (as Dio URLs do).
    final leaky = Exception('GET https://api.telegram.org/bot$_token/getUpdates failed');
    r.client.findChatsError = leaky;
    await expectLater(n.findChats(_token), throwsA(isA<AuthFailure>()));
    r.client.listError = leaky;
    r.client
      ..probe = DriveProbe(DriveKind.v2, keyId: await _keyIdOf(master))
      ..driveMaster = master;
    await n.restoreDrive(botToken: _token, chatId: _chat, words: words.join(' '), pin: '246810');
    r.client.connectionOk = false;
    await n.restoreDrive(botToken: _token, chatId: _chat, words: words.join(' '), pin: '246810');
    await n.openLegacyDrive(botToken: _token, chatId: _chat, oldPin: '1234', newPin: '246810');
    try {
      await n.createDrive(botToken: _token, chatId: _chat, pin: '246810');
    } on AuthFailure catch (e) {
      r.messages.add(e.message);
    }

    expect(r.messages, isNotEmpty);
    final secret = _token.split(':').last;
    for (final m in r.messages) {
      expect(m, isNot(contains(secret)));
      expect(m, isNot(contains('246810')));
      expect(m, isNot(contains('1234')));
      // A leak shows up as recovery words IN ORDER. Single words are not
      // checked: 54 BIP-39 words ("check", "again", "drive", "file", "key"…)
      // are ordinary words the app's own messages use, which made this test
      // fail at random (fixed 2026-12-11).
      final tokens = m.toLowerCase().split(RegExp(r'\W+'));
      for (var i = 0; i + 1 < words.length; i++) {
        for (var j = 0; j + 1 < tokens.length; j++) {
          expect(tokens[j] == words[i] && tokens[j + 1] == words[i + 1], isFalse,
              reason: 'message "$m" contains recovery words ${i + 1}-${i + 2} in order');
        }
      }
    }
  });

  group('round 2: S5 passcode limits', () {
    test('a damaged counter fails closed (locked, not 5 fresh tries)', () async {
      final (r, _) = await _setUpDrive();
      await r.n.lock();
      r.vault.values['kc_pin_attempts'] = '{not json';
      expect(await r.n.verifyPin('123456'), isFalse, reason: 'even the right passcode waits');
      expect(r.s.lockedUntil, isNotNull);
      expect(r.s.errorMessage, contains('Too many wrong passcodes'));
      r.clock.now = r.clock.now.add(const Duration(seconds: 31));
      expect(await r.n.verifyPin('123456'), isTrue);
    });

    test('a counter that cannot be read fails closed', () async {
      final (r, _) = await _setUpDrive();
      await r.n.lock();
      final vault = _ThrowingVault()..values.addAll(r.vault.values);
      final r2 = _rig(vault: vault, client: r.client, clock: r.clock);
      final n2 = await r2.start();
      expect(r2.s.lockedUntil, isNotNull, reason: 'startup shows the lock too');
      expect(await n2.verifyPin('123456'), isFalse);
      expect(r2.s.errorMessage, contains('Too many wrong passcodes'));
    });

    test('setting the clock back keeps the lock', () async {
      final (r, _) = await _setUpDrive();
      await r.n.lock();
      for (var i = 0; i < 5; i++) {
        await r.n.verifyPin('000000');
      }
      final t0 = r.clock.now;
      r.clock.now = t0.subtract(const Duration(hours: 2));
      expect(await r.n.verifyPin('123456'), isFalse);
      expect(r.s.errorMessage, contains('Too many wrong passcodes'));
      r.clock.now = t0.add(const Duration(seconds: 31));
      expect(await r.n.verifyPin('123456'), isTrue);
    });

    test('20 wrong passcodes in total need the recovery words; restoreCurrentDrive resets it', () async {
      final (r, words) = await _setUpDrive();
      await r.n.lock();
      for (var i = 0; i < 20; i++) {
        r.clock.now = r.clock.now.add(const Duration(hours: 25)); // past any lock
        expect(await r.n.verifyPin('000000'), isFalse);
      }
      expect(r.s.needsRecoveryWords, isTrue);
      expect(r.s.status, AuthStatus.requiresPin);
      expect(r.s.errorMessage, contains('recovery words'));
      r.clock.now = r.clock.now.add(const Duration(days: 30));
      expect(await r.n.verifyPin('123456'), isFalse, reason: 'the right passcode is refused too');
      expect(r.s.needsRecoveryWords, isTrue);
      await expectLater(r.n.revealRecoveryWords('123456'), throwsA(isA<AuthFailure>()));
      expect(r.vault.values.containsKey('kc_pin_wrap_v1'), isTrue, reason: 'never wipes data');

      // Survives a restart.
      final r2 = _rig(vault: r.vault, client: r.client, clock: r.clock);
      final n2 = await r2.start();
      expect(r2.s.needsRecoveryWords, isTrue);

      final master = RecoveryWords.toMasterKey(words.join(' '));
      r.client
        ..probe = DriveProbe(DriveKind.v2, keyId: await _keyIdOf(master))
        ..driveMaster = master;
      expect(await n2.restoreCurrentDrive(words: words.join(' '), pin: '778899'), isTrue, reason: r2.s.errorMessage);
      expect(r2.s.needsRecoveryWords, isFalse);
      await n2.lock();
      expect(await n2.verifyPin('778899'), isTrue);
    });
  });

  group('round 6: setup automation', () {
    test('waitForChats uses SetupTools, keeps the status, and maps errors', () async {
      final client = SetupFakeClient();
      final r = _rig(client: client);
      final n = await r.start();
      final before = r.s.status;
      final chats = await n.waitForChats(_token, wait: const Duration(seconds: 5));
      expect(chats.single.id, '-100777');
      expect(client.lastWait, const Duration(seconds: 5));
      expect(client.chatId, '');
      expect(r.s.status, before);

      client.waitError = Exception('GET https://api.telegram.org/bot$_token/getUpdates failed');
      await expectLater(n.waitForChats(_token),
          throwsA(isA<AuthFailure>().having((e) => e.message, 'message', isNot(contains('SECRET')))));
      expect(r.s.status, before);
      expect(r.s.errorMessage, isNull, reason: 'never changes the state');
      await expectLater(n.waitForChats('bad'), throwsA(isA<AuthFailure>()));
    });

    test('waitForChats falls back to findChats without SetupTools', () async {
      final r = _rig();
      final n = await r.start();
      expect((await n.waitForChats(_token)).single.id, _chat);
    });

    test('waitForChats while a drive is open keeps the client on its chat', () async {
      final r = _rig(client: SetupFakeClient());
      final n = await r.start();
      await n.createDrive(botToken: _token, chatId: _chat, pin: '123456');
      await n.finishSetup();
      await n.waitForChats(_token);
      expect(r.client.chatId, _chat);
      expect(r.client.keys, isNotNull);
    });

    test('runSelfTest: refused with no drive, works before finishSetup, finishSetup accepts its own list', () async {
      final client = SetupFakeClient();
      final r = _rig(client: client);
      final n = await r.start();
      final none = await n.runSelfTest();
      expect(none.ok, isFalse);
      expect(client.hadKeysDuringSelfTest, isNull, reason: 'not called');

      await n.createDrive(botToken: _token, chatId: _chat, pin: '123456');
      final steps = <SelfTestStep>[];
      final res = await n.runSelfTest(onStep: steps.add);
      expect(res.ok, isTrue);
      expect(client.hadKeysDuringSelfTest, isTrue);
      expect(steps, SelfTestStep.values);
      expect(client.keys, isNull, reason: 'keys leave the client again');
      expect(r.vault.values, isEmpty, reason: 'nothing saved before finishSetup');

      await n.finishSetup();
      expect(r.s.status, AuthStatus.authenticated, reason: r.s.errorMessage);
      expect((await n.runSelfTest()).ok, isTrue, reason: 'also when the drive is open');
    });

    test('finishSetup still refuses a v2 list made with another key', () async {
      final r = _rig(client: SetupFakeClient());
      final n = await r.start();
      await n.createDrive(botToken: _token, chatId: _chat, pin: '123456');
      r.client.probe = DriveProbe(DriveKind.v2, keyId: await Kcrt.keyId(Kcrt.newMasterKey()));
      await expectLater(n.finishSetup(), throwsA(isA<AuthFailure>()));
      expect(r.vault.values, isEmpty);
    });

    test('runSelfTest never throws and never leaks the token', () async {
      final client = SetupFakeClient()..selfTestFails = true;
      final r = _rig(client: client);
      final n = await r.start();
      await n.createDrive(botToken: _token, chatId: _chat, pin: '123456');
      final res = await n.runSelfTest();
      expect(res.ok, isFalse);
      expect(res.message, isNot(contains('SECRET')));
      final plain = _rig();
      expect((await (await plain.start()).runSelfTest()).ok, isFalse, reason: 'no SetupTools');
    });

    test('A7: progress and pending token round trip; credentials stay unwritten', () async {
      final r = _rig();
      final n = await r.start();
      expect(await n.loadSetupProgress(), isNull);
      await n.saveSetupProgress(const SetupProgress(step: 'chat', intent: 'newDrive'), pendingBotToken: _token);
      final p = (await n.loadSetupProgress())!;
      expect((p.step, p.intent, p.savedAt), ('chat', 'newDrive', r.clock.now));
      expect(await n.pendingBotToken(), _token);
      // B-29: a pending token is not a saved credential.
      expect(await r.vault.getCredentials(), isNull);
      expect(r.vault.values.containsKey('tg_bot_token'), isFalse);
      final r2 = _rig(vault: r.vault, client: r.client, clock: r.clock);
      await r2.start();
      expect(r2.s.status, AuthStatus.unauthenticated);

      // Saving again without a token keeps the token.
      await n.saveSetupProgress(const SetupProgress(step: 'passcode', intent: 'newDrive', chatId: _chat));
      expect(await n.pendingBotToken(), _token);
      expect((await n.loadSetupProgress())!.chatId, _chat);

      await n.clearSetupProgress(); // "Start over"
      expect(await n.loadSetupProgress(), isNull);
      expect(await n.pendingBotToken(), isNull);
    });

    test('A7: progress older than 7 days is ignored and cleared', () async {
      final r = _rig();
      final n = await r.start();
      await n.saveSetupProgress(const SetupProgress(step: 'chat', intent: 'newDrive'), pendingBotToken: _token);
      r.clock.now = r.clock.now.add(const Duration(days: 7, minutes: 1));
      expect(await n.loadSetupProgress(), isNull);
      expect(await n.pendingBotToken(), isNull);
      expect(r.vault.values, isEmpty);
      r.vault.values['kc_setup_progress'] = 'not json';
      expect(await n.loadSetupProgress(), isNull);
    });

    test('A7: finishSetup, restore and logout clear the progress and the pending token', () async {
      // finishSetup
      final r = _rig();
      final n = await r.start();
      await n.saveSetupProgress(const SetupProgress(step: 'words', intent: 'newDrive'), pendingBotToken: _token);
      await n.createDrive(botToken: _token, chatId: _chat, pin: '123456');
      expect(r.vault.values.containsKey('tg_bot_token'), isFalse, reason: 'not before finishSetup');
      await n.finishSetup();
      expect(r.vault.values.containsKey('kc_setup_token'), isFalse);
      expect(r.vault.values.containsKey('kc_setup_progress'), isFalse);

      // logout
      await n.saveSetupProgress(const SetupProgress(step: 'chat', intent: 'newDrive'), pendingBotToken: _token);
      await n.logout();
      expect(r.vault.values.containsKey('kc_setup_token'), isFalse);
      expect(r.vault.values.containsKey('kc_setup_progress'), isFalse);

      // restore
      final master = Kcrt.newMasterKey();
      final r3 = _rig();
      r3.client
        ..probe = DriveProbe(DriveKind.v2, keyId: await _keyIdOf(master))
        ..driveMaster = master;
      final n3 = await r3.start();
      await n3.saveSetupProgress(const SetupProgress(step: 'words', intent: 'existingDrive'), pendingBotToken: _token);
      expect(await n3.restoreDrive(botToken: _token, chatId: _chat, words: RecoveryWords.fromMasterKey(master).join(' '), pin: '123456'), isTrue);
      expect(r3.vault.values.containsKey('kc_setup_token'), isFalse);
      expect(r3.vault.values.containsKey('kc_setup_progress'), isFalse);
    });
  });

  group('round 3', () {
    test('N3: clock forward then back does not freeze a lock forever', () async {
      final (r, _) = await _setUpDrive();
      await r.n.lock();
      final t0 = r.clock.now;
      r.clock.now = t0.add(const Duration(days: 365)); // forward
      expect(await r.n.verifyPin('000000'), isFalse); // lastSeen = +1 year
      r.clock.now = t0; // back to the real time
      expect(await r.n.verifyPin('123456'), isFalse, reason: 'one 30 s lock from now');
      expect(r.s.lockedUntil, t0.add(const Duration(seconds: 30)));
      r.clock.now = t0.add(const Duration(seconds: 31));
      expect(await r.n.verifyPin('123456'), isTrue, reason: 'then normal, not locked until next year');
    });

    Future<(Rig, Uint8List)> staleDrive({bool withKeyId = true}) async {
      final r = _rig();
      final master = Kcrt.newMasterKey();
      r.client
        ..probe = DriveProbe(DriveKind.v2, keyId: withKeyId ? await _keyIdOf(master) : null)
        ..driveMaster = Uint8List.fromList(master)
        ..stalePointer = DriveReadException(DriveReadProblem.tampered, 'old pointer');
      return (r, master);
    }

    test('N4: right words + stale pointer: the pointer is forgotten and the restore works', () async {
      for (final problem in [DriveReadProblem.tampered, DriveReadProblem.missing]) {
        final (r, master) = await staleDrive();
        r.client.stalePointer = DriveReadException(problem, 'old pointer');
        final n = await r.start();
        final ok = await n.restoreDrive(
            botToken: _token, chatId: _chat, words: RecoveryWords.fromMasterKey(master).join(' '), pin: '123456');
        expect(ok, isTrue, reason: '$problem: ${r.s.errorMessage}');
        expect(r.client.forgetCalls, 1);
      }
    });

    test('N4: never forgets a pointer without the matching words', () async {
      // Drive without a key id: words can't be proven before reading.
      final (r, master) = await staleDrive(withKeyId: false);
      final n = await r.start();
      expect(
          await n.restoreDrive(
              botToken: _token, chatId: _chat, words: RecoveryWords.fromMasterKey(master).join(' '), pin: '123456'),
          isFalse);
      // Wrong words for a drive with a key id.
      final (r2, _) = await staleDrive();
      final n2 = await r2.start();
      final other = RecoveryWords.fromMasterKey(Kcrt.newMasterKey()).join(' ');
      expect(await n2.restoreDrive(botToken: _token, chatId: _chat, words: other, pin: '123456'), isFalse);
      // Old-passcode path.
      final r3 = _rig();
      r3.client
        ..probe = const DriveProbe(DriveKind.legacyV1)
        ..driveLegacy = KeyRing.legacyKey('1234')
        ..stalePointer = DriveReadException(DriveReadProblem.tampered, 'old pointer');
      final n3 = await r3.start();
      expect(await n3.openLegacyDrive(botToken: _token, chatId: _chat, oldPin: '1234', newPin: '123456'), isNull);
      expect(r.client.forgetCalls + r2.client.forgetCalls + r3.client.forgetCalls, 0);
      expect(r.vault.values, isEmpty);
    });

    test('N4: VaultIndexPointerStore.clearFor forgets only that chat', () async {
      final vault = MemoryKeyVault()..values.addAll({'tg_bot_token': _token, 'tg_chat_id': _chat});
      final store = VaultIndexPointerStore(vault);
      await store.save(const IndexPointer(messageId: 1, fileId: 'f1', chatId: _chat, format: 2));
      await store.save(const IndexPointer(messageId: 2, fileId: 'f2', chatId: '-100b', format: 2));
      await store.clearFor('-100b');
      expect(await VaultIndexPointerStore(vault).loadFor('-100b'), isNull);
      expect((await VaultIndexPointerStore(vault).loadFor(_chat))!.messageId, 1);
    });
  });

  group('round 2: other fixes', () {
    test('foreign pin: checkChat reports it, createDrive/restore/legacy refuse it', () async {
      final r = _rig();
      r.client.probe = const DriveProbe(DriveKind.foreignPin);
      final n = await r.start();
      expect((await n.checkChat(_token, _chat)).kind, DriveKind.foreignPin);
      const msg = 'The pinned message in this chat is not a Keepcrate file list. Unpin it in Telegram, then tap Check again. '
          'Keepcrate did not change anything.';
      await expectLater(n.createDrive(botToken: _token, chatId: _chat, pin: '123456'),
          throwsA(isA<AuthFailure>().having((e) => e.message, 'message', msg)));
      final w = RecoveryWords.fromMasterKey(Kcrt.newMasterKey()).join(' ');
      expect(await n.restoreDrive(botToken: _token, chatId: _chat, words: w, pin: '123456'), isFalse);
      expect(r.s.errorMessage, msg);
      expect(await n.openLegacyDrive(botToken: _token, chatId: _chat, oldPin: '1234', newPin: '123456'), isNull);
      expect(r.s.errorMessage, msg);
      expect(r.vault.values, isEmpty);
    });

    test('restoreDrive retries a failed old-hash removal, records it, and the next unlock finishes it', () async {
      final vault = _FlakyDeleteVault(failures: 2)
        ..values.addAll({'app_pin_hash': 'x', 'app_has_pin': 'true'});
      final r = _rig(vault: vault);
      final master = Kcrt.newMasterKey();
      r.client
        ..probe = DriveProbe(DriveKind.v2, keyId: await _keyIdOf(master))
        ..driveMaster = master;
      final n = await r.start();
      final ok = await n.restoreDrive(
          botToken: _token, chatId: _chat, words: RecoveryWords.fromMasterKey(master).join(' '), pin: '123456');
      expect(ok, isTrue, reason: 'a failed cleanup does not stop the restore');
      expect(vault.deleteAttempts, 2, reason: 'one retry');
      expect(vault.values['kc_legacy_cleanup_pending'], 'true');
      expect(r.s.errorMessage, isNull);
      await n.lock();
      expect(await n.verifyPin('123456'), isTrue);
      expect(vault.values.containsKey('app_pin_hash'), isFalse);
      expect(vault.values.containsKey('kc_legacy_cleanup_pending'), isFalse);
    });

    test('lock forgets the cache key but keeps the encrypted file; logout deletes it', () async {
      final (r, _) = await _setUpDrive();
      await r.n.lock();
      expect(r.cache.keyCleared, isTrue);
      expect(r.cache.cleared, isFalse);
      await r.n.logout();
      expect(r.cache.cleared, isTrue);
    });

    test('file-list pointers are kept per chat, with every field; the old pointer migrates', () async {
      final vault = MemoryKeyVault()
        ..values.addAll({'tg_bot_token': _token, 'tg_chat_id': _chat, 'index_message_id': '42', 'index_file_id': 'f42'});
      final store = VaultIndexPointerStore(vault);
      expect(await store.loadFor('-100other'), isNull, reason: 'the old pointer belongs to the saved chat only');
      final m = (await store.loadFor(_chat))!;
      expect((m.messageId, m.fileId, m.chatId), (42, 'f42', _chat));
      expect(vault.values.containsKey('index_message_id'), isFalse, reason: 'migrated once');
      expect((await store.load())!.messageId, 42);

      await store.save(const IndexPointer(
          messageId: 7, fileId: 'f7', chatId: '-100b', format: 2, keyIdHex: 'abcd', listVersion: 9));
      final b = (await store.loadFor('-100b'))!;
      expect((b.messageId, b.fileId, b.chatId, b.format, b.keyIdHex, b.listVersion), (7, 'f7', '-100b', 2, 'abcd', 9));
      expect((await store.loadFor(_chat))!.messageId, 42, reason: 'other chat untouched');
      expect((await store.load())!.chatId, '-100b', reason: 'load() = most recently saved chat');

      await store.save(const IndexPointer(messageId: 8, fileId: 'f8')); // no chat id: the saved chat
      expect((await store.loadFor(_chat))!.messageId, 8);

      // A new store instance (= app restart) reads every field back.
      final b2 = (await VaultIndexPointerStore(vault).loadFor('-100b'))!;
      expect((b2.messageId, b2.fileId, b2.chatId, b2.format, b2.keyIdHex, b2.listVersion),
          (7, 'f7', '-100b', 2, 'abcd', 9));

      // Logout keeps the pointers (downgrade guard, S1) and drops the rest.
      await vault.clearAll();
      expect(vault.values.keys.every((k) => k.startsWith('kc_index_ptr')), isTrue, reason: '${vault.values.keys}');
      expect((await VaultIndexPointerStore(vault).loadFor('-100b'))!.listVersion, 9);
      expect(await vault.getCredentials(), isNull);
    });
  });

  group('round 2: S3 auto-lock', () {
    Future<Rig> signedIn(WidgetTester tester, Duration Function() elapsed, {DateTime Function()? wall}) async {
      late Rig r;
      await tester.runAsync(() async {
        (r, _) = await _setUpDrive();
      });
      await tester.pumpWidget(UncontrolledProviderScope(
        container: r.c,
        child: AutoLock(elapsed: elapsed, wallClock: wall ?? () => DateTime(2026, 12, 11), child: const SizedBox()),
      ));
      return r;
    }

    testWidgets('locks 60 s after going to the background, not before', (tester) async {
      var t = Duration.zero;
      final r = await signedIn(tester, () => t);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump(const Duration(seconds: 59));
      expect(r.s.status, AuthStatus.authenticated);
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      expect(r.s.status, AuthStatus.requiresPin);
      expect(r.client.keys, isNull);
    });

    testWidgets('coming back within the grace keeps it open; a long absence locks on resume', (tester) async {
      var t = Duration.zero;
      final r = await signedIn(tester, () => t);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      t = const Duration(seconds: 10);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump(const Duration(seconds: 120));
      expect(r.s.status, AuthStatus.authenticated, reason: 'the timer was cancelled');

      // Timers didn't run while away (suspended app): the resume check locks.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      t = const Duration(minutes: 5);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(r.s.status, AuthStatus.requiresPin);
    });

    testWidgets('N2: resume locks if EITHER clock says the grace passed', (tester) async {
      var mono = Duration.zero;
      var wall = DateTime(2026, 12, 11, 12);
      final r = await signedIn(tester, () => mono, wall: () => wall);

      // Phone slept: the monotonic clock barely moved, the wall clock did.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      mono = const Duration(seconds: 5);
      wall = wall.add(const Duration(minutes: 10));
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(r.s.status, AuthStatus.requiresPin);

      // Wall clock set back while away: the monotonic clock still locks.
      await tester.runAsync(() => r.n.verifyPin('123456'));
      expect(r.s.status, AuthStatus.authenticated);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      mono = mono + const Duration(minutes: 3);
      wall = wall.subtract(const Duration(hours: 1));
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(r.s.status, AuthStatus.requiresPin);

      // Both short: stays open.
      await tester.runAsync(() => r.n.verifyPin('123456'));
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      mono = mono + const Duration(seconds: 5);
      wall = wall.add(const Duration(seconds: 5));
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(r.s.status, AuthStatus.authenticated);
    });

    testWidgets('locks at once when detached', (tester) async {
      final r = await signedIn(tester, () => Duration.zero);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.detached);
      await tester.pump();
      expect(r.s.status, AuthStatus.requiresPin);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    });
  });
}


/// Storage that refuses to read the attempt counter.
class _ThrowingVault extends MemoryKeyVault {
  @override
  Future<String?> read(String key) async {
    if (key == 'kc_pin_attempts') throw Exception('keystore unavailable');
    return super.read(key);
  }

  @override
  Future<void> write(String key, String value) async {
    if (key == 'kc_pin_attempts') throw Exception('keystore unavailable');
    return super.write(key, value);
  }
}

/// Storage whose first [failures] deletes of the old hash fail.
class _FlakyDeleteVault extends MemoryKeyVault {
  _FlakyDeleteVault({required this.failures});
  int failures;
  int deleteAttempts = 0;
  @override
  Future<void> delete(String key) async {
    if (key == 'app_pin_hash') {
      deleteAttempts++;
      if (failures > 0) {
        failures--;
        throw Exception('keystore busy');
      }
    }
    return super.delete(key);
  }
}
