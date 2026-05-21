import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'package:dio/dio.dart';
import 'package:encrypt/encrypt.dart' as enc;
import 'package:path_provider/path_provider.dart';
import '../crypto/crypto_service.dart';
import 'models.dart';
import 'telegram_client.dart';

class BotTelegramClient implements TelegramClient {
  final Dio _dio = Dio();
  late String _botToken;
  late String _chatId;
  enc.Key? _encryptionKey;

  // We set chunk size to 48MB to be safely under Telegram's 50MB Bot API upload limit.
  static const int _chunkSize = 48 * 1024 * 1024; // 50,331,648 bytes

  String get _baseUrl => 'https://api.telegram.org/bot$_botToken';
  String get _fileUrl => 'https://api.telegram.org/file/bot$_botToken';

  @override
  Future<void> initialize(String token, String chatId) async {
    _botToken = token;
    _chatId = chatId;
  }

  @override
  void setEncryptionKey(String base64Key) {
    _encryptionKey = enc.Key.fromBase64(base64Key);
  }

  @override
  Future<bool> testConnection() async {
    try {
      final response = await _dio.get('$_baseUrl/getMe');
      if (response.statusCode != 200) return false;

      // Verify write access by sending a test message
      try {
        final sendResponse = await _dio.post('$_baseUrl/sendMessage', data: {
          'chat_id': _chatId,
          'text': '⚡ Connecting to Telegram Drive...',
        });
        
        if (sendResponse.statusCode == 200) {
          final msgId = sendResponse.data['result']['message_id'];
          // Delete it immediately
          await _dio.get('$_baseUrl/deleteMessage', queryParameters: {
            'chat_id': _chatId,
            'message_id': msgId,
          });
        }
      } on DioException catch (e) {
        final description = e.response?.data?['description'] ?? e.message;
        throw Exception('Chat Access Error: $description');
      }
      return true;
    } catch (e) {
      print('Connection test failed: $e');
      rethrow;
    }
  }

  @override
  Future<List<TgFile>> listFiles() async {
    try {
      final chatResponse = await _dio.get('$_baseUrl/getChat', queryParameters: {'chat_id': _chatId});
      if (chatResponse.statusCode != 200) return [];

      final chatData = chatResponse.data['result'];
      final pinnedMessage = chatData['pinned_message'];
      if (pinnedMessage == null || pinnedMessage['document'] == null) {
        print('No pinned index file found in Telegram chat.');
        return [];
      }

      final document = pinnedMessage['document'];
      final fileId = document['file_id'];
      final fileName = document['file_name'];

      if (fileName != 'drive_index.json') {
        print('Pinned message is not a drive index.');
        return [];
      }

      // Download index
      final fileResponse = await _dio.get('$_baseUrl/getFile', queryParameters: {'file_id': fileId});
      if (fileResponse.statusCode != 200) return [];

      final filePath = fileResponse.data['result']['file_path'];
      final downloadUrl = '$_fileUrl/$filePath';

      final contentResponse = await _dio.get<List<int>>(
        downloadUrl,
        options: Options(responseType: ResponseType.bytes),
      );
      if (contentResponse.statusCode != 200 || contentResponse.data == null) return [];

      final bytes = contentResponse.data!;
      String jsonString;

      try {
        if (_encryptionKey != null && bytes.length > 16) {
          final ivBytes = Uint8List.fromList(bytes.sublist(0, 16));
          final encryptedBytes = bytes.sublist(16);
          final decryptedBytes = CryptoService.decrypt(encryptedBytes, _encryptionKey!, enc.IV(ivBytes));
          jsonString = utf8.decode(decryptedBytes);
        } else {
          jsonString = utf8.decode(bytes);
        }
        jsonDecode(jsonString); // test parse
      } catch (e) {
        print('Decryption failed, falling back to plaintext: $e');
        jsonString = utf8.decode(bytes);
      }

      final List<dynamic> decoded = jsonDecode(jsonString);
      return decoded.map((e) => TgFile.fromJson(e as Map<String, dynamic>)).toList();
    } catch (e) {
      print('Failed to list files: $e');
      return [];
    }
  }

