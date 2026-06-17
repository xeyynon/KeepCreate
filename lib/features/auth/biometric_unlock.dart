import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:local_auth/local_auth.dart';

/// Fingerprint / face unlock (opt-in, round 7, DEC-008).
///
/// SECURITY TRADE-OFF (read before changing):
/// - The passcode wrap needs Argon2id plus the passcode. The biometric wrap
///   needs only a random 32-byte key that sits in secure storage next to it
///   (Android Keystore-encrypted preferences / iOS Keychain, this device
///   only). The fingerprint check itself is a yes/no answer from the OS
///   (local_auth); it is NOT bound to the key in hardware.
/// - So anyone who can read this app's secure storage (a rooted or
///   jailbroken device, or malware with root) can open the drive without the
///   passcode and without a fingerprint. With the passcode wrap alone they
///   would still need to guess the passcode offline.
/// - That is why it is opt-in, needs the passcode to turn on, never works
///   during a lockout or after the 20-wrong-passcode cap, and is turned off
///   on logout, on restore and whenever the passcode wrap changes.
/// - A hardware-bound key (Android BiometricPrompt CryptoObject / iOS
///   Secure Enclave with biometryCurrentSet) would close this gap; it needs
///   native code and is not done.
enum BiometricResult {
  success,

  /// The user closed the prompt, or the system closed it (app in background).
  canceled,

  /// The fingerprint or face did not match.
  failed,

  /// No hardware, nothing enrolled, or the OS locked biometrics out.
  unavailable,
}

abstract class BiometricAuthenticator {
  /// True when this device can check a fingerprint or face now.
  Future<bool> isAvailable();

  /// Shows the system prompt. Never throws.
  Future<BiometricResult> authenticate(String reason);
}

/// The real one, through local_auth 3.0.2.
class LocalAuthAuthenticator implements BiometricAuthenticator {
  LocalAuthAuthenticator([LocalAuthentication? auth]) : _auth = auth ?? LocalAuthentication();
  final LocalAuthentication _auth;

  @override
  Future<bool> isAvailable() async {
    try {
      if (!await _auth.isDeviceSupported()) return false;
      if (!await _auth.canCheckBiometrics) return false;
      return (await _auth.getAvailableBiometrics()).isNotEmpty;
    } catch (e) {
      debugPrint('Biometric check failed: ${e.runtimeType}');
      return false;
    }
  }

  @override
  Future<BiometricResult> authenticate(String reason) async {
    try {
      final ok = await _auth.authenticate(
        localizedReason: reason,
        biometricOnly: true, // no device PIN/pattern fallback
        persistAcrossBackgrounding: true, // "sticky"
      );
      return ok ? BiometricResult.success : BiometricResult.failed;
    } on LocalAuthException catch (e) {
      switch (e.code) {
        case LocalAuthExceptionCode.userCanceled:
        case LocalAuthExceptionCode.systemCanceled:
        case LocalAuthExceptionCode.timeout:
        case LocalAuthExceptionCode.authInProgress:
          return BiometricResult.canceled;
        default:
          debugPrint('Biometric prompt failed: ${e.code.name}');
          return BiometricResult.unavailable;
      }
    } catch (e) {
      debugPrint('Biometric prompt failed: ${e.runtimeType}');
      return BiometricResult.unavailable;
    }
  }
}

/// Overridden in tests with a fake.
final biometricAuthenticatorProvider = Provider<BiometricAuthenticator>((ref) => LocalAuthAuthenticator());
