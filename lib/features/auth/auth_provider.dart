import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/crypto/bip39_english.dart';
import '../../core/crypto/drive_keys.dart';
import '../../core/crypto/kcrt_format.dart';
import '../../core/crypto/key_ring.dart';
import '../../core/providers.dart';
import '../../core/storage/key_vault.dart';
import '../../core/telegram/drive_errors.dart';
import '../../core/telegram/v2/setup_tools_api.dart';
import '../dashboard/dashboard_provider.dart';
import 'biometric_unlock.dart';

enum AuthStatus {
  initializing,
  unauthenticated,
  requiresPin,
  authenticated,
  loading,
  error,
}

class AuthState {
  final AuthStatus status;
  final String? errorMessage;

  /// Wrong PINs left before the next lockout (null when not relevant).
  final int? attemptsLeft;

  /// Set while PIN entry is locked out.
  final DateTime? lockedUntil;

  /// The user has not confirmed writing down the 24 words yet.
  final bool recoveryNotSaved;

  /// This device still has the old app's PIN setup (B-04): offer
  /// [AuthNotifier.upgradeThisDevice] instead of a fresh setup.
  final bool legacyInstall;

  /// Too many wrong passcodes on this device (cumulative cap): the passcode
  /// is refused until the 24 words are entered (restoreCurrentDrive).
  final bool needsRecoveryWords;

  /// Fingerprint / face unlock is on for this device (round 7). Always false
  /// while [needsRecoveryWords] is set.
  final bool biometricEnabled;

  AuthState({
    required this.status,
    this.errorMessage,
    this.attemptsLeft,
    this.lockedUntil,
    this.recoveryNotSaved = false,
    this.legacyInstall = false,
    this.needsRecoveryWords = false,
    this.biometricEnabled = false,
  });

  /// Null arguments keep the current value (fields can't be cleared this way;
  /// build a fresh AuthState for that).
  AuthState copyWith({
    AuthStatus? status,
    String? errorMessage,
    int? attemptsLeft,
    DateTime? lockedUntil,
    bool? recoveryNotSaved,
    bool? legacyInstall,
    bool? needsRecoveryWords,
    bool? biometricEnabled,
  }) {
    return AuthState(
      status: status ?? this.status,
      errorMessage: errorMessage ?? this.errorMessage,
      attemptsLeft: attemptsLeft ?? this.attemptsLeft,
      lockedUntil: lockedUntil ?? this.lockedUntil,
      recoveryNotSaved: recoveryNotSaved ?? this.recoveryNotSaved,
      legacyInstall: legacyInstall ?? this.legacyInstall,
      needsRecoveryWords: needsRecoveryWords ?? this.needsRecoveryWords,
      biometricEnabled: biometricEnabled ?? this.biometricEnabled,
    );
  }

  AuthState _withBio(bool on) => on == biometricEnabled
      ? this
      : AuthState(
          status: status,
          errorMessage: errorMessage,
          attemptsLeft: attemptsLeft,
          lockedUntil: lockedUntil,
          recoveryNotSaved: recoveryNotSaved,
          legacyInstall: legacyInstall,
          needsRecoveryWords: needsRecoveryWords,
          biometricEnabled: on,
        );
}

/// A plain sentence for the user. Never contains a token, PIN or key.
class AuthFailure implements Exception {
  AuthFailure(this.message);
  final String message;
  @override
  String toString() => 'AuthFailure: $message';
}

/// Clock for the PIN lockout (overridden in tests).
final authClockProvider = Provider<DateTime Function()>((ref) => DateTime.now);

/// Argon2id cost for new wraps (tests override with tiny values).
final argon2ParamsProvider = Provider<Argon2Params>((ref) => Argon2Params.standard);

/// A drive checked and ready, held in memory until [AuthNotifier.finishSetup].
class _Pending {
  _Pending({
    required this.botToken,
    required this.chatId,
    required this.keys,
    required this.wrapJson,
    required this.keyIdHex,
    required this.expectedKind,
  });
  final String botToken;
  final String chatId;
  final DriveKeys keys;
  final String wrapJson;
  final String keyIdHex;
  final DriveKind expectedKind;
  bool recoveryNotSaved = true;
}

class AuthNotifier extends StateNotifier<AuthState> {
  final Ref _ref;

  /// Completes when the saved state has been read at startup.
  late final Future<void> ready;

  DriveKeys? _keys;
  _Pending? _pending;
  bool _pinBusy = false;
  bool _setupBusy = false;
  AuthStatus _before = AuthStatus.unauthenticated;

  AuthNotifier(this._ref) : super(AuthState(status: AuthStatus.initializing)) {
    ready = _init();
  }

  /// Whether the biometric wrap is stored; every state carries it.
  bool _bioEnabled = false;

  @override
  set state(AuthState value) => super.state = value._withBio(_bioEnabled && !value.needsRecoveryWords);

  KeyVault get _vault => _ref.read(keyVaultProvider);
  DateTime _now() => _ref.read(authClockProvider)();

