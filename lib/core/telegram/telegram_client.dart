import 'models.dart';

abstract class TelegramClient {
  /// Initializes the client with credentials.
  Future<void> initialize(String token, String chatId);

  /// Sets the AES key (base64 encoded) for local encryption/decryption.
  void setEncryptionKey(String base64Key);

  /// Tests if the bot credentials are valid.
  Future<bool> testConnection();

  /// Lists all files uploaded to the storage.
  Future<List<TgFile>> listFiles();

  /// Uploads a file, chunking it if it exceeds [chunkSize].
  Future<TgFile> uploadFile(
    String localPath,
    String virtualPath, {
    void Function(double progress)? onProgress,
  });

  /// Deletes a file and its associated chunks from Telegram.
  Future<void> deleteFile(TgFile file);

  /// Streams the contents of a specific file ID (or Telegram file ID).
  /// Allows specifying [startByte] and [endByte] for range requests.
  Stream<List<int>> streamFilePart(String fileId, {int? startByte, int? endByte});

  /// Streams a full TgFile, auto-managing chunk boundary calculations
  /// to support HTTP range requests for seekable streaming.
  Stream<List<int>> streamFile(TgFile file, {int? startByte, int? endByte});
}
