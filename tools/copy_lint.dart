// Copy lint for Keepcrate's user-facing text (MD/copy_style_ste.md).
//
// Our own rules, adapted from ASD-STE100 Issue 9. This is a heuristic
// (STE's maintainers say no checker is foolproof): it finds string literals
// in user-facing positions and checks the rules a machine can check. Rules
// K1, K8–K13 and K15 still need a human review.
//
// Run: dart run tools/copy_lint.dart        (prints findings, exit 1 if any)
// Used by test/copy_style_test.dart.
import 'dart:io';

class CopyFinding {
  CopyFinding(this.file, this.line, this.rule, this.message, this.text);
  final String file;
  final int line;
  final String rule;
  final String message;
  final String text;
  @override
  String toString() => '$file:$line  $rule  $message\n    "$text"';
}

class CopyString {
  CopyString(this.file, this.line, this.text);
  final String file;
  final int line;
  final String text;
}

/// Positions where a string literal is shown to the user.
final _contexts = RegExp(
  r'(?:\bText\(|\blabelText:|\bhintText:|\bhelperText:|\berrorText:|\btooltip:|\bsemanticsLabel:|'
  r'\bAuthFailure\(|\bDriveWriteException\(|\b_setError\(|\berrorMessage:|\bmessage:|\btitle:|\bsubtitle:|'
  r'\blabel:|\bcontent:|\bbody:|\breturn)\s*(?:const\s+)?(?:Text\(\s*)?',
);

/// Scans [src] from [i] for one or more adjacent string literals ('a' 'b').
/// Returns the joined text (interpolations become "X") and the end index,
/// or null when no literal starts there.
(String, int)? _readLiterals(String src, int i) {
  final buf = StringBuffer();
  var found = false;
  var p = i;
  while (true) {
    while (p < src.length && (src[p] == ' ' || src[p] == '\n' || src[p] == '\r' || src[p] == '\t')) {
      p++;
    }
    var raw = false;
    if (p < src.length && src[p] == 'r' && p + 1 < src.length && (src[p + 1] == "'" || src[p + 1] == '"')) {
      raw = true;
      p++;
    }
    if (p >= src.length || (src[p] != "'" && src[p] != '"')) break;
    final q = src[p];
    if (p + 2 < src.length && src[p + 1] == q && src[p + 2] == q) break; // skip ''' blocks
    p++;
    while (p < src.length && src[p] != q && src[p] != '\n') {
      if (!raw && src[p] == r'\' && p + 1 < src.length) {
        final n = src[p + 1];
        buf.write(n == 'n' ? ' ' : n);
        p += 2;
        continue;
      }
      if (!raw && src[p] == r'$') {
        // ${...} or $name → one placeholder word
        if (p + 1 < src.length && src[p + 1] == '{') {
          var depth = 0;
          while (p < src.length) {
            if (src[p] == '{') depth++;
            if (src[p] == '}') {
              depth--;
              if (depth == 0) break;
            }
            p++;
          }
          p++;
        } else {
          p++;
          while (p < src.length && RegExp(r'[A-Za-z0-9_.]').hasMatch(src[p])) {
            p++;
          }
        }
        buf.write('X');
        continue;
      }
      buf.write(src[p]);
      p++;
    }
    p++; // closing quote
    found = true;
  }
  return found ? (buf.toString(), p) : null;
}