  Future<void> _init() async {
    final vault = _vault;
    final wrap = await vault.getPinWrap();
    final creds = await vault.getCredentials();
    final rns = await vault.getRecoveryNotSaved();
    if (wrap != null && creds != null) {
      _bioEnabled = await vault.hasBiometric();
      final a = await _loadAttempts();
      final locked = a.isLocked(_now());
      state = AuthState(
        status: AuthStatus.requiresPin,
        attemptsLeft: locked ? 0 : a.attemptsLeft,
        lockedUntil: locked ? a.lockedUntil : null,
        recoveryNotSaved: rns,
        needsRecoveryWords: a.capReached,
        errorMessage: a.capReached ? _capMessage : null,
      );
    } else {
      final legacy = creds != null && await vault.getLegacyPinHash() != null;
      state = AuthState(status: AuthStatus.unauthenticated, legacyInstall: legacy);
    }
  }

  // ---- helpers --------------------------------------------------------------

  static String _plain(Object e) {
    if (e is AuthFailure) return e.message;
    if (e is DriveReadException) return e.userMessage;
    if (e is DriveWriteException) return e.userMessage;
    if (e is VaultWriteException) return 'Keepcrate could not save your keys on this device. Try again.';
    return 'An error occurred. Keepcrate did not change anything.';
  }

  /// Logs the error type only: messages from the network layer can carry the
  /// bot URL with the token in it.
  static void _log(String where, Object e) => debugPrint('Auth $where failed: ${e.runtimeType}');

  /// A failed call keeps the user where they were: signed in stays signed
  /// in, the passcode screen stays (only the error changes).
  AuthStatus _keptStatus() {
    final s = state.status == AuthStatus.loading ? _before : state.status;
    return (s == AuthStatus.authenticated || s == AuthStatus.requiresPin) ? s : AuthStatus.unauthenticated;
  }

  void _fail(Object e, {AuthStatus? status}) {
    state = AuthState(
      status: status ?? _keptStatus(),
      errorMessage: _plain(e),
      recoveryNotSaved: state.recoveryNotSaved,
      legacyInstall: state.legacyInstall,
      needsRecoveryWords: state.needsRecoveryWords,
    );
  }

  void _setLoading() {
    if (state.status != AuthStatus.loading) _before = state.status;
    state = AuthState(
      status: AuthStatus.loading,
      recoveryNotSaved: state.recoveryNotSaved,
      legacyInstall: state.legacyInstall,
      needsRecoveryWords: state.needsRecoveryWords,
    );
  }

  static const _foreignPinMessage =
      'The pinned message in this chat is not a Keepcrate file list. Unpin it in Telegram, then tap Check again. '
      'Keepcrate did not change anything.';

  static const _capMessage = 'Too many wrong passcodes on this device. Enter your 24 recovery words to unlock it.';

  static final _tokenShape = RegExp(r'^[0-9]{3,15}:[A-Za-z0-9_-]{20,64}$');

  static void _checkToken(String token) {
    if (!_tokenShape.hasMatch(token.trim())) {
      throw AuthFailure('That text does not look like a bot token. Copy the token again from BotFather.');
    }
  }

  static void _checkNewPin(String pin) {
    if (!KeyRing.isValidNewPin(pin)) throw AuthFailure('Choose a passcode of at least 6 digits.');
  }

  Future<void> _connect(String token, String chatId) async {
    _checkToken(token);
    if (chatId.trim().isEmpty) throw AuthFailure('Choose the chat that holds your drive.');
    final client = _ref.read(telegramClientProvider);
    await client.initialize(token.trim(), chatId.trim());
    if (!await client.testConnection()) {
      throw AuthFailure(
          'The bot cannot use that chat. Make sure that the token is correct. '
          'Make sure that the bot is in the chat, as an admin for a channel.');
    }
  }

  static DriveKeys _copy(DriveKeys k) => DriveKeys(
        masterKey: Uint8List.fromList(k.masterKey),
        legacyKey: k.legacyKey == null ? null : Uint8List.fromList(k.legacyKey!),
      );

  /// After a failed setup call while signed in: point the client back at the
  /// saved drive with the keys in memory (setup calls re-initialize it).
  Future<void> _resumeSession() async {
    final keys = _keys;
    if (keys == null) return;
    try {
      final creds = await _vault.getCredentials();
      final client = _ref.read(telegramClientProvider);
      if (creds != null) await client.initialize(creds['botToken']!, creds['chatId']!);
      client.setKeys(keys);
    } catch (e) {
      _log('resume', e);
    }
  }

  void _busyOrThrow() {
    if (_setupBusy) throw AuthFailure('Wait for the current step to finish.');
    _setupBusy = true;
  }

  void _dropPending() {
    _pending?.keys.wipe();
    _pending = null;
  }

  Future<void> _startProxy() async {
    try {
      await _ref.read(localStreamProxyProvider).start();
    } catch (e) {
      _log('proxy start', e);
    }
  }

  /// Checks that [keys] open the drive the client points at, by reading its
  /// file list. Leaves the client without keys afterwards.
  ///
  /// N4: [forgetPointerOnStale] is set ONLY on the words-restore path when the
  /// drive's own key id matches the words. Then a "missing"/"tampered" read
  /// can come from this device's old pointer (kept after logout), so it is
  /// forgotten and the list read once more. No other path forgets pointers.
  Future<void> _proveKeysOpenDrive(DriveKeys keys, String lockedMessage, {bool forgetPointerOnStale = false}) async {
    final client = _ref.read(telegramClientProvider);
    client.setKeys(_copy(keys));
    try {
      try {
        await client.listFiles();
      } on DriveReadException catch (e) {
        final stale = e.problem == DriveReadProblem.missing || e.problem == DriveReadProblem.tampered;
        if (!(forgetPointerOnStale && stale)) rethrow;
        _log('stale pointer, forgetting it', e);
        await client.forgetDrivePointer();
        await client.listFiles();
      }
    } on DriveReadException catch (e) {
      throw e.problem == DriveReadProblem.locked ? AuthFailure(lockedMessage) : e;
    } finally {
      client.clearKeys();
    }
  }

