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
  /// null to skip cropping (keep the full frame). May also carry
  /// `NaN`/`Infinity`/degenerate values coming from live composition-
  /// guidance math (division, rotation, aspect-ratio scaling on an
  /// edge-case camera frame) -- see [_safeCrop], which guards against
  /// exactly that instead of trusting this blindly.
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
///
/// Always returns a valid, non-empty JPEG [Uint8List]: every crop/resize
/// calculation below is guarded against non-positive dimensions and
/// `NaN`/`Infinity` ratios, and any unexpected failure during the
/// optional crop/filter/border steps falls back to re-encoding the plain,
/// upright photo instead of throwing.
Uint8List processAestheticPhoto(AestheticProcessingRequest request) {
  final decoded = img.decodeImage(request.jpegBytes);
  if (decoded == null) {
    throw const FormatException('Tidak bisa membaca data foto.');
  }

  // Normalize EXIF orientation so pixel data is physically upright before
  // we do any pixel-space math (crop rect fractions assume an upright
  // image, matching what `CompositionAnalyzer` computed on-device).
  var image = img.bakeOrientation(decoded);

  // Known-good fallback: whatever happens below, we can always re-encode
  // this plain, upright, already-decoded image instead of surfacing an
  // error to the user.
  final fallback = image;

  // A successfully decoded image should never have non-positive
  // dimensions, but bail out before any crop/resize math ever touches it
  // if it somehow does (e.g. a corrupt/degenerate source).
  if (!_hasValidDimensions(image.width, image.height)) {
    return Uint8List.fromList(
      img.encodeJpg(fallback, quality: request.jpegQuality),
    );
  }

  try {
    final cropFraction = request.cropRectFraction;
    if (cropFraction != null) {
      final cropped = _safeCrop(image, cropFraction);
      if (cropped != null) {
        image = cropped;
      }
    }

    if (request.applyWarmFilter &&
        _hasValidDimensions(image.width, image.height)) {
      image = _applyWarmFilter(image);
    }

    if (request.addWhiteBorder &&
        _hasValidDimensions(image.width, image.height)) {
      // `.round()` is always safe here: `image.width` is a known-positive
      // `int` and `0.045` is a finite constant, so the product can never
      // be `NaN`/`Infinity`. The explicit clamp is still kept as a second
      // safety net in case this calculation ever changes.
      final borderSize = (image.width * 0.045).round().clamp(0, image.width);
      if (borderSize > 0) {
        image = img.copyExpandCanvas(
          image,
          padding: borderSize,
          position: img.ExpandCanvasPosition.center,
          backgroundColor: img.ColorRgb8(255, 255, 255),
        );
      }
    }

    return Uint8List.fromList(
      img.encodeJpg(image, quality: request.jpegQuality),
    );
  } catch (_) {
    // Any unexpected arithmetic/codec failure during crop/filter/border
    // (e.g. a `NaN` slipping through, or an otherwise non-standard input
    // dimension) falls back to the plain, upright photo rather than
    // surfacing a processing error to the user -- a slightly less
    // polished result always beats a broken capture flow.
    return Uint8List.fromList(
      img.encodeJpg(fallback, quality: request.jpegQuality),
    );
  }
}

/// Applies a very soft, safe warm color grade: a gentle per-channel RGB
/// multiply (push red/green up slightly, pull blue down slightly) plus a
/// touch of saturation for a filmic feel.
///
/// Deliberately avoids `img.adjustColor`'s `blacks`/`whites` parameters: in
/// `image` 4.13.1, passing `blacks`/`whites` without also passing `mids`
/// leaves every channel's midtone gamma at `1.0 / (1.0 + 2.0 * (0 - 0.5))`
/// = `1.0 / 0.0` = infinity, which turns the per-pixel `pow(x, infinity)`
/// remap into a hard black/white threshold, exactly the broken look this
/// replaces. A plain per-channel multiply has no such edge case:
/// `PixelUint8.r/g/b` setters already clamp to 0..255, so the result can
/// never overflow/underflow no matter how bright the source pixel is.
img.Image _applyWarmFilter(img.Image image) {
  const redFactor = 1.05;
  const greenFactor = 1.02;
  const blueFactor = 0.94;
  for (final pixel in image) {
    pixel
      ..r = pixel.r * redFactor
      ..g = pixel.g * greenFactor
      ..b = pixel.b * blueFactor;
  }
  return img.adjustColor(image, saturation: 1.08);
}

