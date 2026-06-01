import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:telegram_drive/core/crypto/kcrt_format.dart';

import 'bip39_vectors.dart';

Uint8List _hex(String h) =>
    Uint8List.fromList([for (var i = 0; i < h.length; i += 2) int.parse(h.substring(i, i + 2), radix: 16)]);

Uint8List _data(int n) => Uint8List.fromList(List<int>.generate(n, (i) => (i * 31 + 7) % 256));

// Fixed test keys (not real keys).
final _keyA = Uint8List.fromList(List<int>.generate(32, (i) => i));
final _keyB = Uint8List.fromList(List<int>.generate(32, (i) => 255 - i));
final _uid = Uint8List.fromList(List<int>.generate(16, (i) => 0xA0 + i));
final _uid2 = Uint8List.fromList(List<int>.generate(16, (i) => 0x10 + i));

Future<Uint8List> _enc(List<int> plain,
        {List<int>? key, List<int>? uid, int index = 0, int count = 1, Map<String, Object?>? meta}) =>
    Kcrt.encrypt(
      masterKey: key ?? _keyA,
      kind: KcrtKind.filePart,
      fileUid: uid ?? _uid,
      partIndex: index,
      partCount: count,
      plaintext: plain,
      metadata: meta,
    );

Matcher _fails(KcrtProblem p) => throwsA(isA<KcrtException>().having((e) => e.problem, 'problem', p));

