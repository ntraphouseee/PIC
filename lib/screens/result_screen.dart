import 'dart:typed_data';

import 'package:camera/camera.dart' show XFile;
import 'package:flutter/foundation.dart' show compute, kIsWeb;
import 'package:gal/gal.dart';
import 'package:material_ui/material_ui.dart';

import '../utils/image_processing.dart';
import '../utils/web_download.dart';

/// Signature lime accent reused from `CompositionOverlay`'s "aligned" color,
/// kept consistent across the live camera flow and this result screen.
const Color _accentLime = Color(0xFFB8FF5C);

/// Deep, soft-black surface (not pure #000) used as the gallery-style
/// backdrop the photo card floats on, mirroring the Framed app's look.
const Color _surfaceBlack = Color(0xFF0A0A0B);

const _monthAbbreviations = [
  'Jan',
  'Feb',
  'Mar',
  'Apr',
  'Mei',
  'Jun',
  'Jul',
  'Agu',
  'Sep',
  'Okt',
  'Nov',
  'Des',
];

/// Shows the captured photo auto-cropped to the chosen aesthetic framing,
/// with optional white gallery border + warm film filter, and a save
/// button that writes the final image to the device's photo gallery.
///
/// Visually styled as a minimalist Polaroid-style card floating on a dark
/// surface, with a small metadata caption below -- in the spirit of the
/// Framed photography app.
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
  late final DateTime _capturedAt = DateTime.now();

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

  /// Maps [widget.aspectRatio] back to the short label shown to the user
  /// (e.g. "4:5"), matching `CameraScreen`'s aspect-ratio picker options.
  String get _aspectRatioLabel {
    const tolerance = 0.01;
    if ((widget.aspectRatio - 4 / 5).abs() < tolerance) return '4:5';
    if ((widget.aspectRatio - 3 / 4).abs() < tolerance) return '3:4';
    if ((widget.aspectRatio - 9 / 16).abs() < tolerance) return '16:9';
    return widget.aspectRatio.toStringAsFixed(2);
  }

  String get _capturedAtLabel {
    final d = _capturedAt;
    final month = _monthAbbreviations[d.month - 1];
    final hour = d.hour.toString().padLeft(2, '0');
    final minute = d.minute.toString().padLeft(2, '0');
    return '${d.day} $month ${d.year} • $hour:$minute';
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: _surfaceBlack,
      appBar: AppBar(
        backgroundColor: _surfaceBlack,
        elevation: 0,
        foregroundColor: Colors.white,
        title: const Text(
          'Hasil Jepretan',
          style: TextStyle(fontWeight: FontWeight.w600),
        ),
        centerTitle: true,
      ),
      body: SafeArea(
        child: Column(
          children: [
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.symmetric(vertical: 24),
                child: Center(child: _buildPhotoCard()),
              ),
            ),
            _buildControls(),
          ],
        ),
      ),
    );
  }

  Widget _buildPhotoCard() {
    if (_error != null) {
      return Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(
              Icons.error_outline_rounded,
              color: Color(0xFFFF8A80),
              size: 32,
            ),
            const SizedBox(height: 12),
            Text(
              _error!,
              textAlign: TextAlign.center,
              style: const TextStyle(color: Color(0xFFFF8A80)),
            ),
          ],
        ),
      );
    }
    final bytes = _processedBytes;
    if (bytes == null || _isProcessing) {
      return const SizedBox(
        height: 320,
        child: Center(child: CircularProgressIndicator(color: Colors.white70)),
      );
    }

    // When the white border is baked into the processed JPEG, a near-sharp
    // corner radius reads as an actual printed photo. Without it, a softer
    // rounded card feels more like a modern app surface.
    final cardRadius = _addWhiteBorder ? 3.0 : 16.0;

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Hero(
          tag: 'result-photo',
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: MediaQuery.sizeOf(context).width * 0.86,
            ),
            child: DecoratedBox(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(cardRadius),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.55),
                    blurRadius: 36,
                    offset: const Offset(0, 18),
                  ),
                ],
              ),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(cardRadius),
                child: Image.memory(bytes, fit: BoxFit.contain),
              ),
            ),
          ),
        ),
        const SizedBox(height: 18),
        _buildCaption(),
      ],
    );
  }

  Widget _buildCaption() {
    return Column(
      children: [
        const Text(
          'AESTHETIC CAM',
          style: TextStyle(
            color: Colors.white,
            fontSize: 11,
            fontWeight: FontWeight.w700,
            letterSpacing: 3,
          ),
        ),
        const SizedBox(height: 6),
        Text(
          '$_capturedAtLabel  ·  $_aspectRatioLabel',
          style: TextStyle(
            color: Colors.white.withValues(alpha: 0.55),
            fontSize: 12.5,
            fontFamily: 'monospace',
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
      ],
    );
  }

  Widget _buildControls() {
    return DecoratedBox(
      decoration: const BoxDecoration(
        border: Border(top: BorderSide(color: Colors.white12, width: 1)),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            _buildToggleRow(
              title: 'Bingkai Putih Galeri',
              subtitle: 'Bingkai putih minimalis ala cetakan foto',
              value: _addWhiteBorder,
              onChanged: _isProcessing ? null : _toggleBorder,
            ),
            const Divider(color: Colors.white12, height: 1),
            _buildToggleRow(
              title: 'Filter Film Hangat',
              subtitle: 'Nuansa warna hangat & kontras lembut',
              value: _applyWarmFilter,
              onChanged: _isProcessing ? null : _toggleFilter,
            ),
            const SizedBox(height: 16),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                style: FilledButton.styleFrom(
                  backgroundColor: _accentLime,
                  foregroundColor: Colors.black,
                  disabledBackgroundColor: _accentLime.withValues(alpha: 0.3),
                  disabledForegroundColor: Colors.black45,
                  padding: const EdgeInsets.symmetric(vertical: 16),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14),
                  ),
                  textStyle: const TextStyle(
                    fontWeight: FontWeight.w700,
                    fontSize: 15,
                  ),
                ),
                onPressed:
                    (_isProcessing || _isSaving || _processedBytes == null)
                    ? null
                    : _onSavePressed,
                icon: _isSaving
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.black54,
                        ),
                      )
                    : const Icon(Icons.download_rounded),
                label: Text(_isSaving ? 'Menyimpan...' : 'Simpan ke Galeri'),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildToggleRow({
    required String title,
    required String subtitle,
    required bool value,
    required ValueChanged<bool>? onChanged,
  }) {
    return MergeSemantics(
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 10),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    title,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    subtitle,
                    style: TextStyle(
                      color: Colors.white.withValues(alpha: 0.5),
                      fontSize: 12,
                    ),
                  ),
                ],
              ),
            ),
            Switch.adaptive(
              value: value,
              onChanged: onChanged,
              activeThumbColor: _accentLime,
            ),
          ],
        ),
      ),
    );
  }
}
