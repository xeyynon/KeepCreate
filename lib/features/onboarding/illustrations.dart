import 'dart:math';
import 'dart:ui' show PathMetric;

import 'package:flutter/material.dart';

import '../../core/theme/app_theme.dart';

/// One picture per setup step (DEC-001: crates and packing slips). Drawn in
/// code from a few flat shapes: fills come from the active palette (page,
/// surface, kraft, ink), edges are one ink line weight, and the ground is a
/// flat plane. No gradients, glows or blur, and nothing moves on its own.
enum StepArt {
  /// An open crate (welcome).
  welcome,

  /// A crate with a stencil label being attached (bot).
  bot,

  /// A crate on a shelf (where files live).
  chat,

  /// A padlocked crate (passcode).
  passcode,

  /// A sealed packing slip (recovery words).
  words,

  /// A packing slip with a "checked" stamp (check my drive).
  check,
}

/// The picture for [art]. [stamp] is how much of the check mark is drawn
/// (0 to 1); only [StepArt.check] uses it. Hidden from screen readers: the
/// heading and text say everything the picture does.
class StepIllustration extends StatelessWidget {
  const StepIllustration(this.art, {super.key, this.height = 160, this.stamp = 0, this.failed = false});

  final StepArt art;
  final double height;
  final double stamp;

  /// [StepArt.check] only: draw a cross, not a check mark.
  final bool failed;

  @override
  Widget build(BuildContext context) {
    return ExcludeSemantics(
      child: SizedBox(
        height: height,
        width: double.infinity,
        child: CustomPaint(
          painter: _ArtPainter(
            art: art,
            ink: AppTheme.ink(context),
            kraft: AppTheme.kraft(context),
            page: AppTheme.page(context),
            surface: AppTheme.surface(context),
            stamp: stamp,
            failed: failed,
          ),
        ),
      ),
    );
  }
}

/// The height pictures take: 160 px, less on short screens so the main
/// button stays on screen.
double stepArtHeight(BuildContext context) => MediaQuery.sizeOf(context).height < 700 ? 110 : 160;

/// The check mark of the stamp draws in over 300 ms, once. With reduced
/// motion (the system "remove animations" setting) it is drawn at once.
class AnimatedStepIllustration extends StatelessWidget {
  const AnimatedStepIllustration(this.art, {super.key, this.height = 160, this.stamped = false, this.failed = false});

  final StepArt art;
  final double height;

  /// The check passed: draw the stamp's check mark.
  final bool stamped;
  final bool failed;

  @override
  Widget build(BuildContext context) {
    final reduced = MediaQuery.disableAnimationsOf(context);
    return TweenAnimationBuilder<double>(
      tween: Tween<double>(end: stamped ? 1 : 0),
      duration: reduced ? Duration.zero : const Duration(milliseconds: 300),
      curve: Curves.easeOut,
      builder: (context, v, _) => StepIllustration(art, height: height, stamp: v, failed: failed),
    );
  }
}

/// A small check in a ring that draws itself in 300 ms, once: the quiet "done"
/// moment before a step moves on. [onEnd] runs when it is drawn. With reduced
/// motion it is drawn at once and [onEnd] is not used (callers move on at once).
class DoneMark extends StatelessWidget {
  const DoneMark({super.key, this.size = 28, this.onEnd});
  final double size;
  final VoidCallback? onEnd;

  @override
  Widget build(BuildContext context) {
    final reduced = MediaQuery.disableAnimationsOf(context);
    final ink = AppTheme.ink(context);
    return ExcludeSemantics(
      child: TweenAnimationBuilder<double>(
        tween: Tween<double>(begin: reduced ? 1 : 0, end: 1),
        duration: reduced ? Duration.zero : const Duration(milliseconds: 300),
        curve: Curves.easeOut,
        onEnd: onEnd,
        builder: (context, v, _) => SizedBox(
          width: size,
          height: size,
          child: CustomPaint(painter: _DonePainter(ink, v)),
        ),
      ),
    );
  }
}

class _DonePainter extends CustomPainter {
  _DonePainter(this.ink, this.t);
  final Color ink;
  final double t;

  @override
  void paint(Canvas canvas, Size size) {
    final p = Paint()
      ..color = ink
      ..style = PaintingStyle.stroke
      ..strokeWidth = size.width / 10
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    canvas.drawCircle(size.center(Offset.zero), size.width / 2 - p.strokeWidth, p);
    final w = size.width;
    final check = Path()
      ..moveTo(w * .28, w * .52)
      ..lineTo(w * .44, w * .67)
      ..lineTo(w * .73, w * .35);
    canvas.drawPath(_partial(check, t), p);
  }

  @override
  bool shouldRepaint(_DonePainter old) => old.t != t || old.ink != ink;
}

Path _partial(Path path, double t) {
  if (t >= 1) return path;
  final out = Path();
  for (final PathMetric m in path.computeMetrics()) {
    out.addPath(m.extractPath(0, m.length * t.clamp(0, 1)), Offset.zero);
  }
  return out;
}

