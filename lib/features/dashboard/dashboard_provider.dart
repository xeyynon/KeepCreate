import 'dart:io';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';
import '../../core/providers.dart';
import '../../core/telegram/models.dart';

class DashboardState {
  final List<TgFile> files;
  final bool isLoading;
  final double? uploadProgress;
  final String? uploadingFileName;
  final String currentCategory; // 'All', 'Images', 'Videos', 'Audio', 'Documents'
  final String searchQuery;
  final String currentPath; // E.g., '/' or '/Documents'
  final String? errorMessage;

  DashboardState({
    required this.files,
    required this.isLoading,
    this.uploadProgress,
    this.uploadingFileName,
    required this.currentCategory,
    required this.searchQuery,
    required this.currentPath,
    this.errorMessage,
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
    );
  }
}

class DashboardNotifier extends StateNotifier<DashboardState> {
  final Ref _ref;

  DashboardNotifier(this._ref)
      : super(DashboardState(
          files: [],
          isLoading: false,
          currentCategory: 'All',
          searchQuery: '',
          currentPath: '/',
        )) {
    // Load cached files initially
    _loadCachedFiles();
  }

  Future<void> _loadCachedFiles() async {
    final cache = _ref.read(metadataCacheProvider);
    final cached = await cache.loadFiles();
    if (cached.isNotEmpty) {
      state = state.copyWith(files: cached);
    }
  }

  Future<void> fetchFiles() async {
    state = state.copyWith(isLoading: true);
    try {
      final client = _ref.read(telegramClientProvider);
      final remoteFiles = await client.listFiles();
      
      // Save to cache
      await _ref.read(metadataCacheProvider).saveFiles(remoteFiles);
      
      state = state.copyWith(files: remoteFiles, isLoading: false);
    } catch (e) {
      print('Dashboard Load Error: $e');
      state = state.copyWith(isLoading: false);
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
      print('Upload Error: $e');
      state = state.copyWith(
        errorMessage: e.toString().replaceAll('Exception: ', ''),
      );
    } finally {
      state = state.copyWith(
        uploadProgress: null,
        uploadingFileName: null,
      );
    }
  }

  Future<void> downloadFile(TgFile file, String localSavePath, {void Function(double)? onProgress}) async {
    try {
      final client = _ref.read(telegramClientProvider);
      final stream = client.streamFile(file);
      final saveFile = File(localSavePath);
      
      // Ensure parent directories exist
      final parentDir = saveFile.parent;
      if (!await parentDir.exists()) {
        await parentDir.create(recursive: true);
      }

      final sink = saveFile.openWrite();
      int downloaded = 0;

      await for (final chunk in stream) {
        sink.add(chunk);
        downloaded += chunk.length;
        if (file.size > 0) {
          onProgress?.call(downloaded / file.size);
        }
      }
      await sink.close();
      print('File downloaded successfully to: $localSavePath');
    } catch (e) {
      print('Download Error: $e');
      rethrow;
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
      print('Create Folder Error: $e');
      state = state.copyWith(
        isLoading: false,
        errorMessage: e.toString().replaceAll('Exception: ', ''),
      );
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
      print('Delete Error: $e');
      state = state.copyWith(
        isLoading: false,
        errorMessage: e.toString().replaceAll('Exception: ', ''),
      );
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

final dashboardProvider = StateNotifierProvider<DashboardNotifier, DashboardState>((ref) {
  return DashboardNotifier(ref);
});