  // ---- setup ----------------------------------------------------------------

  /// Chats the bot can see. Throws [AuthFailure] with a plain message.
  Future<List<ChatCandidate>> findChats(String botToken) async {
    try {
      _checkToken(botToken);
      final client = _ref.read(telegramClientProvider);
      await client.initialize(botToken.trim(), '');
      return await client.findChats();
    } catch (e) {
      _log('findChats', e);
      await _resumeSession();
      _fail(e);
      throw AuthFailure(_plain(e));
    }
  }

  /// The bot's @username for [botToken] (getMe), or null on any failure.
  /// Never throws and never changes [state]: setup uses it only for the
  /// one-tap "add the bot to a channel" link, so a failure just hides it.
  Future<String?> botUsername(String botToken) async {
    try {
      if (!_tokenShape.hasMatch(botToken.trim())) return null;
      final client = _ref.read(telegramClientProvider);
      await client.initialize(botToken.trim(), '');
      final name = await client.botUsername();
      // Telegram usernames: 5-32 letters, digits and underscores.
      return name != null && RegExp(r'^[A-Za-z0-9_]{5,32}$').hasMatch(name) ? name : null;
    } catch (e) {
      _log('botUsername', e);
      await _resumeSession();
      return null;
    }
  }

  /// A3/A4: waits up to [wait] for the chats the bot can use (long poll).
  /// Falls back to [findChats] when the client has no SetupTools. Never
  /// changes [state]. Throws [AuthFailure] with a plain message.
  Future<List<ChatCandidate>> waitForChats(String botToken, {Duration wait = const Duration(seconds: 20)}) async {
    final client = _ref.read(telegramClientProvider);
    try {
      _checkToken(botToken);
      await client.initialize(botToken.trim(), '');
      if (client is SetupTools) return await (client as SetupTools).waitForChats(wait: wait);
      return await client.findChats();
    } catch (e) {
      _log('waitForChats', e);
      throw AuthFailure(_plain(e));
    } finally {
      // A drive that is open stays connected to its own chat.
      await _resumeSession();
    }
  }

  /// A6: the end-to-end drive check. Runs when the drive is open, or right
  /// before [finishSetup] with the new keys. Never throws.
  Future<SelfTestResult> runSelfTest({void Function(SelfTestStep step)? onStep}) async {
    final client = _ref.read(telegramClientProvider);
    if (client is! SetupTools) {
      return const SelfTestResult(ok: false, message: 'This version of Keepcrate cannot do the drive check.');
    }
    final p = _pending;
    final open = state.status == AuthStatus.authenticated && _keys != null;
    if (!open && p == null) {
      return const SelfTestResult(ok: false, message: 'Make or open a drive first. Then do the drive check.');
    }
    try {
      if (!open) {
        await client.initialize(p!.botToken, p.chatId);
        client.setKeys(_copy(p.keys));
      }
      return await (client as SetupTools).selfTest(onStep: onStep);
    } catch (e) {
      _log('selfTest', e);
      return const SelfTestResult(ok: false, message: 'The drive check stopped. Try again.');
    } finally {
      if (!open) client.clearKeys();
    }
  }

  // ---- A7: setup resume -----------------------------------------------------

  static const Duration setupProgressMaxAge = Duration(days: 7);

  /// The saved setup step, or null. Progress older than 7 days (or from the
  /// future) is ignored and cleared, together with the pending bot token.
  Future<SetupProgress?> loadSetupProgress() async {
    final raw = await _vault.getSetupProgressJson();
    if (raw == null) return null;
    SetupProgress? p;
    try {
      p = SetupProgress.fromJson(jsonDecode(raw));
    } catch (_) {
      p = null;
    }
    final saved = p?.savedAt;
    final now = _now();
    if (p == null || saved == null || now.difference(saved) > setupProgressMaxAge || saved.isAfter(now.add(const Duration(minutes: 5)))) {
      await _vault.clearSetupProgress();
      return null;
    }
    return p;
  }

  /// Saves the setup step (time-stamped now). The bot token, if given, goes
  /// to its own secure key, never to the saved credentials (B-29).
  Future<void> saveSetupProgress(SetupProgress p, {String? pendingBotToken}) async {
    final stamped = SetupProgress(step: p.step, intent: p.intent, chatId: p.chatId, savedAt: _now());
    final token = pendingBotToken?.trim();
    await _vault.saveSetupProgressJson(jsonEncode(stamped.toJson()),
        token: (token != null && _tokenShape.hasMatch(token)) ? token : null);
  }

  /// The bot token of an unfinished setup, or null (also null when the
  /// saved progress is too old).
  Future<String?> pendingBotToken() async {
    if (await loadSetupProgress() == null) {
      await _vault.clearSetupProgress();
      return null;
    }
    return _vault.getSetupToken();
  }

