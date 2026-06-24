// State for the Drive tools screens (Round 4): which tool runs, its
// progress, the last report, a plain error message, and cancel. One tool at
// a time.
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/providers.dart';
import '../../core/telegram/drive_errors.dart';
import '../../core/telegram/models.dart';
import '../../core/telegram/v2/drive_tools_api.dart';
import '../dashboard/dashboard_provider.dart';

enum DriveTool { migrate, export, scan, saveRebuilt }

@immutable
class DriveToolsState {
  const DriveToolsState({
    this.running,
    this.progress,
    this.scanProgress,
    this.migration,
    this.export,
    this.rebuild,
    this.rebuiltSaved = false,
    this.error,
  });

  /// The tool running now, or null.
  final DriveTool? running;
  final ToolProgress? progress;
  final ScanProgress? scanProgress;

  /// Last finished reports.
  final MigrationReport? migration;
  final ExportReport? export;
  final RebuildReport? rebuild;
  final bool rebuiltSaved;

  /// Plain message for the last failure (never technical detail).
  final String? error;

  bool get isBusy => running != null;

  DriveToolsState copyWith({
    DriveTool? running,
    bool clearRunning = false,
    ToolProgress? progress,
    ScanProgress? scanProgress,
    bool clearProgress = false,
    MigrationReport? migration,
    ExportReport? export,
    RebuildReport? rebuild,
    bool? rebuiltSaved,
    String? error,
    bool clearError = false,
  }) => DriveToolsState(
    running: clearRunning ? null : (running ?? this.running),
    progress: clearProgress ? null : (progress ?? this.progress),
    scanProgress: clearProgress ? null : (scanProgress ?? this.scanProgress),
    migration: migration ?? this.migration,
    export: export ?? this.export,
    rebuild: rebuild ?? this.rebuild,
    rebuiltSaved: rebuiltSaved ?? this.rebuiltSaved,
    error: clearError ? null : (error ?? this.error),
  );
}

/// The tools, if the current client offers them (BotTelegramClient does).
final driveToolsProvider = Provider<DriveTools?>((ref) {
  final client = ref.watch(telegramClientProvider);
  return client is DriveTools ? client as DriveTools : null;
});

class DriveToolsNotifier extends StateNotifier<DriveToolsState> {
  DriveToolsNotifier(this._ref) : super(const DriveToolsState());

  final Ref _ref;
  ToolCancel? _cancel;

  /// Asks the running tool to stop after the current file / message.
  void cancel() => _cancel?.cancel();

  void clearError() => state = state.copyWith(clearError: true);

  static String plainError(Object e) {
    if (e is DriveReadException) return e.userMessage;
    if (e is DriveWriteException) return e.userMessage;
    if (e is ArgumentError) return '${e.message}';
    return 'An error occurred. Keepcrate did not change anything.';
  }

  /// Runs [body] unless another tool is running (then returns null).
  Future<T?> _run<T>(DriveTool tool, Future<T> Function(DriveTools tools, ToolCancel cancel) body) async {
    if (state.isBusy) return null;
    final tools = _ref.read(driveToolsProvider);
    if (tools == null) {
      state = state.copyWith(error: 'Drive tools are not available here.');
      return null;
    }
    final cancel = ToolCancel();
    _cancel = cancel;
    state = state.copyWith(running: tool, clearProgress: true, clearError: true);
    try {
      return await body(tools, cancel);
    } catch (e) {
      debugPrint('drive tool ${tool.name} failed (${e.runtimeType})');
      if (mounted) state = state.copyWith(error: plainError(e));
      return null;
    } finally {
      _cancel = null;
      if (mounted) state = state.copyWith(clearRunning: true, clearProgress: true);
    }
  }

  void _progress(ToolProgress p) {
    if (mounted) state = state.copyWith(progress: p);
  }

  Future<MigrationReport?> migrate() => _run(DriveTool.migrate, (tools, cancel) async {
    final r = await tools.migrateLegacyFiles(onProgress: _progress, cancel: cancel);
    if (mounted) state = state.copyWith(migration: r);
    await _refreshDashboard();
    return r;
  });

  Future<ExportReport?> exportAll(String folderPath) => _run(DriveTool.export, (tools, cancel) async {
    final r = await tools.exportAll(folderPath, onProgress: _progress, cancel: cancel);
    if (mounted) state = state.copyWith(export: r);
    return r;
  });

  Future<RebuildReport?> scan(String scratchChatId) => _run(DriveTool.scan, (tools, cancel) async {
    final r = await tools.scanForRebuild(
      scratchChatId: scratchChatId,
      cancel: cancel,
      onProgress: (p) {
        if (mounted) state = state.copyWith(scanProgress: p);
      },
    );
    if (mounted) state = state.copyWith(rebuild: r, rebuiltSaved: false);
    return r;
  });

  Future<bool> saveRebuilt(List<TgFile> keep) async {
    final ok = await _run(DriveTool.saveRebuilt, (tools, cancel) async {
      await tools.saveRebuiltList(keep);
      if (mounted) state = state.copyWith(rebuiltSaved: true);
      await _refreshDashboard();
      return true;
    });
    return ok ?? false;
  }

  Future<void> _refreshDashboard() async {
    try {
      await _ref.read(dashboardProvider.notifier).fetchFiles();
    } catch (_) {}
  }
}

final driveToolsStateProvider = StateNotifierProvider<DriveToolsNotifier, DriveToolsState>(
  (ref) => DriveToolsNotifier(ref),
);
