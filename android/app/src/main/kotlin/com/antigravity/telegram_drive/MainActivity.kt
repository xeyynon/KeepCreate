package com.antigravity.telegram_drive

import android.Manifest
import android.app.NotificationManager
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.PowerManager
import android.provider.Settings
import android.view.WindowManager
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterFragmentActivity() {
    private companion object {
        const val NOTIFICATION_REQUEST = 4711
        const val PREFS = "keepcrate_device"
        const val ASKED_NOTIFICATIONS = "asked_notifications"
    }

    /// The Dart call waiting for the notification permission answer (one at a time).
    private var pendingNotificationResult: MethodChannel.Result? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // Blocks screenshots, screen recording and the recent-apps preview while
        // the recovery words are on screen (Dart: lib/features/onboarding/secure_screen.dart).
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "keepcrate/secure")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "on" -> {
                        runOnUiThread { window.addFlags(WindowManager.LayoutParams.FLAG_SECURE) }
                        result.success(null)
                    }
                    "off" -> {
                        runOnUiThread { window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE) }
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }

        // Settings > Device setup (MD/onboarding_automation.md A8). Dart:
        // lib/core/device/device_setup.dart. Statuses: "granted", "denied",
        // "notAsked". Never asks on its own: only when the user taps a button.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "keepcrate/device")
            .setMethodCallHandler { call, result ->
                try {
                    when (call.method) {
                        "notificationsStatus" -> result.success(notificationsStatus())
                        "requestNotifications" -> requestNotifications(result)
                        "openNotificationSettings" -> result.success(openNotificationSettings())
                        "batteryStatus" -> result.success(batteryStatus())
                        "openBatterySettings" -> result.success(openBatterySettings())
                        else -> result.notImplemented()
                    }
                } catch (e: Exception) {
                    result.error("device", e.javaClass.simpleName, null)
                }
            }
    }

    private fun askedNotificationsBefore(): Boolean =
        getSharedPreferences(PREFS, Context.MODE_PRIVATE).getBoolean(ASKED_NOTIFICATIONS, false)

    private fun notificationsStatus(): String {
        val manager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (manager.areNotificationsEnabled()) return "granted"
        // Android 13+ has a runtime permission. Android cannot tell "never asked"
        // from "denied", so Keepcrate keeps its own flag.
        if (Build.VERSION.SDK_INT >= 33 &&
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED &&
            !askedNotificationsBefore()
        ) {
            return "notAsked"
        }
        return "denied"
    }

    private fun requestNotifications(result: MethodChannel.Result) {
        if (notificationsStatus() == "granted") {
            result.success("granted")
            return
        }
        // Below Android 13, or when the system will not show the dialog again
        // (denied before and no rationale), the only way is the settings screen.
        val canAsk = Build.VERSION.SDK_INT >= 33 &&
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED &&
            (!askedNotificationsBefore() || shouldShowRequestPermissionRationale(Manifest.permission.POST_NOTIFICATIONS))
        if (!canAsk) {
            openNotificationSettings()
            result.success(notificationsStatus())
            return
        }
        if (pendingNotificationResult != null) {
            result.error("busy", "A permission request is already open.", null)
            return
        }
        pendingNotificationResult = result
        getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().putBoolean(ASKED_NOTIFICATIONS, true).apply()
        requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), NOTIFICATION_REQUEST)
    }

    @Suppress("DEPRECATION")
    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == NOTIFICATION_REQUEST) {
            val pending = pendingNotificationResult
            pendingNotificationResult = null
            pending?.success(notificationsStatus())
        }
    }

    /// Returns which screen opened: "notifications", "appDetails" or "none".
    private fun openNotificationSettings(): String {
        if (Build.VERSION.SDK_INT >= 26) {
            val intent = Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                .putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
            if (tryStart(intent)) return "notifications"
        }
        return openAppDetails()
    }

    private fun batteryStatus(): String {
        val power = getSystemService(Context.POWER_SERVICE) as PowerManager
        return if (power.isIgnoringBatteryOptimizations(packageName)) "granted" else "denied"
    }

    /// Opens the system list of battery-optimised apps. Play policy: not the
    /// direct-exemption intent (REQUEST_IGNORE_BATTERY_OPTIMIZATIONS).
    /// Returns "battery", "appDetails" or "none".
    private fun openBatterySettings(): String {
        val intent = Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS)
        // Guarded by the start itself, not resolveActivity: without a <queries>
        // entry, resolveActivity can return null on Android 11+ even when the
        // screen exists. If the screen is missing, open the app details.
        if (tryStart(intent)) return "battery"
        return openAppDetails()
    }

    private fun openAppDetails(): String {
        val intent = Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", packageName, null))
        return if (tryStart(intent)) "appDetails" else "none"
    }

    private fun tryStart(intent: Intent): Boolean = try {
        startActivity(intent)
        true
    } catch (e: ActivityNotFoundException) {
        false
    } catch (e: SecurityException) {
        false
    }
}