  @override
  Future<TgFile> uploadFile(
    String localPath,
    String virtualPath, {
    void Function(double progress)? onProgress,
  }) async {
    try {
      final file = File(localPath);
      if (!await file.exists()) {
        throw Exception('File does not exist at path: $localPath');
      }

      final name = localPath.split(Platform.isWindows ? '\\' : '/').last;
      final size = await file.length();
      final mimeType = _getMimeType(name);
      final id = DateTime.now().millisecondsSinceEpoch.toString() + '_' + Random().nextInt(1000).toString();

      TgFile tgFile;
      final isEncryptMode = _encryptionKey != null;

      if (size <= _chunkSize) {
        // Single file upload
        print('Uploading single file: $name (${size} bytes)');
        
        Response response;
        String? fileIv;

        if (isEncryptMode) {
          final iv = CryptoService.generateIv();
          fileIv = iv.base64;
          final fileBytes = await file.readAsBytes();
          final encryptedBytes = CryptoService.encrypt(fileBytes, _encryptionKey!, iv);
          response = await _uploadChunkBytes(encryptedBytes, name, (p) => onProgress?.call(p));
        } else {
          response = await _uploadSingleChunk(file, name, (p) => onProgress?.call(p));
        }

        final result = response.data['result'];
        final messageId = result['message_id'] as int;
        final fileId = result['document']['file_id'] as String;

        tgFile = TgFile(
          id: id,
          name: name,
          size: size,
          path: virtualPath,
          mimeType: mimeType,
          uploadedAt: DateTime.now(),
          isChunked: false,
          totalChunks: 1,
          chunkMessageIds: [messageId],
          chunkFileIds: [fileId],
          fileId: fileId,
          iv: fileIv,
          chunkIvs: null,
        );
      } else {
        // Chunked file upload
        final totalChunks = (size / _chunkSize).ceil();
        print('Uploading chunked file: $name. Chunks: $totalChunks');
        final chunkMessageIds = <int>[];
        final chunkFileIds = <String>[];
        final chunkIvs = <String>[];

        for (int i = 0; i < totalChunks; i++) {
          final start = i * _chunkSize;
          final end = min(start + _chunkSize, size);

          print('Uploading chunk ${i + 1}/$totalChunks (bytes $start-$end)');
          final chunkBytes = await _readBytesRange(file, start, end);
          
          final chunkProgressStart = i / totalChunks;
          final chunkProgressFactor = 1.0 / totalChunks;

          Response response;

          if (isEncryptMode) {
            final chunkIv = CryptoService.generateIv();
            chunkIvs.add(chunkIv.base64);
            final encryptedBytes = CryptoService.encrypt(chunkBytes, _encryptionKey!, chunkIv);
            response = await _uploadChunkBytes(
              encryptedBytes,
              '$name.part_${i + 1}',
              (progress) {
                onProgress?.call(chunkProgressStart + (progress * chunkProgressFactor));
              },
            );
          } else {
            response = await _uploadChunkBytes(
              chunkBytes,
              '$name.part_${i + 1}',
              (progress) {
                onProgress?.call(chunkProgressStart + (progress * chunkProgressFactor));
              },
            );
          }

          final result = response.data['result'];
          chunkMessageIds.add(result['message_id'] as int);
          chunkFileIds.add(result['document']['file_id'] as String);
        }

        tgFile = TgFile(
          id: id,
          name: name,
          size: size,
          path: virtualPath,
          mimeType: mimeType,
          uploadedAt: DateTime.now(),
          isChunked: true,
          totalChunks: totalChunks,
          chunkMessageIds: chunkMessageIds,
          chunkFileIds: chunkFileIds,
          fileId: chunkFileIds.first,
          iv: null,
          chunkIvs: isEncryptMode ? chunkIvs : null,
        );
      }

      // Sync updated files index to Telegram
      final currentFiles = await listFiles();
      currentFiles.add(tgFile);
      await _saveIndex(currentFiles);

      return tgFile;
    } on DioException catch (e) {
      final description = e.response?.data?['description'] ?? e.message;
      throw Exception('Upload Failed: $description');
    }
  }

  @override
  Future<void> deleteFile(TgFile file) async {
    // Delete all document messages from channel
    final allIds = file.isChunked ? file.chunkMessageIds : [file.chunkMessageIds.first];
    for (final msgId in allIds) {
      try {
        await _dio.get('$_baseUrl/deleteMessage', queryParameters: {
          'chat_id': _chatId,
          'message_id': msgId,
        });
      } catch (e) {
        print('Failed to delete message $msgId from chat: $e');
      }
    }

    // Update and sync file index
    final currentFiles = await listFiles();
    currentFiles.removeWhere((f) => f.id == file.id);
    await _saveIndex(currentFiles);
  }