/// True when [width]/[height] are usable pixel dimensions: strictly
/// positive integers. Guards every crop/resize calculation below from
/// ever dividing by (or multiplying/rounding) a non-positive dimension.
bool _hasValidDimensions(int width, int height) => width > 0 && height > 0;

/// Mean normalized luminance (0..1) of a JPEG, used to detect the rare but
/// known `camera` plugin bug where `takePicture()` returns an almost-solid-
/// black still frame (sensor/pipeline glitch -- see upstream
/// flutter/flutter#195584) even though the live preview looked fine.
///
/// Decodes [jpegBytes], downsizes to a small thumbnail first (cheap: this
/// only needs to be roughly right, not pixel-perfect), then averages every
/// pixel's `luminanceNormalized`. Designed to run via `compute()` so the
/// decode never blocks the UI thread. Returns `null` if the bytes can't be
/// decoded at all, so callers can simply skip the black-frame check instead
/// of treating a decode failure as "definitely black".
double? estimateMeanLuminance(Uint8List jpegBytes) {
  final decoded = img.decodeImage(jpegBytes);
  if (decoded == null || !_hasValidDimensions(decoded.width, decoded.height)) {
    return null;
  }
  const sampleSize = 32;
  final thumbnail = img.copyResize(
    decoded,
    width: sampleSize,
    height: sampleSize,
  );
  if (thumbnail.isEmpty) return null;

  var total = 0.0;
  var count = 0;
  for (final pixel in thumbnail) {
    total += pixel.luminanceNormalized;
    count++;
  }
  if (count == 0) return null;
  return total / count;
}

/// Clamps a crop fraction into the valid `0..1` range, returning `null`
/// when [value] is `NaN`/`Infinity` (and therefore unusable) instead of
/// ever passing it on to a `.round()`/`.clamp()` call.
double? _safeFraction(double value) {
  if (!value.isFinite) return null;
  if (value < 0) return 0.0;
  if (value > 1) return 1.0;
  return value;
}

/// Crops [image] to [cropFraction] (0..1 fractions of [image]'s own
/// width/height), guarding every intermediate value against
/// `NaN`/`Infinity`/non-positive dimensions so a bad composition-guidance
/// crop suggestion (e.g. a zero-area detected-object box, or a stale
/// screen-size-zero frame) can never crash the whole photo-processing
/// pipeline with an "Unsupported operation: NaN" error.
///
/// Returns `null` (meaning "skip cropping, keep the full frame") whenever
/// the resulting crop box would be invalid or degenerate.
img.Image? _safeCrop(img.Image image, Rect cropFraction) {
  final width = image.width;
  final height = image.height;
  if (!_hasValidDimensions(width, height)) return null;

  // Clamp the *fractions* first (before multiplying by pixel dimensions)
  // so an out-of-range or non-finite suggestion can never translate into
  // an out-of-bounds or `NaN` pixel rect.
  final leftFraction = _safeFraction(cropFraction.left);
  final topFraction = _safeFraction(cropFraction.top);
  final rightFraction = _safeFraction(cropFraction.right);
  final bottomFraction = _safeFraction(cropFraction.bottom);
  if (leftFraction == null ||
      topFraction == null ||
      rightFraction == null ||
      bottomFraction == null) {
    return null;
  }

  final left = (leftFraction * width).round().clamp(0, width - 1);
  final top = (topFraction * height).round().clamp(0, height - 1);
  final right = (rightFraction * width).round().clamp(left + 1, width);
  final bottom = (bottomFraction * height).round().clamp(top + 1, height);

  final cropWidth = right - left;
  final cropHeight = bottom - top;
  if (cropWidth <= 0 || cropHeight <= 0) return null;

  return img.copyCrop(
    image,
    x: left,
    y: top,
    width: cropWidth,
    height: cropHeight,
  );
}