  /// "Start over", and after setup ends: forgets the step and the token.
  Future<void> clearSetupProgress() => _vault.clearSetupProgress();

  /// What the chat holds (empty, old drive, v2 drive). Throws [AuthFailure].
  Future<DriveProbe> checkChat(String botToken, String chatId) async {
    try {
      await _connect(botToken, chatId);
      return await _ref.read(telegramClientProvider).probeDrive();
    } catch (e) {
      _log('checkChat', e);
      await _resumeSession();
      _fail(e);
      throw AuthFailure(_plain(e));
    }
  }

  /// Makes a new master key for an EMPTY chat and returns its 24 words.
  /// Saves nothing and does not sign in: call [finishSetup] after the user
  /// has the words. Throws [AuthFailure].
  Future<List<String>> createDrive({required String botToken, required String chatId, required String pin}) async {
    _busyOrThrow();
    _dropPending();
    _setLoading();
    try {
      _checkNewPin(pin);
      await _connect(botToken, chatId);
      final probe = await _ref.read(telegramClientProvider).probeDrive();
      if (probe.kind == DriveKind.foreignPin) throw AuthFailure(_foreignPinMessage);
      if (probe.kind != DriveKind.empty) {
        throw AuthFailure('This chat already has a Keepcrate drive. To open it, choose "Open my drive". '
            'Keepcrate did not change anything.');
      }
      final keys = DriveKeys(masterKey: KeyRing.newMasterKey());
      final wrap = await KeyRing.wrap(keys, pin, params: _ref.read(argon2ParamsProvider));
      _pending = _Pending(
        botToken: botToken.trim(),
        chatId: chatId.trim(),
        keys: keys,
        wrapJson: wrap,
        keyIdHex: await KeyRing.keyIdHex(keys.masterKey),
        expectedKind: DriveKind.empty,
      );
      state = AuthState(status: _keptStatus(), recoveryNotSaved: true);
      return RecoveryWords.fromMasterKey(keys.masterKey);
    } catch (e) {
      _log('createDrive', e);
      _dropPending();
      await _resumeSession();
      _fail(e);
      throw AuthFailure(_plain(e));
    } finally {
      _setupBusy = false;
    }
  }

  /// Saves the drive made by [createDrive] or [openLegacyDrive] and signs in.
  /// Throws [AuthFailure].
  Future<void> finishSetup() async {
    final p = _pending;
    if (p == null) {
      _fail(AuthFailure('Setup did not finish. Start again.'));
      throw AuthFailure('Setup did not finish. Start again.');
    }
    _busyOrThrow();
    _setLoading();
    try {
      final client = _ref.read(telegramClientProvider);
      await client.initialize(p.botToken, p.chatId);
      // The chat must still be what it was when the words were made.
      final probe = await client.probeDrive();
      // A drive check before finishSetup (A6) leaves a v2 file list made with
      // THIS key: accept that, nothing else.
      final ownList = probe.kind == DriveKind.v2 &&
          probe.keyId != null &&
          KeyRing.hex(probe.keyId!) == p.keyIdHex;
      if (probe.kind != p.expectedKind && !ownList) {
        throw AuthFailure('This chat changed during the setup. Start again. Keepcrate did not change anything.');
      }
      final vault = _vault;
      await vault.savePinWrap(p.wrapJson); // also turns biometric unlock off
      _bioEnabled = false;
      await vault.saveDriveKeyId(p.keyIdHex);
      await vault.saveCredentials(botToken: p.botToken, chatId: p.chatId);
      await vault.setRecoveryNotSaved(p.recoveryNotSaved);
      await vault.clearAttempts();
      if (p.expectedKind == DriveKind.legacyV1) {
        // Last: only after the new wrap is safely stored (B-04).
        await vault.deleteLegacyPinHash();
      }
      _keys?.wipe();
      _keys = _copy(p.keys);
      client.setKeys(_keys!);
      final rns = p.recoveryNotSaved;
      _dropPending();
      await vault.clearSetupProgress();
      if (_before != AuthStatus.authenticated) await _startProxy();
      state = AuthState(status: AuthStatus.authenticated, recoveryNotSaved: rns);
    } catch (e) {
      _log('finishSetup', e);
      await _resumeSession();
      _fail(e);
      throw AuthFailure(_plain(e));
    } finally {
      _setupBusy = false;
    }
  }

