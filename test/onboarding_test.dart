import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:go_router/go_router.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:telegram_drive/core/crypto/bip39_english.dart';
import 'package:telegram_drive/core/crypto/drive_keys.dart';
import 'package:telegram_drive/core/providers.dart';
import 'package:telegram_drive/core/router/app_router.dart';
import 'package:telegram_drive/core/storage/key_vault.dart';
import 'package:telegram_drive/core/storage/metadata_cache.dart';
import 'package:telegram_drive/core/telegram/drive_errors.dart';
import 'package:telegram_drive/core/telegram/models.dart';
import 'package:telegram_drive/core/theme/app_theme.dart';
import 'package:telegram_drive/features/auth/login_screen.dart';
import 'package:telegram_drive/features/dashboard/dashboard_provider.dart';
import 'package:telegram_drive/features/dashboard/dashboard_screen.dart';
import 'package:telegram_drive/features/onboarding/auth_port.dart';
import 'package:telegram_drive/features/onboarding/illustrations.dart';
import 'package:telegram_drive/features/onboarding/link_opener.dart';
import 'package:telegram_drive/features/onboarding/onboarding_flow.dart';
import 'package:telegram_drive/features/onboarding/onboarding_screen.dart';
import 'package:telegram_drive/features/onboarding/secure_screen.dart';
import 'package:telegram_drive/features/onboarding/widgets.dart';
import 'package:telegram_drive/features/settings/settings_screen.dart';
import 'package:telegram_drive/features/viewer/viewer_screen.dart';

const _token = '123456789:AAEabcdefghijklmnopqrstuvwxyz_-0123';
final _words = bip39English.sublist(100, 124);

/// Fake AuthNotifier implementing the contract in MD/work_plan_v2.md.
class FakeAuth implements AuthActions {
  List<ChatCandidate> chats = const [ChatCandidate(id: '-1001', title: 'My Files', type: 'channel')];
  DriveKind kind = DriveKind.empty;
  Object? restoreError;

  /// Set by the harness: lets the fake change AuthState like the real one.
  void Function(AuthView)? setView;
  String? restoreFailMessage;
  List<String>? legacyWords = _words;

  final calls = <String>[];
  String? checkedChatId;
  Map<String, String>? legacyArgs;
  Map<String, String>? restoreArgs;

  @override
  Future<List<ChatCandidate>> findChats(String botToken) async {
    calls.add('findChats');
    return chats;
  }

  /// What getMe returns; null = Telegram gave no username (the default).
  String? username;

  @override
  Future<String?> botUsername(String botToken) async {
    calls.add('botUsername');
    return username;
  }

  // A3/A4: the long poll. A call waits until the test calls [pushChats], or
  // fails at once when [waitError] is set.
  int waitCount = 0;
  Duration? lastWait;
  Object? waitError;
  final _waiters = <Completer<List<ChatCandidate>>>[];

  @override
  Future<List<ChatCandidate>> waitForChats(String botToken, {Duration wait = const Duration(seconds: 20)}) {
    waitCount++;
    lastWait = wait;
    if (waitError != null) return Future.error(waitError!);
    final c = Completer<List<ChatCandidate>>();
    _waiters.add(c);
    return c.future;
  }

  /// Telegram answers the open poll with [list].
  void pushChats(List<ChatCandidate> list) {
    chats = list;
    final open = List.of(_waiters);
    _waiters.clear();
    for (final c in open) {
      c.complete(list);
    }
  }

  // A6: the drive check.
  SelfTestResult selfTest = const SelfTestResult(ok: true);
  Completer<void>? selfTestGate;
  int selfTestRuns = 0;

  @override
  Future<SelfTestResult> runSelfTest({void Function(SelfTestStep step)? onStep}) async {
    calls.add('runSelfTest');
    selfTestRuns++;
    for (final st in SelfTestStep.values) {
      onStep?.call(st);
      if (selfTest.failedAt == st) break;
    }
    if (selfTestGate != null) await selfTestGate!.future;
    return selfTest;
  }

  // A7: saved progress (what the auth layer stores).
  SetupProgress? progress;
  String? pendingToken;
  final savedProgress = <SetupProgress>[];

  @override
  Future<SetupProgress?> loadSetupProgress() async => progress;
  @override
  Future<void> saveSetupProgress(SetupProgress p, {String? pendingBotToken}) async {
    savedProgress.add(p);
    progress = p;
    if (pendingBotToken != null) pendingToken = pendingBotToken;
  }

  @override
  Future<String?> pendingBotToken() async => pendingToken;
  @override
  Future<void> clearSetupProgress() async {
    calls.add('clearSetupProgress');
    progress = null;
    pendingToken = null;
  }

  @override
  Future<DriveProbe> checkChat(String botToken, String chatId) async {
    calls.add('checkChat');
    checkedChatId = chatId;
    return DriveProbe(kind);
  }

  @override
  Future<List<String>> createDrive({required String botToken, required String chatId, required String pin}) async {
    calls.add('createDrive');
    return _words;
  }

  @override
  Future<void> finishSetup() async => calls.add('finishSetup');

  @override
  Future<bool> restoreDrive({
    required String botToken,
    required String chatId,
    required String words,
    required String pin,
  }) async {
    calls.add('restoreDrive');
    restoreArgs = {'words': words, 'pin': pin};
    if (restoreError != null) throw restoreError!;
    if (restoreFailMessage != null) {
      setView?.call(AuthView(status: AuthStatus.unauthenticated, errorMessage: restoreFailMessage));
      return false;
    }
    return true;
  }

  @override
  Future<List<String>?> openLegacyDrive({
    required String botToken,
    required String chatId,
    required String oldPin,
    required String newPin,
  }) async {
    calls.add('openLegacyDrive');
    legacyArgs = {'oldPin': oldPin, 'newPin': newPin};
    return legacyWords;
  }

  @override
  Future<bool> restoreCurrentDrive({required String words, required String pin}) async {
    calls.add('restoreCurrentDrive');
    restoreArgs = {'words': words, 'pin': pin};
    return true;
  }

  @override
  Future<List<String>?> upgradeThisDevice({required String oldPin, required String newPin}) async {
    calls.add('upgradeThisDevice');
    legacyArgs = {'oldPin': oldPin, 'newPin': newPin};
    return legacyWords;
  }

  @override
  Future<bool> verifyPin(String pin) async {
    calls.add('verifyPin');
    return false;
  }

  @override
  Future<List<String>> revealRecoveryWords(String pin) async => _words;
  @override
  Future<void> markRecoverySaved() async => calls.add('markRecoverySaved');
  @override
  Future<void> lock() async => calls.add('lock');
  @override
  Future<void> logout() async => calls.add('logout');
}

class _NoLinks extends LinkOpener {
  final opened = <String>[];
  @override
  Future<void> open(BuildContext context, String url) async => opened.add(url);
}

final _view = StateProvider<AuthView>((_) => const AuthView(status: AuthStatus.unauthenticated));

void _phone(WidgetTester tester) {
  // 360 px wide, the narrowest phone the brief names.
  tester.view.devicePixelRatio = 2;
  tester.view.physicalSize = const Size(720, 1600);
  addTearDown(tester.view.reset);
}

Future<ProviderContainer> _pump(
  WidgetTester tester,
  Widget home,
  FakeAuth fake, {
  AuthView view = const AuthView(status: AuthStatus.unauthenticated),
  List<Override> extra = const [],
}) async {
  _phone(tester);
  final container = ProviderContainer(
    overrides: [
      authActionsProvider.overrideWithValue(fake),
      authViewProvider.overrideWith((ref) => ref.watch(_view)),
      onboardingRandomProvider.overrideWithValue(Random(7)),
      linkOpenerProvider.overrideWithValue(_NoLinks()),
      ...extra,
    ],
  );
  container.read(_view.notifier).state = view;
  fake.setView = (v) => container.read(_view.notifier).state = v;
  addTearDown(container.dispose);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(theme: AppTheme.build(AppTheme.themes.first), home: home),
    ),
  );
  await tester.pumpAndSettle();
  return container;
}

Future<void> _tap(WidgetTester tester, Finder f) async {
  await tester.ensureVisible(f);
  await tester.pumpAndSettle();
  await tester.tap(f);
  await tester.pumpAndSettle();
}

Future<void> _type(WidgetTester tester, String label, String text) async {
  final f = find.widgetWithText(TextField, label);
  await tester.ensureVisible(f);
  await tester.enterText(f, text);
  await tester.pump();
}

/// Welcome → bot → chat step with a valid token.
Future<void> _toChatStep(WidgetTester tester) async {
  await _tap(tester, find.text('Make a new drive'));
  await _type(tester, 'Bot token', _token);
  await _tap(tester, find.text('Check token'));
}

Future<void> _fillPasscode(WidgetTester tester) async {
  await _type(tester, 'New passcode', '123456');
  await _type(tester, 'Type it again', '123456');
}

/// Fills the two quick-check fields with the right words.
Future<void> _fillCheck(WidgetTester tester, {bool wrong = false}) async {
  for (var i = 0; i < 2; i++) {
    final f = find.byKey(Key('word-check-$i'));
    final label = tester.widget<TextField>(f).decoration!.labelText!;
    final n = int.parse(label.replaceFirst('Word ', ''));
    await tester.ensureVisible(f);
    await tester.enterText(f, wrong && i == 1 ? 'zzz' : _words[n - 1]);
  }
  await tester.pump();
}

