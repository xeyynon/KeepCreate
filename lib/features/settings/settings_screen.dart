import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/device/device_setup.dart';
import '../../core/providers.dart';
import '../../core/telegram/drive_errors.dart';
import '../../core/theme/app_theme.dart';
import '../auth/auth_provider.dart' show authStateProvider;
import '../auth/biometric_unlock.dart' show biometricAuthenticatorProvider;
import '../drive_tools/drive_tools_screen.dart' show DriveToolsSection;
import '../onboarding/auth_port.dart';
import '../onboarding/onboarding_flow.dart';
import '../onboarding/onboarding_screen.dart' show onboardingRandomProvider;
import '../onboarding/secure_screen.dart';
import '../onboarding/widgets.dart';

class SettingsScreen extends ConsumerWidget {
  const SettingsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
        children: [
          const RecoveryKeySection(),
          const FingerprintSection(),
          const SizedBox(height: 32),
          const DriveToolsSection(),
          const SizedBox(height: 32),
          if (showDeviceSetup) ...[
            const DeviceSetupSection(),
            const SizedBox(height: 32),
          ],
          Text('Theme', style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 4),
          Text(
            'Keepcrate keeps your choice on this device. The colours use Pantone codes as a reference.',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          const SizedBox(height: 16),
          const ThemePicker(),
        ],
      ),
    );
  }
}

/// "Recovery words": shows the 24 words after the passcode is entered again.
class RecoveryKeySection extends ConsumerWidget {
  const RecoveryKeySection({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final notSaved = ref.watch(authViewProvider.select((v) => v.recoveryNotSaved));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Semantics(header: true, child: Text('Recovery words', style: Theme.of(context).textTheme.titleLarge)),
        const SizedBox(height: 4),
        Text(
          'Your 24 recovery words open your files on a new device or if you forget your passcode.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        if (notSaved) ...[
          const SizedBox(height: 8),
          Text(
            'Not checked yet. Show the words, then type two of them to finish the check.',
            style: TextStyle(color: AppTheme.ink(context), fontWeight: FontWeight.w600, fontSize: 14),
          ),
        ],
        const SizedBox(height: 12),
        OutlinedButton.icon(
          icon: const Icon(Icons.key_outlined, size: 20),
          label: const Text('Show recovery words'),
          onPressed: () => _showRecoveryKey(context, ref),
        ),
      ],
    );
  }

  Future<void> _showRecoveryKey(BuildContext context, WidgetRef ref) async {
    final words = await showDialog<List<String>>(context: context, builder: (_) => const _PasscodeDialog());
    if (words == null || !context.mounted) return;
    await showDialog<void>(
      context: context,
      builder: (_) => _WordsDialog(words: words),
    );
  }
}

class _PasscodeDialog extends ConsumerStatefulWidget {
  const _PasscodeDialog();

  @override
  ConsumerState<_PasscodeDialog> createState() => _PasscodeDialogState();
}

class _PasscodeDialogState extends ConsumerState<_PasscodeDialog> {
  final _pin = TextEditingController();
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _pin.dispose();
    super.dispose();
  }

  Future<void> _reveal() async {
    if (_busy) return;
    if (_pin.text.isEmpty) return setState(() => _error = 'Enter your passcode.');
    final before = ref.read(authViewProvider).errorMessage;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final words = await ref.read(authActionsProvider).revealRecoveryWords(_pin.text);
      if (mounted) Navigator.pop(context, words);
    } on AuthFailure catch (e) {
      if (mounted) setState(() => _error = e.message);
    } on DriveReadException catch (e) {
      if (mounted) setState(() => _error = e.userMessage);
    } catch (_) {
      final m = ref.read(authViewProvider).errorMessage;
      if (mounted) {
        setState(() => _error = m != null && m != before ? m : 'That passcode does not match. Keepcrate did not show the words.');
      }
    } finally {
      _pin.clear();
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Enter your passcode'),
      content: SizedBox(
        width: 360,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text('Keepcrate shows the words only after you enter the passcode for this device.'),
            const SizedBox(height: 16),
            PasscodeField(controller: _pin, label: 'Passcode', autofocus: true, onSubmitted: (_) => _reveal()),
            ErrorLine(_error),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        TextButton(onPressed: _reveal, child: Text(_busy ? 'Wait…' : 'Show words')),
      ],
    );
  }
}