  /// Opens an existing v2 drive with its 24 words and sets a new PIN on this
  /// device. Saves nothing unless the words open the drive's file list.
  Future<bool> restoreDrive({
    required String botToken,
    required String chatId,
    required String words,
    required String pin,
  }) async {
    if (_setupBusy) return false;
    _setupBusy = true;
    _dropPending();
    _setLoading();
    DriveKeys? keys;
    try {
      _checkNewPin(pin);
      final master = _parseWords(words);
      keys = DriveKeys(masterKey: master);
      await _connect(botToken, chatId);
      final client = _ref.read(telegramClientProvider);
      final probe = await client.probeDrive();
      switch (probe.kind) {
        case DriveKind.empty:
          throw AuthFailure('This chat has no Keepcrate drive yet. Keepcrate did not change anything.');
        case DriveKind.legacyV1:
          throw AuthFailure('An older version of Keepcrate made this drive. Open it with your old PIN.');
        case DriveKind.foreignPin:
          throw AuthFailure(_foreignPinMessage);
        case DriveKind.v2:
          break;
      }
      final keyId = await Kcrt.keyId(master);
      if (probe.keyId != null && !KeyRing.constantTimeEquals(probe.keyId!, keyId)) {
        throw AuthFailure('These recovery words belong to a different drive. Keepcrate did not change anything.');
      }
      // Key id known to match (from the drive, or from this device for the
      // same chat): a list that won't open is damaged, not a wrong key.
      var keyMatched = probe.keyId != null;
      if (!keyMatched) {
        final creds = await _vault.getCredentials();
        final stored = await _vault.getDriveKeyId();
        keyMatched = creds?['chatId'] == chatId.trim() && stored == KeyRing.hex(keyId);
      }
      await _proveKeysOpenDrive(
          keys,
          forgetPointerOnStale: probe.keyId != null && KeyRing.constantTimeEquals(probe.keyId!, keyId),
          keyMatched
              ? "These recovery words are correct, but the drive's file list is damaged. Keepcrate did not change anything."
              : 'These recovery words do not open this drive. Keepcrate did not change anything.');

      final wrap = await KeyRing.wrap(keys, pin, params: _ref.read(argon2ParamsProvider));
      final vault = _vault;
      await vault.savePinWrap(wrap); // also turns biometric unlock off
      _bioEnabled = false;
      await vault.saveDriveKeyId(KeyRing.hex(keyId));
      await vault.saveCredentials(botToken: botToken.trim(), chatId: chatId.trim());
      await vault.setRecoveryNotSaved(false);
      await vault.clearAttempts();
      await _deleteLegacyHashWithRetry();

      _keys?.wipe();
      _keys = keys;
      keys = null;
      client.setKeys(_keys!);
      await vault.clearSetupProgress();
      if (_before != AuthStatus.authenticated) await _startProxy();
      state = AuthState(status: AuthStatus.authenticated);
      return true;
    } catch (e) {
      _log('restoreDrive', e);
      keys?.wipe();
      await _resumeSession();
      _fail(e);
      return false;
    } finally {
      _setupBusy = false;
    }
  }

  /// Removes the old app's plaintext hash; one retry, then records the
  /// failure so the next unlock tries again. Logs the error type only.
  Future<void> _deleteLegacyHashWithRetry() async {
    final vault = _vault;
    for (var i = 0; i < 2; i++) {
      try {
        await vault.deleteLegacyPinHash();
        await vault.setLegacyCleanupPending(false);
        return;
      } catch (e) {
        _log('old passcode removal (try ${i + 1})', e);
      }
    }
    await vault.setLegacyCleanupPending(true);
  }

  /// [restoreDrive] for the drive this device is already connected to (no
  /// token or chat asked again), e.g. "Enter recovery key" from the drive.
  Future<bool> restoreCurrentDrive({required String words, required String pin}) async {
    final creds = await _vault.getCredentials();
    if (creds == null) {
      _fail(AuthFailure('This device has no saved drive. Connect it again with your bot token.'));
      return false;
    }
    return restoreDrive(botToken: creds['botToken']!, chatId: creds['chatId']!, words: words, pin: pin);
  }

  /// Words -> master key, with plain errors that never echo a word back.
  static Uint8List _parseWords(String words) {
    final list = words.toLowerCase().trim().split(RegExp(r'\s+')).where((w) => w.isNotEmpty).toList();
    if (list.length != 24) {
      throw AuthFailure('Enter all 24 recovery words. You entered ${list.length}.');
    }
    for (var i = 0; i < list.length; i++) {
      if (!bip39English.contains(list[i])) {
        throw AuthFailure('Word ${i + 1} is not in the recovery word list. Check that word for a typo.');
      }
    }
    try {
      return RecoveryWords.toMasterKey(list.join(' '));
    } on FormatException {
      throw AuthFailure('These words are not a valid set of recovery words. Check for a typo or two words in the wrong order.');
    }
  }

