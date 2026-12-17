// lib/components/supervisor/sv_photo_capture.dart
//
// Taking photos in the supervisor app:
//  * [captureCheckInPhoto] - front camera, then a preview with "Retake" / "Use photo". The picker
//    already shrinks it to 1280 px / JPEG ~80 before we see it.
//  * [changeProfilePhoto] - camera or gallery, then a square crop (pinch / drag inside a square
//    frame), saved as a 640 px JPEG and uploaded with POST /me/photo.
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import '../../l10n/app_strings.dart';
import '../../services/supervision_photos.dart';
import '../../services/supervisor_tracker.dart';
import '../../theme/app_theme.dart';

void _cameraError(BuildContext context) {
  ScaffoldMessenger.of(context).showSnackBar(SnackBar(
    content: Text(tr(context, 'Camera access is off. Allow the camera for this app in your phone settings, then try again.')),
    backgroundColor: context.vf.danger,
  ));
}

/// The check-in photo: camera, preview, retake as often as needed. Null when the supervisor gives up.
Future<String?> captureCheckInPhoto(BuildContext context, {required String propertyName, required bool required}) async {
  while (true) {
    String? path;
    try {
      path = await takeSelfie();
    } catch (_) {
      if (context.mounted) _cameraError(context);
      return null;
    }
    if (path == null || !context.mounted) return null;
    final choice = await Navigator.of(context).push<bool>(MaterialPageRoute(
      fullscreenDialog: true,
      builder: (_) => _SelfiePreview(path: path!, propertyName: propertyName, required: required),
    ));
    if (choice == true) return path;
    if (choice == null || !context.mounted) return null; // closed
    // false = retake
  }
}

class _SelfiePreview extends StatelessWidget {
  final String path;
  final String propertyName;
  final bool required;
  const _SelfiePreview({required this.path, required this.propertyName, required this.required});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: Text(tr(context, 'Check-in photo')),
        leading: IconButton(icon: const Icon(Icons.close), tooltip: tr(context, 'Cancel'), onPressed: () => Navigator.pop(context)),
      ),
      body: SafeArea(
        child: Column(children: [
          Expanded(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: ClipRRect(borderRadius: BorderRadius.circular(18), child: Image.file(File(path), fit: BoxFit.contain)),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24),
            child: Text(
              tr(context, 'Make sure your face is clear. This photo is sent with your check-in at {property}.', {'property': propertyName}),
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.white70),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 16),
            child: Row(children: [
              Expanded(
                child: OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                      foregroundColor: Colors.white, side: const BorderSide(color: Colors.white54), minimumSize: const Size.fromHeight(54)),
                  onPressed: () => Navigator.pop(context, false),
                  icon: const Icon(Icons.refresh),
                  label: Text(tr(context, 'Retake')),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: FilledButton.icon(
                  style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(54)),
                  onPressed: () => Navigator.pop(context, true),
                  icon: const Icon(Icons.check),
                  label: Text(tr(context, 'Use photo')),
                ),
              ),
            ]),
          ),
        ]),
      ),
    );
  }
}

// ---------------------------------------------------------------------------------------------
// Profile photo

/// Camera or gallery -> square crop -> upload. Shows the outcome as a snack bar.
Future<void> changeProfilePhoto(BuildContext context, {required ValueNotifier<bool> busy}) async {
  final camera = await showModalBottomSheet<bool>(
    context: context,
    builder: (ctx) => SafeArea(
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
          child: Text(tr(ctx, 'Profile photo'), style: Theme.of(ctx).textTheme.titleMedium),
        ),
        ListTile(
          minTileHeight: 56,
          leading: const Icon(Icons.photo_camera_outlined),
          title: Text(tr(ctx, 'Take a photo')),
          onTap: () => Navigator.pop(ctx, true),
        ),
        ListTile(
          minTileHeight: 56,
          leading: const Icon(Icons.photo_library_outlined),
          title: Text(tr(ctx, 'Choose from gallery')),
          onTap: () => Navigator.pop(ctx, false),
        ),
        const SizedBox(height: 8),
      ]),
    ),
  );
  if (camera == null || !context.mounted) return;
  String? picked;
  try {
    picked = await pickProfilePhoto(camera: camera);
  } catch (_) {
    if (context.mounted) _cameraError(context);
    return;
  }
  if (picked == null || !context.mounted) return;
  final crop = await Navigator.of(context).push<_Crop>(MaterialPageRoute(fullscreenDialog: true, builder: (_) => _SquareCropPage(path: picked!)));
  if (crop == null || !context.mounted) return;
  final messenger = ScaffoldMessenger.of(context);
  final vf = context.vf;
  final done = tr(context, 'Profile photo updated.');
  busy.value = true;
  try {
    final out = await squareJpeg(picked, left: crop.left, top: crop.top, side: crop.side);
    if (out == null) throw Exception(trNow('This photo could not be read. Try another one.'));
    await SupervisorTracker.instance.uploadProfilePhoto(out);
    HapticFeedback.lightImpact();
    messenger.showSnackBar(SnackBar(content: Text(done), backgroundColor: vf.success));
  } catch (e) {
    messenger.showSnackBar(SnackBar(content: Text(e.toString().replaceAll('Exception: ', '')), backgroundColor: vf.danger));
  } finally {
    busy.value = false;
  }
}

