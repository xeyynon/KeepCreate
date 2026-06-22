import 'dart:math';

import 'package:flutter/foundation.dart';

import '../../core/crypto/bip39_english.dart';
import '../../core/crypto/drive_keys.dart';
import '../../core/telegram/v2/setup_tools_api.dart';

/// The screens of setup. "Step N of 5" comes from [OnboardingStep.number];
/// the welcome screen (0) is not counted.
enum OnboardingStep {
  welcome(0),
  bot(1),
  chat(2),
  passcode(3), // new drive: choose a passcode
  legacy(3), // old v1 drive: old PIN + new passcode
  restoreWords(3), // v2 drive: 24 words
  restorePasscode(4), // v2 drive: new passcode, then restore
  words(4), // new or upgraded drive: show and check the 24 words
  check(5); // A6: "Check my drive", after the drive is saved

  const OnboardingStep(this.number);
  final int number;
}

/// What the user said they want on the first screen. The chat decides in the
/// end ([DriveKind]); this only changes the wording.
enum OnboardingIntent { newDrive, existingDrive }

/// Where A7 resumes (decided by [OnboardingFlow.planResume]).
class ResumePlan {
  const ResumePlan(this.step, this.intent, {this.chatId, this.thisDevice = false});
  final OnboardingStep step;
  final OnboardingIntent intent;
  final String? chatId;

  /// The old app's setup on this device: no token or chat is needed.
  final bool thisDevice;
}

/// Local step controller for setup. Holds what the user entered so far; the
/// token and passcodes never leave memory from here (the AuthNotifier saves
/// what it needs).
class OnboardingFlow extends ChangeNotifier {
  OnboardingFlow({OnboardingStep start = OnboardingStep.welcome, this.intent = OnboardingIntent.newDrive})
    : _step = start;

  OnboardingStep _step;
  OnboardingStep get step => _step;
  final List<OnboardingStep> _history = [];

  OnboardingIntent intent;

  /// Upgrading the old app's setup on this device (no token or chat asked).
  bool thisDevice = false;
  String token = '';

  /// The bot's @username from getMe (AuthActions.botUsername), read after the
  /// token check. Null when Telegram did not return it. Never guessed.
  String? botUsername;

  List<ChatCandidate> candidates = const [];
  String? chatId;
  DriveKind? chatKind;

  /// The 24 words to show on the last step (new or upgraded drive).
  List<String>? words;

  /// Normalised words typed on the restore path.
  String restoreWords = '';

  /// Error to show on the restore words step (from restoreDrive).
  String? restoreWordsError;

  bool get canGoBack => _history.isNotEmpty && _step != OnboardingStep.words && _step != OnboardingStep.check;

  void goTo(OnboardingStep next) {
    if (next == _step) return;
    _history.add(_step);
    _step = next;
    notifyListeners();
  }

  /// Back one screen. Returns false when there is nothing to go back to.
  bool back() {
    if (!canGoBack) return false;
    _step = _history.removeLast();
    notifyListeners();
    return true;
  }

  void refresh() => notifyListeners();

  /// A7 "Start over": back to the welcome screen with nothing entered.
  void restart() {
    _history.clear();
    _step = OnboardingStep.welcome;
    intent = OnboardingIntent.newDrive;
    thisDevice = false;
    token = '';
    botUsername = null;
    candidates = const [];
    chatId = null;
    chatKind = null;
    words = null;
    restoreWords = '';
    restoreWordsError = null;
    notifyListeners();
  }

  /// A7: jumps straight to [step] (resume). [before] are the screens Back
  /// returns through, oldest first.
  void resumeAt(OnboardingStep step, {List<OnboardingStep> before = const [OnboardingStep.welcome]}) {
    _history
      ..clear()
      ..addAll(before);
    _step = step;
    notifyListeners();
  }

