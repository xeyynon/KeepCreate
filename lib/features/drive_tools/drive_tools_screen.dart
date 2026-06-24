import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/crypto/drive_keys.dart';
import '../../core/providers.dart';
import '../../core/telegram/models.dart';
import '../../core/telegram/v2/drive_tools_api.dart';
import '../../core/theme/app_theme.dart';
import '../dashboard/dashboard_provider.dart';
import '../onboarding/widgets.dart';
import 'drive_tools_provider.dart';
import 'export_screen.dart';
import 'migrate_screen.dart';
import 'rebuild_screen.dart';

export '../../core/telegram/v2/drive_tools_api.dart'
    show
        ToolProgress,
        ScanProgress,
        MigrationReport,
        RebuildReport,
        ExportReport,
        IncompleteFile,
        IncompleteReason,
        ScanStop;

// ------------------------------------------------------------------- port
//
// The screens read and call drive tools through this small port, so they
// (and test/drive_tools_ui_test.dart) don't depend on how lane A's
// drive_tools_provider.dart is written. Only the adapter below touches it.

enum DriveToolKind { migrate, scan, save, export }

/// What the drive-tool screens show.
class DriveToolsView {
  const DriveToolsView({
    this.available = true,
    this.running,
    this.progress,
    this.scanProgress,
    this.migration,
    this.rebuild,
    this.export,
    this.rebuiltSaved = false,
    this.error,
  });

  /// False when this build has no drive tools wired in (the screens say so
  /// and offer nothing to start).
  final bool available;
  final DriveToolKind? running;
  final ToolProgress? progress;
  final ScanProgress? scanProgress;
  final MigrationReport? migration;
  final RebuildReport? rebuild;
  final ExportReport? export;

  /// The rebuilt list was saved.
  final bool rebuiltSaved;

  /// A plain sentence; never a raw exception.
  final String? error;
}

abstract class DriveToolsActions {
  /// Private chats with the bot (the scratch chat for a rebuild), found with
  /// the token this device already uses.
  Future<List<ChatCandidate>> findScratchChats();
  Future<void> migrate();
  Future<void> scan(String scratchChatId);
  Future<void> saveRebuiltList(List<TgFile> keep);
  Future<void> exportAll(String folderPath);
  void cancel();
}

/// The real adapter over lane A's [DriveToolsNotifier].
class _NotifierActions implements DriveToolsActions {
  _NotifierActions(this._ref);
  final Ref _ref;

  DriveToolsNotifier get _n => _ref.read(driveToolsStateProvider.notifier);

  @override
  Future<List<ChatCandidate>> findScratchChats() async {
    // The client already holds this device's token; only private chats with
    // the bot can be the scratch chat.
    final all = await _ref.read(telegramClientProvider).findChats();
    return all.where((c) => c.type == 'private').toList();
  }

  @override
  Future<void> migrate() => _n.migrate();
  @override
  Future<void> scan(String scratchChatId) => _n.scan(scratchChatId);
  @override
  Future<void> saveRebuiltList(List<TgFile> keep) => _n.saveRebuilt(keep);
  @override
  Future<void> exportAll(String folderPath) => _n.exportAll(folderPath);
  @override
  void cancel() => _n.cancel();
}

DriveToolKind? _kind(DriveTool? t) => switch (t) {
  null => null,
  DriveTool.migrate => DriveToolKind.migrate,
  DriveTool.export => DriveToolKind.export,
  DriveTool.scan => DriveToolKind.scan,
  DriveTool.saveRebuilt => DriveToolKind.save,
};

final driveToolsViewProvider = Provider<DriveToolsView>((ref) {
  final s = ref.watch(driveToolsStateProvider);
  return DriveToolsView(
    available: ref.watch(driveToolsProvider) != null,
    running: _kind(s.running),
    progress: s.progress,
    scanProgress: s.scanProgress,
    migration: s.migration,
    rebuild: s.rebuild,
    export: s.export,
    rebuiltSaved: s.rebuiltSaved,
    error: s.error,
  );
});
final driveToolsActionsProvider = Provider<DriveToolsActions>((ref) => _NotifierActions(ref));

/// Picks the export folder (file_picker). Overridable in tests.
final exportFolderPickerProvider = Provider<Future<String?> Function()>(
  (ref) =>
      () => FilePicker.platform.getDirectoryPath(dialogTitle: 'Choose a folder for the export'),
);

// ------------------------------------------------------------ helpers

/// Files in the older (v1) format, not counting folder markers.
int olderFormatCount(List<TgFile> files) =>
    files.where((f) => !f.isV2 && !f.name.startsWith('.folder_placeholder')).length;

