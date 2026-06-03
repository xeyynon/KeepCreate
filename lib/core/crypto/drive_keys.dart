import 'dart:typed_data';

/// The keys an unlocked drive uses (contract, MD/work_plan_v2.md).
///
/// - [masterKey]: 32 random bytes. Everything new is written with it in the
///   KCRT v2 format (FORMAT.md). The 24 recovery words ARE this key.
/// - [legacyKey]: SHA-256 of the old 4-digit PIN, only present for drives
///   that already hold files in the old v1 format (AES-CTR). It is used ONLY
///   to read those old files; nothing new is ever written with it.
class DriveKeys {
  DriveKeys({required this.masterKey, this.legacyKey}) {
    if (masterKey.length != 32) throw ArgumentError('masterKey must be 32 bytes');
    if (legacyKey != null && legacyKey!.length != 32) throw ArgumentError('legacyKey must be 32 bytes');
  }

  final Uint8List masterKey;
  final Uint8List? legacyKey;

  /// Overwrites the key bytes in memory (on lock / logout).
  void wipe() {
    masterKey.fillRange(0, masterKey.length, 0);
    legacyKey?.fillRange(0, legacyKey!.length, 0);
  }
}

/// What a chat holds, found without any key (setup decides new vs existing).
enum DriveKind {
  /// No Keepcrate file list in this chat: safe to start a new drive.
  empty,

  /// An old (v1, AES-CTR, PIN-derived key) file list.
  legacyV1,

  /// A KCRT v2 file list; [DriveProbe.keyId] says which master key made it.
  v2,

  /// Contract round 2 (security review S7): a message that is NOT a
  /// Keepcrate list is pinned and this device has no record of the list, so
  /// the chat cannot be called empty. The user must unpin it and check again.
  foreignPin,
}

class DriveProbe {
  const DriveProbe(this.kind, {this.keyId});
  final DriveKind kind;
  final Uint8List? keyId;
}

/// A chat the bot can see, found through getUpdates (onboarding: the user
/// never types a chat id).
class ChatCandidate {
  const ChatCandidate({required this.id, required this.title, required this.type});

  /// Telegram chat id as a string, e.g. "-1001234567890" or "123456789".
  final String id;
  final String title;

  /// "private", "channel", "group" or "supergroup".
  final String type;

  bool get isChannel => type == 'channel';
}
