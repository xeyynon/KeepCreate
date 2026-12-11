// No side stripes, vertical bars or rules anywhere the user can see them
// (owner's playbook, UI-14 and UI-16: "dot = bar = caret = rule"). Added
// 2026-12-11 after the owner rejected the left bar GitHub draws for Markdown
// quote blocks in the README.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('README has no quote blocks (GitHub draws them with a left bar)', () {
    final lines = File('README.md').readAsLinesSync();
    final quotes = <String>[
      for (var i = 0; i < lines.length; i++)
        if (RegExp(r'^\s*>').hasMatch(lines[i])) 'README.md:${i + 1}: ${lines[i].trim()}',
    ];
    expect(quotes, isEmpty, reason: 'Use a bold label instead of a quote block.');
  });

  test('the app draws no vertical dividers or one-side border stripes', () {
    final banned = <RegExp, String>{
      RegExp(r'\bVerticalDivider\b'): 'VerticalDivider',
      // A border on only the left or right side is a stripe.
      RegExp(r'Border\(\s*(left|right)\s*:'): 'one-side border',
      RegExp(r'BorderDirectional\(\s*(start|end)\s*:'): 'one-side border',
    };
    final hits = <String>[];
    for (final f in Directory('lib').listSync(recursive: true).whereType<File>()) {
      if (!f.path.endsWith('.dart')) continue;
      final lines = f.readAsLinesSync();
      for (var i = 0; i < lines.length; i++) {
        banned.forEach((re, what) {
          if (re.hasMatch(lines[i])) hits.add('${f.path}:${i + 1}: $what');
        });
      }
    }
    expect(hits, isEmpty, reason: 'Separate with space or a tone step, not a bar (UI-14, UI-21).');
  });
}
