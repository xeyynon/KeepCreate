// Lane E (round 7): Settings > Device setup (A8), fingerprint row, the theme
// "Example" label, B-28 (system back), B-16 (viewer download) and plain
// error text. Platform parts run against fakes; the Kotlin side is not run here.
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:telegram_drive/core/device/device_setup.dart';
import 'package:telegram_drive/core/providers.dart';
import 'package:telegram_drive/core/storage/key_vault.dart';
import 'package:telegram_drive/core/storage/metadata_cache.dart';
import 'package:telegram_drive/core/telegram/drive_errors.dart';
import 'package:telegram_drive/core/telegram/models.dart';
import 'package:telegram_drive/core/theme/app_theme.dart';
import 'package:telegram_drive/features/dashboard/dashboard_provider.dart';
import 'package:telegram_drive/features/dashboard/dashboard_screen.dart';
import 'package:telegram_drive/features/onboarding/auth_port.dart';
import 'package:telegram_drive/features/settings/settings_screen.dart';
import 'package:telegram_drive/features/viewer/viewer_screen.dart';

import '../tools/copy_lint.dart';

// ------------------------------------------------------------ fakes

class FakeDevice implements DeviceSetup {
  DeviceItemStatus notifications = DeviceItemStatus.notAsked;
  DeviceItemStatus battery = DeviceItemStatus.off;
  DeviceItemStatus afterRequest = DeviceItemStatus.on;
  final calls = <String>[];

  @override
  Future<DeviceItemStatus> notificationsStatus() async => notifications;
  @override
  Future<DeviceItemStatus> requestNotifications() async {
    calls.add('request');
    return notifications = afterRequest;
  }

  @override
  Future<void> openNotificationSettings() async => calls.add('openNotifications');
  @override
  Future<DeviceItemStatus> batteryStatus() async => battery;
  @override
  Future<void> openBatterySettings() async => calls.add('openBattery');
}

final _fpOn = StateProvider<bool>((_) => false);

class FakeFingerprint implements FingerprintControl {
  FakeFingerprint(this.c, {this.isAvailable = true});
  final ProviderContainer Function() c;
  final bool isAvailable;
  final calls = <String>[];

  @override
  Future<bool> available() async => isAvailable;
  @override
  Future<String?> enable(String passcode) async {
    calls.add('enable $passcode');
    if (passcode != '123456') return 'That passcode does not match. Fingerprint unlock is still off.';
    c().read(_fpOn.notifier).state = true;
    return null;
  }

  @override
  Future<void> disable() async {
    calls.add('disable');
    c().read(_fpOn.notifier).state = false;
  }
}

class _Vault extends KeyVault {
  @override
  Future<String> getThemeMode() async => 'kraft';
  @override
  Future<void> saveThemeMode(String mode) async {}
}

class _Cache extends MetadataCache {
  @override
  Future<List<TgFile>> loadFiles() async => [];
  @override
  Future<DateTime?> lastSavedAt() async => null;
}

/// Dashboard with fixed files; downloads are faked (the never-overwrite
/// rule itself is tested in storage_v2_test).
class _Dash extends DashboardNotifier {
  _Dash(super.ref, DashboardState s) {
    state = s;
  }
  Object? downloadError;
  String? savedTo;
  final downloads = <String>[];

  @override
  Future<void> fetchFiles() async {}

  @override
  Future<String> downloadFile(TgFile file, String localSavePath, {void Function(double)? onProgress}) async {
    downloads.add(localSavePath);
    onProgress?.call(0.5);
    if (downloadError != null) throw downloadError!;
    return savedTo ?? localSavePath;
  }
}

TgFile _file(String name, {String path = '/', String mime = 'application/zip'}) => TgFile(
  id: name,
  name: name,
  size: 2048,
  path: path,
  mimeType: mime,
  uploadedAt: DateTime(2026, 12, 1),
  isChunked: false,
  totalChunks: 1,
  chunkMessageIds: const [],
  chunkFileIds: const [],
);

DashboardState _st(List<TgFile> files, {String path = '/'}) => DashboardState(
  files: files,
  isLoading: false,
  currentCategory: 'All',
  searchQuery: '',
  currentPath: path,
  listSavedAt: DateTime(2026, 12, 10),
);

class _Harness {
  late ProviderContainer c;
  final device = FakeDevice();
  late final FakeFingerprint fingerprint;
  _Dash? dash;
  final picked = <String>[];
  String? pickResult = '/storage/Download/report.zip';
}

