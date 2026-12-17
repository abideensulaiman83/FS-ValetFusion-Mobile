// lib/services/supervision_photos.dart
//
// Photos in the supervisor app: the check-in selfie (front camera), the profile photo (camera or
// gallery, square crop), and note / incident photos. Same approach as the drivers' condition
// photos (image_picker resizes on the phone before anything is uploaded), plus:
//  * [squareJpeg] - the profile crop, re-encoded as a small JPEG (package:image, pure Dart, run in
//    a background isolate so the screen does not stutter);
//  * [keepPhoto] - copies a picked photo into the app's own folder, so a check-in waiting for
//    signal still has its photo after the picker's temp files are cleared;
//  * [supervisionPhotoBytes] - loads a server photo with the sign-in token (cached per url).
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/foundation.dart' show compute;
import 'package:http/http.dart' as http;
import 'package:image/image.dart' as img;
import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'authentication_service.dart';
import 'secure_store.dart';
import 'supervision_logic.dart';

/// Check-in and note photos: longest side 1280 px, JPEG quality ~80 (a few hundred KB).
const double kSvPhotoMaxSide = 1280;
const int kSvPhotoQuality = 80;

final ImagePicker _picker = ImagePicker();

/// Front camera for the check-in photo. Null when cancelled. Throws when the camera can not open
/// (permission refused) - the caller says so.
Future<String?> takeSelfie() async {
  final x = await _picker.pickImage(
    source: ImageSource.camera,
    preferredCameraDevice: CameraDevice.front,
    maxWidth: kSvPhotoMaxSide,
    maxHeight: kSvPhotoMaxSide,
    imageQuality: kSvPhotoQuality,
  );
  return x?.path;
}

/// A photo for a note / incident (back camera) or from the gallery.
Future<String?> pickSvPhoto({required bool camera}) async {
  final x = await _picker.pickImage(
    source: camera ? ImageSource.camera : ImageSource.gallery,
    maxWidth: kSvPhotoMaxSide,
    maxHeight: kSvPhotoMaxSide,
    imageQuality: kSvPhotoQuality,
  );
  return x?.path;
}

/// Profile photo source: front camera or gallery.
Future<String?> pickProfilePhoto({required bool camera}) async {
  final x = await _picker.pickImage(
    source: camera ? ImageSource.camera : ImageSource.gallery,
    preferredCameraDevice: CameraDevice.front,
    maxWidth: kSvPhotoMaxSide,
    maxHeight: kSvPhotoMaxSide,
    imageQuality: 90,
  );
  return x?.path;
}

class _CropJob {
  final Uint8List bytes;
  final double left, top, side; // fractions of the image width / height (side: of the shorter edge)
  final int outSide;
  const _CropJob(this.bytes, this.left, this.top, this.side, this.outSide);
}

Uint8List? _cropSquare(_CropJob j) {
  final decoded = img.decodeImage(j.bytes);
  if (decoded == null) return null;
  final src = img.bakeOrientation(decoded);
  final short = src.width < src.height ? src.width : src.height;
  final side = (j.side * short).round().clamp(1, short);
  final left = (j.left * src.width).round().clamp(0, src.width - side);
  final top = (j.top * src.height).round().clamp(0, src.height - side);
  final cropped = img.copyCrop(src, x: left, y: top, width: side, height: side);
  final out = side > j.outSide ? img.copyResize(cropped, width: j.outSide, height: j.outSide, interpolation: img.Interpolation.average) : cropped;
  return Uint8List.fromList(img.encodeJpg(out, quality: 85));
}

/// Crops the square ([left], [top] as fractions of width / height, [side] as a fraction of the
/// shorter edge; null = centred, largest) and saves a JPEG of at most [outSide] px. Returns its path.
Future<String?> squareJpeg(String path, {double? left, double? top, double? side, int outSide = 640}) async {
  final bytes = await File(path).readAsBytes();
  double l = left ?? -1, t = top ?? -1;
  final s = side ?? 1.0;
  if (l < 0 || t < 0) {
    // Centred: decode the header only for the size.
    final size = img.findDecoderForData(bytes)?.startDecode(bytes);
    if (size != null && size.width > 0 && size.height > 0) {
      final c = centerSquare(size.width, size.height);
      l = c.left / size.width;
      t = c.top / size.height;
    } else {
      l = 0;
      t = 0;
    }
  }
  final out = await compute(_cropSquare, _CropJob(bytes, l, t, s, outSide));
  if (out == null) return null;
  final dir = await _photoDir();
  final f = File('${dir.path}/profile_${DateTime.now().millisecondsSinceEpoch}.jpg');
  await f.writeAsBytes(out, flush: true);
  return f.path;
}

Future<Directory> _photoDir() async {
  final base = await getApplicationDocumentsDirectory();
  final dir = Directory('${base.path}/supervision_photos');
  if (!await dir.exists()) await dir.create(recursive: true);
  return dir;
}

/// Copies [path] into the app's own folder and returns the copy's path (the original on failure).
Future<String> keepPhoto(String path) async {
  try {
    final dir = await _photoDir();
    final name = 'checkin_${DateTime.now().millisecondsSinceEpoch}.jpg';
    return (await File(path).copy('${dir.path}/$name')).path;
  } catch (_) {
    return path;
  }
}

/// Deletes a photo this app kept (ignores anything outside its folder).
Future<void> discardKeptPhoto(String? path) async {
  if (path == null || !path.contains('supervision_photos')) return;
  try {
    final f = File(path);
    if (await f.exists()) await f.delete();
  } catch (_) {}
}

final Map<String, Future<Uint8List>> _bytesCache = {};

/// A photo from the server (selfie, profile, note), with the sign-in token. Cached per url;
/// a failed load is forgotten so it is tried again next time.
Future<Uint8List> supervisionPhotoBytes(String url) {
  final full = resolvePhotoUrl(url, AuthenticationService.apiBaseUrl);
  return _bytesCache.putIfAbsent(full, () async {
    try {
      final token = await SecureStore.token();
      final r = await http.get(Uri.parse(full), headers: {if (token != null) 'Authorization': 'Bearer $token'}).timeout(
          const Duration(seconds: 30));
      if (r.statusCode != 200) throw HttpException('Photo unavailable (${r.statusCode})');
      return r.bodyBytes;
    } catch (_) {
      _bytesCache.remove(full);
      rethrow;
    }
  });
}

/// After a new profile photo the same url may serve new bytes.
void forgetSupervisionPhoto(String url) => _bytesCache.remove(resolvePhotoUrl(url, AuthenticationService.apiBaseUrl));
