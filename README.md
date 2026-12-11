# Keepcrate

Keepcrate is a file drive for Android (and, from the same code, desktop) that keeps your files in a **Telegram chat or private channel that you own**. Each file is encrypted on your device before it leaves it. Telegram only stores the encrypted parts, through a bot that only you control.

<p>
  <img src="docs/screenshots/drive-kraft.png" width="240" alt="The drive: folders and files in the Kraft theme">
  <img src="docs/screenshots/drive-crate-night.png" width="240" alt="The same drive in the Crate night theme">
  <img src="docs/screenshots/setup-1_welcome.png" width="240" alt="The welcome screen of setup">
</p>

> **Not affiliated with Telegram.** Keepcrate uses the public Telegram Bot API. Telegram's Bot Developer Terms name "cloud storage sites" as a use that differs from the Bot Platform's purpose, and say that Telegram can remove content at any time. **Keep a second copy of every file that you cannot replace.** Keepcrate has an "Export everything" tool for this.

---

## Contents
1. [What it does](#what-it-does)
2. [Setup on your device](#setup-on-your-device)
3. [Daily use](#daily-use)
4. [If something goes wrong](#if-something-goes-wrong)
5. [Recover your files without the app](#recover-your-files-without-the-app)
6. [Security: what Keepcrate does and does not protect](#security-what-keepcrate-does-and-does-not-protect)
7. [Limits](#limits)
8. [Build from source](#build-from-source)
9. [Tests and checks](#tests-and-checks)
10. [Project layout](#project-layout)
11. [Status](#status)

---

## What it does
- **Your storage, your bot.** Files go to a Telegram chat or private channel through your own bot. Keepcrate has no server and no account.
- **Encrypted on the device.** Every file and the file list are encrypted with AES-256-GCM before upload. Telegram sees only encrypted parts with random names. The format is published in [FORMAT.md](FORMAT.md).
- **24 recovery words.** The key to your drive is shown once as 24 words. With the words you can open the drive on a new device, after a reinstall, or without the app.
- **Safe changes.** Keepcrate never treats a failed read as an empty drive. It checks every new file list before it uses it, and it never deletes a file's parts until the new list is saved.
- **Tools.** Rebuild the file list from the parts in Telegram, export every file to a folder, and move files from the older format to the current one.
- **Six themes, fingerprint unlock (optional), and a screenshot block** on the recovery-words screens (Android).

## Setup on your device
Setup takes about five minutes. You need the Telegram app and your Telegram account.

| 1. Get a bot | 2. Where files live | 3. Passcode |
|---|---|---|
| <img src="docs/screenshots/setup-2_bot.png" width="220" alt="Step 1: get a bot"> | <img src="docs/screenshots/setup-3_chat.png" width="220" alt="Step 2: where files live"> | <img src="docs/screenshots/setup-4_passcode.png" width="220" alt="Step 3: passcode"> |
| **4. Recovery words** | **5. Check my drive** | **High-contrast theme** |
| <img src="docs/screenshots/setup-5_words.png" width="220" alt="Step 4: recovery words"> | <img src="docs/screenshots/setup-6_check.png" width="220" alt="Step 5: check my drive"> | <img src="docs/screenshots/setup-1_welcome-ledger.png" width="220" alt="Welcome in the Ledger theme"> |

1. **Open Keepcrate and tap "Make a new drive".**
2. **Get a bot.**
   1. Tap **Open BotFather**. Telegram opens BotFather, Telegram's own bot that makes bots.
   2. Send `/newbot`. Send a name, for example `My files`. Send a username that ends in `bot`, for example `myfiles_2026_bot`.
   3. BotFather replies with a **bot token**. Copy it.
   4. Return to Keepcrate and tap **Paste the copied token**. Keepcrate checks the token with Telegram and shows "Bot connected: @yourbot".

   > Keep the bot token secret. Anyone with the token controls your bot. Do not paste it into a chat, an email or an issue.
3. **Choose where files live.** A **private channel** is recommended: your bot can delete old copies of the file list there at any time.
   1. Tap **Add the bot to a new channel**. Telegram makes a channel with your bot as admin and the right permissions (post, edit, delete and pin messages).
   2. Make the channel **private**, then return to Keepcrate.
   3. Keepcrate looks for the channel by itself. When it finds it, it shows "Found: \<name\>" and continues after 2 seconds. You can tap **Cancel**.
   4. If Keepcrate does not find the channel after one minute, post any message in the channel. Keepcrate then finds it.

   You can also use the private chat with your bot. Telegram lets a bot delete its own messages there for only 48 hours, so old copies of the file list collect in that chat.
4. **Make a passcode** of 6 or more digits. The passcode unlocks Keepcrate on this device only.
5. **Write down the 24 recovery words** in order and keep them away from this device. Keepcrate then asks for two of the words. Without these words, nobody, including us, can open your files if you lose this device.
6. **Check my drive.** Keepcrate uploads a small test file, downloads it, compares it, and deletes it. Each step shows ✓ or ✗. If a step fails, the screen says which step and what to do.

If you leave setup before the end, Keepcrate continues at the same step when you open it again. Tap **Start over** to begin again.

**Already have a drive?** Tap **Open my drive**, give the bot token and choose the chat, then type your 24 recovery words and a new passcode.

## Daily use
| Unlock | Settings | Offline |
|---|---|---|
| <img src="docs/screenshots/unlock.png" width="220" alt="Unlock screen"> | <img src="docs/screenshots/settings.png" width="220" alt="Settings"> | <img src="docs/screenshots/drive-offline.png" width="220" alt="Offline: the last list stays on screen"> |

- **Upload:** tap **Upload** and pick a file. Files over 19 MB are split into parts automatically.
- **Open:** tap a file. Images, video, audio, PDF and text open in the app. Video and audio stream with seeking.
- **Download:** file menu → **Download**. Keepcrate never overwrites a file: it saves "name (2).ext" instead.
- **Details:** file menu → **Details** shows a packing slip: folder, size, parts, the date, and the format.
- **Folders, search and filters** are on the main screen.
- **Lock:** tap the lock icon. Keepcrate also locks one minute after you leave it.
- **Fingerprint unlock:** Settings → **Fingerprint unlock**. It asks for your passcode once. It never replaces the passcode limits or the recovery words.
- **See your recovery words again:** Settings → **Show recovery words** (asks for your passcode). On Android, screenshots of this screen come out black.
- **Theme:** Settings → **Theme** (Kraft, Crate night, Ledger, Ledger night, Aluminium, Card).

## If something goes wrong
Keepcrate tells you what happened and what to do, and it does not change your drive when it cannot read it.

| You see | What it means | What to do |
|---|---|---|
| "Keepcrate could not connect to Telegram" with the time of the list | No connection. The last good list stays on screen | Connect, then tap **Retry** |
| "The file list in Telegram changed" | The list in the chat is not the one this device last saw. Another device, or a person with your bot token, can cause this | Tap **Retry**. If it stays, use **Rebuild from Telegram**, and change your bot token in BotFather if you think someone else has it |
| "Another message is pinned in this chat" | Keepcrate cannot find its file list behind your pin | Unpin the other message, then tap **Retry** |
| "Too many wrong passcodes" | 20 wrong passcodes in a row on this device | Tap **Use recovery words** |
| Forgot the passcode | — | Unlock screen → **Forgot passcode? Use recovery words** |
| New device or reinstall | — | **Open my drive**, then the 24 recovery words |
| Lost the file list | — | Settings → **Rebuild file list from Telegram**. It checks every part with your key. It is slow: about one message per second |

<img src="docs/screenshots/drive-list-changed.png" width="240" alt="The file list in Telegram changed">

**If you lose the 24 recovery words and also lose or reset this device, nobody can open your files.** Keep the words safe, and keep a second copy of important files with **Export everything**.

## Recover your files without the app
Your files stay readable even if Keepcrate is gone.

1. In **Telegram Desktop**, open your Keepcrate channel or bot chat → ⋮ → **Export chat history**. Include files, and set the size limit high enough for your largest parts (about 20 MB).
2. Install [Node.js](https://nodejs.org/) 16 or newer.
3. Run:
   ```
   node tools/kcrt-decrypt.mjs --out recovered <path-to-the-export-folder>
   ```
4. Type your 24 recovery words and press Enter. The tool reads them from the keyboard, so they do not go into your shell history.

The tool finds every Keepcrate part, checks it, puts the parts of each file together, and writes the files with their real names and folders into `recovered`. It lists files with missing parts, and it never overwrites a file. It only needs Node's built-in crypto. The format it reads is in [FORMAT.md](FORMAT.md).

## Security: what Keepcrate does and does not protect
**Protects:**
- **File contents and names.** AES-256-GCM, with one key per part derived with HKDF from a random master key. Telegram sees only encrypted parts named `<random id>.<n>.kcrt`.
- **Changes are detected.** A changed byte, a part moved to another file, a missing or swapped part, or a wrong key: each one fails loudly instead of giving wrong data.
- **The passcode** only unlocks the master key on this device (Argon2id). After 5 wrong tries there is a pause that grows; after 20, only the recovery words unlock. Moving the device clock does not skip the pause.
- **The file list** is versioned and authenticated. A device refuses an older list or a list made with another key.
- **On Android:** screenshots of the recovery words are blocked, Android backup is off, and plain HTTP is allowed only to the device itself (for the built-in video player).

**Does not protect:**
- **Telegram itself.** Telegram can delete your messages or your account (accounts inactive for 18 months are deleted). Export a second copy.
- **Someone with your bot token.** They cannot read your files, but they can delete them or pin a fake list. Keepcrate refuses such a list on a device that already knows your drive. A brand-new device cannot tell until you restore with your words.
- **Older-format files**, from earlier versions of this app. Use **Move old files to the new format** in Settings.
- **Fingerprint unlock** is a yes/no check from the operating system, so it is weaker than the passcode on a rooted device. It is off unless you turn it on.

Details are in [FORMAT.md](FORMAT.md). The design notes for the "never lose data" layers are in `MD/recovery_design.md`.

## Limits
- **Parts of 19 MB.** The Telegram Bot API lets bots download files of up to 20 MB, so Keepcrate splits larger files.
- **Speed** depends on Telegram. Encryption in pure Dart measured about 15 MB/s on a desktop PC; it is not yet measured on a phone.
- **Rebuild from Telegram** reads about one message per second, because of Telegram's limits.
- **Not tested on real Telegram yet:** HTTP Range downloads, deletes after 48 hours, and finding a channel automatically on every device.
- **Platforms:** Android was tested on a real device (Android 17). Windows and macOS build from the same code but were not tested. iOS is not tested. The web build is used only for previews and is not supported.

## Build from source
**Requires:**
- Flutter 3.47 (stable), with Dart 3.9 or newer
- **Android:** the Android SDK, Java 17, Gradle 8.14.3 (wrapper included), Android Gradle Plugin 8.11.1, Kotlin 2.2.20
- **Windows desktop:** Visual Studio with the "Desktop development with C++" workload

```bash
flutter pub get
flutter run                                              # a connected device
flutter build apk --debug                                # Android debug build
flutter build apk --release                              # needs your own signing key
```

> **Release builds:** `android/app/build.gradle.kts` still signs release builds with the debug key. Add your own signing key before you publish.

**Install on a phone over wireless debugging**, without losing the app's data:
```bash
adb pair <ip>:<pair-port>          # once, with the code from Developer options → Wireless debugging
adb connect <ip>:<port>
adb install -r build/app/outputs/flutter-apk/app-debug.apk
```
Use `adb install -r` to update. `flutter drive` uninstalls the app at the end, which erases its data.

Dependencies are pinned to exact versions: `cryptography` 2.9.0, `url_launcher` 6.3.3 and `local_auth` 3.0.2. The reasons are in `MD/decisions.md`.

## Tests and checks
```bash
flutter test                       # all tests (353 at the time of writing)
flutter analyze                    # static analysis
dart run tools/copy_lint.dart      # the house copy style (see below)
```
- **Copy style.** All text in the app follows a house style based on ASD-STE100 (Simplified Technical English), with short sentences, one term per idea and no contractions. The rules and the term list are in `MD/copy_style_ste.md`. `test/copy_style_test.dart` fails the build if a string breaks an automatic rule. Keepcrate is not certified by ASD; "STE" is an ASD trademark.
- **Format cross-check.** `test/kcrt_cross_check_test.dart` checks that the standalone tool decrypts files that the app encrypted. It needs Node.js.

## Project layout
```
lib/
  core/crypto/        KCRT format, keys, recovery words (BIP-39 word list)
  core/telegram/      Bot API client, safe writes, v2 storage, rebuild, migrate, export
  core/storage/       secure key storage, encrypted local cache
  core/proxy/         local stream proxy for video and audio (per-session token)
  core/device/        Android device checks (hidden for now)
  features/onboarding setup steps, illustrations, setup automation
  features/auth       passcode, fingerprint, auto-lock
  features/dashboard  the drive screen
  features/drive_tools rebuild, export, move old files
  features/settings   settings, themes
  features/viewer     image, video, audio, PDF and text viewers
tools/
  kcrt-decrypt.mjs    recover files without the app (Node.js)
  copy_lint.dart      copy-style checker
server/managed_bot/   one-tap bot creation: designed and tested, NOT deployed and switched off
docs/screenshots/     images in this README
FORMAT.md             the storage format, published for recovery
```
The Dart package and the Android application id still use the old name `telegram_drive`. The name people see is Keepcrate.

## Status
Working and tested:
- **Setup:** setup, safe writes, the encrypted format and the 24 recovery words.
- **Tools:** rebuild, export and migrate.
- **App:** themes, fingerprint unlock and the screenshot block.
- **Tests:** 353 automated tests.
- **On a real Android phone:** setup through to an open drive, "Check my drive", and the screenshot block.

Not done or not yet confirmed:
- **Not confirmed on real Telegram:** uploads and downloads of real files on a phone, finding the channel automatically, fingerprint unlock, and rebuild, export and migrate.
- **Not done:** background uploads and notifications, a release signing key, and Play Store publishing.
- **Kept off:** one-tap bot creation through a Telegram "manager bot". It would give whoever runs that bot control over every user's bot token.

This repository has no licence file yet.
