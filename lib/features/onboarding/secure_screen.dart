import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// Android FLAG_SECURE while recovery words are on screen: no screenshots,
/// screen recording or recent-apps preview. MainActivity.kt handles the
/// channel. Other platforms: no-op (iOS has no equivalent flag here).
class SecureScreen {
  SecureScreen._();
  static const _channel = MethodChannel('keepcrate/secure');
  static int _holders = 0;

  /// Calls sent, for tests.
  @visibleForTesting
  static final List<String> log = [];

  static bool get _supported => !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  static Future<void> _send(String method) async {
    log.add(method);
    if (!_supported) return;
    try {
      await _channel.invokeMethod<void>(method);
    } on MissingPluginException {
      // Not running inside the Android app (tests, other embedders).
    } on PlatformException {
      // Best effort; the screen still works.
    }
  }

  static void acquire() {
    if (_holders++ == 0) _send('on');
  }

  static void release() {
    if (_holders == 0) return;
    if (--_holders == 0) _send('off');
  }
}

/// Keeps [SecureScreen] on while this widget is in the tree.
class SecureWhileVisible extends StatefulWidget {
  const SecureWhileVisible({super.key, required this.child});
  final Widget child;

  @override
  State<SecureWhileVisible> createState() => _SecureWhileVisibleState();
}

class _SecureWhileVisibleState extends State<SecureWhileVisible> {
  @override
  void initState() {
    super.initState();
    SecureScreen.acquire();
  }

  @override
  void dispose() {
    SecureScreen.release();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
