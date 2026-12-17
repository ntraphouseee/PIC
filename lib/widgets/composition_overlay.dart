import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../models/composition_guidance.dart';

/// Paints the live "Aesthetic Composition Finder" UI on top of the camera
/// preview, mirroring the Framed app: a Rule-of-Thirds grid with 4 focus
/// points, a rounded, softly glowing solid-yellow "Best Aesthetic Crop Frame"
/// target box that turns solid green once aligned, a fixed "+" crosshair at
/// the current camera-aim (screen center), a dashed yellow guide line
/// connecting the crosshair to the target box's center whenever they aren't
/// yet aligned, and a horizon leveler driven by accelerometer data.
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
  // Soft, Framed-style yellow used for the "Best Aesthetic Crop Frame" target
  // box while the subject is not yet aligned with the suggested composition.
  static const _targetYellowGlow = Color(0xFFFFF59D);
  static const _targetYellowStroke = Color(0xFFFFE082);

  // Fractions of the painter's own size (== the full screen, since this
  // overlay sits outside `CameraScreen`'s `SafeArea`) kept clear of the
  // target box so it never visually touches the status pill at the top or
  // the instruction/zoom/aspect/shutter control row at the bottom, no matter
  // how large the native-computed target box happened to be.
  static const _topSafeInsetFraction = 0.12;
  static const _bottomSafeInsetFraction = 0.26;
  static const _sideSafeInsetFraction = 0.05;

  @override
  void paint(Canvas canvas, Size size) {
    final safeTargetRect = _clampToSafeViewport(guidance.targetRect, size);
    _paintThirdsGrid(canvas, size);
    _paintTargetFrame(canvas, safeTargetRect);
    _paintCrosshairAndGuide(canvas, size, safeTargetRect);
    _paintHorizonLeveler(canvas, size);
  }

  /// Shrinks and/or repositions [rect] so it always fits fully inside a safe
  /// interior of [screenSize] -- clear of [_topSafeInsetFraction]/
  /// [_bottomSafeInsetFraction]/[_sideSafeInsetFraction] on every edge.
  ///
  /// The native-computed "Best Aesthetic Crop Frame" is already sized to a
  /// sensible 42%-60% of screen width, but this clamp guarantees it never
  /// stretches from under the status pill all the way to the shutter row on
  /// unusual screen sizes. Oversized boxes are scaled down around their own
  /// center, preserving aspect ratio, instead of just clipped, so the drawn
  /// frame always stays a clean rounded rectangle.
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

  /// Draws the "Best Aesthetic Crop Frame" as a rounded, solid-stroke
  /// rectangle with a soft outer glow -- soft yellow while still composing,
  /// turning solid green once the crosshair and zoom are aligned with it.
  void _paintTargetFrame(Canvas canvas, Rect targetRect) {
    final isAligned = guidance.isAligned;
    final color = isAligned ? _aligned : _targetYellowStroke;
    final glowColor = isAligned ? _aligned : _targetYellowGlow;
    final rrect = RRect.fromRectAndRadius(
      targetRect,
      const Radius.circular(20),
    );

    // Soft outer glow: a wider, blurred, low-alpha stroke drawn first so the
    // crisp main stroke reads as "glowing" rather than just colored.
    final glowPaint = Paint()
      ..color = glowColor.withValues(alpha: 0.55)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 12
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 10);
    canvas.drawRRect(rrect, glowPaint);

    final mainPaint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = isAligned ? 3 : 2.2;
    canvas.drawRRect(rrect, mainPaint);
  }

  /// Strokes [path] as a dashed line, used for the dashed crosshair-to-target
  /// guide line.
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

  /// Draws a small "+" crosshair fixed at the current camera-aim point
  /// (screen center) and, whenever it isn't yet aligned with the target box,
  /// a soft dashed yellow line connecting the crosshair to the target box's
  /// center -- the live "move the phone this way" guide.
  void _paintCrosshairAndGuide(Canvas canvas, Size size, Rect targetRect) {
    final isAligned = guidance.isAligned;
    final screenCenter = Offset(size.width / 2, size.height / 2);
    final targetCenter = targetRect.center;
    final color = isAligned ? _aligned : Colors.white;

    if (!isAligned && (targetCenter - screenCenter).distance > 14) {
      final linePaint = Paint()
        ..color = _targetYellowStroke.withValues(alpha: 0.9)
        ..strokeWidth = 2
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round;
      _drawDashedPath(
        canvas,
        Path()
          ..moveTo(screenCenter.dx, screenCenter.dy)
          ..lineTo(targetCenter.dx, targetCenter.dy),
        linePaint,
        dashLength: 6,
        gapLength: 5,
      );
    }

    // "+" cross mark at the fixed screen-center crosshair (current
    // camera-aim point).
    const crossHalf = 11.0;
    final crossPaint = Paint()
      ..color = color
      ..strokeWidth = 2.5
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(
      screenCenter - const Offset(crossHalf, 0),
      screenCenter + const Offset(crossHalf, 0),
      crossPaint,
    );
    canvas.drawLine(
      screenCenter - const Offset(0, crossHalf),
      screenCenter + const Offset(0, crossHalf),
      crossPaint,
    );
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
