import 'package:material_ui/material_ui.dart' show Offset, Rect;

/// Horizontal/vertical shift direction the photographer should apply so the
/// subject lands on its ideal composition point.
enum GuidanceDirection { none, left, right, up, down }

/// Suggests how far the photographer is standing from the subject.
enum DistanceHint { none, moveCloser, moveBack }

/// Structured result produced by `CompositionAnalyzer` for a single analyzed
/// camera frame. Everything expressed in *screen/UI* pixel space has already
/// been transformed from raw sensor coordinates, and is ready to be painted
/// directly by `CompositionOverlay`.
class CompositionGuidance {
  const CompositionGuidance({
    required this.hasSubject,
    required this.isAligned,
    required this.horizontalDirection,
    required this.verticalDirection,
    required this.distanceHint,
    required this.message,
    this.objectRect,
    required this.targetRect,
    this.cropRectFraction,
  });

  /// Whether a suitable primary subject was found in this frame.
  final bool hasSubject;

  /// True when the subject is positioned inside the aesthetic tolerance zone
  /// (both axes) and its apparent size is within the proportional range.
  final bool isAligned;

  /// Direction the subject needs to move on the horizontal axis.
  final GuidanceDirection horizontalDirection;

  /// Direction the subject needs to move on the vertical axis.
  final GuidanceDirection verticalDirection;

  /// Whether the photographer should move closer/back from the subject.
  final DistanceHint distanceHint;

  /// Ready-to-display instruction, e.g. "Geser ke kanan atas & luruskan HP".
  final String message;

  /// Bounding box of the detected subject, already mapped to screen space.
  /// Null when [hasSubject] is false.
  final Rect? objectRect;

  /// Ideal composition box (rule-of-thirds intersection or center-symmetry),
  /// in screen space. Always available so the overlay can draw a ghost
  /// target frame even before a subject is detected.
  final Rect targetRect;

  /// Aesthetic crop box expressed as *fractions* (0..1) of the final, upright
  /// captured photo. Using fractions instead of absolute pixels lets the
  /// same guidance be applied to the (lower-res) live preview frame and to
  /// the (much higher-res) image coming out of `takePicture()`.
  final Rect? cropRectFraction;

  /// Convenience default used while the camera has not produced a frame yet,
  /// or while no object is currently detected.
  factory CompositionGuidance.noSubject({
    required Rect targetRect,
    String message = 'Arahkan kamera ke objek utama',
  }) {
    return CompositionGuidance(
      hasSubject: false,
      isAligned: false,
      horizontalDirection: GuidanceDirection.none,
      verticalDirection: GuidanceDirection.none,
      distanceHint: DistanceHint.none,
      message: message,
      objectRect: null,
      targetRect: targetRect,
      cropRectFraction: null,
    );
  }

  /// Center point of [targetRect], exposed for drawing the direction arrow.
  Offset get targetCenter => targetRect.center;
}
