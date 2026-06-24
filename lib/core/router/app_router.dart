import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import '../../features/auth/login_screen.dart';
import '../../features/dashboard/dashboard_screen.dart';
import '../../features/onboarding/auth_port.dart';
import '../../features/onboarding/onboarding_screen.dart';
import '../../features/viewer/viewer_screen.dart';
import '../../features/settings/settings_screen.dart';

/// Where each auth status belongs. Pure so it can be tested.
///
/// - initializing → /unlock (shows "Opening…")
/// - unauthenticated → /onboarding
/// - requiresPin → /unlock (or /restore, to unlock with the recovery words)
/// - authenticated → anywhere but /onboarding and /unlock (those go to /dashboard)
/// - loading, error → stay put: setup calls run while on /onboarding and must
///   not throw the user out of the step they are on.
String? authRedirect(AuthStatus status, String location) {
  const setupOrUnlock = {'/onboarding', '/unlock'};
  switch (status) {
    case AuthStatus.initializing:
      return location == '/unlock' ? null : '/unlock';
    case AuthStatus.unauthenticated:
      return location == '/onboarding' ? null : '/onboarding';
    case AuthStatus.requiresPin:
      // "Forgot passcode? Use recovery words" opens /restore from the unlock screen.
      return location == '/unlock' || location == '/restore' ? null : '/unlock';
    case AuthStatus.authenticated:
      return setupOrUnlock.contains(location) ? '/dashboard' : null;
    case AuthStatus.loading:
    case AuthStatus.error:
      return null;
  }
}

final routerProvider = Provider<GoRouter>((ref) {
  // Once per app start: remove decrypted PDFs older versions left behind
  // (S11). Best effort; lives here because the router is built once at start.
  unawaited(cleanupLeftoverPdfTemps());

  // One router for the app's life. Auth changes re-run the redirect through
  // refreshListenable instead of rebuilding the router, which would throw away
  // the setup step the user is on.
  final refresh = ValueNotifier<int>(0);
  ref.listen<AuthView>(authViewProvider, (prev, next) {
    if (prev?.status != next.status) refresh.value++;
  });
  ref.onDispose(refresh.dispose);

  final router = GoRouter(
    initialLocation: '/unlock',
    refreshListenable: refresh,
    redirect: (context, state) => authRedirect(ref.read(authViewProvider).status, state.matchedLocation),
    routes: [
      GoRoute(path: '/unlock', builder: (context, state) => const LoginScreen()),
      // Kept so old links still land somewhere sensible.
      GoRoute(path: '/login', redirect: (context, state) => '/unlock'),
      GoRoute(path: '/onboarding', builder: (context, state) => const OnboardingScreen()),
      // The 24 words for the drive on this device (restoreCurrentDrive), from
      // the drive's locked state or the unlock screen.
      GoRoute(path: '/restore', builder: (context, state) => const OnboardingScreen(restoreOnly: true)),
      GoRoute(path: '/dashboard', builder: (context, state) => const DashboardScreen()),
      GoRoute(path: '/settings', builder: (context, state) => const SettingsScreen()),
      GoRoute(
        path: '/viewer/:id',
        builder: (context, state) {
          final id = state.pathParameters['id']!;
          return ViewerScreen(fileId: id);
        },
      ),
    ],
  );
  ref.onDispose(router.dispose);
  return router;
});
