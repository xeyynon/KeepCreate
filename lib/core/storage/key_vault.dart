import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import '../telegram/drive_errors.dart';

/// Thrown when secure storage refuses a write that must not be lost
/// (the PIN wrap, the attempt counter). Holds no secret.
class VaultWriteException implements Exception {
  VaultWriteException(this.what);
  final String what;
  @override
  String toString() => 'VaultWriteException: could not save $what';
}

/// Everything the app keeps on this device, in the platform's secure storage.
///
/// All access goes through [read], [write] and [delete], so tests can swap in
/// [MemoryKeyVault]. Plain settings swallow storage errors (a desktop without
/// a keychain should still start); key material uses [writeStrict], which
/// throws so a failed save is never mistaken for a saved one.
class KeyVault {
  static const _storage = FlutterSecureStorage(
    aOptions: AndroidOptions(encryptedSharedPreferences: true),
    // this_device: never synced to iCloud Keychain or restored onto another
    // phone (security review S5). The plugin's reads ignore accessibility, so
    // items saved earlier under first_unlock are still found; the next write
    // of each item stores it with the new setting (migrates it).
    iOptions: IOSOptions(accessibility: KeychainAccessibility.first_unlock_this_device),
  );

  static const _botTokenKey = 'tg_bot_token';
  static const _chatIdKey = 'tg_chat_id';

  /// Old app (B-04): SHA-256(PIN) in hex, which IS the old AES key. Only read
  /// to recognise an old install and deleted after the upgrade.
  static const _legacyPinHashKey = 'app_pin_hash';
  static const _legacyHasPinKey = 'app_has_pin';

  static const _pinWrapKey = 'kc_pin_wrap_v1';
  static const _driveKeyIdKey = 'kc_drive_key_id';
  static const _attemptsKey = 'kc_pin_attempts';
  static const _recoveryNotSavedKey = 'kc_recovery_not_saved';
  static const _indexMsgKey = 'index_message_id';
  static const _indexFileKey = 'index_file_id';
  static const _themeKey = 'theme_mode';
  static const _pointerPrefix = 'kc_index_ptr:';
  static const _pointerChatsKey = 'kc_index_ptr_chats';
  static const _pointerLastKey = 'kc_index_ptr_last';
  static const _legacyCleanupKey = 'kc_legacy_cleanup_pending';

  // A7 setup resume. Own keys, NOT the credential keys: credentials are
  // saved only after every setup check passes (B-29).
  static const _setupProgressKey = 'kc_setup_progress';

  // Biometric unlock (round 7): a random key and the drive keys wrapped
  // under it. See biometric_unlock.dart for the security trade-off.
  static const _bioKeyKey = 'kc_bio_key';
  static const _bioWrapKey = 'kc_bio_wrap';
  static const _setupTokenKey = 'kc_setup_token';

  // ---- storage seam -------------------------------------------------------

  Future<String?> read(String key) => _storage.read(key: key);
  Future<void> write(String key, String value) => _storage.write(key: key, value: value);
  Future<void> delete(String key) => _storage.delete(key: key);

  Future<String?> _readSafe(String key) async {
    try {
      return await read(key);
    } catch (e) {
      debugPrint('KeyVault: read failed (${e.runtimeType})');
      return null;
    }
  }

  Future<void> _writeSafe(String key, String value) async {
    try {
      await write(key, value);
    } catch (e) {
      debugPrint('KeyVault: write failed (${e.runtimeType})');
    }
  }

  /// Writes and reads back; throws [VaultWriteException] if either fails.
  Future<void> writeStrict(String key, String value, String what) async {
    try {
      await write(key, value);
      if (await read(key) != value) throw VaultWriteException(what);
    } on VaultWriteException {
      rethrow;
    } catch (_) {
      throw VaultWriteException(what);
    }
  }

  Future<void> _deleteSafe(String key) async {
    try {
      await delete(key);
    } catch (e) {
      debugPrint('KeyVault: delete failed (${e.runtimeType})');
    }
  }

  // ---- bot credentials ----------------------------------------------------

  Future<void> saveCredentials({required String botToken, required String chatId}) async {
    await writeStrict(_botTokenKey, botToken, 'the bot token');
    await writeStrict(_chatIdKey, chatId, 'the chat id');
  }

  Future<Map<String, String>?> getCredentials() async {
    final token = await _readSafe(_botTokenKey);
    final chat = await _readSafe(_chatIdKey);
    if (token == null || chat == null) return null;
    return {'botToken': token, 'chatId': chat};
  }

  // ---- PIN wrap (key_ring.dart) --------------------------------------------

  Future<String?> getPinWrap() => _readSafe(_pinWrapKey);
  /// A new passcode wrap always turns biometric unlock off first (round 7).
  Future<void> savePinWrap(String wrapJson) async {
    await clearBiometric();
    await writeStrict(_pinWrapKey, wrapJson, 'the key wrap');
  }

  // ---- biometric unlock (round 7) ------------------------------------------

