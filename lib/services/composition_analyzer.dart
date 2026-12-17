import 'dart:math' as math;

import 'package:material_ui/material_ui.dart' show Offset, Rect, Size;

import '../models/composition_guidance.dart';

/// Analyzes raw subject bounding boxes -- in *raw* (un-rotated) camera-sensor
/// pixel space -- and turns them into actionable, screen-space composition
/// guidance (Rule of Thirds / symmetry, direction arrows, alignment state and
/// an aesthetic crop suggestion).
///
/// Deliberately decoupled from any specific detector: on Android,
/// `CameraScreen` feeds it `google_mlkit_object_detection`'s
/// `DetectedObject.boundingBox`es; on iOS, it feeds it the single salient
/// region returned by the native Apple Vision saliency method channel (see
/// `CameraScreen._analyzeFrameWithVision`). Both ends up as a plain
/// `List<Rect>`, so this analyzer never needs to import or reference any
/// platform-specific detector package.
///
/// All the trigonometry needed to go from raw camera-sensor pixel space to
/// on-screen UI space lives here, so the rest of the app only has to deal
/// with ready-to-draw [Rect]s.
///
/// The framing heuristics are deliberately modeled on how a human
/// photographer, the kind of aesthetic framing curated on Pinterest, would
/// actually compose a shot, rather than mechanically snapping every subject
/// to the same fixed grid:
/// - Off-center, rule-of-thirds placement for a dynamic, editorial feel on
///   small/medium subjects; centered symmetry for a subject that already
///   dominates the frame, where symmetry reads better than a third.
/// - Headroom and side margins that adapt to the subject's own shape (tall
///   subjects get generous headroom like a portrait; wide subjects get
///   balanced side margins like a group or landscape shot).
/// - Negative space that scales with distance: a small, far subject reads
///   as an establishing shot and gets extra breathing room, while a large,
///   close subject gets a tighter, more intimate crop.
/// - Guidance copy that explains why a nudge helps the shot (negative
///   space, headroom, a stronger focal point) instead of a bare directive.
class CompositionAnalyzer {
  CompositionAnalyzer({
    this.minAreaFraction = 0.10,
    this.largeAreaFraction = 0.55,
    this.symmetryAreaFraction = 0.35,
    this.alignmentToleranceFraction = 0.06,
  });

  /// Below this fraction of the screen area, the subject is considered too
  /// small/far away.
  final double minAreaFraction;

  /// Above this fraction of the screen area, the subject is considered too
  /// large/close.
  final double largeAreaFraction;

  /// Above this fraction, a big/centered subject is framed with center
  /// symmetry instead of rule-of-thirds.
  final double symmetryAreaFraction;

  /// Aesthetic tolerance zone, as a fraction of the screen's smallest
  /// dimension, within which the subject is considered "aligned".
  final double alignmentToleranceFraction;

