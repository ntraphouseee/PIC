// Smoke tests for the Aesthetic Cam root widget and its crash-safety
// behavior on startup.
//
// We intentionally construct `AestheticCamApp` with `hasCamera: false` so
// the first test never touches the real `camera` plugin (which has no
// platform implementation in the widget-test environment) and instead
// renders the simple "no camera" fallback screen.

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:aesthetic_cam/main.dart';
import 'package:aesthetic_cam/screens/camera_screen.dart';

/// The method channel the `camera` plugin talks to natively. There is no
/// platform implementation registered for it inside `flutter test`, so we
/// mock it explicitly and deterministically fail every call -- simulating
/// exactly the "native camera unavailable" failure mode (missing
/// permissions, no hardware, etc.) that must never crash the app.
const _cameraChannel = MethodChannel('plugins.flutter.io/camera');

void main() {
  testWidgets('Shows a message when no camera is available', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(const AestheticCamApp(hasCamera: false));
    await tester.pump();

    expect(
      find.text('Tidak ada kamera yang terdeteksi pada perangkat ini.'),
      findsOneWidget,
    );
  });

  testWidgets(
    'CameraScreen initializes safely without crashing when native '
    'camera/sensor plugins are unavailable',
    (WidgetTester tester) async {
      // Deterministically simulate "native camera unavailable" -- the
      // same class of failure a missing Info.plist usage-description key,
      // a denied TCC prompt, or absent hardware would produce on a real
      // device. This is a regression guard for exactly the crash reported
      // on iPhone XS/iOS 18: the app must stay alive and show a graceful
      // on-screen error instead of force-closing.
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        _cameraChannel,
        (MethodCall call) async {
          throw PlatformException(
            code: 'CameraAccessDenied',
            message: 'Simulated: no native camera implementation.',
          );
        },
      );
      addTearDown(() {
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          _cameraChannel,
          null,
        );
      });

      await tester.pumpWidget(const MaterialApp(home: CameraScreen()));

      // Let the deferred `_bootstrap()` post-frame callback run to
      // completion: the (timeout-guarded) `SystemChrome` call, the
      // accelerometer stream subscription, and the mocked, failing
      // `availableCameras()` call above. 20 x 200ms = 4s of pumped (fake)
      // time, comfortably past the 3s safety timeout `_lockOrientation()`
      // applies to its own platform call.
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 200));
      }

      // The screen must still be mounted and showing its graceful error
      // state (with a retry action), not a blank/crashed tree.
      expect(find.byType(CameraScreen), findsOneWidget);
      expect(find.text('Coba Lagi'), findsOneWidget);

      // No exception should have leaked out of the widget tree at any
      // point during the pumps above.
      expect(tester.takeException(), isNull);
    },
  );
}
