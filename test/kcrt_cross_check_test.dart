// Layer 5 check: files encrypted by the app's Dart code are recovered by
// tools/kcrt-decrypt.mjs, an independent implementation written from
// FORMAT.md that uses Node's OpenSSL. Skipped when Node is not installed.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:telegram_drive/core/crypto/kcrt_format.dart';

Uint8List _data(int n, int seed) => Uint8List.fromList(List<int>.generate(n, (i) => (i * 131 + seed) % 256));

void main() {
  final hasNode = () {
    try {
      return Process.runSync('node', ['-v']).exitCode == 0;
    } catch (_) {
      return false;
    }
  }();

  test('the standalone decryptor recovers what the app encrypts', () async {
    final key = Uint8List.fromList(List<int>.generate(32, (i) => (i * 7 + 3) % 256)); // test key
    final words = RecoveryWords.fromMasterKey(key).join(' ');
    final root = Directory.systemTemp.createTempSync('kcrt_cross');
    final inDir = Directory('${root.path}/in')..createSync();
    final outDir = Directory('${root.path}/out');
    addTearDown(() => root.deleteSync(recursive: true));

    Uint8List uid(int s) => Uint8List.fromList(List<int>.generate(16, (i) => s + i));
    Future<void> put(String file, Future<Uint8List> blob) async =>
        File('${inDir.path}/$file').writeAsBytesSync(await blob);

    // A: one part, 2.5 segments, in a folder.
    final a = _data(Kcrt.segmentSize * 2 + Kcrt.segmentSize ~/ 2, 1);
    await put('a.bin', Kcrt.encrypt(masterKey: key, kind: KcrtKind.filePart, fileUid: uid(10), partIndex: 0,
        partCount: 1, plaintext: a, metadata: {'name': 'report.pdf', 'path': '/Docs'}));
    // B: two parts.
    final b0 = _data(100, 2), b1 = _data(50, 3);
    await put('b0.bin', Kcrt.encrypt(masterKey: key, kind: KcrtKind.filePart, fileUid: uid(40), partIndex: 0,
        partCount: 2, plaintext: b0, metadata: {'name': 'notes.txt', 'path': '/'}));
    await put('b1.bin', Kcrt.encrypt(masterKey: key, kind: KcrtKind.filePart, fileUid: uid(40), partIndex: 1,
        partCount: 2, plaintext: b1));
    // C: part 2 of 2 only (part 1 missing).
    await put('c1.bin', Kcrt.encrypt(masterKey: key, kind: KcrtKind.filePart, fileUid: uid(70), partIndex: 1,
        partCount: 2, plaintext: _data(10, 4)));
    // D: tampered.
    final d = await Kcrt.encrypt(masterKey: key, kind: KcrtKind.filePart, fileUid: uid(90), partIndex: 0,
        partCount: 1, plaintext: _data(300, 5), metadata: {'name': 'tampered.txt'});
    d[d.length - 20] ^= 1;
    File('${inDir.path}/d.bin').writeAsBytesSync(d);
    // E: a name that tries to escape the output folder.
    final e = _data(20, 6);
    await put('e.bin', Kcrt.encrypt(masterKey: key, kind: KcrtKind.filePart, fileUid: uid(120), partIndex: 0,
        partCount: 1, plaintext: e, metadata: {'name': '../../evil.txt', 'path': '/../../..'}));
    // G: a second file with the same name and folder as A must not overwrite it.
    final g = _data(77, 8);
    await put('g.bin', Kcrt.encrypt(masterKey: key, kind: KcrtKind.filePart, fileUid: uid(150), partIndex: 0,
        partCount: 1, plaintext: g, metadata: {'name': 'report.pdf', 'path': '/Docs'}));
    // F: not a Keepcrate file.
    File('${inDir.path}/photo.jpg').writeAsBytesSync(_data(500, 7));

    final proc = await Process.start('node', ['tools/kcrt-decrypt.mjs', '--out', outDir.path, inDir.path]);
    // Exactly what the app's "Copy words" button puts on the clipboard.
    final copied = [for (final (i, w) in words.split(' ').indexed) '${i + 1}. $w'].join('\n');
    proc.stdin.writeln(copied);
    await proc.stdin.close();
    final stdoutText = await proc.stdout.transform(utf8.decoder).join();
    final stderrText = await proc.stderr.transform(utf8.decoder).join();
    final code = await proc.exitCode;

    expect(stderrText, isEmpty);
    final reports = {
      File('${outDir.path}/Docs/report.pdf').readAsBytesSync().length,
      File('${outDir.path}/Docs/report (2).pdf').readAsBytesSync().length,
    };
    expect(reports, {a.length, g.length}, reason: 'same-name files are both kept');
    expect(File('${outDir.path}/notes.txt').readAsBytesSync(), [...b0, ...b1]);
    expect(stdoutText, contains('INCOMPLETE'));
    expect(stdoutText, contains('FAILED'));
    expect(File('${outDir.path}/tampered.txt').existsSync(), isFalse);
    // The escaping name is kept inside the output folder.
    expect(File('${root.path}/evil.txt').existsSync(), isFalse);
    expect(File('${outDir.path}/.._.._evil.txt').readAsBytesSync(), e);
    expect(stdoutText, contains('Recovered 4 file(s). Incomplete: 1. Failed: 1. Not Keepcrate: 1.'));
    expect(code, 1, reason: 'non-zero exit when anything is incomplete or failed');
    expect(stdoutText, isNot(contains(words.split(' ').first)), reason: 'words are never echoed');
  }, skip: hasNode ? false : 'Node.js not installed');
}