  /// Old (v1) drive: the old PIN must open it. Makes a new master key wrapped
  /// with [newPin], keeps the old key for the old files, and returns the new
  /// 24 words. Saves nothing until [finishSetup]. Returns null on failure
  /// (see [AuthState.errorMessage]).
  Future<List<String>?> openLegacyDrive({
    required String botToken,
    required String chatId,
    required String oldPin,
    required String newPin,
  }) async {
    if (_setupBusy) return null;
    _setupBusy = true;
    _dropPending();
    _setLoading();
    DriveKeys? keys;
    try {
      _checkNewPin(newPin);
      if (!RegExp(r'^[0-9]{4,32}$').hasMatch(oldPin)) {
        throw AuthFailure('Enter the old PIN that you used with the old app.');
      }
      final vault = _vault;
      // Extra check on a device that still has the old setup for this chat.
      final stored = await vault.getLegacyPinHash();
      final creds = await vault.getCredentials();
      if (stored != null &&
          creds != null &&
          creds['chatId'] == chatId.trim() &&
          !KeyRing.constantTimeEquals(stored.codeUnits, KeyRing.legacyPinHashHex(oldPin).codeUnits)) {
        throw AuthFailure('That old PIN does not open this drive. Keepcrate did not change anything.');
      }
      await _connect(botToken, chatId);
      final probe = await _ref.read(telegramClientProvider).probeDrive();
      if (probe.kind == DriveKind.foreignPin) throw AuthFailure(_foreignPinMessage);
      if (probe.kind == DriveKind.empty) throw AuthFailure('This chat has no drive to open. Keepcrate did not change anything.');
      if (probe.kind == DriveKind.v2) {
        throw AuthFailure('This drive already uses recovery words. Enter them to open it.');
      }
      keys = DriveKeys(masterKey: KeyRing.newMasterKey(), legacyKey: KeyRing.legacyKey(oldPin));
      // The real gate: the old key must read the old file list.
      await _proveKeysOpenDrive(keys, 'That old PIN does not open this drive. Keepcrate did not change anything.');

      final wrap = await KeyRing.wrap(keys, newPin, params: _ref.read(argon2ParamsProvider));
      _pending = _Pending(
        botToken: botToken.trim(),
        chatId: chatId.trim(),
        keys: keys,
        wrapJson: wrap,
        keyIdHex: await KeyRing.keyIdHex(keys.masterKey),
        expectedKind: DriveKind.legacyV1,
      );
      final words = RecoveryWords.fromMasterKey(keys.masterKey);
      keys = null;
      state = AuthState(status: _keptStatus(), recoveryNotSaved: true, legacyInstall: state.legacyInstall);
      return words;
    } catch (e) {
      _log('openLegacyDrive', e);
      keys?.wipe();
      _dropPending();
      await _resumeSession();
      _fail(e);
      return null;
    } finally {
      _setupBusy = false;
    }
  }

  /// [openLegacyDrive] with the bot token and chat saved by the old app on
  /// this device ([AuthState.legacyInstall]).
  Future<List<String>?> upgradeThisDevice({required String oldPin, required String newPin}) async {
    final creds = await _vault.getCredentials();
    if (creds == null) {
      _fail(AuthFailure('This device has no saved drive. Connect it again with your bot token.'));
      return null;
    }
    return openLegacyDrive(botToken: creds['botToken']!, chatId: creds['chatId']!, oldPin: oldPin, newPin: newPin);
  }

  // ---- PIN ------------------------------------------------------------------

  String _lockMessage(PinAttempts a) {
    final s = a.remaining(_now()).inSeconds + 1;
    final wait = s < 90 ? '$s seconds' : (s < 5400 ? '${(s / 60).ceil()} minutes' : '${(s / 3600).ceil()} hours');
    return 'Too many wrong passcodes. Try again in $wait.';
  }

  /// Opens the device wrap with [pin], applying the attempt limit.
  /// Returns the keys, or throws [AuthFailure] (state fields set by caller).
  Future<DriveKeys> _openWithPin(String pin) async {
    final vault = _vault;
    var attempts = await _loadAttempts();
    if (attempts.capReached) {
      await _turnOffBiometric();
      throw _NeedsWords();
    }
    if (attempts.isLocked(_now())) throw _PinLocked(attempts);
    final wrap = await vault.getPinWrap();
    if (wrap == null) {
      throw AuthFailure('This device has no saved drive. Open it with your recovery words.');
    }
    DriveKeys? keys;
    try {
      keys = await KeyRing.unwrap(wrap, pin);
    } on WrapFormatException {
      throw AuthFailure('Keepcrate cannot read the key on this device. Open your drive with your recovery words.');
    }
    if (keys == null) {
      attempts = attempts.afterFailure(_now());
      await _saveAttempts(attempts);
      if (attempts.capReached) {
        await _turnOffBiometric();
        throw _NeedsWords();
      }
      if (attempts.isLocked(_now())) throw _PinLocked(attempts);
      throw _PinWrong(attempts);
    }
    try {
      await _saveAttempts(attempts.afterSuccess(_now()));
    } catch (e) {
      keys.wipe();
      rethrow;
    }
    return keys;
  }

  /// The counter, failing CLOSED: unreadable storage or a damaged value
  /// becomes a locked counter (first backoff), never a fresh 5 tries.
  Future<PinAttempts> _loadAttempts() async {
    PinAttempts a;
    try {
      a = PinAttempts.parse(await _vault.getAttempts());
    } catch (e) {
      _log('attempt counter read', e);
      final closed = PinAttempts.unreadable(_now());
      try {
        await _vault.saveAttempts(closed.toJson());
      } catch (_) {}
      return closed;
    }
    final n = a.normalize(_now());
    if (!identical(n, a)) {
      try {
        await _vault.saveAttempts(n.toJson());
      } catch (_) {}
    }
    return n;
  }

  Future<void> _saveAttempts(PinAttempts a) async {
    try {
      await _vault.saveAttempts(a.toJson());
    } catch (e) {
      _log('attempt counter save', e);
      throw AuthFailure('Keepcrate could not record this try on the device. Wait a moment, then try again.');
    }
  }

