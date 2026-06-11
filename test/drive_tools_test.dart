// Round 4 drive tools (lane A): migrate old v1 files to v2 (S2), export
// everything (L6), save a rebuilt list, the Bot API rebuild transport, and
// the Riverpod provider. Runs against FakeTelegram with failure hooks.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:telegram_drive/core/crypto/kcrt_format.dart';
import 'package:telegram_drive/core/providers.dart';
import 'package:telegram_drive/core/storage/metadata_cache.dart';
import 'package:telegram_drive/core/telegram/bot_telegram_client.dart';
import 'package:telegram_drive/core/telegram/drive_errors.dart';
import 'package:telegram_drive/core/telegram/models.dart';
import 'package:telegram_drive/core/telegram/v2/bot_rebuild_transport.dart';
import 'package:telegram_drive/core/telegram/v2/drive_tools_api.dart';
import 'package:telegram_drive/core/telegram/v2/export.dart';
import 'package:telegram_drive/features/dashboard/dashboard_provider.dart';
import 'package:telegram_drive/features/drive_tools/drive_tools_provider.dart';

import 'safe_writes_test.dart' show FakeDoc, FakeTelegram, testKeys;
import 'storage_v2_test.dart'
    show client, read, seedV1Chunked, seedV1File, seedV1List, source, tmp, writeLocal;
import 'storage_v2_test.dart' as s2;

const scratch = '777';

/// FakeTelegram plus failure hooks, Telegram's 20 MB download limit, and
/// forwardMessage into a scratch chat.
class HookedTelegram extends FakeTelegram {
  /// sendDocument fails (connection error) while this returns true.
  bool Function(String filename)? failSend;

  /// Downloads of these message ids return garbage once each.
  final corruptOnce = <int>{};

  /// deleteMessage in the drive chat fails for these ids.
  final undeletable = <int>{};

  /// forwardMessage answers 429 this many times first.
  int rateLimitTimes = 0;
  final scratchDeleted = <int>[];
  final forwarded = <int>[];
  int _copy = 900000;

  RequestOptions? lastOptions;

  @override
  Future<void> onRequest(RequestOptions o, RequestInterceptorHandler h) async {
    final path = o.uri.path;
    final method = path.split('/').last;
    DioException bad(int code, String d, [Map<String, dynamic>? extra]) => DioException(
          requestOptions: o,
          type: DioExceptionType.badResponse,
          response: Response(requestOptions: o, statusCode: code, data: {'ok': false, 'description': d, ...?extra}),
        );

    if (!networkDown) {
      if (path.contains('/file/bot')) {
        final id = int.parse(method.substring(1));
        if (corruptOnce.remove(id) && docs.containsKey(id)) {
          calls.add('download');
          return h.resolve(Response(
              requestOptions: o, statusCode: 200, data: List<int>.filled(docs[id]!.bytes.length, 9)));
        }
      }
      switch (method) {
        case 'getFile':
          final id = int.tryParse('${o.queryParameters['file_id']}'.substring(1));
          if (id != null && (docs[id]?.bytes.length ?? 0) > 20000000) {
            calls.add('getFile');
            return h.reject(bad(400, 'Bad Request: file is too big'));
          }
        case 'sendDocument':
          final name = (o.data as FormData).files.first.value.filename ?? '';
          if (failSend?.call(name) ?? false) {
            calls.add('sendDocument-failed');
            return h.reject(DioException(requestOptions: o, type: DioExceptionType.connectionError));
          }
        case 'deleteMessage':
          final id = int.parse('${o.queryParameters['message_id']}');
          if ('${o.queryParameters['chat_id']}' == scratch) {
            scratchDeleted.add(id);
            return h.resolve(Response(requestOptions: o, statusCode: 200, data: {'result': true}));
          }
          if (undeletable.contains(id)) {
            return h.reject(bad(400, "Bad Request: message can't be deleted"));
          }
        case 'forwardMessage':
          if (rateLimitTimes > 0) {
            rateLimitTimes--;
            return h.reject(bad(429, 'Too Many Requests: retry after 3', {
              'parameters': {'retry_after': 3}
            }));
          }
          final id = int.parse('${o.queryParameters['message_id']}');
          forwarded.add(id);
          final doc = docs[id];
          if (doc == null) return h.reject(bad(400, 'Bad Request: message to forward not found'));
          final copy = _copy++;
          return h.resolve(Response(requestOptions: o, statusCode: 200, data: {
            'result': {
              'message_id': copy,
              'document': {
                'file_id': 'f$id',
                'file_unique_id': 'u$id',
                'file_name': doc.name,
                'file_size': doc.bytes.length,
              },
            }
          }));
      }
    }
    return super.onRequest(o, h);
  }
}

