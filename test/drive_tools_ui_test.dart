// Drive tools screens (round 4) against a fake port. No Telegram, no lane A
// provider: the screens only see DriveToolsView / DriveToolsActions.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:telegram_drive/core/crypto/drive_keys.dart';
import 'package:telegram_drive/core/providers.dart';
import 'package:telegram_drive/core/storage/key_vault.dart';
import 'package:telegram_drive/core/storage/metadata_cache.dart';
import 'package:telegram_drive/core/telegram/drive_errors.dart';
import 'package:telegram_drive/core/telegram/models.dart';
import 'package:telegram_drive/core/theme/app_theme.dart';
import 'package:telegram_drive/features/dashboard/dashboard_provider.dart';
import 'package:telegram_drive/features/dashboard/dashboard_screen.dart';
import 'package:telegram_drive/features/drive_tools/drive_tools_screen.dart';
import 'package:telegram_drive/features/drive_tools/export_screen.dart';
import 'package:telegram_drive/features/drive_tools/migrate_screen.dart';
import 'package:telegram_drive/features/drive_tools/rebuild_screen.dart';
import 'package:telegram_drive/features/onboarding/auth_port.dart';
import 'package:telegram_drive/features/settings/settings_screen.dart';

final _view = StateProvider<DriveToolsView>((_) => const DriveToolsView());

class FakeTools implements DriveToolsActions {
  late ProviderContainer c;
  List<ChatCandidate> chats = const [ChatCandidate(id: '77', title: 'Asha', type: 'private')];
  final calls = <String>[];
  String? scratch;
  List<TgFile>? saved;
  String? exportedTo;

  void set(DriveToolsView v) => c.read(_view.notifier).state = v;

  @override
  Future<List<ChatCandidate>> findScratchChats() async {
    calls.add('findScratchChats');
    return chats;
  }

  @override
  Future<void> migrate() async => calls.add('migrate');
  @override
  Future<void> scan(String scratchChatId) async {
    calls.add('scan');
    scratch = scratchChatId;
  }

  @override
  Future<void> saveRebuiltList(List<TgFile> keep) async {
    calls.add('save');
    saved = keep;
  }

  @override
  Future<void> exportAll(String folderPath) async {
    calls.add('export');
    exportedTo = folderPath;
  }

  @override
  void cancel() => calls.add('cancel');
}

TgFile _file(String name, {String path = '/', int version = 2, int parts = 1}) => TgFile(
  id: name,
  name: name,
  size: 2048,
  path: path,
  mimeType: 'application/pdf',
  uploadedAt: DateTime(2026, 12, 1, 9, 30),
  isChunked: parts > 1,
  totalChunks: parts,
  chunkMessageIds: const [],
  chunkFileIds: const [],
  formatVersion: version,
);

class _Cache extends MetadataCache {
  @override
  Future<List<TgFile>> loadFiles() async => [];
  @override
  Future<DateTime?> lastSavedAt() async => null;
}

class _Dash extends DashboardNotifier {
  _Dash(super.ref, DashboardState s) {
    state = s;
  }
  @override
  Future<void> fetchFiles() async {}
}

class _Vault extends KeyVault {
  @override
  Future<String> getThemeMode() async => 'kraft';
  @override
  Future<void> saveThemeMode(String mode) async {}
}

DashboardState _st(List<TgFile> files, {String? problem}) => DashboardState(
  files: files,
  isLoading: false,
  currentCategory: 'All',
  searchQuery: '',
  currentPath: '/',
  syncProblem: problem,
  listSavedAt: DateTime(2026, 12, 10),
);