  @override
  Stream<List<int>> streamFilePart(String fileId, {int? startByte, int? endByte}) async* {
    try {
      // 1. Get file path
      final fileResponse = await _dio.get('$_baseUrl/getFile', queryParameters: {'file_id': fileId});
      if (fileResponse.statusCode != 200) throw Exception('Failed to get file path');

      final filePath = fileResponse.data['result']['file_path'];
      final downloadUrl = '$_fileUrl/$filePath';

      // 2. Setup range headers if requested
      final headers = <String, String>{};
      if (startByte != null || endByte != null) {
        headers['Range'] = 'bytes=${startByte ?? 0}-${endByte ?? ""}';
      }

      // 3. Make streaming GET request
      final response = await _dio.get<ResponseBody>(
        downloadUrl,
        options: Options(
          responseType: ResponseType.stream,
          headers: headers,
        ),
      );

      if (response.data == null) throw Exception('Empty stream response');

      // 4. Yield stream data
      yield* response.data!.stream;
    } catch (e) {
      print('Stream chunk error: $e');
      throw Exception('Failed to stream file from Telegram: $e');
    }
  }

  @override
  Stream<List<int>> streamFile(TgFile file, {int? startByte, int? endByte}) async* {
    final start = startByte ?? 0;
    final end = endByte ?? (file.size - 1);

    final isEncrypted = _encryptionKey != null &&
        (file.iv != null || (file.isChunked && file.chunkIvs != null && file.chunkIvs!.isNotEmpty));

    if (!file.isChunked) {
      if (isEncrypted) {
        final alignedStart = (start ~/ 16) * 16;
        final rawStream = streamFilePart(file.fileId!, startByte: alignedStart, endByte: end);
        final rawBytes = await _collectStreamBytes(rawStream);
        final decrypted = CryptoService.decryptRange(rawBytes, _encryptionKey!, enc.IV.fromBase64(file.iv!), start);
        yield decrypted;
      } else {
        yield* streamFilePart(file.fileId!, startByte: start, endByte: end);
      }
      return;
    }

    // Chunked file stream
    for (int i = 0; i < file.totalChunks; i++) {
      final chunkStart = i * _chunkSize;
      final chunkEnd = min(chunkStart + _chunkSize - 1, file.size - 1);

      // Check overlap
      final overlapStart = max(start, chunkStart);
      final overlapEnd = min(end, chunkEnd);

      if (overlapStart <= overlapEnd) {
        final partStart = overlapStart - chunkStart;
        final partEnd = overlapEnd - chunkStart;

        print('Streaming chunk $i: bytes $partStart-$partEnd');

        if (isEncrypted) {
          final alignedPartStart = (partStart ~/ 16) * 16;
          final rawStream = streamFilePart(
            file.chunkFileIds[i],
            startByte: alignedPartStart,
            endByte: partEnd,
          );
          final rawBytes = await _collectStreamBytes(rawStream);
          final chunkIv = enc.IV.fromBase64(file.chunkIvs![i]);
          final decrypted = CryptoService.decryptRange(rawBytes, _encryptionKey!, chunkIv, partStart);
          yield decrypted;
        } else {
          yield* streamFilePart(
            file.chunkFileIds[i],
            startByte: partStart,
            endByte: partEnd,
          );
        }
      }
    }
  }

  // --- Helper Methods ---

  Future<List<int>> _collectStreamBytes(Stream<List<int>> stream) async {
    final List<int> bytes = [];
    await for (final chunk in stream) {
      bytes.addAll(chunk);
    }
    return bytes;
  }

  Future<Response> _uploadSingleChunk(File file, String name, void Function(double)? onProgress) async {
    final formData = FormData.fromMap({
      'chat_id': _chatId,
      'document': await MultipartFile.fromFile(file.path, filename: name),
    });

    return _dio.post(
      '$_baseUrl/sendDocument',
      data: formData,
      onSendProgress: (sent, total) {
        if (total > 0) {
          onProgress?.call(sent / total);
        }
      },
    );
  }