/// The JSON inside the pinned v2 list.
Future<Map<String, dynamic>> pinnedListJson(FakeTelegram tg) async {
  final opened = await Kcrt.decrypt(masterKey: testKeys('1234').masterKey, blob: tg.docs[tg.pinnedId]!.bytes);
  return jsonDecode(utf8.decode(opened.plaintext)) as Map<String, dynamic>;
}

/// An old v1 drive with [names] (each 3000 bytes); returns the plaintexts.
Map<String, Uint8List> seedOldDrive(FakeTelegram tg, List<String> names, {String folder = '/'}) {
  final legacy = testKeys('1234').legacyKey!;
  final data = <String, Uint8List>{};
  final entries = <Map<String, dynamic>>[];
  for (final n in names) {
    data[n] = source(3000);
    entries.add(seedV1File(tg, legacy, n, data[n]!)..['path'] = folder);
  }
  seedV1List(tg, legacy, entries);
  return data;
}

void main() {
  setUp(() => tmp = Directory.systemTemp.createTempSync('kc_tools'));
  tearDown(() => tmp.deleteSync(recursive: true));

  group('migrateLegacyFiles (S2)', () {
    test('moves every v1 file to v2, keeps id/name/path/date, then deletes the old messages', () async {
      final tg = HookedTelegram();
      final data = seedOldDrive(tg, ['a.jpg', 'b.pdf'], folder: '/Old');
      final v1List = tg.pinnedId!;
      final c = client(tg);
      final before = {for (final f in await c.listFiles()) f.id: f};
      final progress = <int>[];

      final r = await c.migrateLegacyFiles(onProgress: (p) => progress.add(p.done));
      expect(r.migrated, 2);
      expect(r.failed, isEmpty);
      expect(r.oldMessagesLeft, 0);
      expect(r.cancelled, isFalse);
      expect(progress, [0, 1, 2]);

      final after = await client(tg).listFiles();
      expect(after.every((f) => f.isV2), isTrue);
      for (final f in after) {
        final old = before[f.id]!;
        expect([f.name, f.path, f.uploadedAt], [old.name, old.path, old.uploadedAt]);
        expect(await read(client(tg), f), data[f.name]);
        for (final id in old.chunkMessageIds) {
          expect(tg.deleted, contains(id));
        }
      }
      expect(tg.docs.containsKey(v1List), isTrue, reason: 'the v1 list itself is never deleted');
      expect((await pinnedListJson(tg)).containsKey('legacyKeyB64'), isFalse, reason: 'legacy key dropped');

      // Resumable / idempotent: nothing left to do, nothing sent.
      final sends = tg.sendCount;
      final again = await c.migrateLegacyFiles();
      expect(again.migrated, 0);
      expect(tg.sendCount, sends);
    });

    test('the legacy key stays in the list while any v1 file remains', () async {
      final tg = HookedTelegram();
      seedOldDrive(tg, ['a.jpg', 'b.pdf']);
      final c = client(tg);
      final files = await c.listFiles();
      // b.pdf's v1 copy can't be read, so it stays v1.
      tg.docs.remove(files.firstWhere((f) => f.name == 'b.pdf').chunkMessageIds.single);
      final r = await c.migrateLegacyFiles();
      expect(r.migrated, 1);
      expect(r.failed, ['b.pdf']);
      expect((await pinnedListJson(tg)).containsKey('legacyKeyB64'), isTrue);
    });

    // "Never lose a file if the app dies at any step": each step fails once,
    // then the file is still listed and readable, and a re-run finishes.
    const steps = ['v1 download', 'v2 part upload', 'v2 read-back', 'list save send', 'list save read-back'];
    for (final step in steps) {
      test('a failure at "$step" loses nothing and deletes no old message; a re-run finishes', () async {
        final tg = HookedTelegram();
        final data = seedOldDrive(tg, ['a.jpg']);
        final c = client(tg);
        final old = (await c.listFiles()).single;
        final v1Msg = old.chunkMessageIds.single;
        Uint8List? v1Bytes;
        if (step == 'v1 download') {
          v1Bytes = tg.docs.remove(v1Msg)!.bytes; // the v1 copy can't be downloaded
        } else if (step == 'v2 read-back') {
          // the next new document (the v2 part) reads back as garbage once
          final nextId = tg.addDoc('probe', [0]);
          tg.docs.remove(nextId);
          tg.corruptOnce.add(nextId + 1);
        } else if (step == 'v2 part upload') {
          tg.failSend = (n) => n.endsWith('.kcrt') && n != 'drive_index.kcrt';
        } else if (step == 'list save send') {
          tg.failSend = (n) => n == 'drive_index.kcrt';
        } else {
          tg.corruptNextListReadBack = true;
        }

        final r = await c.migrateLegacyFiles();
        expect(r.migrated, 0);
        expect(r.failed, ['a.jpg']);
        expect(tg.deleted, isNot(contains(v1Msg)), reason: 'old message kept');
        tg.failSend = null;
        if (v1Bytes != null) tg.docs[v1Msg] = FakeDoc('a.jpg', v1Bytes);

        final listed = (await client(tg).listFiles()).single;
        expect(listed.isV2, isFalse, reason: 'still the old entry');
        expect(await read(client(tg), listed), data['a.jpg']);

        final r2 = await c.migrateLegacyFiles();
        expect(r2.migrated, 1);
        final now = (await client(tg).listFiles()).single;
        expect(now.isV2, isTrue);
        expect(await read(client(tg), now), data['a.jpg']);
        expect(tg.deleted, contains(v1Msg));
      });
    }

    test('a v2 copy that does not read back correctly is removed, never listed', () async {
      final tg = HookedTelegram();
      seedOldDrive(tg, ['a.jpg']);
      final c = client(tg);
      await c.listFiles();
      final nextId = tg.addDoc('probe', [0]);
      tg.docs.remove(nextId);
      tg.corruptOnce.add(nextId + 1);
      await c.migrateLegacyFiles();
      expect(tg.deleted, contains(nextId + 1), reason: 'the unlisted v2 part is cleaned up');
    });

    test('old messages that cannot be deleted are counted, the file is still migrated', () async {
      final tg = HookedTelegram();
      final data = seedOldDrive(tg, ['a.jpg']);
      final c = client(tg);
      final old = (await c.listFiles()).single;
      tg.undeletable.add(old.chunkMessageIds.single);
      final r = await c.migrateLegacyFiles();
      expect(r.migrated, 1);
      expect(r.oldMessagesLeft, 1);
      expect(await read(c, (await c.listFiles()).single), data['a.jpg']);
    });

    test('B-01: a v1 file with a 48 MB part fails and stays as it is', () async {
      final tg = HookedTelegram();
      final legacy = testKeys('1234').legacyKey!;
      final big = source(TgFile.legacyV1PartSize + 10);
      final small = source(100);
      seedV1List(tg, legacy, [seedV1Chunked(tg, legacy, 'big.mp4', big), seedV1File(tg, legacy, 'small.txt', small)]);
      final c = client(tg);
      final r = await c.migrateLegacyFiles();
      expect(r.failed, ['big.mp4']);
      expect(r.migrated, 1);
      final files = await c.listFiles();
      expect(files.firstWhere((f) => f.name == 'big.mp4').isV2, isFalse);
      expect((await pinnedListJson(tg)).containsKey('legacyKeyB64'), isTrue);
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('cancel stops between files', () async {
      final tg = HookedTelegram();
      seedOldDrive(tg, ['a.jpg', 'b.jpg', 'c.jpg']);
      final c = client(tg);
      final cancel = ToolCancel();
      final r = await c.migrateLegacyFiles(
          cancel: cancel,
          onProgress: (p) {
            if (p.done == 1) cancel.cancel();
          });
      expect(r.cancelled, isTrue);
      expect(r.migrated, 1);
      expect((await c.listFiles()).where((f) => f.isV2), hasLength(1));
    });

    test('after migration, words alone (no legacy key) open every file', () async {
      final tg = HookedTelegram();
      final data = seedOldDrive(tg, ['a.jpg']);
      await client(tg).migrateLegacyFiles();
      final words = client(tg, keys: testKeys('1234', legacy: false));
      final f = (await words.listFiles()).single;
      expect(await read(words, f), data['a.jpg']);
    });
  });

  group('exportAll (L6)', () {
    test('writes every file into safe sub-folders, never overwrites, no .part left', () async {
      final tg = HookedTelegram();
      final c = client(tg);
      final a = source(1000), b = source(s2.P + 10), d = source(10), e = source(20);
      await c.uploadFile(writeLocal('a.txt', a), '/');
      await c.uploadFile(writeLocal('b.bin', b), '/Work/2026');
      await c.uploadFile(writeLocal('nul.txt', d), '/../evil');
      await c.uploadFile(writeLocal('e.txt', e), '/CON');
      await c.uploadFile(writeLocal(folderPlaceholderName, [1]), '/Empty');

      final out = Directory('${tmp.path}${Platform.pathSeparator}export')..createSync();
      File('${out.path}${Platform.pathSeparator}a.txt').writeAsStringSync('mine');
      final r = await c.exportAll(out.path);
      expect(r.exported, 4);
      expect(r.failed, isEmpty);
      String at(List<String> parts) => [out.path, ...parts].join(Platform.pathSeparator);
      expect(File(at(['a.txt'])).readAsStringSync(), 'mine', reason: 'never overwritten');
      expect(File(at(['a (2).txt'])).readAsBytesSync(), a);
      expect(File(at(['Work', '2026', 'b.bin'])).readAsBytesSync(), b);
      expect(File(at(['_', 'evil', 'nul_.txt'])).readAsBytesSync(), d);
      expect(File(at(['CON_', 'e.txt'])).readAsBytesSync(), e);
      expect(Directory(at(['Empty'])).existsSync(), isTrue);
      final all = out.listSync(recursive: true);
      expect(all.where((x) => x.path.endsWith('.part')), isEmpty);
      expect(all.every((x) => x.absolute.path.startsWith(out.absolute.path)), isTrue);
      expect(Directory('${tmp.path}${Platform.pathSeparator}evil').existsSync(), isFalse);
    });

    test('a file that fails is skipped, reported, and leaves no .part', () async {
      final tg = HookedTelegram();
      final c = client(tg);
      final good = await c.uploadFile(writeLocal('good.txt', source(10)), '/');
      final bad = await c.uploadFile(writeLocal('bad.txt', source(10)), '/Docs');
      tg.docs.remove(bad.chunkMessageIds.single);
      final out = '${tmp.path}${Platform.pathSeparator}export';
      final r = await c.exportAll(out);
      expect(r.exported, 1);
      expect(r.failed, ['/Docs/bad.txt']);
      expect(File('$out${Platform.pathSeparator}${good.name}').existsSync(), isTrue);
      expect(Directory(out).listSync(recursive: true).where((x) => x.path.endsWith('.part')), isEmpty);
    });

    test('cancel stops between files', () async {
      final tg = HookedTelegram();
      final c = client(tg);
      for (var i = 0; i < 3; i++) {
        await c.uploadFile(writeLocal('f$i.txt', source(10)), '/');
      }
      final cancel = ToolCancel()..cancel();
      final r = await c.exportAll('${tmp.path}${Platform.pathSeparator}x', cancel: cancel);
      expect(r.cancelled, isTrue);
      expect(r.exported, 0);
    });

    test('sanitizeSegment', () {
      expect(sanitizeSegment('..'), '_');
      expect(sanitizeSegment('.'), '_');
      expect(sanitizeSegment(''), '_');
      expect(sanitizeSegment('a/b\\c'), 'a_b_c');
      expect(sanitizeSegment('CON'), 'CON_');
      expect(sanitizeSegment('con.txt'), 'con_.txt');
      expect(sanitizeSegment('Lpt9'), 'Lpt9_');
      expect(sanitizeSegment('console.txt'), 'console.txt');
      expect(sanitizeSegment('name. '), 'name');
      expect(sanitizeSegment('a:b*?"<>|'), 'a_b______');
      expect(sanitizeFolders('/../x//y/'), ['_', 'x', 'y']);
    });
  });

  group('saveRebuiltList', () {
    test('saves the confirmed list over a tampered one, with a higher version, deleting nothing', () async {
      final tg = HookedTelegram();
      final store = MemoryIndexPointerStore();
      final c = client(tg, store: store);
      for (var i = 0; i < 6; i++) {
        await c.uploadFile(writeLocal('f$i.txt', source(10)), '/');
      }
      final keep = await c.listFiles();
      final deletedBefore = List.of(tg.deleted);
      tg.pinnedId = tg.listDocs('drive_index.kcrt').first; // an older list: tampered
      await expectLater(client(tg, store: store).listFiles(), throwsA(isA<DriveReadException>()));

      final fresh = client(tg, store: store);
      await fresh.saveRebuiltList(keep.take(4).toList());
      expect(tg.deleted, deletedBefore, reason: 'no old list deleted by a rebuild save');
      expect(store.value!.listVersion, greaterThan(6));
      expect((await client(tg, store: store).listFiles()).map((f) => f.name), ['f0.txt', 'f1.txt', 'f2.txt', 'f3.txt']);
    });

    test('refuses v1 or incomplete entries', () async {
      final tg = HookedTelegram();
      final legacy = testKeys('1234').legacyKey!;
      final v1 = TgFile.fromJson(seedV1File(tg, legacy, 'a', source(5)));
      await expectLater(client(tg).saveRebuiltList([v1]), throwsArgumentError);
      expect(tg.sendCount, 0);
    });
  });

  group('BotRebuildTransport', () {
    BotRebuildTransport transport(HookedTelegram tg, {String token = 'TOKEN'}) => BotRebuildTransport(
          dio: Dio()..interceptors.add(tg),
          botToken: token,
          driveChatId: '-100',
          scratchChatId: scratch,
          download: (id) async => Uint8List(0),
        );

    test('forwards, reads the document, deletes the copy; missing -> null; 429 -> RateLimited', () async {
      final tg = HookedTelegram();
      final id = tg.addDoc('abc.0.kcrt', [1, 2, 3]);
      final t = transport(tg);
      final doc = await t.peek(id);
      expect(doc!.messageId, id);
      expect(doc.fileId, 'f$id');
      expect(doc.fileUniqueId, 'u$id');
      expect(doc.fileName, 'abc.0.kcrt');
      expect(doc.fileSize, 3);
      expect(tg.scratchDeleted, hasLength(1), reason: 'the forwarded copy is deleted');
      expect(await t.peek(id + 50), isNull);
      tg.rateLimitTimes = 1;
      await expectLater(
          t.peek(id), throwsA(isA<RateLimited>().having((e) => e.retryAfterSeconds, 'retry', 3)));
    });

    test('download: 429 -> RateLimited, other HTTP errors are redacted', () async {
      final tg = HookedTelegram();
      Future<Uint8List> fails(int code) => BotRebuildTransport(
            dio: Dio(),
            botToken: '123:SECRET-TOKEN',
            driveChatId: '-100',
            scratchChatId: scratch,
            download: (id) async {
              final o = RequestOptions(path: 'https://api.telegram.org/bot123:SECRET-TOKEN/getFile');
              throw DioException(
                  requestOptions: o,
                  type: DioExceptionType.badResponse,
                  response: Response(requestOptions: o, statusCode: code, data: {
                    'description': 'nope 123:SECRET-TOKEN',
                    'parameters': {'retry_after': 7}
                  }));
            },
          ).download('f1');
      await expectLater(fails(429), throwsA(isA<RateLimited>().having((e) => e.retryAfterSeconds, 'retry', 7)));
      try {
        await fails(500);
        fail('expected an error');
      } catch (e) {
        expect(e, isA<DriveReadException>());
        expect('$e', isNot(contains('SECRET-TOKEN')));
      }
      expect(tg.calls, isEmpty);
    });

    test('other failures never carry the token', () async {
      final tg = HookedTelegram()..networkDown = true;
      try {
        await transport(tg, token: '123:SECRET-TOKEN').peek(1);
        fail('expected an error');
      } catch (e) {
        expect('$e', isNot(contains('SECRET-TOKEN')));
      }
    });
  });

  group('scanForRebuild end to end', () {
    test('rebuilds the file list from the parts alone, then saves it', () async {
      final tg = HookedTelegram();
      final c = client(tg);
      final a = source(10), b = source(s2.P + 5);
      await c.uploadFile(writeLocal('a.txt', a), '/');
      await c.uploadFile(writeLocal('b.bin', b), '/Work');
      // The list is lost: unpinned and nothing remembered.
      tg.pinnedId = null;
      final fresh = client(tg);
      final r = await fresh.scanForRebuild(scratchChatId: scratch);
      expect(r.cancelled, isFalse);
      expect(r.complete.map((f) => f.name), unorderedEquals(['a.txt', 'b.bin']));
      expect(tg.scratchDeleted.length, tg.forwarded.where(tg.docs.containsKey).length);
      await fresh.saveRebuiltList(r.complete);
      final listed = await client(tg).listFiles();
      final bf = listed.firstWhere((f) => f.name == 'b.bin');
      expect(bf.path, '/Work');
      expect(await read(client(tg), bf), b);
    });

    test('the scratch chat must not be the drive chat', () async {
      final tg = HookedTelegram();
      await expectLater(client(tg).scanForRebuild(scratchChatId: '-100'), throwsArgumentError);
    });
  });

  group('DriveToolsNotifier', () {
    late HookedTelegram tg;
    late BotTelegramClient c;
    late ProviderContainer container;

    setUp(() {
      tg = HookedTelegram();
      c = client(tg);
      final dir = Directory('${tmp.path}${Platform.pathSeparator}cache')..createSync();
      container = ProviderContainer(overrides: [
        telegramClientProvider.overrideWithValue(c),
        metadataCacheProvider.overrideWithValue(MetadataCache(directory: () async => dir)),
        partFileLedgerProvider.overrideWithValue(PartFileLedger(directory: () async => dir)),
      ]);
    });
    tearDown(() => container.dispose());

    test('runs migrate, keeps the report, refreshes the dashboard; one tool at a time', () async {
      seedOldDrive(tg, ['a.jpg', 'b.jpg']);
      final n = container.read(driveToolsStateProvider.notifier);
      final running = n.migrate();
      expect(container.read(driveToolsStateProvider).running, DriveTool.migrate);
      expect(await n.exportAll(tmp.path), isNull, reason: 'busy: a second tool does not start');
      final r = await running;
      expect(r!.migrated, 2);
      final st = container.read(driveToolsStateProvider);
      expect(st.running, isNull);
      expect(st.migration!.migrated, 2);
      expect(container.read(dashboardProvider).files.every((f) => f.isV2), isTrue);
      expect(container.read(dashboardProvider).files, hasLength(2));
    });

    test('a failure becomes a plain message', () async {
      c.clearKeys();
      final n = container.read(driveToolsStateProvider.notifier);
      expect(await n.migrate(), isNull);
      expect(container.read(driveToolsStateProvider).error, contains('locked'));
      expect(container.read(driveToolsStateProvider).running, isNull);
    });

    test('cancel reaches the running tool', () async {
      seedOldDrive(tg, ['a.jpg', 'b.jpg', 'c.jpg']);
      final n = container.read(driveToolsStateProvider.notifier);
      final running = n.migrate();
      n.cancel();
      final r = await running;
      expect(r!.cancelled, isTrue);
    });
  });
}
