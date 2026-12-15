import 'dart:typed_data';
import 'dart:ui' show Rect;

import 'package:image/image.dart' as img;

/// Input payload for [processAestheticPhoto], designed to be passed whole
/// into `compute()` so the heavy decode/crop/filter/encode work happens on
/// a background isolate and never blocks the UI thread.
class AestheticProcessingRequest {
  const AestheticProcessingRequest({
    required this.jpegBytes,
    required this.cropRectFraction,
    required this.addWhiteBorder,
    required this.applyWarmFilter,
    this.jpegQuality = 92,
  });

  /// Raw bytes straight out of `CameraController.takePicture()`.
  final Uint8List jpegBytes;

  /// Aesthetic crop box as 0..1 fractions of the *upright* photo. May be
  /// null to skip cropping (keep the full frame).
  final Rect? cropRectFraction;

  /// Whether to add a minimalist white gallery-style border.
  final bool addWhiteBorder;

  /// Whether to apply a simple warm, filmic color grade.
  final bool applyWarmFilter;

  /// JPEG encoding quality (0-100) for the final output.
  final int jpegQuality;
}

/// Decodes, auto-rotates (EXIF bake), crops, optionally filters/frames, and
/// re-encodes a captured photo. Intended to be run via `compute()`.
Uint8List processAestheticPhoto(AestheticProcessingRequest request) {
  final decoded = img.decodeImage(request.jpegBytes);
  if (decoded == null) {
    throw const FormatException('Tidak bisa membaca data foto.');
  }

  // Normalize EXIF orientation so pixel data is physically upright before
  // we do any pixel-space math (crop rect fractions assume an upright
  // image, matching what `CompositionAnalyzer` computed on-device).
  var image = img.bakeOrientation(decoded);

  final cropFraction = request.cropRectFraction;
  if (cropFraction != null) {
    final left = (cropFraction.left * image.width).round().clamp(
      0,
      image.width - 1,
    );
    final top = (cropFraction.top * image.height).round().clamp(
      0,
      image.height - 1,
    );
    final right = (cropFraction.right * image.width).round().clamp(
      left + 1,
      image.width,
    );
    final bottom = (cropFraction.bottom * image.height).round().clamp(
      top + 1,
      image.height,
    );

    image = img.copyCrop(
      image,
      x: left,
      y: top,
      width: right - left,
      height: bottom - top,
    );
  }

  if (request.applyWarmFilter) {
    image = img.adjustColor(
      image,
      saturation: 1.12,
      contrast: 1.05,
      brightness: 1.02,
      // A gentle orange/red cast plus a slight cool shadow push mimics a
      // simple warm filmic grade without needing a full LUT.
      whites: img.ColorRgb8(255, 244, 230),
      blacks: img.ColorRgb8(10, 8, 12),
    );
  }

  if (request.addWhiteBorder) {
    final borderSize = (image.width * 0.045).round();
    image = img.copyExpandCanvas(
      image,
      padding: borderSize,
      position: img.ExpandCanvasPosition.center,
      backgroundColor: img.ColorRgb8(255, 255, 255),
    );
  }

  return Uint8List.fromList(
    img.encodeJpg(image, quality: request.jpegQuality),
  );
}
