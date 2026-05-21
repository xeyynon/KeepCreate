import 'dart:ui';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_animate/flutter_animate.dart';
import 'auth_provider.dart';
import '../../core/theme/app_theme.dart';
import '../../core/providers.dart';

class LoginScreen extends ConsumerStatefulWidget {
  const LoginScreen({Key? key}) : super(key: key);

  @override
  ConsumerState<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends ConsumerState<LoginScreen> {
  final _formKey = GlobalKey<FormState>();
  final _tokenController = TextEditingController();
  final _chatIdController = TextEditingController();
  final _pinController = TextEditingController();

  String _enteredPin = "";
  int _shakeTrigger = 0;

  @override
  void dispose() {
    _tokenController.dispose();
    _chatIdController.dispose();
    _pinController.dispose();
    super.dispose();
  }

  void _submitSetup() {
    if (_formKey.currentState!.validate()) {
      ref.read(authStateProvider.notifier).setupCredentials(
            botToken: _tokenController.text.trim(),
            chatId: _chatIdController.text.trim(),
            pin: _pinController.text.trim(),
          );
    }
  }

  void _onKeyPress(String val) {
    if (_enteredPin.length < 4) {
      setState(() {
        _enteredPin += val;
      });
      if (_enteredPin.length == 4) {
        ref.read(authStateProvider.notifier).verifyPin(_enteredPin).then((success) {
          if (!mounted) return;
          if (!success) {
            setState(() {
              _enteredPin = ""; // Reset on incorrect PIN
              _shakeTrigger++;
            });
          }
        });
      }
    }
  }

  void _onBackspace() {
    if (_enteredPin.isNotEmpty) {
      setState(() {
        _enteredPin = _enteredPin.substring(0, _enteredPin.length - 1);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final authState = ref.watch(authStateProvider);
    final isDark = Theme.of(context).brightness == Brightness.dark;

    return Scaffold(
      body: Stack(
        children: [
          // Background Gradient
          Container(
            decoration: BoxDecoration(
              gradient: AppTheme.getBackgroundGradient(context),
            ),
          ),

          // Ambient glowing orb in top-left
          Positioned(
            top: -100,
            left: -100,
            child: Container(
              width: 300,
              height: 300,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: AppTheme.accentIndigo.withOpacity(isDark ? 0.15 : 0.08),
              ),
            ).animate(onPlay: (controller) => controller.repeat(reverse: true))
             .scaleXY(begin: 0.9, end: 1.1, duration: 6.seconds, curve: Curves.easeInOut)
             .fadeIn(duration: 1200.ms),
          ),

          // Ambient glowing orb in bottom-right
          Positioned(
            bottom: -150,
            right: -150,
            child: Container(
              width: 400,
              height: 400,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: AppTheme.accentPurple.withOpacity(isDark ? 0.12 : 0.06),
              ),
            ).animate(onPlay: (controller) => controller.repeat(reverse: true))
             .scaleXY(begin: 0.85, end: 1.05, duration: 8.seconds, curve: Curves.easeInOut)
             .fadeIn(duration: 1500.ms),
          ),

          // Theme Toggle Button
          Positioned(
            top: 40,
            right: 16,
            child: IconButton(
              icon: Icon(
                ref.watch(themeProvider) == ThemeMode.dark
                    ? Icons.light_mode_rounded
                    : Icons.dark_mode_rounded,
                color: isDark ? Colors.white : AppTheme.textPrimaryLight,
              ),
              onPressed: () => ref.read(themeProvider.notifier).toggleTheme(),
            ),
          ),

          Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24.0),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 420),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // Brand Logo / Icon
                    Center(
                      child: Container(
                        padding: const EdgeInsets.all(18),
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: AppTheme.getSurfaceColor(context),
                          border: Border.all(color: AppTheme.getBorderColor(context)),
                          boxShadow: [
                            BoxShadow(
                              color: AppTheme.accentIndigo.withOpacity(isDark ? 0.2 : 0.08),
                              blurRadius: 20,
                              spreadRadius: 2,
                            ),
                          ],
                        ),
                        child: const Icon(
                          Icons.cloud_queue_rounded,
                          size: 48,
                          color: AppTheme.accentIndigo,
                        ),
                      ),
                    ).animate().scale(delay: 100.ms, duration: 400.ms, curve: Curves.easeOutBack),

                    const SizedBox(height: 24),

                    // App Title
                    Text(
                      'Telegram Drive',
                      textAlign: TextAlign.center,
                      style: Theme.of(context).textTheme.headlineLarge,
                    ).animate().fadeIn(delay: 200.ms),

                    const SizedBox(height: 6),

                    Text(
                      'Your secure, unlimited cloud vault',
                      textAlign: TextAlign.center,
                      style: Theme.of(context).textTheme.bodyMedium,
                    ).animate().fadeIn(delay: 300.ms),

                    const SizedBox(height: 32),

                    // Main Card (Conditional content)
                    ClipRRect(
                      borderRadius: BorderRadius.circular(24),
                      child: BackdropFilter(
                        filter: ImageFilter.blur(sigmaX: 12, sigmaY: 12),
                        child: Container(
                          padding: const EdgeInsets.all(24),
                          decoration: AppTheme.getGlassDecoration(context),
                          child: _buildCardContent(authState),
                        ),
                      ),
                    ).animate().fadeIn(delay: 400.ms).slideY(begin: 0.1, duration: 500.ms, curve: Curves.easeOutQuad),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildCardContent(AuthState state) {
    if (state.status == AuthStatus.initializing || state.status == AuthStatus.loading) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 40),
          child: Column(
            children: [
              const CircularProgressIndicator(color: AppTheme.accentIndigo),
              const SizedBox(height: 20),
              Text(
                state.status == AuthStatus.loading ? 'Verifying credentials...' : 'Booting up...',
                style: TextStyle(color: AppTheme.getTextSecondary(context)),
              ),
            ],
          ),
        ),
      );
    }