  AuthState _pinState(Object e, AuthStatus status) {
    if (e is _NeedsWords) {
      return AuthState(
        status: status,
        errorMessage: _capMessage,
        attemptsLeft: 0,
        needsRecoveryWords: true,
        recoveryNotSaved: state.recoveryNotSaved,
      );
    }
    if (e is _PinLocked) {
      return AuthState(
        status: status,
        errorMessage: _lockMessage(e.a),
        attemptsLeft: 0,
        lockedUntil: e.a.lockedUntil,
        recoveryNotSaved: state.recoveryNotSaved,
      );
    }
    if (e is _PinWrong) {
      final n = e.a.attemptsLeft;
      return AuthState(
        status: status,
        errorMessage: 'Wrong passcode. $n ${n == 1 ? 'try' : 'tries'} left.',
        attemptsLeft: n,
        recoveryNotSaved: state.recoveryNotSaved,
      );
    }
    return AuthState(status: status, errorMessage: _plain(e), recoveryNotSaved: state.recoveryNotSaved);
  }

  /// Unlocks the drive. 5 wrong passcodes lock entry for 30 s, then doubling;
  /// after 20 in total only the recovery words unlock (S5).
  Future<bool> verifyPin(String pin) async {
    if (_pinBusy) return false;
    _pinBusy = true;
    _setLoading();
    try {
      final creds = await _vault.getCredentials();
      if (creds == null) {
        throw AuthFailure('This device has no saved drive. Connect it again with your recovery words.');
      }
      final keys = await _openWithPin(pin);
      await _finishUnlock(keys, creds);
      return true;
    } catch (e) {
      if (e is! _PinWrong && e is! _PinLocked && e is! _NeedsWords) _log('verifyPin', e);
      final noDrive = e is AuthFailure && e.message.startsWith('This device has no saved drive');
      state = _pinState(e, noDrive ? AuthStatus.unauthenticated : AuthStatus.requiresPin);
      return false;
    } finally {
      _pinBusy = false;
    }
  }

  /// Opens the drive with unwrapped [keys] (passcode or biometric).
  Future<void> _finishUnlock(DriveKeys keys, Map<String, String> creds) async {
    final client = _ref.read(telegramClientProvider);
    await client.initialize(creds['botToken']!, creds['chatId']!);
    _keys?.wipe();
    _keys = keys;
    client.setKeys(keys);
    await _startProxy();
    if (await _vault.getLegacyCleanupPending()) await _deleteLegacyHashWithRetry();
    state = AuthState(status: AuthStatus.authenticated, recoveryNotSaved: await _vault.getRecoveryNotSaved());
  }

  // ---- biometric unlock (round 7; trade-off: biometric_unlock.dart) --------

  /// AAD for the biometric wrap: a new passcode wrap makes it unusable.
  static List<int> _bioContext(String pinWrap) => sha256.convert(utf8.encode(pinWrap)).bytes;

  Future<void> _turnOffBiometric() async {
    if (!_bioEnabled && !await _vault.hasBiometric()) return;
    await _vault.clearBiometric();
    _bioEnabled = false;
    state = state;
  }

  AuthState _sameStateNoError() => AuthState(
        status: state.status,
        recoveryNotSaved: state.recoveryNotSaved,
        legacyInstall: state.legacyInstall,
        needsRecoveryWords: state.needsRecoveryWords,
        attemptsLeft: state.attemptsLeft,
        lockedUntil: state.lockedUntil,
      );

  /// True when this device can check a fingerprint or face now.
  Future<bool> biometricAvailable() async {
    try {
      return await _ref.read(biometricAuthenticatorProvider).isAvailable();
    } catch (_) {
      return false;
    }
  }

  /// Turns fingerprint / face unlock on. Needs the passcode once (same
  /// attempt limit as unlock) and one biometric check. Returns false with
  /// [AuthState.errorMessage] set when it does not turn on.
  Future<bool> enableBiometric(String passcode) async {
    if (_pinBusy) return false;
    _pinBusy = true;
    final status = state.status;
    try {
      final bio = _ref.read(biometricAuthenticatorProvider);
      if (!await bio.isAvailable()) {
        throw AuthFailure('This device cannot check a fingerprint or face. Add one in the device settings first.');
      }
      final keys = await _openWithPin(passcode);
      final bioKey = Kcrt.randomBytes(32);
      try {
        final r = await bio.authenticate('Confirm your fingerprint or face to turn on fingerprint unlock.');
        if (r != BiometricResult.success) {
          throw AuthFailure(r == BiometricResult.canceled
              ? 'Fingerprint unlock is still off.'
              : 'Keepcrate did not recognize the fingerprint or face. Fingerprint unlock is still off.');
        }
        final pinWrap = await _vault.getPinWrap();
        if (pinWrap == null) throw AuthFailure('This device has no saved drive. Open it with your recovery words.');
        final wrap = await KeyRing.wrapWithKey(keys, bioKey, _bioContext(pinWrap));
        await _vault.saveBiometric(keyB64: base64Encode(bioKey), wrapJson: wrap);
      } finally {
        keys.wipe();
        bioKey.fillRange(0, bioKey.length, 0);
      }
      _bioEnabled = true;
      state = _sameStateNoError();
      return true;
    } catch (e) {
      if (e is! _PinWrong) _log('enableBiometric', e);
      state = _pinState(e, status);
      return false;
    } finally {
      _pinBusy = false;
    }
  }

  /// Turns fingerprint / face unlock off and deletes its key.
  Future<void> disableBiometric() => _turnOffBiometric();

