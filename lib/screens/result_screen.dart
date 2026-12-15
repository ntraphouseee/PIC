import 'dart:typed_data';

import 'package:camera/camera.dart' show XFile;
import 'package:flutter/foundation.dart' show compute;
import 'package:gal/gal.dart';
import 'package:material_ui/material_ui.dart';

import '../utils/image_processing.dart';

/// Shows the captured photo auto-cropped to the chosen aesthetic framing,
/// with optional white gallery border + warm film filter, and a save
/// button that writes the final image to the device's photo gallery.
class ResultScreen extends StatefulWidget {
  const ResultScreen({
    super.key,
    required this.imageFile,
    required this.cropRectFraction,
    required this.aspectRatio,
  });

  /// High-resolution photo straight out of `takePicture()`.
  final XFile imageFile;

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

  Future<void> _loadAndProcess() async {
    setState(() {
      _isProcessing = true;
      _error = null;
    });
    try {
      _rawBytes ??= await widget.imageFile.readAsBytes();
      final processed = await compute(
        processAestheticPhoto,
        AestheticProcessingRequest(
          jpegBytes: _rawBytes!,
          cropRectFraction: widget.cropRectFraction,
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
    try {
      await Gal.putImageBytes(
        bytes,
        name: 'aesthetic_cam_${DateTime.now().millisecondsSinceEpoch}',
      );
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('Foto tersimpan di galeri ✨')));
    } on GalException catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Gagal menyimpan: ${e.type.message}')),
      );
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