  /// Runs the full analysis pipeline for a single camera frame.
  ///
  /// - [boundingBoxes]: raw subject bounding boxes for this frame, in *raw*
  ///   (un-rotated) camera image pixel space. On Android this is every
  ///   `DetectedObject.boundingBox` from ML Kit; on iOS it's the single
  ///   salient region reported by the native Apple Vision saliency channel
  ///   (already converted from normalized fractions back into this same
  ///   raw-pixel space using [imageSize]).
  /// - [imageSize]: width/height of the camera image the boxes were computed
  ///   against.
  /// - [screenSize]: size, in logical pixels, of the preview area on screen.
  /// - [sensorOrientation]: `CameraDescription.sensorOrientation` of the
  ///   active (back) camera, in degrees (0/90/180/270).
  /// - [targetAspectRatio]: width/height of the aesthetic crop the user
  ///   picked (4:5, 3:4 or 16:9).
  CompositionGuidance analyze({
    required List<Rect> boundingBoxes,
    required Size imageSize,
    required Size screenSize,
    required int sensorOrientation,
    required double targetAspectRatio,
  }) {
    final defaultTarget = _defaultTargetRect(screenSize, targetAspectRatio);

    if (boundingBoxes.isEmpty ||
        imageSize.width <= 0 ||
        imageSize.height <= 0) {
      return CompositionGuidance.noSubject(targetRect: defaultTarget);
    }

    // 1) Pick the most prominent box (largest on-screen area). This is the
    // subject the photographer most likely intends to capture.
    Rect? primaryRaw;
    Rect? primaryScreenRect;
    double primaryArea = -1;

    for (final box in boundingBoxes) {
      final screenRect = _mapRectToScreen(
        box,
        imageSize,
        sensorOrientation,
        screenSize,
      );
      final area = screenRect.width * screenRect.height;
      if (area > primaryArea) {
        primaryArea = area;
        primaryRaw = box;
        primaryScreenRect = screenRect;
      }
    }

    if (primaryRaw == null || primaryScreenRect == null) {
      return CompositionGuidance.noSubject(targetRect: defaultTarget);
    }

    final screenArea = screenSize.width * screenSize.height;
    final areaFraction = screenArea == 0 ? 0.0 : primaryArea / screenArea;

    // 2) Decide the ideal composition point: center-symmetry for large
    // subjects, otherwise the nearest Rule of Thirds intersection.
    final objectCenter = primaryScreenRect.center;
    final useSymmetry = areaFraction >= symmetryAreaFraction;
    final idealCenter = useSymmetry
        ? _symmetryCenter(screenSize)
        : _nearestThirdsIntersection(objectCenter, screenSize);

    final targetRect = Rect.fromCenter(
      center: idealCenter,
      width: primaryScreenRect.width,
      height: primaryScreenRect.height,
    );

    // 3) Direction & distance guidance.
    final tolerancePx =
        math.min(screenSize.width, screenSize.height) *
        alignmentToleranceFraction;

    final dx = idealCenter.dx - objectCenter.dx;
    final dy = idealCenter.dy - objectCenter.dy;

    final horizontalDirection = dx.abs() <= tolerancePx
        ? GuidanceDirection.none
        : (dx > 0 ? GuidanceDirection.right : GuidanceDirection.left);
    final verticalDirection = dy.abs() <= tolerancePx
        ? GuidanceDirection.none
        : (dy > 0 ? GuidanceDirection.down : GuidanceDirection.up);

    final DistanceHint distanceHint;
    if (areaFraction < minAreaFraction) {
      distanceHint = DistanceHint.moveCloser;
    } else if (areaFraction > largeAreaFraction) {
      distanceHint = DistanceHint.moveBack;
    } else {
      distanceHint = DistanceHint.none;
    }

    final isPositioned =
        horizontalDirection == GuidanceDirection.none &&
        verticalDirection == GuidanceDirection.none;
    final isProportioned = distanceHint == DistanceHint.none;
    final isAligned = isPositioned && isProportioned;

    final message = _buildMessage(
      horizontalDirection,
      verticalDirection,
      distanceHint,
      useSymmetry,
      isAligned,
    );

    // 4) Aesthetic crop suggestion, expressed as fractions of the upright
    // captured photo (see [CompositionGuidance.cropRectFraction] docs).
    final cropFraction = _suggestCropFraction(
      objectRaw: primaryRaw,
      imageSize: imageSize,
      sensorOrientation: sensorOrientation,
      targetAspectRatio: targetAspectRatio,
      areaFraction: areaFraction,
    );

    return CompositionGuidance(
      hasSubject: true,
      isAligned: isAligned,
      horizontalDirection: horizontalDirection,
      verticalDirection: verticalDirection,
      distanceHint: distanceHint,
      message: message,
      objectRect: primaryScreenRect,
      targetRect: targetRect,
      cropRectFraction: cropFraction,
    );
  }

