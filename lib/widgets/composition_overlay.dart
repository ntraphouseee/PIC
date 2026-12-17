import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../models/composition_guidance.dart';

/// Paints the live composition-assist UI on top of the camera preview:
/// a Rule-of-Thirds grid with 4 focus points, the current detection box, a
/// rounded, softly glowing "Framed-style" gold target frame that turns solid
/// green once aligned, a horizon leveler driven by accelerometer data, and a
/// dashed direction guide (with a "+" mark) toward the ideal target point.
class CompositionOverlay extends StatelessWidget {
  const CompositionOverlay({
    super.key,
    required this.guidance,
    required this.tiltDegrees,
    this.levelToleranceDegrees = 2,
  });

  /// Latest composition analysis result for this frame.
  final CompositionGuidance guidance;

  /// Current device roll angle in degrees (0 = perfectly level).
  final double tiltDegrees;

  /// Tolerance, in degrees, within which the horizon line is shown green.
  final double levelToleranceDegrees;

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: CustomPaint(
        size: Size.infinite,
        painter: _CompositionPainter(
          guidance: guidance,
          tiltDegrees: tiltDegrees,
          levelToleranceDegrees: levelToleranceDegrees,
        ),
      ),
    );
  }
}

class _CompositionPainter extends CustomPainter {
  _CompositionPainter({
    required this.guidance,
    required this.tiltDegrees,
    required this.levelToleranceDegrees,
  });

  final CompositionGuidance guidance;
  final double tiltDegrees;
  final double levelToleranceDegrees;

  static const _aligned = Color(
    0xFFB8FF5C,
  ); // glowing green accent, used once aligned
  // Aesthetic yellow used for the Framed-style target framing box while the
  // subject is not yet aligned with the suggested composition.
  static const _targetGold = Color(0xFFFFC94A);

  // Fractions of the painter's own size (== the full screen, since this
  // overlay sits outside `CameraScreen`'s `SafeArea`) kept clear of the
  // target/object boxes so they never visually touch the status pill at the
  // top or the zoom/aspect/shutter control row at the bottom, no matter how
  // large a detected subject's own on-screen box happened to be.
  static const _topSafeInsetFraction = 0.12;
  static const _bottomSafeInsetFraction = 0.26;
  static const _sideSafeInsetFraction = 0.05;

  @override
  void paint(Canvas canvas, Size size) {
    final safeTargetRect = _clampToSafeViewport(guidance.targetRect, size);
    _paintThirdsGrid(canvas, size);
    _paintTargetFrame(canvas, safeTargetRect);
    _paintObjectBox(canvas, size);
    _paintDirectionGuide(canvas, safeTargetRect);
    _paintHorizonLeveler(canvas, size);
  }

  /// Shrinks and/or repositions [rect] so it always fits fully inside a safe
  /// interior of [screenSize] -- clear of [_topSafeInsetFraction]/
  /// [_bottomSafeInsetFraction]/[_sideSafeInsetFraction] on every edge.
  ///
  /// A detected subject can legitimately fill most of the raw camera frame
  /// (a close-up portrait, a large object), and the target box mirrors that
  /// subject's own on-screen size -- without this clamp, that box could
  /// stretch from under the status pill all the way to the shutter row.
  /// Oversized boxes are scaled down around their own center, preserving
  /// aspect ratio, instead of just clipped, so the drawn frame always stays
  /// a clean rounded rectangle.
  Rect _clampToSafeViewport(Rect rect, Size screenSize) {
    if (screenSize.width <= 0 || screenSize.height <= 0) return rect;

    final safeLeft = screenSize.width * _sideSafeInsetFraction;
    final safeRight = screenSize.width * (1 - _sideSafeInsetFraction);
    final safeTop = screenSize.height * _topSafeInsetFraction;
    final safeBottom = screenSize.height * (1 - _bottomSafeInsetFraction);
    final safeWidth = safeRight - safeLeft;
    final safeHeight = safeBottom - safeTop;
    if (safeWidth <= 0 || safeHeight <= 0) return rect;

    var width = rect.width;
    var height = rect.height;
    if (width <= 0 || height <= 0) {
      return Rect.fromLTWH(safeLeft, safeTop, safeWidth, safeHeight);
    }

    // Scale down (never up) around the rect's own center so an oversized
    // box shrinks to fit while keeping its aspect ratio and intended focus
    // point.
    final shrink = math.min(
      1.0,
      math.min(safeWidth / width, safeHeight / height),
    );
    width *= shrink;
    height *= shrink;
    final center = rect.center;

    // Re-center, then nudge fully inside the safe interior on each axis.
    var left = center.dx - width / 2;
    var top = center.dy - height / 2;
    left = left.clamp(safeLeft, math.max(safeLeft, safeRight - width));
    top = top.clamp(safeTop, math.max(safeTop, safeBottom - height));

    return Rect.fromLTWH(left, top, width, height);
  }

