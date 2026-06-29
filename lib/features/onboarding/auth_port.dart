import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/crypto/drive_keys.dart';
import '../../core/telegram/v2/setup_tools_api.dart';
import '../auth/auth_provider.dart';

export '../../core/telegram/v2/setup_tools_api.dart' show SelfTestResult, SelfTestStep, SetupProgress;
export '../auth/auth_provider.dart' show AuthStatus, AuthFailure;

/// What the screens need to know about sign-in, copied out of [AuthState]
/// (contract in MD/work_plan_v2.md). Screens and tests depend on this, not on
/// the notifier, so the notifier can change behind one adapter.
class AuthView {
  const AuthView({
    required this.status,
    this.errorMessage,
    this.attemptsLeft,
    this.lockedUntil,
    this.recoveryNotSaved = false,
    this.legacyInstall = false,
    this.needsRecoveryWords = false,
  });

  final AuthStatus status;
  final String? errorMessage;
  final int? attemptsLeft;
  final DateTime? lockedUntil;
  final bool recoveryNotSaved;

  /// This device still has the old app's PIN setup: offer
  /// [AuthActions.upgradeThisDevice] (old PIN + new passcode, no token).
  final bool legacyInstall;

  /// Too many wrong passcodes (20): only the recovery words unlock now.
  final bool needsRecoveryWords;
}

/// The AuthNotifier calls the onboarding and settings screens make
/// (contract in MD/work_plan_v2.md).
abstract class AuthActions {
  Future<List<ChatCandidate>> findChats(String botToken);

  /// The bot's @username, or null when it can't be read (never throws).
  Future<String?> botUsername(String botToken);

  /// A3/A4: long poll for the chats the bot can use. Throws [AuthFailure].
  Future<List<ChatCandidate>> waitForChats(String botToken, {Duration wait = const Duration(seconds: 20)});

  /// A6: the drive check (upload, download, compare, delete). Works on the
  /// drive made by [createDrive] before [finishSetup], or on an open drive.
  /// [onStep] is called as each step starts. Never throws.
  Future<SelfTestResult> runSelfTest({void Function(SelfTestStep step)? onStep});

  /// A7: the saved setup step, or null.
  Future<SetupProgress?> loadSetupProgress();
  Future<void> saveSetupProgress(SetupProgress p, {String? pendingBotToken});
  Future<String?> pendingBotToken();
  Future<void> clearSetupProgress();
  Future<DriveProbe> checkChat(String botToken, String chatId);
  Future<List<String>> createDrive({required String botToken, required String chatId, required String pin});
  Future<void> finishSetup();
  Future<bool> restoreDrive({
    required String botToken,
    required String chatId,
    required String words,
    required String pin,
  });
  Future<List<String>?> openLegacyDrive({
    required String botToken,
    required String chatId,
    required String oldPin,
    required String newPin,
  });

  /// [openLegacyDrive] with the token and chat the old app saved here.
  Future<List<String>?> upgradeThisDevice({required String oldPin, required String newPin});

  /// [restoreDrive] for the drive this device is connected to (no token or
  /// chat asked again).
  Future<bool> restoreCurrentDrive({required String words, required String pin});
  Future<bool> verifyPin(String pin);
  Future<List<String>> revealRecoveryWords(String pin);
  Future<void> markRecoverySaved();
  Future<void> lock();
  Future<void> logout();
}

/// The only place that touches the real notifier.
class _NotifierAuthActions implements AuthActions {
  _NotifierAuthActions(this._ref);
  final Ref _ref;

  AuthNotifier get _n => _ref.read(authStateProvider.notifier);

  @override
  Future<List<ChatCandidate>> findChats(String botToken) => _n.findChats(botToken);
  @override
  Future<String?> botUsername(String botToken) => _n.botUsername(botToken);
  @override
  Future<List<ChatCandidate>> waitForChats(String botToken, {Duration wait = const Duration(seconds: 20)}) =>
      _n.waitForChats(botToken, wait: wait);
  @override
  Future<SelfTestResult> runSelfTest({void Function(SelfTestStep step)? onStep}) => _n.runSelfTest(onStep: onStep);
  @override
  Future<SetupProgress?> loadSetupProgress() => _n.loadSetupProgress();
  @override
  Future<void> saveSetupProgress(SetupProgress p, {String? pendingBotToken}) =>
      _n.saveSetupProgress(p, pendingBotToken: pendingBotToken);
  @override
  Future<String?> pendingBotToken() => _n.pendingBotToken();
  @override
  Future<void> clearSetupProgress() => _n.clearSetupProgress();
  @override
  Future<DriveProbe> checkChat(String botToken, String chatId) => _n.checkChat(botToken, chatId);
  @override
  Future<List<String>> createDrive({required String botToken, required String chatId, required String pin}) =>
      _n.createDrive(botToken: botToken, chatId: chatId, pin: pin);
  @override
  Future<void> finishSetup() => _n.finishSetup();
  @override
  Future<bool> restoreDrive({
    required String botToken,
    required String chatId,
    required String words,
    required String pin,
  }) => _n.restoreDrive(botToken: botToken, chatId: chatId, words: words, pin: pin);
  @override
  Future<List<String>?> openLegacyDrive({
    required String botToken,
    required String chatId,
    required String oldPin,
    required String newPin,
  }) => _n.openLegacyDrive(botToken: botToken, chatId: chatId, oldPin: oldPin, newPin: newPin);
  @override
  Future<List<String>?> upgradeThisDevice({required String oldPin, required String newPin}) =>
      _n.upgradeThisDevice(oldPin: oldPin, newPin: newPin);
  @override
  Future<bool> restoreCurrentDrive({required String words, required String pin}) =>
      _n.restoreCurrentDrive(words: words, pin: pin);
  @override
  Future<bool> verifyPin(String pin) => _n.verifyPin(pin);
  @override
  Future<List<String>> revealRecoveryWords(String pin) => _n.revealRecoveryWords(pin);
  @override
  Future<void> markRecoverySaved() => _n.markRecoverySaved();
  @override
  Future<void> lock() => _n.lock();
  @override
  Future<void> logout() => _n.logout();
}

/// A6 after a restore: the drive is already open, but setup still has its
/// last step to show. While this is true the router sees "not signed in"
/// (see [maskSetupStatus]), so it keeps the setup screen on top.
final setupCheckPendingProvider = StateProvider<bool>((ref) => false);

/// The status the router acts on: "authenticated" is held back while the
/// drive check is still on screen.
AuthStatus maskSetupStatus(AuthStatus status, {required bool checkPending}) =>
    checkPending && status == AuthStatus.authenticated ? AuthStatus.unauthenticated : status;

final authViewProvider = Provider<AuthView>((ref) {
  final s = ref.watch(authStateProvider);
  final checkPending = ref.watch(setupCheckPendingProvider);
  return AuthView(
    status: maskSetupStatus(s.status, checkPending: checkPending),
    errorMessage: s.errorMessage,
    attemptsLeft: s.attemptsLeft,
    lockedUntil: s.lockedUntil,
    recoveryNotSaved: s.recoveryNotSaved,
    legacyInstall: s.legacyInstall,
    needsRecoveryWords: s.needsRecoveryWords,
  );
});

final authActionsProvider = Provider<AuthActions>((ref) => _NotifierAuthActions(ref));
