import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/crypto/drive_keys.dart';
import '../../core/telegram/drive_errors.dart';
import '../../core/theme/app_theme.dart';
import '../settings/settings_screen.dart';
import 'auth_port.dart';
import 'illustrations.dart';
import 'link_opener.dart';
import 'onboarding_flow.dart';
import 'secure_screen.dart';
import 'widgets.dart';

/// Random source for the recovery-word check. Overridable in tests.
final onboardingRandomProvider = Provider<Random>((ref) => Random.secure());

/// Setup: welcome, bot, where files live, passcode, recovery words
/// (MD/onboarding.md). One screen per step, one primary button each.
///
/// [restoreOnly] is "Use recovery words" for the drive this device is already
/// connected to (from the drive or the unlock screen): the 24 words, then a
/// new passcode, through restoreCurrentDrive. No token or chat is asked.
class OnboardingScreen extends ConsumerStatefulWidget {
  const OnboardingScreen({super.key, this.restoreOnly = false});
  final bool restoreOnly;

  @override
  ConsumerState<OnboardingScreen> createState() => _OnboardingScreenState();
}

enum _ChatChoice { channel, botChat }

const _foreignPinMessage =
    'The pinned message in this chat is not a Keepcrate file list. Unpin it in Telegram, then tap Check again.';

class _OnboardingScreenState extends ConsumerState<OnboardingScreen> {
  late final OnboardingFlow _flow;
  late final AppLifecycleListener _lifecycle;

  final _token = TextEditingController();
  final _manualChat = TextEditingController();

  /// The typed chat id field, so its error can be scrolled into view.
  final _manualChatKey = GlobalKey();
  final _pin = TextEditingController();
  final _pinConfirm = TextEditingController();
  final _oldPin = TextEditingController();
  final _words = TextEditingController();
  final _check = [TextEditingController(), TextEditingController()];

  bool _busy = false;

  /// The main action of the step being built (see [_primary]).
  _BarSpec? _bar;

  /// The token was accepted: its "done" mark draws (300 ms), then the next
  /// step opens.
  bool _tokenDone = false;
  bool _showToken = false;
  bool _manualOpen = false;
  bool _wroteDown = false;
  _ChatChoice _choice = _ChatChoice.channel;
  List<int> _checkPositions = const [0, 1];
  String? _error;

  /// Which field [_error] belongs to (shown under it with an error border);
  /// null shows it as a line under the step.
  String? _errorField;

  /// The chat that has someone else's message pinned; "Use this chat" stays
  /// off for it until Check again.
  String? _foreignPinChat;

  late final ProviderContainer _container;

  /// The app is in the foreground (A3: no polling in the background).
  bool _foreground = true;

  /// A1: the clipboard holds text (checked on return from Telegram; the text
  /// itself is read only when the user taps "Paste the copied token").
  bool _clipboardHasText = false;

  // A3/A4: live detection of the channel on the chat step.
  int _watchGen = 0;
  bool _watching = false;
  bool _watchExpired = false;
  bool _showPostHint = false;
  String? _watchError;
  int? _watchRetryIn;
  Timer? _hintTimer;
  Timer? _expireTimer;
  Timer? _sleepTimer;
  Completer<void>? _sleeping;
  Timer? _autoTimer;
  bool _autoActive = false;
  ChatCandidate? _found;
  bool _userPicked = false;
  final _autoDeclined = <String>{};

  // A6: the drive check.
  int _selfTestRun = 0;
  bool _selfTestRunning = false;
  SelfTestStep? _selfTestCurrent;
  SelfTestResult? _selfTestResult;

  /// The check runs before [AuthActions.finishSetup] (new or older drive).
  /// False after a restore: that drive is already open.
  bool _selfTestNeedsFinish = true;

  // A7: resume.
  bool _progressLoaded = false;
  bool _resumed = false;

  @override
  void initState() {
    super.initState();
    _container = ProviderScope.containerOf(context, listen: false);
    _flow = OnboardingFlow(
      start: widget.restoreOnly ? OnboardingStep.restoreWords : OnboardingStep.welcome,
      intent: widget.restoreOnly ? OnboardingIntent.existingDrive : OnboardingIntent.newDrive,
    )..addListener(_onFlow);
    // Coming back from Telegram: look again by itself (chat step), offer the
    // copied token (bot step). Going to the background stops the polling.
    _lifecycle = AppLifecycleListener(onStateChange: _onLifecycle);
    for (final c in _check) {
      c.addListener(_onFlow);
    }
    if (widget.restoreOnly) {
      _progressLoaded = true;
    } else {
      unawaited(_resumeIfSaved());
    }
  }

  void _onFlow() {
    if (!mounted) return;
    setState(() {});
    _syncWatch();
  }