  String _buildMessage(
    GuidanceDirection horizontal,
    GuidanceDirection vertical,
    DistanceHint distanceHint,
    bool useSymmetry,
    bool isAligned,
  ) {
    if (isAligned) {
      return useSymmetry
          ? 'Simetris & rapi di tengah. Jepret!'
          : 'Komposisi estetik pas di titik emas. Jepret!';
    }

    final parts = <String>[];
    if (horizontal == GuidanceDirection.left) {
      parts.add(
        useSymmetry
            ? 'Geser kamera ke kiri agar simetris'
            : 'Geser kamera ke kiri, beri ruang negatif',
      );
    }
    if (horizontal == GuidanceDirection.right) {
      parts.add(
        useSymmetry
            ? 'Geser kamera ke kanan agar simetris'
            : 'Geser kamera ke kanan, beri ruang negatif',
      );
    }
    if (vertical == GuidanceDirection.up) {
      parts.add(
        useSymmetry
            ? 'Geser kamera ke atas'
            : 'Geser kamera ke atas untuk headroom pas',
      );
    }
    if (vertical == GuidanceDirection.down) {
      parts.add(
        useSymmetry
            ? 'Geser kamera ke bawah'
            : 'Geser kamera ke bawah, kurangi ruang kosong',
      );
    }
    if (distanceHint == DistanceHint.moveCloser) {
      parts.add('Dekatkan kamera, subjek jadi fokus utama');
    }
    if (distanceHint == DistanceHint.moveBack) {
      parts.add('Mundur sedikit, beri ruang bernapas di sekitar subjek');
    }
    if (parts.isEmpty) return 'Komposisi estetik pas. Jepret!';
    return parts.join(' & ');
  }

  /// Default/fallback target box shown before any subject is detected: a
  /// centered box sized to the chosen aspect ratio's safe area.
  Rect _defaultTargetRect(Size screenSize, double targetAspectRatio) {
    final center = _symmetryCenter(screenSize);
    final width = screenSize.width * 0.5;
    final height = width / targetAspectRatio;
    return Rect.fromCenter(center: center, width: width, height: height);
  }

  /// Slightly above true-center, to account for the natural headroom a
  /// portrait/centered subject needs above its head.
  Offset _symmetryCenter(Size screenSize) {
    return Offset(screenSize.width / 2, screenSize.height * 0.48);
  }

  /// The 4 Rule-of-Thirds intersection points for [screenSize].
  List<Offset> _thirdsIntersections(Size screenSize) {
    final x1 = screenSize.width / 3;
    final x2 = screenSize.width * 2 / 3;
    final y1 = screenSize.height / 3;
    final y2 = screenSize.height * 2 / 3;
    return [Offset(x1, y1), Offset(x2, y1), Offset(x1, y2), Offset(x2, y2)];
  }

  /// Picks the Rule-of-Thirds point closest to [objectCenter], so the
  /// suggested move is always the shortest/most natural one.
  Offset _nearestThirdsIntersection(Offset objectCenter, Size screenSize) {
    final points = _thirdsIntersections(screenSize);
    points.sort(
      (a, b) => (a - objectCenter).distanceSquared.compareTo(
        (b - objectCenter).distanceSquared,
      ),
    );
    return points.first;
  }

  /// Rotates [point] from raw camera-sensor pixel space into the upright
  /// display space, following [sensorOrientation] (a multiple of 90°).
  Offset _rotatePoint(Offset point, Size imageSize, int sensorOrientation) {
    final w = imageSize.width;
    final h = imageSize.height;
    switch (sensorOrientation % 360) {
      case 90:
        return Offset(h - point.dy, point.dx);
      case 180:
        return Offset(w - point.dx, h - point.dy);
      case 270:
        return Offset(point.dy, w - point.dx);
      default:
        return point;
    }
  }

  /// Size of the camera image once rotated upright.
  Size _rotatedImageSize(Size imageSize, int sensorOrientation) {
    final r = sensorOrientation % 360;
    if (r == 90 || r == 270) {
      return Size(imageSize.height, imageSize.width);
    }
    return imageSize;
  }

