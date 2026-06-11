// DriveRebuilder (layer 3 rebuild scanner) against a fake transport holding
// real KCRT blobs made by Kcrt.encrypt.
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:telegram_drive/core/crypto/kcrt_format.dart';
import 'package:telegram_drive/core/telegram/models.dart';
import 'package:telegram_drive/core/telegram/v2/drive_tools_api.dart';
import 'package:telegram_drive/core/telegram/v2/rebuild.dart';

// Fixed test keys (not real keys).
Uint8List _key() => Uint8List.fromList(List<int>.generate(32, (i) => i));
final _otherKey = Uint8List.fromList(List<int>.generate(32, (i) => 255 - i));

Uint8List _uid(int seed) => Uint8List.fromList(List<int>.generate(16, (i) => (seed * 17 + i) % 256));
String _hex(List<int> b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

const _modified = '2026-12-01T10:00:00.000Z';
final _fixedNow = DateTime.utc(2030, 1, 1);

/// Parts of one file: plaintext lengths [sizes], part 0 carries the metadata.
Future<List<Uint8List>> _file(
  Uint8List uid,
  List<int> sizes, {
  List<int>? key,
  String name = 'report.pdf',
  int? metaSize,
  bool withModified = true,
}) async {
  final total = sizes.fold<int>(0, (a, b) => a + b);
  return [
    for (var i = 0; i < sizes.length; i++)
      await Kcrt.encrypt(
        masterKey: key ?? _key(),
        kind: KcrtKind.filePart,
        fileUid: uid,
        partIndex: i,
        partCount: sizes.length,
        plaintext: List<int>.filled(sizes[i], i + 1),
        metadata: i == 0
            ? {
                'name': name,
                'path': '/Docs',
                'mime': 'application/pdf',
                'size': metaSize ?? total,
                if (withModified) 'modified': _modified,
              }
            : null,
      ),
  ];
}

String _partName(Uint8List uid, int i) => '${_hex(uid)}.$i.kcrt';

class FakeTransport implements RebuildTransport {
  final docs = <int, ForwardedDocument>{};
  final blobs = <String, Uint8List>{};

  /// id -> how many more times peek throws RateLimited(retryAfter[id]).
  final peekRateLimits = <int, int>{};
  final retryAfter = <int, int>{};

  /// id -> how many more times peek throws a generic error (-1 = always).
  final peekErrors = <int, int>{};

  /// file id -> how many more times download throws (-1 = always).
  final downloadErrors = <String, int>{};
  final downloadRateLimits = <String, int>{};

  final peeked = <int>[];
  final downloaded = <String>[];

  void put(int id, String name, Uint8List blob, {int? fileSize, int? reportedMessageId}) {
    final fileId = 'file-$id';
    docs[id] = ForwardedDocument(
      messageId: reportedMessageId ?? id,
      fileId: fileId,
      fileUniqueId: 'uniq-$id',
      fileName: name,
      fileSize: fileSize ?? blob.length,
    );
    blobs[fileId] = blob;
  }

  @override
  Future<ForwardedDocument?> peek(int messageId) async {
    peeked.add(messageId);
    if ((peekRateLimits[messageId] ?? 0) > 0) {
      peekRateLimits[messageId] = peekRateLimits[messageId]! - 1;
      throw RateLimited(retryAfter[messageId] ?? 3);
    }
    final e = peekErrors[messageId] ?? 0;
    if (e != 0) {
      if (e > 0) peekErrors[messageId] = e - 1;
      throw Exception('network down');
    }
    return docs[messageId];
  }

  @override
  Future<Uint8List> download(String fileId) async {
    downloaded.add(fileId);
    if ((downloadRateLimits[fileId] ?? 0) > 0) {
      downloadRateLimits[fileId] = downloadRateLimits[fileId]! - 1;
      throw const RateLimited(2);
    }
    final e = downloadErrors[fileId] ?? 0;
    if (e != 0) {
      if (e > 0) downloadErrors[fileId] = e - 1;
      throw Exception('download failed');
    }
    return blobs[fileId]!;
  }
}

class Harness {
  Harness({Uint8List? key}) : key = key ?? _key();
  final t = FakeTransport();
  final Uint8List key;
  final sleeps = <Duration>[];
  final progress = <ScanProgress>[];
  late final rebuilder = DriveRebuilder(
    transport: t,
    masterKey: key,
    now: () => _fixedNow,
    sleep: (d) async => sleeps.add(d),
  );

  Future<RebuildReport> scan({int first = 1, required int last, int extra = 50, ToolCancel? cancel,
          void Function(ScanProgress)? also}) =>
      rebuilder.scan(
        firstMessageId: first,
        lastMessageId: last,
        extraAfterLast: extra,
        cancel: cancel,
        onProgress: (p) {
          progress.add(p);
          also?.call(p);
        },
      );
}

/// What BotTelegramClient's v2 reader demands of every part of a list entry.
void expectReadable(TgFile f) {
  expect(f.partPlainSize, isNotNull);
  final p = f.partPlainSize!;
  expect(p, greaterThan(0));
  expect(f.chunkFileIds.length, f.totalChunks);
  expect(f.chunkMessageIds.length, f.totalChunks);
  expect(f.chunkFileUniqueIds!.length, f.totalChunks);
  final lengths = [for (var i = 0; i < f.totalChunks; i++) min(p, f.size - i * p)];
  expect(lengths.every((l) => l >= 0), isTrue);
  expect(lengths.fold<int>(0, (a, b) => a + b), f.size);
}

void main() {
  test('multi-part file is reassembled in part order although messages are out of order; gaps skipped', () async {
    final h = Harness();
    final uid = _uid(1);
    final parts = await _file(uid, [10, 10, 5]);
    // part 2 at id 3, part 0 at id 6, part 1 at id 9; ids 1,2,4,5,7,8,10 empty.
    h.t.put(3, _partName(uid, 2), parts[2]);
    h.t.put(6, _partName(uid, 0), parts[0]);
    h.t.put(9, _partName(uid, 1), parts[1]);

    final r = await h.scan(last: 10);

    expect(r.cancelled, isFalse);
    expect(r.stoppedBy, ScanStop.finished);
    expect(r.duplicateParts, 0);
    expect(r.rejectedParts, 0);
    expect(r.incomplete, isEmpty);
    expect(r.otherKeyParts, 0);
    expect(r.complete, hasLength(1));
    final f = r.complete.single;
    expect(f.chunkMessageIds, [6, 9, 3]);
    expect(f.chunkFileIds, ['file-6', 'file-9', 'file-3']);
    expect(f.chunkFileUniqueIds, ['uniq-6', 'uniq-9', 'uniq-3']);
    expect(f.fileId, 'file-6');
    expect(f.id, _hex(uid));
    expect(f.fileUid, _hex(uid));
    expect(f.formatVersion, 2);
    expect(f.name, 'report.pdf');
    expect(f.path, '/Docs');
    expect(f.mimeType, 'application/pdf');
    expect(f.size, 25);
    expect(f.partPlainSize, 10);
    expect(f.isChunked, isTrue);
    expect(f.totalChunks, 3);
    expect(f.uploadedAt, DateTime.parse(_modified));
    expectReadable(f);

    // Every id 1..10 then 50 empty ids past 10 were checked, once each.
    expect(h.t.peeked, List<int>.generate(60, (i) => i + 1));
    expect(r.scannedUpTo, 60);
    expect(r.skippedIds, 0);
    // Progress after every id; the bound never below the id.
    expect(h.progress.where((p) => p.waitingSeconds == 0).map((p) => p.messageId), h.t.peeked);
    expect(h.progress.every((p) => p.messageId <= p.lastMessageId), isTrue);
    expect(h.progress.last.partsFound, 3);
  });

  test('single-part and zero-byte files get the uploader part size, and now() when modified is absent', () async {
    final h = Harness();
    final a = _uid(2), b = _uid(3);
    h.t.put(1, _partName(a, 0), (await _file(a, [7]))[0]);
    h.t.put(2, _partName(b, 0), (await _file(b, [0], name: 'empty.txt', withModified: false))[0]);

    final r = await h.scan(last: 2, extra: 0);

    expect(r.complete, hasLength(2));
    final one = r.complete[0], empty = r.complete[1];
    expect(one.size, 7);
    expect(one.isChunked, isFalse);
    expect(one.partPlainSize, Kcrt.partPlainSize);
    expect(empty.name, 'empty.txt');
    expect(empty.size, 0);
    expect(empty.partPlainSize, Kcrt.partPlainSize);
    expect(empty.uploadedAt, _fixedNow);
    for (final f in r.complete) {
      expectReadable(f);
    }
  });

  test('a file missing a part is incomplete with the right missing index and name', () async {
    final h = Harness();
    final a = _uid(4), b = _uid(5);
    final pa = await _file(a, [10, 10, 10], name: 'holiday.mp4');
    h.t.put(1, _partName(a, 0), pa[0]);
    h.t.put(2, _partName(a, 2), pa[2]);
    // File b: part 0 lost, so its name is unknown.
    final pb = await _file(b, [10, 3]);
    h.t.put(3, _partName(b, 1), pb[1]);

    final r = await h.scan(last: 3, extra: 0);

    expect(r.complete, isEmpty);
    final byUid = {for (final i in r.incomplete) i.fileUid: i};
    expect(byUid[_hex(a)]!.missingParts, [1]);
    expect(byUid[_hex(a)]!.partCount, 3);
    expect(byUid[_hex(a)]!.name, 'holiday.mp4');
    expect(byUid[_hex(a)]!.reason, IncompleteReason.missingParts);
    expect(byUid[_hex(b)]!.missingParts, [0]);
    expect(byUid[_hex(b)]!.name, isNull);
  });

  test('parts made with another key are counted, never used', () async {
    final h = Harness();
    final mine = _uid(6), theirs = _uid(7);
    h.t.put(1, _partName(mine, 0), (await _file(mine, [4]))[0]);
    final other = await _file(theirs, [10, 2], key: _otherKey);
    h.t.put(2, _partName(theirs, 0), other[0]);
    h.t.put(3, _partName(theirs, 1), other[1]);

    final r = await h.scan(last: 3, extra: 0);

    expect(r.otherKeyParts, 2);
    expect(r.complete.map((f) => f.fileUid), [_hex(mine)]);
    expect(r.incomplete, isEmpty);
    expect(r.rejectedParts, 0);
  });

  test('a forged header (another part\'s bytes, uid edited) is rejected because decrypt fails', () async {
    final h = Harness();
    final a = _uid(8), b = _uid(9);
    final pa = await _file(a, [10, 10], name: 'a.bin');
    final pb = await _file(b, [10, 10], name: 'b.bin');
    // Without authentication the forgery would complete b exactly: same
    // index, count and length as b's missing part 1.
    final forged = Uint8List.fromList(pa[1])..setRange(16, 32, b);
    expect(Kcrt.readHeader(forged).fileUidHex, _hex(b));

    h.t.put(1, _partName(a, 0), pa[0]);
    h.t.put(2, _partName(a, 1), pa[1]);
    h.t.put(3, _partName(b, 0), pb[0]);
    h.t.put(4, _partName(b, 1), forged);

    final r = await h.scan(last: 4, extra: 0);

    expect(r.complete.map((f) => f.name), ['a.bin']);
    expect(r.incomplete, hasLength(1));
    expect(r.incomplete.single.fileUid, _hex(b));
    expect(r.incomplete.single.missingParts, [1]);
    expect(r.incomplete.single.reason, IncompleteReason.missingParts);
    expect(r.rejectedParts, 1);
  });

  test('a duplicate part keeps the earlier message and is counted', () async {
    final h = Harness();
    final a = _uid(10);
    final pa = await _file(a, [10, 4]);
    h.t.put(2, _partName(a, 0), pa[0]);
    h.t.put(4, _partName(a, 1), pa[1]);
    h.t.put(7, _partName(a, 1), pa[1]); // the same part posted again

    final r = await h.scan(last: 8, extra: 0);

    expect(r.complete.single.chunkMessageIds, [2, 4]);
    expect(r.complete.single.chunkFileIds, ['file-2', 'file-4']);
    expect(r.duplicateParts, 1);
    expect(h.progress.last.partsFound, 2);
  });

  test('chunkMessageIds are the drive-chat ids peeked, not the id the transport reports (e.g. the forwarded copy)', () async {
    final h = Harness();
    final a = _uid(24);
    final pa = await _file(a, [10, 4]);
    h.t.put(2, _partName(a, 0), pa[0], reportedMessageId: 9002);
    h.t.put(4, _partName(a, 1), pa[1], reportedMessageId: 9001);
    h.t.put(5, _partName(a, 1), pa[1], reportedMessageId: 8000); // later duplicate, lower reported id

    final r = await h.scan(last: 5, extra: 0);

    expect(r.complete.single.chunkMessageIds, [2, 4]);
    expect(r.complete.single.chunkFileIds, ['file-2', 'file-4']);
  });

  test('the scan keeps going past lastMessageId until 50 empty ids in a row', () async {
    final h = Harness();
    final a = _uid(11);
    final pa = await _file(a, [10, 1]);
    h.t.put(2, _partName(a, 0), pa[0]);
    h.t.put(30, _partName(a, 1), pa[1]); // beyond the last known id (5)
    h.t.put(70, 'holiday.jpg', Uint8List(3)); // any message resets the count

    final r = await h.scan(last: 5);

    expect(r.complete.single.chunkMessageIds, [2, 30]);
    expect(h.t.peeked.last, 120);
    expect(h.t.peeked, List<int>.generate(120, (i) => i + 1));
    expect(r.scannedUpTo, 120);
  });

  test('429: waits the retry_after with the injected sleeper, reports it, retries the same id', () async {
    final h = Harness();
    final a = _uid(12);
    h.t.put(3, _partName(a, 0), (await _file(a, [5]))[0]);
    h.t.peekRateLimits[3] = 2;
    h.t.retryAfter[3] = 7;
    h.t.downloadRateLimits['file-3'] = 1;

    final r = await h.scan(last: 4, extra: 0);

    expect(r.cancelled, isFalse);
    expect(r.complete, hasLength(1));
    expect(h.sleeps, [const Duration(seconds: 7), const Duration(seconds: 7), const Duration(seconds: 2)]);
    expect(h.t.peeked.where((id) => id == 3), hasLength(3));
    // The download 429 did not forward the message again.
    expect(h.t.downloaded, ['file-3', 'file-3']);
    final waits = h.progress.where((p) => p.waitingSeconds > 0).toList();
    expect(waits.map((p) => p.waitingSeconds), [7, 7, 2]);
    expect(waits.every((p) => p.messageId == 3), isTrue);
  });

  test('429 on one id after 5 waits stops with a partial report', () async {
    final h = Harness();
    final a = _uid(13);
    h.t.put(2, _partName(a, 0), (await _file(a, [5]))[0]);
    h.t.peekRateLimits[4] = 100;

    final r = await h.scan(last: 10);

    expect(r.cancelled, isTrue);
    expect(r.stoppedBy, ScanStop.rateLimited);
    expect(r.skippedIds, 0);
    expect(r.scannedUpTo, 3);
    expect(r.complete, hasLength(1)); // what was found before the stop
    expect(h.sleeps, hasLength(DriveRebuilder.maxRateLimitRetries));
    expect(h.t.peeked.where((id) => id == 4), hasLength(DriveRebuilder.maxRateLimitRetries + 1));
    expect(h.t.peeked.last, 4);
  });

  test('other errors: retried twice with backoff, then the id is skipped and counted', () async {
    final h = Harness();
    final a = _uid(14), b = _uid(15);
    h.t.put(2, _partName(a, 0), (await _file(a, [5], name: 'a'))[0]);
    h.t.put(5, _partName(b, 0), (await _file(b, [5], name: 'b'))[0]);
    h.t.peekErrors[2] = 2; // recovers on the 3rd try
    h.t.peekErrors[4] = -1; // never recovers
    h.t.downloadErrors['file-5'] = 1;

    final r = await h.scan(last: 6, extra: 0);

    expect(r.complete.map((f) => f.name), ['a', 'b']);
    expect(r.skippedIds, 1);
    expect(r.stoppedBy, ScanStop.finished);
    expect(r.cancelled, isFalse);
    expect(r.scannedUpTo, 6);
    expect(h.t.peeked.where((id) => id == 4), hasLength(3));
    expect(h.t.peeked.where((id) => id == 5), hasLength(1)); // download retry did not re-forward
    final s1 = const Duration(seconds: 1), s2 = const Duration(seconds: 2);
    expect(h.sleeps, [s1, s2, s1, s2, s1]);
  });

  test('cancel mid-way returns a partial report', () async {
    final h = Harness();
    final a = _uid(16), b = _uid(17);
    h.t.put(2, _partName(a, 0), (await _file(a, [5], name: 'early'))[0]);
    h.t.put(8, _partName(b, 0), (await _file(b, [5], name: 'late'))[0]);
    final cancel = ToolCancel();

    final r = await h.scan(last: 10, cancel: cancel, also: (p) {
      if (p.messageId == 3) cancel.cancel();
    });

    expect(r.cancelled, isTrue);
    expect(r.stoppedBy, ScanStop.cancelled);
    expect(r.scannedUpTo, 3);
    expect(h.t.peeked.last, 3);
    expect(r.complete.map((f) => f.name), ['early']);
  });

  test('metadata size that does not match the parts makes the file incomplete', () async {
    final h = Harness();
    final a = _uid(18);
    final pa = await _file(a, [10, 10], name: 'liar.bin', metaSize: 30);
    h.t.put(1, _partName(a, 0), pa[0]);
    h.t.put(2, _partName(a, 1), pa[1]);

    final r = await h.scan(last: 2, extra: 0);

    expect(r.complete, isEmpty);
    expect(r.incomplete.single.name, 'liar.bin');
    expect(r.incomplete.single.missingParts, isEmpty);
    expect(r.incomplete.single.reason, IncompleteReason.sizeMismatch);
  });

  test('part 0 without metadata makes the file incomplete (noMetadata)', () async {
    final h = Harness();
    final a = _uid(25);
    final p0 = await Kcrt.encrypt(
        masterKey: h.key, kind: KcrtKind.filePart, fileUid: a, partIndex: 0, partCount: 1, plaintext: [1, 2]);
    h.t.put(1, _partName(a, 0), p0);

    final r = await h.scan(last: 1, extra: 0);

    expect(r.complete, isEmpty);
    expect(r.incomplete.single.reason, IncompleteReason.noMetadata);
    expect(r.incomplete.single.name, isNull);
    expect(r.incomplete.single.missingParts, isEmpty);
  });

  test('non-kcrt documents, drive_index.kcrt and oversized documents are never downloaded', () async {
    final h = Harness();
    final a = _uid(19);
    final list = await Kcrt.encrypt(
        masterKey: h.key, kind: KcrtKind.fileList, fileUid: _uid(20), partIndex: 0, partCount: 1, plaintext: [1]);
    h.t.put(1, 'photo.jpg', Uint8List(10));
    h.t.put(2, 'drive_index.kcrt', list);
    h.t.put(3, _partName(a, 0), (await _file(a, [5]))[0]);
    h.t.put(4, 'huge.kcrt', Uint8List(4), fileSize: Kcrt.maxStoredPartBytes + 1);

    final r = await h.scan(last: 4, extra: 0);

    expect(h.t.downloaded, ['file-3']);
    expect(r.complete, hasLength(1));
    expect(r.rejectedParts, 0);
  });

  test('a file list or garbage under a part name is ignored: not used, not counted as rejected', () async {
    final h = Harness();
    final list = await Kcrt.encrypt(
        masterKey: h.key, kind: KcrtKind.fileList, fileUid: _uid(21), partIndex: 0, partCount: 1, plaintext: [1]);
    h.t.put(1, '${_hex(_uid(21))}.0.kcrt', list);
    h.t.put(2, 'abc.0.kcrt', Uint8List(100));

    final r = await h.scan(last: 2, extra: 0);

    expect(r.complete, isEmpty);
    expect(r.incomplete, isEmpty);
    expect(r.rejectedParts, 0);
    expect(r.otherKeyParts, 0);
  });

  test('a key wiped mid-scan (drive locked) stops the scan instead of rejecting real parts', () async {
    final h = Harness();
    final a = _uid(22), b = _uid(23);
    h.t.put(1, _partName(a, 0), (await _file(a, [5]))[0]);
    h.t.put(2, _partName(b, 0), (await _file(b, [5]))[0]);

    final r = await h.scan(last: 3, extra: 0, also: (p) {
      if (p.messageId == 1) h.key.fillRange(0, 32, 0);
    });

    expect(r.cancelled, isTrue);
    expect(r.stoppedBy, ScanStop.keyChanged);
    expect(r.scannedUpTo, 1);
    expect(r.rejectedParts, 0);
  });

  test('bad arguments are refused before any network call', () async {
    final h = Harness();
    await expectLater(h.scan(first: 0, last: 5), throwsArgumentError);
    await expectLater(h.scan(first: 5, last: 2), throwsArgumentError);
    await expectLater(h.scan(last: 5, extra: -1), throwsArgumentError);
    expect(h.t.peeked, isEmpty);
  });
}
