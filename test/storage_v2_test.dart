// Storage v2 (MD/work_plan_v2.md, lane A): KCRT uploads, dual-read of old
// v1 files, the v2 file list with layer-2 retention, probeDrive, findChats
// and the local stream proxy's access token (B-09). Runs BotTelegramClient
// against the in-memory FakeTelegram from safe_writes_test.dart.
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:encrypt/encrypt.dart' as enc;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:telegram_drive/core/crypto/drive_keys.dart';
import 'package:telegram_drive/core/crypto/kcrt_format.dart';
import 'package:telegram_drive/core/providers.dart';
import 'package:telegram_drive/core/proxy/local_stream_proxy.dart';
import 'package:telegram_drive/core/storage/metadata_cache.dart';
import 'package:telegram_drive/core/telegram/bot_telegram_client.dart';
import 'package:telegram_drive/core/telegram/drive_errors.dart';
import 'package:telegram_drive/core/telegram/models.dart';
import 'package:telegram_drive/features/dashboard/dashboard_provider.dart';

import 'safe_writes_test.dart' show FakeTelegram, testKeys;

const int seg = Kcrt.segmentSize;

/// Small part size for speed: two full segments plus a partial one, so
/// parts cross segment boundaries.
const int P = 2 * seg + 4096;

BotTelegramClient client(FakeTelegram tg,
    {DriveKeys? keys, int partSize = P, IndexPointerStore? store, bool noKeys = false}) {
  final dio = Dio()..interceptors.add(tg);
  final c = BotTelegramClient(dio: dio, pointerStore: store ?? MemoryIndexPointerStore(), partPlainSize: partSize);
  c.initialize('TOKEN', '-100');
  if (!noKeys) c.setKeys(keys ?? testKeys('1234'));
  return c;
}

late Directory tmp;
final _rng = Random(42);

Uint8List source(int size) => Uint8List.fromList(List<int>.generate(size, (_) => _rng.nextInt(256)));

String writeLocal(String name, List<int> bytes) {
  final f = File('${tmp.path}${Platform.pathSeparator}$name')..writeAsBytesSync(bytes);
  return f.path;
}

Future<Uint8List> read(BotTelegramClient c, TgFile f, {int? start, int? end}) async {
  final b = BytesBuilder();
  await for (final chunk in c.streamFile(f, startByte: start, endByte: end)) {
    b.add(chunk);
  }
  return b.toBytes();
}

// ---- v1 fixtures, written the way the old code wrote them ----------------

Uint8List ctr(List<int> plain, Uint8List key, Uint8List iv) =>
    enc.Encrypter(enc.AES(enc.Key(key), mode: enc.AESMode.sic, padding: null))
        .encryptBytes(plain, iv: enc.IV(iv))
        .bytes;

Uint8List randomIv() => Uint8List.fromList(List.generate(16, (_) => _rng.nextInt(256)));

/// An old single-part v1 file (IV with the low 8 bytes at 0xFF, so seeking
/// exercises the counter carry). Returns its list entry.
Map<String, dynamic> seedV1File(FakeTelegram tg, Uint8List legacyKey, String name, Uint8List plain) {
  final iv = Uint8List.fromList([...List.generate(8, (_) => _rng.nextInt(256)), ...List.filled(8, 0xFF)]);
  final id = tg.addDoc(name, ctr(plain, legacyKey, iv));
  return {
    'id': '${DateTime.now().millisecondsSinceEpoch}_$id',
    'name': name,
    'size': plain.length,
    'path': '/',
    'mimeType': 'application/octet-stream',
    'uploadedAt': DateTime.now().toIso8601String(),
    'isChunked': false,
    'totalChunks': 1,
    'chunkMessageIds': [id],
    'chunkFileIds': ['f$id'],
    'fileId': 'f$id',
    'iv': base64Encode(iv),
    'chunkIvs': null,
  };
}

/// An old chunked v1 file: 48 MiB parts, each with its own IV.
Map<String, dynamic> seedV1Chunked(FakeTelegram tg, Uint8List legacyKey, String name, Uint8List plain) {
  const part = TgFile.legacyV1PartSize;
  final ids = <int>[];
  final ivs = <String>[];
  for (var i = 0; i * part < plain.length; i++) {
    final iv = randomIv();
    final slice = plain.sublist(i * part, min((i + 1) * part, plain.length));
    ids.add(tg.addDoc('$name.part_${i + 1}', ctr(slice, legacyKey, iv)));
    ivs.add(base64Encode(iv));
  }
  return {
    'id': 'chunked_${ids.first}',
    'name': name,
    'size': plain.length,
    'path': '/',
    'mimeType': 'video/mp4',
    'uploadedAt': DateTime.now().toIso8601String(),
    'isChunked': true,
    'totalChunks': ids.length,
    'chunkMessageIds': ids,
    'chunkFileIds': ids.map((i) => 'f$i').toList(),
    'fileId': 'f${ids.first}',
    'iv': null,
    'chunkIvs': ivs,
  };
}

/// An old v1 file list (IV || AES-CTR(JSON)), pinned. Returns its message id.
int seedV1List(FakeTelegram tg, Uint8List legacyKey, List<Map<String, dynamic>> entries) {
  final iv = randomIv();
  final id = tg.addDoc('drive_index.json', [...iv, ...ctr(utf8.encode(jsonEncode(entries)), legacyKey, iv)]);
  tg.pinnedId = id;
  return id;
}

final Matcher isLocked =
    throwsA(isA<DriveReadException>().having((e) => e.problem, 'problem', DriveReadProblem.locked));