/// Real files (not folder markers).
int realFileCount(List<TgFile> files) => files.where((f) => !f.name.startsWith('.folder_placeholder')).length;

String folderLabel(String path) => path == '/' ? 'Home' : path.substring(1);

/// "About 3 min left" from a count of messages at about one per second.
String etaLabel(int remainingMessages, int waitingSeconds) {
  final s = remainingMessages + waitingSeconds;
  if (s < 60) return 'Less than a minute left (estimate)';
  final m = (s / 60).ceil();
  if (m < 90) return 'About $m min left (estimate)';
  return 'About ${(m / 60).ceil()} h left (estimate)';
}

/// Settings → "Drive tools".
class DriveToolsSection extends ConsumerWidget {
  const DriveToolsSection({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final files = ref.watch(dashboardProvider.select((s) => s.files));
    final older = olderFormatCount(files);
    void open(Widget screen) => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => screen));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Semantics(header: true, child: Text('Drive tools', style: Theme.of(context).textTheme.titleLarge)),
        const SizedBox(height: 4),
        Text(
          'Each tool opens its own screen and asks before it changes anything.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: 8),
        if (older > 0)
          _ToolEntry(
            title: 'Move old files to the new format',
            subtitle: older == 1 ? '1 file is in the older format' : '$older files are in the older format',
            onTap: () => open(const MigrateScreen()),
          ),
        _ToolEntry(
          title: 'Rebuild file list from Telegram',
          subtitle: 'Use this if you lost your file list or if it changed. Slow: about one message per second',
          onTap: () => open(const RebuildScreen()),
        ),
        _ToolEntry(
          title: 'Export everything',
          subtitle: 'Save a decrypted copy of every file into a folder',
          onTap: () => open(const ExportScreen()),
        ),
      ],
    );
  }
}

class _ToolEntry extends StatelessWidget {
  const _ToolEntry({required this.title, required this.subtitle, required this.onTap});
  final String title, subtitle;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return ListTile(
      contentPadding: EdgeInsets.zero,
      minTileHeight: 56,
      title: Text(
        title,
        style: TextStyle(color: AppTheme.ink(context), fontWeight: FontWeight.w600),
      ),
      subtitle: Text(subtitle, style: TextStyle(color: AppTheme.muted(context), fontSize: 13)),
      trailing: Icon(Icons.chevron_right, color: AppTheme.ink(context)),
      onTap: onTap,
    );
  }
}

// ---------------------------------------------------- shared screen parts

/// Page frame for a tool screen: app bar, a readable column, 360 px safe.
class ToolPage extends StatelessWidget {
  const ToolPage({super.key, required this.title, required this.children});
  final String title;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(title, style: AppTheme.display(24, color: AppTheme.ink(context))),
      ),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 600),
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: children),
            ),
          ),
        ),
      ),
    );
  }
}

/// Shown when the build has no drive tools wired in.
class ToolsNotAvailable extends StatelessWidget {
  const ToolsNotAvailable({super.key});

  @override
  Widget build(BuildContext context) => const StatusLine(
    'This build of Keepcrate has no drive tools yet. Keepcrate did not change anything.',
    icon: Icons.info_outline,
  );
}

/// Progress line(s) + bar + Cancel. The summary is a live region; the bar is
/// determinate (it shows real counts, never a looping animation).
class ToolProgressBlock extends StatelessWidget {
  const ToolProgressBlock({super.key, required this.lines, required this.fraction, required this.onCancel});
  final List<String> lines;
  final double? fraction;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(
          liveRegion: true,
          child: Text(
            lines.first,
            style: TextStyle(color: AppTheme.ink(context), fontSize: 15, fontWeight: FontWeight.w600),
          ),
        ),
        for (final l in lines.skip(1))
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(l, style: TextStyle(color: AppTheme.ink(context), fontSize: 14)),
          ),
        const SizedBox(height: 12),
        LinearProgressIndicator(value: fraction, minHeight: 6),
        const SizedBox(height: 16),
        Align(
          alignment: Alignment.centerLeft,
          child: OutlinedButton(onPressed: onCancel, child: const Text('Cancel')),
        ),
      ],
    );
  }
}

/// A list of names under a short heading (failures, incomplete files).
class NameList extends StatelessWidget {
  const NameList({super.key, required this.heading, required this.names, this.note});
  final String heading;
  final List<String> names;
  final String? note;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 12),
        Semantics(header: true, child: Text(heading, style: Theme.of(context).textTheme.titleMedium)),
        if (note != null) ...[const SizedBox(height: 2), Para(note!, muted: true)],
        for (final n in names)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 3),
            child: Text(n, style: TextStyle(color: AppTheme.ink(context), fontSize: 14)),
          ),
      ],
    );
  }
}
