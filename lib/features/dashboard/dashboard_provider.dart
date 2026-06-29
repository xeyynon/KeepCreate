import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';
import '../../core/providers.dart';
import '../../core/telegram/models.dart';
import '../../core/telegram/drive_errors.dart';
import '../../core/telegram/telegram_client.dart';

class DashboardState {
  final List<TgFile> files;
  final bool isLoading;
  final double? uploadProgress;
  final String? uploadingFileName;
  final String currentCategory; // 'All', 'Images', 'Videos', 'Audio', 'Documents'
  final String searchQuery;
  final String currentPath; // E.g., '/' or '/Documents'
  final String? errorMessage;

  /// Set when the last sync with Telegram failed. The list on screen is then
  /// the last good one, from [listSavedAt]. Cleared by a successful sync.
  final String? syncProblem;
  final DateTime? listSavedAt;

  DashboardState({
    required this.files,
    required this.isLoading,
    this.uploadProgress,
    this.uploadingFileName,
    required this.currentCategory,
    required this.searchQuery,
    required this.currentPath,
    this.errorMessage,
    this.syncProblem,
    this.listSavedAt,
  });

  DashboardState copyWith({
    List<TgFile>? files,
    bool? isLoading,
    double? uploadProgress,
    String? uploadingFileName,
    String? currentCategory,
    String? searchQuery,
    String? currentPath,
    String? errorMessage,
    bool clearError = false,
    String? syncProblem,
    bool clearSyncProblem = false,
    DateTime? listSavedAt,
  }) {
    return DashboardState(
      files: files ?? this.files,
      isLoading: isLoading ?? this.isLoading,
      uploadProgress: uploadProgress, // Allow setting to null
      uploadingFileName: uploadingFileName, // Allow setting to null
      currentCategory: currentCategory ?? this.currentCategory,
      searchQuery: searchQuery ?? this.searchQuery,
      currentPath: currentPath ?? this.currentPath,
      errorMessage: clearError ? null : (errorMessage ?? this.errorMessage),
      syncProblem: clearSyncProblem ? null : (syncProblem ?? this.syncProblem),
      listSavedAt: listSavedAt ?? this.listSavedAt,
    );
  }
}

class DashboardNotifier extends StateNotifier<DashboardState> {
  final Ref _ref;

  DashboardNotifier(this._ref) : super(_initial()) {
    // Load cached files initially
    _loadCachedFiles();
    // Remove .part files left by downloads this app started and never
    // finished (app killed mid-download). Only recorded paths are touched.
    _ref.read(partFileLedgerProvider).cleanUp();
  }

  /// N5: bumped by [reset]. Work that started before a reset must not put
  /// file names back on screen or into the cache afterwards.
  int _generation = 0;

  static DashboardState _initial() => DashboardState(
        files: [],
        isLoading: false,
        currentCategory: 'All',
        searchQuery: '',
        currentPath: '/',
      );

  /// Lock / logout (S4): drop every file name from memory and make the
  /// local cache unreadable until the next unlock.
  Future<void> reset() async {
    _generation++;
    state = _initial();
    await _ref.read(metadataCacheProvider).clear();
  }

  /// Gives the local cache the key derived from the unlocked master key
  /// (none while locked, so nothing is written in plain text).
  Future<void> _syncCacheKey(int gen) async {
    final client = _ref.read(telegramClientProvider);
    final key = client is DeviceCacheKeySource ? await (client as DeviceCacheKeySource).deviceCacheKey() : null;
    if (gen != _generation) {
      key?.fillRange(0, key.length, 0); // a reset ran meanwhile: don't re-arm the cache
      return;
    }
    _ref.read(metadataCacheProvider).setKey(key);
    key?.fillRange(0, key.length, 0);
  }

  Future<void> _loadCachedFiles() async {
    final gen = _generation;
    final cache = _ref.read(metadataCacheProvider);
    await _syncCacheKey(gen);
    final cached = await cache.loadFiles();
    final savedAt = await cache.lastSavedAt();
    if (gen != _generation || !mounted) return;
    if (cached.isNotEmpty) {
      state = state.copyWith(files: cached, listSavedAt: savedAt);
    }
  }