  Future<String?> getBioKey() => _readSafe(_bioKeyKey);
  Future<String?> getBioWrap() => _readSafe(_bioWrapKey);
  Future<bool> hasBiometric() async => (await getBioWrap()) != null && (await getBioKey()) != null;

  /// Wrap first, key last: a half-written pair reads as "off".
  Future<void> saveBiometric({required String keyB64, required String wrapJson}) async {
    try {
      await writeStrict(_bioWrapKey, wrapJson, 'the fingerprint wrap');
      await writeStrict(_bioKeyKey, keyB64, 'the fingerprint key');
    } catch (_) {
      await clearBiometric();
      rethrow;
    }
  }

  /// Key first, so a failure part-way leaves nothing usable.
  Future<void> clearBiometric() async {
    await _deleteSafe(_bioKeyKey);
    await _deleteSafe(_bioWrapKey);
  }

  /// True when this device holds a PIN-wrapped master key.
  Future<bool> hasPin() async => (await getPinWrap()) != null;

  /// Hex key id of the drive's master key (FORMAT.md "Key id"). Not secret.
  Future<String?> getDriveKeyId() => _readSafe(_driveKeyIdKey);
  Future<void> saveDriveKeyId(String hex) => writeStrict(_driveKeyIdKey, hex, 'the key id');

  // ---- PIN attempt limit ---------------------------------------------------

  /// Raw JSON of the attempt counter, or null when there is none.
  /// THROWS when storage can't be read: the caller must fail closed.
  Future<String?> getAttempts() => read(_attemptsKey);
  Future<void> saveAttempts(String json) => writeStrict(_attemptsKey, json, 'the attempt counter');
  Future<void> clearAttempts() => _deleteSafe(_attemptsKey);

  // ---- recovery reminder ---------------------------------------------------

  Future<bool> getRecoveryNotSaved() async => (await _readSafe(_recoveryNotSavedKey)) == 'true';
  Future<void> setRecoveryNotSaved(bool value) async {
    if (value) {
      await _writeSafe(_recoveryNotSavedKey, 'true');
    } else {
      await _deleteSafe(_recoveryNotSavedKey);
    }
  }

  // ---- legacy (old app) ----------------------------------------------------

  /// The old app's stored SHA-256(PIN) hex (B-04), or null.
  Future<String?> getLegacyPinHash() async {
    if ((await _readSafe(_legacyHasPinKey)) != 'true') return null;
    return _readSafe(_legacyPinHashKey);
  }

  /// Removes the old plaintext PIN hash (= old AES key). Throws if it can't.
  Future<void> deleteLegacyPinHash() async {
    try {
      await delete(_legacyPinHashKey);
      await delete(_legacyHasPinKey);
      if (await read(_legacyPinHashKey) != null) throw VaultWriteException('the old passcode removal');
    } on VaultWriteException {
      rethrow;
    } catch (_) {
      throw VaultWriteException('the old passcode removal');
    }
  }

  /// A failed old-hash removal is recorded so the next unlock retries it.
  Future<bool> getLegacyCleanupPending() async => (await _readSafe(_legacyCleanupKey)) == 'true';
  Future<void> setLegacyCleanupPending(bool value) async {
    if (value) {
      await _writeSafe(_legacyCleanupKey, 'true');
    } else {
      await _deleteSafe(_legacyCleanupKey);
    }
  }

  // ---- setup resume (A7) ----------------------------------------------------

  Future<String?> getSetupProgressJson() => _readSafe(_setupProgressKey);
  Future<String?> getSetupToken() => _readSafe(_setupTokenKey);

  Future<void> saveSetupProgressJson(String json, {String? token}) async {
    await _writeSafe(_setupProgressKey, json);
    if (token != null) await _writeSafe(_setupTokenKey, token);
  }

  Future<void> clearSetupProgress() async {
    await _deleteSafe(_setupTokenKey);
    await _deleteSafe(_setupProgressKey);
  }

  // ---- settings ------------------------------------------------------------

  Future<void> saveThemeMode(String mode) => _writeSafe(_themeKey, mode);
  Future<String> getThemeMode() async => (await _readSafe(_themeKey)) ?? 'kraft';

  // ---- file-list pointers (not secret), one per chat -----------------------

  /// The old single pointer (saved before chat ids were recorded).
  Future<IndexPointer?> _legacyPointer() async {
    final m = await _readSafe(_indexMsgKey);
    final f = await _readSafe(_indexFileKey);
    final id = m == null ? null : int.tryParse(m);
    if (id == null || f == null) return null;
    return IndexPointer(messageId: id, fileId: f);
  }

  static String _pointerJson(IndexPointer p, String chatId) => jsonEncode({
        'm': p.messageId,
        'f': p.fileId,
        'c': chatId,
        'fmt': p.format,
        'k': p.keyIdHex,
        'lv': p.listVersion,
      });

