import 'dart:typed_data';

import 'package:camera/camera.dart' show XFile;
import 'package:flutter/foundation.dart' show compute, kIsWeb;
import 'package:gal/gal.dart';
import 'package:material_ui/material_ui.dart';

import '../utils/image_processing.dart';
import '../utils/web_download.dart';

/// Shows the captured photo auto-cropped to the chosen aesthetic framing,
/// with optional white gallery border + warm film filter, and a save
/// button that writes the final image to the device's photo gallery.
class ResultScreen extends StatefulWidget {
  const ResultScreen({
    super.key,
    this.imageFile,
    this.imageBytes,
    required this.cropRectFraction,
    required this.aspectRatio,
  }) : assert(
         imageFile != null || imageBytes != null,
         'Provide either imageFile (Android/iOS) or imageBytes (Web).',
       );

  /// High-resolution photo straight out of `takePicture()`. Used on
  /// Android/iOS; may be null on Web, where [imageBytes] is used instead
  /// since there is no real camera file to read.
  final XFile? imageFile;

  /// Raw image bytes to use directly instead of reading [imageFile].
  /// Always set on Web (see `CameraScreen._onWebShutterPressed`), since
  /// `kIsWeb` builds never produce a real captured file.
  final Uint8List? imageBytes;

  /// Aesthetic crop box suggested live by `CompositionAnalyzer`, as 0..1
  /// fractions of the upright photo. Null means "no crop, keep full frame".
  final Rect? cropRectFraction;

  /// Selected aspect ratio (width / height), kept for reference/UI only.
  final double aspectRatio;

  @override
  State<ResultScreen> createState() => _ResultScreenState();
}

class _ResultScreenState extends State<ResultScreen> {
  Uint8List? _rawBytes;
  Uint8List? _processedBytes;
  bool _isProcessing = true;
  bool _isSaving = false;
  bool _addWhiteBorder = true;
  bool _applyWarmFilter = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _loadAndProcess();
  }

  /// Sanitized version of [widget.cropRectFraction]. Returns null (meaning
  /// "no crop") if the rect is missing, non-finite (NaN/Infinity), or has a
  /// non-positive width/height, so malformed data can never reach the
  /// pixel-math inside `processAestheticPhoto`.
  Rect? get _safeCropRectFraction {
    final rect = widget.cropRectFraction;
    if (rect == null) return null;
    final allFinite = [
      rect.left,
      rect.top,
      rect.right,
      rect.bottom,
    ].every((v) => v.isFinite);
    final hasPositiveSize = rect.width > 0 && rect.height > 0;
    if (!allFinite || !hasPositiveSize) return null;
    return rect;
  }

  Future<void> _loadAndProcess() async {
    setState(() {
      _isProcessing = true;
      _error = null;
    });
    try {
      // On Web there is no real camera file; `imageBytes` always carries
      // the generated photo instead (see `CameraScreen._onWebShutterPressed`).
      _rawBytes ??= widget.imageBytes ?? await widget.imageFile!.readAsBytes();
      final processed = await compute(
        processAestheticPhoto,
        AestheticProcessingRequest(
          jpegBytes: _rawBytes!,
          cropRectFraction: _safeCropRectFraction,
          addWhiteBorder: _addWhiteBorder,
          applyWarmFilter: _applyWarmFilter,
        ),
      );
      if (!mounted) return;
      setState(() {
        _processedBytes = processed;
        _isProcessing = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = 'Gagal memproses foto: $e';
        _isProcessing = false;
      });
    }
  }

  Future<void> _onSavePressed() async {
    final bytes = _processedBytes;
    if (bytes == null || _isSaving) return;
    setState(() => _isSaving = true);
    final fileName = 'aesthetic_cam_${DateTime.now().millisecondsSinceEpoch}';
    try {
      if (kIsWeb) {
        // The browser sandbox has no OS photo gallery to write into, so
        // saving on Web means triggering a normal file download instead.
        downloadBytesAsFile(bytes, '$fileName.jpg');
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Foto berhasil diunduh ✨')),
        );
        return;
      }
      await Gal.putImageBytes(bytes, name: fileName);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Foto tersimpan di galeri ✨')),
      );
    } on GalException catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Gagal menyimpan: ${e.type.message}')),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('Gagal menyimpan foto: $e')));
    } finally {
      if (mounted) setState(() => _isSaving = false);
    }
  }

  void _toggleBorder(bool value) {
    setState(() => _addWhiteBorder = value);
    _loadAndProcess();
  }

  void _toggleFilter(bool value) {
    setState(() => _applyWarmFilter = value);
    _loadAndProcess();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        elevation: 0,
        title: const Text('Hasil Jepretan'),
        centerTitle: true,
      ),
      body: SafeArea(
        child: Column(
          children: [
            Expanded(child: Center(child: _buildPreview())),
            _buildControls(),
          ],
        ),
      ),
    );
  }

  Widget _buildPreview() {
    if (_error != null) {
      return Padding(
        padding: const EdgeInsets.all(24),
        child: Text(
          _error!,
          textAlign: TextAlign.center,
          style: const TextStyle(color: Colors.redAccent),
        ),
      );
    }
    final bytes = _processedBytes;
    if (bytes == null || _isProcessing) {
      return const CircularProgressIndicator(color: Colors.white70);
    }
    return Hero(
      tag: 'result-photo',
      child: ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: Image.memory(bytes, fit: BoxFit.contain),
      ),
    );
  }

  Widget _buildControls() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          SwitchListTile.adaptive(
            value: _addWhiteBorder,
            onChanged: _isProcessing ? null : _toggleBorder,
            activeThumbColor: const Color(0xFFB8FF5C),
            title: const Text(
              'Bingkai Putih Galeri',
              style: TextStyle(color: Colors.white),
            ),
            contentPadding: EdgeInsets.zero,
          ),
          SwitchListTile.adaptive(
            value: _applyWarmFilter,
            onChanged: _isProcessing ? null : _toggleFilter,
            activeThumbColor: const Color(0xFFB8FF5C),
            title: const Text(
              'Filter Film Hangat',
              style: TextStyle(color: Colors.white),
            ),
            contentPadding: EdgeInsets.zero,
          ),
          const SizedBox(height: 8),
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              onPressed: (_isProcessing || _isSaving || _processedBytes == null)
                  ? null
                  : _onSavePressed,
              icon: _isSaving
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.download_rounded),
              label: Text(_isSaving ? 'Menyimpan...' : 'Simpan ke Galeri'),
            ),
          ),
        ],
      ),
    );
  }
}
