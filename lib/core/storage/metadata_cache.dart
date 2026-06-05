import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../crypto/kcrt_format.dart';
import '../telegram/models.dart';

/// The last good file list, kept on this device so the dashboard can show
/// it when Telegram can't be reached (B-06).
///
/// S4: the list holds every file name, so it is stored as a KCRT blob under
/// a key derived from the master key ([setKey]). Without a key nothing is
/// written and nothing is read. [clear] forgets the key (lock); the file on
/// disk stays encrypted. [clearCache] also deletes the file (logout).
class MetadataCache {
  MetadataCache({Future<Directory> Function()? directory}) : _directory = directory;

  static const _fileName = 'tg_drive_metadata.kcrt';

  /// Written by older versions in plain text; deleted on sight.
  static const _legacyPlainName = 'tg_drive_metadata.json';

  final Future<Directory> Function()? _directory;
  Uint8List? _key;

  Future<File> _file(String name) async {
    final dir = await (_directory?.call() ?? getApplicationDocumentsDirectory());
    return File('${dir.path}${Platform.pathSeparator}$name');
  }

  /// Sets (a copy of) the 32-byte cache key, or forgets it with null.
  void setKey(Uint8List? key) {
    _key?.fillRange(0, _key!.length, 0);
    _key = (key == null || key.length != 32) ? null : Uint8List.fromList(key);
  }

  bool get hasKey => _key != null;

  /// Lock: forget the key. The cached list can't be read until [setKey].
  Future<void> clear() async => setKey(null);

  Future<void> _deletePlainLeftover() async {
    try {
      final old = await _file(_legacyPlainName);
      if (await old.exists()) await old.delete();
    } catch (_) {}
  }

  Future<List<TgFile>> loadFiles() async {
    if (kIsWeb) return [];
    final key = _key;
    if (key == null) return [];
    try {
      await _deletePlainLeftover();
      final file = await _file(_fileName);
      if (!await file.exists()) return [];
      final opened = await Kcrt.decrypt(masterKey: key, blob: await file.readAsBytes());
      final list = jsonDecode(utf8.decode(opened.plaintext)) as List<dynamic>;
      return list.map((json) => TgFile.fromJson(json as Map<String, dynamic>)).toList();
    } catch (e) {
      // Another key, damaged or unreadable: no cached list (never garbage).
      return [];
    }
  }

  Future<void> saveFiles(List<TgFile> files) async {
    if (kIsWeb) return;
    final key = _key;
    if (key == null) return; // never write the list in plain text
    try {
      await _deletePlainLeftover();
      final blob = await Kcrt.encrypt(
        masterKey: key,
        kind: KcrtKind.fileList,
        fileUid: Kcrt.randomBytes(16),
        partIndex: 0,
        partCount: 1,
        plaintext: utf8.encode(jsonEncode(files.map((f) => f.toJson()).toList())),
      );
      final file = await _file(_fileName);
      final tmp = File('${file.path}.tmp');
      await tmp.writeAsBytes(blob, flush: true);
      await tmp.rename(file.path);
    } catch (e) {
      debugPrint('MetadataCache: could not save (${e.runtimeType})');
    }
  }

  /// When the cached list was last saved, i.e. the last successful sync.
  Future<DateTime?> lastSavedAt() async {
    if (kIsWeb) return null;
    try {
      final file = await _file(_fileName);
      if (!await file.exists()) return null;
      return await file.lastModified();
    } catch (e) {
      return null;
    }
  }

  /// Logout: forget the key and delete the cached list.
  Future<void> clearCache() async {
    setKey(null);
    if (kIsWeb) return;
    try {
      final file = await _file(_fileName);
      if (await file.exists()) await file.delete();
    } catch (e) {
      debugPrint('MetadataCache: could not delete (${e.runtimeType})');
    }
    await _deletePlainLeftover();
  }
}