  Future<void> fetchFiles() async {
    final gen = _generation;
    bool stale() => gen != _generation || !mounted;
    state = state.copyWith(isLoading: true);
    try {
      final client = _ref.read(telegramClientProvider);
      final remoteFiles = await client.listFiles();
      if (stale()) return;

      // Only a successful read replaces the cache (B-06).
      await _syncCacheKey(gen);
      if (stale()) return;
      await _ref.read(metadataCacheProvider).saveFiles(remoteFiles);
      if (stale()) return;

      state = state.copyWith(
        files: remoteFiles,
        isLoading: false,
        clearSyncProblem: true,
        listSavedAt: DateTime.now(),
      );
    } on DriveReadException catch (e) {
      // Keep the last good list on screen and say why it may be out of date.
      debugPrint('Dashboard load failed: ${errorForLog(e)}');
      if (stale()) return;
      state = state.copyWith(isLoading: false, syncProblem: e.userMessage);
    } catch (e) {
      debugPrint('Dashboard load failed: ${errorForLog(e)}');
      if (stale()) return;
      state = state.copyWith(
        isLoading: false,
        syncProblem: 'Keepcrate could not read your file list. Keepcrate did not change anything.',
      );
    }
  }

  Future<void> uploadFile(String localPath) async {
    final name = localPath.split(Platform.isWindows ? '\\' : '/').last;
    state = state.copyWith(
      uploadProgress: 0.0,
      uploadingFileName: name,
    );

    try {
      final client = _ref.read(telegramClientProvider);
      await client.uploadFile(
        localPath,
        state.currentPath,
        onProgress: (progress) {
          state = state.copyWith(
            uploadProgress: progress,
            uploadingFileName: name,
          );
        },
      );

      // Refresh files list
      await fetchFiles();
    } catch (e) {
      debugPrint('Upload failed: ${errorForLog(e)}');
      state = state.copyWith(errorMessage: actionErrorMessage(DriveAction.upload, e));
    } finally {
      state = state.copyWith(
        uploadProgress: null,
        uploadingFileName: null,
      );
    }
  }

  /// Saves [file] next to [localSavePath] and returns the path used.
  /// S8: never overwrites: if the name is taken, "name (2).ext" and so on.
  /// Bytes go to `<path>.part` first and are renamed only when complete; on
  /// any failure the .part file is deleted.
  Future<String> downloadFile(TgFile file, String localSavePath, {void Function(double)? onProgress}) async {
    final target = await freeDownloadPath(localSavePath);
    final part = File('$target.part');
    final ledger = _ref.read(partFileLedgerProvider);
    IOSink? sink;
    try {
      await ledger.add(part.path);
      if (!await part.parent.exists()) await part.parent.create(recursive: true);
      sink = part.openWrite();
      var downloaded = 0;
      await for (final chunk in _ref.read(telegramClientProvider).streamFile(file)) {
        sink.add(chunk);
        downloaded += chunk.length;
        if (file.size > 0) onProgress?.call(downloaded / file.size);
      }
      await sink.flush();
      await sink.close();
      sink = null;
      if (downloaded != file.size) {
        throw StateError('download incomplete: $downloaded of ${file.size} bytes');
      }
      // Re-check right before the rename: never replace a file that
      // appeared meanwhile.
      if (await File(target).exists()) {
        throw const FileSystemException(nameTakenDuringDownload);
      }
      await part.rename(target);
      await ledger.remove(part.path);
      return target;
    } catch (e) {
      try {
        await sink?.close();
      } catch (_) {}
      try {
        if (await part.exists()) await part.delete();
        await ledger.remove(part.path);
      } catch (_) {}
      rethrow;
    }
  }