class _ArtPainter extends CustomPainter {
  _ArtPainter({
    required this.art,
    required this.ink,
    required this.kraft,
    required this.page,
    required this.surface,
    required this.stamp,
    required this.failed,
  });

  final StepArt art;
  final Color ink, kraft, page, surface;
  final double stamp;
  final bool failed;

  static const double _w = 240, _h = 180, _line = 3;

  Paint get _stroke => Paint()
    ..color = ink
    ..style = PaintingStyle.stroke
    ..strokeWidth = _line
    ..strokeJoin = StrokeJoin.round
    ..strokeCap = StrokeCap.round;

  Paint _fill(Color c) => Paint()
    ..color = c
    ..style = PaintingStyle.fill;

  void _poly(Canvas c, List<Offset> pts, Color fill) {
    final path = Path()..addPolygon(pts, true);
    c.drawPath(path, _fill(fill));
    c.drawPath(path, _stroke);
  }

  /// The ground: one flat plane under the picture.
  void _ground(Canvas c, {double y = 150}) {
    c.drawPath(
      Path()..addPolygon([Offset(22, y + 14), Offset(60, y - 4), Offset(218, y - 4), Offset(198, y + 14)], true),
      _fill(surface),
    );
  }

  /// A crate. [x],[y] is the front face's top-left corner; the front face is
  /// 104 x 56, with a 22 x 16 side and top. [open] shows the inside.
  void _crate(Canvas c, double x, double y, {bool open = false}) {
    const fw = 104.0, fh = 56.0, dx = 22.0, dy = 16.0;
    final front = Rect.fromLTWH(x, y, fw, fh);
    // top face
    _poly(c, [
      Offset(x, y),
      Offset(x + dx, y - dy),
      Offset(x + fw + dx, y - dy),
      Offset(x + fw, y),
    ], open ? surface : kraft);
    // side face
    _poly(c, [
      Offset(x + fw, y),
      Offset(x + fw + dx, y - dy),
      Offset(x + fw + dx, y + fh - dy),
      Offset(x + fw, y + fh),
    ], kraft);
    // front face with two planks
    c.drawRect(front, _fill(kraft));
    c.drawRect(front, _stroke);
    final third = fh / 3;
    c.drawLine(Offset(x, y + third), Offset(x + fw, y + third), _stroke);
    c.drawLine(Offset(x, y + 2 * third), Offset(x + fw, y + 2 * third), _stroke);
  }

  void _dashedLine(Canvas c, Offset a, Offset b) {
    final len = (b - a).distance;
    final dir = (b - a) / len;
    for (double d = 0; d < len; d += 10) {
      c.drawLine(a + dir * d, a + dir * min(d + 5, len), _stroke);
    }
  }

  void _dashedRect(Canvas c, Rect r) {
    _dashedLine(c, r.topLeft, r.topRight);
    _dashedLine(c, r.topRight, r.bottomRight);
    _dashedLine(c, r.bottomRight, r.bottomLeft);
    _dashedLine(c, r.bottomLeft, r.topLeft);
  }

  /// A packing slip: paper with a heading bar and lines of text.
  void _slip(Canvas c, Rect r) {
    c.drawRect(r, _fill(page));
    c.drawRect(r, _stroke);
    c.drawRect(Rect.fromLTWH(r.left + 10, r.top + 10, 30, 7), _fill(ink));
    for (var i = 0; i < 4; i++) {
      final y = r.top + 30 + i * 13;
      c.drawLine(Offset(r.left + 10, y), Offset(r.left + 28, y), _stroke);
      c.drawLine(Offset(r.left + 40, y), Offset(r.right - 10, y), _stroke);
    }
  }

  @override
  void paint(Canvas canvas, Size size) {
    final s = min(size.width / _w, size.height / _h);
    canvas.save();
    canvas.translate((size.width - _w * s) / 2, (size.height - _h * s) / 2);
    canvas.scale(s);
    switch (art) {
      case StepArt.welcome:
        _welcome(canvas);
      case StepArt.bot:
        _bot(canvas);
      case StepArt.chat:
        _chat(canvas);
      case StepArt.passcode:
        _passcode(canvas);
      case StepArt.words:
        _words(canvas);
      case StepArt.check:
        _check(canvas);
    }
    canvas.restore();
  }

  void _welcome(Canvas c) {
    _ground(c);
    // The lid stands open behind the crate.
    _poly(c, [Offset(76, 90), Offset(168, 90), Offset(186, 44), Offset(94, 44)], kraft);
    _crate(c, 58, 94, open: true);
    // A slip of paper stands in the open top.
    c.drawRect(const Rect.fromLTWH(96, 62, 46, 30), _fill(page));
    c.drawRect(const Rect.fromLTWH(96, 62, 46, 30), _stroke);
    c.drawLine(const Offset(104, 73), const Offset(134, 73), _stroke);
    c.drawLine(const Offset(104, 82), const Offset(124, 82), _stroke);
  }

