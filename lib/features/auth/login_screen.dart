import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/theme/app_theme.dart';
import '../onboarding/auth_port.dart';
import '../onboarding/widgets.dart';
import 'auth_provider.dart' show authStateProvider;

/// Unlock with the passcode (and the "Opening…" screen while the app starts).
/// First-time setup lives in the onboarding screens.
class LoginScreen extends ConsumerStatefulWidget {
  const LoginScreen({super.key});

  @override
  ConsumerState<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends ConsumerState<LoginScreen> {
  final _pin = TextEditingController();
  final _focus = FocusNode();
  bool _busy = false;
  Timer? _tick;

  /// The fingerprint prompt opens by itself once per visit to this screen.
  bool _autoPrompted = false;

  @override
  void dispose() {
    _tick?.cancel();
    _pin.dispose();
    _focus.dispose();
    super.dispose();
  }

  /// Seconds left in a lockout, or null when unlocking is allowed.
  int? _secondsLeft(AuthView v) {
    final until = v.lockedUntil;
    if (until == null) return null;
    final s = until.difference(DateTime.now()).inSeconds + 1;
    return s > 0 ? s : null;
  }

  void _syncTimer(AuthView v) {
    // Ticks once a second only while a lockout is running; stops by itself.
    if (_secondsLeft(v) != null) {
      _tick ??= Timer.periodic(const Duration(seconds: 1), (_) {
        if (!mounted) return;
        if (_secondsLeft(ref.read(authViewProvider)) == null) {
          _tick?.cancel();
          _tick = null;
        }
        setState(() {});
      });
    } else {
      _tick?.cancel();
      _tick = null;
    }
  }

  Future<void> _unlock() async {
    if (_busy) return;
    final v = ref.read(authViewProvider);
    if (_secondsLeft(v) != null || _pin.text.isEmpty) return;
    setState(() => _busy = true);
    try {
      final ok = await ref.read(authActionsProvider).verifyPin(_pin.text);
      if (!ok && mounted) {
        _pin.clear();
        _focus.requestFocus();
      }
    } catch (_) {
      _pin.clear();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Fingerprint / face unlock (round 7). A cancel returns to the passcode.
  Future<void> _useBiometric() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final ok = await ref.read(authStateProvider.notifier).unlockWithBiometric();
      if (!ok && mounted) _focus.requestFocus();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _maybeAutoPrompt(AuthView v, bool bioOn) {
    if (_autoPrompted || !bioOn || v.status != AuthStatus.requiresPin) return;
    if (v.needsRecoveryWords || _secondsLeft(v) != null) return;
    _autoPrompted = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _useBiometric();
    });
  }

  void _useRecoveryWords() => GoRouter.of(context).push('/restore');

  Future<void> _confirmForget() async {
    final yes = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Remove drive from this device?'),
        content: const Text(
          'Make sure that you have your 24 recovery words, because you need them to open your files again.\n\n'
          'Keepcrate removes the bot, chat and passcode from this device. Your files stay in Telegram.',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            style: TextButton.styleFrom(foregroundColor: AppTheme.stamp(context)),
            child: const Text('Remove drive from this device'),
          ),
        ],
      ),
    );
    if (yes == true) await ref.read(authActionsProvider).logout();
  }

  @override
  Widget build(BuildContext context) {
    final v = ref.watch(authViewProvider);
    final bioOn = ref.watch(authStateProvider.select((s) => s.biometricEnabled));
    _syncTimer(v);
    _maybeAutoPrompt(v, bioOn);
    final opening = v.status == AuthStatus.initializing || (v.status == AuthStatus.loading && !_busy);

    return Scaffold(
      body: SafeArea(
        child: Column(
          children: [
            const SizedBox(height: 52),
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 420),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Semantics(
                          header: true,
                          child: Text('Keepcrate', style: AppTheme.display(56, color: AppTheme.ink(context))),
                        ),
                        const SizedBox(height: 24),
                        if (opening) _opening() else if (v.needsRecoveryWords) _recoveryOnly() else _unlockForm(v, bioOn),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _opening() {
    return Column(
      children: [
        const SizedBox(height: 24),
        CircularProgressIndicator(color: AppTheme.ink(context)),
        const SizedBox(height: 16),
        Text('Wait…', style: TextStyle(color: AppTheme.muted(context))),
      ],
    );
  }

  /// After too many wrong passcodes only the recovery words unlock.
  Widget _recoveryOnly() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(
          liveRegion: true,
          child: Text(
            'Too many wrong passcodes. To keep your files safe, the passcode no longer unlocks this drive.',
            style: TextStyle(color: AppTheme.stamp(context), fontSize: 15, height: 1.4, fontWeight: FontWeight.w600),
          ),
        ),
        const SizedBox(height: 8),
        Text(
          'Enter your 24 recovery words, then choose a new passcode.',
          style: TextStyle(color: AppTheme.ink(context), fontSize: 15, height: 1.4),
        ),
        const SizedBox(height: 20),
        ElevatedButton(
          style: primaryStyle(context),
          onPressed: _useRecoveryWords,
          child: const Text('Use recovery words'),
        ),
      ],
    );
  }

  Widget _unlockForm(AuthView v, bool bioOn) {
    final secs = _secondsLeft(v);
    final locked = secs != null;
    String? problem;
    if (!locked && v.errorMessage != null) {
      problem = v.errorMessage;
      final left = v.attemptsLeft;
      // The AuthNotifier's message may already count the tries.
      if (left != null && !problem!.contains(' left')) {
        problem = '$problem ${left == 1 ? '1 try left.' : '$left tries left.'}';
      }
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('Enter your passcode', style: Theme.of(context).textTheme.titleLarge),
        const SizedBox(height: 4),
        Text('It unlocks your files on this device.', style: TextStyle(color: AppTheme.muted(context))),
        const SizedBox(height: 20),
        PasscodeField(
          controller: _pin,
          label: 'Passcode',
          autofocus: true,
          enabled: !locked,
          textInputAction: TextInputAction.done,
          onSubmitted: (_) => _unlock(),
          errorText: problem,
        ),
        // The lockout message is announced once; the countdown below it is not
        // a live region, so screen readers aren't told every second.
        Semantics(
          liveRegion: true,
          child: locked
              ? Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: Text(
                    'Too many wrong tries. Keepcrate paused the unlock.',
                    style: TextStyle(color: AppTheme.stamp(context), fontSize: 14, fontWeight: FontWeight.w600),
                  ),
                )
              : const SizedBox.shrink(),
        ),
        if (locked)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text('Try again in ${_mmss(secs)}.', style: TextStyle(color: AppTheme.ink(context), fontSize: 14)),
          ),
        const SizedBox(height: 20),
        ElevatedButton(
          style: primaryStyle(context),
          onPressed: locked ? null : _unlock,
          child: Text(_busy ? 'Wait…' : 'Unlock'),
        ),
        if (bioOn) ...[
          const SizedBox(height: 12),
          OutlinedButton.icon(
            onPressed: (locked || _busy) ? null : _useBiometric,
            icon: const Icon(Icons.fingerprint),
            label: const Text('Use fingerprint'),
          ),
        ],
        if (locked)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              'Unlock is off until the pause ends.',
              style: TextStyle(color: AppTheme.muted(context), fontSize: 13),
            ),
          ),
        const SizedBox(height: 16),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton(onPressed: _useRecoveryWords, child: const Text('Forgot passcode? Use recovery words')),
        ),
        // Destructive, so apart from the recovery link and in stamp red.
        const SizedBox(height: 24),
        const Divider(),
        const SizedBox(height: 8),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton(
            style: TextButton.styleFrom(foregroundColor: AppTheme.stamp(context)),
            onPressed: _confirmForget,
            child: const Text('Remove drive from this device…'),
          ),
        ),
      ],
    );
  }

  static String _mmss(int s) {
    final m = s ~/ 60;
    final r = (s % 60).toString().padLeft(2, '0');
    return '$m:$r';
  }
}
