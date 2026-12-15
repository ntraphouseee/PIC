import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:camera/camera.dart';
import 'package:flutter/services.dart';
import 'package:google_mlkit_object_detection/google_mlkit_object_detection.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sensors_plus/sensors_plus.dart';

import '../models/composition_guidance.dart';
import '../services/composition_analyzer.dart';
import '../widgets/composition_overlay.dart';
import 'result_screen.dart';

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
  final _objectDetector = ObjectDetector(
    options: ObjectDetectorOptions(
      mode: DetectionMode.stream,
      classifyObjects: false,
      multipleObjects: true,
    ),
  );
  final _analyzer = CompositionAnalyzer();

  _CameraStatus _status = _CameraStatus.initializing;
  String? _errorMessage;

  bool _isDetecting = false;
  DateTime _lastDetectionAt = DateTime.fromMillisecondsSinceEpoch(0);
  static const _detectionThrottle = Duration(milliseconds: 280);

  Size _screenSize = Size.zero;
  AspectRatioOption _selectedAspectRatio = _aspectRatioOptions.first;
  CompositionGuidance _guidance = CompositionGuidance.noSubject(
    targetRect: Rect.zero,
  );

  StreamSubscription<AccelerometerEvent>? _accelSubscription;
  double _tiltDegrees = 0;

  bool _isCapturing = false;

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
    _listenAccelerometer();
    await _initCamera();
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
    try {
      _accelSubscription?.cancel();
    } catch (_) {}
    try {
      _controller?.dispose();
    } catch (_) {}
    try {
      _objectDetector.close();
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
          accelerometerEventStream(
            samplingPeriod: SensorInterval.uiInterval,
          ).listen(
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
        imageFormatGroup: Platform.isAndroid
            ? ImageFormatGroup.nv21
            : ImageFormatGroup.bgra8888,
      );
      await controller.initialize();
      await controller.startImageStream(_onCameraImage);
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

  void _onCameraImage(CameraImage image) {
    if (_isDetecting || _isCapturing) return;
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
  }

  Future<void> _detectObjects(CameraImage image) async {
    final controller = _controller;
    if (controller == null) return;
    try {
      final inputImage = _inputImageFromCameraImage(image, controller);
      if (inputImage == null) return;
      final objects = await _objectDetector.processImage(inputImage);
      if (!mounted || _screenSize == Size.zero) return;
      final guidance = _analyzer.analyze(
        detectedObjects: objects,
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

  InputImage? _inputImageFromCameraImage(
    CameraImage image,
    CameraController controller,
  ) {
    final camera = controller.description;
    final sensorOrientation = camera.sensorOrientation;
    InputImageRotation? rotation;

    if (Platform.isIOS) {
      rotation = InputImageRotationValue.fromRawValue(sensorOrientation);
    } else if (Platform.isAndroid) {
      var rotationCompensation =
          _orientationDegrees[controller.value.deviceOrientation];
      if (rotationCompensation == null) return null;
      if (camera.lensDirection == CameraLensDirection.front) {
        rotationCompensation =
            (sensorOrientation + rotationCompensation) % 360;
      } else {
        rotationCompensation =
            (sensorOrientation - rotationCompensation + 360) % 360;
      }
      rotation = InputImageRotationValue.fromRawValue(rotationCompensation);
    }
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

  @override
  Widget build(BuildContext context) {
    _screenSize = MediaQuery.sizeOf(context);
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

  Widget _buildStatusPill() {
    final isLevel = _tiltDegrees.abs() <= 2;
    final isPerfect = _guidance.isAligned && isLevel;
    final message = _composePillMessage(isLevel);
    final color = isPerfect ? const Color(0xFFB8FF5C) : Colors.white;
    return AnimatedContainer(
      duration: const Duration(milliseconds: 200),
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: color.withValues(alpha: 0.6)),
      ),
      child: Text(
        message,
        style: TextStyle(
          color: color,
          fontWeight: FontWeight.w600,
          fontSize: 13,
          letterSpacing: 0.2,
        ),
      ),
    );
  }

  String _composePillMessage(bool isLevel) {
    if (_status != _CameraStatus.ready) return 'Menyiapkan kamera...';
    if (_guidance.isAligned && isLevel) return 'Perfect Frame! Tekan Jepret';
    final parts = <String>[];
    if (!_guidance.isAligned) parts.add(_guidance.message);
    if (!isLevel) parts.add('Luruskan HP');
    return parts.join(' & ');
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
    setState(() => _selectedAspectRatio = option);
  }

  Future<void> _onShutterPressed() async {
    final controller = _controller;
    if (controller == null ||
        !controller.value.isInitialized ||
        _isCapturing) {
      return;
    }
    setState(() => _isCapturing = true);
    final cropRectFraction = _guidance.cropRectFraction;
    final aspectRatio = _selectedAspectRatio.ratio;
    try {
      if (controller.value.isStreamingImages) {
        await controller.stopImageStream();
      }
      final file = await controller.takePicture();
      if (!mounted) return;
      await Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => ResultScreen(
            imageFile: file,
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
    } finally {
      if (mounted) setState(() => _isCapturing = false);
      if (controller.value.isInitialized &&
          !controller.value.isStreamingImages) {
        await controller.startImageStream(_onCameraImage);
      }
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
          color: selected
              ? Colors.white
              : Colors.black.withValues(alpha: 0.45),
          borderRadius: BorderRadius.circular(999),
          border: Border.all(
            color: selected ? Colors.white : Colors.white30,
          ),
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