  /// [path] if nothing is there, else "name (2).ext", "name (3).ext", ...
  /// (also skipping names whose .part file exists).
  static Future<String> freeDownloadPath(String path) async {
    Future<bool> taken(String p) async => await File(p).exists() || await File('$p.part').exists();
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

  Future<void> createFolder(String folderName) async {
    state = state.copyWith(isLoading: true);
    try {
      final tempDir = await getTemporaryDirectory();
      final placeholderFile = File('${tempDir.path}/.folder_placeholder');
      await placeholderFile.writeAsString('placeholder');
      
      final client = _ref.read(telegramClientProvider);
      final targetPath = state.currentPath == '/' ? '/$folderName' : '${state.currentPath}/$folderName';
      
      await client.uploadFile(placeholderFile.path, targetPath);
      
      // Clean up
      if (await placeholderFile.exists()) {
        await placeholderFile.delete();
      }
      
      // Refresh
      await fetchFiles();
    } catch (e) {
      debugPrint('Create folder failed: ${errorForLog(e)}');
      state = state.copyWith(isLoading: false, errorMessage: actionErrorMessage(DriveAction.newFolder, e));
    }
  }

  Future<void> deleteFile(TgFile file) async {
    state = state.copyWith(isLoading: true);
    try {
      final client = _ref.read(telegramClientProvider);
      await client.deleteFile(file);

      // Refresh files list
      await fetchFiles();
    } catch (e) {
      debugPrint('Delete failed: ${errorForLog(e)}');
      state = state.copyWith(isLoading: false, errorMessage: actionErrorMessage(DriveAction.delete, e));
    }
  }

  void setCategory(String category) {
    state = state.copyWith(currentCategory: category);
  }

  void setSearchQuery(String query) {
    state = state.copyWith(searchQuery: query);
  }

  void changePath(String path) {
    state = state.copyWith(currentPath: path);
  }

  void clearError() {
    state = state.copyWith(clearError: true);
  }

  // Get filtered files for the current view
  List<TgFile> getFilteredFiles() {
    // 1. Filter by Virtual Path (only show files directly in currentPath)
    var result = state.files.where((f) => f.path == state.currentPath).toList();

    // 2. Filter by Category
    if (state.currentCategory != 'All') {
      result = result.where((f) {
        switch (state.currentCategory) {
          case 'Images':
            return f.isImage;
          case 'Videos':
            return f.isVideo;
          case 'Audio':
            return f.isAudio;
          case 'Documents':
            return !f.isImage && !f.isVideo && !f.isAudio;
          default:
            return true;
        }
      }).toList();
    }

    // 3. Filter by Search Query
    if (state.searchQuery.isNotEmpty) {
      final query = state.searchQuery.toLowerCase();
      result = result.where((f) => f.name.toLowerCase().contains(query)).toList();
    }

    // Sort by uploaded date descending
    result.sort((a, b) => b.uploadedAt.compareTo(a.uploadedAt));
    return result;
  }

  // Get subfolders in the current virtual directory path
  List<TgFolder> getSubFolders() {
    final subFolderPaths = <String>{};
    final currentPathSlash = state.currentPath == '/' ? '/' : '${state.currentPath}/';

    for (final file in state.files) {
      if (file.path.startsWith(currentPathSlash) && file.path != state.currentPath) {
        // Extract the next directory segment
        final relativePath = file.path.substring(currentPathSlash.length);
        final segment = relativePath.split('/').first;
        if (segment.isNotEmpty) {
          subFolderPaths.add(currentPathSlash + segment);
        }
      }
    }

    return subFolderPaths.map((path) {
      final name = path.split('/').last;
      return TgFolder(name: name, path: path);
    }).toList();
  }
}

// ------------------------------------------------------------ error text

/// Detail of the last download name clash (log text, not shown to the user).
const nameTakenDuringDownload = 'Another file with that name appeared in the folder during the download.';

/// A short, token-free description for logs: the type, plus the detail field
/// for Keepcrate's own errors. Never `toString()` of an unknown error: a
/// network error can carry the bot URL, and the URL holds the bot token.
String errorForLog(Object e) {
  if (e is DriveReadException) return 'DriveReadException(${e.problem.name}): ${_scrubToken(e.detail)}';
  if (e is DriveWriteException) return 'DriveWriteException: ${_scrubToken(e.detail)}';
  if (e is FileSystemException) return 'FileSystemException (os error ${e.osError?.errorCode ?? '-'})';
  return e.runtimeType.toString();
}

/// Second line of defence: the client already redacts its details, but a
/// bot token ("123456:AA…", or "bot123456:…" in a URL) never reaches a log.
String _scrubToken(String s) => s
    .replaceAll(RegExp(r'bot\d+:[^\s/]+'), 'bot<token>')
    .replaceAll(RegExp(r'\d{5,}:[A-Za-z0-9_-]{20,}'), '<token>');

enum DriveAction { upload, newFolder, delete }

/// The user message for a failed upload, new folder or delete (copy rules
/// K12: what happened, the cause, what to do). Raw exception text never
/// reaches the screen.
String actionErrorMessage(DriveAction action, Object e) {
  if (e is DriveWriteException) return e.userMessage;
  if (e is DriveReadException) return e.userMessage;
  final network = e is SocketException || e is TimeoutException || e is HttpException;
  switch (action) {
    case DriveAction.upload:
      if (e is FileSystemException) {
        return 'The upload stopped. Keepcrate could not read the file on this device. Keepcrate did not add it to your drive.';
      }
      return network
          ? 'The upload stopped. Keepcrate could not connect to Telegram. Keepcrate did not add the file to your drive.'
          : 'The upload stopped. Keepcrate did not add the file to your drive. Try again.';
    case DriveAction.newFolder:
      return network
          ? 'Keepcrate could not make the folder. Keepcrate could not connect to Telegram. Try again.'
          : 'Keepcrate could not make the folder. Keepcrate did not change your drive. Try again.';
    case DriveAction.delete:
      return network
          ? 'Keepcrate could not delete the file. Keepcrate could not connect to Telegram. Try again.'
          : 'Keepcrate could not delete the file. The file is still in your drive. Try again.';
  }
}

/// The user message for a failed download to the device.
String downloadErrorMessage(Object e) {
  if (e is DriveReadException) {
    switch (e.problem) {
      case DriveReadProblem.network:
        return 'The download stopped. Keepcrate could not connect to Telegram. Check the connection, then try again.';
      case DriveReadProblem.access:
        return 'The download stopped. Telegram refused access to your chat. Make sure that your bot is still in the chat.';
      case DriveReadProblem.locked:
      case DriveReadProblem.missing:
      case DriveReadProblem.tampered:
      case DriveReadProblem.foreignPin:
        return 'The download stopped. Keepcrate could not decrypt the parts of this file. Keepcrate did not save a partial file.';
    }
  }
  if (e is FileSystemException && e.message == nameTakenDuringDownload) {
    return 'The download stopped. A different file with the same name appeared in the folder. Keepcrate did not replace it.';
  }
  if (e is FileSystemException) {
    return 'The download stopped. Keepcrate could not write to that folder. Choose a different folder, then try again.';
  }
  if (e is SocketException || e is TimeoutException || e is HttpException) {
    return 'The download stopped. Keepcrate could not connect to Telegram. Check the connection, then try again.';
  }
  return 'The download stopped. Keepcrate did not save a partial file. Try again.';
}

/// The cause and action after "Keepcrate could not open the PDF." (or the
/// text) in the viewer. At most two sentences, so the whole message keeps
/// to three (K5).
String viewerErrorMessage(Object e) {
  if (e is DriveReadException) {
    switch (e.problem) {
      case DriveReadProblem.network:
        return 'Keepcrate could not connect to Telegram. Check the connection, then tap Retry.';
      case DriveReadProblem.access:
        return 'Telegram refused access to your chat. Make sure that your bot is still in the chat.';
      case DriveReadProblem.locked:
      case DriveReadProblem.missing:
      case DriveReadProblem.tampered:
      case DriveReadProblem.foreignPin:
        return 'Keepcrate could not decrypt the parts of this file. Tap Retry.';
    }
  }
  if (e is SocketException || e is TimeoutException || e is HttpException) {
    return 'Keepcrate could not connect to Telegram. Check the connection, then tap Retry.';
  }
  return 'Tap Retry.';
}

/// The `.part` files this app's downloads created and have not finished,
/// kept in a small JSON file so they can be removed after a crash. Only
/// these exact paths are ever deleted; user folders are never scanned.
class PartFileLedger {
  PartFileLedger({Future<Directory> Function()? directory}) : _directory = directory;
  final Future<Directory> Function()? _directory;
  Future<void> _lock = Future.value();

