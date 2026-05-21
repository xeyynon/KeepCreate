import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import '../../features/auth/auth_provider.dart';
import '../../features/auth/login_screen.dart';
import '../../features/dashboard/dashboard_screen.dart';
import '../../features/viewer/viewer_screen.dart';

final routerProvider = Provider<GoRouter>((ref) {
  // Watch auth state to trigger redirect rebuilds when auth state changes
  final authState = ref.watch(authStateProvider);

  return GoRouter(
    initialLocation: '/login',
    redirect: (context, state) {
      final status = authState.status;
      final isOnLogin = state.matchedLocation == '/login';

      if (status == AuthStatus.initializing) {
        return null;
      }

      if (status == AuthStatus.authenticated) {
        if (isOnLogin) {
          return '/dashboard';
        }
        return null;
      } else {
        if (!isOnLogin) {
          return '/login';
        }
        return null;
      }
    },
    routes: [
      GoRoute(
        path: '/login',
        builder: (context, state) => const LoginScreen(),
      ),
      GoRoute(
        path: '/dashboard',
        builder: (context, state) => const DashboardScreen(),
      ),
      GoRoute(
        path: '/viewer/:id',
        builder: (context, state) {
          final id = state.pathParameters['id']!;
          return ViewerScreen(fileId: id);
        },
      ),
    ],
  );
});
