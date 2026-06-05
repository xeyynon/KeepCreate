// Safe writes (MD/recovery_design.md, layer 1): a failed read must never
// become an empty drive, and no save may destroy the previous file list.
// These tests run BotTelegramClient against an in-memory fake of the Bot API.
// FakeTelegram is also used by test/storage_v2_test.dart.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as hash;
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:telegram_drive/core/crypto/drive_keys.dart';
import 'package:telegram_drive/core/telegram/bot_telegram_client.dart';
import 'package:telegram_drive/core/telegram/drive_errors.dart';

class FakeDoc {
  FakeDoc(this.name, this.bytes);
  final String name;
  final Uint8List bytes;
}

/// Minimal in-memory Bot API: documents, one pin list, deletes, updates.
class FakeTelegram extends Interceptor {
  final docs = <int, FakeDoc>{};
  final calls = <String>[];
  final unpinned = <int>[];
  final deleted = <int>[];

  /// Form fields (other than the file) of every sendDocument, e.g. caption.
  final sentFields = <Map<String, String>>[];

  /// getUpdates results, in update_id order. Updates below the requested
  /// offset are dropped, as Telegram does.
  final updates = <Map<String, dynamic>>[];
  final getUpdatesParams = <Map<String, dynamic>>[];

  int _next = 100;
  int? pinnedId;

  /// When true, the newest pin is a plain text message the user pinned.
  bool foreignPinNewest = false;
  bool networkDown = false;
  bool failNextSend = false;

  /// The next file list sent reads back as garbage once (its read-back
  /// verification fails).
  bool corruptNextListReadBack = false;
  int? _corruptId;

  int get sendCount => calls.where((c) => c == 'sendDocument').length;

  /// Message ids of the file lists currently in the chat, oldest first.
  List<int> listDocs(String name) =>
      (docs.entries.where((e) => e.value.name == name).map((e) => e.key).toList()..sort());

  Response _ok(RequestOptions o, dynamic data) =>
      Response(requestOptions: o, statusCode: 200, data: data);

  DioException _bad(RequestOptions o, int code, String description) => DioException(
        requestOptions: o,
        type: DioExceptionType.badResponse,
        response: Response(requestOptions: o, statusCode: code, data: {'ok': false, 'description': description}),
      );

  /// Adds a document as if someone had sent it, returns its message id.
  int addDoc(String name, List<int> bytes) {
    final id = _next++;
    docs[id] = FakeDoc(name, Uint8List.fromList(bytes));
    return id;
  }