/// The square chosen, as fractions of the image (left / top of width / height, side of the shorter edge).
class _Crop {
  final double left, top, side;
  const _Crop(this.left, this.top, this.side);
}

class _SquareCropPage extends StatefulWidget {
  final String path;
  const _SquareCropPage({required this.path});

  @override
  State<_SquareCropPage> createState() => _SquareCropPageState();
}

class _SquareCropPageState extends State<_SquareCropPage> {
  final _controller = TransformationController();
  Size? _imageSize;
  late final ImageProvider _image = FileImage(File(widget.path));
  ImageStream? _stream;
  ImageStreamListener? _listener;

  @override
  void initState() {
    super.initState();
    _stream = _image.resolve(const ImageConfiguration());
    _listener = ImageStreamListener((info, _) {
      if (mounted) setState(() => _imageSize = Size(info.image.width.toDouble(), info.image.height.toDouble()));
    }, onError: (_, _) {
      if (mounted) Navigator.pop(context);
    });
    _stream!.addListener(_listener!);
  }

  @override
  void dispose() {
    if (_listener != null) _stream?.removeListener(_listener!);
    _controller.dispose();
    super.dispose();
  }

  /// The image is laid out so its shorter side equals the square; what shows in the square
  /// (scene coordinates of its corners) is the crop.
  void _done(double square) {
    final img = _imageSize!;
    final base = square / (img.width < img.height ? img.width : img.height);
    final topLeft = _controller.toScene(Offset.zero);
    final bottomRight = _controller.toScene(Offset(square, square));
    final sideScene = bottomRight.dx - topLeft.dx;
    final dispW = img.width * base, dispH = img.height * base;
    final shortDisp = dispW < dispH ? dispW : dispH;
    Navigator.pop(
      context,
      _Crop((topLeft.dx / dispW).clamp(0.0, 1.0), (topLeft.dy / dispH).clamp(0.0, 1.0), (sideScene / shortDisp).clamp(0.05, 1.0)),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(backgroundColor: Colors.black, foregroundColor: Colors.white, title: Text(tr(context, 'Move and zoom'))),
      body: SafeArea(
        child: LayoutBuilder(builder: (context, c) {
          final square = (c.maxWidth < c.maxHeight - 120 ? c.maxWidth : c.maxHeight - 120) - 32;
          final img = _imageSize;
          return Column(children: [
            Expanded(
              child: Center(
                child: img == null
                    ? const CircularProgressIndicator(color: Colors.white)
                    : Container(
                        width: square,
                        height: square,
                        decoration: BoxDecoration(border: Border.all(color: Colors.white, width: 2)),
                        child: ClipRect(
                          child: Builder(builder: (_) {
                            final base = square / (img.width < img.height ? img.width : img.height);
                            final w = img.width * base, h = img.height * base;
                            if (_controller.value.isIdentity()) {
                              // Start centred.
                              _controller.value = Matrix4.translationValues(-(w - square) / 2, -(h - square) / 2, 0);
                            }
                            return InteractiveViewer(
                              transformationController: _controller,
                              constrained: false,
                              minScale: 1,
                              maxScale: 5,
                              boundaryMargin: EdgeInsets.zero,
                              child: SizedBox(width: w, height: h, child: Image(image: _image, fit: BoxFit.fill)),
                            );
                          }),
                        ),
                      ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.all(16),
              child: Row(children: [
                Expanded(
                  child: OutlinedButton(
                    style: OutlinedButton.styleFrom(foregroundColor: Colors.white, side: const BorderSide(color: Colors.white54), minimumSize: const Size.fromHeight(52)),
                    onPressed: () => Navigator.pop(context),
                    child: Text(tr(context, 'Cancel')),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: FilledButton(
                    style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
                    onPressed: img == null ? null : () => _done(square),
                    child: Text(tr(context, 'Use photo')),
                  ),
                ),
              ]),
            ),
          ]);
        }),
      ),
    );
  }
}
