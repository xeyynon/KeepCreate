import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart' show Hkdf, Hmac, SecretKey;
import 'package:crypto/crypto.dart' as hash;
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;

import '../crypto/drive_keys.dart';
import '../crypto/kcrt_format.dart';
import 'drive_errors.dart';
import 'models.dart';
import 'telegram_client.dart';
import 'v2/bot_rebuild_transport.dart';
import 'v2/chat_updates.dart';
import 'v2/drive_tools_api.dart';
import 'v2/export.dart';
import 'v2/kcrt_worker.dart';
import 'v2/legacy_v1.dart';
import 'v2/migrate.dart';
import 'v2/rebuild.dart';
import 'v2/setup_tools_api.dart';

/// Telegram Bot API storage (contract: MD/work_plan_v2.md).
///
/// - Writes: always KCRT v2 (FORMAT.md) with the master key. Parts hold at
///   most [partPlainSize] bytes of plaintext, so a stored part stays under
///   Telegram's 20 MB bot download limit (B-01). Document names are
///   `<fileUid>.<part>.kcrt`; the real name is only inside the encrypted
///   metadata of part 0.
/// - Reads: v2 with the master key, old v1 (AES-CTR) with the legacy key.
/// - File list: safe writes (MD/recovery_design.md layer 1) plus layer 2:
///   the last [keepLists] v2 lists stay in the chat.
class BotTelegramClient implements TelegramClient, DeviceCacheKeySource, DriveTools, SetupTools {
  BotTelegramClient({
    Dio? dio,
    IndexPointerStore? pointerStore,
    int partPlainSize = Kcrt.partPlainSize,
  })  : assert(partPlainSize > 0 && partPlainSize <= Kcrt.partPlainSize),
        _dio = dio ?? Dio(),
        _pointers = pointerStore ?? MemoryIndexPointerStore(),
        _partPlainSize = partPlainSize;

  final Dio _dio;
  final IndexPointerStore _pointers;

  /// Plaintext bytes per part for NEW uploads. Each file records its own
  /// size (TgFile.partPlainSize), so changing this never breaks old files.
  final int _partPlainSize;

  String _botToken = '';
  String _chatId = '';

  DriveKeys? _keys;

  /// Set only by the deprecated [setEncryptionKey]: legacy (v1) reads only.
  Uint8List? _legacyOnlyKey;

  /// The v1 key as stored inside a v2 file list (field legacyKeyB64), so a
  /// drive upgraded from the old app opens its old files with the 24 words
  /// alone. Adopted only from a list that decrypted with the master key.
  Uint8List? _adoptedLegacyKey;

  /// Set when a migration leaves no v1 file: the legacy key is then no
  /// longer used or written into the list (S2). Reset by [setKeys].
  bool _legacyDropped = false;

  Uint8List? get _legacyKey =>
      _legacyDropped ? null : (_keys?.legacyKey ?? _adoptedLegacyKey ?? _legacyOnlyKey);

  void _dropLegacyKey() {
    _legacyDropped = true;
    _wipeAdopted();
    _legacyOnlyKey?.fillRange(0, _legacyOnlyKey!.length, 0);
    _legacyOnlyKey = null;
  }

  void _wipeAdopted() {
    _adoptedLegacyKey?.fillRange(0, _adoptedLegacyKey!.length, 0);
    _adoptedLegacyKey = null;
  }

  static const String _v1ListName = 'drive_index.json';
  static const String _v2ListName = 'drive_index.kcrt';

  /// Layer 2: how many v2 file lists stay in the chat (the newest included).
  static const int keepLists = 5;

  /// The file list the last successful read came from, so a save retires
  /// exactly that message and nothing else.
  _ListState? _lastRead;

  /// Chats found by [findChats], kept across calls: paging through
  /// getUpdates confirms (drops) the earlier updates on Telegram's side.
  final Map<String, ChatCandidate> _knownChats = {};

  /// True once this chat is known to hold a v2 drive (pointer or list).
  bool _knownV2 = false;

  /// N1: the key id and the highest list version this client has seen for
  /// this chat, so a downgrade or rollback is refused even before (or
  /// without) a saved pointer.
  String? _knownKeyIdHex;
  int _highestVersion = 0;

  /// One cached part (v2 plaintext or v1 ciphertext), so a video player's
  /// many range requests inside one part download and decrypt it once.
  String? _partCacheKey;
  Future<Uint8List>? _partCache;

  /// Serialises every read-modify-save of the file list, so two overlapping
  /// uploads (or an upload and a delete) can't overwrite each other's entry.
  Future<void> _indexLock = Future.value();

  Future<T> _withIndexLock<T>(Future<T> Function() body) {
    final run = _indexLock.then((_) => body());
    _indexLock = run.then((_) {}, onError: (_) {});
    return run;
  }

  String get _baseUrl => 'https://api.telegram.org/bot$_botToken';
  String get _fileUrl => 'https://api.telegram.org/file/bot$_botToken';

  /// Any text that may reach a log or an exception, with the bot token
  /// removed (request URLs contain it).
  String _redact(Object? e) {
    final s = '$e';
    return _botToken.isEmpty ? s : s.replaceAll(_botToken, '<token>');
  }

  void _log(String message) => print(_redact(message)); // ignore: avoid_print

  @override
  Future<void> initialize(String token, String chatId) async {
    _botToken = token;
    _chatId = chatId;
    _lastRead = null;
    _knownV2 = false;
    _knownKeyIdHex = null;
    _highestVersion = 0;
    _dropPartCache();
  }

  @override
  void setKeys(DriveKeys keys) {
    // Replacing keys does not wipe the old object: the caller may still
    // hold it. clearKeys() is the wipe.
    _keys = keys;
    _legacyDropped = false;
    _legacyOnlyKey?.fillRange(0, _legacyOnlyKey!.length, 0);
    _legacyOnlyKey = null;
    _wipeAdopted();
    _dropPartCache();
  }

  @override
  void clearKeys() {
    _keys?.wipe();
    _keys = null;
    _legacyOnlyKey?.fillRange(0, _legacyOnlyKey!.length, 0);
    _legacyOnlyKey = null;
    _wipeAdopted();
    _dropPartCache();
  }

  @Deprecated('Use setKeys(DriveKeys). Legacy (v1) reads only; uploads need a master key.')
  @override
  void setEncryptionKey(String base64Key) {
    final key = base64Decode(base64Key);
    if (key.length != 32) throw ArgumentError('legacy key must be 32 bytes');
    _keys = null;
    _wipeAdopted();
    _legacyOnlyKey = Uint8List.fromList(key);
    _dropPartCache();
  }

  void _dropPartCache() {
    _partCacheKey = null;
    _partCache = null;
  }

