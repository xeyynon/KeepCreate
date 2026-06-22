import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/theme/app_theme.dart';
import 'illustrations.dart';

/// An error line read out by screen readers when it appears. Stamp colour is
/// for danger and errors only (DEC-001).
class ErrorLine extends StatelessWidget {
  const ErrorLine(this.message, {super.key});
  final String? message;

  @override
  Widget build(BuildContext context) {
    final m = message;
    return Semantics(
      liveRegion: true,
      child: m == null
          ? const SizedBox.shrink()
          : Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(Icons.error_outline, size: 20, color: AppTheme.stamp(context)),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(m, style: TextStyle(color: AppTheme.stamp(context), fontSize: 14, height: 1.4)),
                  ),
                ],
              ),
            ),
    );
  }
}

/// A plain status line in ink (not coloured; normal states get no colour).
class StatusLine extends StatelessWidget {
  const StatusLine(this.message, {super.key, this.icon});
  final String message;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      liveRegion: true,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (icon != null) ...[
            ExcludeSemantics(child: Icon(icon, size: 20, color: AppTheme.ink(context))),
            const SizedBox(width: 8),
          ],
          Expanded(
            child: Text(message, style: TextStyle(color: AppTheme.ink(context), fontSize: 15, height: 1.4)),
          ),
        ],
      ),
    );
  }
}

/// The 24 recovery words, numbered, in reading order (row by row).
class RecoveryWordsGrid extends StatelessWidget {
  const RecoveryWordsGrid({super.key, required this.words});
  final List<String> words;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, box) {
        final columns = box.maxWidth >= 480 ? 3 : 2;
        final rows = (words.length / columns).ceil();
        return Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: AppTheme.surface(context),
            borderRadius: BorderRadius.circular(10),
            border: AppTheme.isHighContrast(context) ? Border.all(color: AppTheme.line(context), width: 2) : null,
          ),
          child: SelectionArea(
            child: Column(
              children: [
                for (var r = 0; r < rows; r++)
                  Row(
                    children: [
                      for (var c = 0; c < columns; c++)
                        Expanded(
                          child: (r * columns + c) < words.length
                              ? _WordCell(index: r * columns + c + 1, word: words[r * columns + c])
                              : const SizedBox.shrink(),
                        ),
                    ],
                  ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _WordCell extends StatelessWidget {
  const _WordCell({required this.index, required this.word});
  final int index;
  final String word;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 4),
      child: Row(
        children: [
          SizedBox(
            width: 28,
            child: Text(
              '$index',
              textAlign: TextAlign.right,
              style: TextStyle(color: AppTheme.muted(context), fontSize: 14),
            ),
          ),
          const SizedBox(width: 8),
          Flexible(
            child: Text(
              word,
              style: TextStyle(color: AppTheme.ink(context), fontSize: 16, fontWeight: FontWeight.w600),
            ),
          ),
        ],
      ),
    );
  }
}

/// How long copied recovery words stay on the clipboard.
const recoveryClipboardLifetime = Duration(seconds: 60);

Timer? _clipboardClear;

/// Copies the words as numbered lines, says so, and clears the clipboard
/// after [recoveryClipboardLifetime] if it still holds them.
Future<void> copyRecoveryWords(BuildContext context, List<String> words) async {
  final text = [for (var i = 0; i < words.length; i++) '${i + 1}. ${words[i]}'].join('\n');
  await Clipboard.setData(ClipboardData(text: text));
  _clipboardClear?.cancel();
  _clipboardClear = Timer(recoveryClipboardLifetime, () async {
    final now = await Clipboard.getData(Clipboard.kTextPlain);
    if (now?.text == text) await Clipboard.setData(const ClipboardData(text: ''));
  });
  if (!context.mounted) return;
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(
      const SnackBar(
        content: Text(
          'Keepcrate copied the words. Paste them only into a password manager. '
          'Keepcrate clears the clipboard after 60 seconds.',
        ),
      ),
    );
}

/// "Copy words" plus the note that goes with it.
class CopyWordsButton extends StatelessWidget {
  const CopyWordsButton({super.key, required this.words});
  final List<String> words;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        OutlinedButton.icon(
          icon: const Icon(Icons.copy, size: 20),
          label: const Text('Copy words'),
          onPressed: () => copyRecoveryWords(context, words),
        ),
        const SizedBox(height: 4),
        Text(
          'Paste the words only into a password manager. Keepcrate clears the clipboard after 60 seconds.',
          style: TextStyle(color: AppTheme.muted(context), fontSize: 13, height: 1.4),
        ),
      ],
    );
  }
}