void main() {
  setUp(() => tmp = Directory.systemTemp.createTempSync('kc_storage_v2'));
  tearDown(() => tmp.deleteSync(recursive: true));

  group('v2 upload and download', () {
    for (final size in [0, 1, P - 1, P, P + 1]) {
      test('size $size round-trips byte-exact; names and sizes are safe', () async {
        final tg = FakeTelegram();
        final c = client(tg);
        final data = source(size);
        const realName = 'passport-scan-QX7.jpg';
        final f = await c.uploadFile(writeLocal(realName, data), '/Documents');

        expect(f.formatVersion, 2);
        expect(f.partPlainSize, P);
        expect(f.totalChunks, size == 0 ? 1 : (size + P - 1) ~/ P);
        expect(f.chunkFileUniqueIds, hasLength(f.totalChunks));
        expect(f.chunkFileUniqueIds!.every((u) => u.startsWith('u')), isTrue);
        expect(f.id, f.fileUid);
        expect(await read(c, f), data);

        final listed = (await client(tg).listFiles()).single;
        expect(listed.name, realName);
        expect(listed.fileUid, f.fileUid);
        expect(await read(client(tg), listed), data, reason: 'a fresh client reads it from the list alone');

        for (final doc in tg.docs.values) {
          expect(doc.name, isNot(contains('passport')));
          expect(doc.name, matches(RegExp(r'^([0-9a-f]{32}\.\d+\.kcrt|drive_index\.kcrt)$')));
          expect(doc.bytes.length, lessThanOrEqualTo(Kcrt.maxStoredPartBytes));
        }
        expect(tg.sentFields.every((m) => !m.containsKey('caption')), isTrue, reason: 'no caption');
        expect(tg.sentFields.every((m) => !m.values.any((v) => v.contains('passport'))), isTrue);
      });
    }

    test('part 0 carries the encrypted metadata; part 1 has none', () async {
      final tg = FakeTelegram();
      final keys = testKeys('1234');
      final c = client(tg, keys: keys);
      final f = await c.uploadFile(writeLocal('notes.txt', source(P + 10)), '/Work');
      final part0 = tg.docs[f.chunkMessageIds[0]]!.bytes;
      final part1 = tg.docs[f.chunkMessageIds[1]]!.bytes;
      final opened0 = await Kcrt.decrypt(masterKey: testKeys('1234').masterKey, blob: part0);
      expect(opened0.metadata!['name'], 'notes.txt');
      expect(opened0.metadata!['path'], '/Work');
      expect(opened0.metadata!['mime'], 'text/plain');
      expect(opened0.metadata!['size'], P + 10);
      expect(opened0.metadata!['modified'], isA<String>());
      expect(opened0.header.partCount, 2);
      final opened1 = await Kcrt.decrypt(masterKey: testKeys('1234').masterKey, blob: part1);
      expect(opened1.metadata, isNull);
      expect(opened1.header.fileUidHex, f.fileUid);
      expect(utf8.decode(part0, allowMalformed: true), isNot(contains('notes.txt')));
    });

    test('stream any range equals the source slice', () async {
      final tg = FakeTelegram();
      final c = client(tg);
      final size = 2 * P + 500;
      final data = source(size);
      final f = await c.uploadFile(writeLocal('movie.mp4', data), '/');
      final ranges = <List<int>>[
        [0, 0],
        [0, 99],
        [seg - 5, seg + 5], // across a segment boundary inside part 0
        [P ~/ 2, P ~/ 2 + 1000], // middle
        [P - 10, P + 10], // across the part boundary
        [P - 1, P], // exactly the boundary bytes
        [P, 2 * P - 1], // exactly one whole part
        [10, size - 10], // across every part
        [size - 1, size - 1], // last byte
      ];
      for (final r in ranges) {
        expect(await read(c, f, start: r[0], end: r[1]), data.sublist(r[0], r[1] + 1), reason: 'range $r');
      }
      expect(await read(c, f, start: size - 5), data.sublist(size - 5), reason: 'open-ended');
      expect(await read(c, f, start: size - 5, end: size + 999), data.sublist(size - 5), reason: 'end clamped');
      expect(await read(c, f, start: size), isEmpty, reason: 'start past the end gives nothing');
    });

    test('B-20: a file uploaded with one part size reads with a client using another', () async {
      final tg = FakeTelegram();
      final data = source(3 * 64 * 1024 + 7);
      final small = client(tg, partSize: 64 * 1024);
      final f = await small.uploadFile(writeLocal('a.bin', data), '/');
      expect(f.totalChunks, 4);
      final other = client(tg); // default test part size P
      final listed = (await other.listFiles()).single;
      expect(await read(other, listed), data);
      expect(await read(other, listed, start: 64 * 1024 - 3, end: 64 * 1024 + 3),
          data.sublist(64 * 1024 - 3, 64 * 1024 + 4));
    });

    test('full-size parts (19 MiB + 1 byte): every stored part is at most 20,000,000 bytes', () async {
      final tg = FakeTelegram();
      final c = client(tg, partSize: Kcrt.partPlainSize);
      final data = source(Kcrt.partPlainSize + 1);
      final f = await c.uploadFile(writeLocal('big.bin', data), '/');
      expect(f.totalChunks, 2);
      final stored = f.chunkMessageIds.map((id) => tg.docs[id]!.bytes.length).toList();
      expect(stored[0], greaterThan(Kcrt.partPlainSize));
      expect(stored.every((n) => n <= Kcrt.maxStoredPartBytes), isTrue, reason: 'stored: $stored');
      expect(await read(c, f, start: Kcrt.partPlainSize - 2), data.sublist(Kcrt.partPlainSize - 2));
      expect(await read(c, f), data);
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('a v2 file with another master key throws locked, never garbage', () async {
      final tg = FakeTelegram();
      final f = await client(tg).uploadFile(writeLocal('a.bin', source(5000)), '/');
      await expectLater(read(client(tg, keys: testKeys('9999')), f), isLocked);
    });

    test('a part moved into another file entry is refused', () async {
      final tg = FakeTelegram();
      final c = client(tg);
      final a = await c.uploadFile(writeLocal('a.bin', source(5000)), '/');
      final b = await c.uploadFile(writeLocal('b.bin', source(5000)), '/');
      final forged = TgFile.fromJson({...a.toJson(), 'chunkFileIds': b.chunkFileIds, 'fileId': b.fileId});
      await expectLater(read(c, forged), isLocked);
    });

    test('clearKeys wipes the key bytes and stops reads and uploads', () async {
      final tg = FakeTelegram();
      final keys = testKeys('1234');
      final c = client(tg, keys: keys);
      final f = await c.uploadFile(writeLocal('a.bin', source(5000)), '/');
      c.clearKeys();
      expect(keys.masterKey.every((b) => b == 0), isTrue);
      expect(keys.legacyKey!.every((b) => b == 0), isTrue);
      await expectLater(read(c, f), isLocked);
      final sends = tg.sendCount;
      await expectLater(c.uploadFile(writeLocal('b.bin', source(10)), '/'), throwsA(isA<DriveWriteException>()));
      expect(tg.sendCount, sends, reason: 'nothing is sent without keys');
    });
  });

  group('v1 dual-read', () {
    test('old v1 files still download and seek after setKeys with legacyKey', () async {
      final tg = FakeTelegram();
      final keys = testKeys('1234');
      final small = source(70000);
      final entry = seedV1File(tg, keys.legacyKey!, 'old.jpg', small);
      seedV1List(tg, keys.legacyKey!, [entry]);
      final c = client(tg, keys: keys);

      final f = (await c.listFiles()).single;
      expect(f.formatVersion, 1, reason: 'old entries have no version field');
      expect(f.isV2, isFalse);
      expect(await read(c, f), small);
      for (final r in [
        [0, 0],
        [15, 17],
        [16 * 300 + 3, 16 * 4000 + 9],
        [small.length - 1, small.length - 1],
      ]) {
        expect(await read(c, f, start: r[0], end: r[1]), small.sublist(r[0], r[1] + 1), reason: 'range $r');
      }
    });

    test('an old chunked v1 file (48 MiB parts) seeks across its part boundary', () async {
      final tg = FakeTelegram();
      final keys = testKeys('1234');
      final data = source(TgFile.legacyV1PartSize + 300);
      final entry = seedV1Chunked(tg, keys.legacyKey!, 'clip.mp4', data);
      seedV1List(tg, keys.legacyKey!, [entry]);
      final c = client(tg, keys: keys);
      final f = (await c.listFiles()).single;
      expect(f.totalChunks, 2);
      const b = TgFile.legacyV1PartSize;
      expect(await read(c, f, start: b - 20, end: b + 20), data.sublist(b - 20, b + 21));
      expect(await read(c, f, start: b + 250), data.sublist(b + 250));
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('a v1 file with no legacy key throws a clear error, never garbage', () async {
      final tg = FakeTelegram();
      final keys = testKeys('1234');
      final entry = seedV1File(tg, keys.legacyKey!, 'old.jpg', source(1000));
      seedV1List(tg, keys.legacyKey!, [entry]);
      final f = TgFile.fromJson(entry);
      await expectLater(read(client(tg, keys: testKeys('1234', legacy: false)), f), isLocked);
      await expectLater(client(tg, keys: testKeys('1234', legacy: false)).listFiles(), isLocked,
          reason: 'the v1 list needs the legacy key too');
    });

    test('the first v2 save over a v1 list keeps the v1 list and every old entry', () async {
      final tg = FakeTelegram();
      final keys = testKeys('1234');
      final old = source(1000);
      final entry = seedV1File(tg, keys.legacyKey!, 'old.jpg', old);
      final v1List = seedV1List(tg, keys.legacyKey!, [entry]);
      final c = client(tg, keys: keys);

      await c.uploadFile(writeLocal('new.txt', source(10)), '/');
      expect(tg.docs.containsKey(v1List), isTrue);
      expect(tg.deleted, isEmpty);
      expect(tg.docs[tg.pinnedId]!.name, 'drive_index.kcrt');
      final files = await client(tg, keys: testKeys('1234')).listFiles();
      expect(files.map((f) => f.name), unorderedEquals(['old.jpg', 'new.txt']));
      final oldFile = files.firstWhere((f) => f.name == 'old.jpg');
      expect(oldFile.formatVersion, 1);
      expect(await read(c, oldFile), old);
    });
  });

  group('v2 file list', () {
    test('an upgraded drive: the v1 key travels in the v2 list, so words alone open old files', () async {
      final tg = FakeTelegram();
      final keys = testKeys('1234');
      final old = source(3000);
      final entry = seedV1File(tg, keys.legacyKey!, 'old.jpg', old);
      seedV1List(tg, keys.legacyKey!, [entry]);
      await client(tg, keys: keys).uploadFile(writeLocal('new.txt', source(10)), '/'); // first v2 save

      final wordsOnly = client(tg, keys: testKeys('1234', legacy: false));
      final oldFile = (await wordsOnly.listFiles()).firstWhere((f) => f.name == 'old.jpg');
      expect(await read(wordsOnly, oldFile), old);

      // Saves by the words-only client keep carrying it.
      await wordsOnly.uploadFile(writeLocal('later.txt', source(10)), '/');
      final again = client(tg, keys: testKeys('1234', legacy: false));
      expect(await read(again, (await again.listFiles()).firstWhere((f) => f.name == 'old.jpg')), old);

      // Locking drops the adopted key.
      wordsOnly.clearKeys();
      wordsOnly.setKeys(testKeys('1234', legacy: false));
      await expectLater(read(wordsOnly, oldFile), isLocked);
    });

    test('layer 2 deletes nothing when the previous list came from the remembered pointer', () async {
      final tg = FakeTelegram();
      final store = MemoryIndexPointerStore();
      final c = client(tg, store: store);
      for (var i = 0; i < 5; i++) {
        await c.uploadFile(writeLocal('f$i.txt', source(10)), '/');
      }
      tg.foreignPinNewest = true; // the pin is not ours: the list is found via the pointer
      await client(tg, store: store).uploadFile(writeLocal('x.txt', source(10)), '/');
      expect(tg.deleted, isEmpty);
    });

    test('a v2 list read with a different master key is locked', () async {
      final tg = FakeTelegram();
      await client(tg).uploadFile(writeLocal('a.txt', source(10)), '/');
      await expectLater(client(tg, keys: testKeys('9999')).listFiles(), isLocked);
      await expectLater(client(tg, noKeys: true).listFiles(), isLocked, reason: 'no key at all');
    });

    test('the list is a KCRT file-list blob named drive_index.kcrt', () async {
      final tg = FakeTelegram();
      await client(tg).uploadFile(writeLocal('secret-name.txt', source(10)), '/');
      final list = tg.docs[tg.pinnedId]!;
      expect(list.name, 'drive_index.kcrt');
      expect(Kcrt.readHeader(list.bytes).kind, KcrtKind.fileList);
      expect(utf8.decode(list.bytes, allowMalformed: true), isNot(contains('secret-name')));
    });

    test('layer 2: keeps the last 5 v2 lists and never deletes the v1 list', () async {
      final tg = FakeTelegram();
      final keys = testKeys('1234');
      final v1List = seedV1List(tg, keys.legacyKey!, [seedV1File(tg, keys.legacyKey!, 'old.jpg', source(100))]);
      final c = client(tg, keys: keys);
      for (var i = 0; i < 7; i++) {
        await c.uploadFile(writeLocal('f$i.txt', source(10)), '/');
        expect(tg.listDocs('drive_index.kcrt').length, min(i + 1, 5), reason: 'after save ${i + 1}');
      }
      final lists = tg.listDocs('drive_index.kcrt');
      expect(lists.last, tg.pinnedId, reason: 'the newest list is pinned and kept');
      expect(tg.docs.containsKey(v1List), isTrue, reason: 'the v1 list is never deleted');
      expect(tg.deleted, hasLength(2), reason: 'only the 2 oldest v2 lists went');
      expect(tg.deleted.every((id) => !lists.contains(id) && id != v1List), isTrue);
      final files = await client(tg, keys: testKeys('1234')).listFiles();
      expect(files, hasLength(8));
    });

    test('layer 2: a failed save deletes no old list', () async {
      final tg = FakeTelegram();
      final c = client(tg);
      for (var i = 0; i < 5; i++) {
        await c.uploadFile(writeLocal('f$i.txt', source(10)), '/');
      }
      final before = tg.listDocs('drive_index.kcrt');
      tg.corruptNextListReadBack = true;
      await expectLater(c.uploadFile(writeLocal('x.txt', source(10)), '/'), throwsA(isA<DriveWriteException>()));
      expect(tg.deleted, isEmpty);
      for (final id in before) {
        expect(tg.docs.containsKey(id), isTrue);
      }
    });
  });

  group('probeDrive', () {
    test('an empty chat probes as empty', () async {
      expect((await client(FakeTelegram(), noKeys: true).probeDrive()).kind, DriveKind.empty);
    });

    test('a v1 drive probes as legacyV1 without any key', () async {
      final tg = FakeTelegram();
      final legacy = testKeys('1234').legacyKey!;
      seedV1List(tg, legacy, [seedV1File(tg, legacy, 'old.jpg', source(100))]);
      expect((await client(tg, noKeys: true).probeDrive()).kind, DriveKind.legacyV1);
    });

    test('a v2 drive probes as v2 with the key id, without any key', () async {
      final tg = FakeTelegram();
      await client(tg).uploadFile(writeLocal('a.txt', source(10)), '/');
      final probe = await client(tg, noKeys: true).probeDrive();
      expect(probe.kind, DriveKind.v2);
      expect(probe.keyId, await Kcrt.keyId(testKeys('1234').masterKey));
    });

    test('a v2 list behind a newer foreign pin is found through the remembered location', () async {
      final tg = FakeTelegram();
      final store = MemoryIndexPointerStore();
      await client(tg, store: store).uploadFile(writeLocal('a.txt', source(10)), '/');
      tg.foreignPinNewest = true;
      expect((await client(tg, noKeys: true, store: store).probeDrive()).kind, DriveKind.v2);
    });

    test('a network failure throws, never reports empty', () async {
      final tg = FakeTelegram();
      await client(tg).uploadFile(writeLocal('a.txt', source(10)), '/');
      tg.networkDown = true;
      await expectLater(client(tg, noKeys: true).probeDrive(),
          throwsA(isA<DriveReadException>().having((e) => e.problem, 'problem', DriveReadProblem.network)));
    });

    test('a remembered list Telegram no longer has throws missing', () async {
      final store = MemoryIndexPointerStore()..value = const IndexPointer(messageId: 555, fileId: 'f555');
      await expectLater(client(FakeTelegram(), noKeys: true, store: store).probeDrive(),
          throwsA(isA<DriveReadException>().having((e) => e.problem, 'problem', DriveReadProblem.missing)));
    });
  });

  group('findChats', () {
    test('works after initialize(token, empty chat id); chat calls refuse without a request', () async {
      final tg = FakeTelegram()..updates.add({'update_id': 1, 'message': {'chat': {'id': 7, 'type': 'private', 'first_name': 'A'}}});
      final dio = Dio()..interceptors.add(tg);
      final c = BotTelegramClient(dio: dio)..initialize('TOKEN', '');
      expect((await c.findChats()).single.id, '7');
      expect(await c.botUsername(), 'keepcrate_test_bot');
      final before = tg.calls.length;
      await expectLater(c.listFiles(), throwsA(isA<DriveReadException>()));
      await expectLater(c.probeDrive(), throwsA(isA<DriveReadException>()));
      expect(tg.calls.length, before, reason: 'no request without a chat id');
    });

    Map<String, dynamic> msg(int u, Map<String, dynamic> chat) => {'update_id': u, 'message': {'chat': chat}};
    Map<String, dynamic> member(int u, Map<String, dynamic> chat, String status) => {
          'update_id': u,
          'my_chat_member': {
            'chat': chat,
            'new_chat_member': {'status': status}
          }
        };

    test('private chats that messaged the bot and chats where it is admin, deduped', () async {
      final tg = FakeTelegram();
      final ann = {'id': 111, 'type': 'private', 'first_name': 'Ann'};
      tg.updates.addAll([
        msg(1, ann),
        member(2, {'id': -1001, 'type': 'channel', 'title': 'Vault'}, 'administrator'),
        member(3, {'id': -2002, 'type': 'supergroup', 'title': 'Fam'}, 'administrator'),
        member(4, {'id': -2002, 'type': 'supergroup', 'title': 'Fam'}, 'left'),
        msg(5, ann),
        {
          'update_id': 6,
          'channel_post': {
            'chat': {'id': -1003, 'type': 'channel', 'title': 'Posts'}
          }
        },
        msg(7, {'id': -2004, 'type': 'group', 'title': 'Not admin'}),
        member(8, {'id': -1005, 'type': 'channel', 'title': 'Member only'}, 'member'),
      ]);
      final chats = await client(tg, noKeys: true).findChats();
      expect(chats.map((c) => c.id), unorderedEquals(['111', '-1001', '-1003']));
      expect(chats.firstWhere((c) => c.id == '111').title, 'Ann');
      expect(chats.firstWhere((c) => c.id == '-1001').isChannel, isTrue);
      final params = tg.getUpdatesParams.first;
      expect(jsonDecode(params['allowed_updates'] as String),
          unorderedEquals(['message', 'my_chat_member', 'channel_post']));
      expect(params.containsKey('offset'), isFalse, reason: 'a short history is not confirmed away');
    });

    test('pages with offset and still returns earlier chats on the next call', () async {
      final tg = FakeTelegram();
      for (var i = 1; i <= 150; i++) {
        tg.updates.add(msg(i, {'id': i, 'type': 'private', 'first_name': 'U$i'}));
      }
      final c = client(tg, noKeys: true);
      expect(await c.findChats(), hasLength(150));
      expect(tg.getUpdatesParams[1]['offset'], 101);
      expect(await c.findChats(), hasLength(150), reason: 'confirmed updates are remembered');
    });

    test('a failure throws DriveReadException', () async {
      final tg = FakeTelegram()..networkDown = true;
      await expectLater(client(tg, noKeys: true).findChats(), throwsA(isA<DriveReadException>()));
    });
  });

  group('local stream proxy (B-09, B-14)', () {
    late FakeTelegram tg;
    late BotTelegramClient c;
    late LocalStreamProxy proxy;
    late TgFile f;
    late Uint8List data;
    final http = HttpClient();

    setUp(() async {
      tg = FakeTelegram();
      c = client(tg);
      data = source(P + 1000);
      f = await c.uploadFile(writeLocal('v.mp4', data), '/');
      proxy = LocalStreamProxy(c, () => [f]);
      await proxy.start();
    });
    tearDown(() => proxy.stop());

    Future<(int, List<int>, HttpHeaders)> get(String url, {String? range}) async {
      final req = await http.getUrl(Uri.parse(url));
      if (range != null) req.headers.set('range', range);
      final res = await req.close();
      final body = BytesBuilder();
      await for (final chunk in res) {
        body.add(chunk);
      }
      return (res.statusCode, body.toBytes().toList(), res.headers);
    }

    test('serves the file with the session token, and no CORS header', () async {
      final url = proxy.getStreamUrl(f.id);
      expect(Uri.parse(url).queryParameters['t'], hasLength(64));
      final (code, body, headers) = await get(url);
      expect(code, 200);
      expect(body, data);
      expect(headers.value('access-control-allow-origin'), isNull);
    });

    test('rejects a missing or wrong token', () async {
      final url = Uri.parse(proxy.getStreamUrl(f.id));
      final noToken = url.replace(queryParameters: {'id': f.id}).toString();
      final wrong = url.replace(queryParameters: {'id': f.id, 't': 'a' * 64}).toString();
      expect((await get(noToken)).$1, 403);
      expect((await get(wrong)).$1, 403);
    });

    test('a new session gets a new token; the old URL stops working', () async {
      final oldUrl = proxy.getStreamUrl(f.id);
      await proxy.stop();
      await proxy.start();
      final newUrl = proxy.getStreamUrl(f.id);
      expect(Uri.parse(newUrl).queryParameters['t'], isNot(Uri.parse(oldUrl).queryParameters['t']));
      final stale = Uri.parse(newUrl)
          .replace(queryParameters: {'id': f.id, 't': Uri.parse(oldUrl).queryParameters['t']!}).toString();
      expect((await get(stale)).$1, 403);
    });

    test('unknown id gives 404, not a server error', () async {
      expect((await get(proxy.getStreamUrl('no-such-file'))).$1, 404);
    });

    test('ranges: plain, suffix, end past the file clamped, start past the end refused', () async {
      final url = proxy.getStreamUrl(f.id);
      final n = data.length;
      var (code, body, headers) = await get(url, range: 'bytes=${P - 5}-${P + 5}');
      expect(code, 206);
      expect(body, data.sublist(P - 5, P + 6));
      expect(headers.value('content-range'), 'bytes ${P - 5}-${P + 5}/$n');

      (code, body, headers) = await get(url, range: 'bytes=-10');
      expect(code, 206);
      expect(body, data.sublist(n - 10));
      expect(headers.value('content-range'), 'bytes ${n - 10}-${n - 1}/$n');

      (code, body, headers) = await get(url, range: 'bytes=${n - 3}-${n + 5000}');
      expect(code, 206);
      expect(body, data.sublist(n - 3));

      (code, body, headers) = await get(url, range: 'bytes=$n-');
      expect(code, 416);
    });
  });

  group('LocalStreamProxy.parseRange', () {
    test('cases', () {
      expect(LocalStreamProxy.parseRange('bytes=0-9', 100), (0, 9));
      expect(LocalStreamProxy.parseRange('bytes=90-', 100), (90, 99));
      expect(LocalStreamProxy.parseRange('bytes=-10', 100), (90, 99));
      expect(LocalStreamProxy.parseRange('bytes=-500', 100), (0, 99));
      expect(LocalStreamProxy.parseRange('bytes=50-5000', 100), (50, 99));
      expect(LocalStreamProxy.parseRange('bytes=100-', 100), (-1, -1));
      expect(LocalStreamProxy.parseRange('bytes=0-', 0), (-1, -1));
      expect(LocalStreamProxy.parseRange('bytes=abc', 100), isNull);
      expect(LocalStreamProxy.parseRange('bytes=0-1,5-6', 100), isNull);
      expect(LocalStreamProxy.parseRange('items=0-1', 100), isNull);
    });
  });

  group('security round 2', () {
    String hex(List<int> b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
    final Matcher isTampered =
        throwsA(isA<DriveReadException>().having((e) => e.problem, 'problem', DriveReadProblem.tampered));

    /// A v2 drive this device has saved to (its pointer says format 2).
    Future<(FakeTelegram, MemoryIndexPointerStore, BotTelegramClient)> v2Drive({int saves = 1}) async {
      final tg = FakeTelegram();
      final store = MemoryIndexPointerStore();
      final c = client(tg, store: store);
      for (var i = 0; i < saves; i++) {
        await c.uploadFile(writeLocal('f$i.txt', source(10)), '/');
      }
      return (tg, store, c);
    }

    test('S1a: each verified save stores the full pointer for this chat', () async {
      final (_, store, c) = await v2Drive();
      var p = store.value!;
      expect(p.chatId, '-100');
      expect(p.format, 2);
      expect(p.keyIdHex, hex(await Kcrt.keyId(testKeys('1234').masterKey)));
      expect(p.listVersion, 1);
      await c.uploadFile(writeLocal('g.txt', source(10)), '/');
      p = store.value!;
      expect(p.listVersion, 2);
    });

    test('S1a: a pointer saved for another chat is not used here', () async {
      final (tg, store, _) = await v2Drive();
      tg.foreignPinNewest = true;
      final other = BotTelegramClient(dio: Dio()..interceptors.add(tg), pointerStore: store)
        ..initialize('TOKEN', '-200')
        ..setKeys(testKeys('1234'));
      await expectLater(other.listFiles(),
          throwsA(isA<DriveReadException>().having((e) => e.problem, 'problem', DriveReadProblem.foreignPin)));
      expect((await other.probeDrive()).kind, DriveKind.foreignPin);
    });

    test('S1b: a plain-JSON list pinned over a v2 drive is refused and never saved over', () async {
      final (tg, store, _) = await v2Drive();
      final forged = [seedV1File(tg, testKeys('1234').legacyKey!, 'evil.html', source(10))..['iv'] = null];
      tg.pinnedId = tg.addDoc('drive_index.json', utf8.encode(jsonEncode(forged)));
      final c = client(tg, store: store);
      await expectLater(c.listFiles(), isTampered);
      await expectLater(c.probeDrive(), isTampered);
      final sends = tg.sendCount;
      await expectLater(c.uploadFile(writeLocal('x.txt', source(10)), '/'), throwsA(isA<DriveWriteException>()));
      expect(tg.sendCount, sends);
    });

    test('S1b: an encrypted v1 list pinned over a v2 drive is refused', () async {
      final (tg, store, _) = await v2Drive();
      final legacy = testKeys('1234').legacyKey!;
      seedV1List(tg, legacy, [seedV1File(tg, legacy, 'old.jpg', source(10))]);
      await expectLater(client(tg, store: store).listFiles(), isTampered);
    });

    test('S1b: a v2 list made with another key id is refused, not just locked', () async {
      final (tg, store, _) = await v2Drive();
      // Someone with another master key writes a valid v2 list and pins it.
      final forged = await Kcrt.encrypt(
        masterKey: testKeys('9999').masterKey,
        kind: KcrtKind.fileList,
        fileUid: Kcrt.randomBytes(16),
        partIndex: 0,
        partCount: 1,
        plaintext: utf8.encode(jsonEncode({'files': [], 'history': [], 'version': 99})),
      );
      tg.pinnedId = tg.addDoc('drive_index.kcrt', forged);
      await expectLater(client(tg, store: store).listFiles(), isTampered);
      await expectLater(client(tg, store: store, noKeys: true).probeDrive(), isTampered);
    });

    test('S1b: an older list re-pinned (rollback) is refused', () async {
      final (tg, store, _) = await v2Drive(saves: 3);
      final lists = tg.listDocs('drive_index.kcrt');
      expect(store.value!.listVersion, 3);
      tg.pinnedId = lists.first; // version 1
      await expectLater(client(tg, store: store).listFiles(), isTampered);
      tg.pinnedId = lists.last;
      expect(await client(tg, store: store).listFiles(), hasLength(3));
    });

    test('S1c: a plain-JSON v1 list is accepted only with a legacy key', () async {
      final tg = FakeTelegram();
      final entry = seedV1File(tg, testKeys('1234').legacyKey!, 'old.jpg', source(10));
      tg.pinnedId = tg.addDoc('drive_index.json', utf8.encode(jsonEncode([entry])));
      await expectLater(client(tg, keys: testKeys('1234', legacy: false)).listFiles(), isLocked);
      await expectLater(client(tg, noKeys: true).listFiles(), isLocked);
      expect(await client(tg).listFiles(), hasLength(1));
    });

    test("S1d: delete uses the listed entry's message ids, and refuses an unlisted id", () async {
      final (tg, _, c) = await v2Drive();
      final real = (await c.listFiles()).single;
      final victim = await c.uploadFile(writeLocal('victim.txt', source(10)), '/');
      final forged = TgFile.fromJson({...real.toJson(), 'chunkMessageIds': victim.chunkMessageIds});
      await c.deleteFile(forged);
      expect(tg.deleted, real.chunkMessageIds);
      expect(tg.docs.containsKey(victim.chunkMessageIds.single), isTrue);

      final sends = tg.sendCount;
      final ghost = TgFile.fromJson({...victim.toJson(), 'id': 'not-listed'});
      await expectLater(c.deleteFile(ghost), throwsA(isA<DriveWriteException>()));
      expect(tg.deleted, real.chunkMessageIds, reason: 'nothing more deleted');
      expect(tg.sendCount, sends, reason: 'no list saved');
    });

    test('S1e: an unencrypted v1 entry is not served raw on a v2 drive', () async {
      final tg = FakeTelegram();
      final legacy = testKeys('1234').legacyKey!;
      final plainBytes = source(50);
      final id = tg.addDoc('note.txt', plainBytes);
      final entry = {
        ...seedV1File(tg, legacy, 'x', source(1)),
        'name': 'note.txt',
        'size': 50,
        'chunkMessageIds': [id],
        'chunkFileIds': ['f$id'],
        'fileId': 'f$id',
        'iv': null,
      };
      seedV1List(tg, legacy, [entry]);
      final c = client(tg);
      final f = (await c.listFiles()).single;
      expect(await read(c, f), plainBytes, reason: 'a pure old drive still serves its pre-encryption files');
      await c.uploadFile(writeLocal('new.txt', source(10)), '/'); // now a v2 drive
      await expectLater(read(c, f), isTampered);
    });

    test('N1: a read-only device ratchets its pointer on every verified v2 read', () async {
      final (tg, _, writer) = await v2Drive(saves: 2);
      final readerStore = MemoryIndexPointerStore();
      final reader = client(tg, store: readerStore);
      await reader.listFiles();
      final p = readerStore.value!;
      expect(p.chatId, '-100');
      expect(p.format, 2);
      expect(p.keyIdHex, hex(await Kcrt.keyId(testKeys('1234').masterKey)));
      expect(p.listVersion, 2);
      await writer.uploadFile(writeLocal('later.txt', source(10)), '/');
      await reader.listFiles();
      expect(readerStore.value!.listVersion, 3, reason: 'highest version seen');
    });

    test('N1: after a v2 read, a pinned plain-JSON list is tampered (pointer or not)', () async {
      final (tg, _, _) = await v2Drive();
      final reader = client(tg); // its own fresh store
      await reader.listFiles();
      final entry = seedV1File(tg, testKeys('1234').legacyKey!, 'evil.html', source(10))..['iv'] = null;
      tg.pinnedId = tg.addDoc('drive_index.json', utf8.encode(jsonEncode([entry])));
      await expectLater(reader.listFiles(), isTampered, reason: 'the pointer saved by the read guards it');

      // Even with no pointer store support at all (in-memory knowledge only).
      final (tg2, _, _) = await v2Drive();
      final noStore = client(tg2, store: _NullPointerStore());
      await noStore.listFiles();
      tg2.pinnedId = tg2.addDoc('drive_index.json', utf8.encode(jsonEncode([entry])));
      await expectLater(noStore.listFiles(), isTampered);
    });

    test('N1: a legacy key adopted from a v2 list does not re-open plain JSON', () async {
      final tg = FakeTelegram();
      final keys = testKeys('1234');
      seedV1List(tg, keys.legacyKey!, [seedV1File(tg, keys.legacyKey!, 'old.jpg', source(10))]);
      await client(tg, keys: keys).uploadFile(writeLocal('n.txt', source(10)), '/');
      final wordsOnly = client(tg, keys: testKeys('1234', legacy: false), store: _NullPointerStore());
      await wordsOnly.listFiles(); // adopts the legacy key
      tg.pinnedId = tg.addDoc('drive_index.json', utf8.encode('[]'));
      await expectLater(wordsOnly.listFiles(), isTampered);
    });

    test('N1: rollback below the highest version seen is tampered', () async {
      final (tg, _, writer) = await v2Drive(saves: 1);
      final first = tg.pinnedId!;
      final reader = client(tg, store: _NullPointerStore());
      await writer.uploadFile(writeLocal('b.txt', source(10)), '/');
      await writer.uploadFile(writeLocal('c.txt', source(10)), '/');
      expect(await reader.listFiles(), hasLength(3)); // sees version 3
      tg.pinnedId = first; // version 1
      await expectLater(reader.listFiles(), isTampered);
    });

    test('N4: forgetDrivePointer clears this chat\'s record and the in-memory guard', () async {
      final (tg, store, c) = await v2Drive(saves: 2);
      expect(store.value, isNotNull);
      await c.forgetDrivePointer();
      expect(store.value, isNull);
      // Without the guard, an older list reads again (the restore path decides).
      tg.pinnedId = tg.listDocs('drive_index.kcrt').first;
      expect(await c.listFiles(), hasLength(1));
    });

    test('S7: listFiles and uploads refuse when a foreign pin hides the list', () async {
      final tg = FakeTelegram()..foreignPinNewest = true;
      final c = client(tg);
      final isForeign =
          throwsA(isA<DriveReadException>().having((e) => e.problem, 'problem', DriveReadProblem.foreignPin));
      await expectLater(c.listFiles(), isForeign);
      await expectLater(c.uploadFile(writeLocal('a.txt', source(10)), '/'), throwsA(isA<DriveWriteException>()));
      expect(tg.sendCount, 0);
      expect(DriveReadException(DriveReadProblem.foreignPin).userMessage, contains('Unpin that message in Telegram'));
    });

    test('S7: a foreign pin with no record of a list probes as foreignPin, not empty', () async {
      final tg = FakeTelegram()..foreignPinNewest = true;
      expect((await client(tg, noKeys: true).probeDrive()).kind, DriveKind.foreignPin);
    });

    test('S11/S4: deviceCacheKey is derived, stable, and null when locked', () async {
      final tg = FakeTelegram();
      final c = client(tg);
      final k1 = await c.deviceCacheKey();
      expect(k1, hasLength(32));
      expect(k1, isNot(testKeys('1234').masterKey));
      expect(await client(tg).deviceCacheKey(), k1);
      c.clearKeys();
      expect(await c.deviceCacheKey(), isNull);
    });

    test('S10: proxy sends nosniff; non-media is an attachment, media is inline', () async {
      final tg = FakeTelegram();
      final c = client(tg);
      final txt = await c.uploadFile(writeLocal('page.html', source(20)), '/');
      final mp4 = await c.uploadFile(writeLocal('v.mp4', source(20)), '/');
      final proxy = LocalStreamProxy(c, () => [txt, mp4]);
      await proxy.start();
      addTearDown(proxy.stop);
      final http = HttpClient();
      Future<HttpClientResponse> get(String id) async {
        final res = await (await http.getUrl(Uri.parse(proxy.getStreamUrl(id)))).close();
        await res.drain<void>();
        return res;
      }

      final a = await get(txt.id);
      expect(a.headers.value('x-content-type-options'), 'nosniff');
      expect(a.headers.value('content-disposition'), 'attachment');
      final b = await get(mp4.id);
      expect(b.headers.value('x-content-type-options'), 'nosniff');
      expect(b.headers.value('content-disposition'), isNull);
      expect(LocalStreamProxy.isInlineMedia('image/svg+xml'), isFalse);
    });
  });

  group('S4 metadata cache', () {
    TgFile entry(String name) => TgFile(
        id: name,
        name: name,
        size: 1,
        path: '/',
        mimeType: 'text/plain',
        uploadedAt: DateTime(2026),
        isChunked: false,
        totalChunks: 1,
        chunkMessageIds: [1],
        chunkFileIds: ['f1']);

    test('nothing is written without a key; with a key it is KCRT, not plain text', () async {
      final cache = MetadataCache(directory: () async => tmp);
      await cache.saveFiles([entry('secret-diary.txt')]);
      expect(tmp.listSync(), isEmpty);
      expect(await cache.loadFiles(), isEmpty);

      cache.setKey(Uint8List.fromList(List.filled(32, 5)));
      await cache.saveFiles([entry('secret-diary.txt')]);
      final files = tmp.listSync().whereType<File>().toList();
      expect(files.map((f) => f.path.split(Platform.pathSeparator).last), ['tg_drive_metadata.kcrt']);
      final bytes = files.single.readAsBytesSync();
      expect(Kcrt.readHeader(bytes).kind, KcrtKind.fileList);
      expect(utf8.decode(bytes, allowMalformed: true), isNot(contains('secret-diary')));
      expect((await cache.loadFiles()).single.name, 'secret-diary.txt');
      // overwriting an existing cache works
      await cache.saveFiles([entry('a.txt'), entry('b.txt')]);
      expect(await cache.loadFiles(), hasLength(2));
    });

    test('lock (clear) makes it unreadable; another key reads nothing; logout deletes it', () async {
      final cache = MetadataCache(directory: () async => tmp);
      final key = Uint8List.fromList(List.filled(32, 5));
      cache.setKey(key);
      await cache.saveFiles([entry('a.txt')]);
      await cache.clear();
      expect(cache.hasKey, isFalse);
      expect(await cache.loadFiles(), isEmpty);
      cache.setKey(Uint8List.fromList(List.filled(32, 6)));
      expect(await cache.loadFiles(), isEmpty);
      cache.setKey(key);
      expect(await cache.loadFiles(), hasLength(1));
      await cache.clearCache();
      expect(tmp.listSync(), isEmpty);
    });

    test('an old plain-text cache file is deleted, never read', () async {
      final plain = File('${tmp.path}${Platform.pathSeparator}tg_drive_metadata.json')
        ..writeAsStringSync(jsonEncode([entry('old.txt').toJson()]));
      final cache = MetadataCache(directory: () async => tmp)..setKey(Uint8List.fromList(List.filled(32, 5)));
      expect(await cache.loadFiles(), isEmpty);
      expect(plain.existsSync(), isFalse);
    });
  });

  group('dashboard (S4 reset, S8 download)', () {
    late PartFileLedger ledger;
    late FakeTelegram tg;
    late BotTelegramClient c;
    late MetadataCache cache;
    late ProviderContainer container;
    late Directory cacheDir;

    setUp(() {
      tg = FakeTelegram();
      c = client(tg);
      cacheDir = Directory('${tmp.path}${Platform.pathSeparator}cache')..createSync();
      cache = MetadataCache(directory: () async => cacheDir);
      ledger = PartFileLedger(directory: () async => cacheDir);
      container = ProviderContainer(overrides: [
        partFileLedgerProvider.overrideWithValue(ledger),
        telegramClientProvider.overrideWithValue(c),
        metadataCacheProvider.overrideWithValue(cache),
      ]);
    });
    tearDown(() => container.dispose());

    test('fetch caches the list encrypted; reset clears the screen list and the cache key', () async {
      await c.uploadFile(writeLocal('a.txt', source(10)), '/');
      final n = container.read(dashboardProvider.notifier);
      await n.fetchFiles();
      expect(container.read(dashboardProvider).files.single.name, 'a.txt');
      expect(cache.hasKey, isTrue);
      expect(File('${cacheDir.path}${Platform.pathSeparator}tg_drive_metadata.kcrt').existsSync(), isTrue);
      await n.reset();
      expect(container.read(dashboardProvider).files, isEmpty);
      expect(cache.hasKey, isFalse);
    });

    test('N5: a fetch in flight when reset() runs does not repopulate the list', () async {
      await c.uploadFile(writeLocal('a.txt', source(10)), '/');
      final n = container.read(dashboardProvider.notifier);
      final fetching = n.fetchFiles();
      await n.reset();
      await fetching;
      expect(container.read(dashboardProvider).files, isEmpty);
      expect(cache.hasKey, isFalse);
      expect(File('${cacheDir.path}${Platform.pathSeparator}tg_drive_metadata.kcrt').existsSync(), isFalse);
    });

    test('stale .part files recorded by the app are removed on start; others are not touched', () async {
      final outDir = Directory('${tmp.path}${Platform.pathSeparator}parts')..createSync();
      final stale = File('${outDir.path}${Platform.pathSeparator}movie.mp4.part')..writeAsStringSync('x');
      final usersOwn = File('${outDir.path}${Platform.pathSeparator}notes.txt.part')..writeAsStringSync('mine');
      await ledger.add(stale.path);
      await ledger.add('${outDir.path}${Platform.pathSeparator}notes.txt'); // not a .part path: never deleted
      container.read(dashboardProvider.notifier); // starts the notifier
      await ledger.pending(); // waits for the clean-up queued before it
      expect(stale.existsSync(), isFalse);
      expect(usersOwn.existsSync(), isTrue);
      expect(await ledger.pending(), isEmpty);
    });

    test('download never overwrites, and leaves no .part file', () async {
      final data = source(5000);
      final f = await c.uploadFile(writeLocal('photo.jpg', data), '/');
      final outDir = Directory('${tmp.path}${Platform.pathSeparator}out')..createSync();
      final target = '${outDir.path}${Platform.pathSeparator}photo.jpg';
      File(target).writeAsStringSync('mine');
      final n = container.read(dashboardProvider.notifier);
      final saved = await n.downloadFile(f, target);
      expect(saved, '${outDir.path}${Platform.pathSeparator}photo (2).jpg');
      expect(File(target).readAsStringSync(), 'mine');
      expect(File(saved).readAsBytesSync(), data);
      expect(outDir.listSync().where((e) => e.path.endsWith('.part')), isEmpty);
      expect(await ledger.pending(), isEmpty);
    });

    test('a failed download deletes its .part file and creates no target', () async {
      final f = await c.uploadFile(writeLocal('photo.jpg', source(5000)), '/');
      final outDir = Directory('${tmp.path}${Platform.pathSeparator}out2')..createSync();
      final target = '${outDir.path}${Platform.pathSeparator}photo.jpg';
      tg.networkDown = true;
      await expectLater(container.read(dashboardProvider.notifier).downloadFile(f, target), throwsA(anything));
      expect(outDir.listSync(), isEmpty);
    });
  });
}

/// A pointer store that never remembers anything (to test the in-memory guard).
class _NullPointerStore extends IndexPointerStore {
  @override
  Future<IndexPointer?> load() async => null;
  @override
  Future<void> save(IndexPointer pointer) async {}
}
