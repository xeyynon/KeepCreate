// Copy style (MD/copy_style_ste.md): every user-facing string in lib/ passes
// the automatic part of rules K1-K15. Rules K1, K8-K13 and K15 still need a
// human review; this test only stops the machine-checkable ones coming back.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../tools/copy_lint.dart';

/// Strings allowed to break a rule. One line each: why.
const waivers = <String, String>{
  // K2: the old app's word is "PIN" and its users know it (term-list exception "old PIN").
  'Your old PIN': 'K2 old PIN',
  // K2: as above, the old app's PIN, on the older-version step.
  'Enter the old PIN that you used with the older version.': 'K2 old PIN',
  // K2: as above, the auth error for a badly formed old PIN.
  'Enter the old PIN that you used with the old app.': 'K2 old PIN',
  // K2: as above, the auth error for a wrong old PIN.
  'That old PIN does not open this drive. Keepcrate did not change anything.': 'K2 old PIN',
  // K2: as above, a restore that finds a drive from the old app.
  'An older version of Keepcrate made this drive. Open it with your old PIN.': 'K2 old PIN',
};

CopyString _s(String text) => CopyString('test', 1, text);

void main() {
  test('every user-facing string in lib/ follows the copy rules', () {
    final findings = lint(Directory('lib'), waivers: waivers);
    expect(findings, isEmpty, reason: findings.join('\n'));
  });

  test('every waiver is still a user-facing string in lib/ (no stale waivers)', () {
    final texts = collectStrings(Directory('lib')).map((s) => s.text).toSet();
    for (final w in waivers.keys) {
      expect(texts, contains(w), reason: 'waiver no longer used: "$w"');
    }
  });

  test('a waiver hides only its own exception', () {
    // The "old PIN" strings break no automatic rule; the waiver records the
    // term-list exception for review (K2), it does not hide other problems.
    for (final w in waivers.keys.where((w) => w.contains('old PIN'))) {
      expect(checkString(_s(w)), isEmpty, reason: w);
    }
    // "packing slip" is on the term list (brand term, DEC-001), so it passes.
    expect(checkString(_s('Packing slip')), isEmpty);
  });

  group('the checker itself', () {
    test('flags a contraction (K14)', () {
      final f = checkString(_s("Keepcrate couldn't reach Telegram."));
      expect(f.map((x) => x.rule), contains('K14'));
      expect(checkString(_s('Keepcrate could not connect to Telegram.')), isEmpty);
    });

    test('flags a passive (K6)', () {
      final f = checkString(_s('Nothing was changed.'));
      expect(f.map((x) => x.rule), contains('K6'));
      expect(checkString(_s('Keepcrate did not change anything.')), isEmpty);
    });

    test('flags a 26-word sentence (K4) but not a 25-word one', () {
      const words25 = 'Keepcrate keeps one encrypted copy of each file in the Telegram chat that you chose '
          'when you made the drive on this device last week.';
      expect(words25.split(' ').length, 25);
      expect(checkString(_s(words25)), isEmpty);
      final words26 = words25.replaceFirst('last week', 'late last week');
      expect(words26.split(' ').length, 26);
      final f = checkString(_s(words26));
      expect(f.map((x) => x.rule), ['K4']);
      expect(f.single.message, startsWith('26 words'));
    });
  });
}