  @override
  Future<bool> testConnection() async {
    try {
      final Response response;
      try {
        response = await _dio.get('$_baseUrl/getMe');
      } catch (e) {
        throw _readError(e, 'getMe');
      }
      if (response.statusCode != 200) return false;
      _requireChat();

      // Verify write access by sending a test message
      try {
        final sendResponse = await _dio.post('$_baseUrl/sendMessage', data: {
          'chat_id': _chatId,
          'text': 'This is a test message from Keepcrate. Keepcrate deletes it after the test.',
        });

        if (sendResponse.statusCode == 200) {
          final msgId = sendResponse.data['result']['message_id'];
          await _dio.get('$_baseUrl/deleteMessage', queryParameters: {
            'chat_id': _chatId,
            'message_id': msgId,
          });
        }
      } on DioException catch (e) {
        final description = e.response?.data is Map ? e.response?.data['description'] : null;
        throw Exception('Chat Access Error: ${_redact(description ?? e.type.name)}');
      }
      return true;
    } catch (e) {
      _log('Connection test failed: $e');
      rethrow;
    }
  }

  /// HKDF-SHA256(master key, salt = 32 zero bytes, info = "keepcrate v2
  /// device cache key"): encrypts local caches (S4). Null while locked.
  @override
  Future<Uint8List?> deviceCacheKey() async {
    final master = _keys?.masterKey;
    if (master == null) return null;
    final copy = Uint8List.fromList(master);
    try {
      final key = await Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
        secretKey: SecretKey(copy),
        nonce: Uint8List(32),
        info: utf8.encode('keepcrate v2 device cache key'),
      );
      return Uint8List.fromList(await key.extractBytes());
    } finally {
      copy.fillRange(0, copy.length, 0);
    }
  }

  @override
  Future<void> forgetDrivePointer() async {
    _requireChat();
    await _pointers.clearFor(_chatId);
    _lastRead = null;
    _knownV2 = false;
    _knownKeyIdHex = null;
    _highestVersion = 0;
  }

  /// The guard for this chat: the saved pointer combined with what this
  /// client has seen itself (N1). Null when nothing says "v2 drive".
  IndexPointer? _guard(IndexPointer? p) {
    final v2 = (p != null && p.format >= 2) || _knownV2;
    if (!v2) return p;
    return IndexPointer(
      messageId: p?.messageId ?? 0,
      fileId: p?.fileId ?? '',
      chatId: _chatId,
      format: 2,
      keyIdHex: (p != null && p.format >= 2 ? p.keyIdHex : null) ?? _knownKeyIdHex,
      listVersion: max(p != null && p.format >= 2 ? p.listVersion : 0, _highestVersion),
    );
  }

  @override
  Future<String?> botUsername() async {
    try {
      final response = await _dio.get('$_baseUrl/getMe');
      final name = response.data['result']['username'];
      return name is String ? name : null;
    } catch (e) {
      return null;
    }
  }

  /// Calls that need a chat refuse to run after initialize(token, '')
  /// (setup uses that for findChats/botUsername before a chat is chosen).
  void _requireChat() {
    if (_chatId.trim().isEmpty) {
      throw DriveReadException(DriveReadProblem.access, 'no chat selected');
    }
  }

  /// Maps a failure to a read problem: no response means network,
  /// a 4xx/5xx from Telegram means access. The token never appears.
  DriveReadException _readError(Object e, String where) {
    if (e is DriveReadException) return e;
    _noteHttp(e);
    if (e is DioException && e.response == null) {
      return DriveReadException(DriveReadProblem.network, '$where: ${e.type.name}');
    }
    if (e is DioException) {
      final data = e.response?.data;
      final description = data is Map ? data['description'] ?? '' : '';
      return DriveReadException(
          DriveReadProblem.access, _redact('$where: HTTP ${e.response?.statusCode} $description'));
    }
    return DriveReadException(DriveReadProblem.network, _redact('$where: $e'));
  }

  // ---------------------------------------------------------------------
  // Finding chats and probing a chat (no key needed)
  // ---------------------------------------------------------------------

  /// The next getUpdates offset: one past the newest update already
  /// APPLIED to [_knownChats]. Telegram drops updates below the offset, so it
  /// only moves after the updates were processed: nothing is lost.
  int? _updatesOffset;

  /// findChats and waitForChats never run at the same time on one client:
  /// two getUpdates calls in parallel would race on the offset (and Telegram
  /// answers 409 to a second long poll).
  Future<void> _updatesLock = Future.value();

  Future<T> _serialUpdates<T>(Future<T> Function() body) {
    final run = _updatesLock.then((_) => body());
    _updatesLock = run.then((_) {}, onError: (_) {});
    return run;
  }

  static final String _allowedUpdates = jsonEncode(['message', 'my_chat_member', 'channel_post']);

  /// One getUpdates call; applies the result and moves the offset. Returns
  /// how many updates came back.
  Future<int> _pollUpdates({required int timeoutSeconds}) async {
    final response = await _dio.get(
      '$_baseUrl/getUpdates',
      queryParameters: {
        'limit': 100,
        'timeout': timeoutSeconds,
        'allowed_updates': _allowedUpdates,
        if (_updatesOffset != null) 'offset': _updatesOffset,
      },
      // The server holds a long poll open for timeoutSeconds: the client
      // must wait longer than that before it gives up.
      options: Options(receiveTimeout: Duration(seconds: timeoutSeconds + 15)),
    );
    final result = response.data['result'];
    if (result is! List || result.isEmpty) return 0;
    applyChatUpdates(result, _knownChats);
    var last = _updatesOffset == null ? -1 : _updatesOffset! - 1;
    for (final u in result) {
      final id = u is Map ? u['update_id'] : null;
      if (id is int && id > last) last = id;
    }
    _updatesOffset = last + 1;
    return result.length;
  }

  @override
  Future<List<ChatCandidate>> findChats() => _serialUpdates(() async {
        try {
          // At most 10 pages of 100 updates, without waiting.
          for (var page = 0; page < 10; page++) {
            if (await _pollUpdates(timeoutSeconds: 0) < 100) break;
          }
        } catch (e) {
          throw _readError(e, 'getUpdates');
        }
        return _knownChats.values.toList();
      });

  @override
  Future<List<ChatCandidate>> waitForChats({Duration wait = const Duration(seconds: 20)}) =>
      _serialUpdates(() async {
        final before = _knownChats.keys.toSet();
        bool changed() {
          final now = _knownChats.keys.toSet();
          return now.length != before.length || !now.containsAll(before);
        }

        final deadline = DateTime.now().add(wait);
        try {
          while (true) {
            final left = deadline.difference(DateTime.now());
            final seconds = min(25, max(0, (left.inMilliseconds + 500) ~/ 1000)); // rounded
            await _pollUpdates(timeoutSeconds: seconds);
            if (changed()) break;
            if (seconds == 0 || !DateTime.now().isBefore(deadline)) break;
          }
        } catch (e) {
          throw _readError(e, 'getUpdates');
        }
        return _knownChats.values.toList();
      });

  // ---------------------------------------------------------------------
  // Self-test (A6)
  // ---------------------------------------------------------------------

  /// The last HTTP status and Telegram description seen in an error, so the
  /// self-test can say WHY a step failed.
  (int?, String)? _lastHttp;

  void _noteHttp(Object e) {
    if (e is DioException) {
      final data = e.response?.data;
      final description = data is Map ? '${data['description'] ?? ''}' : '';
      _lastHttp = (e.response?.statusCode, description.toLowerCase());
    }
  }

  /// Test seam: changes the downloaded bytes, to prove the compare step.
  @visibleForTesting
  List<int> Function(List<int> bytes)? debugAlterSelfTestDownload;

  static const String selfTestFileName = 'keepcrate-check.txt';

  @override
  Future<SelfTestResult> selfTest({void Function(SelfTestStep step)? onStep}) async {
    Directory? dir;
    TgFile? uploaded;
    try {
      final data = Kcrt.randomBytes(4096);
      final want = hash.sha256.convert(data);

      // 1. Upload, through the normal v2 path.
      onStep?.call(SelfTestStep.upload);
      _lastHttp = null;
      try {
        dir = await Directory.systemTemp.createTemp('kc_check');
        final local = File('${dir.path}${Platform.pathSeparator}$selfTestFileName');
        await local.writeAsBytes(data, flush: true);
        uploaded = await uploadFile(local.path, '/');
      } catch (e) {
        return SelfTestResult(ok: false, failedAt: SelfTestStep.upload, message: _selfTestMessage(SelfTestStep.upload, e));
      }

      // 2. Download.
      onStep?.call(SelfTestStep.download);
      _lastHttp = null;
      List<int> back;
      try {
        final b = BytesBuilder(copy: false);
        await for (final chunk in streamFile(uploaded)) {
          b.add(chunk);
        }
        back = b.toBytes();
        back = debugAlterSelfTestDownload?.call(back) ?? back;
      } catch (e) {
        final message = _selfTestMessage(SelfTestStep.download, e);
        return await _failAfterUpload(uploaded, SelfTestStep.download, message);
      }

      // 3. Compare.
      onStep?.call(SelfTestStep.compare);
      if (hash.sha256.convert(back) != want) {
        return await _failAfterUpload(uploaded, SelfTestStep.compare, _selfTestMessage(SelfTestStep.compare, null));
      }

      // 4. Clean up, through the normal safe delete.
      onStep?.call(SelfTestStep.cleanup);
      _lastHttp = null;
      try {
        await deleteFile(uploaded);
      } catch (e) {
        return SelfTestResult(
            ok: false,
            failedAt: SelfTestStep.cleanup,
            message: _selfTestMessage(SelfTestStep.cleanup, e),
            leftTestFile: true);
      }
      return const SelfTestResult(ok: true);
    } catch (e) {
      // Never throws (contract).
      _log('self-test: ${e.runtimeType}');
      return SelfTestResult(
          ok: false,
          failedAt: uploaded == null ? SelfTestStep.upload : SelfTestStep.cleanup,
          message: _selfTestMessage(SelfTestStep.upload, e),
          leftTestFile: uploaded != null);
    } finally {
      try {
        await dir?.delete(recursive: true);
      } catch (_) {}
    }
  }

  /// A later step failed: still try to remove the test file.
  Future<SelfTestResult> _failAfterUpload(TgFile uploaded, SelfTestStep step, String message) async {
    var left = false;
    try {
      await deleteFile(uploaded);
    } catch (_) {
      left = true;
    }
    return SelfTestResult(ok: false, failedAt: step, message: message, leftTestFile: left);
  }

  /// Plain text for a failed self-test step (copy style K12: what happened,
  /// the cause, what to do). Never holds the token or raw error text.
  String _selfTestMessage(SelfTestStep step, Object? e) {
    final http = _lastHttp;
    final code = http?.$1;
    final description = http?.$2 ?? '';
    final network = (e is DriveReadException && e.problem == DriveReadProblem.network) ||
        (e is DriveWriteException && e.detail.contains('connectionError')) ||
        (http == null && e is DriveWriteException && e.detail.contains('network')) ||
        (e is DioException && e.response == null);
    if (network && code == null) {
      return 'Keepcrate cannot connect to Telegram. Make sure that this device is online, then try again.';
    }
    if (code == 401) {
      return 'Telegram did not accept the bot token. Make a new bot token in BotFather, then try again.';
    }
    if (code == 429) {
      return 'Telegram asks Keepcrate to wait. Wait one minute, then try again.';
    }
    if (description.contains('chat not found')) {
      return 'Telegram cannot find this chat. Make sure that the bot is in the chat, then try again.';
    }
    if (code == 403 ||
        description.contains('not enough rights') ||
        description.contains('administrator') ||
        description.contains('not a member') ||
        description.contains('have no rights')) {
      if (step == SelfTestStep.cleanup) {
        return 'Telegram did not let the bot delete the test file. The bot cannot delete messages in this chat. '
            'Delete the file "keepcrate-check.txt" from the file list.';
      }
      return 'Telegram did not accept the test file. The bot cannot post in this chat. '
          'Give the bot the right to post messages, then try again.';
    }
    switch (step) {
      case SelfTestStep.upload:
        if (e is DriveWriteException) return e.userMessage;
        return 'Telegram did not accept the test file. Try again in one minute.';
      case SelfTestStep.download:
        return 'Keepcrate cannot download the test file from Telegram. Try again in one minute.';
      case SelfTestStep.compare:
        return 'The test file from Telegram is different from the file that Keepcrate sent. '
            'Try again. If this occurs again, use a different chat.';
      case SelfTestStep.cleanup:
        return 'Keepcrate cannot delete the test file. Delete the file "keepcrate-check.txt" from the file list.';
    }
  }

  @override
  Future<DriveProbe> probeDrive() async {
    final look = await _lookup();
    final loc = look.loc;
    if (loc == null) {
      // S7: a pin that isn't ours, and no record of a list here: the chat
      // can't be called empty.
      return DriveProbe(look.foreignPin ? DriveKind.foreignPin : DriveKind.empty);
    }
    final bytes = await _downloadList(loc);
    final guard = _guard(look.pointer);
    PartHeader header;
    try {
      header = Kcrt.readHeader(bytes);
    } on KcrtException catch (e) {
      if (e.problem == KcrtProblem.notKcrt) {
        if (guard != null && guard.format >= 2) {
          throw DriveReadException(DriveReadProblem.tampered, 'non-KCRT list where a v2 drive was');
        }
        return const DriveProbe(DriveKind.legacyV1);
      }
      throw DriveReadException(DriveReadProblem.locked, 'list header damaged: ${e.problem.name}');
    }
    if (header.kind != KcrtKind.fileList) {
      throw DriveReadException(DriveReadProblem.locked, 'list blob is not a file list');
    }
    _checkKeyId(header, guard);
    return DriveProbe(DriveKind.v2, keyId: header.keyId);
  }

  static String _hex(List<int> b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

  /// S1: once this device knows the chat holds a v2 drive made with key id
  /// K, a list made with any other key is refused.
  void _checkKeyId(PartHeader header, IndexPointer? guard) {
    if (guard != null && guard.format >= 2 && guard.keyIdHex != null && _hex(header.keyId) != guard.keyIdHex) {
      throw DriveReadException(DriveReadProblem.tampered, 'list key id differs from the one this device saved');
    }
  }

  // ---------------------------------------------------------------------
  // File list
  // ---------------------------------------------------------------------

  /// Where the current file list is: the pinned Keepcrate list, else the
  /// list this device saved last IN THIS CHAT. Also returns what this device
  /// knows about the chat's drive (the pointer), used to refuse downgrades.
  Future<_Lookup> _lookup() async {
    _requireChat();
    final pointer = await _pointers.loadFor(_chatId);
    if (pointer != null && pointer.format >= 2) _knownV2 = true;
    var foreignPin = false;
    try {
      final chatResponse = await _dio.get('$_baseUrl/getChat', queryParameters: {'chat_id': _chatId});
      final pinned = chatResponse.data['result']['pinned_message'];
      final doc = pinned is Map ? pinned['document'] : null;
      if (doc is Map && (doc['file_name'] == _v1ListName || doc['file_name'] == _v2ListName)) {
        return _Lookup(_Located(doc['file_id'] as String, pinned['message_id'] as int, pinnedHere: true),
            pointer: pointer);
      }
      foreignPin = pinned is Map;
    } catch (e) {
      throw _readError(e, 'getChat');
    }
    // The pinned message may be someone else's newer pin. Fall back to where
    // this device last saved the list.
    if (pointer == null) return _Lookup(null, pointer: null, foreignPin: foreignPin);
    return _Lookup(_Located(pointer.fileId, pointer.messageId, pinnedHere: false), pointer: pointer);
  }

  Future<Uint8List> _downloadList(_Located loc) async {
    try {
      return await _downloadBytes(loc.fileId);
    } catch (e) {
      final err = _readError(e, 'download index');
      // A list that Telegram no longer has is "missing", not "access".
      if (err.problem == DriveReadProblem.access) {
        throw DriveReadException(DriveReadProblem.missing, err.detail);
      }
      throw err;
    }
  }

  /// Reads the file list (v1 or v2).
  ///
  /// Returns `[]` only for a drive that has never had a file list (no pinned
  /// list in the chat and none remembered on this device). Every other
  /// failure throws [DriveReadException], so callers can never mistake a
  /// failed read for an empty drive.
  @override
  Future<List<TgFile>> listFiles() async {
    final look = await _lookup();
    final loc = look.loc;
    if (loc == null) {
      _lastRead = null;
      if (look.foreignPin) {
        throw DriveReadException(DriveReadProblem.foreignPin, 'foreign pin and no remembered list');
      }
      if (_knownV2) {
        throw DriveReadException(DriveReadProblem.missing, 'a v2 list was read here before');
      }
      return []; // A new drive: nothing has ever been saved.
    }
    final decoded = await _decodeList(await _downloadList(loc), guard: _guard(look.pointer));
    if (decoded.isV2) {
      _knownV2 = true;
      _knownKeyIdHex = decoded.keyIdHex;
      _highestVersion = max(_highestVersion, decoded.version);
      await _ratchetPointer(look.pointer, loc, decoded);
    }
    _lastRead = _ListState(loc.messageId,
        isV2: decoded.isV2,
        history: decoded.history,
        pinnedHere: loc.pinnedHere,
        version: decoded.version);
    final carried = decoded.legacyKey;
    if (carried != null && _legacyKey == null) {
      _adoptedLegacyKey = carried;
    } else {
      carried?.fillRange(0, carried.length, 0);
    }
    return decoded.files;
  }

  /// N1: after a verified v2 read, remember this chat as a v2 drive with
  /// this key id and the highest version seen, so read-only devices (and
  /// ones set up by restore) are guarded too. Written only when it changes.
  Future<void> _ratchetPointer(IndexPointer? p, _Located loc, _DecodedList decoded) async {
    final version = max(_highestVersion, p != null && p.format >= 2 ? p.listVersion : 0);
    if (p != null &&
        p.format >= 2 &&
        p.chatId == _chatId &&
        p.keyIdHex == decoded.keyIdHex &&
        p.listVersion >= version &&
        p.messageId == loc.messageId) {
      return;
    }
    await _pointers.save(IndexPointer(
      messageId: loc.messageId,
      fileId: loc.fileId,
      chatId: _chatId,
      format: 2,
      keyIdHex: decoded.keyIdHex,
      listVersion: version,
    ));
  }

  /// Decrypts and parses a file list. KCRT bytes are a v2 list (master key);
  /// anything else is a v1 list (legacy key, or pre-encryption plain JSON).
  /// Throws [DriveReadProblem.locked] when the bytes don't open with the
  /// keys this client holds, or are damaged, and [DriveReadProblem.tampered]
  /// when [guard] (this device's record of the chat) says the drive is v2
  /// and the list is not a v2 list with that key id and at least that
  /// version (S1: no downgrade, no forged plain list, no rollback).
  Future<_DecodedList> _decodeList(Uint8List bytes, {IndexPointer? guard}) async {
    final v2Guard = guard != null && guard.format >= 2;
    PartHeader? header;
    try {
      header = Kcrt.readHeader(bytes);
    } on KcrtException catch (e) {
      if (e.problem != KcrtProblem.notKcrt) {
        throw DriveReadException(DriveReadProblem.locked, 'list header damaged: ${e.problem.name}');
      }
    }

    if (header == null && v2Guard) {
      throw DriveReadException(DriveReadProblem.tampered, 'non-KCRT list where a v2 drive was');
    }

    if (header != null) {
      if (header.kind != KcrtKind.fileList) {
        throw DriveReadException(DriveReadProblem.locked, 'blob is not a file list');
      }
      _checkKeyId(header, guard);
      final master = _keys?.masterKey;
      if (master == null) {
        throw DriveReadException(DriveReadProblem.locked, 'v2 list needs the master key');
      }
      final OpenedPart opened;
      final masterCopy = Uint8List.fromList(master);
      try {
        opened = await Kcrt.decrypt(masterKey: masterCopy, blob: bytes);
      } on KcrtException catch (e) {
        throw DriveReadException(DriveReadProblem.locked, 'v2 list: ${e.problem.name}');
      } finally {
        masterCopy.fillRange(0, masterCopy.length, 0);
      }
      final _DecodedList decoded;
      try {
        final value = jsonDecode(utf8.decode(opened.plaintext)) as Map<String, dynamic>;
        final files = (value['files'] as List).map((e) => TgFile.fromJson(e as Map<String, dynamic>)).toList();
        final history = List<int>.from(value['history'] as List? ?? const []);
        final legacyText = value['legacyKeyB64'];
        Uint8List? legacy;
        if (legacyText is String) {
          legacy = base64Decode(legacyText);
          if (legacy.length != 32) legacy = null;
        }
        final version = value['version'] is int ? value['version'] as int : 0;
        decoded = _DecodedList(files,
            isV2: true, history: history, legacyKey: legacy, version: version, keyIdHex: _hex(header.keyId));
      } catch (e) {
        throw DriveReadException(DriveReadProblem.locked, 'v2 list malformed: ${e.runtimeType}');
      }
      if (v2Guard && decoded.version < guard.listVersion) {
        decoded.legacyKey?.fillRange(0, 32, 0);
        throw DriveReadException(DriveReadProblem.tampered,
            'list version ${decoded.version} is older than ${guard.listVersion} (rollback)');
      }
      return decoded;
    }

    // v1. A plain (unencrypted) JSON list is accepted only with a legacy key
    // set, i.e. by someone who could open the old drive anyway (S1c).
    final legacyKey = _legacyKey;
    final list = LegacyV1.decodeList(bytes, legacyKey, allowPlain: legacyKey != null);
    if (list == null) {
      throw DriveReadException(DriveReadProblem.locked, 'v1 index did not decrypt or parse');
    }
    try {
      final files = list.map((e) => TgFile.fromJson(e as Map<String, dynamic>)).toList();
      return _DecodedList(files, isV2: false, history: const []);
    } catch (e) {
      throw DriveReadException(DriveReadProblem.locked, 'v1 index entries malformed: ${e.runtimeType}');
    }
  }

  /// Saves a new (v2) file list without ever risking the old one:
  /// 1. send the new list as a new message,
  /// 2. download it again and check it decrypts to exactly what was written,
  /// 3. pin it and remember where it is on this device,
  /// 4. unpin the list it replaces,
  /// 5. layer 2: keep the newest [keepLists] v2 lists; delete older v2
  ///    lists best-effort. A v1 list is never deleted.
  /// A pin that is not a Keepcrate file list is never unpinned or deleted.
  Future<void> _saveIndex(List<TgFile> files, {bool retireOld = true}) async {
    final keys = _keys;
    if (keys == null) {
      throw DriveWriteException(
          'Your drive is locked. Unlock it, then try again. Keepcrate did not change anything.', 'no master key');
    }
    final previous = _lastRead;

    // v2 lists this one replaces, newest first. Only ids read from a
    // verified v2 list ever enter this history.
    final older = <int>[];
    if (previous != null && previous.isV2) {
      for (final id in [previous.messageId, ...previous.history]) {
        if (!older.contains(id)) older.add(id);
      }
    }
    final history = older.take(keepLists - 1).toList();
    final retire = older.skip(keepLists - 1).toList();
    final saved = await _pointers.loadFor(_chatId);
    final version =
        [previous?.version ?? 0, _highestVersion, if (saved != null && saved.format >= 2) saved.listVersion].reduce(max) +
            1;

    final Uint8List blob;
    final String keyIdHex;
    final masterCopy = Uint8List.fromList(keys.masterKey);
    try {
      // Only while old v1 entries remain (S2 drops it after migration).
      final legacy = files.any((f) => !f.isV2) ? _legacyKey : null;
      final plain = utf8.encode(jsonEncode({
        'kind': 'keepcrate-file-list',
        'files': files.map((e) => e.toJson()).toList(),
        'history': history,
        // Increases by 1 per save; this device refuses an older one (S1).
        'version': version,
        // The v1 key travels inside the list (encrypted with the master key),
        // so the 24 words alone open old v1 files after a reinstall.
        if (legacy != null) 'legacyKeyB64': base64Encode(legacy),
      }));
      blob = await Kcrt.encrypt(
        masterKey: masterCopy,
        kind: KcrtKind.fileList,
        fileUid: Kcrt.randomBytes(16),
        partIndex: 0,
        partCount: 1,
        plaintext: plain,
      );
      keyIdHex = _hex(await Kcrt.keyId(masterCopy));
    } catch (e) {
      throw DriveWriteException(
          'Keepcrate could not save your file list. The previous list is unchanged.', 'encrypt: ${e.runtimeType}');
    } finally {
      masterCopy.fillRange(0, masterCopy.length, 0);
    }

    // 1. Send the new list.
    final int newMessageId;
    final String newFileId;
    try {
      final response = await _sendDocument(blob, _v2ListName);
      final result = response.data['result'];
      newMessageId = result['message_id'] as int;
      newFileId = result['document']['file_id'] as String;
    } catch (e) {
      throw DriveWriteException(
          'Keepcrate could not save your file list. The previous list is unchanged.', _redact('send: $e'));
    }

    // 2. Read it back and verify.
    try {
      final back = await _decodeList(await _downloadBytes(newFileId));
      final wrote = files.map((f) => f.id).toList();
      final read = back.files.map((f) => f.id).toList();
      if (!back.isV2 || back.version != version || wrote.length != read.length || !wrote.every(read.contains)) {
        throw StateError('read-back mismatch: wrote ${wrote.length}, read ${read.length}');
      }
    } catch (e) {
      throw DriveWriteException(
          'Keepcrate could not check the new file list. The previous list is unchanged.', _redact('verify: $e'));
    }

    // 3. Pin the verified list and remember it on this device.
    try {
      await _dio.get('$_baseUrl/pinChatMessage', queryParameters: {
        'chat_id': _chatId,
        'message_id': newMessageId,
        'disable_notification': 'true',
      });
    } catch (e) {
      // Not fatal: the pointer below still finds it.
      _log('Pinning the new file list failed: $e');
    }
    await _pointers.save(IndexPointer(
      messageId: newMessageId,
      fileId: newFileId,
      chatId: _chatId,
      format: 2,
      keyIdHex: keyIdHex,
      listVersion: version,
    ));
    _knownV2 = true;
    _knownKeyIdHex = keyIdHex;
    _highestVersion = max(_highestVersion, version);
    _lastRead = _ListState(newMessageId, isV2: true, history: history, pinnedHere: true, version: version);

    // 4. Unpin only the list this save replaced.
    if (previous != null && previous.messageId != newMessageId) {
      try {
        await _dio.get('$_baseUrl/unpinChatMessage', queryParameters: {
          'chat_id': _chatId,
          'message_id': previous.messageId,
        });
      } catch (e) {
        _log('Unpinning the old file list failed (harmless): $e');
      }
    }

    // 5. Layer 2 retention, best-effort, only after the new list is safe.
    // Message ids only mean something in the chat they came from: when the
    // previous list was found through this device's remembered pointer
    // rather than this chat's pin, nothing is deleted.
    for (final id in (retireOld && previous != null && previous.pinnedHere) ? retire : const <int>[]) {
      if (id == newMessageId) continue;
      try {
        await _dio.get('$_baseUrl/deleteMessage', queryParameters: {'chat_id': _chatId, 'message_id': id});
      } catch (e) {
        _log('Deleting an old file list failed (harmless): $e');
      }
    }
  }

  // ---------------------------------------------------------------------
  // Upload / delete
  // ---------------------------------------------------------------------

  // ---------------------------------------------------------------------
  // Drive tools (Round 4, v2/drive_tools_api.dart)
  // ---------------------------------------------------------------------

  @override
  Future<MigrationReport> migrateLegacyFiles({void Function(ToolProgress p)? onProgress, ToolCancel? cancel}) async {
    if (_keys == null) {
      throw DriveWriteException('Your drive is locked. Unlock it, then try again. Keepcrate did not change anything.', 'no master key');
    }
    final report = await runMigration(_MigrationHost(this), onProgress: onProgress, cancel: cancel);
    return report;
  }

  @override
  Future<ExportReport> exportAll(String folderPath,
      {void Function(ToolProgress p)? onProgress, ToolCancel? cancel}) async {
    final files = await listFiles();
    return runExport(files, (f) => streamFile(f), folderPath, onProgress: onProgress, cancel: cancel);
  }

  @override
  Future<void> saveRebuiltList(List<TgFile> keep) async {
    if (_keys == null) {
      throw DriveWriteException('Your drive is locked. Unlock it, then try again. Keepcrate did not change anything.', 'no master key');
    }
    for (final f in keep) {
      if (!f.isV2 || f.fileUid == null || f.chunkFileIds.length != f.totalChunks) {
        throw ArgumentError('saveRebuiltList takes complete v2 entries only');
      }
    }
    final ids = keep.map((f) => f.id).toSet();
    if (ids.length != keep.length) throw ArgumentError('duplicate file ids');
    await _withIndexLock(() async {
      // Learn where the current list is, if it can be read at all (the
      // usual reason to rebuild is that it can't). Either way the rebuilt
      // list is a normal verified save with a higher version, and no old
      // list is deleted.
      try {
        await listFiles();
      } on DriveReadException {
        _lastRead = null;
      }
      await _saveIndex(List.of(keep), retireOld: false);
    });
  }

  @override
  Future<RebuildReport> scanForRebuild({
    required String scratchChatId,
    int firstMessageId = 1,
    void Function(ScanProgress p)? onProgress,
    ToolCancel? cancel,
  }) async {
    _requireChat();
    final keys = _keys;
    if (keys == null) {
      throw DriveReadException(DriveReadProblem.locked, 'rebuild needs the master key');
    }
    if (scratchChatId.trim().isEmpty || scratchChatId.trim() == _chatId.trim()) {
      throw ArgumentError('The check needs the private chat with your bot. It must not be the chat that holds your drive.');
    }
    final transport = BotRebuildTransport(
      dio: _dio,
      botToken: _botToken,
      driveChatId: _chatId,
      scratchChatId: scratchChatId,
      download: _downloadBytes, // the transport maps 429 and redacts errors
    );
    final last = await _highestKnownMessageId();
    return DriveRebuilder(transport: transport, masterKey: keys.masterKey).scan(
      firstMessageId: firstMessageId,
      lastMessageId: max(last, firstMessageId - 1),
      extraAfterLast: rebuildExtraIds,
      onProgress: onProgress,
      cancel: cancel,
    );
  }

  /// Ids past the highest known one that the scan keeps checking before it
  /// gives up (parts sent after the last list save, e.g. a failed upload).
  static const int rebuildExtraIds = 100;

  /// The highest message id this device knows in the drive chat: the pinned
  /// message, the remembered list, and (when the list still reads) the
  /// list's history and every file part.
  Future<int> _highestKnownMessageId() async {
    var best = 0;
    final p = await _pointers.loadFor(_chatId);
    if (p != null) best = max(best, p.messageId);
    try {
      final chat = await _dio.get('$_baseUrl/getChat', queryParameters: {'chat_id': _chatId});
      final pinned = chat.data['result']['pinned_message'];
      if (pinned is Map && pinned['message_id'] is int) best = max(best, pinned['message_id'] as int);
    } catch (_) {}
    try {
      for (final f in await listFiles()) {
        for (final id in f.chunkMessageIds) {
          best = max(best, id);
        }
      }
      final last = _lastRead;
      if (last != null) best = [best, last.messageId, ...last.history].reduce(max);
    } catch (_) {}
    return best;
  }

  /// Encrypts (off the UI isolate) and sends one file's parts in KCRT v2.
  /// Saves no list: the caller does. [id] and [uploadedAt] let a migrated
  /// file keep its identity.
  Future<TgFile> _uploadParts({
    required DriveKeys keys,
    required int size,
    required Future<Uint8List> Function(int offset, int length) read,
    required String name,
    required String virtualPath,
    required String mimeType,
    required String modified,
    String? id,
    DateTime? uploadedAt,
    void Function(double progress)? onProgress,
  }) async {
    final partSize = _partPlainSize;
    final partCount = size == 0 ? 1 : (size + partSize - 1) ~/ partSize;
    final uid = Kcrt.randomBytes(16);
    final uidHex = _hex(uid);

    final messageIds = <int>[];
    final fileIds = <String>[];
    final uniqueIds = <String>[];
    for (var i = 0; i < partCount; i++) {
      // A lock (clearKeys) wipes the key in place; never keep encrypting
      // with a key that may now be zeros.
      if (!identical(_keys, keys)) {
        throw DriveWriteException(
            'Keepcrate locked, so the upload stopped. Unlock Keepcrate, then upload the file again.', 'keys changed');
      }
      final masterCopy = Uint8List.fromList(keys.masterKey);
      final length = min(partSize, size - i * partSize);
      final Uint8List plain;
      final Uint8List blob;
      try {
        plain = await read(i * partSize, length);
        if (plain.length != length) {
          throw DriveWriteException('The upload stopped because the file changed while Keepcrate read it. Upload the file again.',
              'short read part $i: ${plain.length}/$length');
        }
        blob = await kcrtEncryptInBackground(
          masterKey: masterCopy,
          kind: KcrtKind.filePart,
          fileUid: uid,
          partIndex: i,
          partCount: partCount,
          plaintext: plain,
          metadata: i == 0
              ? {'name': name, 'path': virtualPath, 'mime': mimeType, 'size': size, 'modified': modified}
              : null,
        );
      } finally {
        masterCopy.fillRange(0, masterCopy.length, 0);
      }

      final Response response;
      try {
        response = await _sendDocument(blob, '$uidHex.$i.kcrt', onProgress: (p) {
          onProgress?.call((i + p) / partCount);
        });
      } on DioException catch (e) {
        _noteHttp(e);
        final data = e.response?.data;
        final description = data is Map ? data['description'] : null;
        throw DriveWriteException(
            'The upload failed (${_redact(description ?? "no connection to Telegram")}). '
                'Your file list is unchanged.',
            _redact('part $i: ${e.type.name}'));
      }
      final doc = response.data['result']['document'];
      messageIds.add(response.data['result']['message_id'] as int);
      fileIds.add(doc['file_id'] as String);
      uniqueIds.add('${doc['file_unique_id'] ?? ''}');
    }

    return TgFile(
      id: id ?? uidHex,
      name: name,
      size: size,
      path: virtualPath,
      mimeType: mimeType,
      uploadedAt: uploadedAt ?? DateTime.now(),
      isChunked: partCount > 1,
      totalChunks: partCount,
      chunkMessageIds: messageIds,
      chunkFileIds: fileIds,
      fileId: fileIds.first,
      formatVersion: 2,
      fileUid: uidHex,
      partPlainSize: partSize,
      chunkFileUniqueIds: uniqueIds,
    );
  }

  @override
  Future<TgFile> uploadFile(
    String localPath,
    String virtualPath, {
    void Function(double progress)? onProgress,
  }) async {
    // Safe writes: read the current list FIRST. If it can't be read, stop
    // before sending anything, so a failed read can never become a one-file
    // list that hides every other file.
    try {
      await listFiles();
    } on DriveReadException catch (e) {
      throw DriveWriteException('Upload stopped: ${e.userMessage}', e.detail);
    }
    final keys = _keys;
    if (keys == null) {
      throw DriveWriteException(
          'Your drive is locked, so Keepcrate did not send anything. Unlock the drive, then upload the file again.',
          'no master key');
    }

    final file = File(localPath);
    if (!await file.exists()) {
      throw DriveWriteException('The upload stopped. Keepcrate cannot find the file on this device.', 'no such file');
    }
    final name = localPath.split(Platform.isWindows ? '\\' : '/').last;
    final size = await file.length();
    final raf = await file.open(mode: FileMode.read);
    final TgFile tgFile;
    try {
      tgFile = await _uploadParts(
        keys: keys,
        size: size,
        // Read just this part (B-11): never the whole file.
        read: (offset, length) async {
          await raf.setPosition(offset);
          return raf.read(length);
        },
        name: name,
        virtualPath: virtualPath,
        mimeType: _getMimeType(name),
        modified: (await file.lastModified()).toUtc().toIso8601String(),
        onProgress: onProgress,
      );
    } finally {
      await raf.close();
    }

    // Re-read the list right before saving (it may have changed during a
    // long upload), then save it plus the new file, one save at a time.
    try {
      await _withIndexLock(() async {
        final List<TgFile> latest;
        try {
          latest = await listFiles();
        } on DriveReadException catch (e) {
          throw DriveWriteException(e.userMessage, e.detail);
        }
        await _saveIndex([...latest, tgFile]);
      });
    } on DriveWriteException catch (e) {
      throw DriveWriteException(
          'Keepcrate sent ${tgFile.name} to Telegram, but it could not update your file list. '
          'Your other files are safe. Upload the file again.',
          e.detail);
    }
    return tgFile;
  }

  @override
  Future<void> deleteFile(TgFile file) async {
    // Safe writes, in this order:
    // 1. read the list (stop if that fails),
    // 2. save the list without this file (verified),
    // 3. only then delete the file's messages.
    // If step 3 fails, the bytes stay in the chat as an orphan: nothing the
    // user still sees is lost.
    final messageIds = await _withIndexLock(() async {
      final List<TgFile> currentFiles;
      try {
        currentFiles = await listFiles();
      } on DriveReadException catch (e) {
        throw DriveWriteException('Delete stopped: ${e.userMessage}', e.detail);
      }
      // S1d: the message ids to delete come from the freshly read, verified
      // list, never from the caller's copy of the entry.
      final listed = currentFiles.where((f) => f.id == file.id).toList();
      if (listed.isEmpty) {
        throw DriveWriteException(
            'The delete stopped because that file is not in your file list now. Keepcrate did not change anything.',
            'id not listed');
      }
      final remaining = currentFiles.where((f) => f.id != file.id).toList();
      await _saveIndex(remaining);
      return listed.first.chunkMessageIds;
    });

    for (final msgId in messageIds) {
      try {
        await _dio.get('$_baseUrl/deleteMessage', queryParameters: {
          'chat_id': _chatId,
          'message_id': msgId,
        });
      } catch (e) {
        _log('Failed to delete message $msgId from chat: $e');
      }
    }
  }

  // ---------------------------------------------------------------------
  // Reading file bytes
  // ---------------------------------------------------------------------

  /// Streams plaintext bytes [startByte]..[endByte] (inclusive) of [file].
  /// Ends past the file are clamped. Each needed part is downloaded whole
  /// (never with an HTTP Range header: Telegram does not document Range on
  /// its file endpoint, B-14) and only the requested slice is returned.
  @override
  Stream<List<int>> streamFile(TgFile file, {int? startByte, int? endByte}) async* {
    if (file.size <= 0) return;
    final start = max(0, startByte ?? 0);
    final end = min(endByte ?? file.size - 1, file.size - 1);
    if (start > end) return;

    // An old single-part v1 file holds the whole file in one part.
    final partSize = (!file.isV2 && !file.isChunked) ? file.size : file.effectivePartSize;
    final firstPart = start ~/ partSize;
    final lastPart = end ~/ partSize;
    if (lastPart >= file.chunkFileIds.length && !(file.chunkFileIds.isEmpty && file.fileId != null)) {
      throw DriveReadException(DriveReadProblem.locked, 'file entry has fewer parts than its size needs');
    }

    for (var p = firstPart; p <= lastPart; p++) {
      final partStart = p * partSize;
      final from = max(start, partStart) - partStart;
      final to = min(end, partStart + partSize - 1) - partStart;
      final slice = file.isV2 ? await _v2Slice(file, p, from, to) : await _v1Slice(file, p, from, to);
      const piece = 256 * 1024;
      for (var o = 0; o < slice.length; o += piece) {
        yield Uint8List.sublistView(slice, o, min(o + piece, slice.length));
      }
    }
  }

  String _partFileId(TgFile file, int part) =>
      file.chunkFileIds.isNotEmpty ? file.chunkFileIds[part] : file.fileId!;

  Future<Uint8List> _cachedPart(String key, Future<Uint8List> Function() load) {
    if (_partCacheKey == key && _partCache != null) return _partCache!;
    final future = load();
    _partCacheKey = key;
    _partCache = future;
    future.then((_) {}, onError: (_) {
      if (identical(_partCache, future)) _dropPartCache();
    });
    return future;
  }

  Future<Uint8List> _v2Slice(TgFile file, int part, int from, int to) async {
    final keys = _keys;
    if (keys == null) {
      throw DriveReadException(DriveReadProblem.locked, 'v2 file needs the master key');
    }
    final fileId = _partFileId(file, part);
    final plain = await _cachedPart('v2:$fileId', () async {
      final Uint8List blob;
      try {
        blob = await _downloadBytes(fileId);
      } catch (e) {
        throw _readError(e, 'download part $part');
      }
      final OpenedPart opened;
      final masterCopy = Uint8List.fromList(keys.masterKey);
      try {
        opened = await kcrtDecryptInBackground(masterKey: masterCopy, blob: blob);
      } on KcrtException catch (e) {
        throw DriveReadException(DriveReadProblem.locked, 'part $part: ${e.problem.name}');
      } finally {
        masterCopy.fillRange(0, masterCopy.length, 0);
      }
      final h = opened.header;
      final expectedLength = min(file.effectivePartSize, file.size - part * file.effectivePartSize);
      if (h.kind != KcrtKind.filePart ||
          h.fileUidHex != file.fileUid ||
          h.partIndex != part ||
          h.partCount != file.totalChunks ||
          h.plainLength != expectedLength) {
        throw DriveReadException(DriveReadProblem.locked, 'part $part does not belong to this file entry');
      }
      return opened.plaintext;
    });
    return Uint8List.sublistView(plain, from, to + 1);
  }

  Future<Uint8List> _v1Slice(TgFile file, int part, int from, int to) async {
    final ivText = file.isChunked
        ? (file.chunkIvs != null && file.chunkIvs!.length > part ? file.chunkIvs![part] : null)
        : file.iv;
    final encrypted = file.iv != null || (file.chunkIvs != null && file.chunkIvs!.isNotEmpty);
    if (!encrypted && _knownV2) {
      // S1e: an entry claiming to be unencrypted would make the app serve
      // whatever bytes it points at; on a v2 drive that is refused.
      throw DriveReadException(DriveReadProblem.tampered, 'unencrypted v1 entry refused on a v2 drive');
    }
    final legacy = _legacyKey;
    if (encrypted && (legacy == null || ivText == null)) {
      throw DriveReadException(DriveReadProblem.locked, 'old-format (v1) file needs the old PIN key');
    }
    final fileId = _partFileId(file, part);
    final raw = await _cachedPart('v1:$fileId', () async {
      try {
        return await _downloadBytes(fileId);
      } catch (e) {
        throw _readError(e, 'download part $part');
      }
    });
    if (to >= raw.length) {
      throw DriveReadException(DriveReadProblem.locked, 'v1 part $part is shorter than expected');
    }
    if (!encrypted) return Uint8List.sublistView(raw, from, to + 1);
    final key = Uint8List.fromList(legacy!);
    final iv = base64Decode(ivText!);
    try {
      return await legacyDecryptSliceInBackground(raw, key, iv, from, to);
    } finally {
      key.fillRange(0, key.length, 0);
    }
  }

  // --- Helper Methods ---

  Future<Uint8List> _downloadBytes(String fileId) async {
    final fileResponse = await _dio.get('$_baseUrl/getFile', queryParameters: {'file_id': fileId});
    final filePath = fileResponse.data['result']['file_path'];
    final contentResponse = await _dio.get<List<int>>(
      '$_fileUrl/$filePath',
      options: Options(responseType: ResponseType.bytes),
    );
    final data = contentResponse.data;
    if (data == null) throw StateError('empty download');
    return data is Uint8List ? data : Uint8List.fromList(data);
  }

  Future<Response> _sendDocument(List<int> bytes, String filename, {void Function(double)? onProgress}) {
    final formData = FormData.fromMap({
      'chat_id': _chatId,
      'document': MultipartFile.fromBytes(bytes, filename: filename),
    });
    return _dio.post(
      '$_baseUrl/sendDocument',
      data: formData,
      onSendProgress: (sent, total) {
        if (total > 0) onProgress?.call(sent / total);
      },
    );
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

class _Lookup {
  _Lookup(this.loc, {required this.pointer, this.foreignPin = false});
  final _Located? loc;
  final IndexPointer? pointer;
  final bool foreignPin;
}

class _Located {
  _Located(this.fileId, this.messageId, {required this.pinnedHere});
  final String fileId;
  final int messageId;

  /// Found as this chat's pinned list (not via the remembered pointer).
  final bool pinnedHere;
}

class _ListState {
  _ListState(this.messageId,
      {required this.isV2, required this.history, required this.pinnedHere, required this.version});
  final int messageId;
  final int version;
  final bool isV2;
  final bool pinnedHere;

  /// v2 only: message ids of the older v2 lists kept in the chat, newest first.
  final List<int> history;
}

class _DecodedList {
  _DecodedList(this.files,
      {required this.isV2, required this.history, this.legacyKey, this.version = 0, this.keyIdHex});
  final int version;
  final String? keyIdHex;
  final List<TgFile> files;
  final bool isV2;
  final List<int> history;
  final Uint8List? legacyKey;
}

/// The storage steps [runMigration] needs, done with the client's private
/// helpers (same library).
class _MigrationHost implements MigrationHost {
  _MigrationHost(this.c);
  final BotTelegramClient c;

  @override
  Future<List<TgFile>> readList() => c.listFiles();

  @override
  Future<Uint8List> readAll(TgFile file) async {
    final b = BytesBuilder(copy: false);
    await for (final chunk in c.streamFile(file)) {
      b.add(chunk);
    }
    return b.toBytes();
  }

  @override
  Future<TgFile> uploadV2(Uint8List plain, TgFile like) {
    final keys = c._keys;
    if (keys == null) throw DriveWriteException('Your drive is locked.', 'no master key');
    return c._uploadParts(
      keys: keys,
      size: plain.length,
      read: (offset, length) async => Uint8List.sublistView(plain, offset, offset + length),
      name: like.name,
      virtualPath: like.path,
      mimeType: like.mimeType,
      modified: like.uploadedAt.toUtc().toIso8601String(),
      id: like.id,
      uploadedAt: like.uploadedAt,
    );
  }

  @override
  Future<bool> swapEntry(String oldId, TgFile replacement) => c._withIndexLock(() async {
        final current = await c.listFiles();
        final i = current.indexWhere((f) => f.id == oldId && !f.isV2);
        if (i < 0) return false;
        current[i] = replacement;
        await c._saveIndex(current);
        if (current.every((f) => f.isV2)) c._dropLegacyKey();
        return true;
      });

  @override
  Future<int> deleteMessages(List<int> messageIds) async {
    var left = 0;
    for (final id in messageIds) {
      try {
        await c._dio.get('${c._baseUrl}/deleteMessage', queryParameters: {'chat_id': c._chatId, 'message_id': id});
      } catch (e) {
        left++;
      }
    }
    return left;
  }
}
