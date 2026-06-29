import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:file_picker/file_picker.dart';
import 'package:go_router/go_router.dart';
import 'package:flutter_animate/flutter_animate.dart';
import 'package:intl/intl.dart';
import 'dashboard_provider.dart';
import '../drive_tools/rebuild_screen.dart';
import '../onboarding/auth_port.dart';
import '../onboarding/widgets.dart' show primaryStyle, DisabledReason;
import '../../core/telegram/drive_errors.dart';
import '../../core/theme/app_theme.dart';
import '../../core/telegram/models.dart';

/// Where a download goes: a folder on Android and iOS, a save dialog on
/// desktop. Returns the full path, or null when the user cancels.
/// Overridable in tests.
final downloadTargetPickerProvider = Provider<Future<String?> Function(TgFile file)>(
  (ref) => (file) async {
    if (Platform.isAndroid || Platform.isIOS) {
      final dirPath = await FilePicker.platform.getDirectoryPath(dialogTitle: 'Choose a folder for ${file.name}');
      if (dirPath == null) return null;
      return dirPath.endsWith('/') || dirPath.endsWith('\\') ? '$dirPath${file.name}' : '$dirPath/${file.name}';
    }
    return FilePicker.platform.saveFile(dialogTitle: 'Save ${file.name}', fileName: file.name);
  },
);

/// B-16: the one download flow, used by the file menu and the viewer.
/// The user picks a folder. Keepcrate never overwrites: a name clash is saved
/// as "name (2).ext", and the snackbar says the name used.
Future<void> downloadToDevice(BuildContext context, WidgetRef ref, TgFile file) async {
  // Read everything before the first await: the caller can close meanwhile.
  final messenger = ScaffoldMessenger.of(context);
  final notifier = ref.read(dashboardProvider.notifier);
  final pick = ref.read(downloadTargetPickerProvider);

  final String? savePath;
  try {
    savePath = await pick(file);
  } catch (e) {
    debugPrint('Download folder pick failed: ${errorForLog(e)}');
    messenger.showSnackBar(const SnackBar(
      content: Text('Keepcrate could not open the folder picker. Try again.'),
    ));
    return;
  }
  if (savePath == null || !context.mounted) return;

  // Windows paths can use either separator; elsewhere only "/" is one.
  String baseName(String p) => p.split(Platform.isWindows ? RegExp(r'[\\/]') : RegExp('/')).last;
  final progress = ValueNotifier<double?>(null);
  final navigator = Navigator.of(context, rootNavigator: true);
  var dialogOpen = true;
  showDialog<void>(
    context: context,
    barrierDismissible: false,
    useRootNavigator: true,
    builder: (dialogContext) => PopScope(
      canPop: false, // closed only by this flow, so a pop never hits the screen below
      child: AlertDialog(
        backgroundColor: AppTheme.getSurfaceColor(dialogContext),
        title: Text('Download in progress', style: TextStyle(color: AppTheme.getTextPrimary(dialogContext))),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              'Save as: ${baseName(savePath!)}',
              style: TextStyle(color: AppTheme.getTextSecondary(dialogContext)),
            ),
            const SizedBox(height: 16),
            ValueListenableBuilder<double?>(
              valueListenable: progress,
              builder: (_, v, _) => LinearProgressIndicator(value: v, color: AppTheme.ink(dialogContext)),
            ),
          ],
        ),
      ),
    ),
  );
  void closeDialog() {
    if (dialogOpen) {
      dialogOpen = false;
      navigator.pop();
    }
  }

  try {
    final written = await notifier.downloadFile(file, savePath, onProgress: (p) => progress.value = p.clamp(0.0, 1.0));
    closeDialog();
    messenger.showSnackBar(SnackBar(content: Text('Saved as ${baseName(written)}')));
  } catch (e) {
    debugPrint('Download failed: ${errorForLog(e)}');
    closeDialog();
    messenger.showSnackBar(SnackBar(content: Text(downloadErrorMessage(e)), duration: const Duration(seconds: 7)));
  } finally {
    progress.dispose();
  }
}