  Future<File> _file() async {
    final dir = await (_directory?.call() ?? getApplicationSupportDirectory());
    return File('${dir.path}${Platform.pathSeparator}pending_downloads.json');
  }

  Future<List<String>> _read() async {
    try {
      final f = await _file();
      if (!await f.exists()) return [];
      return List<String>.from(jsonDecode(await f.readAsString()) as List);
    } catch (_) {
      return [];
    }
  }

  Future<void> _write(List<String> paths) async {
    final f = await _file();
    if (paths.isEmpty) {
      if (await f.exists()) await f.delete();
      return;
    }
    await f.writeAsString(jsonEncode(paths), flush: true);
  }

  Future<T> _serial<T>(Future<T> Function() body) {
    final run = _lock.then((_) => body());
    _lock = run.then((_) {}, onError: (_) {});
    return run;
  }

  Future<List<String>> pending() => _serial(_read);

  Future<void> add(String partPath) => _serial(() async {
        final paths = await _read();
        if (!paths.contains(partPath)) paths.add(partPath);
        await _write(paths);
      });

  Future<void> remove(String partPath) => _serial(() async {
        final paths = await _read()..remove(partPath);
        await _write(paths);
      });

  /// Deletes every recorded `.part` file that still exists, then forgets
  /// them. Paths not ending in `.part` are dropped without being touched.
  Future<void> cleanUp() => _serial(() async {
        try {
          for (final p in await _read()) {
            if (!p.endsWith('.part')) continue;
            try {
              final f = File(p);
              if (await f.exists()) await f.delete();
            } catch (_) {}
          }
          await _write([]);
        } catch (_) {
          // Best effort: a leftover .part is harmless and retried next start.
        }
      });
}

final partFileLedgerProvider = Provider<PartFileLedger>((ref) => PartFileLedger());

final dashboardProvider = StateNotifierProvider<DashboardNotifier, DashboardState>((ref) {
  return DashboardNotifier(ref);
});