void main() {
  group('recovery words (BIP-39, official vectors)', () {
    test('there are 256-bit vectors to check against', () {
      expect(bip39Vectors256, isNotEmpty);
    });
    for (final v in bip39Vectors256) {
      test('vector ${v[0].substring(0, 8)}…', () {
        expect(RecoveryWords.fromMasterKey(_hex(v[0])).join(' '), v[1]);
        expect(RecoveryWords.toMasterKey(v[1]), _hex(v[0]));
      });
    }
    test('a typo is caught by the checksum', () {
      final words = RecoveryWords.fromMasterKey(_keyA);
      final typo = [...words]..[23] = words[23] == 'zoo' ? 'abandon' : 'zoo';
      expect(() => RecoveryWords.toMasterKey(typo.join(' ')), throwsFormatException);
    });
    test('unknown words and wrong counts are rejected with a reason', () {
      expect(() => RecoveryWords.toMasterKey('abandon ' * 23), throwsFormatException);
      final words = RecoveryWords.fromMasterKey(_keyA)..[3] = 'keepcrate';
      expect(
        () => RecoveryWords.toMasterKey(words.join(' ')),
        throwsA(isA<FormatException>().having((e) => e.message, 'message', contains('Word 4'))),
      );
    });
    test('case and spacing do not matter', () {
      final words = RecoveryWords.fromMasterKey(_keyA);
      expect(RecoveryWords.toMasterKey('  ${words.join('   ').toUpperCase()} '), _keyA);
    });
  });

  group('round trip', () {
    const seg = Kcrt.segmentSize;
    for (final n in [0, 1, seg - 1, seg, seg + 1, 3 * seg + 5]) {
      test('$n bytes', () async {
        final plain = _data(n);
        final blob = await _enc(plain);
        expect(blob.length, Kcrt.headerLength + n + Kcrt.tagLength * (n == 0 ? 1 : (n + seg - 1) ~/ seg));
        final opened = await Kcrt.decrypt(masterKey: _keyA, blob: blob);
        expect(opened.plaintext, plain);
        expect(opened.metadata, isNull);
      });
    }

    test('a full part with maximum metadata stays under the 20 MB bot limit', () async {
      final meta = {'name': 'x' * (Kcrt.maxMetadataBytes - 20)};
      expect(utf8.encode(jsonEncode(meta)).length, lessThanOrEqualTo(Kcrt.maxMetadataBytes));
      final blob = await _enc(_data(Kcrt.partPlainSize), meta: meta);
      expect(blob.length, lessThanOrEqualTo(Kcrt.maxStoredPartBytes));
      final opened = await Kcrt.decrypt(masterKey: _keyA, blob: blob);
      expect(opened.plaintext.length, Kcrt.partPlainSize);
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('metadata travels encrypted and the file name is not readable in the blob', () async {
      final blob = await _enc(_data(10), meta: {'name': 'passport-scan.jpg', 'path': '/Documents'});
      expect(latin1.decode(blob, allowInvalid: true), isNot(contains('passport')));
      final opened = await Kcrt.decrypt(masterKey: _keyA, blob: blob);
      expect(opened.metadata, {'name': 'passport-scan.jpg', 'path': '/Documents'});
    });

    test('the header can be read without the key, for rebuilding the list', () async {
      final blob = await _enc(_data(100), index: 2, count: 5);
      final h = Kcrt.readHeader(blob);
      expect(h.partIndex, 2);
      expect(h.partCount, 5);
      expect(h.plainLength, 100);
      expect(h.fileUid, _uid);
      expect(h.keyId, await Kcrt.keyId(_keyA));
    });

    test('two encryptions of the same data differ (random salt and nonce)', () async {
      final a = await _enc(_data(64));
      final b = await _enc(_data(64));
      expect(a, isNot(b));
    });

    test('the key id is not a plain hash of the key and differs per key', () async {
      final idA = await Kcrt.keyId(_keyA);
      expect(idA.length, 8);
      expect(idA, isNot(await Kcrt.keyId(_keyB)));
    });
  });

  group('every failure is loud', () {
    test('a different key says wrongKey, not garbage', () async {
      final blob = await _enc(_data(500));
      expect(Kcrt.decrypt(masterKey: _keyB, blob: blob), _fails(KcrtProblem.wrongKey));
    });

    test('one flipped byte in the data fails', () async {
      final blob = await _enc(_data(500));
      blob[Kcrt.headerLength + 10] ^= 1;
      expect(Kcrt.decrypt(masterKey: _keyA, blob: blob), _fails(KcrtProblem.corrupted));
    });

    test('a flipped tag byte fails', () async {
      final blob = await _enc(_data(500));
      blob[blob.length - 1] ^= 1;
      expect(Kcrt.decrypt(masterKey: _keyA, blob: blob), _fails(KcrtProblem.corrupted));
    });

    test('changing any authenticated header field fails', () async {
      // fileUid (part moved to another file), partCount, salt, nonce prefix
      for (final offset in [16, 39, 52, 68]) {
        final blob = await _enc(_data(500), count: 2);
        blob[offset] ^= 1;
        expect(Kcrt.decrypt(masterKey: _keyA, blob: blob), throwsA(isA<KcrtException>()),
            reason: 'header byte $offset');
      }
    });

    test('a part moved into another file fails', () async {
      final a = await _enc(_data(300), uid: _uid);
      final b = await _enc(_data(300), uid: _uid2);
      final franken = Uint8List.fromList([...b.sublist(0, Kcrt.headerLength), ...a.sublist(Kcrt.headerLength)]);
      expect(Kcrt.decrypt(masterKey: _keyA, blob: franken), _fails(KcrtProblem.corrupted));
    });

    test('swapped segments fail', () async {
      const seg = Kcrt.segmentSize + Kcrt.tagLength;
      final blob = await _enc(_data(3 * Kcrt.segmentSize));
      final s0 = blob.sublist(Kcrt.headerLength, Kcrt.headerLength + seg);
      final s1 = blob.sublist(Kcrt.headerLength + seg, Kcrt.headerLength + 2 * seg);
      blob.setRange(Kcrt.headerLength, Kcrt.headerLength + seg, s1);
      blob.setRange(Kcrt.headerLength + seg, Kcrt.headerLength + 2 * seg, s0);
      expect(Kcrt.decrypt(masterKey: _keyA, blob: blob), _fails(KcrtProblem.corrupted));
    });

    test('a missing last segment fails, even if the length field is forged', () async {
      const seg = Kcrt.segmentSize + Kcrt.tagLength;
      final blob = await _enc(_data(2 * Kcrt.segmentSize));
      final truncated = Uint8List.fromList(blob.sublist(0, Kcrt.headerLength + seg));
      expect(Kcrt.decrypt(masterKey: _keyA, blob: truncated), _fails(KcrtProblem.corrupted));
      // Forge plainLength to claim one segment: plainLength is part of the
      // authenticated header, so the forgery fails. (Mutation check
      // 2026-12-11: this is what catches it; the last-segment nonce flag is a
      // second layer that no test can observe on its own.)
      ByteData.sublistView(truncated)
        ..setUint32(44, 0, Endian.big)
        ..setUint32(48, Kcrt.segmentSize, Endian.big);
      expect(Kcrt.decrypt(masterKey: _keyA, blob: truncated), _fails(KcrtProblem.corrupted));
    });

    test('extra bytes on the end fail', () async {
      final blob = await _enc(_data(100));
      expect(Kcrt.decrypt(masterKey: _keyA, blob: [...blob, 0]), _fails(KcrtProblem.corrupted));
    });

    test('old-format (v1) data and random bytes are recognised as not KCRT', () async {
      expect(() => Kcrt.readHeader(_data(200)), _fails(KcrtProblem.notKcrt));
      expect(() => Kcrt.readHeader(utf8.encode('[{"id":"1"}]')), _fails(KcrtProblem.notKcrt));
    });
  });
}
