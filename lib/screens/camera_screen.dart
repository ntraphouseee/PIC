import 'dart:async';
import 'dart:math' as math;

import 'package:camera/camera.dart';
import 'package:flutter/foundation.dart'
    show compute, defaultTargetPlatform, kIsWeb, TargetPlatform;
import 'package:flutter/services.dart';
import 'package:google_mlkit_object_detection/google_mlkit_object_detection.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sensors_plus/sensors_plus.dart';

import '../models/composition_guidance.dart';
import '../services/composition_analyzer.dart';
import '../utils/image_processing.dart' show estimateMeanLuminance;
import '../utils/web_photo_generator.dart';
import '../widgets/composition_overlay.dart';
import 'result_screen.dart';

/// A still capture averaging below this normalized luminance is treated as a
/// failed "black frame" (see `_onShutterPressed`), not a genuinely dark but
/// valid night shot -- real low-light photos still carry far more tonal
/// variation than the near-zero, almost-flat output this bug produces.
const double _blackFrameLuminanceThreshold = 0.03;

/// How many *extra* attempts to allow after a black-frame is detected,
/// beyond the initial capture, before giving up and showing the result
/// as-is -- keeps the shutter from ever looping indefinitely.
const int _maxBlackFrameRetries = 2;

enum _CameraStatus { initializing, ready, error }

/// Available aesthetic crop ratios the user can pick from.
class AspectRatioOption {
  const AspectRatioOption(this.label, this.ratio);
  final String label;
  final double ratio; // width / height
}

// `ratio` is always expressed as width / height of the final portrait crop.
// "16:9" is offered in its tall/portrait form (9:16) since the app only
// shoots in portrait orientation.
const _aspectRatioOptions = [
  AspectRatioOption('4:5', 4 / 5),
  AspectRatioOption('3:4', 3 / 4),
  AspectRatioOption('16:9', 9 / 16),
];

const Map<DeviceOrientation, int> _orientationDegrees = {
  DeviceOrientation.portraitUp: 0,
  DeviceOrientation.landscapeLeft: 90,
  DeviceOrientation.portraitDown: 180,
  DeviceOrientation.landscapeRight: 270,
};

/// Fixed manual zoom presets always offered to the user as an override on
/// top of auto-zoom, each clamped to the active camera's own supported
/// zoom range before being applied.
const List<(double level, String label)> _zoomPresets = [
  (0.5, '.5x'),
  (1.0, '1x'),
  (2.0, '2x'),
];

/// Native Apple Vision saliency channel (see `ios/Runner/AppDelegate.swift`).
/// Streams throttled camera frames into `VNGenerateAttentionBasedSaliencyImageRequest`
/// / `VNGenerateObjectnessBasedSaliencyImageRequest` and gets back the most
/// aesthetically prominent region, in normalized (0..1, top-left origin)
/// coordinates. iOS-only; never touched on Android/Web.
const MethodChannel _visionChannel = MethodChannel('com.pic.vision/saliency');

/// True on a real (non-Web) iOS device/simulator.
///
/// Deliberately computed via `defaultTargetPlatform` (from
/// `package:flutter/foundation.dart`) instead of `dart:io`'s
/// `Platform.isIOS`: importing `dart:io` directly in a file that is part of
/// the Web build (this one is -- see the `kIsWeb` branches below) fails to
/// compile for Web, since `dart:io` does not exist there at all.
/// `defaultTargetPlatform` gives the exact same answer at runtime and is
/// fully Web-safe.
bool get _isIOS => !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;

/// True on a real (non-Web) Android device/emulator. See [_isIOS] for why
/// `defaultTargetPlatform` is used instead of `dart:io`'s `Platform.isAndroid`.
bool get _isAndroid =>
    !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

/// Main camera screen: live preview, real-time composition guidance and
/// the capture flow.
class CameraScreen extends StatefulWidget {
  const CameraScreen({super.key});

  @override
  State<CameraScreen> createState() => _CameraScreenState();
}

