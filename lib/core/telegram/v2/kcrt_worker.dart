// Runs KCRT encryption and decryption off the UI isolate. Pure-Dart AES-GCM
// is roughly 15 MiB/s, so one 19 MiB part is over a second of CPU; on the UI
// isolate that freezes the app. These are top-level functions on purpose:
// the closure passed to Isolate.run may capture only plain values, never a
// client object (which holds Dio and cannot cross isolates).
import 'dart:isolate';
import 'dart:typed_data';

import '../../crypto/kcrt_format.dart';

/// Encrypts one part (or a file list) in a background isolate.
Future<Uint8List> kcrtEncryptInBackground({
  required Uint8List masterKey,
  required KcrtKind kind,
  required Uint8List fileUid,
  required int partIndex,
  required int partCount,
  required Uint8List plaintext,
  Map<String, Object?>? metadata,
}) {
  return Isolate.run(() => Kcrt.encrypt(
        masterKey: masterKey,
        kind: kind,
        fileUid: fileUid,
        partIndex: partIndex,
        partCount: partCount,
        plaintext: plaintext,
        metadata: metadata,
      ));
}

/// Opens a whole KCRT blob in a background isolate. Throws [KcrtException].
Future<OpenedPart> kcrtDecryptInBackground({
  required Uint8List masterKey,
  required Uint8List blob,
}) {
  return Isolate.run(() => Kcrt.decrypt(masterKey: masterKey, blob: blob));
}