class _WordsDialog extends ConsumerStatefulWidget {
  const _WordsDialog({required this.words});
  final List<String> words;

  @override
  ConsumerState<_WordsDialog> createState() => _WordsDialogState();
}

/// Shows the words. While they are not confirmed, the same two-word check as
/// setup must pass before they are marked saved (no "I wrote these down").
class _WordsDialogState extends ConsumerState<_WordsDialog> {
  late final List<int> _positions = OnboardingFlow.pickCheckPositions(
    ref.read(onboardingRandomProvider),
    widget.words.length,
  );
  final _check = [TextEditingController(), TextEditingController()];
  String? _error;
  int? _errorAt;

  @override
  void dispose() {
    for (final c in _check) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _confirm() async {
    for (var i = 0; i < 2; i++) {
      final p = _positions[i];
      if (_check[i].text.trim().toLowerCase() != widget.words[p]) {
        setState(() {
          _error = 'Word ${p + 1} does not match. Look at your copy, then try again.';
          _errorAt = i;
        });
        return;
      }
    }
    await ref.read(authActionsProvider).markRecoverySaved();
    if (mounted) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final notSaved = ref.watch(authViewProvider.select((v) => v.recoveryNotSaved));
    final filled = _check.every((c) => c.text.trim().isNotEmpty);
    return SecureWhileVisible(
      child: AlertDialog(
        title: const Text('Your recovery words'),
        content: SizedBox(
          width: 520,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Text('If you lose this device, nobody can open your files without these words. We cannot open them either.'),
                const SizedBox(height: 12),
                RecoveryWordsGrid(words: widget.words),
                const SizedBox(height: 8),
                CopyWordsButton(words: widget.words),
                if (notSaved) ...[
                  const SizedBox(height: 16),
                  Semantics(
                    header: true,
                    child: Text('Check that you wrote them down', style: Theme.of(context).textTheme.titleMedium),
                  ),
                  const SizedBox(height: 4),
                  const Text('Type these two words from your copy.'),
                  const SizedBox(height: 8),
                  for (var i = 0; i < 2; i++) ...[
                    TextField(
                      key: Key('settings-check-$i'),
                      controller: _check[i],
                      autocorrect: false,
                      enableSuggestions: false,
                      onChanged: (_) => setState(() => _error = null),
                      decoration: InputDecoration(
                        labelText: 'Word ${_positions[i] + 1}',
                        errorText: _errorAt == i ? _error : null,
                        errorMaxLines: 3,
                      ),
                    ),
                    const SizedBox(height: 12),
                  ],
                  if (!filled) DisabledReason('Type words ${_positions[0] + 1} and ${_positions[1] + 1} to finish the check.'),
                ],
              ],
            ),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: Text(notSaved ? 'Not now' : 'Close')),
          if (notSaved)
            ElevatedButton(
              style: primaryStyle(context),
              onPressed: filled ? _confirm : null,
              child: const Text('Check words'),
            ),
        ],
      ),
    );
  }
}

// ------------------------------------------------------------ fingerprint

/// Fingerprint unlock, as Settings needs it. The real one uses
/// AuthNotifier's biometric API; tests use a fake.
abstract class FingerprintControl {
  /// True when this device can check a fingerprint or face now.
  Future<bool> available();

  /// Turns it on with the passcode. Returns null on success, else a message
  /// for the user (wrong passcode, prompt closed, and so on).
  Future<String?> enable(String passcode);

  Future<void> disable();
}

class _AuthFingerprintControl implements FingerprintControl {
  _AuthFingerprintControl(this._ref);
  final Ref _ref;

