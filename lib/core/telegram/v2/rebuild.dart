// Layer 3: rebuild the file list from the parts alone (lane D, Round 4;
// MD/work_plan_v2.md, MD/recovery_design.md "How Rebuild drive finds parts").
//
// Pure logic over a [RebuildTransport] (lane A adapts the Bot API to it), so
// it is tested without Telegram (test/rebuild_test.dart).
//
// Rules:
// - Walk message ids firstMessageId..lastMessageId, then keep going until
//   [DriveRebuilder.scan]'s extraAfterLast ids in a row past lastMessageId
//   return nothing (parts may exist beyond the last known id).
// - Only documents named "*.kcrt" (not "drive_index.kcrt") are downloaded.
//   The name is never trusted for uid or part index: those come from the
//   header, and every part is AUTHENTICATED by a full decrypt, so a header
//   edited onto another part's bytes is rejected.
// - Per part only the header facts (and part 0's metadata) are kept; the
//   downloaded and decrypted bytes are dropped straight away.
import 'dart:math';
import 'dart:typed_data';

import '../../crypto/kcrt_format.dart';
import '../models.dart';
import 'drive_tools_api.dart';
import 'kcrt_worker.dart';

class DriveRebuilder {
  DriveRebuilder({
    required RebuildTransport transport,
    required Uint8List masterKey,
    DateTime Function()? now,
    Future<void> Function(Duration)? sleep,
  })  : _transport = transport,
        _masterKey = masterKey,
        _now = now ?? DateTime.now,
        _sleep = sleep ?? ((d) => Future<void>.delayed(d));

  /// Waits honoured for one call that keeps answering 429; after that the
  /// scan stops with a partial report ([ScanStop.rateLimited]).
  static const int maxRateLimitRetries = 5;

  /// Retries (1 s, then 2 s) for any other error from peek or download; after
  /// that the id is skipped and counted in [skippedIds].
  static const int maxErrorRetries = 2;

  final RebuildTransport _transport;

  /// Held by reference on purpose: when the app locks, it wipes this buffer,
  /// and the scan then stops with [ScanStop.keyChanged] instead of
  /// carrying on with a copy of the key.
  final Uint8List _masterKey;
  final DateTime Function() _now;
  final Future<void> Function(Duration) _sleep;

  // Counts for the report of the scan in progress.
  int _duplicateParts = 0;
  int _skippedIds = 0;
  int _rejectedParts = 0;
  int _otherKeyParts = 0;
  ScanStop _stoppedBy = ScanStop.finished;

  /// Scans the chat and returns a preview of the rebuilt list. Nothing is
  /// saved. [RebuildReport.scannedUpTo] is the last id fully handled; on a
  /// stop (cancel, 429 give-up, key change) the report holds what was found
  /// up to there, with `cancelled = true` and the reason in `stoppedBy`.
  Future<RebuildReport> scan({
    required int firstMessageId,
    required int lastMessageId,
    int extraAfterLast = 50,
    void Function(ScanProgress)? onProgress,
    ToolCancel? cancel,
  }) async {
    if (firstMessageId < 1) throw ArgumentError.value(firstMessageId, 'firstMessageId', 'must be >= 1');
    if (lastMessageId < firstMessageId - 1) {
      throw ArgumentError.value(lastMessageId, 'lastMessageId', 'must be >= firstMessageId - 1');
    }
    if (extraAfterLast < 0) throw ArgumentError.value(extraAfterLast, 'extraAfterLast', 'must be >= 0');

    _duplicateParts = 0;
    _skippedIds = 0;
    _rejectedParts = 0;
    _otherKeyParts = 0;
    _stoppedBy = ScanStop.finished;

    final myKeyId = await Kcrt.keyId(_masterKey);
    final files = <String, Map<int, _Part>>{};
    var partsFound = 0;
    var scannedUpTo = firstMessageId - 1;
    // The highest id the scan will check. It moves: every message found past
    // lastMessageId pushes it to that id + extraAfterLast, so the scan ends
    // after extraAfterLast empty ids in a row past lastMessageId.
    var bound = lastMessageId + extraAfterLast;

    for (var id = firstMessageId; id <= bound; id++) {
      if (cancel?.isCancelled ?? false) {
        _stoppedBy = ScanStop.cancelled;
        break;
      }
      void waiting(int seconds) => onProgress?.call(ScanProgress(
          messageId: id, lastMessageId: bound, partsFound: partsFound, waitingSeconds: seconds));

      try {
        final doc = await _retry(() => _transport.peek(id), waiting, cancel);
        if (doc != null) {
          if (id > lastMessageId) bound = id + extraAfterLast;
          if (_isCandidate(doc)) {
            final blob = await _retry(() => _transport.download(doc.fileId), waiting, cancel);
            final part = await _open(id, doc, blob, myKeyId);
            if (part != null) {
              final parts = files.putIfAbsent(part.uidHex, () => {});
              final existing = parts[part.index];
              if (existing == null) {
                parts[part.index] = part;
                partsFound++;
              } else {
                _duplicateParts++;
                if (part.messageId < existing.messageId) parts[part.index] = part;
              }
            }
          }
        }
      } on _SkipId {
        // Counted as empty for the stop rule, so a dead network still ends.
        _skippedIds++;
      } on _Stop catch (s) {
        _stoppedBy = s.reason;
        break;
      }
      scannedUpTo = id;
      onProgress?.call(ScanProgress(messageId: id, lastMessageId: bound, partsFound: partsFound));
    }

    return _report(files, scannedUpTo);
  }

