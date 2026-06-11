// Layer 6: export every file, decrypted, into a folder on this device.
// Virtual folders become sub-folders with safe names; nothing is ever
// overwritten ("name (2).ext"); each file is written as "<name>.part" and
// renamed only when complete; files that fail are skipped and reported.
import 'dart:io';

import '../models.dart';
import 'drive_tools_api.dart';

/// The placeholder file "New folder" uploads; exported as just the folder.
const String folderPlaceholderName = '.folder_placeholder';

const _reserved = {
  'CON', 'PRN', 'AUX', 'NUL', //
  'COM1', 'COM2', 'COM3', 'COM4', 'COM5', 'COM6', 'COM7', 'COM8', 'COM9',
  'LPT1', 'LPT2', 'LPT3', 'LPT4', 'LPT5', 'LPT6', 'LPT7', 'LPT8', 'LPT9',
};

/// One safe path segment: no separators, no "..", no characters Windows
/// refuses, no trailing dots/spaces, and no reserved device names (CON,
/// NUL, COM1, ... also with an extension, e.g. "con.txt").
String sanitizeSegment(String raw) {
  var s = raw.replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1F]'), '_').trim();
  s = s.replaceAll(RegExp(r'[. ]+$'), '');
  if (s.isEmpty || s == '.' || s == '..' || RegExp(r'^\.+$').hasMatch(s)) return '_';
  final dot = s.indexOf('.');
  final stem = (dot < 0 ? s : s.substring(0, dot)).toUpperCase();
  if (_reserved.contains(stem)) {
    s = dot < 0 ? '${s}_' : '${s.substring(0, dot)}_${s.substring(dot)}';
  }
  if (s.length > 200) s = s.substring(0, 200);
  return s;
}

/// The sub-folder segments for a virtual path like "/Work/2026".
List<String> sanitizeFolders(String virtualPath) =>
    virtualPath.split('/').where((p) => p.trim().isNotEmpty).map(sanitizeSegment).toList();

/// [path] if free, else "name (2).ext", "name (3).ext", ...; a name whose
/// ".part" exists counts as taken.
Future<String> freePath(String path) async {
  Future<bool> taken(String p) async =>
      await File(p).exists() || await Directory(p).exists() || await File('$p.part').exists();
  if (!await taken(path)) return path;
  final sep = path.lastIndexOf(RegExp(r'[\\/]'));
  final dir = path.substring(0, sep + 1);
  final name = path.substring(sep + 1);
  final dot = name.lastIndexOf('.');
  final stem = dot > 0 ? name.substring(0, dot) : name;
  final ext = dot > 0 ? name.substring(dot) : '';
  for (var n = 2;; n++) {
    final candidate = '$dir$stem ($n)$ext';
    if (!await taken(candidate)) return candidate;
  }
}

Future<ExportReport> runExport(
  List<TgFile> files,
  Stream<List<int>> Function(TgFile file) open,
  String folderPath, {
  void Function(ToolProgress p)? onProgress,
  ToolCancel? cancel,
}) async {
  final sep = Platform.pathSeparator;
  final root = Directory(folderPath);
  await root.create(recursive: true);
  var exported = 0;
  final failed = <String>[];

  for (var i = 0; i < files.length; i++) {
    final f = files[i];
    onProgress?.call(ToolProgress(done: i, total: files.length, currentName: f.name));
    if (cancel?.isCancelled ?? false) {
      return ExportReport(exported: exported, failed: failed, folderPath: folderPath, cancelled: true);
    }
    final dir = [root.path, ...sanitizeFolders(f.path)].join(sep);
    if (f.name == folderPlaceholderName) {
      try {
        await Directory(dir).create(recursive: true);
      } catch (_) {
        failed.add(f.path);
      }
      continue;
    }

    File? part;
    IOSink? sink;
    try {
      await Directory(dir).create(recursive: true);
      final target = await freePath('$dir$sep${sanitizeSegment(f.name)}');
      part = File('$target.part');
      sink = part.openWrite();
      var written = 0;
      await for (final chunk in open(f)) {
        sink.add(chunk);
        written += chunk.length;
      }
      await sink.flush();
      await sink.close();
      sink = null;
      if (written != f.size) throw StateError('got $written of ${f.size} bytes');
      if (await File(target).exists()) throw const FileSystemException('target appeared during export');
      await part.rename(target);
      exported++;
    } catch (_) {
      try {
        await sink?.close();
      } catch (_) {}
      try {
        if (part != null && await part.exists()) await part.delete();
      } catch (_) {}
      failed.add(f.path == '/' ? f.name : '${f.path}/${f.name}');
    }
  }
  onProgress?.call(ToolProgress(done: files.length, total: files.length));
  return ExportReport(exported: exported, failed: failed, folderPath: folderPath);
}