  @override
  Future<bool> available() async {
    // Ask the device first: where there is no fingerprint hardware (desktop,
    // tests) the auth notifier is never touched.
    if (!await _ref.read(biometricAuthenticatorProvider).isAvailable()) return false;
    return _ref.read(authStateProvider.notifier).biometricAvailable();
  }

  @override
  Future<String?> enable(String passcode) async {
    final ok = await _ref.read(authStateProvider.notifier).enableBiometric(passcode);
    if (ok) return null;
    return _ref.read(authStateProvider).errorMessage ?? 'Fingerprint unlock is still off.';
  }

  @override
  Future<void> disable() => _ref.read(authStateProvider.notifier).disableBiometric();
}

final fingerprintControlProvider = Provider<FingerprintControl>((ref) => _AuthFingerprintControl(ref));

/// Whether fingerprint unlock is on. Watched only while the row is visible.
final fingerprintEnabledProvider = Provider<bool>(
  (ref) => ref.watch(authStateProvider.select((s) => s.biometricEnabled)),
);

/// "Fingerprint unlock" switch. Shown only when the device can check a
/// fingerprint or face (no dead control on devices without one).
class FingerprintSection extends ConsumerStatefulWidget {
  const FingerprintSection({super.key});

  @override
  ConsumerState<FingerprintSection> createState() => _FingerprintSectionState();
}

class _FingerprintSectionState extends ConsumerState<FingerprintSection> {
  bool _available = false;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _check();
  }

  Future<void> _check() async {
    bool ok;
    try {
      ok = await ref.read(fingerprintControlProvider).available();
    } catch (e) {
      debugPrint('Fingerprint check failed: ${e.runtimeType}');
      ok = false;
    }
    if (mounted) setState(() => _available = ok);
  }

  Future<void> _toggle(bool on) async {
    if (_busy) return;
    final control = ref.read(fingerprintControlProvider);
    setState(() => _busy = true);
    try {
      if (on) {
        await showDialog<void>(context: context, builder: (_) => _FingerprintPasscodeDialog(control: control));
      } else {
        await control.disable();
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!_available) return const SizedBox.shrink();
    final enabled = ref.watch(fingerprintEnabledProvider);
    return Padding(
      padding: const EdgeInsets.only(top: 24),
      child: MergeSemantics(
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Fingerprint unlock', style: Theme.of(context).textTheme.titleMedium),
                  const SizedBox(height: 2),
                  Text(
                    'Unlock Keepcrate with a fingerprint or face. Your passcode still works.',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ],
              ),
            ),
            const SizedBox(width: 12),
            Switch(
              key: const Key('fingerprint-switch'),
              value: enabled,
              onChanged: _busy ? null : _toggle,
            ),
          ],
        ),
      ),
    );
  }
}

class _FingerprintPasscodeDialog extends StatefulWidget {
  const _FingerprintPasscodeDialog({required this.control});
  final FingerprintControl control;

  @override
  State<_FingerprintPasscodeDialog> createState() => _FingerprintPasscodeDialogState();
}