  void _onLifecycle(AppLifecycleState state) {
    if (!mounted) return;
    if (state == AppLifecycleState.resumed) {
      _foreground = true;
      if (_flow.step == OnboardingStep.chat) {
        if (!_busy) _findChats();
        _syncWatch();
      } else if (_flow.step == OnboardingStep.bot) {
        _checkClipboard();
      }
    } else if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      _foreground = false;
      _stopWatch(reset: true);
    }
  }

  @override
  void dispose() {
    _stopWatch(reset: true, notify: false);
    _autoTimer?.cancel();
    // The router must not stay held on this screen after it is gone.
    try {
      if (_container.read(setupCheckPendingProvider)) {
        Future.microtask(() {
          try {
            _container.read(setupCheckPendingProvider.notifier).state = false;
          } catch (_) {}
        });
      }
    } catch (_) {}
    _lifecycle.dispose();
    _flow.removeListener(_onFlow);
    _flow.dispose();
    for (final c in [_token, _manualChat, _pin, _pinConfirm, _oldPin, _words, ..._check]) {
      c.dispose();
    }
    super.dispose();
  }

  AuthActions get _auth => ref.read(authActionsProvider);

  /// Runs one auth call with a busy guard. Errors become plain sentences:
  /// AuthFailure, FormatException and DriveReadException carry their own;
  /// otherwise the AuthNotifier's message, else [fallback].
  Future<T?> _run<T>(Future<T> Function() call, String fallback, {String? field}) async {
    if (_busy) return null;
    setState(() {
      _busy = true;
      _error = null;
      _errorField = null;
    });
    try {
      return await call();
    } on AuthFailure catch (e) {
      _setError(e.message, field: field);
    } on FormatException catch (e) {
      _setError(e.message, field: field);
    } on DriveReadException catch (e) {
      _setError(e.userMessage, field: field);
    } catch (e) {
      _setError(_authMessage(fallback), field: field);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    return null;
  }

  void _setError(String? m, {String? field}) {
    if (mounted) {
      setState(() {
        _error = m;
        _errorField = m == null ? null : field;
      });
    }
  }

  /// The error for one field, or null.
  String? _err(String field) => _errorField == field ? _error : null;

  /// Passcode problems sit under the field they are about.
  void _passcodeError(String problem) => _setError(problem, field: problem.contains('match') ? 'pinConfirm' : 'pin');

  /// The AuthNotifier's message after a call that returned "no" (it clears
  /// the message when a call starts), else [fallback].
  String _authMessage(String fallback) {
    final m = ref.read(authViewProvider).errorMessage;
    return m != null && m.isNotEmpty ? m : fallback;
  }

  void _goTo(OnboardingStep s) {
    _error = null;
    _errorField = null;
    _resumed = false;
    _flow.goTo(s);
    unawaited(_saveProgress());
  }

  void _back() {
    _error = null;
    _errorField = null;
    _resumed = false;
    if (_flow.back()) {
      unawaited(_saveProgress());
    } else {
      Navigator.of(context).maybePop();
    }
  }

  // --- A7: resume ----------------------------------------------------------

  /// Saves where setup is after each step. The recovery words are never
  /// saved: the words step keeps the passcode step as its record, so a
  /// resume makes new words (nothing is saved to the drive before the words
  /// are checked). The bot token goes to the auth layer's own secure key.
  Future<void> _saveProgress() async {
    if (widget.restoreOnly) return;
    var step = _flow.step;
    if (step == OnboardingStep.welcome || step == OnboardingStep.words || step == OnboardingStep.check) return;
    if (step == OnboardingStep.restorePasscode) step = OnboardingStep.restoreWords;
    try {
      await _auth.saveSetupProgress(
        SetupProgress(step: step.name, intent: _flow.intent.name, chatId: _flow.chatId),
        pendingBotToken: _flow.token.isEmpty ? null : _flow.token,
      );
    } catch (_) {}
  }

  Future<void> _resumeIfSaved() async {
    ResumePlan? plan;
    String? token;
    try {
      final p = await _auth.loadSetupProgress();
      if (p != null) {
        token = await _auth.pendingBotToken();
        plan = OnboardingFlow.planResume(
          p,
          hasToken: token != null && token.isNotEmpty,
          legacyInstall: ref.read(authViewProvider).legacyInstall,
        );
      }
    } catch (_) {}
    if (!mounted) return;
    if (plan != null && _flow.step == OnboardingStep.welcome) _applyResume(plan, token);
    setState(() => _progressLoaded = true);
  }

  void _applyResume(ResumePlan plan, String? token) {
    _flow
      ..intent = plan.intent
      ..thisDevice = plan.thisDevice
      ..token = plan.thisDevice ? '' : (token ?? '')
      ..chatId = plan.chatId;
    final before = switch (plan.step) {
      OnboardingStep.bot => [OnboardingStep.welcome],
      OnboardingStep.chat => [OnboardingStep.welcome, OnboardingStep.bot],
      _ when plan.thisDevice => [OnboardingStep.welcome],
      _ => [OnboardingStep.welcome, OnboardingStep.bot, OnboardingStep.chat],
    };
    _resumed = true;
    // The chat step reads the chats once before the live search starts (the
    // busy guard holds the search back until then).
    if (plan.step == OnboardingStep.chat) unawaited(_findChats());
    _flow.resumeAt(plan.step, before: before);
    if (plan.step == OnboardingStep.chat) {
      unawaited(
        _auth.botUsername(_flow.token).then((name) {
          if (mounted && name != null) setState(() => _flow.botUsername = name);
        }),
      );
    }
  }

  Future<void> _startOver() async {
    try {
      await _auth.clearSetupProgress();
    } catch (_) {}
    if (!mounted) return;
    _stopWatch(reset: true);
    _leaveChatStep();
    _userPicked = false;
    for (final c in [_token, _manualChat, _pin, _pinConfirm, _oldPin, _words, ..._check]) {
      c.clear();
    }
    _manualOpen = false;
    _wroteDown = false;
    _error = null;
    _errorField = null;
    _resumed = false;
    _flow.restart();
  }

  Widget _resumeBanner() {
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Row(
        children: [
          const Expanded(child: StatusLine('Keepcrate continued your setup.', icon: Icons.history)),
          TextButton(onPressed: _busy ? null : _startOver, child: const Text('Start over')),
        ],
      ),
    );
  }

  // --- Step 2: bot ---------------------------------------------------------

  /// A1: on return from Telegram, note that the clipboard holds text. This
  /// does not read it (so no "pasted from clipboard" notice appears); only a
  /// tap on "Paste the copied token" does.
  Future<void> _checkClipboard() async {
    if (_token.text.trim().isNotEmpty) return;
    var has = false;
    try {
      has = await Clipboard.hasStrings();
    } catch (_) {}
    if (mounted && has != _clipboardHasText) setState(() => _clipboardHasText = has);
  }

  Future<void> _pasteToken() async {
    if (_clipboardHasText) setState(() => _clipboardHasText = false);
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text?.trim() ?? '';
    if (text.isEmpty) {
      _setError('Your clipboard is empty. Copy the token from BotFather, then tap Paste token.', field: 'token');
      return;
    }
    _token.text = OnboardingFlow.extractToken(text) ?? text;
    setState(() {});
    await _checkToken();
  }

  Future<void> _checkToken() async {
    final found = OnboardingFlow.extractToken(_token.text);
    if (found != null && found != _token.text) _token.text = found;
    final t = _token.text.trim();
    if (t.isEmpty) {
      _setError('Enter the token from BotFather first.', field: 'token');
      return;
    }
    if (!OnboardingFlow.looksLikeToken(t)) {
      _setError(
        'That text does not look like a bot token. A bot token looks like 123456789:AAE… '
        'Copy the full line that BotFather sent after the words "Use this token".',
        field: 'token',
      );
      return;
    }
    String? username;
    final list = await _run(
      () async {
        final chats = await _auth.findChats(t);
        // For the one-tap channel link; null (never a guess) when getMe fails.
        username = await _auth.botUsername(t);
        return chats;
      },
      'Telegram did not accept that token. Make sure that it is the newest token from BotFather, then try again.',
      field: 'token',
    );
    if (list == null) return;
    _flow
      ..token = t
      ..botUsername = username
      ..candidates = list
      ..chatId = list.length == 1 ? list.first.id : null;
    // A quiet "done" moment, then on. With reduced motion: on at once.
    if (!mounted || MediaQuery.disableAnimationsOf(context)) return _goTo(OnboardingStep.chat);
    setState(() {
      _tokenDone = true;
      _busy = true;
    });
  }

  void _tokenDoneShown() {
    if (!mounted || !_tokenDone) return;
    setState(() {
      _tokenDone = false;
      _busy = false;
    });
    _goTo(OnboardingStep.chat);
  }

  // --- Step 3: chat --------------------------------------------------------

  Future<void> _findChats() async {
    // A manual check starts the search again (even after it timed out).
    _stopWatch(reset: true);
    final list = await _run(
      () => _auth.findChats(_flow.token),
      'Keepcrate could not get your chats from Telegram. Make sure that the device is online, then tap Check again.',
    );
    if (list != null) {
      _foreignPinChat = null;
      _applyChats(list);
    }
    _syncWatch();
  }

  /// Takes a new list of chats (from Check again or from the live search).
  /// A NEW channel that is the only channel, with nothing picked by the user,
  /// is selected and opened after 2 seconds, with a visible Cancel.
  void _applyChats(List<ChatCandidate> list) {
    final before = _flow.candidates.map((c) => c.id).toSet();
    _flow.candidates = list;
    if (_flow.chatId != null && !list.any((c) => c.id == _flow.chatId) && !_manualOpen) _flow.chatId = null;
    _flow.chatId ??= list.length == 1 ? list.first.id : null;
    final channels = list.where((c) => c.type == 'channel').toList();
    final fresh = channels.where((c) => !before.contains(c.id)).toList();
    if (fresh.isNotEmpty) {
      _found = fresh.last;
      _showPostHint = false;
    }
    if (fresh.length == 1 &&
        channels.length == 1 &&
        !_userPicked &&
        !_manualOpen &&
        _choice == _ChatChoice.channel &&
        !_autoDeclined.contains(fresh.first.id) &&
        _foreignPinChat != fresh.first.id) {
      _flow.chatId = fresh.first.id;
      _startAuto(fresh.first.id);
    }
    _flow.refresh();
  }

  void _startAuto(String id) {
    _autoTimer?.cancel();
    _autoActive = true;
    _autoTimer = Timer(const Duration(seconds: 2), () {
      _autoTimer = null;
      _autoActive = false;
      if (!mounted || _flow.step != OnboardingStep.chat) return;
      if (_pickedChatId == id && !_busy) {
        _useChat();
      } else {
        setState(() {});
      }
    });
  }

  /// [decline] remembers the channel so it is not opened by itself again.
  void _cancelAuto({bool decline = false}) {
    if (decline && _autoActive) _autoDeclined.add(_flow.chatId ?? '');
    _autoTimer?.cancel();
    _autoTimer = null;
    _autoActive = false;
  }

  /// Starts or stops the live search to match the screen: on while the chat
  /// step is visible and the app is in the foreground.
  void _syncWatch() {
    if (!mounted) return;
    if (_flow.step != OnboardingStep.chat) {
      if (_watching || _hintTimer != null || _expireTimer != null || _found != null || _autoActive) _leaveChatStep();
      return;
    }
    if (_foreground && !_watching && !_watchExpired && !_busy && _flow.token.isNotEmpty) _startWatch();
  }

  void _leaveChatStep() {
    _stopWatch(reset: true);
    _cancelAuto();
    _found = null;
    _autoDeclined.clear();
  }

  void _startWatch() {
    _watching = true;
    final gen = ++_watchGen;
    // A4: nothing after 60 seconds, so tell the user what to do.
    _hintTimer ??= Timer(const Duration(seconds: 60), () {
      _hintTimer = null;
      if (mounted) setState(() => _showPostHint = true);
    });
    // Stop after 5 minutes (battery); Check again starts it again.
    _expireTimer ??= Timer(const Duration(minutes: 5), () {
      _expireTimer = null;
      _watchExpired = true;
      _stopWatch();
    });
    unawaited(_watchLoop(gen));
  }

  void _stopWatch({bool reset = false, bool notify = true}) {
    _watchGen++;
    _watching = false;
    _sleepTimer?.cancel();
    _sleepTimer = null;
    final s = _sleeping;
    _sleeping = null;
    if (s != null && !s.isCompleted) s.complete();
    if (reset) {
      _hintTimer?.cancel();
      _hintTimer = null;
      _expireTimer?.cancel();
      _expireTimer = null;
      _showPostHint = false;
      _watchExpired = false;
      _watchError = null;
      _watchRetryIn = null;
    }
    if (notify && mounted) setState(() {});
  }

  Future<void> _pause(Duration d) {
    final c = Completer<void>();
    _sleeping = c;
    _sleepTimer = Timer(d, () {
      if (!c.isCompleted) c.complete();
    });
    return c.future;
  }

  Future<void> _watchLoop(int gen) async {
    var failures = 0;
    while (mounted && gen == _watchGen) {
      final started = DateTime.now();
      try {
        final list = await _auth.waitForChats(_flow.token, wait: const Duration(seconds: 20));
        if (!mounted || gen != _watchGen) return;
        failures = 0;
        if (_watchError != null) {
          _watchError = null;
          _watchRetryIn = null;
        }
        _applyChats(list);
        // A poll that returns at once must not become a busy loop.
        if (DateTime.now().difference(started) < const Duration(seconds: 1)) await _pause(const Duration(seconds: 1));
      } catch (e) {
        if (!mounted || gen != _watchGen) return;
        const backoff = [5, 15, 30];
        final wait = backoff[min(failures, backoff.length - 1)];
        failures++;
        setState(() {
          _watchError = _plainError(e);
          _watchRetryIn = wait;
        });
        await _pause(Duration(seconds: wait));
      }
    }
  }

  String _plainError(Object e) {
    if (e is AuthFailure) return e.message;
    if (e is DriveReadException) return e.userMessage;
    return 'Keepcrate could not look for your channel. Make sure that the device is online.';
  }

  String? get _pickedChatId {
    if (_manualOpen && _manualChat.text.trim().isNotEmpty) return _manualChat.text.trim();
    return _flow.chatId;
  }

  Future<void> _useChat() async {
    final id = _pickedChatId;
    if (id == null) {
      _setError('Pick a chat from the list first. If your chat is not in the list, do the steps, then tap Check again.');
      return;
    }
    // A typed or pasted invite link is never sent to Telegram as a chat id.
    if (_manualOpen && id == _manualChat.text.trim()) {
      final problem = OnboardingFlow.chatIdProblem(id);
      if (problem != null) {
        _setError(problem, field: 'chat');
        // The keyboard can hide the message: scroll the field and its error
        // up above the bottom bar.
        WidgetsBinding.instance.addPostFrameCallback((_) {
          final c = _manualChatKey.currentContext;
          if (c != null && c.mounted) {
            Scrollable.ensureVisible(c, alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd);
          }
        });
        return;
      }
    }
    _cancelAuto();
    _stopWatch();
    final probe = await _run(
      () => _auth.checkChat(_flow.token, id),
      'Keepcrate cannot use that chat. Open your bot in Telegram and tap Start, or add the bot to the channel as an admin. '
      'Then try again.',
    );
    if (probe == null) return _syncWatch();
    _flow
      ..chatId = id
      ..chatKind = probe.kind;
    switch (probe.kind) {
      case DriveKind.empty:
        _goTo(OnboardingStep.passcode);
      case DriveKind.legacyV1:
        _goTo(OnboardingStep.legacy);
      case DriveKind.v2:
        _goTo(OnboardingStep.restoreWords);
      case DriveKind.foreignPin:
        // Not provably empty: never offer to create a drive here.
        _foreignPinChat = id;
        _setError(_foreignPinMessage);
        _syncWatch();
    }
  }

  // --- Step 4: passcode / legacy / restore words ---------------------------

  Future<void> _createDrive() async {
    final problem = OnboardingFlow.passcodeProblem(_pin.text, _pinConfirm.text);
    if (problem != null) return _passcodeError(problem);
    final words = await _run(
      () => _auth.createDrive(botToken: _flow.token, chatId: _flow.chatId!, pin: _pin.text),
      'Keepcrate could not make the drive and did not save anything. Make sure that the device is online, then try again.',
    );
    if (words == null) return;
    _showWords(words);
  }

  Future<void> _openLegacy() async {
    if (_oldPin.text.isEmpty) return _setError('Enter the old PIN that you used with the older version.', field: 'oldPin');
    final problem = OnboardingFlow.passcodeProblem(_pin.text, _pinConfirm.text);
    if (problem != null) return _passcodeError(problem);
    var called = false;
    final words = await _run(() {
      called = true;
      // On a device the old app set up, its saved token and chat are used.
      return _flow.thisDevice
          ? _auth.upgradeThisDevice(oldPin: _oldPin.text, newPin: _pin.text)
          : _auth.openLegacyDrive(
              botToken: _flow.token,
              chatId: _flow.chatId!,
              oldPin: _oldPin.text,
              newPin: _pin.text,
            );
    }, 'Keepcrate could not open the files in this chat. Keepcrate did not change anything.');
    if (words == null) {
      if (called && _error == null) {
        final m = _authMessage('That old PIN did not open the files in this chat. Keepcrate did not change anything.');
        _setError(m, field: m.contains('PIN') ? 'oldPin' : null);
      }
      return;
    }
    _showWords(words);
  }

  void _showWords(List<String> words) {
    _flow.words = words;
    _checkPositions = OnboardingFlow.pickCheckPositions(ref.read(onboardingRandomProvider), words.length);
    _pin.clear();
    _pinConfirm.clear();
    _oldPin.clear();
    _goTo(OnboardingStep.words);
  }

  void _checkRestoreWords() {
    final n = OnboardingFlow.normaliseWords(_words.text);
    final problem = OnboardingFlow.wordsProblem(n);
    if (problem != null) return _setError(problem, field: 'words');
    _flow
      ..restoreWords = n
      ..restoreWordsError = null;
    _goTo(OnboardingStep.restorePasscode);
  }

  // --- Step 5 --------------------------------------------------------------

  Future<void> _restore() async {
    final problem = OnboardingFlow.passcodeProblem(_pin.text, _pinConfirm.text);
    if (problem != null) return _passcodeError(problem);
    if (_busy) return;
    // A restored drive opens at once; hold the router on this screen so the
    // drive check (A6) can show. Released on every way out except success.
    final holdRouter = !widget.restoreOnly;
    var checkShown = false;
    if (holdRouter) _container.read(setupCheckPendingProvider.notifier).state = true;
    try {
      setState(() {
        _busy = true;
        _error = null;
      });
      final ok = widget.restoreOnly
          ? await _auth.restoreCurrentDrive(words: _flow.restoreWords, pin: _pin.text)
          : await _auth.restoreDrive(
              botToken: _flow.token,
              chatId: _flow.chatId!,
              words: _flow.restoreWords,
              pin: _pin.text,
            );
      if (!ok) {
        final m = _authMessage('These words did not open the drive in this chat. Keepcrate did not change anything.');
        // A problem with the words: back to the words, with the message.
        if (RegExp(r'\bwords?\b', caseSensitive: false).hasMatch(m)) {
          _flow.back();
          _setError(m, field: 'words');
        } else {
          _setError(m);
        }
      } else {
        _flow.restoreWords = '';
        _words.clear();
        if (mounted && widget.restoreOnly) {
          final router = GoRouter.maybeOf(context);
          router != null ? router.go('/dashboard') : Navigator.of(context).maybePop();
        } else if (mounted) {
          // Setup is done: forget the saved step and token, then check the drive.
          unawaited(_auth.clearSetupProgress().catchError((_) {}));
          checkShown = true;
          _enterSelfTest(needsFinish: false);
        }
      }
    } on FormatException catch (e) {
      // A word is wrong: back to the words, with the message saying which.
      _flow.back();
      _setError(e.message, field: 'words');
    } on AuthFailure catch (e) {
      _setError(e.message);
    } on DriveReadException catch (e) {
      _setError(e.userMessage);
    } catch (_) {
      _setError(_authMessage('Keepcrate could not restore the drive. Keepcrate did not change anything. Try again.'));
    } finally {
      if (holdRouter && !checkShown) _container.read(setupCheckPendingProvider.notifier).state = false;
      if (mounted) setState(() => _busy = false);
    }
  }

  bool get _checkFilled => _wroteDown && _check.every((c) => c.text.trim().isNotEmpty);

  /// Words step -> drive check. Marks the words saved (the two-word check
  /// passed). The drive itself is saved by [finishSetup] after the check.
  Future<void> _toSelfTest() async {
    final words = _flow.words;
    if (words == null || !_checkFilled) return;
    for (var i = 0; i < 2; i++) {
      final p = _checkPositions[i];
      if (_check[i].text.trim().toLowerCase() != words[p]) {
        return _setError('Word ${p + 1} does not match. Look at your copy, then try again.', field: 'check$i');
      }
    }
    // The check passed, so the words are saved; finishSetup stores that.
    final done = await _run(() async {
      await _auth.markRecoverySaved();
      return true;
    }, 'Keepcrate could not finish the setup. Try again.');
    if (done == true) {
      // The words are not kept in memory once the check starts.
      _flow.words = null;
      for (final c in _check) {
        c.clear();
      }
      _enterSelfTest(needsFinish: true);
    }
  }

  // --- Step 5: check my drive (A6) -----------------------------------------

  void _enterSelfTest({required bool needsFinish}) {
    _selfTestNeedsFinish = needsFinish;
    _selfTestResult = null;
    _selfTestCurrent = null;
    _goTo(OnboardingStep.check);
    unawaited(_runSelfTest());
  }

  Future<void> _runSelfTest() async {
    if (_selfTestRunning) return;
    final run = ++_selfTestRun;
    setState(() {
      _selfTestRunning = true;
      _selfTestResult = null;
      _selfTestCurrent = null;
    });
    SelfTestResult r;
    try {
      r = await _auth.runSelfTest(
        onStep: (step) {
          if (mounted && run == _selfTestRun) setState(() => _selfTestCurrent = step);
        },
      );
    } catch (_) {
      r = const SelfTestResult(ok: false, message: 'The drive check stopped. Try again.');
    }
    if (!mounted || run != _selfTestRun) return;
    setState(() {
      _selfTestRunning = false;
      _selfTestResult = r;
      _selfTestCurrent = null;
    });
  }

  /// "Open my drive" (and "Open my drive anyway"): saves a new or older drive
  /// now; a restored drive is already saved. Then the router opens it.
  Future<void> _openDrive() async {
    if (_selfTestRunning) return;
    if (_selfTestNeedsFinish) {
      final done = await _run(() async {
        await _auth.finishSetup();
        return true;
      }, 'Keepcrate could not finish the setup. Try again.');
      if (done != true) return;
    }
    try {
      await _auth.clearSetupProgress();
    } catch (_) {}
    if (mounted) _container.read(setupCheckPendingProvider.notifier).state = false;
  }

  static const _selfTestOrder = [SelfTestStep.upload, SelfTestStep.download, SelfTestStep.compare, SelfTestStep.cleanup];

  static String _selfTestLabel(SelfTestStep s) {
    switch (s) {
      case SelfTestStep.upload:
        return 'Upload test file';
      case SelfTestStep.download:
        return 'Download test file';
      case SelfTestStep.compare:
        return 'Compare the two files';
      case SelfTestStep.cleanup:
        return 'Delete test file';
    }
  }

  /// done, failed, in progress or not started: shown as a word and an icon.
  String _selfTestState(SelfTestStep s) {
    final r = _selfTestResult;
    final i = _selfTestOrder.indexOf(s);
    if (r != null) {
      if (r.ok) return 'done';
      final f = r.failedAt;
      if (f == null) return 'not started';
      final fi = _selfTestOrder.indexOf(f);
      if (i < fi) return 'done';
      if (i == fi) return 'failed';
      return r.leftTestFile && s == SelfTestStep.cleanup ? 'failed' : 'not started';
    }
    final c = _selfTestOrder.indexOf(_selfTestCurrent ?? SelfTestStep.upload);
    if (i < c) return 'done';
    if (i == c) return 'in progress';
    return 'not started';
  }

  Widget _selfTestRow(SelfTestStep s) {
    final state = _selfTestState(s);
    final icon = switch (state) {
      'done' => Icons.check,
      'failed' => Icons.close,
      'in progress' => Icons.hourglass_empty,
      _ => Icons.radio_button_unchecked,
    };
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        children: [
          ExcludeSemantics(child: Icon(icon, size: 20, color: AppTheme.ink(context))),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              '${_selfTestLabel(s)}: $state',
              style: TextStyle(
                color: AppTheme.ink(context),
                fontSize: 15,
                fontWeight: state == 'failed' ? FontWeight.w700 : FontWeight.w400,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _selfTestStep() {
    final r = _selfTestResult;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        StepHeader(
          step: 5,
          title: 'Check my drive',
          art: StepArt.check,
          stamped: r != null && r.ok,
          failed: r != null && !r.ok,
        ),
        const Para('Keepcrate sends a small test file to your chat, gets it back and compares it. Then it deletes the test file.'),
        for (final s in _selfTestOrder) _selfTestRow(s),
        const SizedBox(height: 8),
        if (r == null) const Para('Wait. The check takes a few seconds.', muted: true),
        if (r != null && r.ok) ...[
          const StatusLine('The check passed. Your drive can upload and download files.', icon: Icons.check),
          _primary('Open my drive', _openDrive),
        ],
        if (r != null && !r.ok) ...[
          ErrorLine(r.message ?? 'The check failed.'),
          const SizedBox(height: 8),
          if (r.leftTestFile)
            const Para('The test file is still in your drive. You can delete it like any other file.', muted: true),
          Para(
            r.failedAt == SelfTestStep.cleanup
                ? 'Upload and download worked. Delete does not work in this chat.'
                : 'If you open the drive anyway, uploads or downloads can fail.',
            muted: true,
          ),
          _primary('Try again', _runSelfTest),
          const SizedBox(height: 12),
          OutlinedButton(onPressed: _busy ? null : _openDrive, child: const Text('Open my drive anyway')),
        ],
      ],
    );
  }

  // --- Build ---------------------------------------------------------------

  /// Steps that show recovery words, typed or generated (FLAG_SECURE).
  bool _showsWords(OnboardingStep s) => s == OnboardingStep.words || s == OnboardingStep.restoreWords;

  @override
  Widget build(BuildContext context) {
    // A7: nothing shows until the saved step (if any) is read, so the welcome
    // screen does not flash before a resume.
    if (!_progressLoaded) return const Scaffold(body: SizedBox.shrink());
    final step = _flow.step;
    _bar = null; // [_primary] fills this while the step is built
    final stepBody = _stepBody(step);
    final pinned = step == OnboardingStep.chat || _bar != null;
    Widget body = Column(
      children: [
        _topBar(),
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 560),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (_resumed) _resumeBanner(),
                    stepBody,
                    if (!pinned && _errorField == null) ErrorLine(_error),
                  ],
                ),
              ),
            ),
          ),
        ),
        if (step == OnboardingStep.chat)
          _chatBottomBar()
        else if (_bar != null)
          _bottomBar(const Key('step-bottom-bar'), _bar!),
      ],
    );
    if (_showsWords(step)) body = SecureWhileVisible(key: ValueKey(step), child: body);
    return PopScope(
      canPop: !_flow.canGoBack && step != OnboardingStep.words && step != OnboardingStep.check,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _flow.back();
      },
      child: Scaffold(body: SafeArea(child: body)),
    );
  }

  Widget _topBar() {
    final step = _flow.step;
    final showBack = _flow.canGoBack || (widget.restoreOnly && step == OnboardingStep.restoreWords);
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 4, 4, 0),
      child: SizedBox(
        height: 48,
        child: Row(
          children: [
            if (showBack)
              IconButton(
                tooltip: 'Back',
                icon: Icon(Icons.arrow_back, color: AppTheme.ink(context)),
                onPressed: _busy ? null : _back,
              ),
            const Spacer(),
            if (step == OnboardingStep.welcome)
              IconButton(
                tooltip: 'Theme',
                icon: Icon(Icons.palette_outlined, color: AppTheme.ink(context)),
                onPressed: () => showThemeSheet(context),
              ),
          ],
        ),
      ),
    );
  }

  Widget _stepBody(OnboardingStep step) {
    switch (step) {
      case OnboardingStep.welcome:
        return _welcome();
      case OnboardingStep.bot:
        return _bot();
      case OnboardingStep.chat:
        return _chat();
      case OnboardingStep.passcode:
        return _passcode();
      case OnboardingStep.legacy:
        return _legacy();
      case OnboardingStep.restoreWords:
        return _restoreWordsStep();
      case OnboardingStep.restorePasscode:
        return _restorePasscode();
      case OnboardingStep.words:
        return _wordsStep();
      case OnboardingStep.check:
        return _selfTestStep();
    }
  }

  /// The step's one main action. It goes in the sticky bar at the bottom, so
  /// a long step never pushes it off the screen; [inline] keeps it in the
  /// content (the welcome screen). [reason] says why it is off.
  Widget _primary(
    String label,
    VoidCallback onPressed, {
    String busyLabel = 'Wait…',
    bool enabled = true,
    String? reason,
    bool inline = false,
  }) {
    if (!inline) {
      _bar = _BarSpec(label, onPressed, busyLabel, enabled, reason);
      return const SizedBox.shrink();
    }
    return Padding(
      padding: const EdgeInsets.only(top: 20),
      child: ElevatedButton(
        style: primaryStyle(context),
        onPressed: enabled
            ? () {
                if (!_busy) onPressed();
              }
            : null,
        child: Text(_busy ? busyLabel : label),
      ),
    );
  }

  Widget _welcome() {
    final legacyInstall = ref.watch(authViewProvider.select((v) => v.legacyInstall));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        StepIllustration(StepArt.welcome, height: stepArtHeight(context)),
        Semantics(
          header: true,
          child: Text('Keepcrate', style: AppTheme.display(56, color: AppTheme.ink(context))),
        ),
        const SizedBox(height: 16),
        Text(
          'Keepcrate encrypts your files on this device, then sends them to a Telegram chat '
          'or private channel that you own.',
          style: TextStyle(color: AppTheme.ink(context), fontSize: 18, height: 1.4),
        ),
        const SizedBox(height: 14),
        Text(
          'Keep a second copy of each file that you cannot replace. Telegram can remove content.',
          style: TextStyle(color: AppTheme.ink(context), fontSize: 15, height: 1.45, fontWeight: FontWeight.w700),
        ),
        const SizedBox(height: 14),
        const Para('For the setup, you need your Telegram account and a few minutes to make a bot with BotFather.'),
        const Para('Keepcrate splits files over 19 MB into parts.', muted: true),
        if (legacyInstall) ...[
          const SizedBox(height: 8),
          const StatusLine(
            'This device has a drive from an older version of Keepcrate. Your old PIN opens those files. '
            'Then you choose a new passcode.',
          ),
          _primary(inline: true, 'Open my files with my old PIN', () {
            _flow.thisDevice = true;
            _goTo(OnboardingStep.legacy);
          }),
          const SizedBox(height: 12),
          OutlinedButton(
            onPressed: () {
              _flow
                ..thisDevice = false
                ..intent = OnboardingIntent.newDrive;
              _goTo(OnboardingStep.bot);
            },
            child: const Text('Make a new drive'),
          ),
        ] else
          _primary(inline: true, 'Make a new drive', () {
            _flow.intent = OnboardingIntent.newDrive;
            _goTo(OnboardingStep.bot);
          }),
        const SizedBox(height: 12),
        OutlinedButton(
          onPressed: () {
            _flow
              ..thisDevice = false
              ..intent = OnboardingIntent.existingDrive;
            _goTo(OnboardingStep.bot);
          },
          child: const Text('Open my drive'),
        ),
      ],
    );
  }

  Widget _bot() {
    final existing = _flow.intent == OnboardingIntent.existingDrive;
    final offerPaste = _clipboardHasText && _token.text.trim().isEmpty;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const StepHeader(step: 1, title: 'Get a bot', art: StepArt.bot),
        if (existing) ...[
          const Para('Use the bot that your drive already uses:'),
          const NumberedStep(n: 1, text: 'Open BotFather in Telegram, then send /mybots.'),
          const NumberedStep(n: 2, text: 'Pick your bot, then tap API Token. Copy the token.'),
        ] else ...[
          const Para(
            'Your files go through a bot that only you control. BotFather, a bot from Telegram, '
            'makes this bot for you:',
          ),
          const NumberedStep(n: 1, text: 'Open BotFather in Telegram, then send /newbot.'),
          const NumberedStep(n: 2, text: 'Send a name for the bot, for example My files.'),
          const NumberedStep(
            n: 3,
            text:
                'Send a username that ends in "bot", for example myfiles_2026_bot. '
                'BotFather then sends a token. Copy it.',
          ),
        ],
        const SizedBox(height: 8),
        Align(
          alignment: Alignment.centerLeft,
          child: OutlinedButton.icon(
            icon: const Icon(Icons.open_in_new, size: 20),
            label: const Text('Open BotFather'),
            onPressed: () => ref.read(linkOpenerProvider).open(context, 'https://t.me/BotFather'),
          ),
        ),
        const SizedBox(height: 16),
        Text(
          'Keep the bot token secret. Anyone with the token controls your bot.',
          style: TextStyle(color: AppTheme.ink(context), fontSize: 15, height: 1.45, fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 16),
        TextField(
          controller: _token,
          obscureText: !_showToken,
          autocorrect: false,
          enableSuggestions: false,
          keyboardType: TextInputType.visiblePassword,
          onSubmitted: (_) => _checkToken(),
          decoration: InputDecoration(
            labelText: 'Bot token',
            errorText: _err('token'),
            errorMaxLines: 4,
            hintText: '123456789:AAE…',
            suffixIcon: IconButton(
              tooltip: _showToken ? 'Hide token' : 'Show token',
              icon: Icon(_showToken ? Icons.visibility_off_outlined : Icons.visibility_outlined),
              onPressed: () => setState(() => _showToken = !_showToken),
            ),
          ),
        ),
        const SizedBox(height: 8),
        if (offerPaste) ...[
          // A1: the clipboard has text. One tap pastes and checks it.
          _primary('Paste the copied token', _pasteToken),
          const SizedBox(height: 12),
          OutlinedButton(onPressed: _busy ? null : _checkToken, child: const Text('Check token')),
        ] else ...[
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              icon: const Icon(Icons.content_paste, size: 20),
              label: const Text('Paste token'),
              onPressed: _busy ? null : _pasteToken,
            ),
          ),
          _primary('Check token', _checkToken),
        ],
        if (_tokenDone)
          Padding(
            padding: const EdgeInsets.only(top: 14),
            child: Row(
              children: [
                DoneMark(onEnd: _tokenDoneShown),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    _flow.botUsername == null ? 'Bot connected.' : 'Bot connected: @${_flow.botUsername}',
                    style: TextStyle(color: AppTheme.ink(context), fontSize: 15, fontWeight: FontWeight.w600),
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }

  String _typeWord(String type) {
    switch (type) {
      case 'channel':
        return 'Channel';
      case 'private':
        return 'Chat with your bot';
      case 'group':
      case 'supergroup':
        return 'Group';
      default:
        return type;
    }
  }

  /// How to add the bot to a chat. Collapsed once a chat has been found.
  Widget _howTo() {
    final username = _flow.botUsername;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        RadioGroup<_ChatChoice>(
          groupValue: _choice,
          onChanged: (v) => setState(() => _choice = v ?? _choice),
          child: const Column(
            children: [
              RadioListTile<_ChatChoice>(
                value: _ChatChoice.channel,
                contentPadding: EdgeInsets.zero,
                title: Text('Use a private channel (recommended)'),
                subtitle: Text(
                  'Your bot can delete old copies of your file list here at any time, '
                  'so the chat stays tidy.',
                ),
              ),
              RadioListTile<_ChatChoice>(
                value: _ChatChoice.botChat,
                contentPadding: EdgeInsets.zero,
                title: Text('Use the chat with the bot'),
                subtitle: Text(
                  'You do not make a new chat. But in a private chat, a bot can delete its messages for only '
                  '48 hours, so old copies of your file list collect there.',
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 8),
        if (_choice == _ChatChoice.channel) ...[
          if (username != null) ...[
            const Para('Make a private channel in Telegram. Then tap the button to add your bot to it as an admin.'),
            // One tap: Telegram's startchannel link asks for the admin rights
            // the drive needs (post, edit, delete, pin).
            ElevatedButton.icon(
              style: primaryStyle(context),
              icon: const Icon(Icons.open_in_new, size: 20),
              label: const Text('Add the bot to a new channel'),
              onPressed: () => ref
                  .read(linkOpenerProvider)
                  .open(
                    context,
                    'https://t.me/$username?startchannel&admin=post_messages+edit_messages+delete_messages+pin_messages',
                  ),
            ),
            const SizedBox(height: 8),
            const Para('Return here, then tap Check again.', muted: true),
          ] else ...[
            const NumberedStep(n: 1, text: 'In Telegram, make a new private channel.'),
            const NumberedStep(n: 2, text: 'Open the channel info, then tap Administrators.'),
            const NumberedStep(n: 3, text: 'Tap Add admin, then pick your bot.'),
            const NumberedStep(n: 4, text: 'Allow the bot to post, edit, delete and pin messages. Then save.'),
            const NumberedStep(n: 5, text: 'Return here, then tap Check again.'),
          ],
        ] else ...[
          const NumberedStep(n: 1, text: 'In Telegram, open your bot (BotFather sent you a link to it).'),
          const NumberedStep(n: 2, text: 'Tap Start.'),
          const NumberedStep(n: 3, text: 'Return here, then tap Check again.'),
        ],
      ],
    );
  }

  /// A3/A4: what the live search shows, in plain words.
  List<Widget> _liveLines() {
    final title = _found?.title ?? '';
    final channels = _flow.candidates.where((c) => c.type == 'channel');
    return [
      if (_found != null) ...[
        const SizedBox(height: 8),
        StatusLine('Found: ${title.isEmpty ? '—' : title}', icon: Icons.check),
      ],
      if (_autoActive)
        Row(
          children: [
            const Expanded(child: Text('Keepcrate uses this channel in 2 seconds.')),
            TextButton(onPressed: () => setState(() => _cancelAuto(decline: true)), child: const Text('Cancel')),
          ],
        )
      else if (_watching && _watchError == null && _found == null)
        const Padding(
          padding: EdgeInsets.only(top: 8),
          child: Para('Keepcrate looks for your channel now.', muted: true),
        ),
      if (_watchError != null) ...[
        ErrorLine(_watchError),
        if (_watchRetryIn != null) Para('Keepcrate tries again in $_watchRetryIn seconds.', muted: true),
      ],
      if (_watchExpired) const Para('Keepcrate stopped the search. Tap Check again.', muted: true),
      if (_showPostHint && _choice == _ChatChoice.channel && channels.isEmpty && _flow.chatId == null)
        const Para('Post any message in the channel. Keepcrate then finds it.'),
    ];
  }

  Widget _chat() {
    final username = _flow.botUsername;
    final candidates = _flow.candidates;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const StepHeader(step: 2, title: 'Where files live', art: StepArt.chat),
        StatusLine(username == null ? 'Bot connected.' : 'Bot connected: @$username', icon: Icons.check),
        ..._liveLines(),
        const SizedBox(height: 12),
        if (candidates.isEmpty)
          _howTo()
        else
          ExpansionTile(
            title: const Text('How to add another chat'),
            tilePadding: EdgeInsets.zero,
            childrenPadding: EdgeInsets.zero,
            shape: const Border(),
            collapsedShape: const Border(),
            iconColor: AppTheme.ink(context),
            collapsedIconColor: AppTheme.ink(context),
            children: [_howTo()],
          ),
        const SizedBox(height: 8),
        Align(
          alignment: Alignment.centerLeft,
          child: OutlinedButton.icon(
            icon: const Icon(Icons.refresh, size: 20),
            label: const Text('Check again'),
            onPressed: _busy ? null : _findChats,
          ),
        ),
        const SizedBox(height: 16),
        Semantics(header: true, child: Text('Chats your bot can see', style: Theme.of(context).textTheme.titleMedium)),
        const SizedBox(height: 4),
        if (candidates.isEmpty)
          const Para('None yet. Do the steps above, then tap Check again.', muted: true)
        else
          RadioGroup<String>(
            groupValue: _manualOpen ? null : _flow.chatId,
            onChanged: (id) {
              _userPicked = true;
              _cancelAuto();
              _flow.chatId = id;
              _manualOpen = false;
              _error = null;
              _flow.refresh();
            },
            child: Column(
              children: [
                for (final c in candidates)
                  RadioListTile<String>(
                    value: c.id,
                    contentPadding: EdgeInsets.zero,
                    title: Text(c.title.isEmpty ? '—' : c.title),
                    subtitle: Text(_typeWord(c.type)),
                  ),
              ],
            ),
          ),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton(
            onPressed: () => setState(() {
              _manualOpen = !_manualOpen;
              _cancelAuto();
            }),
            child: Text(_manualOpen ? 'Pick from the list instead' : 'Enter chat id manually'),
          ),
        ),
        if (_manualOpen)
          TextField(
            key: _manualChatKey,
            controller: _manualChat,
            autofocus: true,
            keyboardType: const TextInputType.numberWithOptions(signed: true),
            onChanged: (_) => setState(() {}),
            decoration: InputDecoration(
              labelText: 'Chat id',
              hintText: '-1001234567890',
              errorText: _err('chat'),
              errorMaxLines: 4,
            ),
            onSubmitted: (_) => _useChat(),
          ),
      ],
    );
  }

  /// Step 3's primary button stays on screen however long the list gets.
  Widget _chatBottomBar() {
    final id = _pickedChatId;
    final String? reason = id == null
        ? 'Pick a chat'
        : id == _foreignPinChat
        ? 'Unpin the message in Telegram, then tap Check again'
        : null;
    return _bottomBar(
      const Key('chat-bottom-bar'),
      _BarSpec('Use this chat', _useChat, 'Wait…', reason == null, reason),
    );
  }

  /// The sticky bar: the step's error, its one main button, and why that
  /// button is off. The content scrolls above it.
  Widget _bottomBar(Key key, _BarSpec spec) {
    return Container(
      key: key,
      decoration: BoxDecoration(
        color: AppTheme.page(context),
        border: Border(top: BorderSide(color: AppTheme.line(context))),
      ),
      padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 560),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ErrorLine(_errorField == null ? _error : null),
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: ElevatedButton(
                  style: primaryStyle(context),
                  onPressed: spec.enabled
                      ? () {
                          if (!_busy) spec.onPressed();
                        }
                      : null,
                  child: Text(_busy ? spec.busyLabel : spec.label),
                ),
              ),
              if (spec.reason != null) DisabledReason(spec.reason!),
            ],
          ),
        ),
      ),
    );
  }

  Widget _passcodeFields({required String label}) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        PasscodeField(
          controller: _pin,
          label: label,
          textInputAction: TextInputAction.next,
          helperText: '6 or more digits.',
          errorText: _err('pin'),
        ),
        const SizedBox(height: 16),
        PasscodeField(
          controller: _pinConfirm,
          label: 'Type it again',
          textInputAction: TextInputAction.done,
          errorText: _err('pinConfirm'),
        ),
        const SizedBox(height: 12),
        const Para(
          'This passcode unlocks Keepcrate on this device only. Keepcrate does not send it to Telegram. '
          'If you forget it, your 24 recovery words open your files again.',
          muted: true,
        ),
      ],
    );
  }

  Widget _passcode() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const StepHeader(step: 3, title: 'Choose a passcode', art: StepArt.passcode),
        if (_flow.intent == OnboardingIntent.existingDrive) ...[
          const StatusLine('This chat has no Keepcrate files yet, so Keepcrate makes a new drive in it.'),
          const SizedBox(height: 12),
        ],
        _passcodeFields(label: 'New passcode'),
        _primary('Create drive', _createDrive),
      ],
    );
  }

  Widget _legacy() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const StepHeader(step: 3, title: 'Open your older files', art: StepArt.passcode),
        const Para(
          'This chat has files from an older version of Keepcrate. Enter your old PIN from that version (4 digits). '
          'Then choose a new passcode for this device.',
        ),
        PasscodeField(
          controller: _oldPin,
          label: 'Your old PIN',
          textInputAction: TextInputAction.next,
          errorText: _err('oldPin'),
        ),
        const SizedBox(height: 16),
        _passcodeFields(label: 'New passcode'),
        _primary('Open my files', _openLegacy),
      ],
    );
  }

  Widget _restoreWordsStep() {
    final count = OnboardingFlow.wordCount(_words.text);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        StepHeader(step: widget.restoreOnly ? null : 3, title: 'Enter your recovery words', art: StepArt.words),
        Para(
          widget.restoreOnly
              ? 'Enter the 24 recovery words for this drive, then choose a new passcode for this device. '
                    'You can paste all the words at one time. Numbers and line breaks are OK.'
              : 'To open the Keepcrate drive in this chat on this device, enter its 24 recovery words. '
                    'You can paste all the words at one time. Numbers and line breaks are OK.',
        ),
        TextField(
          controller: _words,
          minLines: 4,
          maxLines: 8,
          autocorrect: false,
          enableSuggestions: false,
          keyboardType: TextInputType.multiline,
          onChanged: (_) => setState(() {}),
          decoration: InputDecoration(
            labelText: '24 recovery words',
            errorText: _err('words'),
            errorMaxLines: 4,
            alignLabelWithHint: true,
            helperText: '$count of 24 words',
          ),
        ),
        _primary('Check words', _checkRestoreWords),
      ],
    );
  }

  Widget _restorePasscode() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        StepHeader(step: widget.restoreOnly ? null : 4, title: 'Choose a passcode', art: StepArt.passcode),
        _passcodeFields(label: 'New passcode'),
        _primary('Restore drive', _restore),
      ],
    );
  }

  Widget _wordsStep() {
    final words = _flow.words ?? const <String>[];
    final ready = _checkFilled;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const StepHeader(step: 4, title: 'Save your recovery words', art: StepArt.words),
        const Para(
          'These 24 words are the key to your files. Write them down in the correct order. '
          'Keep them in a safe place, away from this device.',
        ),
        Text(
          'If you lose this device, nobody can open your files without these words. We cannot open them either.',
          style: TextStyle(color: AppTheme.ink(context), fontSize: 15, height: 1.45, fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 16),
        RecoveryWordsGrid(words: words),
        const SizedBox(height: 12),
        CopyWordsButton(words: words),
        const SizedBox(height: 8),
        CheckboxListTile(
          value: _wroteDown,
          contentPadding: EdgeInsets.zero,
          controlAffinity: ListTileControlAffinity.leading,
          title: const Text('I wrote these down somewhere safe'),
          onChanged: (v) => setState(() {
            _wroteDown = v ?? false;
            _error = null;
          }),
        ),
        if (_wroteDown) ...[
          const SizedBox(height: 8),
          Semantics(header: true, child: Text('Quick check', style: Theme.of(context).textTheme.titleMedium)),
          const SizedBox(height: 4),
          const Para('Type these two words from your copy.', muted: true),
          for (var i = 0; i < 2; i++) ...[
            TextField(
              key: Key('word-check-$i'),
              controller: _check[i],
              autocorrect: false,
              enableSuggestions: false,
              textInputAction: i == 0 ? TextInputAction.next : TextInputAction.done,
              decoration: InputDecoration(
                labelText: 'Word ${_checkPositions[i] + 1}',
                errorText: _err('check$i'),
                errorMaxLines: 3,
              ),
            ),
            const SizedBox(height: 12),
          ],
        ],
        _primary(
          'Check my drive',
          _toSelfTest,
          enabled: ready,
          reason: ready
              ? null
              : _wroteDown
              ? 'Type words ${_checkPositions[0] + 1} and ${_checkPositions[1] + 1} to continue.'
              : 'Tick the box, then type words ${_checkPositions[0] + 1} and ${_checkPositions[1] + 1} to continue.',
        ),
      ],
    );
  }
}

/// The theme picker in a sheet (welcome screen).
void showThemeSheet(BuildContext context) {
  showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (_) => const SafeArea(
      child: SingleChildScrollView(padding: EdgeInsets.fromLTRB(16, 0, 16, 24), child: ThemePicker()),
    ),
  );
}

/// What the sticky bar shows for a step (see `_primary`).
class _BarSpec {
  const _BarSpec(this.label, this.onPressed, this.busyLabel, this.enabled, this.reason);
  final String label;
  final VoidCallback onPressed;
  final String busyLabel;
  final bool enabled;
  final String? reason;
}