class _CameraScreenState extends State<CameraScreen>
    with WidgetsBindingObserver {
  CameraController? _controller;
  List<CameraDescription> _cameras = [];
  // Lazily created (and safely nullable) so a native ML Kit init failure on
  // some device/build never takes the whole app down: it just disables the
  // live composition guidance while the camera preview keeps working.
  ObjectDetector? _objectDetector;
  final _analyzer = CompositionAnalyzer();

  _CameraStatus _status = _CameraStatus.initializing;
  String? _errorMessage;

  bool _isDetecting = false;
  DateTime _lastDetectionAt = DateTime.fromMillisecondsSinceEpoch(0);
  static const _detectionThrottle = Duration(milliseconds: 280);

  // iOS-only native Apple Vision saliency analysis (see `_onCameraImage` ->
  // `_analyzeFrameWithVision`). Throttled independently from the
  // Android/ML Kit path above since the two never run on the same platform.
  bool _isAnalyzingVision = false;
  DateTime _lastVisionAt = DateTime.fromMillisecondsSinceEpoch(0);
  static const _visionThrottle = Duration(milliseconds: 450);

  // Smart auto-zoom (iOS only, driven by the Vision saliency "Best
  // Aesthetic Crop Frame" target box) plus the always-available manual zoom
  // presets (all platforms, see `_zoomPresets`).
  double _deviceMinZoom = 1;
  double _deviceMaxZoom = 1;
  double _autoZoomCap = 1;
  double _currentZoomLevel = 1;
  DateTime _manualZoomUntil = DateTime.fromMillisecondsSinceEpoch(0);
  static const _autoZoomMaxLevel = 2.5;
  // Auto-zoom only kicks in once the target box's center is at least this
  // close to the fixed crosshair (screen center)...
  static const _autoZoomCenterDistanceThreshold = 0.12;
  // ...and is still narrower than this fraction of the screen width.
  static const _autoZoomWidthThreshold = 0.72;
  static const _autoZoomStep = 0.12;
  static const _manualZoomOverrideDuration = Duration(seconds: 4);

  // iOS-only state for the native Vision "Best Aesthetic Crop Frame" target
  // box (see `_analyzeFrameWithVision`): an EMA-smoothed screen-space rect
  // so the drawn frame glides calmly instead of jumping between frames, and
  // the latest crosshair-to-target offsets driving both the auto-zoom
  // trigger above and the single-line bottom instruction (see
  // `_iosShortInstruction`).
  Rect? _smoothedTargetRect;
  static const _targetSmoothingFactor = 0.2;
  double _iosOffsetDx = 0;
  double _iosOffsetDy = 0;
  double _iosCenterDistance = 1;
  double _iosWidthFraction = 0;

  Size _screenSize = Size.zero;
  AspectRatioOption _selectedAspectRatio = _aspectRatioOptions.first;
  CompositionGuidance _guidance = CompositionGuidance.noSubject(
    targetRect: Rect.zero,
  );

  StreamSubscription<AccelerometerEvent>? _accelSubscription;
  double _tiltDegrees = 0;

  bool _isCapturing = false;

  // Web-only simulated viewfinder state (see `_startWebSimulation`):
  // `camera_web` cannot reliably access the browser camera and
  // `sensors_plus` has no Web sensor backend, so Web gets a fully
  // simulated, still interactive, composition-assist experience instead.
  Timer? _webSimTimer;
  double _webSimAngle = 0;
  Offset? _webTapCenter;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // Defer every native/plugin-touching call (orientation lock, sensors,
    // camera + ML Kit startup) until *after* the very first frame has been
    // painted. This guarantees the user always sees something on screen
    // before any plugin gets a chance to throw during startup, turning a
    // potential instant force-close into a graceful, on-screen error state
    // instead.
    WidgetsBinding.instance.addPostFrameCallback((_) => _bootstrap());
  }

  Future<void> _bootstrap() async {
    await _lockOrientation();
    if (kIsWeb) {
      // Browsers expose neither a usable `CameraController.initialize()`
      // target nor `accelerometerEventStream()` data in a way this app can
      // rely on, so Web skips both entirely and drives a fully simulated,
      // still interactive, viewfinder instead.
      _startWebSimulation();
      return;
    }
    _listenAccelerometer();
    _initObjectDetector();
    await _initCamera();
  }

  void _initObjectDetector() {
    if (!_isAndroid) {
      // `google_mlkit_object_detection` is strictly Android-only in this
      // app. On iOS, its very first native call --
      // `+[MLKCommonObjectDetectorOptions initialize]`, reached from
      // `GoogleMlKitObjectDetectionPlugin.getDefaultOptions` /
      // `createDetector(from:result:)` -- raises a fatal Objective-C
      // `NSException` that no Dart `try`/`catch` can ever intercept,
      // hard-crashing the whole process with `EXC_CRASH (SIGABRT)`. The
      // only fully safe fix is to never construct an `ObjectDetector` (and
      // therefore never call `processImage`) on iOS at all: the
      // constructor below is simply never reached here. Real-time object
      // detection stays Android-only; iOS instead gets native, on-device
      // Apple Vision saliency detection via the `com.pic.vision/saliency`
      // method channel (see `_analyzeFrameWithVision` and
      // `ios/Runner/AppDelegate.swift`).
      _objectDetector = null;
      return;
    }
    try {
      _objectDetector = ObjectDetector(
        options: ObjectDetectorOptions(
          mode: DetectionMode.stream,
          classifyObjects: false,
          multipleObjects: true,
        ),
      );
    } catch (_) {
      // Defensive fallback: even on Android, never let an ML Kit
      // initialization failure take down the whole app. The camera preview
      // and capture flow keep working normally either way.
      _objectDetector = null;
    }
  }

  Future<void> _lockOrientation() async {
    try {
      // A hard timeout guards against this never-essential platform call
      // stalling the rest of the startup sequence indefinitely in edge
      // cases (e.g. a misbehaving embedder) -- the camera/ML Kit
      // initialization below must never be blocked by this.
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
      ]).timeout(const Duration(seconds: 3), onTimeout: () {});
    } catch (_) {
      // Non-fatal: the UI still works in whatever orientation the OS gives.
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _webSimTimer?.cancel();
    try {
      _accelSubscription?.cancel();
    } catch (_) {}
    try {
      _controller?.dispose();
    } catch (_) {}
    try {
      _objectDetector?.close();
    } catch (_) {}
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) return;
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      try {
        controller.dispose();
      } catch (_) {
        // Ignore: the controller is being torn down regardless.
      }
      _controller = null;
      if (mounted) setState(() => _status = _CameraStatus.initializing);
    } else if (state == AppLifecycleState.resumed) {
      _initCamera();
    }
  }

  void _listenAccelerometer() {
    try {
      _accelSubscription =
          accelerometerEventStream(samplingPeriod: SensorInterval.uiInterval)
              .listen(
                (event) {
                  // Approximate roll angle while the phone is held upright
                  // (portrait) with its back camera pointed at the subject.
                  // 0° == perfectly level.
                  final angle = math.atan2(event.x, -event.y) * 180 / math.pi;
                  if (mounted) setState(() => _tiltDegrees = angle);
                },
                onError: (Object error, StackTrace stackTrace) {
                  // The horizon leveler becomes unavailable (e.g. missing iOS
                  // NSMotionUsageDescription, no accelerometer hardware), but
                  // the rest of the camera experience keeps working normally.
                  if (mounted) setState(() => _tiltDegrees = 0);
                },
                cancelOnError: false,
              );
    } catch (_) {
      // Never let a sensor-initialization failure take down the whole app.
      _tiltDegrees = 0;
    }
  }

  /// Starts the Web-only simulated viewfinder: no `CameraController` and no
  /// accelerometer stream are ever touched here. An animated "detected
  /// object" orbits around the last tapped point (or screen center by
  /// default), driving the exact same `CompositionOverlay` (thirds grid,
  /// object box, direction arrow, horizon leveler) used on mobile.
  void _startWebSimulation() {
    if (!mounted) return;
    setState(() => _status = _CameraStatus.ready);
    _updateWebGuidance();
    _webSimTimer?.cancel();
    _webSimTimer = Timer.periodic(const Duration(milliseconds: 50), (_) {
      _webSimAngle += 0.05;
      if (_webSimAngle > math.pi * 2) _webSimAngle -= math.pi * 2;
      _updateWebGuidance();
    });
  }

  /// Recomputes [_guidance] for the simulated Web viewfinder: an animated
  /// subject box orbiting the current anchor point, aligned against the
  /// nearest Rule-of-Thirds intersection exactly like `CompositionAnalyzer`
  /// does for real camera frames.
  void _updateWebGuidance() {
    if (!mounted) return;
    final screenSize = _screenSize == Size.zero
        ? const Size(390, 844)
        : _screenSize;
    final anchor =
        _webTapCenter ?? Offset(screenSize.width / 2, screenSize.height * 0.42);
    final orbitRadius = math.min(screenSize.width, screenSize.height) * 0.05;
    final objectCenter =
        anchor +
        Offset(
          math.cos(_webSimAngle) * orbitRadius,
          math.sin(_webSimAngle) * orbitRadius * 0.6,
        );
    final boxWidth = screenSize.width * 0.34;
    final boxHeight = boxWidth * 1.25;
    final objectRect = Rect.fromCenter(
      center: objectCenter,
      width: boxWidth,
      height: boxHeight,
    );

    final idealCenter = _nearestThirdsPoint(objectCenter, screenSize);
    final tolerancePx = math.min(screenSize.width, screenSize.height) * 0.06;
    final dx = idealCenter.dx - objectCenter.dx;
    final dy = idealCenter.dy - objectCenter.dy;
    final horizontalDirection = dx.abs() <= tolerancePx
        ? GuidanceDirection.none
        : (dx > 0 ? GuidanceDirection.right : GuidanceDirection.left);
    final verticalDirection = dy.abs() <= tolerancePx
        ? GuidanceDirection.none
        : (dy > 0 ? GuidanceDirection.down : GuidanceDirection.up);
    final isAligned =
        horizontalDirection == GuidanceDirection.none &&
        verticalDirection == GuidanceDirection.none;

    setState(() {
      _guidance = CompositionGuidance(
        hasSubject: true,
        isAligned: isAligned,
        horizontalDirection: horizontalDirection,
        verticalDirection: verticalDirection,
        distanceHint: DistanceHint.none,
        message: isAligned
            ? 'Komposisi Estetik Pas! Jepret'
            : 'Mode Simulasi Web · Ketuk layar untuk geser objek',
        objectRect: objectRect,
        targetRect: Rect.fromCenter(
          center: idealCenter,
          width: boxWidth,
          height: boxHeight,
        ),
      );
    });
  }

  /// The 4 Rule-of-Thirds intersection points closest to [point], matching
  /// the real `CompositionAnalyzer._nearestThirdsIntersection` logic.
  Offset _nearestThirdsPoint(Offset point, Size screenSize) {
    final candidates = [
      Offset(screenSize.width / 3, screenSize.height / 3),
      Offset(screenSize.width * 2 / 3, screenSize.height / 3),
      Offset(screenSize.width / 3, screenSize.height * 2 / 3),
      Offset(screenSize.width * 2 / 3, screenSize.height * 2 / 3),
    ];
    candidates.sort(
      (a, b) =>
          (a - point).distanceSquared.compareTo((b - point).distanceSquared),
    );
    return candidates.first;
  }

  /// Lets the user "click" (tap) the simulated Web viewfinder to move the
  /// animated detection box, and drags the virtual waterpass via the slider
  /// rendered in [_buildWebTiltSlider].
  void _onWebViewfinderTap(TapUpDetails details) {
    _webTapCenter = details.localPosition;
    _updateWebGuidance();
  }

  void _onWebTiltChanged(double value) {
    setState(() => _tiltDegrees = value);
  }

  Future<void> _initCamera() async {
    setState(() {
      _status = _CameraStatus.initializing;
      _errorMessage = null;
    });
    try {
      _cameras = await availableCameras();
      final backCamera = _cameras.firstWhere(
        (c) => c.lensDirection == CameraLensDirection.back,
        orElse: () => _cameras.first,
      );
      final controller = CameraController(
        backCamera,
        ResolutionPreset.high,
        enableAudio: false,
        // Web has no concept of raw YUV/BGRA sensor planes (and does not
        // support `startImageStream` at all, see below), so the format
        // group simply doesn't apply there. Android gets NV21.
        //
        // iOS must NEVER be forced into BGRA8888: on several physical
        // devices (confirmed on iPhone XS/iOS 18) sharing a 32-bit-BGRA
        // video data output alongside the still-photo `AVCapturePhotoOutput`
        // starves/corrupts the photo capture buffer, producing solid-black
        // `takePicture()` results with high-contrast white speckles. YUV420
        // (bi-planar 4:2:0) is the lightweight, native format both
        // `camera_avfoundation`'s own video pipeline and Apple's Vision
        // framework expect, and is also exactly what feeds the native Apple
        // Vision saliency channel below -- so it is used on iOS instead.
        imageFormatGroup: kIsWeb
            ? ImageFormatGroup.unknown
            : (_isAndroid ? ImageFormatGroup.nv21 : ImageFormatGroup.yuv420),
      );
      await controller.initialize();
      try {
        _deviceMinZoom = await controller.getMinZoomLevel();
        _deviceMaxZoom = await controller.getMaxZoomLevel();
        _autoZoomCap = math.min(_deviceMaxZoom, _autoZoomMaxLevel);
        _currentZoomLevel = _deviceMinZoom;
      } catch (_) {
        // Zoom introspection is best-effort: if the platform can't report
        // zoom levels, auto/manual zoom calls below simply become no-ops
        // instead of ever crashing camera startup.
      }
      // The live image stream now feeds two different, mutually-exclusive
      // on-device analyzers depending on platform: Android keeps using
      // `google_mlkit_object_detection` (see `_onCameraImage` ->
      // `_detectObjects`), while iOS streams frames into the native Apple
      // Vision saliency method channel instead (see `_onCameraImage` ->
      // `_analyzeFrameWithVision`). Both are throttled independently and
      // both stop/restart cleanly around `takePicture()` (see
      // `_onShutterPressed`).
      if (_isAndroid || _isIOS) {
        await controller.startImageStream(_onCameraImage);
      }
      if (!mounted) return;
      setState(() {
        _controller = controller;
        _status = _CameraStatus.ready;
      });
    } on CameraException catch (e) {
      if (!mounted) return;
      setState(() {
        _status = _CameraStatus.error;
        _errorMessage = e.description ?? 'Tidak bisa mengakses kamera.';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _status = _CameraStatus.error;
        _errorMessage = 'Terjadi kesalahan: $e';
      });
    }
  }

  /// Routes each live preview frame to the right platform-specific
  /// analyzer. Android and iOS are mutually exclusive here (each has its
  /// own throttle/in-flight flag) and neither ever runs on Web, which never
  /// starts an image stream in the first place.
  void _onCameraImage(CameraImage image) {
    if (_isCapturing) return;
    if (_isAndroid) {
      if (_objectDetector == null || _isDetecting) return;
      final now = DateTime.now();
      if (now.difference(_lastDetectionAt) < _detectionThrottle) return;
      _isDetecting = true;
      _lastDetectionAt = now;
      // `.catchError` is a deliberate extra safety net on top of the
      // try-catch inside `_detectObjects`: it guarantees that *no* error
      // from this per-frame pipeline (conversion, native ML Kit call, or
      // analysis) can ever surface as an unhandled Future rejection.
      _detectObjects(image)
          .catchError((_) {})
          .whenComplete(() => _isDetecting = false);
    } else if (_isIOS) {
      if (_isAnalyzingVision) return;
      final now = DateTime.now();
      if (now.difference(_lastVisionAt) < _visionThrottle) return;
      _isAnalyzingVision = true;
      _lastVisionAt = now;
      // Same extra safety net as the Android path above, but guarding the
      // native Apple Vision method channel call instead of ML Kit.
      _analyzeFrameWithVision(image)
          .catchError((_) {})
          .whenComplete(() => _isAnalyzingVision = false);
    }
  }

  Future<void> _detectObjects(CameraImage image) async {
    final controller = _controller;
    final detector = _objectDetector;
    if (controller == null || detector == null) return;
    try {
      final inputImage = _inputImageFromCameraImage(image, controller);
      if (inputImage == null) return;
      final objects = await detector.processImage(inputImage);
      if (!mounted || _screenSize == Size.zero) return;
      final guidance = _analyzer.analyze(
        boundingBoxes: objects.map((o) => o.boundingBox).toList(),
        imageSize: Size(image.width.toDouble(), image.height.toDouble()),
        screenSize: _screenSize,
        sensorOrientation: controller.description.sensorOrientation,
        targetAspectRatio: _selectedAspectRatio.ratio,
      );
      if (mounted) setState(() => _guidance = guidance);
    } catch (_) {
      // Ignore single-frame conversion/detection failures; the camera
      // stream keeps going and will simply try again on the next frame.
    }
  }

  /// Builds the `InputImage` ML Kit needs from a raw `CameraImage`.
  ///
  /// Android-only: only ever invoked from `_detectObjects`, which itself
  /// only runs when `_isAndroid` is true and `_objectDetector` is non-null
  /// (see `_initObjectDetector`) -- real object detection never happens on
  /// iOS, so no iOS-specific rotation handling is needed here anymore.
  InputImage? _inputImageFromCameraImage(
    CameraImage image,
    CameraController controller,
  ) {
    final camera = controller.description;
    final sensorOrientation = camera.sensorOrientation;

    var rotationCompensation =
        _orientationDegrees[controller.value.deviceOrientation];
    if (rotationCompensation == null) return null;
    if (camera.lensDirection == CameraLensDirection.front) {
      rotationCompensation = (sensorOrientation + rotationCompensation) % 360;
    } else {
      rotationCompensation =
          (sensorOrientation - rotationCompensation + 360) % 360;
    }
    final rotation = InputImageRotationValue.fromRawValue(rotationCompensation);
    if (rotation == null) return null;

    final format = InputImageFormatValue.fromRawValue(image.format.raw);
    if (format == null || image.planes.length != 1) return null;
    final plane = image.planes.first;

    return InputImage.fromBytes(
      bytes: plane.bytes,
      metadata: InputImageMetadata(
        size: Size(image.width.toDouble(), image.height.toDouble()),
        rotation: rotation,
        format: format,
        bytesPerRow: plane.bytesPerRow,
      ),
    );
  }

  /// Sends a throttled `yuv420` camera frame to the native Apple Vision
  /// saliency method channel (`com.pic.vision/saliency`, implemented in
  /// `ios/Runner/AppDelegate.swift` with
  /// `VNGenerateAttentionBasedSaliencyImageRequest`) and turns the native
  /// "Best Aesthetic Crop Frame" `targetBox` it returns into this screen's
  /// Framed-style Aesthetic Composition Finder guidance: a smoothed,
  /// on-screen target box plus how far the fixed screen-center crosshair
  /// currently sits from it.
  ///
  /// iOS-only: only ever invoked from `_onCameraImage` when `_isIOS` is
  /// true. Never calls `google_mlkit_object_detection` in any way, and
  /// deliberately bypasses `CompositionAnalyzer.analyze`'s Rule-of-Thirds
  /// recentering -- the native box is already ideally sized/centered, so it
  /// is mapped straight onto the screen instead
  /// (`CompositionAnalyzer.mapRawRectToScreen`).
  Future<void> _analyzeFrameWithVision(CameraImage image) async {
    final controller = _controller;
    if (controller == null) return;
    // `ImageFormatGroup.yuv420` on iOS is always bi-planar: plane 0 is full
    // resolution luma (Y), plane 1 is half-resolution interleaved chroma
    // (CbCr). See `_initCamera`'s `imageFormatGroup` choice.
    if (image.planes.length < 2) return;
    final yPlane = image.planes[0];
    final uvPlane = image.planes[1];
    final sensorOrientation = controller.description.sensorOrientation;

    try {
      final response = await _visionChannel.invokeMapMethod<String, dynamic>(
        'analyzeFrame',
        {
          'width': image.width,
          'height': image.height,
          'yBytes': yPlane.bytes,
          'yBytesPerRow': yPlane.bytesPerRow,
          'uvBytes': uvPlane.bytes,
          'uvBytesPerRow': uvPlane.bytesPerRow,
          'aspectRatio': _selectedAspectRatio.ratio,
          'sensorOrientation': sensorOrientation,
        },
      );
      if (!mounted || _screenSize == Size.zero || response == null) return;

      final hasSubject = response['hasSubject'] == true;
      final rawTargetBox = response['targetBox'];
      final nx = (rawTargetBox is Map)
          ? (rawTargetBox['x'] as num?)?.toDouble()
          : null;
      final ny = (rawTargetBox is Map)
          ? (rawTargetBox['y'] as num?)?.toDouble()
          : null;
      final nw = (rawTargetBox is Map)
          ? (rawTargetBox['width'] as num?)?.toDouble()
          : null;
      final nh = (rawTargetBox is Map)
          ? (rawTargetBox['height'] as num?)?.toDouble()
          : null;

      if (!hasSubject ||
          nx == null ||
          ny == null ||
          nw == null ||
          nh == null ||
          !nx.isFinite ||
          !ny.isFinite ||
          !nw.isFinite ||
          !nh.isFinite ||
          nw <= 0 ||
          nh <= 0) {
        _smoothedTargetRect = null;
        final guidance = _analyzer.analyze(
          boundingBoxes: const [],
          imageSize: Size(image.width.toDouble(), image.height.toDouble()),
          screenSize: _screenSize,
          sensorOrientation: sensorOrientation,
          targetAspectRatio: _selectedAspectRatio.ratio,
        );
        if (mounted) setState(() => _guidance = guidance);
        return;
      }

      // Native fraction (0..1, raw/un-rotated sensor space, already
      // top-left-origin) -> raw sensor-pixel rect -> on-screen rect, using
      // the exact same rotation + `BoxFit.cover` math applied to every
      // detected Android/ML Kit box.
      final fractionRect = Rect.fromLTWH(nx, ny, nw, nh);
      final imageSize = Size(image.width.toDouble(), image.height.toDouble());
      final rawPixelRect = Rect.fromLTWH(
        fractionRect.left * imageSize.width,
        fractionRect.top * imageSize.height,
        fractionRect.width * imageSize.width,
        fractionRect.height * imageSize.height,
      );
      final screenRect = _analyzer.mapRawRectToScreen(
        rawRect: rawPixelRect,
        imageSize: imageSize,
        sensorOrientation: sensorOrientation,
        screenSize: _screenSize,
      );

      // EMA smoothing (~0.2) so the drawn target glides calmly instead of
      // jumping frame-to-frame; the very first detection snaps straight in.
      final previous = _smoothedTargetRect;
      final smoothed = previous == null
          ? screenRect
          : Rect.lerp(previous, screenRect, _targetSmoothingFactor)!;
      _smoothedTargetRect = smoothed;

      // How far the fixed screen-center crosshair currently sits from the
      // smoothed target box's center, normalized by screen size, plus how
      // wide the box reads on screen -- drives both auto-zoom below and the
      // single-line bottom instruction (`_iosShortInstruction`).
      final screenCenter = Offset(
        _screenSize.width / 2,
        _screenSize.height / 2,
      );
      final targetCenter = smoothed.center;
      final dxNorm = (targetCenter.dx - screenCenter.dx) / _screenSize.width;
      final dyNorm = (targetCenter.dy - screenCenter.dy) / _screenSize.height;
      final distanceNorm = math.sqrt(dxNorm * dxNorm + dyNorm * dyNorm);
      final widthFraction = smoothed.width / _screenSize.width;
      _iosOffsetDx = dxNorm;
      _iosOffsetDy = dyNorm;
      _iosCenterDistance = distanceNorm;
      _iosWidthFraction = widthFraction;

      final isLevel = _tiltDegrees.abs() <= 2;
      final isZoomedEnough =
          widthFraction >= _autoZoomWidthThreshold ||
          _autoZoomCap <= _deviceMinZoom;
      final isAligned =
          distanceNorm < _autoZoomCenterDistanceThreshold &&
          isZoomedEnough &&
          isLevel;

      final cropRectFraction = _analyzer.mapRawFractionRectToUpright(
        fractionRect: fractionRect,
        sensorOrientation: sensorOrientation,
      );

      final guidance = CompositionGuidance(
        hasSubject: true,
        isAligned: isAligned,
        horizontalDirection: dxNorm.abs() <= _autoZoomCenterDistanceThreshold
            ? GuidanceDirection.none
            : (dxNorm > 0 ? GuidanceDirection.right : GuidanceDirection.left),
        verticalDirection: dyNorm.abs() <= _autoZoomCenterDistanceThreshold
            ? GuidanceDirection.none
            : (dyNorm > 0 ? GuidanceDirection.down : GuidanceDirection.up),
        distanceHint: DistanceHint.none,
        message: isAligned ? 'Perfect! Tap shutter' : 'Auto-zooming...',
        objectRect: null,
        targetRect: smoothed,
        cropRectFraction: cropRectFraction,
      );
      if (mounted) setState(() => _guidance = guidance);

      await _maybeAutoZoom(distanceNorm, widthFraction);
    } on MissingPluginException {
      // No native handler registered (e.g. a non-iOS/test target that
      // somehow reached this iOS-only path) -- ignore, next frame retries.
    } on PlatformException {
      // Native Vision analysis failed for this single frame; the camera
      // stream keeps going and will simply try again on the next frame.
    }
  }

  /// Smoothly, incrementally raises camera zoom once the "Best Aesthetic
  /// Crop Frame" target box's center is within [_autoZoomCenterDistanceThreshold]
  /// of the fixed screen-center crosshair *and* the box is still narrower
  /// than [_autoZoomWidthThreshold] of the screen, capped at [_autoZoomCap]
  /// (device max, hard-limited to [_autoZoomMaxLevel] so the image always
  /// stays reasonably sharp). Backs off automatically whenever the user has
  /// recently overridden zoom manually (see [_onManualZoomSelected]).
  Future<void> _maybeAutoZoom(
    double centerDistanceNorm,
    double widthFraction,
  ) async {
    final controller = _controller;
    if (controller == null || !_isIOS) return;
    if (DateTime.now().isBefore(_manualZoomUntil)) return;
    if (_autoZoomCap <= _deviceMinZoom) return;
    if (centerDistanceNorm >= _autoZoomCenterDistanceThreshold) return;
    if (widthFraction >= _autoZoomWidthThreshold) return;
    final target = (_currentZoomLevel + _autoZoomStep).clamp(
      _deviceMinZoom,
      _autoZoomCap,
    );
    if ((target - _currentZoomLevel).abs() < 0.01) return;
    try {
      await controller.setZoomLevel(target);
      _currentZoomLevel = target;
      if (mounted) setState(() {});
    } catch (_) {
      // Zoom can legitimately fail mid-capture/teardown; just skip this step.
    }
  }

  /// Manual `.5x` / `1x` / `2x` zoom override (see [_zoomPresets]), always
  /// available regardless of platform. Temporarily suspends auto-zoom for
  /// [_manualZoomOverrideDuration] so it doesn't immediately fight the
  /// user's explicit choice.
  Future<void> _onManualZoomSelected(double level) async {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) return;
    final clamped = level.clamp(_deviceMinZoom, _deviceMaxZoom);
    _manualZoomUntil = DateTime.now().add(_manualZoomOverrideDuration);
    try {
      await controller.setZoomLevel(clamped);
      _currentZoomLevel = clamped;
      if (mounted) setState(() {});
    } catch (_) {
      // Non-fatal: the requested zoom level may be unsupported on this
      // exact device/lens combination.
    }
  }

  @override
  Widget build(BuildContext context) {
    _screenSize = MediaQuery.sizeOf(context);
    // Seeds a non-zero, aspect-ratio-sized default target box before the
    // very first real detection frame (ML Kit on Android, Apple Vision on
    // iOS) arrives, so the overlay never flashes a degenerate `Rect.zero`
    // target. Runs at most once per aspect-ratio change: as soon as a real
    // frame is analyzed, `_guidance.targetRect` becomes non-zero and this
    // branch is skipped, so it never clobbers live detection results.
    if (!kIsWeb &&
        _status == _CameraStatus.ready &&
        _guidance.targetRect == Rect.zero &&
        _screenSize != Size.zero) {
      _guidance = CompositionGuidance.noSubject(
        targetRect: _analyzer
            .analyze(
              boundingBoxes: const [],
              imageSize: const Size(1, 1),
              screenSize: _screenSize,
              sensorOrientation: 0,
              targetAspectRatio: _selectedAspectRatio.ratio,
            )
            .targetRect,
      );
    }
    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        fit: StackFit.expand,
        children: [
          _buildPreview(),
          if (_status == _CameraStatus.ready)
            CompositionOverlay(guidance: _guidance, tiltDegrees: _tiltDegrees),
          SafeArea(
            child: Column(
              children: [
                const SizedBox(height: 12),
                _buildStatusPill(),
                const Spacer(),
                if (kIsWeb) ...[
                  _buildWebTiltSlider(),
                  const SizedBox(height: 12),
                ],
                if (_status == _CameraStatus.ready) ...[
                  _buildCompositionInstruction(),
                  const SizedBox(height: 10),
                ],
                if (!kIsWeb &&
                    _status == _CameraStatus.ready &&
                    _deviceMaxZoom > _deviceMinZoom) ...[
                  _buildZoomSelector(),
                  const SizedBox(height: 10),
                ],
                _buildAspectRatioSelector(),
                const SizedBox(height: 18),
                _buildShutterRow(),
                const SizedBox(height: 16),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPreview() {
    if (kIsWeb) {
      return _buildWebViewfinder();
    }
    final controller = _controller;
    if (_status == _CameraStatus.error) {
      return _buildErrorState();
    }
    if (controller == null || !controller.value.isInitialized) {
      return const Center(
        child: CircularProgressIndicator(color: Colors.white70),
      );
    }
    final previewSize = controller.value.previewSize!;
    return FittedBox(
      fit: BoxFit.cover,
      child: SizedBox(
        width: previewSize.height,
        height: previewSize.width,
        child: CameraPreview(controller),
      ),
    );
  }

  /// Bright, aesthetic stand-in for the live camera preview on Web: a warm
  /// gradient "golden hour" backdrop with a silhouette that tracks the
  /// simulated detection box animated by [_updateWebGuidance], plus a tap
  /// handler so the user can "click" to move the subject around.
  Widget _buildWebViewfinder() {
    final size = _screenSize == Size.zero ? const Size(390, 844) : _screenSize;
    final objectCenter =
        _guidance.objectRect?.center ??
        Offset(size.width / 2, size.height * 0.42);
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapUp: _onWebViewfinderTap,
      child: Stack(
        fit: StackFit.expand,
        children: [
          const DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [
                  Color(0xFFFFD08A),
                  Color(0xFFFF8A65),
                  Color(0xFF6A3FBF),
                ],
              ),
            ),
          ),
          const IgnorePointer(
            child: Center(
              child: Opacity(
                opacity: 0.16,
                child: Icon(
                  Icons.landscape_rounded,
                  size: 260,
                  color: Colors.white,
                ),
              ),
            ),
          ),
          AnimatedPositioned(
            duration: const Duration(milliseconds: 50),
            left: objectCenter.dx - 70,
            top: objectCenter.dy - 95,
            child: const IgnorePointer(
              child: Icon(
                Icons.person_pin_circle_rounded,
                size: 140,
                color: Colors.white,
                shadows: [Shadow(color: Colors.black38, blurRadius: 14)],
              ),
            ),
          ),
          Positioned(
            right: 16,
            top: 16,
            child: IgnorePointer(
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 5,
                ),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.4),
                  borderRadius: BorderRadius.circular(999),
                ),
                child: const Text(
                  'Mode Simulasi Web',
                  style: TextStyle(
                    color: Colors.white70,
                    fontSize: 10,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// Virtual waterpass control for Web: drags `_tiltDegrees` directly since
  /// there is no accelerometer stream to drive the horizon leveler with.
  Widget _buildWebTiltSlider() {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 24),
      child: Row(
        children: [
          const Icon(Icons.vibration_rounded, color: Colors.white70, size: 18),
          const SizedBox(width: 8),
          Expanded(
            child: SliderTheme(
              data: SliderTheme.of(context).copyWith(
                activeTrackColor: const Color(0xFFB8FF5C),
                thumbColor: const Color(0xFFB8FF5C),
              ),
              child: Slider(
                value: _tiltDegrees.clamp(-15, 15),
                min: -15,
                max: 15,
                onChanged: _onWebTiltChanged,
              ),
            ),
          ),
          const SizedBox(width: 4),
          const Text(
            'Waterpass',
            style: TextStyle(color: Colors.white70, fontSize: 11),
          ),
        ],
      ),
    );
  }

  Widget _buildErrorState() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(
              Icons.no_photography_outlined,
              color: Colors.white54,
              size: 48,
            ),
            const SizedBox(height: 12),
            Text(
              _errorMessage ?? 'Tidak bisa mengakses kamera.',
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.white70),
            ),
            const SizedBox(height: 16),
            FilledButton(
              onPressed: _initCamera,
              child: const Text('Coba Lagi'),
            ),
          ],
        ),
      ),
    );
  }

  /// Only shown while the camera is still initializing; once it's `ready`,
  /// the single-line [_buildCompositionInstruction] above the zoom chips
  /// takes over as the one and only on-screen instruction.
  Widget _buildStatusPill() {
    if (_status == _CameraStatus.ready) return const SizedBox.shrink();
    return AnimatedContainer(
      duration: const Duration(milliseconds: 200),
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: Colors.white.withValues(alpha: 0.6)),
      ),
      child: const Text(
        'Menyiapkan kamera...',
        style: TextStyle(
          color: Colors.white,
          fontWeight: FontWeight.w600,
          fontSize: 13,
          letterSpacing: 0.2,
        ),
      ),
    );
  }

  /// Builds the single bottom instruction line shown just above the zoom
  /// chips -- replaces the old stacked `&`-joined status-pill text with
  /// exactly one short, actionable message at a time.
  Widget _buildCompositionInstruction() {
    final message = _shortInstruction();
    return AnimatedSwitcher(
      duration: const Duration(milliseconds: 200),
      child: Text(
        message,
        key: ValueKey(message),
        textAlign: TextAlign.center,
        style: const TextStyle(
          color: Colors.white,
          fontWeight: FontWeight.w600,
          fontSize: 13,
          letterSpacing: 0.2,
          shadows: [Shadow(color: Colors.black54, blurRadius: 6)],
        ),
      ),
    );
  }

  /// Picks exactly one short instruction string for the current frame --
  /// never stacks multiple hints together.
  String _shortInstruction() {
    if (_status != _CameraStatus.ready) return 'Menyiapkan kamera...';
    final isLevel = _tiltDegrees.abs() <= 2;
    if (_isIOS) return _iosShortInstruction(isLevel);
    if (!_guidance.hasSubject) return 'Arahkan kamera ke objek utama';
    if (_guidance.isAligned) {
      return isLevel ? 'Komposisi pas! Jepret' : 'Luruskan HP dulu';
    }
    if (_guidance.horizontalDirection == GuidanceDirection.left) {
      return 'Geser kamera ke kiri';
    }
    if (_guidance.horizontalDirection == GuidanceDirection.right) {
      return 'Geser kamera ke kanan';
    }
    if (_guidance.verticalDirection == GuidanceDirection.up) {
      return 'Geser kamera ke atas';
    }
    if (_guidance.verticalDirection == GuidanceDirection.down) {
      return 'Geser kamera ke bawah';
    }
    if (_guidance.distanceHint == DistanceHint.moveCloser) {
      return 'Dekatkan kamera ke subjek';
    }
    if (_guidance.distanceHint == DistanceHint.moveBack) {
      return 'Mundur sedikit';
    }
    return isLevel ? 'Komposisi pas! Jepret' : 'Luruskan HP dulu';
  }

  /// iOS-specific single instruction, driven by the authoritative per-frame
  /// crosshair-to-target offsets computed in [_analyzeFrameWithVision]
  /// (rather than re-deriving them from [_guidance]): picks the single axis
  /// with the largest offset, then falls through to auto-zoom/level/shutter
  /// messaging once the crosshair is close enough to the target center.
  String _iosShortInstruction(bool isLevel) {
    if (!_guidance.hasSubject || _screenSize == Size.zero) {
      return 'Arahkan kamera ke objek utama';
    }
    if (_iosCenterDistance >= _autoZoomCenterDistanceThreshold) {
      return _iosOffsetDx.abs() >= _iosOffsetDy.abs()
          ? (_iosOffsetDx > 0
                ? 'Geser kamera ke kanan'
                : 'Geser kamera ke kiri')
          : (_iosOffsetDy > 0
                ? 'Geser kamera ke bawah'
                : 'Geser kamera ke atas');
    }
    if (_iosWidthFraction < _autoZoomWidthThreshold &&
        _autoZoomCap > _deviceMinZoom) {
      return 'Auto-zooming...';
    }
    return isLevel ? 'Perfect! Tap shutter' : 'Luruskan HP dulu';
  }

  Widget _buildAspectRatioSelector() {
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        for (final option in _aspectRatioOptions) ...[
          _AspectRatioChip(
            option: option,
            selected: option.label == _selectedAspectRatio.label,
            onTap: () => _onAspectRatioSelected(option),
          ),
          const SizedBox(width: 10),
        ],
      ],
    );
  }

  /// Manual zoom override chips (`.5x` / `1x` / `2x`). Tapping one pauses
  /// smart auto-zoom for a few seconds so the user's explicit choice sticks.
  Widget _buildZoomSelector() {
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        for (final preset in _zoomPresets) ...[
          _ZoomChip(
            label: preset.$2,
            selected: (_currentZoomLevel - preset.$1).abs() < 0.05,
            onTap: () => _onManualZoomSelected(preset.$1),
          ),
          const SizedBox(width: 10),
        ],
      ],
    );
  }

  Widget _buildShutterRow() {
    return GestureDetector(
      onTap: _isCapturing ? null : _onShutterPressed,
      child: Container(
        width: 76,
        height: 76,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          border: Border.all(color: Colors.white, width: 3),
        ),
        padding: const EdgeInsets.all(5),
        child: Container(
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: _isCapturing ? Colors.white38 : Colors.white,
          ),
          child: _isCapturing
              ? const Padding(
                  padding: EdgeInsets.all(18),
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: Colors.black54,
                  ),
                )
              : null,
        ),
      ),
    );
  }

  void _onAspectRatioSelected(AspectRatioOption option) {
    _smoothedTargetRect = null;
    setState(() => _selectedAspectRatio = option);
  }

  Future<void> _onShutterPressed() async {
    if (kIsWeb) {
      await _onWebShutterPressed();
      return;
    }
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized || _isCapturing) {
      return;
    }
    setState(() => _isCapturing = true);
    final cropRectFraction = _guidance.cropRectFraction;
    final aspectRatio = _selectedAspectRatio.ratio;
    try {
      if (controller.value.isStreamingImages) {
        await controller.stopImageStream();
      }
      // Short settle delay plus the black-frame check and automatic
      // retry below work around a known, unresolved upstream camera
      // plugin bug where takePicture() intermittently returns an almost
      // fully black JPEG on some devices even though the live preview
      // looked normal (see flutter/flutter#195584). There is no proper
      // fix at the Flutter API level yet, so detect-and-retake is the
      // best available mitigation.
      await Future.delayed(const Duration(milliseconds: 250));
      var bytes = await (await controller.takePicture()).readAsBytes();
      var attempt = 0;
      while (attempt < _maxBlackFrameRetries &&
          await _isLikelyBlackFrame(bytes)) {
        attempt++;
        await Future.delayed(const Duration(milliseconds: 200));
        bytes = await (await controller.takePicture()).readAsBytes();
      }
      if (!mounted) return;
      await Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => ResultScreen(
            imageBytes: bytes,
            cropRectFraction: cropRectFraction,
            aspectRatio: aspectRatio,
          ),
        ),
      );
    } on CameraException catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Gagal mengambil foto: ${e.description}')),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('Gagal mengambil foto: $e')));
      }
    } finally {
      if (mounted) setState(() => _isCapturing = false);
      // See `_initCamera`: the image stream (which feeds ML Kit) is
      // strictly Android-only; iOS and Web never start it in the first
      // place, so there is nothing to restart for them here.
      if ((_isAndroid || _isIOS) &&
          controller.value.isInitialized &&
          !controller.value.isStreamingImages) {
        await controller.startImageStream(_onCameraImage);
      }
    }
  }

  /// True when jpegBytes decode to a suspiciously dark image, signaling
  /// the known camera plugin black-frame bug rather than a real,
  /// intentionally dark scene. Runs the decode off the UI thread, and
  /// fails safe (returns false, meaning assume fine) on any error so a
  /// broken brightness check can never block the capture flow.
  Future<bool> _isLikelyBlackFrame(Uint8List jpegBytes) async {
    try {
      final meanLuminance = await compute(estimateMeanLuminance, jpegBytes);
      if (meanLuminance == null) return false;
      return meanLuminance < _blackFrameLuminanceThreshold;
    } catch (_) {
      return false;
    }
  }

  /// Web shutter action: since there is no real sensor to capture from, a
  /// full-color aesthetic JPEG is generated on a background isolate and
  /// handed to ResultScreen as raw bytes instead of a real captured file.
  Future<void> _onWebShutterPressed() async {
    if (_isCapturing) return;
    setState(() => _isCapturing = true);
    try {
      final bytes = await compute(
        generateWebSimulatedPhoto,
        WebSimulatedPhotoRequest(
          aspectRatio: _selectedAspectRatio.ratio,
          isAligned: _guidance.isAligned,
          tiltDegrees: _tiltDegrees,
        ),
      );
      if (!mounted) return;
      await Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => ResultScreen(
            imageBytes: bytes,
            cropRectFraction: null,
            aspectRatio: _selectedAspectRatio.ratio,
          ),
        ),
      );
    } finally {
      if (mounted) setState(() => _isCapturing = false);
    }
  }
}

/// Small pill button used to pick an aesthetic crop aspect ratio.
class _AspectRatioChip extends StatelessWidget {
  const _AspectRatioChip({
    required this.option,
    required this.selected,
    required this.onTap,
  });

  final AspectRatioOption option;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 180),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        decoration: BoxDecoration(
          color: selected ? Colors.white : Colors.black.withValues(alpha: 0.45),
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: selected ? Colors.white : Colors.white30),
        ),
        child: Text(
          option.label,
          style: TextStyle(
            color: selected ? Colors.black : Colors.white70,
            fontWeight: FontWeight.w600,
            fontSize: 12,
          ),
        ),
      ),
    );
  }
}

/// Small pill button used to pick a manual zoom override level.
class _ZoomChip extends StatelessWidget {
  const _ZoomChip({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 180),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        decoration: BoxDecoration(
          color: selected ? Colors.white : Colors.black.withValues(alpha: 0.45),
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: selected ? Colors.white : Colors.white30),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: selected ? Colors.black : Colors.white70,
            fontWeight: FontWeight.w600,
            fontSize: 12,
          ),
        ),
      ),
    );
  }
}
