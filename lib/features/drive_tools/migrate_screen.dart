import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../dashboard/dashboard_provider.dart';
import '../onboarding/widgets.dart';
import 'drive_tools_screen.dart';

/// Drive tools: move old (v1) files to the new format.
class MigrateScreen extends ConsumerStatefulWidget {
  const MigrateScreen({super.key});

  @override
  ConsumerState<MigrateScreen> createState() => _MigrateScreenState();
}

class _MigrateScreenState extends ConsumerState<MigrateScreen> {
  String? _error;
  bool _started = false;

  Future<void> _start() async {
    setState(() {
      _error = null;
      _started = true;
    });
    try {
      await ref.read(driveToolsActionsProvider).migrate();
    } catch (_) {
      if (mounted) setState(() => _error = 'Keepcrate could not start the move. Keepcrate did not change anything. Try again.');
    }
  }

  @override
  Widget build(BuildContext context) {
    final v = ref.watch(driveToolsViewProvider);
    final files = ref.watch(dashboardProvider.select((s) => s.files));
    final older = olderFormatCount(files);
    final running = v.running == DriveToolKind.migrate;
    final report = _started ? v.migration : null;
    final p = v.progress;

    return ToolPage(
      title: 'Move old files',
      children: [
        Text('Move old files to the new format', style: Theme.of(context).textTheme.titleLarge),
        const SizedBox(height: 8),
        const Para(
          'Files in the older format use a weaker key that comes from your old PIN (4 digits). '
          'You can open them while they wait.',
        ),
        const Para(
          'To move a file, Keepcrate downloads it and uploads it again in the new format. '
          'Keepcrate removes the old copy only after it checks the new copy.',
          muted: true,
        ),
        const SizedBox(height: 8),
        if (!v.available)
          const ToolsNotAvailable()
        else if (running)
          ToolProgressBlock(
            lines: [
              p == null ? 'Wait…' : '${p.done} of ${p.total}${p.currentName == null ? '' : ' · ${p.currentName}'}',
            ],
            fraction: p == null || p.total == 0 ? null : p.done / p.total,
            onCancel: ref.read(driveToolsActionsProvider).cancel,
          )
        else if (report != null)
          _Report(report: report)
        else ...[
          StatusLine(older == 1 ? '1 file is in the older format.' : '$older files are in the older format.'),
          Padding(
            padding: const EdgeInsets.only(top: 20),
            child: ElevatedButton(
              style: primaryStyle(context),
              onPressed: older == 0 ? null : _start,
              child: Text(older == 1 ? 'Move 1 file' : 'Move $older files'),
            ),
          ),
          if (older == 0) const DisabledReason('No files are in the older format.'),
        ],
        ErrorLine(_error ?? (running || !_started ? null : v.error)),
      ],
    );
  }
}

class _Report extends StatelessWidget {
  const _Report({required this.report});
  final MigrationReport report;

  @override
  Widget build(BuildContext context) {
    final r = report;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        StatusLine(
          '${r.cancelled ? 'Stopped. ' : ''}Moved ${r.migrated == 1 ? '1 file' : '${r.migrated} files'} to the new format.',
          icon: Icons.check,
        ),
        if (r.failed.isNotEmpty)
          NameList(
            heading: r.failed.length == 1
                ? 'Keepcrate could not move 1 file'
                : 'Keepcrate could not move ${r.failed.length} files',
            note: 'They stay in the older format and still open. Try again later.',
            names: r.failed,
          ),
        if (r.oldMessagesLeft > 0) ...[
          const SizedBox(height: 12),
          Para(
            '${r.oldMessagesLeft == 1 ? '1 old copy is' : '${r.oldMessagesLeft} old copies are'} still in the chat, '
            'because Telegram did not let the bot delete them. They do no harm, and you can delete them in Telegram.',
          ),
        ],
      ],
    );
  }
}