  @override
  Future<void> onRequest(RequestOptions o, RequestInterceptorHandler h) async {
    final path = o.uri.path;
    final method = path.split('/').last;
    calls.add(path.contains('/file/bot') ? 'download' : method);

    if (networkDown) {
      return h.reject(DioException(requestOptions: o, type: DioExceptionType.connectionError));
    }

    if (path.contains('/file/bot')) {
      final id = int.parse(method.substring(1));
      final doc = docs[id];
      if (doc == null) return h.reject(_bad(o, 404, 'Not Found'));
      if (_corruptId == id) {
        _corruptId = null;
        return h.resolve(_ok(o, List<int>.filled(doc.bytes.length, 7)));
      }
      return h.resolve(_ok(o, doc.bytes));
    }

    switch (method) {
      case 'getChat':
        Map<String, dynamic>? pinned;
        if (foreignPinNewest) {
          pinned = {'message_id': 1, 'text': 'my own note'};
        } else if (pinnedId != null && docs.containsKey(pinnedId)) {
          pinned = {
            'message_id': pinnedId,
            'document': {'file_id': 'f$pinnedId', 'file_unique_id': 'u$pinnedId', 'file_name': docs[pinnedId]!.name},
          };
        }
        return h.resolve(_ok(o, {'result': {'id': -100, 'pinned_message': pinned}}));
      case 'getFile':
        final fid = o.queryParameters['file_id'] as String;
        final id = int.parse(fid.substring(1));
        if (!docs.containsKey(id)) return h.reject(_bad(o, 400, 'Bad Request: invalid file_id'));
        return h.resolve(_ok(o, {'result': {'file_path': fid}}));
      case 'sendDocument':
        if (failNextSend) {
          failNextSend = false;
          return h.reject(DioException(requestOptions: o, type: DioExceptionType.connectionError));
        }
        final form = o.data as FormData;
        sentFields.add({for (final f in form.fields) f.key: f.value});
        final part = form.files.first.value;
        final bytes = BytesBuilder(copy: false);
        await for (final chunk in part.finalize()) {
          bytes.add(chunk);
        }
        final id = addDoc(part.filename ?? 'file', bytes.takeBytes());
        if (corruptNextListReadBack && (part.filename ?? '').startsWith('drive_index')) {
          corruptNextListReadBack = false;
          _corruptId = id;
        }
        return h.resolve(_ok(o, {
          'result': {
            'message_id': id,
            'document': {'file_id': 'f$id', 'file_unique_id': 'u$id', 'file_name': part.filename},
          }
        }));
      case 'pinChatMessage':
        pinnedId = int.parse('${o.queryParameters['message_id']}');
        foreignPinNewest = false;
        return h.resolve(_ok(o, {'result': true}));
      case 'unpinChatMessage':
        unpinned.add(int.parse('${o.queryParameters['message_id']}'));
        return h.resolve(_ok(o, {'result': true}));
      case 'deleteMessage':
        final id = int.parse('${o.queryParameters['message_id']}');
        deleted.add(id);
        docs.remove(id);
        return h.resolve(_ok(o, {'result': true}));
      case 'getMe':
        return h.resolve(_ok(o, {'result': {'id': 1, 'is_bot': true, 'username': 'keepcrate_test_bot'}}));
      case 'sendMessage':
        return h.resolve(_ok(o, {'result': {'message_id': _next++}}));
      case 'getUpdates':
        getUpdatesParams.add(Map.of(o.queryParameters));
        final offset = int.tryParse('${o.queryParameters['offset'] ?? ''}');
        if (offset != null) updates.removeWhere((u) => (u['update_id'] as int) < offset);
        final limit = int.tryParse('${o.queryParameters['limit'] ?? ''}') ?? 100;
        return h.resolve(_ok(o, {'ok': true, 'result': updates.take(limit).toList()}));
    }
    return h.reject(DioException(requestOptions: o, message: 'fake: unhandled $method'));
  }
}

/// Test keys: the master key and the legacy (v1) key both come from [pin],
/// so a "different PIN" in these tests is a different master key too.
DriveKeys testKeys(String pin, {bool legacy = true}) => DriveKeys(
      masterKey: Uint8List.fromList(hash.sha256.convert(utf8.encode('master:$pin')).bytes),
      legacyKey: legacy ? Uint8List.fromList(hash.sha256.convert(utf8.encode(pin)).bytes) : null,
    );

BotTelegramClient _client(FakeTelegram tg, {String pin = '1234', IndexPointerStore? store}) {
  final dio = Dio()..interceptors.add(tg);
  final c = BotTelegramClient(dio: dio, pointerStore: store ?? MemoryIndexPointerStore());
  c.initialize('TOKEN', '-100');
  c.setKeys(testKeys(pin));
  return c;
}

late Directory _tmp;
String _localFile(String name, [int size = 1000]) {
  final f = File('${_tmp.path}${Platform.pathSeparator}$name')..writeAsBytesSync(List<int>.generate(size, (i) => i % 251));
  return f.path;
}