  void _bot(Canvas c) {
    _ground(c);
    _crate(c, 60, 100);
    // The slot for the label, and the stencil plate above it, coming down.
    _dashedRect(c, const Rect.fromLTWH(86, 116, 52, 26));
    final plate = const Rect.fromLTWH(86, 70, 52, 26);
    c.drawRect(plate, _fill(page));
    c.drawRect(plate, _stroke);
    c.drawRect(Rect.fromLTWH(plate.left + 8, plate.top + 8, 24, 5), _fill(ink));
    c.drawLine(Offset(plate.left + 8, plate.top + 19), Offset(plate.right - 8, plate.top + 19), _stroke);
    // An arrow: down to the slot.
    c.drawLine(const Offset(112, 100), const Offset(112, 110), _stroke);
    final head = Path()
      ..moveTo(106, 106)
      ..lineTo(112, 113)
      ..lineTo(118, 106);
    c.drawPath(head, _stroke);
  }

  void _chat(Canvas c) {
    _ground(c, y: 158);
    // A shelf: one board on two brackets.
    c.drawRect(const Rect.fromLTWH(26, 124, 188, 9), _fill(ink));
    for (final x in [48.0, 176.0]) {
      c.drawPath(
        Path()
          ..moveTo(x, 133)
          ..lineTo(x + 16, 133)
          ..lineTo(x, 152)
          ..close(),
        _fill(ink),
      );
    }
    _crate(c, 36, 68);
    // The empty place where your channel goes.
    _dashedRect(c, const Rect.fromLTWH(172, 88, 34, 36));
  }

  void _passcode(Canvas c) {
    _ground(c);
    _crate(c, 58, 94);
    // The padlock on the front.
    final body = RRect.fromRectAndRadius(const Rect.fromLTWH(96, 114, 40, 32), const Radius.circular(4));
    c.drawPath(
      Path()
        ..moveTo(104, 114)
        ..lineTo(104, 102)
        ..arcToPoint(const Offset(128, 102), radius: const Radius.circular(12), clockwise: true)
        ..lineTo(128, 114),
      _stroke,
    );
    c.drawRRect(body, _fill(page));
    c.drawRRect(body, _stroke);
    c.drawCircle(const Offset(116, 128), 4, _fill(ink));
    c.drawLine(const Offset(116, 130), const Offset(116, 138), _stroke);
  }

  void _words(Canvas c) {
    _ground(c);
    final slip = const Rect.fromLTWH(78, 22, 84, 112);
    _slip(c, slip);
    // Tape across the slip, and a seal in the middle of it.
    const tape = Rect.fromLTWH(68, 92, 104, 16);
    c.drawRect(tape, _fill(kraft));
    c.drawRect(tape, _stroke);
    c.drawCircle(const Offset(120, 100), 15, _fill(kraft));
    c.drawCircle(const Offset(120, 100), 15, _stroke);
    c.drawCircle(const Offset(120, 100), 7, _stroke);
  }

  void _check(Canvas c) {
    _ground(c);
    _slip(c, const Rect.fromLTWH(70, 22, 84, 112));
    // The stamp: a ring, and a mark that is drawn in.
    const center = Offset(150, 108);
    c.drawCircle(center, 30, _fill(page));
    c.drawCircle(center, 30, _stroke);
    c.drawCircle(center, 24, _stroke);
    if (failed) {
      c.drawLine(center + const Offset(-10, -10), center + const Offset(10, 10), _stroke);
      c.drawLine(center + const Offset(10, -10), center + const Offset(-10, 10), _stroke);
      return;
    }
    final mark = Path()
      ..moveTo(center.dx - 12, center.dy + 1)
      ..lineTo(center.dx - 3, center.dy + 11)
      ..lineTo(center.dx + 13, center.dy - 10);
    c.drawPath(_partial(mark, stamp), _stroke);
  }

  @override
  bool shouldRepaint(_ArtPainter o) =>
      o.art != art ||
      o.ink != ink ||
      o.kraft != kraft ||
      o.page != page ||
      o.surface != surface ||
      o.stamp != stamp ||
      o.failed != failed;
}

/// Five segments for steps 1 to 5. Done: filled. Current: outlined and
/// raised (taller), with the kraft fill. Next: an empty outline. The text
/// "Step N of 5" under it says the same in words.
class StepProgress extends StatelessWidget {
  const StepProgress({super.key, required this.step, this.total = 5});
  final int step;
  final int total;

  @override
  Widget build(BuildContext context) {
    final ink = AppTheme.ink(context);
    return ExcludeSemantics(
      child: SizedBox(
        height: 14,
        child: Row(
          children: [
            for (var i = 1; i <= total; i++) ...[
              if (i > 1) const SizedBox(width: 6),
              Expanded(
                child: Align(
                  alignment: Alignment.center,
                  child: Container(
                    key: Key('progress-$i-${i < step ? 'done' : i == step ? 'current' : 'next'}'),
                    height: i == step ? 14 : 8,
                    decoration: BoxDecoration(
                      color: i < step
                          ? ink
                          : i == step
                          ? AppTheme.kraft(context)
                          : Colors.transparent,
                      border: Border.all(color: i < step || i == step ? ink : AppTheme.muted(context), width: 2),
                      borderRadius: BorderRadius.circular(4),
                    ),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
