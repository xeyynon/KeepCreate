import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/crypto/drive_keys.dart';
import '../../core/telegram/models.dart';
import '../../core/theme/app_theme.dart';
import '../onboarding/widgets.dart';
import 'drive_tools_screen.dart';

/// Drive tools: rebuild the file list from the parts stored in the chat.
class RebuildScreen extends ConsumerStatefulWidget {
  const RebuildScreen({super.key});

  @override
  ConsumerState<RebuildScreen> createState() => _RebuildScreenState();
}

class _RebuildScreenState extends ConsumerState<RebuildScreen> {
  List<ChatCandidate>? _chats;
  String? _chatId;
  bool _looking = false;
  bool _started = false;
  String? _error;

  /// File ids the user keeps (complete files; all ticked by default).
  Set<String>? _keep;
  RebuildReport? _keepFor;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _findChats());
  }

  Future<void> _findChats() async {
    if (_looking) return;
    setState(() {
      _looking = true;
      _error = null;
    });
    try {
      final list = await ref.read(driveToolsActionsProvider).findScratchChats();
      if (!mounted) return;
      setState(() {
        _chats = list;
        if (_chatId != null && !list.any((c) => c.id == _chatId)) _chatId = null;
        _chatId ??= list.length == 1 ? list.first.id : null;
      });
    } catch (_) {
      if (mounted) {
        setState(() {
          _chats = const [];
          _error =
              'Keepcrate could not get the chat with your bot from Telegram. Make sure that the device is online, then tap Check again.';
        });
      }
    } finally {
      if (mounted) setState(() => _looking = false);
    }
  }

  Future<void> _start() async {
    final id = _chatId;
    if (id == null) return;
    setState(() {
      _error = null;
      _started = true;
    });
    try {
      await ref.read(driveToolsActionsProvider).scan(id);
    } catch (_) {
      if (mounted) setState(() => _error = 'Keepcrate could not start the check. Keepcrate did not change anything. Try again.');
    }
  }

  Future<void> _save(RebuildReport r) async {
    final keep = r.complete.where((f) => _keep!.contains(f.id)).toList();
    if (keep.isEmpty) return;
    setState(() => _error = null);
    try {
      await ref.read(driveToolsActionsProvider).saveRebuiltList(keep);
    } catch (_) {
      if (mounted) setState(() => _error = 'Keepcrate could not save the file list. The old list is still in use. Try again.');
    }
  }

  @override
  Widget build(BuildContext context) {
    final v = ref.watch(driveToolsViewProvider);
    final scanning = v.running == DriveToolKind.scan;
    final saving = v.running == DriveToolKind.save;
    final report = _started ? v.rebuild : null;
    if (report != null && !identical(report, _keepFor)) {
      _keepFor = report;
      _keep = {for (final f in report.complete) f.id};
    }

    return ToolPage(
      title: 'Rebuild file list',
      children: [
        Text('Rebuild file list from Telegram', style: Theme.of(context).textTheme.titleLarge),
        const SizedBox(height: 8),
        const Para(
          'If you lost your file list or it changed, Keepcrate can rebuild it. '
          'Keepcrate checks every message in your chat and finds the parts of your files.',
        ),
        const Para(
          'This is slow. It checks about one message per second, and waits longer when Telegram tells it to wait. '
          'Keepcrate saves nothing before you look at the result.',
          muted: true,
        ),
        const SizedBox(height: 8),
        if (!v.available)
          const ToolsNotAvailable()
        else if (v.rebuiltSaved && _started)
          const StatusLine(
            'Keepcrate saved the rebuilt list and uses it now. The old list is still in the chat. '
            'Keepcrate did not delete anything.',
            icon: Icons.check,
          )
        else if (scanning)
          _progress(v.scanProgress)
        else if (report != null)
          _preview(report, saving)
        else
          _chooseChat(),
        ErrorLine(_error ?? (scanning || !_started ? null : v.error)),
      ],
    );
  }

  Widget _chooseChat() {
    final chats = _chats;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(header: true, child: Text('Chat with your bot', style: Theme.of(context).textTheme.titleMedium)),
        const SizedBox(height: 2),
        const Para('The check reads each message through your private chat with the bot.', muted: true),
        if (chats == null)
          const Para('Wait…', muted: true)
        else if (chats.isEmpty)
          const Para('Keepcrate did not find the chat. Open your bot in Telegram, then tap Start. Then tap Check again.')
        else
          RadioGroup<String>(
            groupValue: _chatId,
            onChanged: (id) => setState(() => _chatId = id),
            child: Column(
              children: [
                for (final c in chats)
                  RadioListTile<String>(
                    value: c.id,
                    contentPadding: EdgeInsets.zero,
                    title: Text(c.title.isEmpty ? '—' : c.title),
                    subtitle: const Text('Chat with your bot'),
                  ),
              ],
            ),
          ),
        Align(
          alignment: Alignment.centerLeft,
          child: OutlinedButton.icon(
            icon: const Icon(Icons.refresh, size: 20),
            label: const Text('Check again'),
            onPressed: _looking ? null : _findChats,
          ),
        ),
        Padding(
          padding: const EdgeInsets.only(top: 20),
          child: ElevatedButton(
            style: primaryStyle(context),
            onPressed: _chatId == null ? null : _start,
            child: const Text('Start the check'),
          ),
        ),
        if (_chatId == null) const DisabledReason('Pick the chat with your bot first.'),
      ],
    );
  }

  Widget _progress(ScanProgress? p) {
    if (p == null) {
      return ToolProgressBlock(
        lines: const ['Wait…'],
        fraction: null,
        onCancel: ref.read(driveToolsActionsProvider).cancel,
      );
    }
    final remaining = (p.lastMessageId - p.messageId).clamp(0, 1 << 30);
    return ToolProgressBlock(
      lines: [
        'Message ${p.messageId} of ~${p.lastMessageId}',
        'Parts found: ${p.partsFound}',
        if (p.waitingSeconds > 0) 'Wait: ${p.waitingSeconds} s (Telegram limit)',
        etaLabel(remaining, p.waitingSeconds),
      ],
      fraction: p.lastMessageId <= 0 ? null : (p.messageId / p.lastMessageId).clamp(0.0, 1.0),
      onCancel: ref.read(driveToolsActionsProvider).cancel,
    );
  }

  Widget _preview(RebuildReport r, bool saving) {
    final keep = _keep!;
    final ticked = r.complete.where((f) => keep.contains(f.id)).length;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        StatusLine(stopLine(r)),
        if (r.skippedIds > 0) ...[
          const SizedBox(height: 8),
          Para(
            'Keepcrate could not check ${r.skippedIds == 1 ? '1 message' : '${r.skippedIds} messages'} because of '
            'connection problems. Some files can look incomplete because of this, and not because parts are gone.',
          ),
        ],
        const SizedBox(height: 16),
        Semantics(
          header: true,
          child: Text(
            r.complete.length == 1 ? '1 complete file' : '${r.complete.length} complete files',
            style: Theme.of(context).textTheme.titleMedium,
          ),
        ),
        if (r.complete.isEmpty) const Para('Keepcrate found no complete files.', muted: true),
        for (final f in r.complete) _fileRow(f, keep),
        if (r.incomplete.isNotEmpty)
          NameList(
            heading: r.incomplete.length == 1
                ? '1 file with missing parts'
                : '${r.incomplete.length} files with missing parts',
            note: 'Keepcrate cannot open these files and does not add them to the list.',
            names: [for (final i in r.incomplete) _incompleteLine(i)],
          ),
        if (r.rejectedParts > 0) ...[
          const SizedBox(height: 12),
          Para(
            r.rejectedParts == 1
                ? '1 part failed the check. Keepcrate ignored it.'
                : '${r.rejectedParts} parts failed the check. Keepcrate ignored them.',
          ),
        ],
        if (r.duplicateParts > 0) ...[
          const SizedBox(height: 8),
          Para(
            r.duplicateParts == 1
                ? 'Keepcrate found 1 second copy of a part and uses the first copy.'
                : 'Keepcrate found ${r.duplicateParts} second copies of parts and uses the first copies.',
            muted: true,
          ),
        ],
        if (r.otherKeyParts > 0) ...[
          const SizedBox(height: 12),
          Para(
            r.otherKeyParts == 1
                ? 'Keepcrate ignored 1 part from another key.'
                : 'Keepcrate ignored ${r.otherKeyParts} parts from another key.',
            muted: true,
          ),
        ],
        const SizedBox(height: 8),
        const Para(
          'If you save, this list replaces the list that this device uses. '
          'The old list stays in the chat, and Keepcrate deletes nothing.',
        ),
        Padding(
          padding: const EdgeInsets.only(top: 12),
          child: ElevatedButton(
            style: primaryStyle(context),
            onPressed: ticked == 0 || saving ? null : () => _save(r),
            child: Text(saving ? 'Wait…' : 'Save this file list'),
          ),
        ),
        if (ticked == 0 && !saving) const DisabledReason('Tick at least one file to save a list.'),
      ],
    );
  }

  static String _incompleteLine(IncompleteFile i) {
    switch (i.reason) {
      case IncompleteReason.noMetadata:
        return 'Name unknown (first part missing)';
      case IncompleteReason.sizeMismatch:
        return '${i.name ?? 'Name unknown'}: the part sizes do not match the file size';
      case IncompleteReason.missingParts:
        final name = i.name ?? 'Name unknown (first part missing)';
        final missing = [for (final m in i.missingParts) m + 1];
        final parts = missing.length == 1
            ? 'missing part ${missing.first} of ${i.partCount}'
            : 'missing parts ${missing.join(', ')} of ${i.partCount}';
        return '$name: $parts';
    }
  }

  Widget _fileRow(TgFile f, Set<String> keep) {
    return CheckboxListTile(
      value: keep.contains(f.id),
      contentPadding: EdgeInsets.zero,
      controlAffinity: ListTileControlAffinity.leading,
      title: Text(f.name, style: TextStyle(color: AppTheme.ink(context))),
      subtitle: Text(
        '${f.formattedSize} · ${folderLabel(f.path)}',
        style: TextStyle(color: AppTheme.muted(context), fontSize: 13),
      ),
      onChanged: (v) => setState(() => v == true ? keep.add(f.id) : keep.remove(f.id)),
    );
  }
}

/// Why the scan ended, in plain words.
String stopLine(RebuildReport r) {
  final n = r.scannedUpTo;
  switch (r.stoppedBy) {
    case ScanStop.finished:
      return r.cancelled
          ? 'Stopped at message $n. The files below come from the messages that Keepcrate checked before it stopped.'
          : 'Keepcrate checked every message up to $n.';
    case ScanStop.cancelled:
      return 'Stopped at message $n. The files below come from the messages that Keepcrate checked before it stopped.';
    case ScanStop.rateLimited:
      return 'Telegram told Keepcrate to wait too many times, so the check stopped at message $n. '
          'Run it again later to continue.';
    case ScanStop.keyChanged:
      return 'Keepcrate locked, so the check stopped at message $n.';
  }
}