Future<FakeTools> _pump(
  WidgetTester tester,
  Widget home, {
  List<TgFile> files = const [],
  String? problem,
  DriveToolsView view = const DriveToolsView(),
  KeepcrateTheme? theme,
  Future<String?> Function()? picker,
}) async {
  tester.view.devicePixelRatio = 2;
  tester.view.physicalSize = const Size(720, 1600); // 360 px wide
  addTearDown(tester.view.reset);
  final fake = FakeTools();
  final c = ProviderContainer(
    overrides: [
      driveToolsViewProvider.overrideWith((ref) => ref.watch(_view)),
      driveToolsActionsProvider.overrideWithValue(fake),
      exportFolderPickerProvider.overrideWithValue(picker ?? () async => null),
      authViewProvider.overrideWithValue(const AuthView(status: AuthStatus.authenticated)),
      keyVaultProvider.overrideWithValue(_Vault()),
      metadataCacheProvider.overrideWithValue(_Cache()),
      dashboardProvider.overrideWith((ref) => _Dash(ref, _st(files, problem: problem))),
    ],
  );
  addTearDown(c.dispose);
  fake.c = c;
  fake.set(view);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: c,
      child: MaterialApp(theme: AppTheme.build(theme ?? AppTheme.themes.first), home: home),
    ),
  );
  await tester.pumpAndSettle();
  return fake;
}

Future<void> _tap(WidgetTester tester, Finder f) async {
  await tester.ensureVisible(f);
  await tester.pumpAndSettle();
  await tester.tap(f);
  await tester.pumpAndSettle();
}

ElevatedButton _button(WidgetTester tester, String label) =>
    tester.widget<ElevatedButton>(find.widgetWithText(ElevatedButton, label));

