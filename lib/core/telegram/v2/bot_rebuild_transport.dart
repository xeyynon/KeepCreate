// Bot API side of the layer-3 rebuild scan (lane D's DriveRebuilder runs the
// loop). Bots can't read chat history, so each message is forwarded into a
// scratch chat (the bot's private chat with the user) to see what it is,
// and the forwarded copy is deleted again.
import 'dart:typed_data';

import 'package:dio/dio.dart';

import '../drive_errors.dart';
import 'drive_tools_api.dart';

class BotRebuildTransport implements RebuildTransport {
  BotRebuildTransport({
    required Dio dio,
    required String botToken,
    required this.driveChatId,
    required this.scratchChatId,
    required Future<Uint8List> Function(String fileId) download,
  })  : _dio = dio,
        _token = botToken,
        _download = download;

  final Dio _dio;
  final String _token;
  final String driveChatId;
  final String scratchChatId;
  final Future<Uint8List> Function(String fileId) _download;

  String get _base => 'https://api.telegram.org/bot$_token';

  String _redact(Object? e) => _token.isEmpty ? '$e' : '$e'.replaceAll(_token, '<token>');

  @override
  Future<ForwardedDocument?> peek(int messageId) async {
    final Response response;
    try {
      response = await _dio.get('$_base/forwardMessage', queryParameters: {
        'chat_id': scratchChatId,
        'from_chat_id': driveChatId,
        'message_id': messageId,
        'disable_notification': 'true',
      });
    } on DioException catch (e) {
      // Missing, deleted, or a service message that can't be forwarded.
      if (e.response?.statusCode == 400) return null;
      throw _mapError(e, 'forwardMessage');
    }

    final result = response.data is Map ? response.data['result'] : null;
    if (result is! Map) return null;
    final copyId = result['message_id'];
    if (copyId is int) {
      try {
        await _dio.get('$_base/deleteMessage', queryParameters: {'chat_id': scratchChatId, 'message_id': copyId});
      } catch (_) {
        // Best effort: a leftover copy in the user's private chat is harmless.
      }
    }
    final doc = result['document'];
    if (doc is! Map || doc['file_id'] is! String) return null;
    return ForwardedDocument(
      // The DRIVE chat's message id (never the forwarded copy's id).
      messageId: messageId,
      fileId: doc['file_id'] as String,
      fileUniqueId: '${doc['file_unique_id'] ?? ''}',
      fileName: '${doc['file_name'] ?? ''}',
      fileSize: doc['file_size'] is int ? doc['file_size'] as int : 0,
    );
  }

  @override
  Future<Uint8List> download(String fileId) async {
    try {
      return await _download(fileId);
    } on DioException catch (e) {
      throw _mapError(e, 'download');
    }
  }

  /// 429 -> [RateLimited] (with Telegram's retry_after); anything else -> a
  /// DriveReadException whose text never holds the token.
  Exception _mapError(DioException e, String where) {
    final code = e.response?.statusCode;
    final data = e.response?.data;
    if (code == 429) {
      final params = data is Map ? data['parameters'] : null;
      final retry = params is Map ? params['retry_after'] : null;
      return RateLimited(retry is int && retry > 0 ? retry : 1);
    }
    if (e.response == null) return DriveReadException(DriveReadProblem.network, '$where: ${e.type.name}');
    final description = data is Map ? data['description'] ?? '' : '';
    return DriveReadException(DriveReadProblem.access, _redact('$where: HTTP $code $description'));
  }
}