class _FingerprintPasscodeDialogState extends State<_FingerprintPasscodeDialog> {
  final _pin = TextEditingController();
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _pin.dispose();
    super.dispose();
  }

  Future<void> _turnOn() async {
    if (_busy) return;
    if (_pin.text.isEmpty) return setState(() => _error = 'Enter your passcode.');
    setState(() {
      _busy = true;
      _error = null;
    });
    String? error;
    try {
      error = await widget.control.enable(_pin.text);
    } catch (e) {
      debugPrint('Fingerprint enable failed: ${e.runtimeType}');
      error = 'Fingerprint unlock is still off. Try again.';
    } finally {
      _pin.clear();
    }
    if (!mounted) return;
    if (error == null) {
      Navigator.pop(context);
    } else {
      setState(() {
        _busy = false;
        _error = error;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Enter your passcode'),
      content: SizedBox(
        width: 360,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text('Keepcrate needs the passcode once to turn on fingerprint unlock.'),
            const SizedBox(height: 16),
            PasscodeField(controller: _pin, label: 'Passcode', autofocus: true, onSubmitted: (_) => _turnOn()),
            ErrorLine(_error),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        TextButton(onPressed: _turnOn, child: Text(_busy ? 'Wait…' : 'Turn on')),
      ],
    );
  }
}

// ------------------------------------------------------------ device setup

/// The status word and icon for one Device setup row. Status is always a
/// word; the icon only repeats it.
(String, IconData) deviceStatusLabel(DeviceItemStatus? s) {
  switch (s) {
    case null:
      return ('—', Icons.more_horiz);
    case DeviceItemStatus.on:
      return ('On', Icons.check_circle_outline);
    case DeviceItemStatus.off:
    case DeviceItemStatus.notAsked:
      return ('Off', Icons.radio_button_unchecked);
    case DeviceItemStatus.notApplicable:
      return ('Not needed on this device', Icons.remove_circle_outline);
  }
}

/// Device setup is hidden until Keepcrate sends notifications and uploads in
/// the background: until then the two settings would do nothing for the user
/// (owner, 2026-12-11: "hide them for now"). The section and its tests stay.
const bool showDeviceSetup = false;

/// Settings > Device setup (A8): notifications and battery, each with a live
/// status and one button. Re-checked when Keepcrate returns to the front,
/// so a change made in Android shows without a tap. Never blocks anything.
class DeviceSetupSection extends ConsumerStatefulWidget {
  const DeviceSetupSection({super.key});

  @override
  ConsumerState<DeviceSetupSection> createState() => _DeviceSetupSectionState();
}

class _DeviceSetupSectionState extends ConsumerState<DeviceSetupSection> {
  DeviceItemStatus? _notifications;
  DeviceItemStatus? _battery;
  late final AppLifecycleListener _lifecycle;

  DeviceSetup get _device => ref.read(deviceSetupProvider);

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(onResume: _check);
    _check();
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    super.dispose();
  }

  Future<void> _check() async {
    final n = await _device.notificationsStatus();
    final b = await _device.batteryStatus();
    if (mounted) {
      setState(() {
        _notifications = n;
        _battery = b;
      });
    }
  }

  Future<void> _notificationsButton() async {
    if (_notifications == DeviceItemStatus.notAsked) {
      final s = await _device.requestNotifications();
      if (mounted) setState(() => _notifications = s);
    } else {
      await _device.openNotificationSettings();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Semantics(header: true, child: Text('Device setup', style: Theme.of(context).textTheme.titleLarge)),
        const SizedBox(height: 4),
        Text(
          'These settings are optional. Keepcrate works without them.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: 16),
        _DeviceRow(
          key: const Key('device-notifications'),
          name: 'Notifications',
          why: 'Lets Keepcrate tell you when a long upload finishes. Keepcrate does not send these alerts yet.',
          status: _notifications,
          button: _notifications == DeviceItemStatus.notAsked ? 'Turn on' : 'Open settings',
          onPressed: _notificationsButton,
        ),
        const SizedBox(height: 20),
        _DeviceRow(
          key: const Key('device-battery'),
          name: 'Background use',
          why: 'On means Android does not limit the battery use of Keepcrate when it is in the background.',
          status: _battery,
          button: 'Open settings',
          onPressed: () => _device.openBatterySettings(),
        ),
      ],
    );
  }
}

class _DeviceRow extends StatelessWidget {
  const _DeviceRow({
    super.key,
    required this.name,
    required this.why,
    required this.status,
    required this.button,
    required this.onPressed,
  });

