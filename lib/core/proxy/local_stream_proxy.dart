import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as io;
import 'package:shelf_router/shelf_router.dart';

import '../telegram/models.dart';
import '../telegram/telegram_client.dart';

/// Serves decrypted files to the in-app media players on 127.0.0.1.
///
/// B-09: every URL carries a random per-session token (`t`), so another
/// program or web page that finds the port can't read files. No CORS
/// header is sent, so browsers block cross-site reads too.
class LocalStreamProxy {
  final TelegramClient _telegramClient;
  HttpServer? _server;
  final List<TgFile> Function() _getFilesCallback;

  /// New on every [start]; never logged.
  String _token = '';

  LocalStreamProxy(this._telegramClient, this._getFilesCallback);

  int get port => _server?.port ?? 0;

  static String _newToken() {
    final rng = Random.secure();
    return List.generate(32, (_) => rng.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
  }

  static bool _sameToken(String? given, String expected) {
    if (given == null || expected.isEmpty || given.length != expected.length) return false;
    var diff = 0;
    for (var i = 0; i < given.length; i++) {
      diff |= given.codeUnitAt(i) ^ expected.codeUnitAt(i);
    }
    return diff == 0;
  }

  /// Parses a single `bytes=` range against [size]. Returns null when the
  /// header should be ignored (malformed or multi-range: serve the whole
  /// file), or (-1, -1) when it cannot be satisfied.
  static (int, int)? parseRange(String header, int size) {
    if (!header.startsWith('bytes=')) return null;
    final spec = header.substring(6).trim();
    if (spec.contains(',')) return null;
    final dash = spec.indexOf('-');
    if (dash < 0) return null;
    final a = spec.substring(0, dash).trim();
    final b = spec.substring(dash + 1).trim();
    if (a.isEmpty) {
      // Suffix range: the last N bytes.
      final n = int.tryParse(b);
      if (n == null) return null;
      if (n <= 0 || size == 0) return (-1, -1);
      return (max(0, size - n), size - 1);
    }
    final start = int.tryParse(a);
    if (start == null || start < 0) return null;
    int end = size - 1;
    if (b.isNotEmpty) {
      final e = int.tryParse(b);
      if (e == null) return null;
      if (e < start) return null;
      end = min(e, size - 1); // an end past the file is clamped
    }
    if (start >= size) return (-1, -1);
    return (start, end);
  }

  /// Types the in-app players show inline. Everything else is served as an
  /// attachment.
  static bool isInlineMedia(String mime) {
    final m = mime.toLowerCase();
    if (m.startsWith('image/svg')) return false; // SVG can carry script
    return m.startsWith('image/') || m.startsWith('video/') || m.startsWith('audio/');
  }

  Future<void> start() async {
    if (_server != null) return;
    _token = _newToken();
    final router = Router();

    router.get('/stream', (Request request) async {
      final queryParams = request.url.queryParameters;
      if (!_sameToken(queryParams['t'], _token)) {
        return Response.forbidden('Forbidden');
      }
      final fileId = queryParams['id'];
      if (fileId == null || fileId.isEmpty) {
        return Response.badRequest(body: 'Missing file id');
      }

      TgFile? file;
      for (final f in _getFilesCallback()) {
        if (f.id == fileId) {
          file = f;
          break;
        }
      }
      if (file == null) return Response.notFound('Not found');

      final headers = <String, Object>{
        'Accept-Ranges': 'bytes',
        'Content-Type': file.mimeType,
        'Cache-Control': 'no-store',
        // S10: never let a browser guess a type (e.g. run a file as HTML),
        // and only media plays inline; everything else downloads.
        'X-Content-Type-Options': 'nosniff',
        if (!isInlineMedia(file.mimeType)) 'Content-Disposition': 'attachment',
      };

      final rangeHeader = request.headers['range'];
      final range = rangeHeader == null ? null : parseRange(rangeHeader, file.size);
      if (range != null) {
        final (start, end) = range;
        if (start < 0) {
          return Response(
            416,
            headers: {'Content-Range': 'bytes */${file.size}'},
            body: 'Requested Range Not Satisfiable',
          );
        }
        headers['Content-Range'] = 'bytes $start-$end/${file.size}';
        headers['Content-Length'] = (end - start + 1).toString();
        return Response(
          206,
          headers: headers,
          body: _telegramClient.streamFile(file, startByte: start, endByte: end),
        );
      }

      headers['Content-Length'] = file.size.toString();
      return Response.ok(_telegramClient.streamFile(file), headers: headers);
    });

    try {
      // Bind to localhost on any available port
      _server = await io.serve(router.call, InternetAddress.loopbackIPv4, 0);
    } catch (e) {
      print('Failed to start Local Stream Proxy: $e'); // ignore: avoid_print
    }
  }

  /// URL for the in-app players. Contains this session's access token:
  /// treat it as a secret (don't log it).
  String getStreamUrl(String fileId) {
    if (_server == null) return '';
    return Uri(
      scheme: 'http',
      host: '127.0.0.1',
      port: _server!.port,
      path: '/stream',
      queryParameters: {'id': fileId, 't': _token},
    ).toString();
  }

  Future<void> stop() async {
    await _server?.close(force: true);
    _server = null;
    _token = '';
  }
}
