import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import '../telegram/models.dart';

class MetadataCache {
  static const _fileName = 'tg_drive_metadata.json';

  Future<File> get _localFile async {
    final directory = await getApplicationDocumentsDirectory();
    return File('${directory.path}/$_fileName');
  }

  Future<List<TgFile>> loadFiles() async {
    if (kIsWeb) {
      // In Web, we'd use browser localStorage or local memory
      return [];
    }
    try {
      final file = await _localFile;
      if (!await file.exists()) {
        return [];
      }
      final contents = await file.readAsString();
      final List<dynamic> jsonList = jsonDecode(contents);
      return jsonList.map((json) => TgFile.fromJson(json as Map<String, dynamic>)).toList();
    } catch (e) {
      print('MetadataCache Error: $e');
      return [];
    }
  }

  Future<void> saveFiles(List<TgFile> files) async {
    if (kIsWeb) return;
    try {
      final file = await _localFile;
      final jsonList = files.map((f) => f.toJson()).toList();
      await file.writeAsString(jsonEncode(jsonList));
    } catch (e) {
      print('MetadataCache Error: $e');
    }
  }

  Future<void> clearCache() async {
    if (kIsWeb) return;
    try {
      final file = await _localFile;
      if (await file.exists()) {
        await file.delete();
      }
    } catch (e) {
      print('MetadataCache Error: $e');
    }
  }
}