class DashboardScreen extends ConsumerStatefulWidget {
  const DashboardScreen({super.key});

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
    final result = await FilePicker.platform.pickFiles(allowMultiple: false);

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
          title: Text('New folder', style: TextStyle(color: AppTheme.getTextPrimary(context))),
          content: TextField(
            controller: controller,
            autofocus: true,
            style: TextStyle(color: AppTheme.getTextPrimary(context)),
            decoration: InputDecoration(
              hintText: 'Folder name',
              hintStyle: TextStyle(color: AppTheme.getTextSecondary(context)),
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

  Future<void> _downloadFile(TgFile file) => downloadToDevice(context, ref, file);

  void _navigateUp(String currentPath, DashboardNotifier notifier) {
    if (currentPath == '/') return;
    final segments = currentPath.split('/');
    segments.removeLast();
    final parentPath = segments.join('/');
    notifier.changePath(parentPath.isEmpty ? '/' : parentPath);
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(dashboardProvider);
    final notifier = ref.read(dashboardProvider.notifier);

    // Listen to errors and surface them via floating Snackbar
    ref.listen<DashboardState>(dashboardProvider, (previous, next) {
      if (next.errorMessage != null && next.errorMessage != previous?.errorMessage) {
        final message = next.errorMessage!;
        // Keyed on Keepcrate's own access message (raw HTTP codes no longer reach the screen).
        final isAuthOrInitError = message.contains('Telegram refused access');

        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  isAuthOrInitError ? 'Telegram refused access' : 'Action failed',
                  style: const TextStyle(fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 4),
                Text(message),
                if (isAuthOrInitError) ...[
                  const SizedBox(height: 8),
                  Text(
                    'Open your bot in Telegram, then tap Start. Then try again.',
                    style: TextStyle(fontSize: 13, color: AppTheme.page(context)),
                  ),
                ],
              ],
            ),
            backgroundColor: AppTheme.stamp(context),
            duration: const Duration(seconds: 7),
            behavior: SnackBarBehavior.floating,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
            action: SnackBarAction(label: 'Close', textColor: AppTheme.page(context), onPressed: () {}),
          ),
        );
        notifier.clearError();
      }
    });

    // A list that can't be trusted or opened: no search, filters, folders or
    // uploads; the problem state carries the only action.
    final blocked = _isBlocked(state);
    final offline = _isOffline(state);
    final filteredFiles = notifier.getFilteredFiles().where((f) => !f.name.startsWith('.folder_placeholder')).toList();
    final subFolders = notifier.getSubFolders();

    // B-28: at the drive root, system back behaves normally (leaves
    // Keepcrate, no "close?" dialog). In a folder it goes up one folder.
    return PopScope(
      canPop: state.currentPath == '/',
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) return;
        final state = ref.read(dashboardProvider);
        if (state.currentPath != '/') _navigateUp(state.currentPath, ref.read(dashboardProvider.notifier));
      },
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Keepcrate'),
          actions: [
            IconButton(
              icon: Icon(Icons.settings_outlined, color: AppTheme.ink(context)),
              tooltip: 'Settings',
              onPressed: () => context.push('/settings'),
            ),
            IconButton(
              icon: Icon(Icons.refresh, color: AppTheme.getTextPrimary(context)),
              tooltip: 'Refresh',
              onPressed: () => notifier.fetchFiles(),
            ),
            IconButton(
              icon: Icon(Icons.lock_outline, color: AppTheme.ink(context)),
              tooltip: 'Lock now',
              onPressed: () => ref.read(authActionsProvider).lock(),
            ),
            const SizedBox(width: 10),
          ],
        ),
        body: Stack(
          children: [
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (ref.watch(authViewProvider.select((v) => v.recoveryNotSaved))) _buildRecoveryBanner(),

                // Search & View Controls Bar
                if (!blocked)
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
                              hintText: 'Search file names',
                              hintStyle: TextStyle(color: AppTheme.getTextSecondary(context)),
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
                          // Filled glyphs in full ink: the thin rounded ones
                          // read as disabled on the Kraft page.
                          color: AppTheme.ink(context),
                          icon: Icon(_isGridView ? Icons.view_list : Icons.grid_view, color: AppTheme.ink(context)),
                          tooltip: _isGridView ? 'Show as list' : 'Show as grid',
                          onPressed: () => setState(() => _isGridView = !_isGridView),
                        ),
                      ],
                    ),
                  ),

                // Category filters: they wrap onto a second line on narrow
                // phones instead of being cut off.
                if (!blocked)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                    child: Wrap(
                      spacing: 0,
                      runSpacing: 8,
                      children: ['All', 'Images', 'Videos', 'Audio', 'Documents'].map((category) {
                        final selected = state.currentCategory == category;
                        return Container(
                          margin: const EdgeInsets.only(right: 8),
                          child: ChoiceChip(
                            label: Text(category),
                            selected: selected,
                            onSelected: (val) => notifier.setCategory(category),
                            backgroundColor: AppTheme.getSurfaceColor(context),
                            selectedColor: AppTheme.ink(context),
                            labelStyle: TextStyle(
                              color: selected ? AppTheme.page(context) : AppTheme.ink(context),
                              fontWeight: selected ? FontWeight.bold : FontWeight.normal,
                            ),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(10),
                              side: BorderSide(color: selected ? Colors.transparent : AppTheme.getBorderColor(context)),
                            ),
                          ),
                        );
                      }).toList(),
                    ),
                  ),

                // Path Navigation / Breadcrumbs Bar
                if (!blocked)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                    child: Row(
                      children: [
                        if (state.currentPath != '/')
                          IconButton(
                            tooltip: 'Up one folder',
                            icon: Icon(Icons.arrow_upward_rounded, size: 20, color: AppTheme.ink(context)),
                            onPressed: () => _navigateUp(state.currentPath, notifier),
                          ),
                        Expanded(
                          child: SingleChildScrollView(
                            scrollDirection: Axis.horizontal,
                            child: Row(children: _buildBreadcrumbs(state.currentPath, notifier)),
                          ),
                        ),
                        Flexible(
                          child: TextButton.icon(
                            icon: const Icon(Icons.create_new_folder_outlined, size: 18),
                            label: Text(
                              offline ? 'New folder (offline)' : 'New folder',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            style: TextButton.styleFrom(
                              foregroundColor: AppTheme.ink(context),
                              disabledForegroundColor: AppTheme.muted(context),
                            ),
                            onPressed: offline ? null : _createNewFolder,
                          ),
                        ),
                      ],
                    ),
                  ),

                if (state.syncProblem != null && state.files.isNotEmpty && !_isTampered(state))
                  _buildSyncStrip(state, notifier),

                // Main explorer list
                Expanded(child: _buildBody(state, notifier, filteredFiles, subFolders)),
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
                  decoration: BoxDecoration(color: AppTheme.surface(context), borderRadius: BorderRadius.circular(10)),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          Icon(Icons.cloud_upload_rounded, color: AppTheme.ink(context)),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              'Upload: ${state.uploadingFileName}',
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
                            style: TextStyle(color: AppTheme.ink(context), fontWeight: FontWeight.bold),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      LinearProgressIndicator(
                        value: state.uploadProgress,
                        color: AppTheme.ink(context),
                        backgroundColor: AppTheme.line(context),
                      ),
                    ],
                  ),
                ).animate().slideY(begin: 1.0, curve: Curves.easeOutCubic, duration: 250.ms),
              ),
          ],
        ),
        // Hidden when the list can't be used, and while an empty drive or
        // folder shows its own upload button (one Upload on screen).
        floatingActionButton: blocked || _emptyWithUpload(state, filteredFiles, subFolders)
            ? null
            : offline
            ? FloatingActionButton.extended(
                onPressed: null,
                backgroundColor: AppTheme.page(context),
                foregroundColor: AppTheme.muted(context),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                  side: BorderSide(color: AppTheme.muted(context), width: 1.5),
                ),
                icon: const Icon(Icons.cloud_off_outlined),
                label: const Text('Upload (offline)'),
              )
            : FloatingActionButton.extended(
                onPressed: _pickAndUploadFile,
                icon: const Icon(Icons.add_rounded),
                label: const Text('Upload'),
              ),
      ),
    );
  }

  List<Widget> _buildBreadcrumbs(String path, DashboardNotifier notifier) {
    final widgets = <Widget>[];
    // Real buttons (focusable, announced, 48 px tall).
    final crumb = TextButton.styleFrom(
      foregroundColor: AppTheme.ink(context),
      minimumSize: const Size(48, 48),
      padding: const EdgeInsets.symmetric(horizontal: 8),
    );
    widgets.add(
      TextButton(
        style: crumb,
        onPressed: () => notifier.changePath('/'),
        child: Text(
          'Home',
          style: TextStyle(color: AppTheme.ink(context), fontWeight: FontWeight.bold),
        ),
      ),
    );

    if (path == '/') return widgets;

    final parts = path.split('/').where((s) => s.isNotEmpty).toList();
    var cumulativePath = '';

    for (var i = 0; i < parts.length; i++) {
      widgets.add(
        ExcludeSemantics(
          child: Text('/', style: TextStyle(color: AppTheme.getTextSecondary(context))),
        ),
      );
      cumulativePath += '/${parts[i]}';
      final targetPath = cumulativePath;
      widgets.add(
        TextButton(
          style: crumb,
          onPressed: () => notifier.changePath(targetPath),
          child: Text(
            parts[i],
            style: TextStyle(
              color: i == parts.length - 1 ? AppTheme.getTextPrimary(context) : AppTheme.ink(context),
              fontWeight: i == parts.length - 1 ? FontWeight.bold : FontWeight.normal,
            ),
          ),
        ),
      );
    }

    return widgets;
  }

  String _savedAtLabel(DateTime? t) {
    if (t == null) return 'No saved copy of the list on this device.';
    return 'This is the list from ${DateFormat('d MMM, HH:mm').format(t)}.';
  }

  /// Flat notice above a list that may be out of date (UI-04, UI-24).
  Widget _buildSyncStrip(DashboardState state, DashboardNotifier notifier) {
    final locked = _isLocked(state);
    final text = locked ? '$_lockedTitle.' : state.syncProblem;
    return Semantics(
      liveRegion: true,
      child: Container(
        margin: const EdgeInsets.fromLTRB(16, 0, 16, 8),
        padding: const EdgeInsets.fromLTRB(12, 8, 4, 0),
        decoration: BoxDecoration(color: AppTheme.surface(context), borderRadius: BorderRadius.circular(8)),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                ExcludeSemantics(
                  child: Icon(
                    locked ? Icons.lock_outline : Icons.cloud_off_outlined,
                    size: 20,
                    color: AppTheme.ink(context),
                  ),
                ),
                const SizedBox(width: 10),
                // One short message per line (copy rule K5: at most 3 sentences).
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(text ?? '', style: TextStyle(fontSize: 13, height: 1.35, color: AppTheme.ink(context))),
                      if (locked)
                        Text(_lockedBody, style: TextStyle(fontSize: 13, height: 1.35, color: AppTheme.ink(context))),
                      Text(
                        _savedAtLabel(state.listSavedAt),
                        style: TextStyle(fontSize: 13, height: 1.35, color: AppTheme.ink(context)),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            Wrap(
              children: [
                if (locked)
                  TextButton(onPressed: () => context.push('/restore'), child: const Text('Enter recovery words')),
                TextButton(onPressed: () => notifier.fetchFiles(), child: const Text('Retry')),
              ],
            ),
          ],
        ),
      ),
    );
  }

  static const _lockedTitle = 'Keepcrate cannot open this file list';

  static const _lockedBody =
      'A different passcode locked it, or it is damaged. Keepcrate did not change anything. '
      'If a different passcode locked it, your recovery words open it.';

  /// The list can't be read with this device's key. DashboardState carries the
  /// problem only as text, so this compares with the locked message.
  bool _isLocked(DashboardState state) =>
      state.syncProblem != null && state.syncProblem == DriveReadException(DriveReadProblem.locked).userMessage;

  /// The list in Telegram isn't the one this device last saw (rolled back,
  /// replaced). Never used; the recovery words are not the answer here.
  bool _isTampered(DashboardState state) =>
      state.syncProblem != null && state.syncProblem == DriveReadException(DriveReadProblem.tampered).userMessage;

  /// No search, filters, new folder or uploads on a list that is locked or
  /// doesn't match (uploads would be refused anyway).
  bool _isBlocked(DashboardState state) => _isLocked(state) || _isTampered(state) || _isForeignPin(state);

  /// Telegram couldn't be reached: uploads and new folders wait.
  bool _isOffline(DashboardState state) =>
      state.syncProblem != null && state.syncProblem == DriveReadException(DriveReadProblem.network).userMessage;

  bool _isForeignPin(DashboardState state) =>
      state.syncProblem != null && state.syncProblem == DriveReadException(DriveReadProblem.foreignPin).userMessage;

  /// Flat one-line strip (UI-24): the recovery words were never confirmed.
  /// It can't be dismissed; it goes once the two-word check passes in
  /// Settings.
  Widget _buildRecoveryBanner() {
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 16),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: AppTheme.line(context))),
      ),
      child: Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 8,
        children: [
          Text(
            'Recovery words not checked',
            style: TextStyle(fontSize: 14, color: AppTheme.ink(context), fontWeight: FontWeight.w600),
          ),
          TextButton(
            onPressed: () => context.push('/settings'),
            style: TextButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 4)),
            child: const Text('Check recovery words', style: TextStyle(decoration: TextDecoration.underline)),
          ),
        ],
      ),
    );
  }

  /// Picks the one state that matches the data (MD/onboarding.md, empty and
  /// status states). Never shows "empty" for something it couldn't read.
  Widget _buildBody(
    DashboardState state,
    DashboardNotifier notifier,
    List<TgFile> filteredFiles,
    List<TgFolder> subFolders,
  ) {
    if (state.isLoading) {
      return Center(child: CircularProgressIndicator(color: AppTheme.ink(context)));
    }
    if (_isTampered(state)) return _buildTampered(state, notifier);
    if (state.syncProblem != null && state.files.isEmpty) {
      return _buildProblemState(state, notifier);
    }
    final offline = _isOffline(state);
    final folder = _folderName(state.currentPath);
    final searching = state.searchQuery.isNotEmpty;
    final filtering = state.currentCategory != 'All';
    if ((searching || filtering) && filteredFiles.isEmpty) {
      final kind = filtering ? _categoryWord(state.currentCategory) : 'files';
      if (searching) {
        return _buildStateMessage(
          icon: Icons.search_off,
          title: 'No $kind named \u201c${state.searchQuery}\u201d in $folder',
          body: 'Search looks at file names in this folder only, not inside files or in subfolders.',
          action: 'Clear search',
          onAction: () {
            _searchController.clear();
            notifier.setSearchQuery('');
          },
        );
      }
      return _buildStateMessage(
        icon: Icons.filter_alt_off_outlined,
        title: 'No $kind in $folder',
        action: 'Show all files',
        onAction: () => notifier.setCategory('All'),
      );
    }
    if (filteredFiles.isEmpty && subFolders.isEmpty) {
      if (state.files.isEmpty && state.currentPath == '/') {
        if (state.listSavedAt == null && state.syncProblem == null) {
          // Nothing read yet (the first sync starts after this frame).
          return Center(child: CircularProgressIndicator(color: AppTheme.ink(context)));
        }
        return _buildStateMessage(
          icon: Icons.inventory_2_outlined,
          title: 'Nothing stored yet',
          body: 'Keepcrate encrypts each file on this device, then keeps it in your Telegram chat.',
          action: 'Upload a file',
          onAction: offline ? null : _pickAndUploadFile,
          disabledReason: 'Offline',
        );
      }
      return _buildStateMessage(
        icon: Icons.inventory_2_outlined,
        title: '$folder is empty',
        action: 'Upload here',
        onAction: offline ? null : _pickAndUploadFile,
        disabledReason: 'Offline',
      );
    }
    return _isGridView
        ? _buildGridView(subFolders, filteredFiles, notifier)
        : _buildListView(subFolders, filteredFiles, notifier);
  }

  /// True when the body shows an empty drive or folder with its own Upload
  /// button (mirrors [_buildBody]).
  bool _emptyWithUpload(DashboardState state, List<TgFile> filteredFiles, List<TgFolder> subFolders) {
    if (state.isLoading || _isBlocked(state)) return false;
    if (state.syncProblem != null && state.files.isEmpty) return false;
    if (state.searchQuery.isNotEmpty || state.currentCategory != 'All') return false;
    if (filteredFiles.isNotEmpty || subFolders.isNotEmpty) return false;
    if (state.files.isEmpty && state.currentPath == '/' && state.listSavedAt == null && state.syncProblem == null) {
      return false; // still opening
    }
    return true;
  }

  static String _folderName(String path) {
    if (path == '/') return 'Home';
    final parts = path.split('/').where((p) => p.isNotEmpty);
    return parts.isEmpty ? 'Home' : parts.last;
  }

  static String _categoryWord(String category) {
    switch (category) {
      case 'Images':
        return 'images';
      case 'Videos':
        return 'videos';
      case 'Audio':
        return 'audio files';
      case 'Documents':
        return 'documents';
      default:
        return 'files';
    }
  }

  Widget _buildStateMessage({
    required IconData icon,
    required String title,
    String? body,
    required String action,
    required VoidCallback? onAction,
    String? disabledReason,
    Widget? secondary,
  }) {
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ExcludeSemantics(child: Icon(icon, size: 48, color: AppTheme.muted(context))),
              const SizedBox(height: 12),
              Text(
                title,
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600, color: AppTheme.ink(context)),
              ),
              if (body != null) ...[
                const SizedBox(height: 6),
                Text(
                  body,
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 14, height: 1.4, color: AppTheme.muted(context)),
                ),
              ],
              const SizedBox(height: 16),
              ElevatedButton(style: primaryStyle(context), onPressed: onAction, child: Text(action)),
              if (onAction == null && disabledReason != null) DisabledReason(disabledReason),
              if (secondary != null) ...[const SizedBox(height: 8), secondary],
            ],
          ),
        ),
      ),
    );
  }

  /// The list in Telegram isn't the one this device last trusted. Shows that
  /// last trusted list READ-ONLY: names, folders, sizes. No open, download,
  /// stream, upload, delete or new folder: the old entries point at messages
  /// in a chat that has just been changed by someone else, so nothing is
  /// fetched from it until a Retry reads a list this device can trust.
  Widget _buildTampered(DashboardState state, DashboardNotifier notifier) {
    final files = state.files.where((f) => !f.name.startsWith('.folder_placeholder')).toList()
      ..sort((a, b) => '${a.path}/${a.name}'.compareTo('${b.path}/${b.name}'));
    final saved = state.listSavedAt;
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 32),
      children: [
        Semantics(
          liveRegion: true,
          child: Text(
            'The file list in Telegram changed',
            style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700, color: AppTheme.ink(context)),
          ),
        ),
        const SizedBox(height: 6),
        Text(
          'The file list in your chat is not the one that this device last saw, so Keepcrate did not use it. '
          'Another device can cause this, or a person who has your bot token. '
          'Keepcrate did not change anything.',
          style: TextStyle(fontSize: 14, height: 1.45, color: AppTheme.ink(context)),
        ),
        const SizedBox(height: 12),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            ElevatedButton(style: primaryStyle(context), onPressed: notifier.fetchFiles, child: const Text('Retry')),
            TextButton(onPressed: _showTamperedHelp, child: const Text('What can I do?')),
            TextButton(onPressed: _openRebuild, child: const Text('Rebuild from Telegram')),
          ],
        ),
        const SizedBox(height: 20),
        Semantics(
          header: true,
          child: Text(
            saved == null
                ? 'Last list this device trusted'
                : 'Last list this device trusted, from ${DateFormat('d MMM, HH:mm').format(saved)}',
            style: Theme.of(context).textTheme.titleMedium,
          ),
        ),
        const SizedBox(height: 2),
        Text(
          'Read-only: names only. Files open again after Retry finds a list this device can trust.',
          style: TextStyle(fontSize: 13, color: AppTheme.muted(context)),
        ),
        const SizedBox(height: 8),
        if (files.isEmpty)
          Text('This device has no saved earlier list.', style: TextStyle(fontSize: 14, color: AppTheme.muted(context)))
        else
          for (final f in files)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Row(
                children: [
                  ExcludeSemantics(
                    child: Icon(Icons.insert_drive_file_outlined, size: 20, color: AppTheme.muted(context)),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      f.path == '/' ? f.name : '${f.path.substring(1)}/${f.name}',
                      style: TextStyle(fontSize: 14, color: AppTheme.ink(context)),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(f.formattedSize, style: TextStyle(fontSize: 13, color: AppTheme.muted(context))),
                ],
              ),
            ),
      ],
    );
  }

  void _showTamperedHelp() {
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('What can I do?'),
        // One short message per paragraph (copy rule K5: at most 3 sentences).
        content: const SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('This device did not delete anything in Telegram. It did not change your files here.'),
              SizedBox(height: 12),
              Text(
                'If you use this drive on another device, open Keepcrate there. '
                'Make sure that it works, then tap Retry here.',
              ),
              SizedBox(height: 12),
              Text(
                'If another person has your bot token, open BotFather in Telegram. '
                'Send /revoke to get a new token.',
              ),
              SizedBox(height: 12),
              Text(
                'Then remove the drive from this device on the unlock screen. '
                'Connect it again with the new token and your recovery words.',
              ),
            ],
          ),
        ),
        actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('Close'))],
      ),
    );
  }

  /// Shown instead of "empty" when nothing could be read and nothing is cached.
  Widget _buildProblemState(DashboardState state, DashboardNotifier notifier) {
    if (_isLocked(state)) {
      return _buildStateMessage(
        icon: Icons.lock_outline,
        title: _lockedTitle,
        body: _lockedBody,
        action: 'Enter recovery words',
        onAction: () => context.push('/restore'),
        secondary: Wrap(
          alignment: WrapAlignment.center,
          children: [
            TextButton(onPressed: () => notifier.fetchFiles(), child: const Text('Retry')),
            // When the recovery words don't open it either.
            TextButton(onPressed: _openRebuild, child: const Text('Rebuild from Telegram')),
          ],
        ),
      );
    }
    if (_isForeignPin(state)) {
      return _buildStateMessage(
        icon: Icons.push_pin_outlined,
        title: 'The pinned message is not your file list',
        body:
            'Keepcrate uses the pinned message to find your file list. Unpin the other message in Telegram, '
            'then tap Retry. Keepcrate did not change anything.',
        action: 'Retry',
        onAction: () => notifier.fetchFiles(),
      );
    }
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.cloud_off_outlined, size: 48, color: AppTheme.muted(context)),
            const SizedBox(height: 12),
            Text(
              'Keepcrate cannot show your files now',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600, color: AppTheme.ink(context)),
            ),
            const SizedBox(height: 6),
            Text(
              state.syncProblem ?? '',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 14, height: 1.4, color: AppTheme.muted(context)),
            ),
            const SizedBox(height: 16),
            ElevatedButton(
              style: primaryStyle(context),
              onPressed: () => notifier.fetchFiles(),
              child: const Text('Retry'),
            ),
            if (_isMissing(state)) ...[
              const SizedBox(height: 8),
              TextButton(onPressed: _openRebuild, child: const Text('Rebuild from Telegram')),
            ],
          ],
        ),
      ),
    );
  }

  /// The saved list is no longer where it was.
  bool _isMissing(DashboardState state) =>
      state.syncProblem != null && state.syncProblem == DriveReadException(DriveReadProblem.missing).userMessage;

  void _openRebuild() => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const RebuildScreen()));

  /// The packing slip (DEC-001 signature): where one file lives, from its
  /// list entry only. Kraft is a fill; all text on it is ink (DEC-001
  /// contrast: muted and stamp fail on kraft).
  void _showSlip(TgFile file) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (context) => SafeArea(child: PackingSlip(file: file)),
    );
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
          return _buildFolderGridItem(folder, notifier);
        } else {
          final file = files[index - folders.length];
          return _buildFileGridItem(file);
        }
      },
    );
  }

  Widget _buildFolderGridItem(TgFolder folder, DashboardNotifier notifier) {
    return Card(
      child: InkWell(
        onTap: () => notifier.changePath(folder.path),
        borderRadius: BorderRadius.circular(16),
        child: Padding(
          padding: const EdgeInsets.all(16.0),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(Icons.inventory_2_outlined, size: 50, color: AppTheme.ink(context)),
              const SizedBox(height: 10),
              Text(
                folder.name,
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: AppTheme.getTextPrimary(context)),
                textAlign: TextAlign.center,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildFileGridItem(TgFile file) {
    IconData icon = Icons.insert_drive_file_rounded;
    final iconColor = AppTheme.ink(context);

    if (file.isImage) {
      icon = Icons.image_rounded;
    } else if (file.isVideo) {
      icon = Icons.video_collection_rounded;
    } else if (file.isAudio) {
      icon = Icons.music_note_rounded;
    } else if (file.isPdf) {
      icon = Icons.picture_as_pdf_rounded;
    } else if (file.isText) {
      icon = Icons.description_rounded;
    }

    return Card(
      child: Stack(
        children: [
          InkWell(
            onTap: () {
              if (file.isImage || file.isVideo || file.isAudio || file.isPdf || file.isText) {
                context.push('/viewer/${file.id}');
              } else {
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    content: Text('Keepcrate has no preview for ${file.name}. Use the menu to download it.'),
                    action: SnackBarAction(label: 'Download', onPressed: () => _downloadFile(file)),
                  ),
                );
              }
            },
            borderRadius: BorderRadius.circular(16),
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
                      fontSize: 13,
                      color: AppTheme.getTextPrimary(context),
                    ),
                    textAlign: TextAlign.center,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  const SizedBox(height: 4),
                  Text(
                    file.formattedSize,
                    style: TextStyle(fontSize: 12, color: AppTheme.getTextSecondary(context)),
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
                } else if (action == 'details') {
                  _showSlip(file);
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
                        Text('Open', style: TextStyle(color: AppTheme.getTextPrimary(context))),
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
                  value: 'details',
                  child: Row(
                    children: [
                      Icon(Icons.receipt_long_outlined, size: 18, color: AppTheme.getTextPrimary(context)),
                      const SizedBox(width: 8),
                      Text('Details', style: TextStyle(color: AppTheme.getTextPrimary(context))),
                    ],
                  ),
                ),
                PopupMenuItem(
                  value: 'delete',
                  child: Row(
                    children: [
                      Icon(Icons.delete_forever_rounded, size: 18, color: AppTheme.stamp(context)),
                      SizedBox(width: 8),
                      Text('Delete', style: TextStyle(color: AppTheme.stamp(context))),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildListView(List<TgFolder> folders, List<TgFile> files, DashboardNotifier notifier) {
    return ListView.builder(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      itemCount: folders.length + files.length,
      itemBuilder: (context, index) {
        if (index < folders.length) {
          final folder = folders[index];
          return Card(
            margin: const EdgeInsets.only(bottom: 8),
            child: ListTile(
              leading: Icon(Icons.inventory_2_outlined, color: AppTheme.ink(context), size: 28),
              title: Text(
                folder.name,
                style: TextStyle(fontWeight: FontWeight.bold, color: AppTheme.getTextPrimary(context)),
              ),
              onTap: () => notifier.changePath(folder.path),
            ),
          );
        } else {
          final file = files[index - folders.length];
          return Card(
            margin: const EdgeInsets.only(bottom: 8),
            child: ListTile(
              onTap: () {
                if (file.isImage || file.isVideo || file.isAudio || file.isPdf || file.isText) {
                  context.push('/viewer/${file.id}');
                } else {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text('Keepcrate has no preview for ${file.name}. Use the menu to download it.'),
                      action: SnackBarAction(label: 'Download', onPressed: () => _downloadFile(file)),
                    ),
                  );
                }
              },
              leading: Icon(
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
                color: AppTheme.ink(context),
                size: 28,
              ),
              title: Text(
                file.name,
                style: TextStyle(fontWeight: FontWeight.w600, color: AppTheme.getTextPrimary(context)),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: Text(
                '${file.formattedSize} • ${file.uploadedAt.toString().substring(0, 16)}',
                style: TextStyle(color: AppTheme.getTextSecondary(context), fontSize: 12),
              ),
              trailing: PopupMenuButton<String>(
                color: AppTheme.getSurfaceColor(context),
                icon: Icon(Icons.more_vert_rounded, color: AppTheme.getTextSecondary(context)),
                onSelected: (action) {
                  if (action == 'play') {
                    context.push('/viewer/${file.id}');
                  } else if (action == 'download') {
                    _downloadFile(file);
                  } else if (action == 'details') {
                    _showSlip(file);
                  } else if (action == 'delete') {
                    ref.read(dashboardProvider.notifier).deleteFile(file);
                  }
                },
                itemBuilder: (context) => [
                  if (file.isImage || file.isVideo || file.isAudio || file.isPdf || file.isText)
                    PopupMenuItem(
                      value: 'play',
                      child: Text('Open', style: TextStyle(color: AppTheme.getTextPrimary(context))),
                    ),
                  PopupMenuItem(
                    value: 'download',
                    child: Text('Download', style: TextStyle(color: AppTheme.getTextPrimary(context))),
                  ),
                  PopupMenuItem(
                    value: 'details',
                    child: Text('Details', style: TextStyle(color: AppTheme.getTextPrimary(context))),
                  ),
                  PopupMenuItem(
                    value: 'delete',
                    child: Text('Delete', style: TextStyle(color: AppTheme.stamp(context))),
                  ),
                ],
              ),
            ),
          );
        }
      },
    );
  }
}

/// A file's packing slip: real list fields only.
class PackingSlip extends StatelessWidget {
  const PackingSlip({super.key, required this.file});
  final TgFile file;

  @override
  Widget build(BuildContext context) {
    final ink = AppTheme.ink(context);
    final f = file;
    final rows = <(String, String)>[
      ('Name', f.name),
      ('Folder', f.path == '/' ? 'Home' : f.path.substring(1)),
      ('Size', f.formattedSize),
      ('Parts', '${f.totalChunks}'),
      ('Kept', DateFormat('d MMM yyyy, HH:mm').format(f.uploadedAt)),
      ('Format', f.isV2 ? 'Current' : 'Older format. Move it in Settings, Drive tools'),
    ];
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
      child: Container(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
        decoration: BoxDecoration(
          color: AppTheme.kraft(context),
          borderRadius: BorderRadius.circular(8),
          border: AppTheme.isHighContrast(context) ? Border.all(color: AppTheme.line(context), width: 2) : null,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Semantics(
              header: true,
              child: Text('Packing slip', style: AppTheme.display(28, color: ink)),
            ),
            const SizedBox(height: 8),
            for (final (label, value) in rows)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SizedBox(
                      width: 72,
                      child: Text(label, style: TextStyle(color: ink, fontSize: 14)),
                    ),
                    Expanded(
                      child: SelectableText(
                        value,
                        style: TextStyle(color: ink, fontSize: 15, fontWeight: FontWeight.w600),
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}
