import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'storage/key_vault.dart';
import 'storage/metadata_cache.dart';
import 'telegram/telegram_client.dart';
import 'telegram/bot_telegram_client.dart';
import 'proxy/local_stream_proxy.dart';
import 'theme/app_theme.dart';
import '../features/dashboard/dashboard_provider.dart';

final keyVaultProvider = Provider<KeyVault>((ref) {
  return KeyVault();
});

final metadataCacheProvider = Provider<MetadataCache>((ref) {
  return MetadataCache();
});

final telegramClientProvider = Provider<TelegramClient>((ref) {
  return BotTelegramClient(pointerStore: VaultIndexPointerStore(ref.watch(keyVaultProvider)));
});

final localStreamProxyProvider = Provider<LocalStreamProxy>((ref) {
  final client = ref.watch(telegramClientProvider);
  return LocalStreamProxy(client, () {
    // Read the files list from the dashboard notifier's state
    final dashboardState = ref.read(dashboardProvider);
    return dashboardState.files;
  });
});

/// The selected theme id (see AppTheme.themes). Saved on the device.
class ThemeNotifier extends StateNotifier<String> {
  final KeyVault _vault;

  ThemeNotifier(this._vault) : super('kraft') {
    _loadTheme();
  }

  Future<void> _loadTheme() async {
    state = AppTheme.migrateId(await _vault.getThemeMode());
  }

  Future<void> setTheme(String id) async {
    state = AppTheme.byId(id).id;
    await _vault.saveThemeMode(state);
  }
}

final themeProvider = StateNotifierProvider<ThemeNotifier, String>((ref) {
  final vault = ref.watch(keyVaultProvider);
  return ThemeNotifier(vault);
});