  /// Maps a single raw-sensor-space point to screen space, assuming the
  /// preview is displayed full-bleed with `BoxFit.cover` (the same way
  /// `CameraScreen` renders its live preview).
  Offset _mapPointToScreen(
    Offset rawPoint,
    Size imageSize,
    int sensorOrientation,
    Size screenSize,
  ) {
    final rotated = _rotatePoint(rawPoint, imageSize, sensorOrientation);
    final rotatedSize = _rotatedImageSize(imageSize, sensorOrientation);

    final scale = math.max(
      screenSize.width / rotatedSize.width,
      screenSize.height / rotatedSize.height,
    );
    final scaledWidth = rotatedSize.width * scale;
    final scaledHeight = rotatedSize.height * scale;
    final dx = (screenSize.width - scaledWidth) / 2;
    final dy = (screenSize.height - scaledHeight) / 2;

    return Offset(rotated.dx * scale + dx, rotated.dy * scale + dy);
  }

  Rect _mapRectToScreen(
    Rect rawRect,
    Size imageSize,
    int sensorOrientation,
    Size screenSize,
  ) {
    final p1 = _mapPointToScreen(
      rawRect.topLeft,
      imageSize,
      sensorOrientation,
      screenSize,
    );
    final p2 = _mapPointToScreen(
      rawRect.bottomRight,
      imageSize,
      sensorOrientation,
      screenSize,
    );
    return Rect.fromLTRB(
      math.min(p1.dx, p2.dx),
      math.min(p1.dy, p2.dy),
      math.max(p1.dx, p2.dx),
      math.max(p1.dy, p2.dy),
    );
  }

  /// Maps a raw (un-rotated, raw-sensor-pixel-space) rectangle straight into
  /// on-screen logical-pixel space, using the exact same rotation +
  /// `BoxFit.cover` math [analyze] applies to every detected bounding box.
  ///
  /// Exposed publicly so `CameraScreen`'s iOS-only Aesthetic Composition
  /// Finder pipeline can map the native Apple Vision `targetBox` (already
  /// ideally sized/centered by `AppDelegate.swift`) straight onto the
  /// screen, without being re-centered through the Rule-of-Thirds/symmetry
  /// logic [analyze] applies when deciding where a *detected subject*
  /// should ideally go.
  Rect mapRawRectToScreen({
    required Rect rawRect,
    required Size imageSize,
    required int sensorOrientation,
    required Size screenSize,
  }) {
    return _mapRectToScreen(rawRect, imageSize, sensorOrientation, screenSize);
  }

  /// Rotates a raw (un-rotated), *normalized* (0..1) fraction rectangle into
  /// upright, normalized fraction space.
  ///
  /// Used to turn the native Vision `targetBox` fraction straight into the
  /// final aesthetic crop fraction handed to `ResultScreen`: it mirrors the
  /// rotation half of [_suggestCropFraction] but skips its extra
  /// breathing-room margins, since the iOS target box already has the right
  /// size and aspect ratio baked in natively.
  Rect mapRawFractionRectToUpright({
    required Rect fractionRect,
    required int sensorOrientation,
  }) {
    const unitSquare = Size(1, 1);
    final p1 = _rotatePoint(
      fractionRect.topLeft,
      unitSquare,
      sensorOrientation,
    );
    final p2 = _rotatePoint(
      fractionRect.bottomRight,
      unitSquare,
      sensorOrientation,
    );
    return Rect.fromLTRB(
      math.min(p1.dx, p2.dx),
      math.min(p1.dy, p2.dy),
      math.max(p1.dx, p2.dx),
      math.max(p1.dy, p2.dy),
    );
  }