  Future<Response> _uploadChunkBytes(List<int> bytes, String filename, void Function(double)? onProgress) async {
    final formData = FormData.fromMap({
      'chat_id': _chatId,
      'document': MultipartFile.fromBytes(bytes, filename: filename),
    });

    return _dio.post(
      '$_baseUrl/sendDocument',
      data: formData,
      onSendProgress: (sent, total) {
        if (total > 0) {
          onProgress?.call(sent / total);
        }
      },
    );
  }

  Future<List<int>> _readBytesRange(File file, int start, int end) async {
    final raf = await file.open(mode: FileMode.read);
    await raf.setPosition(start);
    final bytes = await raf.read(end - start);
    await raf.close();
    return bytes;
  }

  Future<void> _saveIndex(List<TgFile> files) async {
    try {
      // 1. Convert to JSON
      final jsonString = jsonEncode(files.map((e) => e.toJson()).toList());
      final tempDir = await getTemporaryDirectory();
      final tempFile = File('${tempDir.path}/drive_index.json');

      if (_encryptionKey != null) {
        final jsonBytes = utf8.encode(jsonString);
        final iv = CryptoService.generateIv();
        final encrypted = CryptoService.encrypt(jsonBytes, _encryptionKey!, iv);
        final combined = Uint8List(16 + encrypted.length);
        combined.setRange(0, 16, iv.bytes);
        combined.setRange(16, combined.length, encrypted);
        await tempFile.writeAsBytes(combined);
      } else {
        await tempFile.writeAsString(jsonString);
      }

      // 2. Fetch existing pinned message to delete later
      final chatResponse = await _dio.get('$_baseUrl/getChat', queryParameters: {'chat_id': _chatId});
      int? oldPinnedMessageId;
      if (chatResponse.statusCode == 200 && chatResponse.data['result']['pinned_message'] != null) {
        oldPinnedMessageId = chatResponse.data['result']['pinned_message']['message_id'] as int;
      }

      // 3. Upload new index file
      final formData = FormData.fromMap({
        'chat_id': _chatId,
        'document': await MultipartFile.fromFile(tempFile.path, filename: 'drive_index.json'),
      });
      final uploadResponse = await _dio.post('$_baseUrl/sendDocument', data: formData);
      if (uploadResponse.statusCode != 200) throw Exception('Failed to upload index');

      final newIndexMessageId = uploadResponse.data['result']['message_id'] as int;

      // 4. Pin new index file
      await _dio.get('$_baseUrl/pinChatMessage', queryParameters: {
        'chat_id': _chatId,
        'message_id': newIndexMessageId,
        'disable_notification': 'true',
      });

      // 5. Delete and unpin old index file
      if (oldPinnedMessageId != null) {
        try {
          await _dio.get('$_baseUrl/unpinChatMessage', queryParameters: {
            'chat_id': _chatId,
            'message_id': oldPinnedMessageId,
          });
          await _dio.get('$_baseUrl/deleteMessage', queryParameters: {
            'chat_id': _chatId,
            'message_id': oldPinnedMessageId,
          });
        } catch (e) {
          print('Error removing old index message: $e');
        }
      }

      // Cleanup local temp file
      if (await tempFile.exists()) {
        await tempFile.delete();
      }
      print('Drive index synced successfully to Telegram.');
    } on DioException catch (e) {
      final description = e.response?.data?['description'] ?? e.message;
      throw Exception('Index sync failed: $description');
    } catch (e) {
      print('Failed to sync index to Telegram: $e');
      rethrow;
    }
  }

  String _getMimeType(String fileName) {
    final ext = fileName.split('.').last.toLowerCase();
    switch (ext) {
      case 'jpg':
      case 'jpeg':
        return 'image/jpeg';
      case 'png':
        return 'image/png';
      case 'webp':
        return 'image/webp';
      case 'gif':
        return 'image/gif';
      case 'mp4':
        return 'video/mp4';
      case 'mkv':
        return 'video/x-matroska';
      case 'mov':
        return 'video/quicktime';
      case 'webm':
        return 'video/webm';
      case 'mp3':
        return 'audio/mpeg';
      case 'wav':
        return 'audio/wav';
      case 'ogg':
        return 'audio/ogg';
      case 'm4a':
        return 'audio/x-m4a';
      case 'pdf':
        return 'application/pdf';
      case 'txt':
        return 'text/plain';
      case 'zip':
        return 'application/zip';
      case 'rar':
        return 'application/x-rar-compressed';
      default:
        return 'application/octet-stream';
    }
  }
}
