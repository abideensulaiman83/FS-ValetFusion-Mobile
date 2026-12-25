// lib/services/supervision_ping_queue.dart
//
// Position reports a checked-in supervisor could not send (no signal) are kept on the phone
// (SharedPreferences, so they survive the app being closed) and replayed in order with
// POST /me/pings as soon as the network is back. Every point carries the time it was taken
// ("at"), so the server places it correctly on the visit's timeline however late it arrives.
//
// Rules: network failure -> keep everything and try again later; the server refusing a batch
// (4xx, e.g. "not checked in" after the visit was closed on the portal) -> drop that batch, it
// can never be accepted; server error (5xx) -> keep and retry. The queue is capped so a phone
// left offline for days cannot grow it without limit (oldest points go first).
import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

class PingPoint {
  final double lat;
  final double lng;
  final double? accuracyM;
  final DateTime at; // UTC
  final int? batteryPct;
  /// Location services were on when the point was taken; null = not sent (older behaviour). The
  /// server also learns about switch-offs through POST /me/health.
  final bool? gpsOn;
  /// Taken during a shift (kept on the phone only: the server links points to the shift itself).
  final bool shift;
  const PingPoint({required this.lat, required this.lng, this.accuracyM, required this.at, this.batteryPct, this.gpsOn, this.shift = false});

  /// What goes to the server.
  Map<String, dynamic> toJson() => {
        'lat': lat,
        'lng': lng,
        'accuracyM': ?accuracyM,
        'at': at.toUtc().toIso8601String(),
        'gpsOn': ?gpsOn,
        'batteryPct': ?batteryPct,
      };

  /// What is kept on the phone while the point waits.
  Map<String, dynamic> toStored() => {...toJson(), 'shift': shift};

  factory PingPoint.fromJson(Map<String, dynamic> j) => PingPoint(
        lat: (j['lat'] as num).toDouble(),
        lng: (j['lng'] as num).toDouble(),
        accuracyM: (j['accuracyM'] as num?)?.toDouble(),
        at: DateTime.parse(j['at'] as String).toUtc(),
        batteryPct: (j['batteryPct'] as num?)?.toInt(),
        gpsOn: j['gpsOn'] is bool ? j['gpsOn'] as bool : null,
        shift: j['shift'] == true,
      );
}

/// Why sending failed - decides whether the points are kept.
enum PingSendFailure { network, rejected, server }

class PingSendException implements Exception {
  final PingSendFailure kind;
  final String message;
  const PingSendException(this.kind, this.message);
  @override
  String toString() => message;
}

/// Sends a batch; throws [PingSendException] (anything else is treated as a network failure).
typedef PingBatchSender = Future<void> Function(List<PingPoint> batch);

class PingQueue {
  PingQueue({this.storageKey = 'vf_supervision_pings', this.maxPoints = 2000, this.batchSize = 100});

  final String storageKey;
  final int maxPoints;
  final int batchSize;

  /// Number of points waiting, for the "Offline - 12 points waiting" banner.
  final ValueNotifier<int> pending = ValueNotifier<int>(0);

  List<PingPoint> _points = [];
  bool _loaded = false;
  Future<void>? _flushing;

  List<PingPoint> get points => List.unmodifiable(_points);

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(storageKey);
    _points = [];
    if (raw != null) {
      try {
        _points = (jsonDecode(raw) as List)
            .whereType<Map>()
            .map((e) => PingPoint.fromJson(e.cast<String, dynamic>()))
            .toList();
      } catch (_) {
        _points = []; // unreadable - start clean rather than crash the supervisor screen
      }
    }
    _loaded = true;
    pending.value = _points.length;
  }

  Future<void> _ensureLoaded() async {
    if (!_loaded) await load();
  }

  Future<void> _save() async {
    final prefs = await SharedPreferences.getInstance();
    if (_points.isEmpty) {
      await prefs.remove(storageKey);
    } else {
      await prefs.setString(storageKey, jsonEncode(_points.map((p) => p.toStored()).toList()));
    }
    pending.value = _points.length;
  }

  Future<void> add(PingPoint p) async {
    await _ensureLoaded();
    _points.add(p);
    if (_points.length > maxPoints) _points.removeRange(0, _points.length - maxPoints);
    await _save();
  }

  Future<void> clear() async {
    await _ensureLoaded();
    _points = [];
    await _save();
  }

  /// Sends everything queued, oldest first, in batches. Returns true when the queue is empty
  /// afterwards. Concurrent calls share one run.
  Future<bool> flush(PingBatchSender send) async {
    await (_flushing ??= _doFlush(send).whenComplete(() => _flushing = null));
    return _points.isEmpty;
  }

  Future<void> _doFlush(PingBatchSender send) async {
    await _ensureLoaded();
    while (_points.isNotEmpty) {
      final batch = _points.take(batchSize).toList();
      try {
        await send(batch);
      } on PingSendException catch (e) {
        if (e.kind == PingSendFailure.rejected) {
          _points.removeRange(0, batch.length);
          await _save();
          continue;
        }
        return; // network / server: keep and retry later
      } catch (_) {
        return;
      }
      _points.removeRange(0, batch.length);
      await _save();
    }
  }
}
