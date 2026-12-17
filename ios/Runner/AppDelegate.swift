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
/// on-device Vision saliency models, entirely natively.
///
/// Dart (`_analyzeFrameWithVision`) ships the raw bi-planar `yuv420`
/// (`kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange`) plane bytes exactly as
/// `camera_avfoundation` produced them, since iOS's `ImageFormatGroup.yuv420`
/// is always bi-planar: plane 0 is full-resolution luma (Y), plane 1 is
/// half-resolution interleaved chroma (CbCr).
private enum SaliencyAnalyzer {
  /// Handles the `"analyzeFrame"` method call end-to-end: rebuilds a
  /// `CVPixelBuffer` from the raw Y/UV plane bytes, runs both
  /// `VNGenerateAttentionBasedSaliencyImageRequest` and
  /// `VNGenerateObjectnessBasedSaliencyImageRequest` on a background queue,
  /// and resolves with the single most prominent/aesthetic bounding box,
  /// normalized (0.0-1.0) and already converted from Vision's bottom-left
  /// origin to Flutter's top-left origin.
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

      let box = detectMostSalientBox(in: pixelBuffer)
      DispatchQueue.main.async {
        if let box = box {
          result([
            "hasSubject": true,
            "x": Double(box.origin.x),
            "y": Double(box.origin.y),
            "width": Double(box.width),
            "height": Double(box.height),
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

  /// Runs both Apple Vision saliency models (raw sensor orientation, no
  /// rotation applied -- rotation math stays centralized in Dart's
  /// `CompositionAnalyzer`) and returns whichever single salient region is
  /// largest, converted from Vision's normalized bottom-left-origin
  /// `boundingBox` to Flutter's normalized top-left-origin convention.
  private static func detectMostSalientBox(in pixelBuffer: CVPixelBuffer) -> CGRect? {
    let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, options: [:])

    let attentionRequest = VNGenerateAttentionBasedSaliencyImageRequest()
    let objectnessRequest = VNGenerateObjectnessBasedSaliencyImageRequest()

    do {
      try handler.perform([objectnessRequest, attentionRequest])
    } catch {
      return nil
    }

    // Prefer whichever model actually found something; when both do, pick
    // the larger box since it is the more confidently "primary" subject.
    let objectnessBox = largestSalientBox(in: objectnessRequest.results)
    let attentionBox = largestSalientBox(in: attentionRequest.results)

    let visionBox: CGRect?
    switch (objectnessBox, attentionBox) {
    case let (o?, a?):
      visionBox = (o.width * o.height) >= (a.width * a.height) ? o : a
    case let (o?, nil):
      visionBox = o
    case let (nil, a?):
      visionBox = a
    default:
      visionBox = nil
    }

    guard let box = visionBox else { return nil }
    // Vision's `boundingBox` is normalized with a bottom-left origin;
    // Flutter (and the rest of this app's composition math) expects
    // top-left, hence the vertical flip below.
    return CGRect(
      x: box.origin.x,
      y: 1.0 - box.origin.y - box.height,
      width: box.width,
      height: box.height
    )
  }

  /// A salient box covering (almost) the entire frame on both axes is not a
  /// confidently-framed subject -- it is Vision's saliency heat-map failing
  /// to separate a clear foreground subject from the background, and
  /// handing that box straight to the Dart composition overlay used to draw
  /// a near-fullscreen target frame that always nudged the photographer to
  /// "mundur sedikit" (move back) no matter how far they already were.
  private static let maxConfidentBoxFraction: CGFloat = 0.85

  /// Picks the largest-area salient rectangle across every observation's
  /// `salientObjects`, ignoring any box so large on both axes
  /// ([maxConfidentBoxFraction]) that it reads as "the whole frame" rather
  /// than a distinct subject -- the caller falls back to the aesthetic
  /// default crop box (centered, sized to the chosen aspect ratio) in that
  /// case, exactly as it already does when no saliency result exists at all.
  private static func largestSalientBox(
    in observations: [VNSaliencyImageObservation]?
  ) -> CGRect? {
    guard let observations = observations else { return nil }
    var best: CGRect?
    for observation in observations {
      guard let objects = observation.salientObjects else { continue }
      for object in objects {
        let box = object.boundingBox
        if box.width > maxConfidentBoxFraction && box.height > maxConfidentBoxFraction {
          continue
        }
        if let current = best {
          if box.width * box.height > current.width * current.height {
            best = box
          }
        } else {
          best = box
        }
      }
    }
    return best
  }
}
