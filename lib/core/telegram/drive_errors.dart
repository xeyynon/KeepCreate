/// Errors that mean "the drive could not be read or changed safely".
///
/// Safe-writes rule (MD/recovery_design.md, layer 1): when the file list
/// cannot be read, the app says so and changes nothing. It never treats a
/// failed read as an empty drive, because saving that empty list would lose
/// track of every file (bugs B-02, B-06, B-29).
enum DriveReadProblem {
  /// Telegram could not be reached (offline, timeout).
  network,

  /// Telegram refused: bad token, bot removed from the chat, chat gone.
  access,

  /// The file list exists but does not decrypt or parse with this key:
  /// a different passcode or key, or damaged data.
  locked,

  /// The app saved a file list before, but it is no longer where it was.
  missing,

  /// Contract round 2 (security review S1): the list found is not what this
  /// device knows this drive to be: an unencrypted/v1 list where a v2 drive
  /// was, a different key id, or an older list version (rollback). Never
  /// used, never overwritten.
  tampered,

  /// Round 3 (S7): a message that is not a Keepcrate list is pinned and this
  /// device has no record of the list in this chat, so the list can't be
  /// found. Never read as "empty".
  foreignPin,
}

class DriveReadException implements Exception {
  DriveReadException(this.problem, [this.detail = '']);

  final DriveReadProblem problem;

  /// Technical detail for logs. Never shown as the main message.
  final String detail;

  String get userMessage {
    switch (problem) {
      case DriveReadProblem.network:
        return 'Keepcrate could not connect to Telegram. Keepcrate did not change anything.';
      case DriveReadProblem.access:
        return 'Telegram refused access to your chat. Make sure that your bot is still in the chat. Keepcrate did not change anything.';
      case DriveReadProblem.locked:
        return 'Keepcrate cannot open your file list. A different passcode locked it, or the list is damaged. '
            'Keepcrate did not change anything.';
      case DriveReadProblem.missing:
        return 'Your file list is not where Keepcrate last saved it. Keepcrate did not change anything.';
      case DriveReadProblem.tampered:
        return 'The file list in this chat is not the one that this device last saw. '
            'Keepcrate did not use it and did not change anything.';
      case DriveReadProblem.foreignPin:
        return 'The pinned message in this chat is not your file list, so Keepcrate cannot find the list. '
            'Unpin that message in Telegram, then tap Retry. Keepcrate did not change anything.';
    }
  }

  @override
  String toString() => 'DriveReadException(${problem.name}): $detail';
}

/// Saving a new file list failed. The previous list is still in place.
class DriveWriteException implements Exception {
  DriveWriteException(this.userMessage, [this.detail = '']);

  final String userMessage;
  final String detail;

  @override
  String toString() => 'DriveWriteException: $userMessage ($detail)';
}

/// Where the last successfully saved file list lives, remembered on the
/// device so a newer pin in the chat can't hide it.
class IndexPointer {
  const IndexPointer({
    required this.messageId,
    required this.fileId,
    this.chatId,
    this.format = 1,
    this.keyIdHex,
    this.listVersion = 0,
  });
  final int messageId;
  final String fileId;

  /// Contract round 2: what this device knows about the drive in [chatId].
  /// [format] 2 means "this chat holds a v2 drive": from then on only a KCRT
  /// list with key id [keyIdHex] and version >= [listVersion] is accepted.
  final String? chatId;
  final int format;
  final String? keyIdHex;
  final int listVersion;
}

abstract class IndexPointerStore {
  Future<IndexPointer?> load();
  Future<void> save(IndexPointer pointer);

  /// The pointer for one chat. Default: the single stored pointer, only if
  /// it was saved for this chat (or before chat ids were recorded).
  Future<IndexPointer?> loadFor(String chatId) async {
    final p = await load();
    if (p == null) return null;
    return (p.chatId == null || p.chatId == chatId) ? p : null;
  }

  /// Round 3 (N4): forget the pointer for one chat (e.g. before restoring
  /// with recovery words). Default: does nothing.
  Future<void> clearFor(String chatId) async {}
}

/// In-memory store, used in tests and as a fallback.
class MemoryIndexPointerStore extends IndexPointerStore {
  IndexPointer? value;
  @override
  Future<IndexPointer?> load() async => value;
  @override
  Future<void> save(IndexPointer pointer) async => value = pointer;
  @override
  Future<void> clearFor(String chatId) async {
    if (value != null && (value!.chatId == null || value!.chatId == chatId)) value = null;
  }
}