  final String name;
  final String why;
  final DeviceItemStatus? status;
  final String button;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final (word, icon) = deviceStatusLabel(status);
    final ink = AppTheme.ink(context);
    final showButton = status != null && status != DeviceItemStatus.notApplicable;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        MergeSemantics(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(child: Text(name, style: Theme.of(context).textTheme.titleMedium)),
                  const SizedBox(width: 12),
                  Icon(icon, size: 18, color: ink),
                  const SizedBox(width: 6),
                  // Right-aligned beside the name; long words wrap inside 45% of the row.
                  ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: MediaQuery.sizeOf(context).width * 0.45),
                    child: Text(
                      word,
                      textAlign: TextAlign.end,
                      style: TextStyle(color: ink, fontWeight: FontWeight.w600, fontSize: 14),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 2),
              Text(why, style: Theme.of(context).textTheme.bodySmall),
            ],
          ),
        ),
        if (showButton) ...[
          const SizedBox(height: 8),
          OutlinedButton(onPressed: onPressed, child: Text(button)),
        ],
      ],
    );
  }
}

/// The list of themes, each drawn in its own colours. Also used in a sheet on
/// the sign-in screen.
class ThemePicker extends ConsumerWidget {
  const ThemePicker({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final selected = ref.watch(themeProvider);
    return Column(
      children: [
        for (final t in AppTheme.themes) ...[
          _ThemeOption(
            theme: t,
            selected: t.id == selected,
            onTap: () => ref.read(themeProvider.notifier).setTheme(t.id),
          ),
          const SizedBox(height: 12),
        ],
      ],
    );
  }
}

class _ThemeOption extends StatelessWidget {
  const _ThemeOption({required this.theme, required this.selected, required this.onTap});

  final KeepcrateTheme theme;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = theme.colors;
    final outer = AppTheme.ink(context);
    return Semantics(
      button: true,
      selected: selected,
      inMutuallyExclusiveGroup: true,
      label: '${theme.name} theme. ${theme.description}',
      onTap: onTap,
      excludeSemantics: true,
      child: Material(
        color: c.page,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: selected ? outer : AppTheme.line(context), width: selected ? 3 : 1),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(theme.name, style: AppTheme.display(26, color: c.ink)),
                          ),
                          if (selected) ...[
                            Icon(Icons.check_circle, size: 20, color: c.ink),
                            const SizedBox(width: 4),
                            Text(
                              'In use',
                              style: TextStyle(color: c.ink, fontWeight: FontWeight.w600, fontSize: 14),
                            ),
                          ],
                        ],
                      ),
                      const SizedBox(height: 2),
                      Text(theme.description, style: TextStyle(color: c.muted, fontSize: 13, height: 1.35)),
                      const SizedBox(height: 10),
                      // UI-01: the slip below is made-up sample data, said so in words.
                      Text(
                        'Example',
                        style: TextStyle(color: c.muted, fontSize: 12, fontWeight: FontWeight.w600),
                      ),
                      const SizedBox(height: 4),
                      _SampleSlip(c: c),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// A packing-slip sample in the theme's own colours. Not a real file: the
/// "Example" label above it says so.
class _SampleSlip extends StatelessWidget {
  const _SampleSlip({required this.c});
  final CrateColors c;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(8),
        border: c.highContrast ? Border.all(color: c.line, width: 2) : null,
      ),
      child: Row(
        children: [
          Icon(Icons.picture_as_pdf_outlined, size: 22, color: c.ink),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'invoice-march.pdf',
                  style: TextStyle(color: c.ink, fontWeight: FontWeight.w600, fontSize: 14),
                ),
                Text('1.2 MB · 1 part', style: TextStyle(color: c.muted, fontSize: 12)),
              ],
            ),
          ),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            decoration: BoxDecoration(color: c.kraft, borderRadius: BorderRadius.circular(4)),
            child: Text(
              'Crate 01',
              style: TextStyle(color: c.ink, fontSize: 12, fontWeight: FontWeight.w600),
            ),
          ),
          const SizedBox(width: 8),
          Text(
            'Delete',
            style: TextStyle(color: c.stamp, fontSize: 13, fontWeight: FontWeight.w600),
          ),
        ],
      ),
    );
  }
}
