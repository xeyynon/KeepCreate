import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'core/router/app_router.dart';
import 'core/theme/app_theme.dart';
import 'core/providers.dart';
import 'features/auth/auto_lock.dart';

class TelegramDriveApp extends ConsumerWidget {
  const TelegramDriveApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final router = ref.watch(routerProvider);
    final theme = AppTheme.byId(ref.watch(themeProvider));

    // Locks the drive 60 s after the app leaves the screen (S3).
    return AutoLock(
      child: MaterialApp.router(
        title: 'Keepcrate',
        debugShowCheckedModeBanner: false,
        theme: AppTheme.build(theme),
        routerConfig: router,
      ),
    );
  }
}
