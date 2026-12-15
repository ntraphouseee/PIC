import 'dart:typed_data';

/// No-op implementation used on every non-Web platform, where triggering a
/// browser download makes no sense. Real platforms save photos through
/// `Gal` instead; see `ResultScreen._onSavePressed`.
void downloadBytesAsFile(
  Uint8List bytes,
  String fileName, {
  String mimeType = 'image/jpeg',
}) {
  // Intentionally empty: browser-only behavior.
}
