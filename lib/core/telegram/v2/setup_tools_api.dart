// Round-6 contract (manager, 2026-12-11; MD/onboarding_automation.md A1–A7).
//
// Setup automation, as a SEPARATE interface (like DriveTools) so the
// TelegramClient interface and its test fakes stay unchanged.
// BotTelegramClient implements SetupTools (lane A).
import '../../crypto/drive_keys.dart';

abstract class SetupTools {
  /// A3/A4: long-polls Telegram (getUpdates with a server-side timeout of
  /// [wait], at most 25 s) and returns every chat the bot can use, as soon as
  /// the set of chats changes or [wait] ends. Never posts anything. Works with
  /// an empty chat id (setup has none yet). Errors: DriveReadException.
  Future<List<ChatCandidate>> waitForChats({Duration wait = const Duration(seconds: 20)});

  /// A6: proves the drive works end to end. Uploads a small test file
  /// (random bytes, about 4 KB, in the normal v2 format, name
  /// "keepcrate-check.txt" in folder "/"), downloads it, compares SHA-256,
  /// then deletes it with the normal safe delete, so the file list ends as it
  /// started. Reports each step. Never throws: failures are in the result.
  Future<SelfTestResult> selfTest({void Function(SelfTestStep step)? onStep});
}

enum SelfTestStep { upload, download, compare, cleanup }

class SelfTestResult {
  const SelfTestResult({required this.ok, this.failedAt, this.message, this.leftTestFile = false});

  final bool ok;

  /// The step that failed (null when [ok]).
  final SelfTestStep? failedAt;

  /// Plain text for the user (copy style K12: what happened, cause, action).
  final String? message;

  /// True when the upload worked but the cleanup did not: the test file is
  /// still in the drive. The user can delete it like any other file.
  final bool leftTestFile;
}

/// A7: what setup remembers so it can resume. Stored on this device only.
/// The bot token is NOT part of this record: lane B keeps it in secure
/// storage under its own key while setup is unfinished.
class SetupProgress {
  const SetupProgress({required this.step, required this.intent, this.chatId, this.savedAt});

  /// The OnboardingStep name to resume at (e.g. "chat", "passcode").
  final String step;

  /// "newDrive" or "existingDrive".
  final String intent;
  final String? chatId;
  final DateTime? savedAt;

  Map<String, Object?> toJson() =>
      {'step': step, 'intent': intent, 'chatId': chatId, 'savedAt': savedAt?.toIso8601String()};

  static SetupProgress? fromJson(Object? j) {
    if (j is! Map) return null;
    final step = j['step'], intent = j['intent'];
    if (step is! String || intent is! String) return null;
    final saved = j['savedAt'];
    return SetupProgress(
      step: step,
      intent: intent,
      chatId: j['chatId'] is String ? j['chatId'] as String : null,
      savedAt: saved is String ? DateTime.tryParse(saved) : null,
    );
  }
}