  /// A7: where to resume, from what setup saved. Null = start at the welcome
  /// screen. Rules:
  /// - The recovery words are never stored, so no step is ever resumed into
  ///   the words step (or the check step), and a restore resumes at the words
  ///   entry, not at the passcode that follows it. A drive that was created
  ///   but not finished has saved nothing (finishSetup saves), so setup
  ///   resumes at the passcode step and makes new words.
  /// - A step that needs the bot token resumes at the bot step when the token
  ///   is gone; one that needs a chat resumes at the chat step when there is
  ///   no chat id.
  static ResumePlan? planResume(SetupProgress p, {required bool hasToken, required bool legacyInstall}) {
    final intent = p.intent == OnboardingIntent.existingDrive.name
        ? OnboardingIntent.existingDrive
        : OnboardingIntent.newDrive;
    var step = OnboardingStep.values.where((s) => s.name == p.step).firstOrNull;
    if (step == null || step == OnboardingStep.welcome || step == OnboardingStep.check) return null;
    if (step == OnboardingStep.words) step = OnboardingStep.passcode;
    if (step == OnboardingStep.restorePasscode) step = OnboardingStep.restoreWords;
    ResumePlan to(OnboardingStep s, {String? chat}) => ResumePlan(s, intent, chatId: chat);
    if (step == OnboardingStep.bot) return to(step);
    if (step == OnboardingStep.legacy && legacyInstall && !hasToken) {
      return ResumePlan(step, intent, thisDevice: true);
    }
    if (!hasToken) return to(OnboardingStep.bot);
    if (step == OnboardingStep.chat) return to(step, chat: p.chatId);
    if (p.chatId == null) return to(OnboardingStep.chat);
    return to(step, chat: p.chatId);
  }

  // --- Pure checks (unit-tested) -------------------------------------------

  static final RegExp tokenPattern = RegExp(r'^\d+:[A-Za-z0-9_-]{30,}$');

  static bool looksLikeToken(String s) => extractToken(s) != null;

  /// Pulls the bot token out of whatever was pasted (found on a real phone,
  /// 2026-12-11: a token selected by hand in Telegram came with a space in
  /// it): the token alone, the whole BotFather message (the token is one
  /// unbroken run there), or a token broken by spaces or line breaks.
  static String? extractToken(String raw) {
    final whole = RegExp(r'(?<![A-Za-z0-9_:-])\d+:[A-Za-z0-9_-]{30,}(?![A-Za-z0-9_-])').firstMatch(raw);
    if (whole != null) return whole.group(0);
    final squeezed = raw.replaceAll(RegExp(r'\s+'), '');
    return tokenPattern.hasMatch(squeezed) ? squeezed : null;
  }

  /// Shown when the typed chat id is an invite link, an invite hash or other
  /// text (found on a real phone, 2026-12-11: an invite link was pasted).
  static const chatIdHelp =
      'That text is not a chat id. A chat id is a number, and for a channel it starts with -100. '
      'Post a message in the channel, then tap Check again.';

  /// Null when [raw] can be sent as a chat id: a number (for example
  /// -1001234567890) or a public @username. Anything else (t.me/+XXXX,
  /// t.me/joinchat/XXXX, a bare invite hash) is never sent.
  static String? chatIdProblem(String raw) {
    final s = raw.trim();
    if (RegExp(r'^-?\d+$').hasMatch(s)) return null;
    if (RegExp(r'^@[A-Za-z][A-Za-z0-9_]{4,31}$').hasMatch(s)) return null;
    return chatIdHelp;
  }

  /// Passcode rule for new drives: 6 or more digits.
  static String? passcodeProblem(String pin, String confirm) {
    if (pin.length < 6) return 'Use 6 or more digits.';
    if (!RegExp(r'^\d+$').hasMatch(pin)) return 'Use digits only.';
    if (pin != confirm) return 'The two passcodes do not match.';
    return null;
  }

  /// Turns pasted text into space-separated lowercase words. Drops the
  /// numbers that "Copy words" adds ("1. abandon").
  static String normaliseWords(String raw) {
    return raw
        .toLowerCase()
        .split(RegExp(r'\s+'))
        .map((w) => w.trim())
        .where((w) => w.isNotEmpty && !RegExp(r'^\d+[.):]?$').hasMatch(w))
        .join(' ');
  }

  /// Words typed so far (for the live "N of 24 words" count).
  static int wordCount(String raw) {
    final n = normaliseWords(raw);
    return n.isEmpty ? 0 : n.split(' ').length;
  }

  /// Local check before calling restoreDrive: the count and that each word is
  /// in the list. The checksum is checked by restoreDrive.
  static String? wordsProblem(String normalised) {
    final list = normalised.isEmpty ? const <String>[] : normalised.split(' ');
    if (list.length != 24) return 'Enter all 24 words. You entered ${list.length}.';
    for (var i = 0; i < list.length; i++) {
      if (!bip39English.contains(list[i])) {
        return 'Word ${i + 1} (\u201c${list[i]}\u201d) is not in the recovery word list. Check that word for a typo.';
      }
    }
    return null;
  }

  /// Two different word positions (0-based) to ask for in the quick check.
  static List<int> pickCheckPositions(Random random, int count) {
    final a = random.nextInt(count);
    var b = random.nextInt(count - 1);
    if (b >= a) b++;
    return a < b ? [a, b] : [b, a];
  }
}