void main() {
  setUp(() => _tmp = Directory.systemTemp.createTempSync('kc_safe_writes'));
  tearDown(() => _tmp.deleteSync(recursive: true));

  test('a brand-new drive (no pinned list, nothing remembered) reads as empty', () async {
    final tg = FakeTelegram();
    expect(await _client(tg).listFiles(), isEmpty);
  });

  test('network failure throws instead of returning an empty drive', () async {
    final tg = FakeTelegram()..networkDown = true;
    await expectLater(
      _client(tg).listFiles(),
      throwsA(isA<DriveReadException>().having((e) => e.problem, 'problem', DriveReadProblem.network)),
    );
  });

  test('a different PIN reads as locked, not empty', () async {
    final tg = FakeTelegram();
    await _client(tg, pin: '1234').uploadFile(_localFile('a.txt'), '/');
    await expectLater(
      _client(tg, pin: '9999').listFiles(),
      throwsA(isA<DriveReadException>().having((e) => e.problem, 'problem', DriveReadProblem.locked)),
    );
  });

  test('B-02/B-29: uploading with a different PIN changes nothing', () async {
    final tg = FakeTelegram();
    final owner = _client(tg, pin: '1234');
    await owner.uploadFile(_localFile('a.txt'), '/');
    await owner.uploadFile(_localFile('b.txt'), '/');
    final pinnedBefore = tg.pinnedId;
    final sendsBefore = tg.sendCount;

    await expectLater(
      _client(tg, pin: '9999').uploadFile(_localFile('c.txt'), '/'),
      throwsA(isA<DriveWriteException>()),
    );

    expect(tg.sendCount, sendsBefore, reason: 'nothing may be sent when the list cannot be read');
    expect(tg.pinnedId, pinnedBefore);
    expect(tg.deleted, isEmpty);
    final files = await _client(tg, pin: '1234').listFiles();
    expect(files.map((f) => f.name), unorderedEquals(['a.txt', 'b.txt']));
  });

  test('saving never deletes one of the last 5 file lists; the replaced one is only unpinned', () async {
    final tg = FakeTelegram();
    final c = _client(tg);
    await c.uploadFile(_localFile('a.txt'), '/');
    final firstIndex = tg.pinnedId!;
    await c.uploadFile(_localFile('b.txt'), '/');

    expect(tg.deleted, isEmpty);
    expect(tg.unpinned, [firstIndex]);
    expect(tg.docs.containsKey(firstIndex), isTrue, reason: 'old list stays in the chat as history');
    expect((await c.listFiles()).length, 2);
  });

  test("a newer pin that isn't ours neither hides the list nor gets touched", () async {
    final tg = FakeTelegram();
    final store = MemoryIndexPointerStore();
    final c = _client(tg, store: store);
    await c.uploadFile(_localFile('a.txt'), '/');
    tg.foreignPinNewest = true; // the user pinned their own message

    final files = await _client(tg, store: store).listFiles();
    expect(files.single.name, 'a.txt', reason: 'found through the remembered location');

    await _client(tg, store: store).uploadFile(_localFile('b.txt'), '/');
    expect(tg.unpinned, isNot(contains(1)), reason: "the user's own pin is never unpinned");
    expect(tg.deleted, isNot(contains(1)));
  });

  test('a list that does not read back correctly is never pinned', () async {
    final tg = FakeTelegram();
    final store = MemoryIndexPointerStore();
    final c = _client(tg, store: store);
    await c.uploadFile(_localFile('a.txt'), '/');
    final pinnedBefore = tg.pinnedId;
    final pointerBefore = store.value!.messageId;

    final sendsBefore = tg.sendCount;
    tg.corruptNextListReadBack = true; // the read-back of the new list fails
    await expectLater(c.uploadFile(_localFile('b.txt'), '/'), throwsA(isA<DriveWriteException>()));
    expect(tg.sendCount, sendsBefore + 2, reason: 'the part and the new list were sent; only the read-back failed');

    expect(tg.pinnedId, pinnedBefore);
    expect(store.value!.messageId, pointerBefore);
    expect((await _client(tg, store: store).listFiles()).single.name, 'a.txt');
  });

  test('delete removes Telegram messages only after the new list is saved', () async {
    final tg = FakeTelegram();
    final c = _client(tg);
    final a = await c.uploadFile(_localFile('a.txt'), '/');
    await c.uploadFile(_localFile('b.txt'), '/');

    tg.failNextSend = true; // saving the new list fails
    await expectLater(c.deleteFile(a), throwsA(isA<DriveWriteException>()));
    expect(tg.deleted, isEmpty, reason: "a.txt's bytes must stay while it is still listed");
    expect((await c.listFiles()).map((f) => f.name), contains('a.txt'));

    await c.deleteFile(a); // now it succeeds
    expect(tg.deleted, a.chunkMessageIds);
    expect((await c.listFiles()).map((f) => f.name), ['b.txt']);
  });

  test('a remembered list that Telegram no longer has reads as missing', () async {
    final tg = FakeTelegram();
    final store = MemoryIndexPointerStore()..value = const IndexPointer(messageId: 555, fileId: 'f555');
    await expectLater(
      _client(tg, store: store).listFiles(),
      throwsA(isA<DriveReadException>().having((e) => e.problem, 'problem', DriveReadProblem.missing)),
    );
  });

  test('two overlapping uploads both end up in the list', () async {
    final tg = FakeTelegram();
    final c = _client(tg);
    await c.uploadFile(_localFile('first.txt'), '/');
    await Future.wait([
      c.uploadFile(_localFile('a.txt', 3000), '/'),
      c.uploadFile(_localFile('b.txt', 3000), '/'),
    ]);
    expect((await c.listFiles()).map((f) => f.name), unorderedEquals(['first.txt', 'a.txt', 'b.txt']));
  });

  test('a delete during an upload neither loses the upload nor revives the deleted file', () async {
    final tg = FakeTelegram();
    final c = _client(tg);
    final old = await c.uploadFile(_localFile('old.txt'), '/');
    await Future.wait([
      c.uploadFile(_localFile('new.txt', 3000), '/'),
      c.deleteFile(old),
    ]);
    expect((await c.listFiles()).map((f) => f.name), ['new.txt']);
  });

  test("a failed request's error never contains the bot token", () async {
    final tg = FakeTelegram()..networkDown = true;
    final dio = Dio()..interceptors.add(tg);
    final c = BotTelegramClient(dio: dio)..initialize('123456:SECRET-TOKEN-VALUE', '-100');
    try {
      await c.listFiles();
      fail('expected an error');
    } on DriveReadException catch (e) {
      expect('${e.userMessage} ${e.detail} $e', isNot(contains('SECRET-TOKEN-VALUE')));
    }
    try {
      await c.testConnection();
      fail('expected an error');
    } catch (e) {
      expect('$e', isNot(contains('SECRET-TOKEN-VALUE')));
    }
    expect(await c.botUsername(), isNull, reason: 'botUsername never throws');
    try {
      await c.uploadFile(_localFile('x.txt'), '/');
      fail('expected an error');
    } on DriveWriteException catch (e) {
      expect('${e.userMessage} ${e.detail} $e', isNot(contains('SECRET-TOKEN-VALUE')));
    }
  });

  // B-29 at the auth level (createDrive refuses a chat that already holds a
  // drive) is tested by lane B in test/auth_flow_test.dart, "refuses a chat
  // that already holds a drive, and saves nothing". The storage side of it:
  test('B-29: a chat holding a drive never probes as empty, whatever the key', () async {
    final tg = FakeTelegram();
    await _client(tg, pin: '1234').uploadFile(_localFile('a.txt'), '/');
    final dio = Dio()..interceptors.add(tg);
    final keyless = BotTelegramClient(dio: dio)..initialize('TOKEN', '-100');
    expect((await keyless.probeDrive()).kind, DriveKind.v2);
    expect(tg.sendCount, 2, reason: 'probing sends nothing');
  });
}