  static bool _isCandidate(ForwardedDocument doc) =>
      doc.fileName.endsWith('.kcrt') &&
      doc.fileName != 'drive_index.kcrt' &&
      // Telegram reports the stored size; nothing larger can be our part
      // and a bot could not download it anyway.
      doc.fileSize <= Kcrt.maxStoredPartBytes;

  /// Runs one transport call: waits out 429s (up to [maxRateLimitRetries],
  /// then stops the scan) and retries other errors [maxErrorRetries] times
  /// with 1 s, 2 s backoff (then skips the id). Peek and download are retried
  /// separately so a failed download never forwards the message again.
  Future<T> _retry<T>(Future<T> Function() call, void Function(int) waiting, ToolCancel? cancel) async {
    var rateLimits = 0;
    var errors = 0;
    while (true) {
      try {
        return await call();
      } on RateLimited catch (e) {
        if (rateLimits >= maxRateLimitRetries) throw const _Stop(ScanStop.rateLimited);
        rateLimits++;
        final seconds = max(1, e.retryAfterSeconds);
        waiting(seconds);
        await _sleep(Duration(seconds: seconds));
      } catch (_) {
        if (errors >= maxErrorRetries) throw const _SkipId();
        errors++;
        await _sleep(Duration(seconds: errors));
      }
      if (cancel?.isCancelled ?? false) throw const _Stop(ScanStop.cancelled);
    }
  }

  /// Reads and authenticates one part. Returns null when it is not a usable
  /// part of this drive: not KCRT or a file list (ignored), another key
  /// (otherKeyParts), or failed authentication (rejectedParts). Never
  /// retried: a bad part stays bad.
  Future<_Part?> _open(int messageId, ForwardedDocument doc, Uint8List blob, Uint8List myKeyId) async {
    final PartHeader header;
    try {
      header = Kcrt.readHeader(blob);
    } on KcrtException {
      return null;
    }
    if (header.kind != KcrtKind.filePart) return null;
    if (!_sameBytes(header.keyId, myKeyId)) {
      _otherKeyParts++;
      return null;
    }

    final OpenedPart opened;
    final keyCopy = Uint8List.fromList(_masterKey);
    try {
      // Full decrypt: the whole header is the AAD of every segment, so this
      // is what proves the uid, index, count and length are genuine.
      opened = await kcrtDecryptInBackground(masterKey: keyCopy, blob: blob);
    } on KcrtException catch (e) {
      // The header's key id matched ours at the start of the scan, so
      // "wrong key" now means our key changed (wiped by a lock).
      if (e.problem == KcrtProblem.wrongKey) throw const _Stop(ScanStop.keyChanged);
      _rejectedParts++;
      return null;
    } finally {
      keyCopy.fillRange(0, keyCopy.length, 0);
    }

    final h = opened.header;
    return _Part(
      uidHex: h.fileUidHex,
      index: h.partIndex,
      partCount: h.partCount,
      plainLength: h.plainLength,
      // The drive-chat id that was peeked, never doc.messageId: the contract
      // does not say whether that is the forwarded copy's id, and a wrong id
      // here would make a later delete remove someone else's message.
      messageId: messageId,
      fileId: doc.fileId,
      fileUniqueId: doc.fileUniqueId,
      meta: h.partIndex == 0 ? _Meta.parse(opened.metadata) : null,
    );
    // opened.plaintext and blob go out of scope here.
  }