Future<_Harness> _pump(
  WidgetTester tester,
  Widget home, {
  bool fingerprintAvailable = false,
  List<TgFile> files = const [],
  String path = '/',
  void Function(_Harness)? setup,
}) async {
  tester.view.devicePixelRatio = 2;
  tester.view.physicalSize = const Size(720, 1600); // 360 px wide
  addTearDown(tester.view.reset);
  final h = _Harness();
  h.fingerprint = FakeFingerprint(() => h.c, isAvailable: fingerprintAvailable);
  setup?.call(h);
  h.c = ProviderContainer(
    overrides: [
      authViewProvider.overrideWithValue(const AuthView(status: AuthStatus.authenticated)),
      keyVaultProvider.overrideWithValue(_Vault()),
      metadataCacheProvider.overrideWithValue(_Cache()),
      deviceSetupProvider.overrideWithValue(h.device),
      fingerprintControlProvider.overrideWithValue(h.fingerprint),
      fingerprintEnabledProvider.overrideWith((ref) => ref.watch(_fpOn)),
      dashboardProvider.overrideWith((ref) => h.dash = _Dash(ref, _st(files, path: path))),
      downloadTargetPickerProvider.overrideWithValue((f) async {
        h.picked.add(f.name);
        return h.pickResult;
      }),
    ],
  );
  addTearDown(h.c.dispose);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: h.c,
      child: MaterialApp(theme: AppTheme.build(AppTheme.themes.first), home: home),
    ),
  );
  await tester.pumpAndSettle();
  return h;
}

Future<void> _tap(WidgetTester tester, Finder f) async {
  await tester.ensureVisible(f);
  await tester.pumpAndSettle();
  await tester.tap(f);
  await tester.pumpAndSettle();
}

Finder _inRow(String key, Finder f) => find.descendant(of: find.byKey(Key(key)), matching: f);

