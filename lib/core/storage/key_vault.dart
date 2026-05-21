import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

class KeyVault {
  static const _storage = FlutterSecureStorage(
    aOptions: AndroidOptions(encryptedSharedPreferences: true),
    iOptions: IOSOptions(accessibility: KeychainAccessibility.first_unlock),
  );

  static const _botTokenKey = 'tg_bot_token';
  static const _chatIdKey = 'tg_chat_id';
  static const _pinHashKey = 'app_pin_hash';
  static const _hasPinKey = 'app_has_pin';

  Future<void> saveCredentials({
    required String botToken,
    required String chatId,
  }) async {
    try {
      await _storage.write(key: _botTokenKey, value: botToken);
      await _storage.write(key: _chatIdKey, value: chatId);
    } catch (e) {
      // Handle fallback or print error for unsupported desktop testing platforms
      print('KeyVault Error: $e');
    }
  }

  Future<Map<String, String>?> getCredentials() async {
    try {
      final token = await _storage.read(key: _botTokenKey);
      final chat = await _storage.read(key: _chatIdKey);
      if (token == null || chat == null) return null;
      return {
        'botToken': token,
        'chatId': chat,
      };
    } catch (e) {
      print('KeyVault Error: $e');
      return null;
    }
  }

  Future<void> savePin(String pin) async {
    try {
      final hash = _hashPin(pin);
      await _storage.write(key: _pinHashKey, value: hash);
      await _storage.write(key: _hasPinKey, value: 'true');
    } catch (e) {
      print('KeyVault Error: $e');
    }
  }

  Future<bool> verifyPin(String pin) async {
    try {
      final storedHash = await _storage.read(key: _pinHashKey);
      if (storedHash == null) return false;
      return storedHash == _hashPin(pin);
    } catch (e) {
      print('KeyVault Error: $e');
      return false;
    }
  }

  Future<bool> hasPin() async {
    try {
      final hasPin = await _storage.read(key: _hasPinKey);
      return hasPin == 'true';
    } catch (e) {
      print('KeyVault Error: $e');
      return false;
    }
  }

  Future<void> saveThemeMode(String mode) async {
    try {
      await _storage.write(key: 'theme_mode', value: mode);
    } catch (e) {
      print('KeyVault Error: $e');
    }
  }

  Future<String> getThemeMode() async {
    try {
      return await _storage.read(key: 'theme_mode') ?? 'dark';
    } catch (e) {
      print('KeyVault Error: $e');
      return 'dark';
    }
  }

  Future<void> clearAll() async {
    try {
      await _storage.delete(key: _botTokenKey);
      await _storage.delete(key: _chatIdKey);
      await _storage.delete(key: _pinHashKey);
      await _storage.delete(key: _hasPinKey);
      await _storage.delete(key: 'theme_mode');
    } catch (e) {
      print('KeyVault Error: $e');
    }
  }

  String _hashPin(String pin) {
    final bytes = utf8.encode(pin);
    return sha256.convert(bytes).toString();
  }
}