  RebuildReport _report(Map<String, Map<int, _Part>> files, int scannedUpTo) {
    final complete = <TgFile>[];
    final incomplete = <IncompleteFile>[];

    for (final entry in files.entries) {
      final uidHex = entry.key;
      final parts = entry.value;
      final p0 = parts[0];
      final counts = {for (final p in parts.values) p.partCount};
      final count = p0?.partCount ?? counts.reduce(max);
      final missing = [for (var i = 0; i < count; i++) if (!parts.containsKey(i)) i];
      final meta = p0?.meta;

      final IncompleteReason? problem;
      TgFile? file;
      if (missing.isNotEmpty) {
        problem = IncompleteReason.missingParts;
      } else if (meta == null) {
        problem = IncompleteReason.noMetadata;
      } else {
        // Parts that disagree on the count are a size problem too.
        file = counts.length == 1 ? _toTgFile(uidHex, [for (var i = 0; i < count; i++) parts[i]!], meta) : null;
        problem = file == null ? IncompleteReason.sizeMismatch : null;
      }
      if (file != null) {
        complete.add(file);
      } else {
        incomplete.add(IncompleteFile(
            fileUid: uidHex, partCount: count, missingParts: missing, name: meta?.name, reason: problem!));
      }
    }

    complete.sort((a, b) => a.chunkMessageIds.first.compareTo(b.chunkMessageIds.first));
    incomplete.sort((a, b) => a.fileUid.compareTo(b.fileUid));
    return RebuildReport(
      complete: complete,
      incomplete: incomplete,
      otherKeyParts: _otherKeyParts,
      scannedUpTo: scannedUpTo,
      cancelled: _stoppedBy != ScanStop.finished,
      stoppedBy: _stoppedBy,
      duplicateParts: _duplicateParts,
      skippedIds: _skippedIds,
      rejectedParts: _rejectedParts,
    );
  }

  /// Builds the list entry, or null when the sizes don't match what the
  /// reader (BotTelegramClient's v2 part check) will demand: part i must hold
  /// exactly min(P, size - i*P) bytes.
  TgFile? _toTgFile(String uidHex, List<_Part> ordered, _Meta meta) {
    final count = ordered.length;
    // Single part: the uploader's part size, never the part's own length (a
    // 0-byte file would give 0, and the reader divides by it).
    final partSize = count > 1 ? ordered.first.plainLength : Kcrt.partPlainSize;
    if (partSize <= 0) return null;
    var sum = 0;
    for (var i = 0; i < count; i++) {
      final p = ordered[i];
      if (p.plainLength != min(partSize, meta.size - i * partSize)) return null;
      sum += p.plainLength;
    }
    if (sum != meta.size) return null;

    final fileIds = [for (final p in ordered) p.fileId];
    return TgFile(
      // The uploader uses the uid hex as the id too, so a rebuilt entry has
      // the same id as the original and is unique within the list.
      id: uidHex,
      name: meta.name,
      size: meta.size,
      path: meta.path,
      mimeType: meta.mime,
      // The file's modified time from part 0 (the upload time is not stored
      // anywhere); now() only when it is missing or unreadable.
      uploadedAt: meta.modified ?? _now(),
      isChunked: count > 1,
      totalChunks: count,
      chunkMessageIds: [for (final p in ordered) p.messageId],
      chunkFileIds: fileIds,
      fileId: fileIds.first,
      formatVersion: 2,
      fileUid: uidHex,
      partPlainSize: partSize,
      chunkFileUniqueIds: [for (final p in ordered) p.fileUniqueId],
    );
  }

  static bool _sameBytes(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}

/// What is kept per part: header facts only, never bytes.
class _Part {
  _Part({
    required this.uidHex,
    required this.index,
    required this.partCount,
    required this.plainLength,
    required this.messageId,
    required this.fileId,
    required this.fileUniqueId,
    required this.meta,
  });
  final String uidHex;
  final int index;
  final int partCount;
  final int plainLength;
  final int messageId;
  final String fileId;
  final String fileUniqueId;
  final _Meta? meta;
}

/// Part 0 metadata (FORMAT.md): {"name","path","mime","size","modified"}.
/// Authenticated, but still type-checked.
class _Meta {
  _Meta(this.name, this.path, this.mime, this.size, this.modified);
  final String name;
  final String path;
  final String mime;
  final int size;
  final DateTime? modified;

  static _Meta? parse(Map<String, Object?>? m) {
    if (m == null) return null;
    final name = m['name'];
    final size = m['size'];
    if (name is! String || name.isEmpty || size is! int || size < 0) return null;
    final path = m['path'];
    final mime = m['mime'];
    final modified = m['modified'];
    return _Meta(
      name,
      path is String && path.startsWith('/') ? path : '/',
      mime is String && mime.isNotEmpty ? mime : 'application/octet-stream',
      size,
      modified is String ? DateTime.tryParse(modified) : null,
    );
  }
}

class _SkipId {
  const _SkipId();
}

class _Stop {
  const _Stop(this.reason);
  final ScanStop reason;
}