void main() {
  // ---------------------------------------------------------- wrapper

  group('device wrapper', () {
    const channel = MethodChannel('keepcrate/device');
    TestWidgetsFlutterBinding.ensureInitialized();
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    tearDown(() => messenger.setMockMethodCallHandler(channel, null));

    test('maps the channel words; anything unknown is "not applicable"', () {
      expect(ChannelDeviceSetup.parse('granted'), DeviceItemStatus.on);
      expect(ChannelDeviceSetup.parse('denied'), DeviceItemStatus.off);
      expect(ChannelDeviceSetup.parse('notAsked'), DeviceItemStatus.notAsked);
      expect(ChannelDeviceSetup.parse(null), DeviceItemStatus.notApplicable);
      expect(ChannelDeviceSetup.parse('weird'), DeviceItemStatus.notApplicable);
    });

    test('calls the five channel methods by name', () async {
      final calls = <String>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        return call.method == 'batteryStatus' ? 'denied' : 'granted';
      });
      final d = ChannelDeviceSetup();
      expect(await d.notificationsStatus(), DeviceItemStatus.on);
      expect(await d.requestNotifications(), DeviceItemStatus.on);
      await d.openNotificationSettings();
      expect(await d.batteryStatus(), DeviceItemStatus.off);
      await d.openBatterySettings();
      expect(calls, [
        'notificationsStatus',
        'requestNotifications',
        'openNotificationSettings',
        'batteryStatus',
        'openBatterySettings',
      ]);
    });

    test('a missing or failing channel never throws and never claims On or Off', () async {
      final d = ChannelDeviceSetup();
      expect(await d.notificationsStatus(), DeviceItemStatus.notApplicable); // no handler
      messenger.setMockMethodCallHandler(channel, (call) async => throw PlatformException(code: 'device'));
      expect(await d.batteryStatus(), DeviceItemStatus.notApplicable);
      await d.openBatterySettings(); // no throw
    });

    test('off Android: the no-op, everything "not applicable"', () async {
      expect(deviceSetupFor(isAndroid: false), isA<NoDeviceSetup>());
      expect(deviceSetupFor(isAndroid: true), isA<ChannelDeviceSetup>());
      const d = NoDeviceSetup();
      expect(await d.notificationsStatus(), DeviceItemStatus.notApplicable);
      expect(await d.batteryStatus(), DeviceItemStatus.notApplicable);
    });
  });

  // ---------------------------------------------------------- Settings

  group('Settings > Device setup', () {
    testWidgets('hidden in Settings until background uploads exist (owner, 2026-12-11)', (tester) async {
      expect(showDeviceSetup, isFalse);
      await _pump(tester, const SettingsScreen());
      expect(find.text('Device setup'), findsNothing);
      expect(find.text('Notifications'), findsNothing);
    });


    testWidgets('each row: name, why, status word with icon, one button', (tester) async {
      // (Battery line says only what the setting does: no upload claim, not measured.)
      await _pump(tester, const Scaffold(body: SingleChildScrollView(child: DeviceSetupSection())));
      expect(find.text('Device setup'), findsOneWidget);
      expect(_inRow('device-notifications', find.text('Notifications')), findsOneWidget);
      expect(_inRow('device-notifications', find.text('Off')), findsOneWidget);
      expect(_inRow('device-notifications', find.byIcon(Icons.radio_button_unchecked)), findsOneWidget);
      expect(_inRow('device-notifications', find.text('Turn on')), findsOneWidget);
      // Honest: Keepcrate posts no notification yet, and the row says so.
      expect(_inRow('device-notifications', find.textContaining('does not send these alerts yet')), findsOneWidget);
      expect(_inRow('device-battery', find.text('Background use')), findsOneWidget);
      expect(_inRow('device-battery', find.text('Off')), findsOneWidget);
      expect(_inRow('device-battery', find.text('Open settings')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('"Turn on" asks, and the row shows On straight after', (tester) async {
      final h = await _pump(tester, const Scaffold(body: SingleChildScrollView(child: DeviceSetupSection())));
      await _tap(tester, _inRow('device-notifications', find.text('Turn on')));
      expect(h.device.calls, ['request']);
      expect(_inRow('device-notifications', find.text('On')), findsOneWidget);
      expect(_inRow('device-notifications', find.byIcon(Icons.check_circle_outline)), findsOneWidget);
      expect(_inRow('device-notifications', find.text('Open settings')), findsOneWidget);
    });

    testWidgets('after a refusal, the button opens settings instead of asking again', (tester) async {
      final h = await _pump(tester, const Scaffold(body: SingleChildScrollView(child: DeviceSetupSection())), setup: (h) => h.device.notifications = DeviceItemStatus.off);
      await _tap(tester, _inRow('device-notifications', find.text('Open settings')));
      await _tap(tester, _inRow('device-battery', find.text('Open settings')));
      expect(h.device.calls, ['openNotifications', 'openBattery']);
    });

    testWidgets('re-checked when Keepcrate returns to the front (no tap needed)', (tester) async {
      final h = await _pump(tester, const Scaffold(body: SingleChildScrollView(child: DeviceSetupSection())));
      expect(_inRow('device-battery', find.text('Off')), findsOneWidget);
      // The user allows it in Android, then returns.
      h.device.battery = DeviceItemStatus.on;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(_inRow('device-battery', find.text('On')), findsOneWidget);
    });

    testWidgets('not Android: "Not needed on this device", no buttons', (tester) async {
      await _pump(
        tester,
        const Scaffold(body: SingleChildScrollView(child: DeviceSetupSection())),
        setup: (h) => h.device
          ..notifications = DeviceItemStatus.notApplicable
          ..battery = DeviceItemStatus.notApplicable,
      );
      expect(find.text('Not needed on this device'), findsNWidgets(2));
      expect(_inRow('device-notifications', find.byType(OutlinedButton)), findsNothing);
      expect(_inRow('device-battery', find.byType(OutlinedButton)), findsNothing);
    });

    testWidgets('the rest of Settings works whatever the status (never a gate)', (tester) async {
      await _pump(tester, const SettingsScreen());
      expect(find.text('Show recovery words'), findsOneWidget);
      await tester.scrollUntilVisible(find.text('Theme'), 200);
      expect(find.text('Theme'), findsOneWidget);
    });
  });

  group('Settings > Fingerprint unlock', () {
    testWidgets('hidden when the device cannot check a fingerprint', (tester) async {
      await _pump(tester, const SettingsScreen());
      expect(find.text('Fingerprint unlock'), findsNothing);
      expect(find.byType(Switch), findsNothing);
    });

    testWidgets('on: asks for the passcode; a wrong one shows the error and stays off', (tester) async {
      final h = await _pump(tester, const SettingsScreen(), fingerprintAvailable: true);
      expect(find.text('Fingerprint unlock'), findsOneWidget);
      Switch sw() => tester.widget<Switch>(find.byKey(const Key('fingerprint-switch')));
      expect(sw().value, isFalse);

      await _tap(tester, find.byKey(const Key('fingerprint-switch')));
      expect(find.text('Enter your passcode'), findsOneWidget);
      await tester.enterText(find.widgetWithText(TextField, 'Passcode'), '000000');
      await _tap(tester, find.widgetWithText(TextButton, 'Turn on'));
      expect(find.text('That passcode does not match. Fingerprint unlock is still off.'), findsOneWidget);
      expect(sw().value, isFalse);

      await tester.enterText(find.widgetWithText(TextField, 'Passcode'), '123456');
      await _tap(tester, find.widgetWithText(TextButton, 'Turn on'));
      expect(find.text('Enter your passcode'), findsNothing);
      expect(sw().value, isTrue);
      expect(h.fingerprint.calls, ['enable 000000', 'enable 123456']);

      // Off needs no passcode.
      await _tap(tester, find.byKey(const Key('fingerprint-switch')));
      expect(sw().value, isFalse);
      expect(h.fingerprint.calls.last, 'disable');
    });

    testWidgets('Cancel leaves it off', (tester) async {
      final h = await _pump(tester, const SettingsScreen(), fingerprintAvailable: true);
      await _tap(tester, find.byKey(const Key('fingerprint-switch')));
      await _tap(tester, find.text('Cancel'));
      expect(tester.widget<Switch>(find.byKey(const Key('fingerprint-switch'))).value, isFalse);
      expect(h.fingerprint.calls, isEmpty);
    });
  });

  testWidgets('theme picker: the sample slip is labelled "Example" in every theme (UI-01)', (tester) async {
    await _pump(tester, const Scaffold(body: SingleChildScrollView(child: ThemePicker())));
    expect(find.text('Example'), findsNWidgets(AppTheme.themes.length));
    expect(find.text('invoice-march.pdf'), findsNWidgets(AppTheme.themes.length));
    expect(tester.takeException(), isNull);
  });

  // ---------------------------------------------------------- B-28

  group('B-28: system back on the drive', () {
    testWidgets('in a folder, back goes up one folder', (tester) async {
      final h = await _pump(tester, const DashboardScreen(), files: [_file('a.zip', path: '/Tax/2026')], path: '/Tax/2026');
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(h.c.read(dashboardProvider).currentPath, '/Tax');
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(h.c.read(dashboardProvider).currentPath, '/');
    });

    testWidgets('at the root, back leaves Keepcrate with no "close?" dialog', (tester) async {
      final platformCalls = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        platformCalls.add(call.method);
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
      await _pump(tester, const DashboardScreen(), files: [_file('a.zip')]);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.textContaining('Close Keepcrate'), findsNothing);
      expect(platformCalls, contains('SystemNavigator.pop'));
    });
  });

  testWidgets('drive: an access refusal shows the "tap Start" tip; other errors do not', (tester) async {
    final h = await _pump(tester, const DashboardScreen(), files: [_file('a.zip')]);
    h.dash!.state = h.dash!.state.copyWith(
      errorMessage: actionErrorMessage(DriveAction.upload, DriveReadException(DriveReadProblem.access)),
    );
    await tester.pump();
    expect(find.text('Telegram refused access'), findsOneWidget);
    expect(find.text('Open your bot in Telegram, then tap Start. Then try again.'), findsOneWidget);
    tester.state<ScaffoldMessengerState>(find.byType(ScaffoldMessenger)).clearSnackBars();
    await tester.pumpAndSettle();
    h.dash!.state = h.dash!.state.copyWith(errorMessage: actionErrorMessage(DriveAction.delete, const SocketException('x')));
    await tester.pump();
    expect(find.text('Action failed'), findsOneWidget);
    expect(find.textContaining('tap Start'), findsNothing);
  });

  // ---------------------------------------------------------- B-16

  group('B-16: viewer "Download file"', () {
    testWidgets('uses the folder pick and says the name it saved as', (tester) async {
      final h = await _pump(
        tester,
        const ViewerScreen(fileId: 'report.zip'),
        files: [_file('report.zip')],
        setup: (h) => h.pickResult = '/storage/Download/report.zip',
      );
      h.dash!.savedTo = '/storage/Download/report (2).zip'; // the name was taken: never overwrite
      await _tap(tester, find.text('Download file'));
      expect(h.picked, ['report.zip']);
      expect(h.dash!.downloads, ['/storage/Download/report.zip']);
      expect(find.text('Saved as report (2).zip'), findsOneWidget);
      expect(find.text('Download in progress'), findsNothing);
      expect(find.byType(ViewerScreen), findsOneWidget); // the dialog closed, not the viewer
    });

    testWidgets('a cancelled folder pick does nothing', (tester) async {
      final h = await _pump(
        tester,
        const ViewerScreen(fileId: 'report.zip'),
        files: [_file('report.zip')],
        setup: (h) => h.pickResult = null,
      );
      await _tap(tester, find.text('Download file'));
      expect(h.dash!.downloads, isEmpty);
      expect(find.byType(SnackBar), findsNothing);
    });

    testWidgets('a failure shows plain words, never the exception text', (tester) async {
      final h = await _pump(tester, const ViewerScreen(fileId: 'report.zip'), files: [_file('report.zip')]);
      h.dash!.downloadError = DriveReadException(DriveReadProblem.network, 'DioException https://api.telegram.org/bot1:SECRET');
      await _tap(tester, find.text('Download file'));
      expect(
        find.text('The download stopped. Keepcrate could not connect to Telegram. Check the connection, then try again.'),
        findsOneWidget,
      );
      expect(find.textContaining('SECRET'), findsNothing);
      expect(find.textContaining('Exception'), findsNothing);
      expect(find.byType(ViewerScreen), findsOneWidget);
    });
  });

  // ---------------------------------------------------------- error text

  group('plain error text', () {
    final secret = Exception('DioException [bad response]: https://api.telegram.org/bot123:SECRET/sendDocument');
    final samples = <Object>[
      secret,
      const SocketException('no route'),
      TimeoutException('slow'),
      const FileSystemException('denied', '/x'),
      const FileSystemException(nameTakenDuringDownload),
      StateError('download incomplete'),
      DriveWriteException('Upload stopped. Keepcrate did not change anything.', 'detail'),
      for (final p in DriveReadProblem.values) DriveReadException(p, 'detail bot123:SECRET'),
    ];

    void expectPlain(String m) {
      expect(m, isNot(contains('SECRET')));
      expect(m, isNot(contains('Exception')));
      expect(m, isNot(contains('Error')));
      expect(checkString(CopyString('composed', 1, m)), isEmpty, reason: m);
    }

    test('download, upload, new folder, delete and viewer messages pass the copy rules', () {
      for (final e in samples) {
        expectPlain(downloadErrorMessage(e));
        for (final a in DriveAction.values) {
          expectPlain(actionErrorMessage(a, e));
        }
        expectPlain('Keepcrate could not open the PDF. ${viewerErrorMessage(e)}');
        expectPlain('Keepcrate could not open the text. ${viewerErrorMessage(e)}');
      }
      expectPlain(pdfRenderError);
    });

    test('each download cause has its own words', () {
      expect(downloadErrorMessage(const FileSystemException(nameTakenDuringDownload)), contains('same name'));
      expect(downloadErrorMessage(const FileSystemException('denied')), contains('could not write to that folder'));
      expect(downloadErrorMessage(DriveReadException(DriveReadProblem.access)), contains('refused access'));
      expect(downloadErrorMessage(DriveReadException(DriveReadProblem.locked)), contains('decrypt'));
    });

    test('the log line never carries the text of an unknown error (it can hold the bot URL)', () {
      expect(errorForLog(secret), isNot(contains('SECRET')));
      expect(errorForLog(const FileSystemException('x', '/private/name.pdf')), isNot(contains('name.pdf')));
      expect(errorForLog(DriveReadException(DriveReadProblem.network, 'getMe timeout')), contains('network'));
      // Keepcrate's own detail is kept, but a token in it is scrubbed.
      final withUrl = errorForLog(DriveReadException(DriveReadProblem.access, 'GET https://api.telegram.org/bot123:SECRET/getChat'));
      expect(withUrl, isNot(contains('SECRET')));
      expect(withUrl, contains('bot<token>'));
      const bare = '123456789:AAHdqTcvCH1vGWJxfSeofSAs0K5PALDsaw1';
      expect(errorForLog(DriveWriteException('x', 'token $bare in detail')), isNot(contains(bare)));
    });
  });
}