List<CopyString> collectStrings(Directory lib) {
  final out = <CopyString>[];
  final files = lib.listSync(recursive: true).whereType<File>().where((f) => f.path.endsWith('.dart'));
  for (final f in files) {
    final path = f.path.replaceAll(r'\', '/');
    if (path.contains('/crypto/bip39_english.dart')) continue;
    final src = f.readAsStringSync();
    for (final m in _contexts.allMatches(src)) {
      final r = _readLiterals(src, m.end);
      if (r == null) continue;
      final text = r.$1.trim();
      // User-facing text has at least two words with letters.
      if (RegExp(r'[A-Za-z]{2,}').allMatches(text).length < 2) continue;
      if (text.startsWith('http') || text.contains('://')) continue;
      final line = '\n'.allMatches(src.substring(0, m.start)).length + 1;
      out.add(CopyString(path.substring(path.indexOf('lib/')), line, text));
    }
  }
  return out;
}

// --- Rules -----------------------------------------------------------------

const _imperatives = {
  'tap', 'open', 'type', 'paste', 'copy', 'enter', 'make', 'use', 'choose', 'pick', 'write', 'keep', 'send',
  'add', 'return', 'upload', 'download', 'export', 'rebuild', 'restore', 'unpin', 'try', 'connect', 'wait',
  'select', 'remove', 'lock', 'unlock', 'clear', 'show', 'hide', 'allow', 'give', 'start', 'stop', 'delete',
  'move', 'install', 'post', 'follow', 'do', 'set', 'turn', 'check', 'look', 'store', 'put', 'ask',
};

/// "-ing" words that are allowed (technical nouns, or not verb forms).
const _ingAllowed = {
  'settings', 'setting', 'nothing', 'something', 'anything', 'everything', 'thing', 'things', 'string',
  'during', 'bring', 'king', 'ring', 'spring', 'ceiling', 'evening', 'morning', 'warning', 'missing',
  'packing', // "packing slip": brand term (DEC-001), on the term list
};

const _banned = <String, String>{
  r'\bensure\b': 'make sure',
  r'\bverify\b': 'make sure',
  r'\butili[sz]e\b': 'use',
  r'\bcommence\b': 'start',
  r'\bbegin\b': 'start',
  r'\binitiate\b': 'start',
  r'\bshould\b': 'must / can',
  r'\bmay\b': 'can',
  r'\bplease\b': '(omit; only when Keepcrate is at fault)',
  r'\bsorry\b': '(omit)',
  r'\boops\b': '(omit)',
  r'\bsimply\b': '(omit)',
  r'\bjust\b': '(omit)',
  r'\beasily\b': '(omit)',
  r'\bset up\b': 'make / configure (phrasal verb)',
  r'\bsets up\b': 'make / configure (phrasal verb)',
  r'\bgo back\b': 'return (phrasal verb)',
  r'\bfind out\b': 'see (phrasal verb)',
  r'\bunlimited\b': '(never: not true)',
  r'\bzero-knowledge\b': '(never: not true)',
  r'\bsecure vault\b': '(never: not true)',
};

/// Term list (MD/copy_style_ste.md): forbidden synonyms.
const _synonyms = <String, String>{
  r'(?<!old )\bPIN\b': 'passcode',
  r'\bpassword\b(?! manager)': 'passcode',
  r'\brecovery key\b': 'recovery words',
  r'\brecovery phrase\b': 'recovery words',
  r'\bphone\b': 'device',
  r'\bchunks?\b': 'part',
  r'\bindex\b': 'file list',
  r'\bdirectory\b': 'folder',
  r'\blegacy\b': 'older format',
  r'\blog in\b': 'unlock',
  r'\bsign in\b': 'unlock',
  r'\blog out\b': 'remove drive from this device',
};

final _contraction = RegExp(r"\b\w+n[’']t\b|\b(it|that|there|what|here|let|you|we|they|i|who|where)[’'](s|re|ve|ll|d|m)\b",
    caseSensitive: false);
final _passive = RegExp(r'\b(was|were|been|being|be)\s+(\w+ed|\w+en|made|kept|sent|found|lost|shown|done|seen|left|read|set|put)\b',
    caseSensitive: false);
final _auxiliary = RegExp(r'\b(can|could|will|would|must|might) be\s+\w+(ed|en)\b|\b(has|have|had) been\b', caseSensitive: false);

List<String> _sentences(String t) =>
    t.split(RegExp(r'(?<=[.!?])\s+(?=[A-Z0-9"“])')).map((s) => s.trim()).where((s) => s.isNotEmpty).toList();

int _words(String s) {
  // Quoted text counts as one word (STE 8.6 idea).
  final noQuotes = s.replaceAll(RegExp(r'"[^"]*"|“[^”]*”'), ' Q ');
  return RegExp(r"[A-Za-z0-9][A-Za-z0-9'’@._:/+-]*").allMatches(noQuotes).length;
}

List<CopyFinding> checkString(CopyString c) {
  final f = <CopyFinding>[];
  void add(String rule, String msg) => f.add(CopyFinding(c.file, c.line, rule, msg, c.text));
  final t = c.text;
  final sents = _sentences(t);
  if (sents.length > 3) add('K5', '${sents.length} sentences (max 3); use a list or split the message');
  for (final s in sents) {
    final n = _words(s);
    final first = RegExp(r'[A-Za-z]+').firstMatch(s)?.group(0)?.toLowerCase() ?? '';
    final limit = _imperatives.contains(first) ? 20 : 25;
    if (n > limit) add(limit == 20 ? 'K3' : 'K4', '$n words (max $limit): "$s"');
  }
  if (t.contains(';')) add('K14', 'semicolon');
  for (final m in _contraction.allMatches(t)) {
    add('K14', 'contraction "${m.group(0)}"');
  }
  for (final m in _passive.allMatches(t)) {
    add('K6', 'passive "${m.group(0)}"');
  }
  for (final m in _auxiliary.allMatches(t)) {
    add('K6', 'auxiliary "${m.group(0)}"');
  }
  for (final m in RegExp(r'\b[A-Za-z]+ing\b').allMatches(t)) {
    final w = m.group(0)!.toLowerCase();
    if (!_ingAllowed.contains(w)) add('K7', '"-ing" word "${m.group(0)}"');
  }
  _banned.forEach((p, use) {
    for (final m in RegExp(p, caseSensitive: false).allMatches(t)) {
      add('K1', 'avoid "${m.group(0)}" → $use');
    }
  });
  _synonyms.forEach((p, use) {
    final cs = p.contains('PIN');
    for (final m in RegExp(p, caseSensitive: cs).allMatches(t)) {
      add('K2', 'term "${m.group(0)}" → $use');
    }
  });
  return f;
}

List<CopyFinding> lint(Directory lib, {Map<String, String> waivers = const {}}) {
  final out = <CopyFinding>[];
  for (final s in collectStrings(lib)) {
    if (waivers.containsKey(s.text)) continue;
    out.addAll(checkString(s));
  }
  return out;
}

void main(List<String> args) {
  final findings = lint(Directory(args.isNotEmpty ? args.first : 'lib'));
  for (final f in findings) {
    stdout.writeln(f);
  }
  final byRule = <String, int>{};
  for (final f in findings) {
    byRule[f.rule] = (byRule[f.rule] ?? 0) + 1;
  }
  stdout.writeln('\n${findings.length} findings  $byRule');
  if (findings.isNotEmpty) exitCode = 1;
}
