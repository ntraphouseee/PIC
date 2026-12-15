import 'dart:js_interop';
import 'dart:typed_data';

import 'package:web/web.dart' as web;

/// Triggers a browser "Save As" download of [bytes] as [fileName], using
/// a temporary object URL. This is the Web equivalent of `Gal.putImageBytes`
/// on Android/iOS, since there is no OS photo gallery to write into from
/// inside the browser sandbox.
void downloadBytesAsFile(
  Uint8List bytes,
  String fileName, {
  String mimeType = 'image/jpeg',
}) {
  final blob = web.Blob(
    [bytes.toJS].toJS,
    web.BlobPropertyBag(type: mimeType),
  );
  final url = web.URL.createObjectURL(blob);
  final anchor = web.HTMLAnchorElement()
    ..href = url
    ..download = fileName
    ..style.display = 'none';
  web.document.body?.appendChild(anchor);
  anchor.click();
  anchor.remove();
  web.URL.revokeObjectURL(url);
}
