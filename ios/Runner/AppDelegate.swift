import CoreVideo
import Flutter
import UIKit
import Vision

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)

    // Native Apple Vision saliency channel consumed by
    // `lib/screens/camera_screen.dart` (`_analyzeFrameWithVision`). This is
    // the iOS replacement for `google_mlkit_object_detection`, which is
    // Android-only -- no third-party ML dependency is used here at all,
    // only Apple's own on-device `Vision` framework.
    let messenger = engineBridge.applicationRegistrar.messenger()
    let visionChannel = FlutterMethodChannel(
      name: "com.pic.vision/saliency",
      binaryMessenger: messenger
    )
    visionChannel.setMethodCallHandler { call, result in
      guard call.method == "analyzeFrame" else {
        result(FlutterMethodNotImplemented)
        return
      }
      SaliencyAnalyzer.analyzeFrame(arguments: call.arguments, result: result)
    }
  }
}

/// Bridges throttled live-preview camera frames from Dart into Apple's
/// on-device Vision saliency model, entirely natively, implementing an
/// "Aesthetic Composition Finder": instead of just reporting a raw detected
/// bounding box, this computes a ready-to-draw, Framed-app-style ideal
/// composition frame (`targetBox`) centered on the most visually striking
/// point in the scene.
///
/// Dart (`_analyzeFrameWithVision`) ships the raw bi-planar `yuv420`
/// (`kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange`) plane bytes exactly as
/// `camera_avfoundation` produced them, since iOS's `ImageFormatGroup.yuv420`
/// is always bi-planar: plane 0 is full-resolution luma (Y), plane 1 is
/// half-resolution interleaved chroma (CbCr).
private enum SaliencyAnalyzer {
  /// Handles the `"analyzeFrame"` method call end-to-end: rebuilds a
  /// `CVPixelBuffer` from the raw Y/UV plane bytes, runs
  /// `VNGenerateAttentionBasedSaliencyImageRequest` on a background queue to
  /// find the single most visually interesting point in the frame, and
  /// resolves with a stable, proportional `targetBox` built around that
  /// point -- normalized (0.0-1.0) and already converted from Vision's
  /// bottom-left origin to Flutter's top-left origin.
  ///
  /// Never throws back to Dart as a `FlutterError`: any failure (missing
  /// arguments, pixel buffer allocation failure, no salient region found)
  /// simply resolves with `{"hasSubject": false}` so a single bad frame
  /// never disrupts the live camera preview or the throttled polling loop.
  static func analyzeFrame(arguments: Any?, result: @escaping FlutterResult) {
    guard
      let args = arguments as? [String: Any],
      let width = args["width"] as? Int,
      let height = args["height"] as? Int,
      let yData = (args["yBytes"] as? FlutterStandardTypedData)?.data,
      let uvData = (args["uvBytes"] as? FlutterStandardTypedData)?.data,
      let yBytesPerRow = args["yBytesPerRow"] as? Int,
      let uvBytesPerRow = args["uvBytesPerRow"] as? Int,
      width > 0,
      height > 0
    else {
      result(["hasSubject": false])
      return
    }

    // Aspect ratio (width / height) of the crop the user currently has
    // selected in `CameraScreen` (e.g. 0.8 for 4:5, 0.75 for 3:4, 0.5625 for
    // 16:9) -- falls back to the 4:5 default if Dart didn't send one.
    let rawAspectRatio = args["aspectRatio"] as? Double
    let aspectRatio = (rawAspectRatio != nil && rawAspectRatio! > 0) ? rawAspectRatio! : 0.8
    // `CameraDescription.sensorOrientation` of the active camera, needed to
    // know whether the raw (un-rotated) sensor frame's axes are swapped
    // relative to the final upright display, so the ideal box's width/height
    // fractions below line up with [aspectRatio] once Dart rotates them.
    let sensorOrientation = (args["sensorOrientation"] as? Int) ?? 0

    DispatchQueue.global(qos: .userInitiated).async {
      guard
        let pixelBuffer = makePixelBuffer(
          width: width,
          height: height,
          yData: yData,
          yBytesPerRow: yBytesPerRow,
          uvData: uvData,
          uvBytesPerRow: uvBytesPerRow
        )
      else {
        DispatchQueue.main.async { result(["hasSubject": false]) }
        return
      }

      let targetBox = computeAestheticTargetBox(
        in: pixelBuffer,
        aspectRatio: aspectRatio,
        sensorOrientation: sensorOrientation
      )
      DispatchQueue.main.async {
        if let box = targetBox {
          result([
            "hasSubject": true,
            "targetBox": [
              "x": Double(box.origin.x),
              "y": Double(box.origin.y),
              "width": Double(box.width),
              "height": Double(box.height),
            ],
          ])
        } else {
          result(["hasSubject": false])
        }
      }
    }
  }

