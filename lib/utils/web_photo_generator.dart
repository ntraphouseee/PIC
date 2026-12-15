import 'dart:math' as math;
import 'dart:typed_data';

import 'package:image/image.dart' as img;

/// Input payload for [generateWebSimulatedPhoto], designed to be passed
/// whole into `compute()` so the (cheap, but still non-trivial) pixel
/// drawing work happens off the UI thread.
class WebSimulatedPhotoRequest {
  const WebSimulatedPhotoRequest({
    required this.aspectRatio,
    required this.isAligned,
    required this.tiltDegrees,
    this.width = 1080,
  });

  /// Width / height of the simulated shot, matching the aspect ratio the
  /// user picked on the (simulated) Web viewfinder.
  final double aspectRatio;

  /// Whether the simulated composition guidance was aligned at the moment
  /// the shutter was pressed, used to pick a flattering subject position
  /// and accent color for the generated frame.
  final bool isAligned;

  /// Simulated horizon tilt (degrees) set via the Web waterpass slider.
  final double tiltDegrees;

  /// Output image width in pixels; height is derived from [aspectRatio].
  final int width;
}

/// Builds a full-color, non-empty JPEG photo entirely on-device using the
/// `image` package, standing in for a real camera capture when running in
/// a browser (`kIsWeb`), where there is no actual camera sensor to read
/// from. The result is a warm gradient "golden hour" scene with a simple
/// subject silhouette, a horizon line that reacts to the simulated
/// waterpass tilt, and an accent border reflecting whether the frame was
/// aesthetically aligned.
Uint8List generateWebSimulatedPhoto(WebSimulatedPhotoRequest request) {
  final width = request.width;
  final height = (width / request.aspectRatio).round().clamp(1, 1 << 20);
  final photo = img.Image(width: width, height: height);

  final top = img.ColorRgb8(255, 201, 130);
  final bottom = img.ColorRgb8(94, 58, 173);
  for (var y = 0; y < height; y++) {
    final t = y / height;
    final r = (top.r + (bottom.r - top.r) * t).round();
    final g = (top.g + (bottom.g - top.g) * t).round();
    final b = (top.b + (bottom.b - top.b) * t).round();
    for (var x = 0; x < width; x++) {
      photo.setPixelRgb(x, y, r, g, b);
    }
  }

  // Horizon silhouette, tilted to reflect the simulated waterpass angle so
  // saved shots visibly respond to the slider.
  final tiltRad = request.tiltDegrees * math.pi / 180;
  final baseHorizonY = height * 0.7;
  for (var x = 0; x < width; x++) {
    final dx = x - width / 2;
    final wave = math.sin(x / width * math.pi * 2.4) * height * 0.03;
    final tiltOffset = dx * math.tan(tiltRad);
    final peakY = (baseHorizonY + wave + tiltOffset).round().clamp(
      0,
      height - 1,
    );
    img.drawLine(
      photo,
      x1: x,
      y1: peakY,
      x2: x,
      y2: height - 1,
      color: img.ColorRgb8(26, 19, 36),
    );
  }

  // Simple subject silhouette (head + body), placed on a Rule-of-Thirds
  // point when the simulated frame was aligned, centered otherwise.
  final subjectX = (request.isAligned ? width * 0.33 : width * 0.5).round();
  final subjectY = (height * 0.56).round();
  final subjectColor = img.ColorRgb8(18, 14, 22);
  img.fillCircle(
    photo,
    x: subjectX,
    y: subjectY - (height * 0.09).round(),
    radius: (width * 0.045).round(),
    color: subjectColor,
    antialias: true,
  );
  img.fillRect(
    photo,
    x1: subjectX - (width * 0.05).round(),
    y1: subjectY,
    x2: subjectX + (width * 0.05).round(),
    y2: subjectY + (height * 0.2).round(),
    color: subjectColor,
    radius: width * 0.02,
  );

  // Accent frame: glowing green/gold when the simulated composition was
  // aligned at capture time, soft white otherwise.
  final accent = request.isAligned
      ? img.ColorRgb8(184, 255, 92)
      : img.ColorRgb8(255, 255, 255);
  img.drawRect(
    photo,
    x1: 3,
    y1: 3,
    x2: width - 4,
    y2: height - 4,
    color: accent,
    thickness: 8,
  );

  return Uint8List.fromList(img.encodeJpg(photo, quality: 90));
}