    if (state.status == AuthStatus.requiresPin) {
      return Column(
        children: [
          Text(
            'Enter App PIN',
            style: TextStyle(
              fontSize: 18,
              fontWeight: FontWeight.bold,
              color: AppTheme.getTextPrimary(context),
            ),
          ),
          const SizedBox(height: 12),
          Text(
            'Keep your local files access locked',
            style: TextStyle(color: AppTheme.getTextSecondary(context), fontSize: 13),
          ),
          const SizedBox(height: 24),
          // Dots Display
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: List.generate(4, (index) {
              final active = index < _enteredPin.length;
              return Container(
                margin: const EdgeInsets.symmetric(horizontal: 10),
                width: 14,
                height: 14,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: active ? AppTheme.accentIndigo : Colors.transparent,
                  border: Border.all(
                    color: active ? AppTheme.accentIndigo : AppTheme.getTextSecondary(context).withOpacity(0.5),
                    width: 2,
                  ),
                ),
              ).animate(target: active ? 1.0 : 0.0).scale(
                begin: const Offset(1, 1),
                end: const Offset(1.25, 1.25),
                duration: 150.ms,
                curve: Curves.easeOutBack,
              );
            }),
          ).animate(key: ValueKey(_shakeTrigger))
           .shake(hz: 8, curve: Curves.easeInOut, duration: 400.ms, offset: const Offset(6, 0)),
          if (state.errorMessage != null) ...[
            const SizedBox(height: 16),
            Text(
              state.errorMessage!,
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.redAccent, fontSize: 13),
            ),
          ],

          const SizedBox(height: 32),

          // Keyboard Pad
          _buildNumericKeypad(),

