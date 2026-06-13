// Round-4 contract (manager, 2026-12-11; MD/work_plan_v2.md "Round 4").
//
// Three drive tools, exposed through a SEPARATE interface [DriveTools] so the
// TelegramClient interface (and every test fake implementing it) is unchanged.
// BotTelegramClient implements DriveTools (lane A). The rebuild scanner
// [DriveRebuilder] (lane D) is pure logic over a [RebuildTransport], so it can
// be tested without Telegram; lane A adapts the Bot API to that transport.
import 'dart:typed_data';

import '../models.dart';

// ---------------------------------------------------------------- tools API

abstract class DriveTools {
  /// Layer 3: rebuild the file list from the parts stored in the chat.
  /// Forwards each candidate message into [scratchChatId] (the bot's private
  /// chat with the user, which exists because the user tapped Start), reads
  /// the KCRT header (and part 0 metadata), deletes the forwarded copy, groups
  /// parts by file uid and checks them. Only parts whose key id matches this
  /// drive's master key are used. Nothing is saved: the result is a preview.
  Future<RebuildReport> scanForRebuild({
    required String scratchChatId,
    int firstMessageId = 1,
    void Function(ScanProgress p)? onProgress,
    ToolCancel? cancel,
  });

  /// Saves the rebuilt list (safe-writes rules: read-back verify, never delete
  /// old lists here). [keep] are the complete files the user confirmed.
  Future<void> saveRebuiltList(List<TgFile> keep);

  /// S2: re-encrypt every old v1 file to v2. Per file: download + decrypt with
  /// the legacy key, upload as v2, download the v2 copy and compare a SHA-256
  /// of the plaintext, swap the entry in the list (one verified save per
  /// file), and only then delete the old v1 messages (best effort; a failed
  /// delete leaves an orphan, never a loss). When no v1 file is left, the
  /// legacy key is dropped from the list. Resumable: files already migrated
  /// are skipped.
  Future<MigrationReport> migrateLegacyFiles({
    void Function(ToolProgress p)? onProgress,
    ToolCancel? cancel,
  });

  /// Layer 6: write every file, decrypted, into [folderPath] keeping the
  /// virtual folders as sub-folders. Never overwrites ("name (2).ext"),
  /// writes `<name>.part` then renames, reports files it couldn't export.
  Future<ExportReport> exportAll(
    String folderPath, {
    void Function(ToolProgress p)? onProgress,
    ToolCancel? cancel,
  });
}

/// Cooperative cancel flag checked between steps.
class ToolCancel {
  bool _cancelled = false;
  bool get isCancelled => _cancelled;
  void cancel() => _cancelled = true;
}

class ToolProgress {
  const ToolProgress({required this.done, required this.total, this.currentName});
  final int done;
  final int total;
  final String? currentName;
}

class ScanProgress {
  const ScanProgress({
    required this.messageId,
    required this.lastMessageId,
    required this.partsFound,
    this.waitingSeconds = 0,
  });

  /// Message id being checked, and the highest id the scan will check.
  final int messageId;
  final int lastMessageId;
  final int partsFound;

  /// > 0 while honouring a Telegram 429 retry_after.
  final int waitingSeconds;
}

/// Why a rebuild scan ended (contract change, round 4, requested by lane D).
enum ScanStop { finished, cancelled, rateLimited, keyChanged }

class RebuildReport {
  const RebuildReport({
    required this.complete,
    required this.incomplete,
    required this.otherKeyParts,
    required this.scannedUpTo,
    this.cancelled = false,
    this.stoppedBy = ScanStop.finished,
    this.duplicateParts = 0,
    this.skippedIds = 0,
    this.rejectedParts = 0,
  });

  /// Why the scan ended. [cancelled] is true for every reason except finished.
  final ScanStop stoppedBy;

  /// Second copies of a part already found (the earlier message is kept).
  final int duplicateParts;

  /// Message ids that kept failing (network) and were skipped: files may look
  /// incomplete because of these, not because a part is really gone.
  final int skippedIds;

  /// Parts whose header said "this drive" but that failed authentication.
  final int rejectedParts;

  /// Files with every part present and authenticated, ready to keep.
  final List<TgFile> complete;

  /// Files with missing parts (name known only if part 0 was found).
  final List<IncompleteFile> incomplete;

  /// KCRT parts made with a different master key (not this drive): counted,
  /// never used.
  final int otherKeyParts;
  final int scannedUpTo;
  final bool cancelled;
}

/// Why a file can't be rebuilt (contract change, round 4).
enum IncompleteReason { missingParts, sizeMismatch, noMetadata }

class IncompleteFile {
  const IncompleteFile({
    required this.fileUid,
    required this.partCount,
    required this.missingParts,
    this.name,
    this.reason = IncompleteReason.missingParts,
  });
  final IncompleteReason reason;
  final String fileUid;
  final int partCount;
  final List<int> missingParts;
  final String? name;
}

class MigrationReport {
  const MigrationReport({required this.migrated, required this.failed, required this.oldMessagesLeft, this.cancelled = false});
  final int migrated;

  /// File names that could not be migrated (left as v1, still readable).
  final List<String> failed;

  /// Old v1 messages that could not be deleted (e.g. older than 48 h in a
  /// private chat): harmless orphans.
  final int oldMessagesLeft;
  final bool cancelled;
}

class ExportReport {
  const ExportReport({required this.exported, required this.failed, required this.folderPath, this.cancelled = false});
  final int exported;
  final List<String> failed;
  final String folderPath;
  final bool cancelled;
}

// ---------------------------------------------------- rebuild scanner (lane D)

/// What the scanner needs from Telegram (lane A implements it over the Bot API;
/// lane D tests DriveRebuilder with a fake).
abstract class RebuildTransport {
  /// [ForwardedDocument.messageId] is the id in the DRIVE chat (the one that
  /// was peeked), never the id of the forwarded copy in the scratch chat.
  ///
  /// Forwards message [messageId] of the drive chat into the scratch chat and
  /// returns what the scanner needs, or null when that message does not
  /// exist / was deleted / is not a document. Must delete the forwarded copy
  /// before returning. Throws [RateLimited] on HTTP 429.
  Future<ForwardedDocument?> peek(int messageId);

  /// Downloads a document (<= 20 MB) by file id.
  Future<Uint8List> download(String fileId);
}

class ForwardedDocument {
  const ForwardedDocument({
    required this.messageId,
    required this.fileId,
    required this.fileUniqueId,
    required this.fileName,
    required this.fileSize,
  });
  final int messageId;
  final String fileId;
  final String fileUniqueId;
  final String fileName;
  final int fileSize;
}

class RateLimited implements Exception {
  const RateLimited(this.retryAfterSeconds);
  final int retryAfterSeconds;
}
