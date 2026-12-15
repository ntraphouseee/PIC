import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../models/composition_guidance.dart';

/// Paints the live composition-assist UI on top of the camera preview:
/// a Rule-of-Thirds grid with 4 focus points, the current detection box,
/// a ghost "target frame" that glows green/gold once aligned, a horizon
/// leveler driven by accelerometer data, and a dynamic direction arrow.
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

  static const _aligned = Color(0xFFB8FF5C); // glowing green/gold accent
  static const _neutral = Colors.white70;

  @override
  void paint(Canvas canvas, Size size) {
    _paintThirdsGrid(canvas, size);
    _paintTargetFrame(canvas, size);
    _paintObjectBox(canvas, size);
    _paintDirectionArrow(canvas, size);
    _paintHorizonLeveler(canvas, size);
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

  void _paintTargetFrame(Canvas canvas, Size size) {
    final color = guidance.isAligned ? _aligned : _neutral;
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = guidance.isAligned ? 3 : 1.5;

    if (guidance.isAligned) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          guidance.targetRect,
          const Radius.circular(8),
        ),
        paint,
      );
    } else {
      _drawDashedRect(canvas, guidance.targetRect, paint);
    }
  }

  void _drawDashedRect(Canvas canvas, Rect rect, Paint paint) {
    const dashLength = 8.0;
    const gapLength = 6.0;
    final path = Path()..addRect(rect);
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
      ..color = (guidance.isAligned ? _aligned : Colors.amberAccent)
          .withValues(alpha: 0.9)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2;
    canvas.drawRRect(
      RRect.fromRectAndRadius(rect, const Radius.circular(6)),
      paint,
    );
  }

  void _paintDirectionArrow(Canvas canvas, Size size) {
    if (guidance.isAligned || !guidance.hasSubject) return;
    final from = guidance.objectRect?.center;
    final to = guidance.targetCenter;
    if (from == null) return;
    if ((to - from).distance < 12) return;

    final paint = Paint()
      ..color = _aligned
      ..strokeWidth = 3
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round;

    canvas.drawLine(from, to, paint);

    final angle = (to - from).direction;
    const arrowSize = 14.0;
    final tip = to;
    final left =
        tip - Offset(math.cos(angle - 0.5), math.sin(angle - 0.5)) * arrowSize;
    final right =
        tip - Offset(math.cos(angle + 0.5), math.sin(angle + 0.5)) * arrowSize;

    final arrowPaint = Paint()
      ..color = _aligned
      ..style = PaintingStyle.fill;
    canvas.drawPath(
      Path()
        ..moveTo(tip.dx, tip.dy)
        ..lineTo(left.dx, left.dy)
        ..lineTo(right.dx, right.dy)
        ..close(),
      arrowPaint,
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