  void _paintThirdsGrid(Canvas canvas, Size size) {
    final linePaint = Paint()
      ..color = Colors.white.withValues(alpha: 0.35)
      ..strokeWidth = 1;

    final x1 = size.width / 3;
    final x2 = size.width * 2 / 3;
    final y1 = size.height / 3;
    final y2 = size.height * 2 / 3;

    canvas.drawLine(Offset(x1, 0), Offset(x1, size.height), linePaint);
    canvas.drawLine(Offset(x2, 0), Offset(x2, size.height), linePaint);
    canvas.drawLine(Offset(0, y1), Offset(size.width, y1), linePaint);
    canvas.drawLine(Offset(0, y2), Offset(size.width, y2), linePaint);

    final dotPaint = Paint()
      ..color = (guidance.isAligned ? _aligned : Colors.white).withValues(
        alpha: 0.85,
      );
    for (final point in [
      Offset(x1, y1),
      Offset(x2, y1),
      Offset(x1, y2),
      Offset(x2, y2),
    ]) {
      canvas.drawCircle(point, 3.5, dotPaint);
    }
  }

  /// Draws the suggested composition target as a rounded, gently glowing
  /// rectangle -- solid green once aligned, dashed gold (ala the Framed app)
  /// while the photographer is still adjusting.
  void _paintTargetFrame(Canvas canvas, Rect targetRect) {
    final isAligned = guidance.isAligned;
    final color = isAligned ? _aligned : _targetGold;
    final rrect = RRect.fromRectAndRadius(
      targetRect,
      const Radius.circular(16),
    );
    final path = Path()..addRRect(rrect);

    // Soft outer glow: a wider, blurred, low-alpha stroke drawn first so the
    // crisp main stroke reads as "glowing" rather than just colored.
    final glowPaint = Paint()
      ..color = color.withValues(alpha: 0.45)
      ..style = PaintingStyle.stroke
      ..strokeWidth = isAligned ? 10 : 8
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 8);
    if (isAligned) {
      canvas.drawRRect(rrect, glowPaint);
    } else {
      _drawDashedPath(canvas, path, glowPaint);
    }

    final mainPaint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = isAligned ? 3 : 2.2;
    if (isAligned) {
      canvas.drawRRect(rrect, mainPaint);
    } else {
      _drawDashedPath(canvas, path, mainPaint);
    }
  }

  /// Strokes [path] as a dashed line, used for both the dashed target frame
  /// and the subject-to-target direction guide.
  void _drawDashedPath(
    Canvas canvas,
    Path path,
    Paint paint, {
    double dashLength = 8,
    double gapLength = 6,
  }) {
    for (final metric in path.computeMetrics()) {
      var distance = 0.0;
      while (distance < metric.length) {
        final next = math.min(distance + dashLength, metric.length);
        canvas.drawPath(metric.extractPath(distance, next), paint);
        distance = next + gapLength;
      }
    }
  }

  void _paintObjectBox(Canvas canvas, Size size) {
    final rect = guidance.objectRect;
    if (rect == null) return;
    final paint = Paint()
      ..color = (guidance.isAligned ? _aligned : _targetGold).withValues(
        alpha: 0.9,
      )
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2;
    canvas.drawRRect(
      RRect.fromRectAndRadius(rect, const Radius.circular(6)),
      paint,
    );
  }

  /// Draws a dashed guide line from the subject's current focus point to the
  /// ideal Rule-of-Thirds target inside the gold framing box, capped with a
  /// small "+" cross mark on the target and a solid dot on the subject --
  /// mirrors the Framed app's live composition nudge.
  void _paintDirectionGuide(Canvas canvas, Rect targetRect) {
    if (guidance.isAligned || !guidance.hasSubject) return;
    final from = guidance.objectRect?.center;
    final to = targetRect.center;
    if (from == null) return;
    if ((to - from).distance < 12) return;

    final linePaint = Paint()
      ..color = _aligned
      ..strokeWidth = 2.5
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round;
    _drawDashedPath(
      canvas,
      Path()
        ..moveTo(from.dx, from.dy)
        ..lineTo(to.dx, to.dy),
      linePaint,
      dashLength: 6,
      gapLength: 5,
    );

    // "+" cross mark at the ideal target point.
    const crossHalf = 9.0;
    final crossPaint = Paint()
      ..color = _aligned
      ..strokeWidth = 2.5
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(
      to - const Offset(crossHalf, 0),
      to + const Offset(crossHalf, 0),
      crossPaint,
    );
    canvas.drawLine(
      to - const Offset(0, crossHalf),
      to + const Offset(0, crossHalf),
      crossPaint,
    );

    // Solid dot marking the subject's current focus point.
    canvas.drawCircle(from, 5, Paint()..color = _aligned);
  }

  void _paintHorizonLeveler(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    const halfWidth = 70.0;
    final isLevel = tiltDegrees.abs() <= levelToleranceDegrees;
    final color = isLevel ? _aligned : Colors.white;

    // Static reference line (always horizontal).
    final referencePaint = Paint()
      ..color = Colors.white.withValues(alpha: 0.4)
      ..strokeWidth = 1.5;
    canvas.drawLine(
      center - const Offset(halfWidth, 0),
      center + const Offset(halfWidth, 0),
      referencePaint,
    );

    // Rotating indicator line, following the device tilt.
    canvas.save();
    canvas.translate(center.dx, center.dy);
    canvas.rotate(-tiltDegrees * math.pi / 180);
    final indicatorPaint = Paint()
      ..color = color
      ..strokeWidth = 2.5
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(
      const Offset(-halfWidth, 0),
      const Offset(halfWidth, 0),
      indicatorPaint,
    );
    canvas.drawCircle(Offset.zero, 4, Paint()..color = color);
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _CompositionPainter oldDelegate) {
    return oldDelegate.guidance != guidance ||
        oldDelegate.tiltDegrees != tiltDegrees;
  }
}
