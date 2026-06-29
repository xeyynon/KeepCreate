import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

/// Opens a Telegram link in the Telegram app (or the browser).
///
/// url_launcher was approved by the owner on 2026-12-11 (DEC-006). Only
/// https://t.me/... links are opened; anything else, or a phone that can't
/// open the link, falls back to copying it and saying so.
class LinkOpener {
  const LinkOpener();

  static bool isTelegramLink(String url) {
    final u = Uri.tryParse(url);
    return u != null && u.scheme == 'https' && u.host == 't.me';
  }

  Future<void> open(BuildContext context, String url) async {
    var opened = false;
    if (isTelegramLink(url)) {
      try {
        opened = await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);
      } catch (_) {
        opened = false;
      }
    }
    if (opened) return;
    await Clipboard.setData(ClipboardData(text: url));
    if (!context.mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        const SnackBar(content: Text('Keepcrate could not open Telegram, so it copied the link. Paste the link in Telegram.')),
      );
  }
}

final linkOpenerProvider = Provider<LinkOpener>((ref) => const LinkOpener());
