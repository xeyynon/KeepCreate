import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Settings > Device setup (MD/onboarding_automation.md A8, MD/onboarding.md
/// "Permissions"). Each item has a live status and one button. Nothing here
/// blocks the app or asks on its own: only a tap asks.
enum DeviceItemStatus {
  /// Allowed.
  on,

  /// Not allowed, and the user already answered (or turned it off in Android).
  off,

  /// Android 13+ notification permission that Keepcrate never asked for.
  notAsked,

  /// This platform has no such setting (or the check failed).
  notApplicable,
}

/// What Settings needs from the platform. Fake it in tests.
abstract class DeviceSetup {
  Future<DeviceItemStatus> notificationsStatus();

  /// Shows Android's permission dialog when it can, else opens the app's
  /// notification settings. Returns the status right after.
  Future<DeviceItemStatus> requestNotifications();

  Future<void> openNotificationSettings();

  /// [DeviceItemStatus.on] when Android does not limit Keepcrate's battery use.
  Future<DeviceItemStatus> batteryStatus();

  /// Opens Android's battery optimisation list (never the direct-exemption
  /// dialog: Play policy). Falls back to the app details screen.
  Future<void> openBatterySettings();
}

/// Desktop and iOS: nothing to set.
class NoDeviceSetup implements DeviceSetup {
  const NoDeviceSetup();
  @override
  Future<DeviceItemStatus> notificationsStatus() async => DeviceItemStatus.notApplicable;
  @override
  Future<DeviceItemStatus> requestNotifications() async => DeviceItemStatus.notApplicable;
  @override
  Future<void> openNotificationSettings() async {}
  @override
  Future<DeviceItemStatus> batteryStatus() async => DeviceItemStatus.notApplicable;
  @override
  Future<void> openBatterySettings() async {}
}

/// Android, through the "keepcrate/device" channel in MainActivity.kt.
class ChannelDeviceSetup implements DeviceSetup {
  ChannelDeviceSetup([MethodChannel? channel]) : _channel = channel ?? const MethodChannel('keepcrate/device');
  final MethodChannel _channel;

  /// Maps the channel's words. Anything unknown is "not applicable", so a
  /// broken check never shows a wrong "On" or "Off".
  @visibleForTesting
  static DeviceItemStatus parse(Object? value) {
    switch (value) {
      case 'granted':
        return DeviceItemStatus.on;
      case 'denied':
        return DeviceItemStatus.off;
      case 'notAsked':
        return DeviceItemStatus.notAsked;
      default:
        return DeviceItemStatus.notApplicable;
    }
  }

  Future<DeviceItemStatus> _status(String method) async {
    try {
      return parse(await _channel.invokeMethod<String>(method));
    } on MissingPluginException {
      return DeviceItemStatus.notApplicable;
    } on PlatformException catch (e) {
      debugPrint('Device setup $method failed: ${e.code}');
      return DeviceItemStatus.notApplicable;
    }
  }

  Future<void> _open(String method) async {
    try {
      await _channel.invokeMethod<String>(method);
    } on MissingPluginException {
      // Nothing to open on this build.
    } on PlatformException catch (e) {
      debugPrint('Device setup $method failed: ${e.code}');
    }
  }

  @override
  Future<DeviceItemStatus> notificationsStatus() => _status('notificationsStatus');
  @override
  Future<DeviceItemStatus> requestNotifications() => _status('requestNotifications');
  @override
  Future<void> openNotificationSettings() => _open('openNotificationSettings');
  @override
  Future<DeviceItemStatus> batteryStatus() => _status('batteryStatus');
  @override
  Future<void> openBatterySettings() => _open('openBatterySettings');
}

/// Picks the channel on Android and the no-op elsewhere. [isAndroid] is for
/// tests (flutter_test reports Android as the target platform, so the real
/// check is dart:io's, which is the host OS there).
DeviceSetup deviceSetupFor({bool? isAndroid}) =>
    (isAndroid ?? (!kIsWeb && Platform.isAndroid)) ? ChannelDeviceSetup() : const NoDeviceSetup();

final deviceSetupProvider = Provider<DeviceSetup>((ref) => deviceSetupFor());