void main() {
  test('ETA and counts', () {
    expect(etaLabel(30, 0), 'Less than a minute left (estimate)');
    expect(etaLabel(600, 0), 'About 10 min left (estimate)');
    expect(etaLabel(7200, 0), 'About 2 h left (estimate)');
    expect(olderFormatCount([_file('a', version: 1), _file('b'), _file('.folder_placeholder', version: 1)]), 1);
  });

  testWidgets('Settings: "Move old files" only when the list holds older-format files', (tester) async {
    await _pump(tester, const SettingsScreen(), files: [_file('a.pdf')]);
    expect(find.text('Drive tools'), findsOneWidget);
    expect(find.text('Move old files to the new format'), findsNothing);
    expect(find.text('Rebuild file list from Telegram'), findsOneWidget);
    expect(find.text('Export everything'), findsOneWidget);

    await _pump(tester, const SettingsScreen(), files: [_file('a.pdf'), _file('old.pdf', version: 1)]);
    expect(find.text('Move old files to the new format'), findsOneWidget);
    expect(find.text('1 file is in the older format'), findsOneWidget);
  });

  testWidgets('tools say so when this build has none wired in', (tester) async {
    await _pump(tester, const RebuildScreen(), view: const DriveToolsView(available: false));
    expect(find.textContaining('has no drive tools yet'), findsOneWidget);
    expect(find.text('Start the check'), findsNothing);
  });

  testWidgets('Move old files: progress, cancel, report', (tester) async {
    final fake = await _pump(
      tester,
      const MigrateScreen(),
      files: [_file('old.pdf', version: 1), _file('b.pdf', version: 1)],
    );
    expect(find.textContaining('weaker key'), findsOneWidget);
    await _tap(tester, find.text('Move 2 files'));
    expect(fake.calls, ['migrate']);

    fake.set(
      const DriveToolsView(
        running: DriveToolKind.migrate,
        progress: ToolProgress(done: 1, total: 2, currentName: 'b.pdf'),
      ),
    );
    await tester.pump();
    expect(find.text('1 of 2 · b.pdf'), findsOneWidget);
    await _tap(tester, find.text('Cancel'));
    expect(fake.calls.last, 'cancel');

    fake.set(const DriveToolsView(migration: MigrationReport(migrated: 1, failed: ['b.pdf'], oldMessagesLeft: 2)));
    await tester.pumpAndSettle();
    expect(find.text('Moved 1 file to the new format.'), findsOneWidget);
    expect(find.text('Keepcrate could not move 1 file'), findsOneWidget);
    expect(find.text('b.pdf'), findsOneWidget);
    expect(find.textContaining('2 old copies are still in the chat'), findsOneWidget);
  });

  testWidgets('Rebuild: scratch chat, progress with wait and ETA, preview, save', (tester) async {
    final fake = await _pump(tester, const RebuildScreen());
    expect(fake.calls, ['findScratchChats']);
    expect(find.text('Asha'), findsOneWidget);
    await _tap(tester, find.text('Start the check'));
    expect(fake.scratch, '77');

    fake.set(
      const DriveToolsView(
        running: DriveToolKind.scan,
        scanProgress: ScanProgress(messageId: 40, lastMessageId: 100, partsFound: 7, waitingSeconds: 12),
      ),
    );
    await tester.pump();
    expect(find.text('Message 40 of ~100'), findsOneWidget);
    expect(find.text('Parts found: 7'), findsOneWidget);
    expect(find.text('Wait: 12 s (Telegram limit)'), findsOneWidget);
    expect(find.text('About 2 min left (estimate)'), findsOneWidget);

    fake.set(
      DriveToolsView(
        rebuild: RebuildReport(
          complete: [
            _file('a.pdf'),
            _file('b.pdf', path: '/Invoices'),
          ],
          incomplete: const [
            IncompleteFile(fileUid: 'u1', partCount: 5, missingParts: [2], name: 'big.mp4'),
          ],
          otherKeyParts: 3,
          scannedUpTo: 100,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('2 complete files'), findsOneWidget);
    expect(find.text('2.0 KB · Invoices'), findsOneWidget);
    expect(find.text('big.mp4: missing part 3 of 5'), findsOneWidget);
    expect(find.text('Keepcrate ignored 3 parts from another key.'), findsOneWidget);
    expect(find.textContaining('The old list stays in the chat'), findsOneWidget);

    await _tap(tester, find.text('a.pdf'));
    await _tap(tester, find.text('Save this file list'));
    expect(fake.saved!.map((f) => f.name), ['b.pdf']);

    fake.set(const DriveToolsView(rebuiltSaved: true));
    await tester.pumpAndSettle();
    expect(find.textContaining('The old list is still in the chat. Keepcrate did not delete anything.'), findsOneWidget);
  });

  testWidgets('Rebuild: no chat with the bot says what to do', (tester) async {
    tester.view.devicePixelRatio = 2;
    final fake = FakeTools()..chats = const [];
    final c = ProviderContainer(
      overrides: [
        driveToolsViewProvider.overrideWith((ref) => ref.watch(_view)),
        driveToolsActionsProvider.overrideWithValue(fake),
      ],
    );
    addTearDown(c.dispose);
    fake.c = c;
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: c,
        child: MaterialApp(theme: AppTheme.build(AppTheme.themes.first), home: const RebuildScreen()),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Keepcrate did not find the chat. Open your bot in Telegram, then tap Start. Then tap Check again.'), findsOneWidget);
    expect(_button(tester, 'Start the check').onPressed, isNull);
  });

  testWidgets('Export: folder picker, report with path and failures', (tester) async {
    final fake = await _pump(tester, const ExportScreen(), files: [_file('a.pdf')], picker: () async => 'D:/backup');
    expect(_button(tester, 'Export 1 file').onPressed, isNull);
    expect(find.text('Choose a folder first.'), findsOneWidget);
    await _tap(tester, find.text('Choose folder'));
    expect(find.text('Folder: D:/backup'), findsOneWidget);
    await _tap(tester, find.text('Export 1 file'));
    expect(fake.exportedTo, 'D:/backup');

    fake.set(
      const DriveToolsView(
        export: ExportReport(exported: 0, failed: ['a.pdf'], folderPath: 'D:/backup'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Exported 0 files to D:/backup'), findsOneWidget);
    expect(find.text('Keepcrate could not export 1 file'), findsOneWidget);
  });

  testWidgets('drive: a changed list offers "Rebuild from Telegram"', (tester) async {
    await _pump(
      tester,
      const DashboardScreen(),
      files: [_file('a.pdf')],
      problem: DriveReadException(DriveReadProblem.tampered).userMessage,
    );
    await _tap(tester, find.text('Rebuild from Telegram'));
    expect(find.text('Rebuild file list from Telegram'), findsOneWidget);
  });

  testWidgets('drive: a missing list offers "Rebuild from Telegram"', (tester) async {
    await _pump(tester, const DashboardScreen(), problem: DriveReadException(DriveReadProblem.missing).userMessage);
    expect(find.text('Rebuild from Telegram'), findsOneWidget);
  });

  testWidgets('file Details opens the packing slip with real fields', (tester) async {
    await _pump(tester, const DashboardScreen(), files: [_file('old.pdf', path: '/Tax', version: 1, parts: 3)]);
    // The file lives in /Tax: open the folder first.
    await _tap(tester, find.text('Tax'));
    await _tap(tester, find.byIcon(Icons.more_vert_rounded));
    await _tap(tester, find.text('Details'));
    expect(find.text('Packing slip'), findsOneWidget);
    expect(find.text('old.pdf'), findsWidgets);
    expect(find.text('Tax'), findsWidgets);
    expect(find.text('3'), findsOneWidget);
    expect(find.text('1 Dec 2026, 09:30'), findsOneWidget);
    expect(find.text('Older format. Move it in Settings, Drive tools'), findsOneWidget);
  });

  test('why the scan ended, in words', () {
    RebuildReport r(ScanStop s) => RebuildReport(
      complete: const [],
      incomplete: const [],
      otherKeyParts: 0,
      scannedUpTo: 42,
      stoppedBy: s,
      cancelled: s != ScanStop.finished,
    );
    expect(stopLine(r(ScanStop.finished)), 'Keepcrate checked every message up to 42.');
    expect(stopLine(r(ScanStop.cancelled)), startsWith('Stopped at message 42.'));
    expect(
      stopLine(r(ScanStop.rateLimited)),
      'Telegram told Keepcrate to wait too many times, so the check stopped at message 42. '
      'Run it again later to continue.',
    );
    expect(stopLine(r(ScanStop.keyChanged)), 'Keepcrate locked, so the check stopped at message 42.');
  });

  testWidgets('rebuild preview: skipped, rejected, duplicate parts and incomplete reasons', (tester) async {
    final fake = await _pump(tester, const RebuildScreen());
    fake.set(
      DriveToolsView(
        rebuild: RebuildReport(
          complete: [_file('a.pdf')],
          incomplete: const [
            IncompleteFile(
              fileUid: 'u1',
              partCount: 2,
              missingParts: [],
              name: 'x.bin',
              reason: IncompleteReason.sizeMismatch,
            ),
            IncompleteFile(fileUid: 'u2', partCount: 3, missingParts: [0], reason: IncompleteReason.noMetadata),
          ],
          otherKeyParts: 0,
          scannedUpTo: 50,
          stoppedBy: ScanStop.rateLimited,
          cancelled: true,
          skippedIds: 4,
          rejectedParts: 2,
          duplicateParts: 1,
        ),
      ),
    );
    await _tap(tester, find.text('Start the check'));
    expect(find.textContaining('Telegram told Keepcrate to wait'), findsOneWidget);
    expect(find.textContaining('Keepcrate could not check 4 messages because of connection problems'), findsOneWidget);
    expect(find.text('2 parts failed the check. Keepcrate ignored them.'), findsOneWidget);
    expect(find.textContaining('Keepcrate found 1 second copy of a part'), findsOneWidget);
    expect(find.text('x.bin: the part sizes do not match the file size'), findsOneWidget);
    expect(find.text('Name unknown (first part missing)'), findsOneWidget);
  });

  testWidgets('rebuild preview renders in all six themes at 360 px', (tester) async {
    for (final t in AppTheme.themes) {
      final fake = await _pump(tester, const RebuildScreen(), theme: t);
      fake.set(
        DriveToolsView(
          rebuild: RebuildReport(
            complete: [_file('a-very-long-file-name-for-a-narrow-phone.pdf', path: '/Some/Deep/Folder')],
            incomplete: const [
              IncompleteFile(fileUid: 'u', partCount: 2, missingParts: [0, 1]),
            ],
            otherKeyParts: 1,
            scannedUpTo: 9,
            cancelled: true,
          ),
        ),
      );
      await _tap(tester, find.text('Start the check'));
      expect(find.textContaining('Stopped at message 9'), findsOneWidget, reason: t.id);
      expect(find.textContaining('missing parts 1, 2 of 2'), findsOneWidget, reason: t.id);
      await tester.pumpWidget(const SizedBox());
    }
  });
}
