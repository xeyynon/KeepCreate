// App start-up smoke test (replaces Flutter's stock counter test, bug B-26).
// A first launch, with nothing saved on the device, must open setup, show
// the Keepcrate name, and never show a drive.
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:telegram_drive/app.dart';
import 'package:telegram_drive/core/providers.dart';
import 'package:telegram_drive/core/storage/key_vault.dart';
import 'package:telegram_drive/core/storage/metadata_cache.dart';
import 'package:telegram_drive/core/telegram/models.dart';

class _NoCache extends MetadataCache {
  @override
  Future<List<TgFile>> loadFiles() async => [];
  @override
  Future<DateTime?> lastSavedAt() async => null;
}

void main() {
  testWidgets('first launch opens setup, not a drive', (tester) async {
    await tester.pumpWidget(ProviderScope(
      overrides: [
        keyVaultProvider.overrideWithValue(MemoryKeyVault()),
        metadataCacheProvider.overrideWithValue(_NoCache()),
      ],
      child: const TelegramDriveApp(),
    ));
    await tester.pumpAndSettle();

    expect(find.text('Keepcrate'), findsWidgets);
    expect(find.text('Make a new drive'), findsOneWidget);
    expect(find.text('Open my drive'), findsOneWidget);
    expect(find.text('Upload'), findsNothing);
  });
}
