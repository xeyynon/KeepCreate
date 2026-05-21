import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'storage/key_vault.dart';
import 'storage/metadata_cache.dart';
import 'telegram/telegram_client.dart';
import 'telegram/bot_telegram_client.dart';
import 'proxy/local_stream_proxy.dart';
import '../features/dashboard/dashboard_provider.dart';

final keyVaultProvider = Provider<KeyVault>((ref) {
  return KeyVault();
});

final metadataCacheProvider = Provider<MetadataCache>((ref) {
  return MetadataCache();
});

final telegramClientProvider = Provider<TelegramClient>((ref) {
  return BotTelegramClient();
});

final localStreamProxyProvider = Provider<LocalStreamProxy>((ref) {
  final client = ref.watch(telegramClientProvider);
  return LocalStreamProxy(client, () {
    // Read the files list from the dashboard notifier's state
    final dashboardState = ref.read(dashboardProvider);
    return dashboardState.files;
  });
});

class ThemeNotifier extends StateNotifier<ThemeMode> {
  final KeyVault _vault;

  ThemeNotifier(this._vault) : super(ThemeMode.dark) {
    _loadTheme();
  }

  Future<void> _loadTheme() async {
    final mode = await _vault.getThemeMode();
    state = mode == 'light' ? ThemeMode.light : ThemeMode.dark;
  }

  Future<void> toggleTheme() async {
    if (state == ThemeMode.dark) {
      state = ThemeMode.light;
      await _vault.saveThemeMode('light');
    } else {
      state = ThemeMode.dark;
      await _vault.saveThemeMode('dark');
    }
  }
}

final themeProvider = StateNotifierProvider<ThemeNotifier, ThemeMode>((ref) {
  final vault = ref.watch(keyVaultProvider);
  return ThemeNotifier(vault);
});
