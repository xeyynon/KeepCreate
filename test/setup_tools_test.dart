// Round 6 setup tools (lane A): waitForChats long-polls getUpdates (A3/A4),
// selfTest proves the drive end to end (A6). FakeTelegram with a long-poll
// that waits for pushed updates, and failure hooks.
import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:telegram_drive/core/telegram/bot_telegram_client.dart';
import 'package:telegram_drive/core/telegram/drive_errors.dart';
import 'package:telegram_drive/core/telegram/v2/setup_tools_api.dart';

import 'safe_writes_test.dart' show FakeTelegram;
import 'storage_v2_test.dart' show client, source, tmp, writeLocal;

class PollTelegram extends FakeTelegram {
  Completer<void>? _arrived;
  int inFlight = 0;
  int maxInFlight = 0;

  /// Returns once per kind of request, as Telegram would.
  bool Function(String filename)? failSend;
  int failSendCode = 403;
  String failSendDescription = 'Forbidden: bot is not a member of the channel chat';
  bool failPartDownloads = false;
  String? getChatError;
  int listSends = 0;
  int? failListSendNumber;

  void push(Map<String, dynamic> update) {
    updates.add(update);
    _arrived?.complete();
    _arrived = null;
  }

  DioException _bad(RequestOptions o, int code, String d) => DioException(
        requestOptions: o,
        type: DioExceptionType.badResponse,
        response: Response(requestOptions: o, statusCode: code, data: {'ok': false, 'description': d}),
      );

  @override
  Future<void> onRequest(RequestOptions o, RequestInterceptorHandler h) async {
    final method = o.uri.path.split('/').last;
    if (!networkDown) {
      if (method == 'getUpdates') {
        inFlight++;
        maxInFlight = inFlight > maxInFlight ? inFlight : maxInFlight;
        try {
          final offset = int.tryParse('${o.queryParameters['offset'] ?? ''}') ?? 0;
          final timeout = int.tryParse('${o.queryParameters['timeout'] ?? ''}') ?? 0;
          if (timeout > 0 && !updates.any((u) => (u['update_id'] as int) >= offset)) {
            _arrived = Completer<void>();
            await Future.any([_arrived!.future, Future<void>.delayed(Duration(seconds: timeout))]);
          } else {
            await Future<void>.delayed(const Duration(milliseconds: 5));
          }
        } finally {
          inFlight--;
        }
      }
      if (method == 'getChat' && getChatError != null) {
        return h.reject(_bad(o, 400, getChatError!));
      }
      if (method == 'sendDocument') {
        final name = (o.data as FormData).files.first.value.filename ?? '';
        if (name == 'drive_index.kcrt') {
          listSends++;
          if (listSends == failListSendNumber) {
            return h.reject(DioException(requestOptions: o, type: DioExceptionType.connectionError));
          }
        } else if (failSend?.call(name) ?? false) {
          return h.reject(_bad(o, failSendCode, failSendDescription));
        }
      }
      if (method == 'getFile' && failPartDownloads) {
        final id = int.parse('${o.queryParameters['file_id']}'.substring(1));
        if (docs[id]?.name != 'drive_index.kcrt') return h.reject(_bad(o, 400, 'Bad Request: wrong file_id'));
      }
    }
    return super.onRequest(o, h);
  }
}

Map<String, dynamic> adminUpdate(int u, int chatId, String title, [String status = 'administrator']) => {
      'update_id': u,
      'my_chat_member': {
        'chat': {'id': chatId, 'type': 'channel', 'title': title},
        'new_chat_member': {'status': status}
      }
    };

Map<String, dynamic> privateUpdate(int u, int chatId) => {
      'update_id': u,
      'message': {
        'chat': {'id': chatId, 'type': 'private', 'first_name': 'Ann'}
      }
    };

BotTelegramClient setupClient(PollTelegram tg, {String token = 'TOKEN'}) =>
    BotTelegramClient(dio: Dio()..interceptors.add(tg))..initialize(token, '');

