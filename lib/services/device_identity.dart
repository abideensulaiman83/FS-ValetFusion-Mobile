// lib/services/device_identity.dart
//
// One supervisor account = one phone. The app makes a random UUID the first time it is needed,
// keeps it (keystore / keychain, falling back to SharedPreferences) and sends it at login
// (deviceId, deviceName) and as the X-Device-Id header on every /api/v1/supervision call.
// Nothing here identifies the person or the hardware - it is only a random number the server
// compares with the one it stored for the account.
//
// Also the two login refusals about it, mapped to something friendly instead of a raw message.
import 'dart:io' show Platform;
import 'dart:math' as math;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Where the id is kept (swapped in tests).
abstract class DeviceIdStorage {
  Future<String?> read();
  Future<void> write(String id);
}

class _PlatformDeviceIdStorage implements DeviceIdStorage {
  static const String _key = 'vf_device_id';
  static const FlutterSecureStorage _secure = FlutterSecureStorage();

  @override
  Future<String?> read() async {
    try {
      final v = await _secure.read(key: _key);
      if (v != null && isValidDeviceId(v)) return v;
    } catch (_) {}
    try {
      final v = (await SharedPreferences.getInstance()).getString(_key);
      if (v != null && isValidDeviceId(v)) return v;
    } catch (_) {}
    return null;
  }

  @override
  Future<void> write(String id) async {
    try {
      await _secure.write(key: _key, value: id);
    } catch (_) {}
    try {
      // A copy outside the keystore: if the keystore is unreadable the id must not change, or
      // the server would think this is another phone.
      await (await SharedPreferences.getInstance()).setString(_key, id);
    } catch (_) {}
  }
}

final RegExp _uuidV4 = RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$');

/// 36 characters, so well inside the server's 64.
bool isValidDeviceId(String s) => _uuidV4.hasMatch(s);

/// Random (version 4) UUID; [random] should be [math.Random.secure] outside tests.
String generateDeviceId([math.Random? random]) {
  final r = random ?? math.Random.secure();
  final b = List<int>.generate(16, (_) => r.nextInt(256));
  b[6] = (b[6] & 0x0f) | 0x40;
  b[8] = (b[8] & 0x3f) | 0x80;
  String h(int from, int to) => b.sublist(from, to).map((x) => x.toRadixString(16).padLeft(2, '0')).join();
  return '${h(0, 4)}-${h(4, 6)}-${h(6, 8)}-${h(8, 10)}-${h(10, 16)}';
}

class DeviceIdentity {
  DeviceIdentity({DeviceIdStorage? storage, math.Random? random})
      : _storage = storage ?? _PlatformDeviceIdStorage(),
        _random = random;

  static final DeviceIdentity instance = DeviceIdentity();

  final DeviceIdStorage _storage;
  final math.Random? _random;
  String? _cached;
  Future<String>? _loading;

  /// The stored id; made and stored on first use. Always returns something (an unwritable
  /// storage still gives a stable id for this run).
  Future<String> id() => _loading ??= _load();

  Future<String> _load() async {
    final c = _cached;
    if (c != null) return c;
    String? existing;
    try {
      existing = await _storage.read();
    } catch (_) {}
    if (existing != null && isValidDeviceId(existing)) return _cached = existing;
    final fresh = generateDeviceId(_random);
    try {
      await _storage.write(fresh);
    } catch (_) {}
    return _cached = fresh;
  }

  /// "iPhone" / "Android" - the platform name only (no device-info package is installed).
  static String name() => deviceNameFor(isIOS: Platform.isIOS);

  /// At most 80 characters (server limit).
  static String deviceNameFor({required bool isIOS}) => isIOS ? 'iPhone' : 'Android';
}

/// Which friendly screen a login refusal needs.
enum LoginRefusalKind { otherPhone, updateApp }

/// Thrown by login when the server refuses this phone or this app version. [message] is the
/// server's own text (kept for logs); the screen words it itself, in the app's language.
class LoginRefusedException implements Exception {
  final LoginRefusalKind kind;
  final String message;
  const LoginRefusedException(this.kind, this.message);
  @override
  String toString() => message;
}

/// The two refusals the server sends (400 / 403 body message), or null for any other error.
LoginRefusalKind? loginRefusalFor(int statusCode, String message) {
  if (statusCode != 400 && statusCode != 403) return null;
  final m = message.toLowerCase();
  if (m.contains('linked to another phone')) return LoginRefusalKind.otherPhone;
  if (m.contains('update the app')) return LoginRefusalKind.updateApp;
  return null;
}
