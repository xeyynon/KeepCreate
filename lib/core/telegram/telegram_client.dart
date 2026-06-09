import 'dart:typed_data';

import '../crypto/drive_keys.dart';
import 'models.dart';

abstract class TelegramClient {
  /// Initializes the client with credentials.
  Future<void> initialize(String token, String chatId);

  /// Sets the unlocked drive's keys (contract: MD/work_plan_v2.md).
  void setKeys(DriveKeys keys);

  /// Forgets the keys (lock / logout).
  void clearKeys();

  /// Chats the bot can see (getUpdates), so the user never types a chat id.
  Future<List<ChatCandidate>> findChats();

  /// What the current chat holds, without any key.
  Future<DriveProbe> probeDrive();

  /// DEPRECATED, kept until lane B switches to [setKeys]: sets only the
  /// legacy (v1) PIN-derived key (old files and lists can be read; nothing
  /// can be uploaded without a master key).
  @Deprecated('Use setKeys(DriveKeys).')
  void setEncryptionKey(String base64Key);

  /// The bot's @username via getMe, or null on any failure (never throws).
  Future<String?> botUsername();

  /// Forgets this device's record of the current chat's file list (the
  /// remembered location and the downgrade/rollback guard), e.g. before a
  /// restore with recovery words.
  Future<void> forgetDrivePointer();

  /// Tests if the bot credentials are valid.
  Future<bool> testConnection();

  /// Lists all files uploaded to the storage.
  /// Returns [] only for a drive that has never saved a file list; every
  /// failed read throws DriveReadException (safe writes, layer 1).
  Future<List<TgFile>> listFiles();

  /// Uploads a file, always in KCRT v2, in parts small enough for the
  /// Bot API download limit.
  Future<TgFile> uploadFile(
    String localPath,
    String virtualPath, {
    void Function(double progress)? onProgress,
  });

  /// Deletes a file and its associated chunks from Telegram.
  Future<void> deleteFile(TgFile file);

  /// Streams plaintext bytes [startByte]..[endByte] (inclusive, clamped to
  /// the file) of a v1 or v2 file.
  Stream<List<int>> streamFile(TgFile file, {int? startByte, int? endByte});
}

/// Optional extra a client may offer (S4): a key for encrypting this
/// device's own caches, derived from the master key, so no cache is ever
/// stored in plain text. Null while the drive is locked. Kept out of
/// [TelegramClient] so test fakes don't have to implement it.
abstract class DeviceCacheKeySource {
  Future<Uint8List?> deviceCacheKey();
}
