// S2: move every old v1 (AES-CTR, PIN-derived key) file to KCRT v2.
//
// Order per file, chosen so the app can die at ANY step without losing the
// file (MD/work_plan_v2.md "Round 4"):
//   1. download + decrypt the v1 copy            (nothing changed yet)
//   2. upload a v2 copy                          (v2 parts are orphans until 4)
//   3. download the v2 copy, compare SHA-256     (mismatch: v2 parts removed)
//   4. one verified list save swapping the entry (the v2 copy is now listed)
//   5. only then delete the old v1 messages      (best effort; orphans if not)
// Re-running skips entries that are already v2, so it is resumable.
import 'package:crypto/crypto.dart' as hash;
import 'package:flutter/foundation.dart';

import '../models.dart';
import 'drive_tools_api.dart';

/// The storage steps the migration needs (BotTelegramClient provides them).
abstract class MigrationHost {
  /// The current list (throws DriveReadException when it can't be read).
  Future<List<TgFile>> readList();

  /// Every plaintext byte of [file] (v1 or v2).
  Future<Uint8List> readAll(TgFile file);

  /// Uploads [plain] as v2 parts with [like]'s id, name, folder, type and
  /// date. Saves no list.
  Future<TgFile> uploadV2(Uint8List plain, TgFile like);

  /// One verified list save replacing the v1 entry [oldId] by [replacement].
  /// Returns false (and saves nothing) when that v1 entry is no longer in
  /// the list (deleted or already migrated meanwhile).
  Future<bool> swapEntry(String oldId, TgFile replacement);

  /// Best-effort delete; returns how many could NOT be deleted.
  Future<int> deleteMessages(List<int> messageIds);
}

Future<MigrationReport> runMigration(
  MigrationHost host, {
  void Function(ToolProgress p)? onProgress,
  ToolCancel? cancel,
}) async {
  final legacy = (await host.readList()).where((f) => !f.isV2).toList();
  var migrated = 0;
  var oldLeft = 0;
  final failed = <String>[];

  for (var i = 0; i < legacy.length; i++) {
    final old = legacy[i];
    onProgress?.call(ToolProgress(done: i, total: legacy.length, currentName: old.name));
    if (cancel?.isCancelled ?? false) {
      return MigrationReport(migrated: migrated, failed: failed, oldMessagesLeft: oldLeft, cancelled: true);
    }

    // Steps 1-3. A failure here changes nothing the user sees.
    TgFile? fresh;
    try {
      final plain = await host.readAll(old);
      if (plain.length != old.size) throw StateError('v1 copy has ${plain.length} of ${old.size} bytes');
      final want = hash.sha256.convert(plain);
      fresh = await host.uploadV2(plain, old);
      final back = await host.readAll(fresh);
      if (hash.sha256.convert(back) != want) throw StateError('v2 copy does not match');
    } catch (e) {
      debugPrint('migrate: ${old.name} stays in the old format (${e.runtimeType})');
      failed.add(old.name);
      // The new parts are in no list (no save was attempted): remove them.
      if (fresh != null) await host.deleteMessages(fresh.chunkMessageIds);
      continue;
    }

    // Step 4. If this fails the new parts are left alone (a save may have
    // got as far as Telegram), and the v1 copy stays listed.
    final bool swapped;
    try {
      swapped = await host.swapEntry(old.id, fresh);
    } catch (e) {
      debugPrint('migrate: list save failed for ${old.name} (${e.runtimeType})');
      failed.add(old.name);
      continue;
    }
    if (!swapped) {
      // Deleted or migrated meanwhile; our copy was never listed.
      await host.deleteMessages(fresh.chunkMessageIds);
      continue;
    }
    migrated++;

    // Step 5, only after the verified swap.
    oldLeft += await host.deleteMessages(old.chunkMessageIds);
  }
  onProgress?.call(ToolProgress(done: legacy.length, total: legacy.length));
  return MigrationReport(migrated: migrated, failed: failed, oldMessagesLeft: oldLeft);
}