  static IndexPointer? _parsePointer(String? json) {
    if (json == null) return null;
    try {
      final j = jsonDecode(json) as Map<String, dynamic>;
      return IndexPointer(
        messageId: j['m'] as int,
        fileId: j['f'] as String,
        chatId: j['c'] as String?,
        format: (j['fmt'] as int?) ?? 1,
        keyIdHex: j['k'] as String?,
        listVersion: (j['lv'] as int?) ?? 0,
      );
    } catch (e) {
      debugPrint('KeyVault: pointer unreadable (${e.runtimeType})');
      return null;
    }
  }

  Future<List<String>> _pointerChats() async {
    try {
      final raw = await _readSafe(_pointerChatsKey);
      return raw == null ? <String>[] : (jsonDecode(raw) as List).cast<String>();
    } catch (_) {
      return <String>[];
    }
  }

  /// The pointer for [chatId]. Migrates the old single pointer: it is
  /// attached to the saved chat id on first load, then the old keys go.
  Future<IndexPointer?> getIndexPointerFor(String chatId) async {
    final p = _parsePointer(await _readSafe('$_pointerPrefix$chatId'));
    if (p != null) return p;
    final old = await _legacyPointer();
    if (old == null) return null;
    final saved = (await getCredentials())?['chatId'];
    if (saved == null || saved != chatId) return null;
    final migrated = IndexPointer(messageId: old.messageId, fileId: old.fileId, chatId: chatId);
    await saveIndexPointer(migrated);
    await _deleteSafe(_indexMsgKey);
    await _deleteSafe(_indexFileKey);
    return migrated;
  }

  /// The pointer of the chat saved most recently (or the saved chat's).
  Future<IndexPointer?> getIndexPointer() async {
    final last = await _readSafe(_pointerLastKey) ?? (await getCredentials())?['chatId'];
    if (last == null) return null;
    return getIndexPointerFor(last);
  }

  /// Forgets the pointer for [chatId] (and the old single pointer if it
  /// belongs to that chat). Only called after the recovery words have
  /// opened that drive (N4).
  Future<void> clearIndexPointerFor(String chatId) async {
    await _deleteSafe('$_pointerPrefix$chatId');
    final chats = await _pointerChats();
    if (chats.contains(chatId)) {
      await _writeSafe(_pointerChatsKey, jsonEncode([...chats.where((c) => c != chatId)]));
    }
    if (await _readSafe(_pointerLastKey) == chatId) await _deleteSafe(_pointerLastKey);
    if ((await getCredentials())?['chatId'] == chatId) {
      await _deleteSafe(_indexMsgKey);
      await _deleteSafe(_indexFileKey);
    }
  }

  /// Saves [p] under its chat; without a chat id, under the saved chat.
  /// Not saved (logged) when no chat is known.
  Future<void> saveIndexPointer(IndexPointer p) async {
    final chatId = p.chatId ?? (await getCredentials())?['chatId'];
    if (chatId == null) {
      debugPrint('KeyVault: pointer without a chat id not saved');
      return;
    }
    await _writeSafe('$_pointerPrefix$chatId', _pointerJson(p, chatId));
    final chats = await _pointerChats();
    if (!chats.contains(chatId)) await _writeSafe(_pointerChatsKey, jsonEncode([...chats, chatId]));
    await _writeSafe(_pointerLastKey, chatId);
  }

  /// Forgets this device's keys and bot credentials. Files stay in Telegram.
  /// The key material goes first so a later failure can't leave it behind.
  /// The per-chat file-list pointers are KEPT on purpose: they hold only
  /// message/file ids, the format and the key id (no secret), and they stop a
  /// re-setup on this device from accepting an older or downgraded list (S1).
  Future<void> clearAll() async {
    for (final k in [
      _bioKeyKey,
      _bioWrapKey,
      _pinWrapKey,
      _legacyPinHashKey,
      _legacyHasPinKey,
      _driveKeyIdKey,
      _attemptsKey,
      _recoveryNotSavedKey,
      _botTokenKey,
      _chatIdKey,
      _indexMsgKey,
      _indexFileKey,
      _themeKey,
      _legacyCleanupKey,
      _setupTokenKey,
      _setupProgressKey,
    ]) {
      await _deleteSafe(k);
    }
  }
}

/// In-memory vault for tests (and a fallback where no keychain exists).
class MemoryKeyVault extends KeyVault {
  final Map<String, String> values = {};

  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async => values[key] = value;
  @override
  Future<void> delete(String key) async => values.remove(key);
}

/// Persists the file-list location in [KeyVault].
class VaultIndexPointerStore extends IndexPointerStore {
  VaultIndexPointerStore(this._vault);
  final KeyVault _vault;
  @override
  Future<IndexPointer?> load() => _vault.getIndexPointer();
  @override
  Future<IndexPointer?> loadFor(String chatId) => _vault.getIndexPointerFor(chatId);
  @override
  Future<void> save(IndexPointer pointer) => _vault.saveIndexPointer(pointer);

  @override
  Future<void> clearFor(String chatId) => _vault.clearIndexPointerFor(chatId);
}