  /// Builds an aesthetic crop box (as 0..1 fractions of the upright image)
  /// around [objectRaw] with proportional headroom, matching
  /// [targetAspectRatio].
  Rect _suggestCropFraction({
    required Rect objectRaw,
    required Size imageSize,
    required int sensorOrientation,
    required double targetAspectRatio,
    required double areaFraction,
  }) {
    final rotatedSize = _rotatedImageSize(imageSize, sensorOrientation);
    final p1 = _rotatePoint(objectRaw.topLeft, imageSize, sensorOrientation);
    final p2 = _rotatePoint(
      objectRaw.bottomRight,
      imageSize,
      sensorOrientation,
    );
    final subjectRect = Rect.fromLTRB(
      math.min(p1.dx, p2.dx),
      math.min(p1.dy, p2.dy),
      math.max(p1.dx, p2.dx),
      math.max(p1.dy, p2.dy),
    );

    // Breathing room is shaped around the subject the way a photographer
    // would naturally frame it, instead of one fixed margin for every shot:
    //
    // - Subject shape: a tall/narrow subject (a person, a single flower)
    //   reads as a portrait and wants generous headroom above; a
    //   wide/horizontal subject (a group, a pet lying down) reads as a
    //   landscape-style shot and looks better with its space distributed
    //   evenly left/right instead of stacked on top.
    // - Subject distance: a small, far-away subject reads as an
    //   establishing/environmental shot, which aesthetic photography
    //   references usually give extra negative space; a large, close
    //   subject already fills the frame and looks best with a tighter,
    //   more intimate crop instead of padding it further.
    final subjectAspect = subjectRect.width / subjectRect.height;
    final isTallSubject = subjectAspect < 0.85;
    final isWideSubject = subjectAspect > 1.25;

    final breathingRoom = areaFraction < 0.2
        ? 1.25
        : (areaFraction > 0.45 ? 0.85 : 1.0);

    final sideMargin = (isWideSubject ? 0.45 : 0.32) * breathingRoom;
    final topMargin =
        (isTallSubject ? 0.6 : (isWideSubject ? 0.3 : 0.5)) * breathingRoom;
    final bottomMargin = (isWideSubject ? 0.3 : 0.22) * breathingRoom;

    var left = subjectRect.left - subjectRect.width * sideMargin;
    var right = subjectRect.right + subjectRect.width * sideMargin;
    var top = subjectRect.top - subjectRect.height * topMargin;
    var bottom = subjectRect.bottom + subjectRect.height * bottomMargin;

    var cropWidth = right - left;
    var cropHeight = bottom - top;

    // Force the crop box onto the requested aspect ratio by growing the
    // shorter dimension around its own center.
    final currentRatio = cropWidth / cropHeight;
    if (currentRatio > targetAspectRatio) {
      // Too wide: grow height.
      final neededHeight = cropWidth / targetAspectRatio;
      final extra = (neededHeight - cropHeight) / 2;
      top -= extra;
      bottom += extra;
      cropHeight = neededHeight;
    } else if (currentRatio < targetAspectRatio) {
      // Too tall: grow width.
      final neededWidth = cropHeight * targetAspectRatio;
      final extra = (neededWidth - cropWidth) / 2;
      left -= extra;
      right += extra;
      cropWidth = neededWidth;
    }

    // Clamp to the image bounds, preserving aspect ratio as best as
    // possible by shifting the box back inside the frame first.
    if (left < 0) {
      right -= left;
      left = 0;
    }
    if (top < 0) {
      bottom -= top;
      top = 0;
    }
    if (right > rotatedSize.width) {
      final overflow = right - rotatedSize.width;
      left -= overflow;
      right = rotatedSize.width;
    }
    if (bottom > rotatedSize.height) {
      final overflow = bottom - rotatedSize.height;
      top -= overflow;
      bottom = rotatedSize.height;
    }
    left = left.clamp(0, rotatedSize.width);
    top = top.clamp(0, rotatedSize.height);
    right = right.clamp(0, rotatedSize.width);
    bottom = bottom.clamp(0, rotatedSize.height);

    return Rect.fromLTRB(
      left / rotatedSize.width,
      top / rotatedSize.height,
      right / rotatedSize.width,
      bottom / rotatedSize.height,
    );
  }
}