/// Text field for a numeric passcode (digits only).
class PasscodeField extends StatelessWidget {
  const PasscodeField({
    super.key,
    required this.controller,
    required this.label,
    this.errorText,
    this.helperText,
    this.autofocus = false,
    this.onSubmitted,
    this.textInputAction,
    this.enabled = true,
  });

  final TextEditingController controller;
  final String label;
  final String? errorText;
  final String? helperText;
  final bool autofocus;
  final bool enabled;
  final ValueChanged<String>? onSubmitted;
  final TextInputAction? textInputAction;

  @override
  Widget build(BuildContext context) {
    return TextField(
      controller: controller,
      autofocus: autofocus,
      enabled: enabled,
      obscureText: true,
      keyboardType: TextInputType.number,
      textInputAction: textInputAction,
      inputFormatters: [FilteringTextInputFormatter.digitsOnly],
      onSubmitted: onSubmitted,
      decoration: InputDecoration(
        labelText: label,
        errorText: errorText,
        errorMaxLines: 3,
        helperText: helperText,
        helperMaxLines: 3,
      ),
    );
  }
}

/// Primary button style for these screens: a bold label (the night themes
/// drew it lighter than the outlined buttons), and a disabled look that stays
/// readable (page fill, muted label and outline; at least 3:1 in Ledger,
/// where the theme's disabled fill was about 1.3:1).
ButtonStyle primaryStyle(BuildContext context) {
  final muted = AppTheme.muted(context);
  return ButtonStyle(
    textStyle: const WidgetStatePropertyAll(
      TextStyle(
        fontFamily: AppTheme.uiFamily,
        fontSize: 16,
        fontWeight: FontWeight.w700,
        fontVariations: [FontVariation.weight(700)],
      ),
    ),
    backgroundColor: WidgetStateProperty.resolveWith(
      (s) => s.contains(WidgetState.disabled) ? AppTheme.page(context) : AppTheme.ink(context),
    ),
    foregroundColor: WidgetStateProperty.resolveWith(
      (s) => s.contains(WidgetState.disabled) ? muted : AppTheme.page(context),
    ),
    side: WidgetStateProperty.resolveWith(
      (s) => s.contains(WidgetState.disabled) ? BorderSide(color: muted, width: 1.5) : null,
    ),
  );
}

/// The reason under a disabled button.
class DisabledReason extends StatelessWidget {
  const DisabledReason(this.text, {super.key});
  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Text(text, style: TextStyle(color: AppTheme.muted(context), fontSize: 13, height: 1.35)),
    );
  }
}

/// "Step N of 5" and the screen title. Counting starts at the bot step;
/// the welcome screen is not a step.
class StepHeader extends StatelessWidget {
  const StepHeader({
    super.key,
    required this.step,
    required this.title,
    this.art,
    this.stamped = false,
    this.failed = false,
  });

  /// Null hides the progress row and "Step N of 5" (the restore-only path is
  /// not setup).
  final int? step;
  final String title;

  /// The picture for this step, above the heading.
  final StepArt? art;

  /// [StepArt.check]: the check mark of the stamp is drawn.
  final bool stamped;
  final bool failed;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (step != null) ...[
          StepProgress(step: step!),
          const SizedBox(height: 8),
        ],
        if (art != null) AnimatedStepIllustration(art!, height: stepArtHeight(context), stamped: stamped, failed: failed),
        if (step != null) ...[
          Text('Step $step of 5', style: TextStyle(color: AppTheme.muted(context), fontSize: 14)),
          const SizedBox(height: 6),
        ],
        Semantics(
          header: true,
          child: Text(title, style: AppTheme.display(34, color: AppTheme.ink(context))),
        ),
        const SizedBox(height: 16),
      ],
    );
  }
}

/// A numbered instruction line.
class NumberedStep extends StatelessWidget {
  const NumberedStep({super.key, required this.n, required this.text});
  final int n;
  final String text;

  @override
  Widget build(BuildContext context) {
    final style = TextStyle(color: AppTheme.ink(context), fontSize: 15, height: 1.45);
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 24,
            child: Text('$n.', style: style.copyWith(fontWeight: FontWeight.w600)),
          ),
          Expanded(child: Text(text, style: style)),
        ],
      ),
    );
  }
}

/// Paragraph text in ink or muted.
class Para extends StatelessWidget {
  const Para(this.text, {super.key, this.muted = false});
  final String text;
  final bool muted;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Text(
        text,
        style: TextStyle(color: muted ? AppTheme.muted(context) : AppTheme.ink(context), fontSize: 15, height: 1.45),
      ),
    );
  }
}