  /// Rebuilds a `CVPixelBuffer` in `kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange`
  /// from the two raw planes Dart ships over the method channel.
  ///
  /// Copies row-by-row rather than in one `memcpy`, because the source
  /// planes' `bytesPerRow` (as reported by `camera_avfoundation`/AVFoundation)
  /// may include padding that differs from the stride Core Video allocates
  /// for the freshly-created buffer.
  private static func makePixelBuffer(
    width: Int,
    height: Int,
    yData: Data,
    yBytesPerRow: Int,
    uvData: Data,
    uvBytesPerRow: Int
  ) -> CVPixelBuffer? {
    let attributes: [String: Any] = [
      kCVPixelBufferIOSurfacePropertiesKey as String: [:] as CFDictionary
    ]
    var pixelBuffer: CVPixelBuffer?
    let status = CVPixelBufferCreate(
      kCFAllocatorDefault,
      width,
      height,
      kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
      attributes as CFDictionary,
      &pixelBuffer
    )
    guard status == kCVReturnSuccess, let buffer = pixelBuffer else { return nil }

    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }

    let yCopied = yData.withUnsafeBytes { sourcePointer -> Bool in
      guard let destinationBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else {
        return false
      }
      return copyPlane(
        source: sourcePointer,
        sourceStride: yBytesPerRow,
        destination: destinationBase,
        destinationStride: CVPixelBufferGetBytesPerRowOfPlane(buffer, 0),
        rows: CVPixelBufferGetHeightOfPlane(buffer, 0)
      )
    }

    let uvCopied = uvData.withUnsafeBytes { sourcePointer -> Bool in
      guard let destinationBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else {
        return false
      }
      return copyPlane(
        source: sourcePointer,
        sourceStride: uvBytesPerRow,
        destination: destinationBase,
        destinationStride: CVPixelBufferGetBytesPerRowOfPlane(buffer, 1),
        rows: CVPixelBufferGetHeightOfPlane(buffer, 1)
      )
    }

