import 'dart:async';
import 'dart:io';
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as io;
import 'package:shelf_router/shelf_router.dart';
import '../telegram/telegram_client.dart';
import '../telegram/models.dart';

class LocalStreamProxy {
  final TelegramClient _telegramClient;
  HttpServer? _server;
  final List<TgFile> Function() _getFilesCallback;

  LocalStreamProxy(this._telegramClient, this._getFilesCallback);

  int get port => _server?.port ?? 0;

  Future<void> start() async {
    final router = Router();

    router.get('/stream', (Request request) async {
      final queryParams = request.url.queryParameters;
      final fileId = queryParams['id'];

      if (fileId == null) {
        return Response.badRequest(body: 'Missing file id');
      }

      // Find file from callback cache
      final files = _getFilesCallback();
      final file = files.firstWhere(
        (f) => f.id == fileId,
        orElse: () => throw Exception('File not found'),
      );

      final headers = <String, Object>{
        'Accept-Ranges': 'bytes',
        'Content-Type': file.mimeType,
        'Access-Control-Allow-Origin': '*',
      };

      final rangeHeader = request.headers['range'];
      int start = 0;
      int end = file.size - 1;

      if (rangeHeader != null && rangeHeader.startsWith('bytes=')) {
        final parts = rangeHeader.substring(6).split('-');
        if (parts.isNotEmpty && parts[0].isNotEmpty) {
          start = int.parse(parts[0]);
        }
        if (parts.length > 1 && parts[1].isNotEmpty) {
          end = int.parse(parts[1]);
        }

        if (start >= file.size || end >= file.size || start > end) {
          return Response(
            416,
            headers: {'Content-Range': 'bytes */${file.size}'},
            body: 'Requested Range Not Satisfiable',
          );
        }

        final contentLength = end - start + 1;
        headers['Content-Range'] = 'bytes $start-$end/${file.size}';
        headers['Content-Length'] = contentLength.toString();

        print('Streaming Range: $start-$end / ${file.size} bytes');

        final stream = _telegramClient.streamFile(
          file,
          startByte: start,
          endByte: end,
        );

        return Response(
          206, // Partial Content
          headers: headers,
          body: stream,
        );
      } else {
        headers['Content-Length'] = file.size.toString();
        print('Streaming Full File: ${file.name} (${file.size} bytes)');

        final stream = _telegramClient.streamFile(file);
        return Response.ok(
          stream,
          headers: headers,
        );
      }
    });

    try {
      // Bind to localhost on any available port
      _server = await io.serve(router.call, InternetAddress.loopbackIPv4, 0);
      print('Local Stream Proxy running on http://${_server!.address.host}:${_server!.port}');
    } catch (e) {
      print('Failed to start Local Stream Proxy: $e');
    }
  }

  String getStreamUrl(String fileId) {
    if (_server == null) return '';
    return 'http://127.0.0.1:${_server!.port}/stream?id=$fileId';
  }

  Future<void> stop() async {
    await _server?.close(force: true);
    _server = null;
    print('Local Stream Proxy stopped');
  }
}
