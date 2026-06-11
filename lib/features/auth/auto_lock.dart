import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'auth_provider.dart';

/// Locks the drive when the app leaves the screen (security review S3):
/// after [grace] in the background (paused or hidden), and at once when the
/// app is detached. Coming back within [grace] keeps the drive open.
///
/// A backgrounded app's timers may not run, so there is a timer AND a check on
/// resume. On resume it locks if EITHER the monotonic time away OR the
/// wall-clock gap reaches [grace] (N2): a Stopwatch may not count time while
/// the phone sleeps, and the wall clock can be changed; with both, a wrong
/// clock can only lock early, never keep the drive open.
class AutoLock extends ConsumerStatefulWidget {
  const AutoLock({
    super.key,
    required this.child,
    this.grace = const Duration(seconds: 60),
    this.elapsed,
    this.wallClock,
  });

  final Widget child;
  final Duration grace;

  /// Monotonic time source (tests); defaults to a running [Stopwatch].
  final Duration Function()? elapsed;

  /// Wall clock (tests); defaults to [DateTime.now].
  final DateTime Function()? wallClock;

  @override
  ConsumerState<AutoLock> createState() => _AutoLockState();
}

class _AutoLockState extends ConsumerState<AutoLock> with WidgetsBindingObserver {
  late final Duration Function() _elapsed;
  Timer? _timer;
  Duration? _leftAt;
  DateTime? _leftAtWall;

  DateTime _wall() => (widget.wallClock ?? DateTime.now)();

  @override
  void initState() {
    super.initState();
    if (widget.elapsed != null) {
      _elapsed = widget.elapsed!;
    } else {
      final sw = Stopwatch()..start();
      _elapsed = () => sw.elapsed;
    }
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    super.dispose();
  }

  void _lock() {
    _timer?.cancel();
    _timer = null;
    _leftAt = null;
    _leftAtWall = null;
    final status = ref.read(authStateProvider).status;
    if (status == AuthStatus.authenticated) {
      ref.read(authStateProvider.notifier).lock();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState s) {
    switch (s) {
      case AppLifecycleState.paused:
      case AppLifecycleState.hidden:
        if (_leftAt == null) {
          _leftAt = _elapsed();
          _leftAtWall = _wall();
          _timer?.cancel();
          _timer = Timer(widget.grace, _lock);
        }
      case AppLifecycleState.detached:
        _lock();
      case AppLifecycleState.resumed:
        final left = _leftAt;
        final leftWall = _leftAtWall;
        _timer?.cancel();
        _timer = null;
        _leftAt = null;
        _leftAtWall = null;
        if (left == null) break;
        final mono = _elapsed() - left;
        final wall = leftWall == null ? Duration.zero : _wall().difference(leftWall);
        if (mono >= widget.grace || wall >= widget.grace) _lock();
      case AppLifecycleState.inactive:
        break;
    }
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