    guard yCopied, uvCopied else { return nil }
    return buffer
  }

  /// Copies `rows` rows from `source` into `destination`, each row truncated
  /// to the smaller of the source/destination stride (and bounds-checked
  /// against the bytes actually available in `source`), so any padding
  /// mismatch between AVFoundation's reported `bytesPerRow` and Core Video's
  /// own allocation can never cause an out-of-bounds read or write.
  private static func copyPlane(
    source: UnsafeRawBufferPointer,
    sourceStride: Int,
    destination: UnsafeMutableRawPointer,
    destinationStride: Int,
    rows: Int
  ) -> Bool {
    guard
      sourceStride > 0,
      destinationStride > 0,
      rows > 0,
      let sourceBase = source.baseAddress
    else { return false }

    let rowBytes = min(sourceStride, destinationStride)
    for row in 0..<rows {
      let sourceOffset = row * sourceStride
      guard sourceOffset + rowBytes <= source.count else { break }
      let destinationRow = destination.advanced(by: row * destinationStride)
      memcpy(destinationRow, sourceBase.advanced(by: sourceOffset), rowBytes)
    }
    return true
  }

  /// Ideal composition box size, as a fraction of the raw frame's own width, is always kept in this range so the drawn target frame reads as a clean, Framed-app-style crop suggestion -- never so large it crowds the top/bottom safe areas, never so small it looks like a random sliver.
  private static let minTargetWidthFraction: CGFloat = 0.42
  private static let maxTargetWidthFraction: CGFloat = 0.60

  /// Runs `VNGenerateAttentionBasedSaliencyImageRequest` (raw sensor orientation, no rotation applied -- rotation math stays centralized in Dart's `CompositionAnalyzer`/`CameraScreen`) to find the single most visually interesting point in the frame, then builds a stable "Best Aesthetic Crop Frame" centered on that point: an ideal composition target box sized to `aspectRatio` and clamped between `minTargetWidthFraction` and `maxTargetWidthFraction` of the frame's width, so it never gets used as a raw, unpredictable bounding box.
  ///
  /// Returned as a normalized (0.0-1.0) `CGRect` already converted from Vision's bottom-left-origin convention to Flutter's top-left-origin convention.
  private static func computeAestheticTargetBox(
    in pixelBuffer: CVPixelBuffer,
    aspectRatio: Double,
    sensorOrientation: Int
  ) -> CGRect? {
    let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, options: [:])
    let attentionRequest = VNGenerateAttentionBasedSaliencyImageRequest()

    do {
      try handler.perform([attentionRequest])
    } catch {
      return nil
    }

    // The single most visually striking region Vision found, per the attention-based (human-gaze-prediction) saliency model -- this is the point the ideal composition box gets centered on, not used directly as the drawn box.
    guard
      let observation = attentionRequest.results?.first,
      let salientObject = observation.salientObjects?.first
    else {
      return nil
    }

    let salientBox = salientObject.boundingBox
    // Vision's `boundingBox` is normalized with a bottom-left origin; Flutter (and the rest of this app's composition math) expects top-left, hence the vertical flip of the center's Y below.
    let centerX = salientBox.midX
    let centerY = 1.0 - salientBox.midY

    // The raw sensor frame may be rotated 90/270 degrees relative to the final upright display (`sensorOrientation`); when it is, its own width/height axes are swapped relative to `aspectRatio`, which is always expressed in upright/display terms.
    let isSwapped = sensorOrientation % 180 != 0

    // Pick the ideal upright width as a fraction of the *display* width, driven by how large the salient subject itself already reads (so the box still responds to the scene), clamped into the aesthetic range.
    let salientWidthFraction = isSwapped ? Double(salientBox.height) : Double(salientBox.width)
    let idealDisplayWidthFraction = min(
      maxTargetWidthFraction,
      max(minTargetWidthFraction, CGFloat(salientWidthFraction))
    )
    let idealDisplayHeightFraction = idealDisplayWidthFraction / CGFloat(aspectRatio)

    // Convert the ideal display-space width/height fractions back into the raw sensor frame's own (possibly axis-swapped) width/height fractions.
    let targetWidthFraction = isSwapped ? idealDisplayHeightFraction : idealDisplayWidthFraction
    let targetHeightFraction = isSwapped ? idealDisplayWidthFraction : idealDisplayHeightFraction

    var originX = centerX - targetWidthFraction / 2
    var originY = centerY - targetHeightFraction / 2

    // Keep the box fully inside the normalized frame -- this is what keeps it "rapi" (tidy) and never clipped against an edge, which reads as sitting flush against the top/bottom of the screen.
    originX = min(max(originX, 0), max(0, 1 - targetWidthFraction))
    originY = min(max(originY, 0), max(0, 1 - targetHeightFraction))

    return CGRect(
      x: originX,
      y: originY,
      width: min(targetWidthFraction, 1),
      height: min(targetHeightFraction, 1)
    )
  }
}
