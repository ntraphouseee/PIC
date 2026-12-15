// Basic smoke test for the Aesthetic Cam root widget.
//
// We intentionally construct `AestheticCamApp` with `hasCamera: false` so
// the test never touches the real `camera` plugin (which has no platform
// implementation in the widget-test environment) and instead renders the
// simple "no camera" fallback screen.

import 'package:flutter_test/flutter_test.dart';

import 'package:aesthetic_cam/main.dart';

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
}
