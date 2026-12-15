import 'dart:async';

import 'package:camera/camera.dart' show availableCameras;
import 'package:flutter/foundation.dart' show FlutterError, kDebugMode;
import 'package:material_ui/material_ui.dart';

import 'screens/camera_screen.dart';

void main() {
  // `runZonedGuarded` is the last line of defense: it catches *any*
  // uncaught, asynchronous error anywhere in the app (including ones
  // thrown by native plugin callbacks outside of Flutter's own error
  // zone) and simply logs it instead of letting it propagate and
  // potentially terminate the isolate/app.
  runZonedGuarded(
    () async {
      WidgetsFlutterBinding.ensureInitialized();

      // Route framework-level errors (e.g. widget build exceptions) to the
      // same safe logging path instead of the default red-screen-of-death
      // being the only thing the user ever sees on a release build.
      FlutterError.onError = (FlutterErrorDetails details) {
        FlutterError.presentError(details);
        if (kDebugMode) {
          // ignore: avoid_print
          print('FlutterError: ${details.exceptionAsString()}');
        }
      };

      // Check once, at app start, whether this device even exposes a camera
      // at the OS level (e.g. absent on some emulators/desktops). Runtime
      // permission handling (user denying access) is handled separately
      // inside `CameraScreen`. This call is intentionally wrapped in its own
      // try-catch so a platform-channel failure here can never prevent
      // `runApp()` from being reached.
      var hasCamera = true;
      try {
        final cameras = await availableCameras();
        hasCamera = cameras.isNotEmpty;
      } catch (_) {
        hasCamera = false;
      }

      runApp(AestheticCamApp(hasCamera: hasCamera));
    },
    (error, stackTrace) {
      if (kDebugMode) {
        // ignore: avoid_print
        print('Uncaught zone error: $error\n$stackTrace');
      }
    },
  );
}

/// Root widget: minimalist dark theme, then straight into [CameraScreen].
class AestheticCamApp extends StatelessWidget {
  const AestheticCamApp({super.key, required this.hasCamera});

  final bool hasCamera;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Aesthetic Cam',
      debugShowCheckedModeBanner: false,
      themeMode: ThemeMode.dark,
      darkTheme: _buildDarkTheme(),
      theme: _buildDarkTheme(),
      home: hasCamera ? const CameraScreen() : const _NoCameraScreen(),
    );
  }
}

/// Minimalist dark theme: clean typography, flat surfaces, and the app's
/// signature lime-green accent used across alignment/guidance states.
ThemeData _buildDarkTheme() {
  const accent = Color(0xFFB8FF5C);
  final base = ThemeData(
    brightness: Brightness.dark,
    useMaterial3: true,
    scaffoldBackgroundColor: Colors.black,
    colorScheme: ColorScheme.fromSeed(
      seedColor: accent,
      brightness: Brightness.dark,
    ),
  );
  return base.copyWith(
    textTheme: base.textTheme.apply(
      bodyColor: Colors.white,
      displayColor: Colors.white,
    ),
    appBarTheme: const AppBarTheme(
      backgroundColor: Colors.black,
      elevation: 0,
      centerTitle: true,
      titleTextStyle: TextStyle(
        color: Colors.white,
        fontSize: 18,
        fontWeight: FontWeight.w600,
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: accent,
        foregroundColor: Colors.black,
        padding: const EdgeInsets.symmetric(vertical: 14),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
        ),
        textStyle: const TextStyle(fontWeight: FontWeight.w600),
      ),
    ),
    switchTheme: SwitchThemeData(
      thumbColor: WidgetStateProperty.resolveWith(
        (states) => states.contains(WidgetState.selected)
            ? accent
            : Colors.white70,
      ),
    ),
  );
}

/// Shown instead of [CameraScreen] when the device exposes no camera at all.
class _NoCameraScreen extends StatelessWidget {
  const _NoCameraScreen();

  @override
  Widget build(BuildContext context) {
    return const Scaffold(
      backgroundColor: Colors.black,
      body: Center(
        child: Padding(
          padding: EdgeInsets.all(24),
          child: Text(
            'Tidak ada kamera yang terdeteksi pada perangkat ini.',
            textAlign: TextAlign.center,
            style: TextStyle(color: Colors.white70),
          ),
        ),
      ),
    );
  }
}
