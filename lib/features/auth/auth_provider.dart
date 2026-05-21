import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/providers.dart';
import '../../core/crypto/crypto_service.dart';

enum AuthStatus {
  initializing,
  unauthenticated,
  requiresPin,
  authenticated,
  loading,
  error,
}

class AuthState {
  final AuthStatus status;
  final String? errorMessage;

  AuthState({
    required this.status,
    this.errorMessage,
  });

  AuthState copyWith({
    AuthStatus? status,
    String? errorMessage,
  }) {
    return AuthState(
      status: status ?? this.status,
      errorMessage: errorMessage ?? this.errorMessage,
    );
  }
}

class AuthNotifier extends StateNotifier<AuthState> {
  final Ref _ref;

  AuthNotifier(this._ref) : super(AuthState(status: AuthStatus.initializing)) {
    _init();
  }

  Future<void> _init() async {
    final vault = _ref.read(keyVaultProvider);
    final hasPinSetup = await vault.hasPin();
    final creds = await vault.getCredentials();

    if (hasPinSetup && creds != null) {
      state = AuthState(status: AuthStatus.requiresPin);
    } else {
      state = AuthState(status: AuthStatus.unauthenticated);
    }
  }

  Future<bool> setupCredentials({
    required String botToken,
    required String chatId,
    required String pin,
  }) async {
    state = state.copyWith(status: AuthStatus.loading);
    try {
      final client = _ref.read(telegramClientProvider);
      await client.initialize(botToken, chatId);

      // Verify connection to Telegram
      final success = await client.testConnection();
      if (!success) {
        state = state.copyWith(
          status: AuthStatus.unauthenticated,
          errorMessage: 'Failed to connect to Telegram. Verify Bot Token and Chat ID.',
        );
        return false;
      }

      // Save credentials & PIN securely
      final vault = _ref.read(keyVaultProvider);
      await vault.saveCredentials(botToken: botToken, chatId: chatId);
      await vault.savePin(pin);

      // Derive key and set in TelegramClient
      final derivedKey = CryptoService.deriveKey(pin);
      client.setEncryptionKey(derivedKey.base64);

      // Start local stream proxy
      await _ref.read(localStreamProxyProvider).start();

      state = AuthState(status: AuthStatus.authenticated);
      return true;
    } catch (e) {
      state = state.copyWith(
        status: AuthStatus.unauthenticated,
        errorMessage: 'Error setup: $e',
      );
      return false;
    }
  }

  Future<bool> verifyPin(String pin) async {
    state = state.copyWith(status: AuthStatus.loading);
    try {
      final vault = _ref.read(keyVaultProvider);
      final isValid = await vault.verifyPin(pin);

      if (isValid) {
        final creds = await vault.getCredentials();
        if (creds != null) {
          final client = _ref.read(telegramClientProvider);
          await client.initialize(creds['botToken']!, creds['chatId']!);

          // Derive key from PIN and set in TelegramClient
          final derivedKey = CryptoService.deriveKey(pin);
          client.setEncryptionKey(derivedKey.base64);

          // Start local stream proxy
          await _ref.read(localStreamProxyProvider).start();

          state = AuthState(status: AuthStatus.authenticated);
          return true;
        } else {
          state = state.copyWith(
            status: AuthStatus.unauthenticated,
            errorMessage: 'Missing credentials. Please log in again.',
          );
          return false;
        }
      } else {
        state = state.copyWith(
          status: AuthStatus.requiresPin,
          errorMessage: 'Incorrect PIN. Try again.',
        );
        return false;
      }
    } catch (e) {
      state = state.copyWith(
        status: AuthStatus.requiresPin,
        errorMessage: 'Verification error: $e',
      );
      return false;
    }
  }

  Future<void> lock() async {
    try {
      // Stop local proxy
      await _ref.read(localStreamProxyProvider).stop();
      state = AuthState(status: AuthStatus.requiresPin);
    } catch (e) {
      print('Failed to lock app: $e');
    }
  }

  Future<void> logout() async {
    state = state.copyWith(status: AuthStatus.loading);
    try {
      // Stop local proxy
      await _ref.read(localStreamProxyProvider).stop();

      // Clear secure vault
      await _ref.read(keyVaultProvider).clearAll();

      // Clear metadata cache
      await _ref.read(metadataCacheProvider).clearCache();

      state = AuthState(status: AuthStatus.unauthenticated);
    } catch (e) {
      state = state.copyWith(
        status: AuthStatus.authenticated,
        errorMessage: 'Failed to logout: $e',
      );
    }
  }
}

final authStateProvider = StateNotifierProvider<AuthNotifier, AuthState>((ref) {
  return AuthNotifier(ref);
});
