import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:file_picker/file_picker.dart';
import 'package:go_router/go_router.dart';
import 'package:flutter_animate/flutter_animate.dart';
import 'dashboard_provider.dart';
import '../auth/auth_provider.dart';
import '../../core/theme/app_theme.dart';
import '../../core/telegram/models.dart';
import '../../core/providers.dart';

class DashboardScreen extends ConsumerStatefulWidget {
  const DashboardScreen({Key? key}) : super(key: key);

  @override
  ConsumerState<DashboardScreen> createState() => _DashboardScreenState();
}

class _DashboardScreenState extends ConsumerState<DashboardScreen> {
  final _searchController = TextEditingController();
  bool _isGridView = true;

  @override
  void initState() {
    super.initState();
    // Fetch files on screen load
    WidgetsBinding.instance.addPostFrameCallback((_) {
      ref.read(dashboardProvider.notifier).fetchFiles();
    });
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _pickAndUploadFile() async {
    final result = await FilePicker.platform.pickFiles(
      allowMultiple: false,
    );

    if (result != null && result.files.single.path != null) {
      final path = result.files.single.path!;
      ref.read(dashboardProvider.notifier).uploadFile(path);
    }
  }

  Future<void> _createNewFolder() async {
    final controller = TextEditingController();
    showDialog(
      context: context,
      builder: (context) {
        return AlertDialog(
          backgroundColor: AppTheme.getSurfaceColor(context),
          title: Text(
            'Create Virtual Folder',
            style: TextStyle(color: AppTheme.getTextPrimary(context)),
          ),
          content: TextField(
            controller: controller,
            autofocus: true,
            style: TextStyle(color: AppTheme.getTextPrimary(context)),
            decoration: InputDecoration(
              hintText: 'Folder Name',
              hintStyle: TextStyle(color: AppTheme.getTextSecondary(context).withOpacity(0.7)),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text('Cancel', style: TextStyle(color: AppTheme.getTextSecondary(context))),
            ),
            ElevatedButton(
              onPressed: () {
                final name = controller.text.trim();
                if (name.isNotEmpty) {
                  Navigator.pop(context);
                  ref.read(dashboardProvider.notifier).createFolder(name);
                }
              },
              child: const Text('Create'),
            ),
          ],
        );
      },
    );
  }

  Future<void> _downloadFile(TgFile file) async {
    bool isDialogOpen = false;
    BuildContext? dialogContext;
    try {
      String? savePath;
      if (Platform.isAndroid || Platform.isIOS) {
        final dirPath = await FilePicker.platform.getDirectoryPath(
          dialogTitle: 'Select folder to save ${file.name}',
        );
        if (dirPath != null) {
          savePath = dirPath.endsWith('/') || dirPath.endsWith('\\')
              ? '$dirPath${file.name}'
              : '$dirPath/${file.name}';
        }
      } else {
        savePath = await FilePicker.platform.saveFile(
          dialogTitle: 'Save ${file.name}',
          fileName: file.name,
        );
      }

      if (savePath != null) {
        // Show download progress dialog
        isDialogOpen = true;
        showDialog(
          context: context,
          barrierDismissible: false,
          builder: (ctx) {
            dialogContext = ctx;
            return Consumer(
              builder: (context, ref, child) {
                return AlertDialog(
                  backgroundColor: AppTheme.getSurfaceColor(context),
                  title: Text(
                    'Downloading File',
                    style: TextStyle(color: AppTheme.getTextPrimary(context)),
                  ),
                  content: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        'Saving to: ${savePath!.split(Platform.isWindows ? '\\' : '/').last}',
                        style: TextStyle(color: AppTheme.getTextSecondary(context)),
                      ),
                      const SizedBox(height: 16),
                      const LinearProgressIndicator(color: AppTheme.accentTeal),
                    ],
                  ),
                );
              },
            );
          },
        );

        await ref.read(dashboardProvider.notifier).downloadFile(file, savePath);
        
        if (mounted && isDialogOpen && dialogContext != null && dialogContext!.mounted) {
          Navigator.pop(dialogContext!); // Close progress dialog safely
          isDialogOpen = false;
        }
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('File downloaded successfully!')),
        );
      }
    } catch (e) {
      if (mounted) {
        if (isDialogOpen && dialogContext != null && dialogContext!.mounted) {
          Navigator.pop(dialogContext!); // Close dialog if open safely
          isDialogOpen = false;
        }
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Download failed: $e')),
        );
      }
    }
  }

  void _copyStreamLink(TgFile file) {
    final proxy = ref.read(localStreamProxyProvider);
    final url = proxy.getStreamUrl(file.id);
    Clipboard.setData(ClipboardData(text: url));
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Local stream URL copied to clipboard! (Seekable in VLC/IINA)')),
    );
  }

  void _navigateUp(String currentPath, DashboardNotifier notifier) {
    if (currentPath == '/') return;
    final segments = currentPath.split('/');
    segments.removeLast();
    final parentPath = segments.join('/');
    notifier.changePath(parentPath.isEmpty ? '/' : parentPath);
  }

  Future<bool?> _showExitConfirmationDialog() {
    return showDialog<bool>(
      context: context,
      builder: (context) {
        return AlertDialog(
          backgroundColor: AppTheme.getSurfaceColor(context),
          title: Text(
            'Exit Application',
            style: TextStyle(color: AppTheme.getTextPrimary(context)),
          ),
          content: Text(
            'Are you sure you want to close Telegram Drive?',
            style: TextStyle(color: AppTheme.getTextSecondary(context)),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(
                'Cancel',
                style: TextStyle(color: AppTheme.getTextSecondary(context)),
              ),
            ),
            ElevatedButton(
              onPressed: () => Navigator.pop(context, true),
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.redAccent,
              ),
              child: const Text('Exit'),
            ),
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(dashboardProvider);
    final notifier = ref.read(dashboardProvider.notifier);
    final themeMode = ref.watch(themeProvider);
    final isDark = Theme.of(context).brightness == Brightness.dark;

    // Listen to errors and surface them via floating Snackbar
    ref.listen<DashboardState>(dashboardProvider, (previous, next) {
      if (next.errorMessage != null && next.errorMessage != previous?.errorMessage) {
        final message = next.errorMessage!;
        final isAuthOrInitError = message.contains('403') || message.contains('Forbidden');
        
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  isAuthOrInitError ? 'Telegram Connection Error' : 'Operation Failed',
                  style: const TextStyle(fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 4),
                Text(message),
                if (isAuthOrInitError) ...[
                  const SizedBox(height: 8),
                  const Text(
                    '💡 Tip: Go to @xeyybot (t.me/xeyybot) on Telegram and click the "Start" button, then try again.',
                    style: TextStyle(fontSize: 12, fontStyle: FontStyle.italic, color: Colors.white70),
                  ),
                ]
              ],
            ),
            backgroundColor: Colors.redAccent,
            duration: const Duration(seconds: 7),
            behavior: SnackBarBehavior.floating,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
            action: SnackBarAction(
              label: 'DISMISS',
              textColor: Colors.white,
              onPressed: () {},
            ),
          ),
        );
        notifier.clearError();
      }
    });

    final filteredFiles = notifier.getFilteredFiles().where((f) => !f.name.startsWith('.folder_placeholder')).toList();
    final subFolders = notifier.getSubFolders();

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) async {
        if (didPop) return;
        final state = ref.read(dashboardProvider);
        final notifier = ref.read(dashboardProvider.notifier);
        if (state.currentPath != '/') {
          _navigateUp(state.currentPath, notifier);
        } else {
          final confirmExit = await _showExitConfirmationDialog();
          if (confirmExit == true) {
            await SystemNavigator.pop();
          }
        }
      },
      child: Scaffold(
      appBar: AppBar(
        backgroundColor: AppTheme.getSurfaceColor(context),
        elevation: 0,
        title: Row(
          children: [
            Icon(
              Icons.cloud_done_rounded,
              color: isDark ? AppTheme.accentCyan : AppTheme.accentIndigo,
              size: 28,
            ),
            const SizedBox(width: 10),
            Text(
              'Telegram Drive',
              style: Theme.of(context).textTheme.titleLarge?.copyWith(
                    fontWeight: FontWeight.bold,
                    letterSpacing: -0.5,
                    color: AppTheme.getTextPrimary(context),
                  ),
            ),
          ],
        ),
        actions: [
          IconButton(
            icon: Icon(
              themeMode == ThemeMode.dark ? Icons.light_mode_rounded : Icons.dark_mode_rounded,
              color: isDark ? AppTheme.accentCyan : AppTheme.accentIndigo,
            ),
            tooltip: 'Toggle Theme',
            onPressed: () => ref.read(themeProvider.notifier).toggleTheme(),
          ),
          IconButton(
            icon: Icon(
              Icons.refresh,
              color: AppTheme.getTextPrimary(context),
            ).animate(
              target: state.isLoading ? 1.0 : 0.0,
              onPlay: (controller) => controller.repeat(),
            ).rotate(duration: 1.seconds),
            onPressed: () => notifier.fetchFiles(),
          ),
          IconButton(
            icon: Icon(Icons.lock_outline, color: isDark ? AppTheme.accentCyan : AppTheme.accentIndigo),
            tooltip: 'Lock Session',
            onPressed: () => ref.read(authStateProvider.notifier).lock(),
          ),
          const SizedBox(width: 10),
        ],
      ),
      body: Stack(
        children: [
          // Background Gradient
          Container(
            decoration: BoxDecoration(
              gradient: AppTheme.getBackgroundGradient(context),
            ),
          ),

          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Search & View Controls Bar
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
                child: Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _searchController,
                        onChanged: (val) => notifier.setSearchQuery(val),
                        style: TextStyle(color: AppTheme.getTextPrimary(context)),
                        decoration: InputDecoration(
                          hintText: 'Search files...',
                          hintStyle: TextStyle(color: AppTheme.getTextSecondary(context).withOpacity(0.7)),
                          prefixIcon: Icon(Icons.search, color: AppTheme.getTextSecondary(context)),
                          suffixIcon: _searchController.text.isNotEmpty
                              ? IconButton(
                                  icon: Icon(Icons.clear, color: AppTheme.getTextSecondary(context)),
                                  onPressed: () {
                                    _searchController.clear();
                                    notifier.setSearchQuery('');
                                  },
                                )
                              : null,
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    IconButton(
                      icon: Icon(
                        _isGridView ? Icons.list_rounded : Icons.grid_view_rounded,
                        color: isDark ? AppTheme.accentCyan : AppTheme.accentIndigo,
                      ),
                      onPressed: () => setState(() => _isGridView = !_isGridView),
                    ),
                  ],
                ),
              ),

              // Category Filters Bar
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: SizedBox(
                  height: 40,
                  child: ListView(
                    scrollDirection: Axis.horizontal,
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    children: ['All', 'Images', 'Videos', 'Audio', 'Documents'].map((category) {
                      final selected = state.currentCategory == category;
                      return Container(
                        margin: const EdgeInsets.only(right: 8),
                        child: ChoiceChip(
                          label: Text(category),
                          selected: selected,
                          onSelected: (val) => notifier.setCategory(category),
                          backgroundColor: AppTheme.getSurfaceColor(context),
                          selectedColor: AppTheme.accentIndigo,
                          labelStyle: TextStyle(
                            color: selected ? Colors.white : AppTheme.getTextSecondary(context),
                            fontWeight: selected ? FontWeight.bold : FontWeight.normal,
                          ),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(10),
                            side: BorderSide(
                              color: selected ? Colors.transparent : AppTheme.getBorderColor(context),
                            ),
                          ),
                        ),
                      );
                    }).toList(),
                  ),
                ),
              ),

              // Path Navigation / Breadcrumbs Bar
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                child: Row(
                  children: [
                    if (state.currentPath != '/')
                      IconButton(
                        icon: const Icon(Icons.arrow_upward_rounded, size: 20, color: AppTheme.accentTeal),
                        onPressed: () => _navigateUp(state.currentPath, notifier),
                        constraints: const BoxConstraints(),
                        padding: const EdgeInsets.only(right: 8),
                      ),
                    Expanded(
                      child: SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Row(
                          children: _buildBreadcrumbs(state.currentPath, notifier),
                        ),
                      ),
                    ),
                    TextButton.icon(
                      icon: const Icon(Icons.create_new_folder_outlined, size: 18),
                      label: const Text('New Folder'),
                      style: TextButton.styleFrom(foregroundColor: AppTheme.accentIndigo),
                      onPressed: _createNewFolder,
                    ),
                  ],
                ),
              ),

              // Main explorer list
              Expanded(
                child: state.isLoading
                    ? const Center(child: CircularProgressIndicator(color: AppTheme.accentIndigo))
                    : (filteredFiles.isEmpty && subFolders.isEmpty)
                        ? _buildEmptyState()
                        : _isGridView
                            ? _buildGridView(subFolders, filteredFiles, notifier)
                            : _buildListView(subFolders, filteredFiles, notifier),
              ),
            ],
          ),

          // Upload progress overlay sheet
          if (state.uploadProgress != null && state.uploadingFileName != null)
            Positioned(
              left: 20,
              right: 20,
              bottom: 20,
              child: Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: AppTheme.getSurfaceColor(context),
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: AppTheme.getBorderColor(context)),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withOpacity(isDark ? 0.4 : 0.08),
                      blurRadius: 10,
                      spreadRadius: 2,
                    ),
                  ],
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        const Icon(Icons.cloud_upload_rounded, color: AppTheme.accentIndigo),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            'Uploading ${state.uploadingFileName}',
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 14,
                              color: AppTheme.getTextPrimary(context),
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        Text(
                          '${(state.uploadProgress! * 100).toStringAsFixed(0)}%',
                          style: const TextStyle(color: AppTheme.accentIndigo, fontWeight: FontWeight.bold),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    LinearProgressIndicator(
                      value: state.uploadProgress,
                      color: AppTheme.accentIndigo,
                      backgroundColor: AppTheme.getSurfaceColor(context).withOpacity(0.2),
                    ),
                  ],
                ),
              ).animate().slideY(begin: 1.0, curve: Curves.easeOutBack, duration: 400.ms),
            ),
        ],
      ),
      floatingActionButton: FloatingActionButton(
        onPressed: _pickAndUploadFile,
        backgroundColor: AppTheme.accentIndigo,
        child: Container(
          width: 56,
          height: 56,
          decoration: const BoxDecoration(
            shape: BoxShape.circle,
            gradient: AppTheme.accentGradient,
          ),
          child: const Icon(Icons.add_rounded, color: Colors.white, size: 28),
        ),
      ).animate().scale(delay: 500.ms),
      ),
    );
  }

  List<Widget> _buildBreadcrumbs(String path, DashboardNotifier notifier) {
    final widgets = <Widget>[];
    widgets.add(
      GestureDetector(
        onTap: () => notifier.changePath('/'),
        child: const Text('Home', style: TextStyle(color: AppTheme.accentIndigo, fontWeight: FontWeight.bold)),
      ),
    );

    if (path == '/') return widgets;

    final parts = path.split('/').where((s) => s.isNotEmpty).toList();
    var cumulativePath = '';

    for (var i = 0; i < parts.length; i++) {
      widgets.add(Text('  /  ', style: TextStyle(color: AppTheme.getTextSecondary(context))));
      cumulativePath += '/' + parts[i];
      final targetPath = cumulativePath;
      widgets.add(
        GestureDetector(
          onTap: () => notifier.changePath(targetPath),
          child: Text(
            parts[i],
            style: TextStyle(
              color: i == parts.length - 1 ? AppTheme.getTextPrimary(context) : AppTheme.accentIndigo,
              fontWeight: i == parts.length - 1 ? FontWeight.bold : FontWeight.normal,
            ),
          ),
        ),
      );
    }

    return widgets;
  }

  Widget _buildEmptyState() {
    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(Icons.folder_open_rounded, size: 80, color: AppTheme.getTextSecondary(context).withOpacity(0.3))
              .animate(onPlay: (controller) => controller.repeat(reverse: true))
              .slideY(begin: 0, end: -0.15, duration: 1.5.seconds, curve: Curves.easeInOut),
          const SizedBox(height: 16),
          Text(
            'This folder is empty',
            style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: AppTheme.getTextSecondary(context)),
          ),
          const SizedBox(height: 8),
          Text(
            'Upload files or create subfolders using the buttons',
            style: TextStyle(fontSize: 12, color: AppTheme.getTextSecondary(context)),
          ),
        ],
      ),
    ).animate().fadeIn(duration: 400.ms);
  }

  Widget _buildGridView(List<TgFolder> folders, List<TgFile> files, DashboardNotifier notifier) {
    return GridView.builder(
      padding: const EdgeInsets.all(16),
      gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
        maxCrossAxisExtent: 180,
        childAspectRatio: 1.1,
        crossAxisSpacing: 16,
        mainAxisSpacing: 16,
      ),
      itemCount: folders.length + files.length,
      itemBuilder: (context, index) {
        if (index < folders.length) {
          final folder = folders[index];
          return _buildFolderGridItem(folder, notifier, index);
        } else {
          final file = files[index - folders.length];
          return _buildFileGridItem(file, index);
        }
      },
    );
  }

  Widget _buildFolderGridItem(TgFolder folder, DashboardNotifier notifier, int index) {
    return SpringTap(
      onTap: () => notifier.changePath(folder.path),
      child: Card(
        child: Padding(
          padding: const EdgeInsets.all(16.0),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const Icon(Icons.folder_rounded, size: 50, color: Colors.amber),
              const SizedBox(height: 10),
              Text(
                folder.name,
                style: TextStyle(
                  fontWeight: FontWeight.bold,
                  fontSize: 13,
                  color: AppTheme.getTextPrimary(context),
                ),
                textAlign: TextAlign.center,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ],
          ),
        ),
      ),
    ).animate(delay: (30 * index).ms)
     .fadeIn(duration: 200.ms)
     .slideY(begin: 0.08, curve: Curves.easeOutQuad);
  }

  Widget _buildFileGridItem(TgFile file, int index) {
    IconData icon = Icons.insert_drive_file_rounded;
    Color iconColor = AppTheme.getTextSecondary(context);

    if (file.isImage) {
      icon = Icons.image_rounded;
      iconColor = AppTheme.accentTeal;
    } else if (file.isVideo) {
      icon = Icons.video_collection_rounded;
      iconColor = AppTheme.accentPurple;
    } else if (file.isAudio) {
      icon = Icons.music_note_rounded;
      iconColor = Colors.pinkAccent;
    } else if (file.isPdf) {
      icon = Icons.picture_as_pdf_rounded;
      iconColor = Colors.redAccent;
    } else if (file.isText) {
      icon = Icons.description_rounded;
      iconColor = Colors.blueAccent;
    }

    return Card(
      child: Stack(
        children: [
          SpringTap(
            onTap: () {
              if (file.isImage || file.isVideo || file.isAudio || file.isPdf || file.isText) {
                context.push('/viewer/${file.id}');
              } else {
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    content: Text('Preview not supported for ${file.name}. Use the menu to download.'),
                    action: SnackBarAction(
                      label: 'Download',
                      onPressed: () => _downloadFile(file),
                    ),
                  ),
                );
              }
            },
            child: Padding(
              padding: const EdgeInsets.all(14.0),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Icon(icon, size: 40, color: iconColor),
                  const SizedBox(height: 8),
                  Text(
                    file.name,
                    style: TextStyle(
                      fontWeight: FontWeight.bold,
                      fontSize: 12,
                      color: AppTheme.getTextPrimary(context),
                    ),
                    textAlign: TextAlign.center,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  const SizedBox(height: 4),
                  Text(
                    file.formattedSize,
                    style: TextStyle(fontSize: 10, color: AppTheme.getTextSecondary(context)),
                    textAlign: TextAlign.center,
                  ),
                ],
              ),
            ),
          ),
          Positioned(
            right: 0,
            top: 0,
            child: PopupMenuButton<String>(
              color: AppTheme.getSurfaceColor(context),
              icon: Icon(Icons.more_vert_rounded, size: 18, color: AppTheme.getTextSecondary(context)),
              onSelected: (action) {
                if (action == 'play') {
                  context.push('/viewer/${file.id}');
                } else if (action == 'download') {
                  _downloadFile(file);
                } else if (action == 'link') {
                  _copyStreamLink(file);
                } else if (action == 'delete') {
                  ref.read(dashboardProvider.notifier).deleteFile(file);
                }
              },
              itemBuilder: (context) => [
                if (file.isImage || file.isVideo || file.isAudio || file.isPdf || file.isText)
                  PopupMenuItem(
                    value: 'play',
                    child: Row(
                      children: [
                        Icon(Icons.play_circle_outline, size: 18, color: AppTheme.getTextPrimary(context)),
                        const SizedBox(width: 8),
                        Text('Stream / View', style: TextStyle(color: AppTheme.getTextPrimary(context))),
                      ],
                    ),
                  ),
                PopupMenuItem(
                  value: 'download',
                  child: Row(
                    children: [
                      Icon(Icons.download_rounded, size: 18, color: AppTheme.getTextPrimary(context)),
                      const SizedBox(width: 8),
                      Text('Download', style: TextStyle(color: AppTheme.getTextPrimary(context))),
                    ],
                  ),
                ),
                PopupMenuItem(
                  value: 'link',
                  child: Row(
                    children: [
                      Icon(Icons.link_rounded, size: 18, color: AppTheme.getTextPrimary(context)),
                      const SizedBox(width: 8),
                      Text('Copy Stream URL', style: TextStyle(color: AppTheme.getTextPrimary(context))),
                    ],
                  ),
                ),
                const PopupMenuItem(
                  value: 'delete',
                  child: Row(
                    children: [
                      Icon(Icons.delete_forever_rounded, size: 18, color: Colors.redAccent),
                      SizedBox(width: 8),
                      Text('Delete', style: TextStyle(color: Colors.redAccent)),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    ).animate(delay: (30 * index).ms)
     .fadeIn(duration: 200.ms)
     .slideY(begin: 0.08, curve: Curves.easeOutQuad);
  }

  Widget _buildListView(List<TgFolder> folders, List<TgFile> files, DashboardNotifier notifier) {
    return ListView.builder(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      itemCount: folders.length + files.length,
      itemBuilder: (context, index) {
        if (index < folders.length) {
          final folder = folders[index];
          return SpringTap(
            onTap: () => notifier.changePath(folder.path),
            child: Card(
              margin: const EdgeInsets.only(bottom: 8),
              child: ListTile(
                leading: const Icon(Icons.folder_rounded, color: Colors.amber, size: 28),
                title: Text(
                  folder.name,
                  style: TextStyle(fontWeight: FontWeight.bold, color: AppTheme.getTextPrimary(context)),
                ),
              ),
            ),
          ).animate(delay: (25 * index).ms)
           .fadeIn(duration: 180.ms)
           .slideX(begin: 0.05, curve: Curves.easeOutQuad);
        } else {
          final file = files[index - folders.length];
          return Card(
            margin: const EdgeInsets.only(bottom: 8),
            child: Row(
              children: [
                Expanded(
                  child: SpringTap(
                    onTap: () {
                      if (file.isImage || file.isVideo || file.isAudio || file.isPdf || file.isText) {
                        context.push('/viewer/${file.id}');
                      } else {
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(
                            content: Text('Preview not supported for ${file.name}. Use the menu to download.'),
                            action: SnackBarAction(
                              label: 'Download',
                              onPressed: () => _downloadFile(file),
                            ),
                          ),
                        );
                      }
                    },
                    child: Padding(
                      padding: const EdgeInsets.all(12.0),
                      child: Row(
                        children: [
                          Icon(
                            file.isImage
                                ? Icons.image_rounded
                                : file.isVideo
                                    ? Icons.video_collection_rounded
                                    : file.isAudio
                                        ? Icons.music_note_rounded
                                        : file.isPdf
                                            ? Icons.picture_as_pdf_rounded
                                            : file.isText
                                                ? Icons.description_rounded
                                                : Icons.insert_drive_file_rounded,
                            color: file.isImage
                                ? AppTheme.accentTeal
                                : file.isVideo
                                    ? AppTheme.accentPurple
                                    : file.isAudio
                                        ? Colors.pinkAccent
                                        : file.isPdf
                                            ? Colors.redAccent
                                            : file.isText
                                                ? Colors.blueAccent
                                                : AppTheme.getTextSecondary(context),
                            size: 28,
                          ),
                          const SizedBox(width: 16),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  file.name,
                                  style: TextStyle(fontWeight: FontWeight.w600, color: AppTheme.getTextPrimary(context)),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  '${file.formattedSize} • ${file.uploadedAt.toString().substring(0, 16)}',
                                  style: TextStyle(color: AppTheme.getTextSecondary(context), fontSize: 11),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                PopupMenuButton<String>(
                  color: AppTheme.getSurfaceColor(context),
                  icon: Icon(Icons.more_vert_rounded, color: AppTheme.getTextSecondary(context)),
                  onSelected: (action) {
                    if (action == 'play') {
                      context.push('/viewer/${file.id}');
                    } else if (action == 'download') {
                      _downloadFile(file);
                    } else if (action == 'link') {
                      _copyStreamLink(file);
                    } else if (action == 'delete') {
                      ref.read(dashboardProvider.notifier).deleteFile(file);
                    }
                  },
                  itemBuilder: (context) => [
                    if (file.isImage || file.isVideo || file.isAudio || file.isPdf || file.isText)
                      PopupMenuItem(
                        value: 'play',
                        child: Text('Stream / View', style: TextStyle(color: AppTheme.getTextPrimary(context))),
                      ),
                    PopupMenuItem(
                      value: 'download',
                      child: Text('Download', style: TextStyle(color: AppTheme.getTextPrimary(context))),
                    ),
                    PopupMenuItem(
                      value: 'link',
                      child: Text('Copy Stream URL', style: TextStyle(color: AppTheme.getTextPrimary(context))),
                    ),
                    const PopupMenuItem(
                      value: 'delete',
                      child: Text('Delete', style: TextStyle(color: Colors.redAccent)),
                    ),
                  ],
                ),
              ],
            ),
          ).animate(delay: (25 * index).ms)
           .fadeIn(duration: 180.ms)
           .slideX(begin: 0.05, curve: Curves.easeOutQuad);
        }
      },
    );
  }
}