  /// Unlocks with a fingerprint or face. Refused during a lockout and after
  /// the 20-wrong-passcode cap. A cancel changes nothing (the passcode field
  /// stays). Does not reset the passcode attempt counter.
  Future<bool> unlockWithBiometric() async {
    if (_pinBusy || !_bioEnabled || state.status != AuthStatus.requiresPin) return false;
    _pinBusy = true;
    try {
      final vault = _vault;
      final creds = await vault.getCredentials();
      if (creds == null) return false;
      final attempts = await _loadAttempts();
      if (attempts.capReached) {
        await _turnOffBiometric();
        state = _pinState(_NeedsWords(), AuthStatus.requiresPin);
        return false;
      }
      if (attempts.isLocked(_now())) {
        state = _pinState(_PinLocked(attempts), AuthStatus.requiresPin);
        return false;
      }
      final r = await _ref.read(biometricAuthenticatorProvider).authenticate('Unlock Keepcrate.');
      if (r == BiometricResult.canceled) return false;
      if (r != BiometricResult.success) {
        state = state.copyWith(
            errorMessage: 'Keepcrate did not recognize the fingerprint or face. Enter your passcode.');
        return false;
      }
      final keyB64 = await vault.getBioKey();
      final wrap = await vault.getBioWrap();
      final pinWrap = await vault.getPinWrap();
      DriveKeys? keys;
      if (keyB64 != null && wrap != null && pinWrap != null) {
        final bioKey = base64Decode(keyB64);
        try {
          keys = await KeyRing.unwrapWithKey(wrap, bioKey, _bioContext(pinWrap));
        } on WrapFormatException {
          keys = null;
        } finally {
          bioKey.fillRange(0, bioKey.length, 0);
        }
      }
      if (keys == null) {
        await _turnOffBiometric();
        state = state.copyWith(errorMessage: 'Fingerprint unlock is off now. Enter your passcode.');
        return false;
      }
      await _finishUnlock(keys, creds);
      return true;
    } catch (e) {
      _log('unlockWithBiometric', e);
      state = state.copyWith(errorMessage: _plain(e));
      return false;
    } finally {
      _pinBusy = false;
    }
  }

  /// The 24 words, for Settings. Needs the PIN again (same attempt limit).
  /// Throws [AuthFailure].
  Future<List<String>> revealRecoveryWords(String pin) async {
    if (_pinBusy) throw AuthFailure('Wait for the current step to finish.');
    _pinBusy = true;
    try {
      final keys = await _openWithPin(pin);
      final words = RecoveryWords.fromMasterKey(keys.masterKey);
      keys.wipe();
      return words;
    } catch (e) {
      final s = _pinState(e, state.status);
      state = s;
      throw AuthFailure(s.errorMessage!);
    } finally {
      _pinBusy = false;
    }
  }

  Future<void> markRecoverySaved() async {
    _pending?.recoveryNotSaved = false;
    if (_pending == null) await _vault.setRecoveryNotSaved(false);
    state = state.copyWith(recoveryNotSaved: false);
  }

  /// Forgets the keys in memory (B-19); the passcode opens them again.
  Future<void> lock() async {
    _ref.read(telegramClientProvider).clearKeys();
    _keys?.wipe();
    _keys = null;
    _dropPending();
    try {
      await _ref.read(localStreamProxyProvider).stop();
    } catch (e) {
      _log('proxy stop', e);
    }
    await _clearShownFiles(deleteFile: false);
    final hasWrap = await _vault.hasPin();
    state = AuthState(
      status: hasWrap ? AuthStatus.requiresPin : AuthStatus.unauthenticated,
      recoveryNotSaved: state.recoveryNotSaved,
      needsRecoveryWords: state.needsRecoveryWords,
    );
  }

  /// Forgets this device: keys, wrap, credentials. Files stay in Telegram.
  Future<void> logout() async {
    _ref.read(telegramClientProvider).clearKeys();
    _keys?.wipe();
    _keys = null;
    _dropPending();
    try {
      await _ref.read(localStreamProxyProvider).stop();
    } catch (e) {
      _log('proxy stop', e);
    }
    await _vault.clearAll();
    _bioEnabled = false;
    await _clearShownFiles(deleteFile: true);
    state = AuthState(status: AuthStatus.unauthenticated);
  }

  /// Drops the file list from the screen and makes the device cache
  /// unreadable (S3/S4). Lock forgets the cache key (the encrypted file stays
  /// for offline use after unlock); logout also deletes the file.
  Future<void> _clearShownFiles({required bool deleteFile}) async {
    final cache = _ref.read(metadataCacheProvider);
    try {
      await cache.clear();
    } catch (e) {
      _log('cache key clear', e);
    }
    // Only if the dashboard exists; creating it here would start a fetch.
    if (_ref.exists(dashboardProvider)) {
      try {
        await _ref.read(dashboardProvider.notifier).reset();
      } catch (e) {
        _log('dashboard reset', e);
      }
    }
    if (deleteFile) {
      try {
        await cache.clearCache();
      } catch (e) {
        _log('cache delete', e);
      }
    }
  }
}

class _NeedsWords implements Exception {}

class _PinLocked implements Exception {
  _PinLocked(this.a);
  final PinAttempts a;
}

class _PinWrong implements Exception {
  _PinWrong(this.a);
  final PinAttempts a;
}

final authStateProvider = StateNotifierProvider<AuthNotifier, AuthState>((ref) {
  return AuthNotifier(ref);
});