          const SizedBox(height: 12),
          TextButton(
            onPressed: () => ref.read(authStateProvider.notifier).logout(),
            child: const Text(
              'Reset App / Disconnect Bot',
              style: TextStyle(color: Colors.redAccent, fontSize: 13, fontWeight: FontWeight.bold),
            ),
          ),
        ],
      );
    }

    // Unauthenticated (Credentials Setup Screen)
    return Form(
      key: _formKey,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            'Configure Drive Storage',
            style: TextStyle(
              fontSize: 18,
              fontWeight: FontWeight.bold,
              color: AppTheme.getTextPrimary(context),
            ),
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 16),

          // Bot Token Field
          TextFormField(
            controller: _tokenController,
            obscureText: true,
            decoration: const InputDecoration(
              labelText: 'Telegram Bot Token',
              hintText: '8658130438:AA...',
              prefixIcon: Icon(Icons.key, color: AppTheme.accentIndigo),
            ),
            validator: (value) => value == null || value.isEmpty ? 'Token is required' : null,
          ),
          const SizedBox(height: 16),

          // Chat/Channel ID Field
          TextFormField(
            controller: _chatIdController,
            decoration: const InputDecoration(
              labelText: 'Target Chat/Channel ID',
              hintText: '-100123456789 or User ID',
              prefixIcon: Icon(Icons.send_rounded, color: AppTheme.accentIndigo),
            ),
            validator: (value) => value == null || value.isEmpty ? 'Chat ID is required' : null,
          ),
          const SizedBox(height: 16),

          // Local PIN Field
          TextFormField(
            controller: _pinController,
            keyboardType: TextInputType.number,
            maxLength: 4,
            obscureText: true,
            decoration: const InputDecoration(
              labelText: 'Create 4-Digit PIN',
              hintText: '••••',
              counterText: '',
              prefixIcon: Icon(Icons.lock_outline, color: AppTheme.accentIndigo),
            ),
            validator: (value) {
              if (value == null || value.length != 4 || int.tryParse(value) == null) {
                return 'Enter a 4-digit numeric PIN';
              }
              return null;
            },
          ),
          const SizedBox(height: 24),

          if (state.errorMessage != null) ...[
            Text(
              state.errorMessage!,
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.redAccent, fontSize: 13),
            ),
            const SizedBox(height: 16),
          ],

          // Submit Button
          Container(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(14),
              gradient: AppTheme.accentGradient,
            ),
            child: ElevatedButton(
              onPressed: _submitSetup,
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.transparent,
                shadowColor: Colors.transparent,
              ),
              child: const Text('Connect Telegram Account'),
            ),
          ),

          const SizedBox(height: 20),

          // Setup Guide Instructions
          Theme(
            data: Theme.of(context).copyWith(
              dividerColor: Colors.transparent,
            ),
            child: ExpansionTile(
              title: const Text(
                'How to setup?',
                style: TextStyle(color: AppTheme.accentIndigo, fontSize: 13, fontWeight: FontWeight.bold),
              ),
              collapsedIconColor: AppTheme.accentIndigo,
              iconColor: AppTheme.accentIndigo,
              childrenPadding: const EdgeInsets.only(top: 8, bottom: 8),
              children: [
                _buildGuideStep('1. Message @BotFather on Telegram to create a Bot and copy the Bot Token.'),
                _buildGuideStep('2. Search for your Bot on Telegram and press the Start button.'),
                _buildGuideStep('3. Add your Bot Token and your User ID (or create a channel, add bot as admin, and copy Channel ID).'),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildGuideStep(String text) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 6.0),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('• ', style: TextStyle(color: AppTheme.accentIndigo, fontWeight: FontWeight.bold)),
          Expanded(
            child: Text(
              text,
              style: TextStyle(color: AppTheme.getTextSecondary(context), fontSize: 12, height: 1.4),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildNumericKeypad() {
    return GridView.builder(
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 3,
        childAspectRatio: 1.4,
        crossAxisSpacing: 10,
        mainAxisSpacing: 10,
      ),
      itemCount: 12,
      itemBuilder: (context, index) {
        if (index == 9) {
          // Clear text button or blank
          return SpringTap(
            onTap: () => setState(() => _enteredPin = ""),
            child: const Center(
              child: Text('Clear', style: TextStyle(color: Colors.redAccent, fontWeight: FontWeight.bold)),
            ),
          );
        }
        if (index == 11) {
          // Backspace icon
          return SpringTap(
            onTap: _onBackspace,
            child: Center(
              child: Icon(Icons.backspace_outlined, color: AppTheme.getTextPrimary(context)),
            ),
          );
        }

        final number = index == 10 ? "0" : (index + 1).toString();
        return SpringTap(
          onTap: () => _onKeyPress(number),
          child: Container(
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: AppTheme.getSurfaceColor(context).withOpacity(0.4),
              border: Border.all(color: AppTheme.getBorderColor(context).withOpacity(0.5)),
            ),
            child: Center(
              child: Text(
                number,
                style: TextStyle(fontSize: 24, fontWeight: FontWeight.bold, color: AppTheme.getTextPrimary(context)),
              ),
            ),
          ),
        ).animate(delay: (20 * index).ms).fadeIn(duration: 200.ms).scale(
              begin: const Offset(0.85, 0.85),
              end: const Offset(1, 1),
              curve: Curves.easeOutBack,
            );
      },
    );
  }
}