void main() {
  group('pure checks', () {
    test('a token is found however it was copied (real-phone bug 2026-12-11)', () {
      const t = '123456789:AAEabcdefghijklmnopqrstuvwxyz_-0123';
      expect(OnboardingFlow.extractToken(t), t);
      expect(OnboardingFlow.extractToken('  $t\n'), t);
      // Selected by hand: a space or line break inside the token.
      expect(OnboardingFlow.extractToken('123456789:AAEabcdefghijklm nopqrstuvwxyz_-0123'), t);
      expect(OnboardingFlow.extractToken('123456789:AAEabcdefghijklm\nnopqrstuvwxyz_-0123'), t);
      // The whole BotFather message.
      expect(
          OnboardingFlow.extractToken(
              'Done! Use this token to access the HTTP API:\n$t\nKeep your token secure and store it safely.'),
          t);
      expect(OnboardingFlow.extractToken('hello world'), isNull);
      expect(OnboardingFlow.extractToken('123:short'), isNull);
    });

    test('token format', () {
      expect(OnboardingFlow.looksLikeToken(_token), isTrue);
      expect(OnboardingFlow.looksLikeToken('123:short'), isFalse);
      expect(OnboardingFlow.looksLikeToken('abc'), isFalse);
    });
    test('words are normalised and checked locally', () {
      final pasted = [for (var i = 0; i < 24; i++) '${i + 1}. ${_words[i].toUpperCase()}'].join('\n');
      final n = OnboardingFlow.normaliseWords(pasted);
      expect(n, _words.join(' '));
      expect(OnboardingFlow.wordsProblem(n), isNull);
      expect(OnboardingFlow.wordsProblem(_words.take(23).join(' ')), contains('You entered 23'));
      final typo = [..._words]..[2] = 'qqqq';
      expect(OnboardingFlow.wordsProblem(typo.join(' ')), startsWith('Word 3'));
    });
    test('passcode rule', () {
      expect(OnboardingFlow.passcodeProblem('12345', '12345'), isNotNull);
      expect(OnboardingFlow.passcodeProblem('123456', '123457'), isNotNull);
      expect(OnboardingFlow.passcodeProblem('123456', '123456'), isNull);
    });
    test('check positions differ', () {
      final r = Random(1);
      for (var i = 0; i < 200; i++) {
        final p = OnboardingFlow.pickCheckPositions(r, 24);
        expect(p[0], lessThan(p[1]));
        expect(p[1], lessThan(24));
      }
    });
  });

  group('router redirect', () {
    test('every status goes to the right place', () {
      expect(authRedirect(AuthStatus.unauthenticated, '/dashboard'), '/onboarding');
      expect(authRedirect(AuthStatus.unauthenticated, '/onboarding'), isNull);
      expect(authRedirect(AuthStatus.requiresPin, '/onboarding'), '/unlock');
      expect(authRedirect(AuthStatus.requiresPin, '/dashboard'), '/unlock');
      expect(authRedirect(AuthStatus.initializing, '/dashboard'), '/unlock');
      expect(authRedirect(AuthStatus.authenticated, '/onboarding'), '/dashboard');
      expect(authRedirect(AuthStatus.authenticated, '/unlock'), '/dashboard');
      expect(authRedirect(AuthStatus.authenticated, '/restore'), isNull);
      expect(authRedirect(AuthStatus.loading, '/onboarding'), isNull);
      expect(authRedirect(AuthStatus.error, '/onboarding'), isNull);
    });
  });

  testWidgets('new drive: finishSetup only after the word check', (tester) async {
    final fake = FakeAuth();
    await _pump(tester, const OnboardingScreen(), fake);
    expect(find.textContaining('Step '), findsNothing); // welcome is not a step
    expect(find.textContaining('19 MB'), findsOneWidget);

    await _toChatStep(tester);
    expect(find.text('Step 2 of 5'), findsOneWidget);
    expect(find.text('Bot connected.'), findsOneWidget);
    expect(find.textContaining('Bot connected: @'), findsNothing);

    await _tap(tester, find.text('Use this chat'));
    expect(fake.checkedChatId, '-1001');
    expect(find.text('Step 3 of 5'), findsOneWidget);

    await _fillPasscode(tester);
    await _tap(tester, find.text('Create drive'));
    expect(fake.calls, contains('createDrive'));
    expect(find.text('Step 4 of 5'), findsOneWidget);
    expect(find.text(_words.first), findsOneWidget);

    // Finish is off, with the reason, until the box is ticked and both words typed.
    ElevatedButton finishButton() => tester.widget<ElevatedButton>(find.widgetWithText(ElevatedButton, 'Check my drive'));
    expect(finishButton().onPressed, isNull);
    expect(find.textContaining(RegExp(r'^Tick the box, then type words \d+ and \d+ to continue\.$')), findsOneWidget);

    await _tap(tester, find.text('I wrote these down somewhere safe'));
    expect(finishButton().onPressed, isNull);
    await _fillCheck(tester, wrong: true);
    await _tap(tester, find.text('Check my drive'));
    expect(fake.calls, isNot(contains('finishSetup')));
    expect(find.textContaining('does not match'), findsOneWidget);

    await _fillCheck(tester);
    await _tap(tester, find.text('Check my drive'));
    // The drive is checked first; nothing is saved until "Open my drive".
    expect(find.text('Step 5 of 5'), findsOneWidget);
    expect(fake.calls, contains('runSelfTest'));
    expect(fake.calls, isNot(contains('finishSetup')));
    // The words are dropped from memory once the check starts.
    expect(find.text(_words.first), findsNothing);
    await _tap(tester, find.text('Open my drive'));
    expect(fake.calls.where((c) => c == 'finishSetup').length, 1);
    // The check passed, so the words are marked saved before setup finishes.
    expect(fake.calls.indexOf('markRecoverySaved'), lessThan(fake.calls.indexOf('runSelfTest')));
    expect(fake.calls.indexOf('runSelfTest'), lessThan(fake.calls.indexOf('finishSetup')));
    expect(fake.calls.last, 'clearSetupProgress');
  });

  testWidgets('token format error is shown and nothing is sent', (tester) async {
    final fake = FakeAuth();
    await _pump(tester, const OnboardingScreen(), fake);
    await _tap(tester, find.text('Make a new drive'));
    expect(find.text('Paste token'), findsOneWidget);
    expect(find.text('Check token'), findsOneWidget);
    expect(find.textContaining('Keep the bot token secret'), findsOneWidget);
    expect(find.textContaining('send /newbot'), findsOneWidget);
    expect(find.byTooltip('Theme'), findsNothing); // theme only on welcome
    await _type(tester, 'Bot token', 'not-a-token');
    await _tap(tester, find.text('Check token'));
    expect(find.textContaining('does not look like a bot token'), findsOneWidget);
    expect(fake.calls, isEmpty);
  });

  testWidgets('chat list: picking a candidate needs no typed id', (tester) async {
    final fake = FakeAuth()
      ..chats = const [
        ChatCandidate(id: '42', title: 'Asha', type: 'private'),
        ChatCandidate(id: '-1009', title: 'Crate', type: 'channel'),
      ];
    await _pump(tester, const OnboardingScreen(), fake);
    await _toChatStep(tester);
    expect(find.widgetWithText(TextField, 'Chat id'), findsNothing);

    // Two found: nothing preselected, so the button is off and says why.
    ElevatedButton useChat() => tester.widget<ElevatedButton>(find.widgetWithText(ElevatedButton, 'Use this chat'));
    expect(useChat().onPressed, isNull);
    expect(find.text('Pick a chat'), findsOneWidget);
    expect(fake.calls, isNot(contains('checkChat')));

    await _tap(tester, find.text('Crate'));
    await _tap(tester, find.text('Use this chat'));
    expect(fake.checkedChatId, '-1009');
    expect(find.widgetWithText(TextField, 'Chat id'), findsNothing);

    // "Check again" asks Telegram again.
    final before = fake.calls.where((c) => c == 'findChats').length;
    await _tap(tester, find.byTooltip('Back'));
    await _tap(tester, find.text('Check again'));
    expect(fake.calls.where((c) => c == 'findChats').length, before + 1);
  });

  testWidgets('legacy chat: old PIN + new passcode calls openLegacyDrive', (tester) async {
    final fake = FakeAuth()..kind = DriveKind.legacyV1;
    await _pump(tester, const OnboardingScreen(), fake);
    await _toChatStep(tester);
    await _tap(tester, find.text('Use this chat'));
    expect(find.textContaining('older version'), findsOneWidget);

    await _type(tester, 'Your old PIN', '1234');
    await _fillPasscode(tester);
    await _tap(tester, find.text('Open my files'));
    expect(fake.legacyArgs, {'oldPin': '1234', 'newPin': '123456'});
    expect(find.text('Save your recovery words'), findsOneWidget);
  });

  testWidgets('legacy chat: a wrong old PIN says so', (tester) async {
    final fake = FakeAuth()
      ..kind = DriveKind.legacyV1
      ..legacyWords = null;
    await _pump(tester, const OnboardingScreen(), fake);
    await _toChatStep(tester);
    await _tap(tester, find.text('Use this chat'));
    await _type(tester, 'Your old PIN', '9999');
    await _fillPasscode(tester);
    await _tap(tester, find.text('Open my files'));
    expect(find.textContaining('That old PIN did not open'), findsOneWidget);
  });

  testWidgets('restore: a wrong word is named by number', (tester) async {
    final fake = FakeAuth()
      ..kind = DriveKind.v2
      ..restoreError = const FormatException('Word 5 ("acid") does not fit. Check for a typo.');
    await _pump(tester, const OnboardingScreen(), fake);
    await _tap(tester, find.text('Open my drive'));
    await _type(tester, 'Bot token', _token);
    await _tap(tester, find.text('Check token'));
    await _tap(tester, find.text('Use this chat'));
    expect(find.text('Enter your recovery words'), findsOneWidget);

    // Local check first: an unknown word.
    await _type(tester, '24 recovery words', _words.take(23).join(' '));
    expect(find.text('23 of 24 words'), findsOneWidget);
    expect(SecureScreen.log.last, 'on'); // FLAG_SECURE while words are typed

    final typo = [..._words]..[6] = 'qqqq';
    await _type(tester, '24 recovery words', typo.join(' '));
    await _tap(tester, find.text('Check words'));
    expect(find.textContaining('Word 7 (\u201cqqqq\u201d)'), findsOneWidget);

    // Then restoreDrive's own FormatException comes back to the words step.
    await _type(tester, '24 recovery words', _words.join('\n'));
    await _tap(tester, find.text('Check words'));
    await _fillPasscode(tester);
    await _tap(tester, find.text('Restore drive'));
    expect(fake.restoreArgs!['words'], _words.join(' '));
    expect(find.text('Enter your recovery words'), findsOneWidget);
    expect(find.textContaining('Word 5'), findsOneWidget);
  });

  testWidgets('restore: a word error reported through AuthState goes back to the words', (tester) async {
    final fake = FakeAuth()
      ..kind = DriveKind.v2
      ..restoreFailMessage = 'These words are not a valid set of recovery words. Check for a typo or two words in the wrong order.';
    await _pump(tester, const OnboardingScreen(), fake);
    await _tap(tester, find.text('Open my drive'));
    await _type(tester, 'Bot token', _token);
    await _tap(tester, find.text('Check token'));
    await _tap(tester, find.text('Use this chat'));
    await _type(tester, '24 recovery words', _words.join(' '));
    await _tap(tester, find.text('Check words'));
    await _fillPasscode(tester);
    await _tap(tester, find.text('Restore drive'));
    expect(find.text('Enter your recovery words'), findsOneWidget);
    expect(find.textContaining('valid set of recovery words'), findsOneWidget);
  });

  testWidgets('old install on this device: old PIN + new passcode, no token asked', (tester) async {
    final fake = FakeAuth();
    await _pump(
      tester,
      const OnboardingScreen(),
      fake,
      view: const AuthView(status: AuthStatus.unauthenticated, legacyInstall: true),
    );
    await _tap(tester, find.text('Open my files with my old PIN'));
    await _type(tester, 'Your old PIN', '1234');
    await _fillPasscode(tester);
    await _tap(tester, find.text('Open my files'));
    expect(fake.calls, ['upgradeThisDevice']);
    expect(find.text('Save your recovery words'), findsOneWidget);
  });

  testWidgets('a chat with someone else\'s pinned message is never offered a new drive', (tester) async {
    final fake = FakeAuth()..kind = DriveKind.foreignPin;
    await _pump(tester, const OnboardingScreen(), fake);
    await _toChatStep(tester);
    await _tap(tester, find.text('Use this chat'));
    expect(
      find.text('The pinned message in this chat is not a Keepcrate file list. Unpin it in Telegram, then tap Check again.'),
      findsOneWidget,
    );
    expect(find.text('Step 2 of 5'), findsOneWidget);
    expect(find.text('Check again'), findsOneWidget);
    expect(fake.calls, isNot(contains('createDrive')));
    // "Use this chat" stays off for that chat until Check again.
    final use = tester.widget<ElevatedButton>(find.widgetWithText(ElevatedButton, 'Use this chat'));
    expect(use.onPressed, isNull);
    expect(find.text('Unpin the message in Telegram, then tap Check again'), findsOneWidget);
    await _tap(tester, find.text('Check again'));
    expect(tester.widget<ElevatedButton>(find.widgetWithText(ElevatedButton, 'Use this chat')).onPressed, isNotNull);
  });

  testWidgets('restore for this device: words then passcode, no token asked', (tester) async {
    final fake = FakeAuth();
    await _pump(
      tester,
      const OnboardingScreen(restoreOnly: true),
      fake,
      view: const AuthView(status: AuthStatus.requiresPin),
    );
    expect(find.text('Enter your recovery words'), findsOneWidget);
    expect(find.textContaining('Step '), findsNothing);
    expect(find.widgetWithText(TextField, 'Bot token'), findsNothing);
    await _type(tester, '24 recovery words', _words.join(' '));
    await _tap(tester, find.text('Check words'));
    await _fillPasscode(tester);
    await _tap(tester, find.text('Restore drive'));
    expect(fake.calls, ['restoreCurrentDrive']);
    expect(fake.restoreArgs, {'words': _words.join(' '), 'pin': '123456'});
  });

  testWidgets('Copy words: password-manager note, clipboard cleared after 60 s, screen secured', (tester) async {
    String? clip;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') clip = (call.arguments as Map)['text'] as String?;
      if (call.method == 'Clipboard.getData') return {'text': clip};
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
    SecureScreen.log.clear();

    final fake = FakeAuth();
    await _pump(tester, const OnboardingScreen(), fake);
    await _toChatStep(tester);
    await _tap(tester, find.text('Use this chat'));
    await _fillPasscode(tester);
    await _tap(tester, find.text('Create drive'));
    expect(SecureScreen.log, ['on']);
    expect(find.textContaining('Paste the words only into a password manager'), findsOneWidget);

    await _tap(tester, find.text('Copy words'));
    expect(clip, startsWith('1. ${_words.first}'));
    await tester.pump(const Duration(seconds: 59));
    expect(clip, isNotEmpty);
    await tester.pump(const Duration(seconds: 2));
    await tester.pump();
    expect(clip, '');

    await tester.pumpWidget(const SizedBox());
    expect(SecureScreen.log, ['on', 'off']);
  });

  testWidgets('unlock: "Forgot passcode" opens the recovery words; 20 wrong means words only', (tester) async {
    _phone(tester);
    final fake = FakeAuth();
    final container = ProviderContainer(
      overrides: [
        authActionsProvider.overrideWithValue(fake),
        authViewProvider.overrideWith((ref) => ref.watch(_view)),
      ],
    );
    addTearDown(container.dispose);
    container.read(_view.notifier).state = const AuthView(status: AuthStatus.requiresPin);
    final router = GoRouter(
      initialLocation: '/unlock',
      routes: [
        GoRoute(path: '/unlock', builder: (_, __) => const LoginScreen()),
        GoRoute(path: '/restore', builder: (_, __) => const OnboardingScreen(restoreOnly: true)),
      ],
    );
    addTearDown(router.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp.router(theme: AppTheme.build(AppTheme.themes.first), routerConfig: router),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byTooltip('Theme'), findsNothing);
    await _tap(tester, find.text('Forgot passcode? Use recovery words'));
    expect(find.text('Enter your recovery words'), findsOneWidget);
    await _tap(tester, find.byTooltip('Back'));

    container.read(_view.notifier).state = const AuthView(status: AuthStatus.requiresPin, needsRecoveryWords: true);
    await tester.pumpAndSettle();
    expect(find.widgetWithText(TextField, 'Passcode'), findsNothing);
    expect(find.text('Use recovery words'), findsOneWidget);
    await _tap(tester, find.text('Use recovery words'));
    expect(find.text('Enter your recovery words'), findsOneWidget);
  });

  testWidgets('PIN screen shows tries left and the lockout countdown', (tester) async {
    final fake = FakeAuth();
    final c = await _pump(
      tester,
      const LoginScreen(),
      fake,
      view: const AuthView(status: AuthStatus.requiresPin, errorMessage: 'Wrong passcode.', attemptsLeft: 3),
    );
    expect(find.text('Wrong passcode. 3 tries left.'), findsOneWidget);

    // A message that already counts the tries is not counted twice.
    c.read(_view.notifier).state = const AuthView(
      status: AuthStatus.requiresPin,
      errorMessage: 'Wrong PIN. 2 tries left.',
      attemptsLeft: 2,
    );
    await tester.pump();
    expect(find.text('Wrong PIN. 2 tries left.'), findsOneWidget);

    c.read(_view.notifier).state = AuthView(
      status: AuthStatus.requiresPin,
      errorMessage: 'Wrong passcode.',
      attemptsLeft: 0,
      lockedUntil: DateTime.now().add(const Duration(seconds: 90)),
    );
    await tester.pump();
    expect(find.text('Too many wrong tries. Keepcrate paused the unlock.'), findsOneWidget);
    expect(find.textContaining(RegExp(r'Try again in 1:(29|30|31)\.')), findsOneWidget);
    final unlock = tester.widget<ElevatedButton>(find.widgetWithText(ElevatedButton, 'Unlock'));
    expect(unlock.onPressed, isNull);

    // Reset is behind a confirmation that says what stays.
    expect(find.text('Forgot passcode? Use recovery words'), findsOneWidget);
    await _tap(tester, find.text('Remove drive from this device…'));
    expect(find.textContaining('Your files stay in Telegram'), findsOneWidget);
    expect(find.textContaining('24 recovery words'), findsOneWidget);
    await _tap(tester, find.text('Cancel'));
    expect(fake.calls, isNot(contains('logout')));

    // Stop the countdown timer.
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('welcome and recovery words render in all six themes at 360 px', (tester) async {
    _phone(tester);
    for (final theme in AppTheme.themes) {
      final fake = FakeAuth();
      final container = ProviderContainer(
        overrides: [
          authActionsProvider.overrideWithValue(fake),
          authViewProvider.overrideWith((ref) => const AuthView(status: AuthStatus.unauthenticated)),
          onboardingRandomProvider.overrideWithValue(Random(7)),
          linkOpenerProvider.overrideWithValue(_NoLinks()),
        ],
      );
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: AppTheme.build(theme),
            home: OnboardingScreen(key: ValueKey(theme.id)),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Make a new drive'), findsOneWidget, reason: theme.id);
      await _toChatStep(tester);
      await _tap(tester, find.text('Use this chat'));
      await _fillPasscode(tester);
      await _tap(tester, find.text('Create drive'));
      expect(find.text('24'), findsOneWidget, reason: theme.id);
      await tester.pumpWidget(const SizedBox());
      container.dispose();
    }
  });

  group('drive empty and status states', () {
    TgFile file(String name, String path, String mime) => TgFile(
      id: name,
      name: name,
      size: 10,
      path: path,
      mimeType: mime,
      uploadedAt: DateTime(2026, 12, 1),
      isChunked: false,
      totalChunks: 1,
      chunkMessageIds: const [],
      chunkFileIds: const [],
    );

    Future<void> pumpDrive(WidgetTester tester, DashboardState s) async {
      await _pump(
        tester,
        const DashboardScreen(),
        FakeAuth(),
        view: const AuthView(status: AuthStatus.authenticated),
        extra: [
          metadataCacheProvider.overrideWithValue(_EmptyCache()),
          dashboardProvider.overrideWith((ref) => _FixedDashboard(ref, s)),
        ],
      );
    }

    DashboardState st({
      List<TgFile> files = const [],
      String category = 'All',
      String search = '',
      String path = '/',
      String? problem,
      DateTime? savedAt,
    }) => DashboardState(
      files: files,
      isLoading: false,
      currentCategory: category,
      searchQuery: search,
      currentPath: path,
      syncProblem: problem,
      listSavedAt: savedAt,
    );

    testWidgets('first run', (tester) async {
      await pumpDrive(tester, st(savedAt: DateTime(2026, 12, 11)));
      expect(find.text('Nothing stored yet'), findsOneWidget);
      expect(find.text('Upload a file'), findsOneWidget);
      expect(find.text('Upload'), findsNothing); // one Upload button on an empty drive
    });

    testWidgets('search with no results', (tester) async {
      await pumpDrive(
        tester,
        st(files: [file('report.pdf', '/', 'application/pdf')], search: 'inv', savedAt: DateTime(2026)),
      );
      expect(find.text('No files named “inv” in Home'), findsOneWidget);
      expect(find.textContaining('Search looks at file names'), findsOneWidget);
      expect(find.text('Clear search'), findsOneWidget);
      expect(find.text('Nothing stored yet'), findsNothing);
    });

    testWidgets('category filter empty', (tester) async {
      await pumpDrive(
        tester,
        st(files: [file('report.pdf', '/', 'application/pdf')], category: 'Videos', savedAt: DateTime(2026)),
      );
      expect(find.text('No videos in Home'), findsOneWidget);
      expect(find.text('Show all files'), findsOneWidget);
    });

    testWidgets('folder empty', (tester) async {
      await pumpDrive(
        tester,
        st(files: [file('.folder_placeholder', '/Invoices', 'text/plain')], path: '/Invoices', savedAt: DateTime(2026)),
      );
      expect(find.text('Invoices is empty'), findsOneWidget);
      expect(find.text('Upload here'), findsOneWidget);
    });

    testWidgets('locked list offers the recovery words', (tester) async {
      await pumpDrive(tester, st(problem: DriveReadException(DriveReadProblem.locked).userMessage));
      expect(find.text('Keepcrate cannot open this file list'), findsOneWidget);
      expect(find.textContaining('If a different passcode locked it, your recovery words open it.'), findsOneWidget);
      expect(find.text('Enter recovery words'), findsOneWidget);
      expect(find.text('Nothing stored yet'), findsNothing);
      // Nothing else is offered on a locked list.
      expect(find.byType(TextField), findsNothing);
      expect(find.text('New folder'), findsNothing);
      expect(find.text('Upload'), findsNothing);
      expect(find.text('Images'), findsNothing);
      expect(find.byTooltip('Lock now'), findsOneWidget);
    });

    testWidgets('a changed list: causes, last trusted list read-only, Retry and help', (tester) async {
      await pumpDrive(
        tester,
        st(
          files: [file('report.pdf', '/', 'application/pdf'), file('a.jpg', '/Photos', 'image/jpeg')],
          problem: DriveReadException(DriveReadProblem.tampered).userMessage,
          savedAt: DateTime(2026, 12, 10, 14, 2),
        ),
      );
      expect(find.text('The file list in Telegram changed'), findsOneWidget);
      expect(find.textContaining('a person who has your bot token'), findsOneWidget);
      expect(find.text('Last list this device trusted, from 10 Dec, 14:02'), findsOneWidget);
      expect(find.text('report.pdf'), findsOneWidget);
      expect(find.text('Photos/a.jpg'), findsOneWidget);
      // Read-only: no menus, uploads, folders or recovery words.
      expect(find.byIcon(Icons.more_vert_rounded), findsNothing);
      expect(find.text('Upload'), findsNothing);
      expect(find.text('New folder'), findsNothing);
      expect(find.text('Enter recovery words'), findsNothing);
      expect(find.text('Retry'), findsOneWidget);
      await _tap(tester, find.text('What can I do?'));
      expect(find.textContaining('/revoke'), findsOneWidget);
    });

    testWidgets('offline: upload and new folder are off and say why', (tester) async {
      await pumpDrive(
        tester,
        st(
          files: [file('report.pdf', '/', 'application/pdf')],
          problem: DriveReadException(DriveReadProblem.network).userMessage,
          savedAt: DateTime(2026),
        ),
      );
      expect(find.text('Upload (offline)'), findsOneWidget);
      expect(find.text('New folder (offline)'), findsOneWidget);
      expect(find.text('report.pdf'), findsOneWidget);
    });

    testWidgets('file menu has no stream link', (tester) async {
      await pumpDrive(tester, st(files: [file('song.mp3', '/', 'audio/mpeg')], savedAt: DateTime(2026)));
      await _tap(tester, find.byIcon(Icons.more_vert_rounded));
      expect(find.text('Download'), findsOneWidget);
      expect(find.text('Open'), findsOneWidget);
      expect(find.text('Copy Stream URL'), findsNothing);
    });

    testWidgets('a failed read is not shown as empty', (tester) async {
      await pumpDrive(tester, st(problem: DriveReadException(DriveReadProblem.network).userMessage));
      expect(find.text('Keepcrate cannot show your files now'), findsOneWidget);
      expect(find.text('Enter recovery words'), findsNothing);
    });

    testWidgets('recovery banner cannot be dismissed', (tester) async {
      await _pump(
        tester,
        const DashboardScreen(),
        FakeAuth(),
        view: const AuthView(status: AuthStatus.authenticated, recoveryNotSaved: true),
        extra: [
          metadataCacheProvider.overrideWithValue(_EmptyCache()),
          dashboardProvider.overrideWith((ref) => _FixedDashboard(ref, st(savedAt: DateTime(2026)))),
        ],
      );
      expect(find.text('Recovery words not checked'), findsOneWidget);
      expect(find.text('Check recovery words'), findsOneWidget);
      expect(find.byTooltip('Dismiss'), findsNothing);
      expect(find.textContaining('·'), findsNothing);
    });
  });

  testWidgets('Settings: words are marked saved only after the two-word check', (tester) async {
    final fake = FakeAuth();
    await _pump(
      tester,
      const SettingsScreen(),
      fake,
      view: const AuthView(status: AuthStatus.authenticated, recoveryNotSaved: true),
      extra: [keyVaultProvider.overrideWithValue(_MemoryVault())],
    );
    await _tap(tester, find.text('Show recovery words'));
    await tester.enterText(find.widgetWithText(TextField, 'Passcode'), '123456');
    await _tap(tester, find.text('Show words'));
    expect(find.text('Your recovery words'), findsOneWidget);
    expect(find.text('I wrote these down'), findsNothing);
    ElevatedButton confirm() => tester.widget<ElevatedButton>(find.widgetWithText(ElevatedButton, 'Check words'));
    expect(confirm().onPressed, isNull);
    for (var i = 0; i < 2; i++) {
      final f = find.byKey(Key('settings-check-$i'));
      final n = int.parse(tester.widget<TextField>(f).decoration!.labelText!.replaceFirst('Word ', ''));
      await tester.ensureVisible(f);
      await tester.enterText(f, i == 1 ? 'zzz' : _words[n - 1]);
    }
    await tester.pump();
    await _tap(tester, find.text('Check words'));
    expect(fake.calls, isNot(contains('markRecoverySaved')));
    expect(find.textContaining('does not match'), findsOneWidget);
    final f = find.byKey(const Key('settings-check-1'));
    final n = int.parse(tester.widget<TextField>(f).decoration!.labelText!.replaceFirst('Word ', ''));
    await tester.enterText(f, _words[n - 1]);
    await tester.pump();
    await _tap(tester, find.text('Check words'));
    expect(fake.calls, contains('markRecoverySaved'));
  });

  group('PDF viewer leaves no plaintext behind', () {
    test('only the old temp_*.pdf names match', () {
      expect(isLeftoverPdfTemp('temp_abc123.pdf'), isTrue);
      expect(isLeftoverPdfTemp('report.pdf'), isFalse);
      expect(isLeftoverPdfTemp('temp_abc.pdf.part'), isFalse);
      expect(isLeftoverPdfTemp('mytemp_x.pdf'), isFalse);
    });
    test('leftovers are deleted, other files kept', () async {
      final dir = await Directory.systemTemp.createTemp('kc_pdf_');
      addTearDown(() => dir.delete(recursive: true));
      await File('${dir.path}/temp_1.pdf').writeAsString('x');
      await File('${dir.path}/temp_2.pdf').writeAsString('x');
      await File('${dir.path}/keep.pdf').writeAsString('x');
      expect(await cleanupLeftoverPdfTemps(dir: dir), 2);
      final left = dir.listSync().map((e) => e.uri.pathSegments.last).toList();
      expect(left, ['keep.pdf']);
    });
  });

  group('phone fixes (real phone, 2026-12-11)', () {

    test('a chat id is a number or @name; invite links and hashes are refused', () {
      for (final bad in [
        'https://t.me/+AbCdEf123_xyz',
        't.me/+AbCdEf123',
        'https://t.me/joinchat/AbCdEf123',
        '+AbCdEf123',
        'AbCdEf123xyz',
        'abc',
      ]) {
        expect(OnboardingFlow.chatIdProblem(bad), OnboardingFlow.chatIdHelp, reason: bad);
      }
      for (final good in ['-1001234567890', '123456789', ' -1001234567890 ', '@my_files_channel']) {
        expect(OnboardingFlow.chatIdProblem(good), isNull, reason: good);
      }
      // The help says what a chat id looks like and what works instead.
      expect(OnboardingFlow.chatIdHelp, contains('-100'));
      expect(OnboardingFlow.chatIdHelp, contains('Post a message in the channel, then tap Check again.'));
    });

    testWidgets('a pasted invite link is never sent as a chat id', (tester) async {
      final fake = FakeAuth();
      await _pump(tester, const OnboardingScreen(), fake);
      await _toChatStep(tester);
      await _tap(tester, find.text('Enter chat id manually'));
      // The keyboard is up while typing (600 physical px = 300 logical).
      tester.view.viewInsets = const FakeViewPadding(bottom: 600);
      addTearDown(tester.view.resetViewInsets);
      await tester.pumpAndSettle();
      await _type(tester, 'Chat id', 'https://t.me/+AbCdEf123_xyz');
      await tester.tap(find.text('Use this chat'));
      await tester.pumpAndSettle();
      expect(fake.calls, isNot(contains('checkChat')));
      final help = find.textContaining('Post a message in the channel, then tap Check again.');
      expect(help, findsOneWidget);
      // The message is on screen, above the bar, not scrolled away under it.
      final helpRect = tester.getRect(help);
      expect(helpRect.top, greaterThanOrEqualTo(0));
      expect(helpRect.bottom, lessThanOrEqualTo(tester.getRect(find.byKey(const Key('chat-bottom-bar'))).top));
      expect(find.text('Step 2 of 5'), findsOneWidget);

      // A real chat id goes through.
      await _type(tester, 'Chat id', '-1001234567890');
      await _tap(tester, find.text('Use this chat'));
      expect(fake.checkedChatId, '-1001234567890');
    });

    for (final chats in [
      const <ChatCandidate>[],
      const [ChatCandidate(id: '-1001', title: 'My Files', type: 'channel')],
    ]) {
      testWidgets('"Enter chat id manually" scrolls fully clear of the bottom bar at 360x780 (${chats.length} chats)',
          (tester) async {
        final fake = FakeAuth()..chats = chats;
        await _pump(tester, const OnboardingScreen(), fake);
        tester.view.physicalSize = const Size(720, 1560); // 360 x 780 logical at 2x
        await tester.pumpAndSettle();
        await _toChatStep(tester);
        final link = find.text('Enter chat id manually');
        final bar = find.byKey(const Key('chat-bottom-bar'));
        // Scrolled to the very end, the link sits wholly above the bar.
        await tester.drag(find.byType(Scrollable).first, const Offset(0, -3000));
        await tester.pumpAndSettle();
        final linkRect = tester.getRect(find.ancestor(of: link, matching: find.byType(TextButton)));
        final barRect = tester.getRect(bar);
        expect(linkRect.bottom, lessThanOrEqualTo(barRect.top), reason: 'link $linkRect, bar $barRect');
        expect(linkRect.top, greaterThanOrEqualTo(0));
        // And a tap there opens the field.
        await tester.tap(link);
        await tester.pumpAndSettle();
        expect(find.widgetWithText(TextField, 'Chat id'), findsOneWidget);
      });
    }

    testWidgets('one-tap channel link with the real bot name', (tester) async {
      final fake = FakeAuth()
        ..chats = const []
        ..username = 'myfiles_2026_bot';
      final c = await _pump(tester, const OnboardingScreen(), fake);
      await _toChatStep(tester);
      expect(find.text('Bot connected: @myfiles_2026_bot'), findsOneWidget);
      final button = find.widgetWithText(ElevatedButton, 'Add the bot to a new channel');
      expect(button, findsOneWidget);
      await _tap(tester, button);
      expect((c.read(linkOpenerProvider) as _NoLinks).opened, [
        'https://t.me/myfiles_2026_bot?startchannel&admin=post_messages+edit_messages+delete_messages+pin_messages',
      ]);
    });

    testWidgets('no bot name from Telegram: plain "Bot connected.", no link, no @', (tester) async {
      final fake = FakeAuth()..chats = const [];
      await _pump(tester, const OnboardingScreen(), fake);
      await _toChatStep(tester);
      expect(find.text('Bot connected.'), findsOneWidget);
      expect(find.textContaining('@'), findsNothing);
      expect(find.text('Add the bot to a new channel'), findsNothing);
      expect(find.text('In Telegram, make a new private channel.'), findsOneWidget);
    });
  });

  group('round 6: setup automation (A1, A3, A4, A6, A7)', () {
    const channelA = ChatCandidate(id: '-1001', title: 'My Files', type: 'channel');
    const channelB = ChatCandidate(id: '-1002', title: 'Other', type: 'channel');
    const botChat = ChatCandidate(id: '555', title: 'My bot', type: 'private');

    void lifecycle(WidgetTester tester, List<AppLifecycleState> states) {
      for (final st in states) {
        tester.binding.handleAppLifecycleStateChanged(st);
      }
    }

    void toBackground(WidgetTester tester) => lifecycle(tester, [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
    ]);

    void toForeground(WidgetTester tester) => lifecycle(tester, [
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]);

    /// Telegram is left and the user comes back.
    Future<void> leaveAndReturn(WidgetTester tester) async {
      toBackground(tester);
      await tester.pump();
      toForeground(tester);
      await tester.pumpAndSettle();
    }

    Future<void> toBotStep(WidgetTester tester, FakeAuth fake) async {
      await _pump(tester, const OnboardingScreen(), fake);
      await _tap(tester, find.text('Make a new drive'));
    }

    Future<void> toCheckStep(WidgetTester tester, FakeAuth fake) async {
      await _pump(tester, const OnboardingScreen(), fake);
      await _toChatStep(tester);
      await _tap(tester, find.text('Use this chat'));
      await _fillPasscode(tester);
      await _tap(tester, find.text('Create drive'));
      await _tap(tester, find.text('I wrote these down somewhere safe'));
      await _fillCheck(tester);
      await _tap(tester, find.text('Check my drive'));
    }

    group('A1 paste on return', () {
      testWidgets('the copied token becomes the main button; it is read only on the tap', (tester) async {
        final reads = <String>[];
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
          reads.add(call.method);
          if (call.method == 'Clipboard.hasStrings') return {'value': true};
          if (call.method == 'Clipboard.getData') return {'text': 'Done! Use this token:\n$_token\nKeep it safe.'};
          return null;
        });
        addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
        final fake = FakeAuth()..username = 'kc_files_bot';
        await toBotStep(tester, fake);
        expect(find.text('Paste the copied token'), findsNothing);

        await leaveAndReturn(tester);
        expect(find.text('Paste the copied token'), findsOneWidget);
        expect(reads, contains('Clipboard.hasStrings'));
        expect(reads, isNot(contains('Clipboard.getData')), reason: 'the text is not read until the tap');
        expect(
          tester.widget<ElevatedButton>(find.widgetWithText(ElevatedButton, 'Paste the copied token')).onPressed,
          isNotNull,
        );

        await _tap(tester, find.text('Paste the copied token'));
        expect(reads, contains('Clipboard.getData'));
        // The check passed, so the next step opens by itself and says so.
        expect(find.text('Step 2 of 5'), findsOneWidget);
        expect(find.text('Bot connected: @kc_files_bot'), findsOneWidget);
      });

      testWidgets('no main paste button when the clipboard is empty or the field has text', (tester) async {
        var has = false;
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'Clipboard.hasStrings') return {'value': has};
          return null;
        });
        addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
        await toBotStep(tester, FakeAuth());
        await leaveAndReturn(tester);
        expect(find.text('Paste the copied token'), findsNothing);
        expect(find.text('Paste token'), findsOneWidget);

        has = true;
        await _type(tester, 'Bot token', '1234');
        await leaveAndReturn(tester);
        expect(find.text('Paste the copied token'), findsNothing, reason: 'the field is not empty');
      });
    });

    group('A3/A4 live detection', () {
      testWidgets('a new channel, the only one, is picked and opened after 2 s; the search says so', (tester) async {
        final fake = FakeAuth()..chats = const [];
        await _pump(tester, const OnboardingScreen(), fake);
        await _toChatStep(tester);
        expect(find.text('Keepcrate looks for your channel now.'), findsOneWidget);
        expect(fake.waitCount, 1);
        expect(fake.lastWait, const Duration(seconds: 20));

        fake.pushChats(const [channelA]);
        await tester.pump();
        await tester.pump();
        expect(find.text('Found: My Files'), findsOneWidget);
        expect(find.text('Keepcrate uses this channel in 2 seconds.'), findsOneWidget);
        expect(find.text('Cancel'), findsOneWidget);
        await tester.pump(const Duration(seconds: 1));
        expect(fake.checkedChatId, isNull, reason: 'not before 2 s');
        await tester.pump(const Duration(seconds: 1, milliseconds: 100));
        await tester.pumpAndSettle();
        expect(fake.checkedChatId, '-1001');
        expect(find.text('Step 3 of 5'), findsOneWidget);
      });

      testWidgets('Cancel keeps the channel selected and does not advance', (tester) async {
        final fake = FakeAuth()..chats = const [];
        await _pump(tester, const OnboardingScreen(), fake);
        await _toChatStep(tester);
        fake.pushChats(const [channelA]);
        await tester.pump();
        await tester.pump();
        await tester.tap(find.text('Cancel'));
        await tester.pump(const Duration(seconds: 5));
        expect(find.text('Keepcrate uses this channel in 2 seconds.'), findsNothing);
        expect(fake.checkedChatId, isNull);
        expect(find.text('Step 2 of 5'), findsOneWidget);
        expect(find.text('Found: My Files'), findsOneWidget);
        expect(tester.widget<ElevatedButton>(find.widgetWithText(ElevatedButton, 'Use this chat')).onPressed, isNotNull);
      });

      testWidgets('several channels, or a pick by the user: no automatic advance', (tester) async {
        final fake = FakeAuth()..chats = const [];
        await _pump(tester, const OnboardingScreen(), fake);
        await _toChatStep(tester);
        fake.pushChats(const [channelA, channelB]);
        await tester.pump();
        await tester.pump();
        await tester.pump(const Duration(seconds: 5));
        expect(find.text('Keepcrate uses this channel in 2 seconds.'), findsNothing);
        expect(fake.checkedChatId, isNull);
        await tester.pumpWidget(const SizedBox());
        // The bot chat was picked by the user; a new channel then appears.
        const otherChat = ChatCandidate(id: '556', title: 'Other bot', type: 'private');
        final fake2 = FakeAuth()..chats = const [botChat, otherChat];
        await _pump(tester, const OnboardingScreen(), fake2);
        await _toChatStep(tester);
        await _tap(tester, find.text('My bot'));
        fake2.pushChats(const [botChat, otherChat, channelA]);
        await tester.pump();
        await tester.pump();
        await tester.pump(const Duration(seconds: 5));
        expect(find.text('Keepcrate uses this channel in 2 seconds.'), findsNothing);
        expect(fake2.checkedChatId, isNull);
        expect(find.text('Found: My Files'), findsOneWidget);
      });

      testWidgets('after 60 s with nothing: post a message; found: the hint goes', (tester) async {
        final fake = FakeAuth()..chats = const [];
        await _pump(tester, const OnboardingScreen(), fake);
        await _toChatStep(tester);
        const hint = 'Post any message in the channel. Keepcrate then finds it.';
        await tester.pump(const Duration(seconds: 59));
        expect(find.text(hint), findsNothing);
        await tester.pump(const Duration(seconds: 2));
        expect(find.text(hint), findsOneWidget);
        fake.pushChats(const [channelA, channelB]);
        await tester.pump();
        await tester.pump();
        expect(find.text(hint), findsNothing);
      });

      testWidgets('stops on Back, in the background, and after 5 minutes; Check again starts it again', (tester) async {
        final fake = FakeAuth()..chats = const [];
        await _pump(tester, const OnboardingScreen(), fake);
        await _toChatStep(tester);
        expect(fake.waitCount, 1);

        // Background: no new poll, even when the open one is answered.
        toBackground(tester);
        await tester.pump();
        fake.pushChats(const []);
        await tester.pump(const Duration(seconds: 30));
        expect(fake.waitCount, 1);
        toForeground(tester);
        await tester.pumpAndSettle();
        expect(fake.waitCount, greaterThan(1), reason: 'back in the foreground: the search runs again');

        // 5 minutes with nothing: stop, say so, keep the manual button.
        await tester.pump(const Duration(minutes: 5, seconds: 1));
        expect(find.text('Keepcrate stopped the search. Tap Check again.'), findsOneWidget);
        final stopped = fake.waitCount;
        await tester.pump(const Duration(minutes: 1));
        expect(fake.waitCount, stopped);
        await _tap(tester, find.text('Check again'));
        expect(find.text('Keepcrate stopped the search. Tap Check again.'), findsNothing);
        expect(fake.waitCount, greaterThan(stopped));

        // Leaving the step stops it.
        await _tap(tester, find.byTooltip('Back'));
        final left = fake.waitCount;
        fake.pushChats(const []);
        await tester.pump(const Duration(seconds: 30));
        expect(fake.waitCount, left);
      });

      testWidgets('errors back off 5 s, 15 s, 30 s and show plainly; no busy loop', (tester) async {
        final fake = FakeAuth()
          ..chats = const []
          ..waitError = AuthFailure('Keepcrate could not connect to Telegram. Keepcrate did not change anything.');
        await _pump(tester, const OnboardingScreen(), fake);
        await _toChatStep(tester);
        expect(find.textContaining('Keepcrate could not connect to Telegram.'), findsOneWidget);
        expect(find.text('Keepcrate tries again in 5 seconds.'), findsOneWidget);
        expect(fake.waitCount, 1);
        // Polls at 0 s, 5 s, 20 s, 50 s, 80 s: waits of 5, 15, 30, 30 seconds.
        await tester.pump(const Duration(seconds: 4)); // 4 s
        expect(fake.waitCount, 1);
        await tester.pump(const Duration(seconds: 2)); // 6 s
        expect(fake.waitCount, 2);
        expect(find.text('Keepcrate tries again in 15 seconds.'), findsOneWidget);
        await tester.pump(const Duration(seconds: 13)); // 19 s
        expect(fake.waitCount, 2);
        await tester.pump(const Duration(seconds: 2)); // 21 s
        expect(fake.waitCount, 3);
        expect(find.text('Keepcrate tries again in 30 seconds.'), findsOneWidget);
        await tester.pump(const Duration(seconds: 28)); // 49 s
        expect(fake.waitCount, 3);
        await tester.pump(const Duration(seconds: 2)); // 51 s
        expect(fake.waitCount, 4);
        // The delay stays at 30 s.
        await tester.pump(const Duration(seconds: 30)); // 81 s
        expect(fake.waitCount, 5);
        expect(find.text('Keepcrate tries again in 30 seconds.'), findsOneWidget);

        // Telegram answers again: the error goes.
        fake.waitError = null;
        await tester.pump(const Duration(seconds: 30)); // 111 s
        expect(fake.waitCount, 6);
        fake.pushChats(const []);
        await tester.pump();
        await tester.pump();
        expect(find.textContaining('Keepcrate tries again'), findsNothing);
      });
    });

    group('A6 check my drive', () {
      testWidgets('runs by itself before the drive is saved; four steps with words and icons', (tester) async {
        final fake = FakeAuth()..selfTestGate = Completer<void>();
        await toCheckStep(tester, fake);
        expect(find.text('Step 5 of 5'), findsOneWidget);
        expect(find.text('Check my drive'), findsWidgets);
        expect(fake.selfTestRuns, 1);
        expect(fake.calls, isNot(contains('finishSetup')));
        // While it runs: the steps, no way out yet.
        expect(find.text('Wait. The check takes a few seconds.'), findsOneWidget);
        expect(find.text('Open my drive'), findsNothing);
        expect(find.byIcon(Icons.hourglass_empty), findsOneWidget);
        expect(find.byIcon(Icons.check), findsNWidgets(3));
        for (final label in [
          'Upload test file: done',
          'Download test file: done',
          'Compare the two files: done',
          'Delete test file: in progress',
        ]) {
          expect(find.text(label), findsOneWidget, reason: label);
        }
        fake.selfTestGate!.complete();
        await tester.pumpAndSettle();
        expect(find.text('Delete test file: done'), findsOneWidget);
        expect(find.textContaining('The check passed'), findsOneWidget);
        expect(find.text('Open my drive anyway'), findsNothing);
        await _tap(tester, find.text('Open my drive'));
        expect(fake.calls, containsAllInOrder(['runSelfTest', 'finishSetup', 'clearSetupProgress']));
      });

      testWidgets('a failure says what does not work; Try again, or open the drive anyway', (tester) async {
        final fake = FakeAuth()
          ..selfTest = const SelfTestResult(
            ok: false,
            failedAt: SelfTestStep.download,
            message: 'Keepcrate cannot download the test file from Telegram. Try again in one minute.',
            leftTestFile: true,
          );
        await toCheckStep(tester, fake);
        expect(find.text('Upload test file: done'), findsOneWidget);
        expect(find.text('Download test file: failed'), findsOneWidget);
        expect(find.text('Compare the two files: not started'), findsOneWidget);
        expect(find.byIcon(Icons.close), findsWidgets);
        expect(find.textContaining('cannot download the test file'), findsOneWidget);
        expect(find.textContaining('The test file is still in your drive.'), findsOneWidget);
        expect(find.text('If you open the drive anyway, uploads or downloads can fail.'), findsOneWidget);
        expect(find.text('Open my drive'), findsNothing);
        expect(fake.calls, isNot(contains('finishSetup')));

        // "Open my drive anyway" saves the drive and leaves the check.
        await _tap(tester, find.text('Open my drive anyway'));
        expect(fake.calls, containsAllInOrder(['runSelfTest', 'finishSetup', 'clearSetupProgress']));
      });

      testWidgets('Try again runs the check again and can pass', (tester) async {
        final fake = FakeAuth()
          ..selfTest = const SelfTestResult(
            ok: false,
            failedAt: SelfTestStep.upload,
            message: 'Telegram did not accept the test file. The bot cannot post in this chat. '
                'Give the bot the right to post messages, then try again.',
          );
        await toCheckStep(tester, fake);
        expect(find.text('Upload test file: failed'), findsOneWidget);
        expect(find.text('Delete test file: not started'), findsOneWidget);
        fake.selfTest = const SelfTestResult(ok: true);
        await _tap(tester, find.text('Try again'));
        expect(fake.selfTestRuns, 2);
        expect(find.text('Open my drive'), findsOneWidget);
        expect(find.text('Open my drive anyway'), findsNothing);
        expect(fake.calls, isNot(contains('finishSetup')));
      });

      testWidgets('after a restore the drive is held on this screen until Open my drive', (tester) async {
        final fake = FakeAuth()..kind = DriveKind.v2;
        final c = await _pump(tester, const OnboardingScreen(), fake);
        await _tap(tester, find.text('Open my drive'));
        await _type(tester, 'Bot token', _token);
        await _tap(tester, find.text('Check token'));
        await _tap(tester, find.text('Use this chat'));
        await _type(tester, '24 recovery words', _words.join(' '));
        await _tap(tester, find.text('Check words'));
        await _fillPasscode(tester);
        expect(c.read(setupCheckPendingProvider), isFalse);
        await _tap(tester, find.text('Restore drive'));
        expect(find.text('Step 5 of 5'), findsOneWidget);
        expect(c.read(setupCheckPendingProvider), isTrue, reason: 'the router must not leave this screen');
        expect(fake.calls, contains('runSelfTest'));
        expect(fake.calls, isNot(contains('finishSetup')), reason: 'a restored drive is already saved');
        await _tap(tester, find.text('Open my drive').last);
        expect(c.read(setupCheckPendingProvider), isFalse);
        expect(fake.calls, isNot(contains('finishSetup')));
        expect(fake.calls, contains('clearSetupProgress'));
      });

      testWidgets('a failed restore does not hold the router', (tester) async {
        final fake = FakeAuth()
          ..kind = DriveKind.v2
          ..restoreFailMessage = 'These recovery words do not open this drive. Keepcrate did not change anything.';
        final c = await _pump(tester, const OnboardingScreen(), fake);
        await _tap(tester, find.text('Open my drive'));
        await _type(tester, 'Bot token', _token);
        await _tap(tester, find.text('Check token'));
        await _tap(tester, find.text('Use this chat'));
        await _type(tester, '24 recovery words', _words.join(' '));
        await _tap(tester, find.text('Check words'));
        await _fillPasscode(tester);
        await _tap(tester, find.text('Restore drive'));
        expect(c.read(setupCheckPendingProvider), isFalse);
        expect(find.text('Step 5 of 5'), findsNothing);
      });

      test('the router sees "not signed in" only while the check is held', () {
        expect(maskSetupStatus(AuthStatus.authenticated, checkPending: true), AuthStatus.unauthenticated);
        expect(maskSetupStatus(AuthStatus.authenticated, checkPending: false), AuthStatus.authenticated);
        expect(maskSetupStatus(AuthStatus.requiresPin, checkPending: true), AuthStatus.requiresPin);
        expect(authRedirect(maskSetupStatus(AuthStatus.authenticated, checkPending: true), '/onboarding'), isNull);
      });
    });

    group('A7 resume', () {
      SetupProgress saved(String step, {String? chat, String intent = 'newDrive'}) =>
          SetupProgress(step: step, intent: intent, chatId: chat, savedAt: DateTime.now());

      test('where to resume: never the recovery words, never without a token or a chat', () {
        ResumePlan? plan(String step, {String? chat, bool token = true, bool legacy = false}) =>
            OnboardingFlow.planResume(saved(step, chat: chat), hasToken: token, legacyInstall: legacy);
        expect(plan('passcode', chat: '-1')!.step, OnboardingStep.passcode);
        expect(plan('chat')!.step, OnboardingStep.chat);
        // The words are not stored: a created-but-unfinished drive restarts at the passcode.
        expect(plan('words', chat: '-1')!.step, OnboardingStep.passcode);
        // A restore resumes at the words entry, not at the passcode after it.
        expect(plan('restorePasscode', chat: '-1')!.step, OnboardingStep.restoreWords);
        expect(plan('restoreWords', chat: '-1')!.step, OnboardingStep.restoreWords);
        expect(plan('legacy', chat: '-1')!.step, OnboardingStep.legacy);
        // Token gone: the bot step. No chat: the chat step.
        expect(plan('passcode', chat: '-1', token: false)!.step, OnboardingStep.bot);
        expect(plan('chat', token: false)!.step, OnboardingStep.bot);
        expect(plan('passcode')!.step, OnboardingStep.chat);
        // The old app's setup on this device needs no token.
        final l = plan('legacy', token: false, legacy: true)!;
        expect(l.step, OnboardingStep.legacy);
        expect(l.thisDevice, isTrue);
        // Nothing to resume.
        expect(plan('welcome'), isNull);
        expect(plan('check'), isNull);
        expect(plan('nonsense'), isNull);
        expect(OnboardingFlow.planResume(saved('chat', intent: 'existingDrive'), hasToken: true, legacyInstall: false)!.intent,
            OnboardingIntent.existingDrive);
      });

      testWidgets('progress is saved after each step; the words step is never saved', (tester) async {
        final fake = FakeAuth();
        await _pump(tester, const OnboardingScreen(), fake);
        await _toChatStep(tester);
        await _tap(tester, find.text('Use this chat'));
        await _fillPasscode(tester);
        await _tap(tester, find.text('Create drive'));
        expect(find.text('Step 4 of 5'), findsOneWidget);
        expect(fake.savedProgress.map((p) => p.step), ['bot', 'chat', 'passcode']);
        expect(fake.savedProgress.last.chatId, '-1001');
        expect(fake.savedProgress.last.intent, 'newDrive');
        expect(fake.pendingToken, _token, reason: 'the token goes through saveSetupProgress, not into the record');
        expect(fake.savedProgress.map((p) => p.toJson().toString()).join(), isNot(contains(_token)));
      });

      testWidgets('reopening resumes at the saved step with a line and Start over', (tester) async {
        final fake = FakeAuth()
          ..progress = saved('passcode', chat: '-1001')
          ..pendingToken = _token;
        await _pump(tester, const OnboardingScreen(), fake);
        expect(find.text('Choose a passcode'), findsOneWidget);
        expect(find.text('Step 3 of 5'), findsOneWidget);
        expect(find.text('Keepcrate continued your setup.'), findsOneWidget);
        expect(find.text('Start over'), findsOneWidget);
        expect(find.text('Make a new drive'), findsNothing);

        // The saved token and chat are used.
        await _fillPasscode(tester);
        await _tap(tester, find.text('Create drive'));
        expect(fake.calls, contains('createDrive'));
        expect(find.text('Keepcrate continued your setup.'), findsNothing, reason: 'only on the resumed step');
      });

      testWidgets('Start over clears the saved setup and shows the welcome screen', (tester) async {
        final fake = FakeAuth()
          ..progress = saved('passcode', chat: '-1001')
          ..pendingToken = _token;
        await _pump(tester, const OnboardingScreen(), fake);
        await _tap(tester, find.text('Start over'));
        expect(fake.calls, contains('clearSetupProgress'));
        expect(fake.progress, isNull);
        expect(fake.pendingToken, isNull);
        expect(find.text('Make a new drive'), findsOneWidget);
        expect(find.text('Keepcrate continued your setup.'), findsNothing);
        expect(find.byTooltip('Back'), findsNothing);
      });

      testWidgets('a saved chat step resumes on the chat step and searches again', (tester) async {
        final fake = FakeAuth()
          ..username = 'kc_files_bot'
          ..progress = saved('chat')
          ..pendingToken = _token;
        await _pump(tester, const OnboardingScreen(), fake);
        expect(find.text('Where files live'), findsOneWidget);
        expect(find.text('Keepcrate continued your setup.'), findsOneWidget);
        expect(fake.calls, contains('findChats'));
        expect(fake.waitCount, 1);
        expect(find.text('Bot connected: @kc_files_bot'), findsOneWidget);
      });

      testWidgets('a saved step that needs a lost token goes to the bot step; a saved words step to the passcode',
          (tester) async {
        final lost = FakeAuth()..progress = saved('passcode', chat: '-1001');
        await _pump(tester, const OnboardingScreen(), lost);
        expect(find.text('Get a bot'), findsOneWidget);
        await tester.pumpWidget(const SizedBox());

        final words = FakeAuth()
          ..progress = saved('words', chat: '-1001')
          ..pendingToken = _token;
        await _pump(tester, const OnboardingScreen(), words);
        expect(find.text('Choose a passcode'), findsOneWidget);
        expect(find.text('Save your recovery words'), findsNothing);
      });

      testWidgets('nothing saved: the welcome screen, as before', (tester) async {
        await _pump(tester, const OnboardingScreen(), FakeAuth());
        expect(find.text('Make a new drive'), findsOneWidget);
        expect(find.text('Keepcrate continued your setup.'), findsNothing);
      });
    });
  });

  group('round 7: visual pass', () {
    Widget themed(KeepcrateTheme t, Widget child) => MaterialApp(
      theme: AppTheme.build(t),
      home: Scaffold(
        body: SingleChildScrollView(child: SizedBox(width: 360, child: child)),
      ),
    );

    testWidgets('every picture renders in all six themes at 360 px, without overflow', (tester) async {
      tester.view.devicePixelRatio = 2;
      tester.view.physicalSize = const Size(720, 1560);
      addTearDown(tester.view.reset);
      expect(AppTheme.themes.length, 6);
      for (final theme in AppTheme.themes) {
        for (final art in StepArt.values) {
          await tester.pumpWidget(
            themed(
              theme,
              Column(
                children: [
                  StepHeader(step: 2, title: 'Title', art: art, stamped: art == StepArt.check),
                  const Text('Body'),
                ],
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull, reason: '${theme.id} ${art.name}');
          final pic = tester.getSize(find.byType(StepIllustration));
          expect(pic.width, 360, reason: '${theme.id} ${art.name}');
          expect(pic.height, inInclusiveRange(110, 200), reason: '${theme.id} ${art.name}');
          // The picture is decoration: nothing in it is read out.
          expect(find.descendant(of: find.byType(StepIllustration), matching: find.byType(ExcludeSemantics)), findsOneWidget);
        }
      }
    });

    testWidgets('the progress row: done, current and next differ by fill and size, and the text says the step', (tester) async {
      await tester.pumpWidget(themed(AppTheme.themes.first, const StepHeader(step: 3, title: 'T')));
      await tester.pumpAndSettle();
      for (final k in ['progress-1-done', 'progress-2-done', 'progress-3-current', 'progress-4-next', 'progress-5-next']) {
        expect(find.byKey(Key(k)), findsOneWidget, reason: k);
      }
      final done = tester.getSize(find.byKey(const Key('progress-1-done')));
      final current = tester.getSize(find.byKey(const Key('progress-3-current')));
      final next = tester.getSize(find.byKey(const Key('progress-4-next')));
      expect(current.height, greaterThan(done.height));
      expect(next.height, done.height);
      BoxDecoration deco(String k) => (tester.widget<Container>(find.byKey(Key(k))).decoration! as BoxDecoration);
      expect(deco('progress-1-done').color, isNot(deco('progress-3-current').color));
      expect(deco('progress-3-current').color, isNot(deco('progress-4-next').color));
      expect(find.text('Step 3 of 5'), findsOneWidget);
    });

    testWidgets('steps 1 to 5 of setup show the row; welcome and restore-only do not', (tester) async {
      final fake = FakeAuth()..username = 'kc_bot';
      await _pump(tester, const OnboardingScreen(), fake);
      expect(find.byType(StepProgress), findsNothing);
      expect(find.byType(StepIllustration), findsOneWidget); // the open crate
      await _toChatStep(tester);
      expect(find.byKey(const Key('progress-2-current')), findsOneWidget);
      expect(find.byKey(const Key('progress-1-done')), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await _pump(tester, const OnboardingScreen(restoreOnly: true), FakeAuth(), view: const AuthView(status: AuthStatus.requiresPin));
      expect(find.byType(StepProgress), findsNothing);
    });

    testWidgets('the main button stays in a sticky bar on every step, inside a 360x780 screen', (tester) async {
      final fake = FakeAuth();
      await _pump(tester, const OnboardingScreen(), fake);
      tester.view.physicalSize = const Size(720, 1560);
      await tester.pumpAndSettle();
      void inBar(String key, String label) {
        final bar = tester.getRect(find.byKey(Key(key)));
        final button = tester.getRect(find.widgetWithText(ElevatedButton, label));
        expect(bar.bottom, lessThanOrEqualTo(780), reason: label);
        expect(button.bottom, lessThanOrEqualTo(bar.bottom), reason: label);
        expect(button.top, greaterThanOrEqualTo(bar.top), reason: label);
      }

      await _tap(tester, find.text('Make a new drive'));
      inBar('step-bottom-bar', 'Check token');
      await _type(tester, 'Bot token', _token);
      await _tap(tester, find.text('Check token'));
      inBar('chat-bottom-bar', 'Use this chat');
      await _tap(tester, find.text('Use this chat'));
      inBar('step-bottom-bar', 'Create drive');
      await _fillPasscode(tester);
      await _tap(tester, find.text('Create drive'));
      inBar('step-bottom-bar', 'Check my drive'); // the 24 words are long; the button is not
      await _tap(tester, find.text('I wrote these down somewhere safe'));
      await _fillCheck(tester);
      await _tap(tester, find.text('Check my drive'));
      inBar('step-bottom-bar', 'Open my drive');
    });

    testWidgets('the done mark draws in 300 ms, once, then the next step opens', (tester) async {
      final fake = FakeAuth()..username = 'kc_bot';
      await _pump(tester, const OnboardingScreen(), fake);
      await _tap(tester, find.text('Make a new drive'));
      await _type(tester, 'Bot token', _token);
      await tester.tap(find.text('Check token'));
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byType(DoneMark), findsOneWidget);
      expect(find.text('Bot connected: @kc_bot'), findsOneWidget);
      expect(find.text('Step 1 of 5'), findsOneWidget, reason: 'still on the bot step while it draws');
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
      expect(find.text('Step 2 of 5'), findsOneWidget);
    });

    testWidgets('reduced motion: no done mark, the next step opens at once, the stamp is drawn at once', (tester) async {
      tester.platformDispatcher.accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
      final fake = FakeAuth()..username = 'kc_bot';
      await _pump(tester, const OnboardingScreen(), fake);
      await _tap(tester, find.text('Make a new drive'));
      await _type(tester, 'Bot token', _token);
      await tester.tap(find.text('Check token'));
      await tester.pump();
      await tester.pump();
      expect(find.byType(DoneMark), findsNothing);
      expect(find.text('Step 2 of 5'), findsOneWidget, reason: 'no waiting for an animation');

      // The stamp: drawn in full on the first frame.
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(themed(AppTheme.themes.first, const AnimatedStepIllustration(StepArt.check, stamped: true)));
      final paint = tester.widget<CustomPaint>(find.descendant(of: find.byType(StepIllustration), matching: find.byType(CustomPaint)));
      expect((paint.painter! as dynamic).stamp, 1.0);
    });

    testWidgets('the stamp draws from 0 to 1 over 300 ms, once, and nothing repeats', (tester) async {
      double stamp() => (tester
              .widget<CustomPaint>(find.descendant(of: find.byType(StepIllustration), matching: find.byType(CustomPaint)))
              .painter! as dynamic)
          .stamp as double;
      Future<void> show(bool stamped) => tester.pumpWidget(
        themed(AppTheme.themes.first, AnimatedStepIllustration(StepArt.check, stamped: stamped)),
      );
      await show(false);
      expect(stamp(), 0);
      await show(true);
      await tester.pump(const Duration(milliseconds: 150));
      expect(stamp(), inExclusiveRange(0, 1));
      await tester.pump(const Duration(milliseconds: 200));
      expect(stamp(), 1);
      // Nothing is scheduled any more: no looping animation.
      expect(tester.binding.hasScheduledFrame, isFalse);
    });
  });
}

class _MemoryVault extends KeyVault {
  @override
  Future<String> getThemeMode() async => 'kraft';
  @override
  Future<void> saveThemeMode(String mode) async {}
}

class _EmptyCache extends MetadataCache {
  @override
  Future<List<TgFile>> loadFiles() async => [];
  @override
  Future<DateTime?> lastSavedAt() async => null;
}

class _FixedDashboard extends DashboardNotifier {
  _FixedDashboard(super.ref, DashboardState s) {
    state = s;
  }
  @override
  Future<void> fetchFiles() async {}
}