void main() {
  setUp(() => tmp = Directory.systemTemp.createTempSync('kc_setup'));
  tearDown(() => tmp.deleteSync(recursive: true));

  group('waitForChats (A3/A4)', () {
    test('returns early when the bot becomes a channel admin, and never posts', () async {
      final tg = PollTelegram();
      final c = setupClient(tg);
      final watch = Stopwatch()..start();
      final waiting = c.waitForChats(wait: const Duration(seconds: 20));
      await Future<void>.delayed(const Duration(milliseconds: 200));
      tg.push(adminUpdate(1, -1001, 'My Files'));
      final chats = await waiting;
      expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
      expect(chats.single.id, '-1001');
      expect(chats.single.title, 'My Files');
      final p = tg.getUpdatesParams.first;
      expect(p['timeout'], 20);
      expect(p['allowed_updates'], contains('my_chat_member'));
      expect(tg.calls.where((m) => m.startsWith('send')), isEmpty, reason: 'never posts');
    });

    test('caps the server-side timeout at 25 s', () async {
      final tg = PollTelegram();
      final c = setupClient(tg);
      final waiting = c.waitForChats(wait: const Duration(minutes: 5));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      tg.push(privateUpdate(1, 5));
      await waiting;
      expect(tg.getUpdatesParams.first['timeout'], 25);
    });

    test('returns the same list when the wait ends with no change', () async {
      final tg = PollTelegram()..updates.add(privateUpdate(1, 5));
      final c = setupClient(tg);
      expect((await c.findChats()).single.id, '5');
      final watch = Stopwatch()..start();
      final chats = await c.waitForChats(wait: const Duration(seconds: 1));
      expect(watch.elapsed, greaterThanOrEqualTo(const Duration(milliseconds: 900)));
      expect(chats.map((x) => x.id), ['5']);
    });

    test('the offset never drops an update that arrived between calls', () async {
      final tg = PollTelegram()..updates.add(privateUpdate(1, 5));
      final c = setupClient(tg);
      await c.findChats(); // processes update 1
      tg.push(adminUpdate(2, -1001, 'Vault')); // arrives while nobody polls
      final chats = await c.waitForChats(wait: const Duration(seconds: 3));
      expect(chats.map((x) => x.id), unorderedEquals(['5', '-1001']));
      expect(tg.getUpdatesParams[1]['offset'], 2, reason: 'confirms only update 1, which was processed');
      // A later poll moves past update 2 only after it was applied.
      final waiting = c.waitForChats(wait: const Duration(seconds: 3));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      tg.push(adminUpdate(3, -1001, 'Vault', 'left'));
      final after = await waiting;
      expect(tg.getUpdatesParams[2]['offset'], 3);
      expect(after.map((x) => x.id), ['5'], reason: 'the bot left the channel');
    });

    test('findChats and waitForChats never poll at the same time', () async {
      final tg = PollTelegram();
      final c = setupClient(tg);
      final a = c.waitForChats(wait: const Duration(seconds: 1));
      final b = c.findChats();
      final d = c.waitForChats(wait: const Duration(seconds: 1));
      await Future.wait([a, b, d]);
      expect(tg.maxInFlight, 1);
    });

    test('errors are DriveReadException without the token', () async {
      final tg = PollTelegram()..networkDown = true;
      final c = setupClient(tg, token: '123:SECRET-TOKEN');
      try {
        await c.waitForChats(wait: const Duration(seconds: 1));
        fail('expected an error');
      } on DriveReadException catch (e) {
        expect(e.problem, DriveReadProblem.network);
        expect('$e ${e.detail}', isNot(contains('SECRET-TOKEN')));
      }
    });
  });

  group('selfTest (A6)', () {
    Future<List<String>> listIds(PollTelegram tg) async => (await client(tg).listFiles()).map((f) => f.id).toList();

    test('ok: upload, download, compare, cleanup; the file list ends as it started', () async {
      final tg = PollTelegram();
      final c = client(tg);
      await c.uploadFile(writeLocal('mine.txt', source(10)), '/');
      final before = await listIds(tg);
      final steps = <SelfTestStep>[];
      final r = await c.selfTest(onStep: steps.add);
      expect(r.ok, isTrue);
      expect(r.failedAt, isNull);
      expect(r.leftTestFile, isFalse);
      expect(steps, SelfTestStep.values);
      expect(await listIds(tg), before);
    });

    test('upload refused (bot not admin): upload step, rights message, list unchanged', () async {
      final tg = PollTelegram()..failSend = (n) => n.endsWith('.kcrt');
      final c = client(tg);
      final r = await c.selfTest();
      expect(r.ok, isFalse);
      expect(r.failedAt, SelfTestStep.upload);
      expect(r.leftTestFile, isFalse);
      expect(r.message, contains('The bot cannot post in this chat'));
      expect(await listIds(tg), isEmpty);
    });

    test('chat not found: a specific message', () async {
      final tg = PollTelegram()..getChatError = 'Bad Request: chat not found';
      final r = await client(tg).selfTest();
      expect(r.failedAt, SelfTestStep.upload);
      expect(r.message, contains('cannot find this chat'));
    });

    test('no network: a specific message', () async {
      final tg = PollTelegram()..networkDown = true;
      final r = await client(tg).selfTest();
      expect(r.failedAt, SelfTestStep.upload);
      expect(r.message, contains('cannot connect to Telegram'));
    });

    test('download fails: download step, and the test file is still removed', () async {
      final tg = PollTelegram();
      final c = client(tg);
      final steps = <SelfTestStep>[];
      // Fail part downloads only after the upload is listed.
      final r = await c.selfTest(onStep: (s) {
        steps.add(s);
        if (s == SelfTestStep.download) tg.failPartDownloads = true;
      });
      expect(r.failedAt, SelfTestStep.download);
      expect(r.message, contains('cannot download the test file'));
      expect(r.leftTestFile, isFalse);
      expect(await listIds(tg), isEmpty);
    });

    test('bytes differ: compare step', () async {
      final tg = PollTelegram();
      final c = client(tg)..debugAlterSelfTestDownload = (b) => [...b.take(b.length - 1), (b.last + 1) % 256];
      final r = await c.selfTest();
      expect(r.failedAt, SelfTestStep.compare);
      expect(r.message, contains('is different from the file'));
      expect(r.leftTestFile, isFalse);
      expect(await listIds(tg), isEmpty);
    });

    test('cleanup fails: cleanup step and leftTestFile', () async {
      final tg = PollTelegram()..failListSendNumber = 2; // 1 = the upload's save, 2 = the delete's save
      final c = client(tg);
      final r = await c.selfTest();
      expect(r.ok, isFalse);
      expect(r.failedAt, SelfTestStep.cleanup);
      expect(r.leftTestFile, isTrue);
      expect(r.message, contains('keepcrate-check.txt'));
      expect((await client(tg).listFiles()).single.name, BotTelegramClient.selfTestFileName);
    });

    test('messages never hold the token and the test never throws', () async {
      for (final setup in <void Function(PollTelegram)>[
        (tg) => tg.networkDown = true,
        (tg) => tg.failSend = (n) => n.endsWith('.kcrt'),
        (tg) => tg.getChatError = 'Bad Request: chat not found 123:SECRET-TOKEN',
      ]) {
        final tg = PollTelegram();
        setup(tg);
        final c = BotTelegramClient(dio: Dio()..interceptors.add(tg))..initialize('123:SECRET-TOKEN', '-100');
        final r = await c.selfTest();
        expect(r.ok, isFalse);
        expect(r.message, isNot(contains('SECRET-TOKEN')));
      }
    });
  });
}
