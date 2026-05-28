import 'dart:ui' show SemanticsAction;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:telegram_drive/core/providers.dart';
import 'package:telegram_drive/core/storage/key_vault.dart';
import 'package:telegram_drive/core/theme/app_theme.dart';
import 'package:telegram_drive/features/settings/settings_screen.dart';

class _MemoryVault extends KeyVault {
  String saved = 'kraft';
  @override
  Future<String> getThemeMode() async => saved;
  @override
  Future<void> saveThemeMode(String mode) async => saved = mode;
}

void main() {
  testWidgets('each theme option is a screen-reader button that selects the theme',
      (tester) async {
    final handle = tester.ensureSemantics();
    final vault = _MemoryVault();
    final container = ProviderContainer(overrides: [keyVaultProvider.overrideWithValue(vault)]);
    addTearDown(container.dispose);

    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        theme: AppTheme.build(AppTheme.themes.first),
        home: const Scaffold(body: SingleChildScrollView(child: ThemePicker())),
      ),
    ));
    await tester.pumpAndSettle();

    // Six themes are offered (DEC-002) and none is Cardboard.
    expect(AppTheme.themes.map((t) => t.id),
        ['kraft', 'crate_night', 'ledger', 'ledger_night', 'aluminium', 'card']);

    final ledger = find.bySemanticsLabel(RegExp(r'^Ledger theme\.'));
    expect(ledger, findsOneWidget);
    final node = tester.getSemantics(ledger);
    expect(node.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);

    // Activate it the way a screen reader does.
    tester.semantics.tap(find.semantics.byLabel(RegExp(r'^Ledger theme\.')));
    await tester.pumpAndSettle();
    expect(container.read(themeProvider), 'ledger');
    expect(vault.saved, 'ledger');
    handle.dispose();
  });

  test('old saved values migrate', () {
    expect(AppTheme.migrateId('light'), 'kraft');
    expect(AppTheme.migrateId('dark'), 'crate_night');
    expect(AppTheme.migrateId('cardboard'), 'kraft');
    expect(AppTheme.migrateId(null), 'kraft');
  });
}
