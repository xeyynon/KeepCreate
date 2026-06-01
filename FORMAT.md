# Keepcrate storage format v2 ("KCRT")

This is the format of every file part and file list that Keepcrate stores in your Telegram chat. It is published so that your files can be recovered **without the app**: with the 24-word recovery key, any program that follows this page can decrypt them. `tools/kcrt-decrypt.mjs` is one such program. It was written by the same author as the app, so it is not an independent reading of this page. It does use a different crypto library (Node's OpenSSL), and a test (`test/kcrt_cross_check_test.dart`) checks that it recovers files the app's Dart code encrypted.

Status (2026-12-11): implemented in `lib/core/crypto/kcrt_format.dart` and **used by the app for every new upload and for the file list**. Older v1 files (AES-CTR) are still readable; nothing new is written in v1.

## The file list (kind 2)
The plaintext of a file-list blob is UTF-8 JSON: `{"kind": "keepcrate-file-list", "version": N, "files": [...], "history": [message ids of the last lists], "legacyKeyB64": "…"?}`.
- **`version`** goes up by 1 on every save. It sits inside the encrypted, authenticated list, so it can't be changed without the master key.
- **`legacyKeyB64`** exists only on drives upgraded from the old app. It is the old v1 key, protected by the list's own encryption (the master key), so the 24 words alone also open old files.
- **Telegram document names** are `<file uid hex>.<part>.kcrt` and `drive_index.kcrt`. There are no captions.

### Trust rules on a device (not part of the byte format)
- **What a device remembers per chat:** once it has read or written a v2 list there, it remembers "this chat holds a v2 drive", the key id, and the highest list `version` it has seen.
- **What it refuses after that:** any list that is not KCRT (including an old plain or v1 `drive_index.json`), a list with a different key id, or a lower version. The app calls such a list "changed" and never saves over it or deletes anything because of it.
- **First-contact window:** a device with no record for a chat (a new install, or a chat it has never opened) cannot tell a forged old-format list from a real one. Anyone who can post and pin in that chat (someone holding the bot token, or another channel admin) could show it a fake list at that moment. Keep the bot token secret and the channel's admins to yourself. Restoring with the 24 words reads a v2 list, and from then on the device is protected.

## Keys
- **Master key.** 32 random bytes, made once per drive. It is never stored in Telegram.
- **Recovery key.** The master key written as 24 words from the BIP-39 English word list, with BIP-39's checksum (the first 8 bits of SHA-256 of the key). To turn the words back into the key, map each word to its 11-bit index, join the bits (264), and take the first 256 bits. The last 8 bits must equal the checksum.
- **Key id.** 8 bytes: HKDF-SHA256(IKM = master key, salt = 32 zero bytes, info = ASCII `keepcrate v2 key id`, length 8). It tells "made with another key" apart from "damaged".
- **Part key.** 32 bytes: HKDF-SHA256(IKM = master key, salt = the header's 16-byte salt, info = ASCII `keepcrate v2 part key`, length 32). Every stored blob has its own random salt, so every blob has its own key.

## Blob layout
A blob is one Telegram document: a file part (kind 1) or a file list (kind 2).

```
header            76 bytes (below)
[metadata]        only if header flag bit 0 is set:
                  4-byte big-endian length L, then L bytes = AES-256-GCM ciphertext || 16-byte tag
segment 0..n-1    each: AES-256-GCM ciphertext of up to 1 MiB of plaintext || 16-byte tag
```

### Header (all integers big-endian)
| Offset | Size | Field |
|---|---|---|
| 0 | 4 | magic `KCRT` (4B 43 52 54) |
| 4 | 1 | version = 2 |
| 5 | 1 | kind: 1 = file part, 2 = file list |
| 6 | 1 | flags: bit 0 = metadata present; other bits 0 |
| 7 | 1 | reserved, 0 |
| 8 | 8 | key id |
| 16 | 16 | file uid (random; the same for every part of one file) |
| 32 | 4 | part index (0-based) |
| 36 | 4 | part count |
| 40 | 4 | segment size = 1,048,576 |
| 44 | 8 | plaintext length of this part |
| 52 | 16 | salt |
| 68 | 7 | nonce prefix (random) |
| 75 | 1 | reserved, 0 |

The **whole 76-byte header is the associated data (AAD)** of every GCM operation in the blob. Changing any header byte (which file, which part, how long, which salt) makes decryption fail.

### Segments
- **Count:** n = ceil(plaintext length / 1 MiB), and 1 when the length is 0 (one empty segment, which is just a tag).
- **Nonce for segment i** (12 bytes): nonce prefix (7) || i as 4-byte big-endian || last-segment byte (1 for the final segment, otherwise 0). This follows Tink's AES-GCM-HKDF streaming layout.
- **Truncation and extra data:** the blob length must equal `76 + metadata block + plaintext length + 16 × n`. Because the plaintext length is inside the authenticated header, truncation is detected. The last-segment byte is a second layer.

### Metadata (part 0 of each file)
- **Encryption:** AES-256-GCM with the part key and nonce = nonce prefix || FF FF FF FF || 02, with the header as AAD. The final byte 02 is never used by a data segment.
- **Plaintext:** UTF-8 JSON, at most 16 KiB, e.g. `{"name":"passport-scan.jpg","path":"/Documents","mime":"image/jpeg","size":2411724,"modified":"2026-12-11T14:02:00Z"}`.
- **No plain-text file name anywhere:** none in the header, none in the Telegram caption, none in the document's file name.

## Sizes
- A part holds at most 19 MiB of plaintext (19 segments).
- With maximum metadata, a stored part is under **20,000,000 bytes**, below the Telegram Bot API download limit ("bots can download files of up to 20MB in size").
- The part size and segment size are written into every header, never assumed.

## Rebuilding the drive without the file list
1. Read the 76-byte header of every document in the chat (no key needed).
2. Group by file uid.
3. Check that part indexes 0…count-1 are all present.
4. Decrypt part 0's metadata for the name and folder.
5. Decrypt the parts in order and join them.

## What is not in v2
- **Compression.**
- **Parity / erasure coding.**
- **A plaintext content hash.** The header can't hold a hash of the bytes after it, and a readable plaintext hash would let anyone with chat access confirm that a known file is stored. GCM authentication already covers integrity.
