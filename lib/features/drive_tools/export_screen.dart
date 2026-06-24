import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/theme/app_theme.dart';
import '../dashboard/dashboard_provider.dart';
import '../onboarding/widgets.dart';
import 'drive_tools_screen.dart';

/// Drive tools: write a decrypted copy of every file into a folder.
class ExportScreen extends ConsumerStatefulWidget {
  const ExportScreen({super.key});

  @override
  ConsumerState<ExportScreen> createState() => _ExportScreenState();
}

class _ExportScreenState extends ConsumerState<ExportScreen> {
  String? _folder;
  String? _error;
  bool _started = false;

  Future<void> _pick() async {
    final f = await ref.read(exportFolderPickerProvider)();
    if (f != null && mounted) setState(() => _folder = f);
  }

  Future<void> _start() async {
    final f = _folder;
    if (f == null) return;
    setState(() {
      _error = null;
      _started = true;
    });
    try {
      await ref.read(driveToolsActionsProvider).exportAll(f);
    } catch (_) {
      if (mounted) setState(() => _error = 'Keepcrate could not start the export and did not write anything. Try again.');
    }
  }

  @override
  Widget build(BuildContext context) {
    final v = ref.watch(driveToolsViewProvider);
    final count = realFileCount(ref.watch(dashboardProvider.select((s) => s.files)));
    final running = v.running == DriveToolKind.export;
    final report = _started ? v.export : null;
    final p = v.progress;

    return ToolPage(
      title: 'Export everything',
      children: [
        const Para(
          'Keepcrate writes a copy of every file to a folder that you choose, with the same folders as your drive. '
          'Keepcrate never writes over a file that is already in that folder.',
        ),
        const Para('Keep the copies in a place that only you can open. The copies are not encrypted.'),
        const SizedBox(height: 8),
        if (!v.available)
          const ToolsNotAvailable()
        else if (running)
          ToolProgressBlock(
            lines: [
              p == null ? 'Wait…' : '${p.done} of ${p.total}${p.currentName == null ? '' : ' · ${p.currentName}'}',
              if (_folder != null) 'Into $_folder',
            ],
            fraction: p == null || p.total == 0 ? null : p.done / p.total,
            onCancel: ref.read(driveToolsActionsProvider).cancel,
          )
        else if (report != null)
          _Report(report: report)
        else ...[
          Align(
            alignment: Alignment.centerLeft,
            child: OutlinedButton.icon(
              icon: const Icon(Icons.folder_open_outlined, size: 20),
              label: Text(_folder == null ? 'Choose folder' : 'Choose another folder'),
              onPressed: _pick,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            _folder == null ? 'No folder chosen yet.' : 'Folder: $_folder',
            style: TextStyle(color: AppTheme.ink(context), fontSize: 14),
          ),
          Padding(
            padding: const EdgeInsets.only(top: 20),
            child: ElevatedButton(
              style: primaryStyle(context),
              onPressed: _folder == null || count == 0 ? null : _start,
              child: Text(count == 1 ? 'Export 1 file' : 'Export $count files'),
            ),
          ),
          if (_folder == null)
            const DisabledReason('Choose a folder first.')
          else if (count == 0)
            const DisabledReason('There are no files to export.'),
        ],
        ErrorLine(_error ?? (running || !_started ? null : v.error)),
      ],
    );
  }
}

class _Report extends StatelessWidget {
  const _Report({required this.report});
  final ExportReport report;

  @override
  Widget build(BuildContext context) {
    final r = report;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        StatusLine(
          '${r.cancelled ? 'Stopped. ' : ''}Exported ${r.exported == 1 ? '1 file' : '${r.exported} files'} to ${r.folderPath}',
          icon: Icons.check,
        ),
        if (r.failed.isNotEmpty)
          NameList(
            heading: r.failed.length == 1
                ? 'Keepcrate could not export 1 file'
                : 'Keepcrate could not export ${r.failed.length} files',
            note: 'They are still in your drive. Try the export again later.',
            names: r.failed,
          ),
      ],
    );
  }
}
