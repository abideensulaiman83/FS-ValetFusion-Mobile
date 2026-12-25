// lib/services/supervision_safety_queue.dart
//
// Two small things that must reach head office even after a bad-signal stretch:
//  * [HealthQueue] - "location switched off / on" reports (POST /me/health). Kept in order on the
//    phone (SharedPreferences) and replayed when the network is back; capped at 20.
//  * [SosStore]    - an SOS that could not be sent. Kept with the position and time it was made
//    and retried until it goes ("SOS waiting to send"). A server refusal (4xx) drops it and says why.
// Same rules as the ping queue: no signal / 401 / 5xx keep, other 4xx drop.
import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

class HealthReport {
  final bool gpsOn;
  final String? reason;
  final DateTime at; // UTC
  const HealthReport({required this.gpsOn, this.reason, required this.at});

  Map<String, dynamic> toStored() => {'gpsOn': gpsOn, 'reason': ?reason, 'at': at.toUtc().toIso8601String()};

  factory HealthReport.fromJson(Map<String, dynamic> j) => HealthReport(
        gpsOn: j['gpsOn'] == true,
        reason: j['reason'] as String?,
        at: DateTime.tryParse('${j['at']}')?.toUtc() ?? DateTime.now().toUtc(),
      );
}

/// Outcome of one send: the report is [delivered], must be [keep]t for later, or is [drop]ped.
enum SendVerdict { delivered, keep, drop }

class HealthQueue {
  HealthQueue({this.storageKey = 'vf_supervision_health', this.maxItems = 20});
  final String storageKey;
  final int maxItems;
  final ValueNotifier<int> pending = ValueNotifier<int>(0);

  List<HealthReport> _items = [];
  bool _loaded = false;
  Future<void>? _flushing;

  List<HealthReport> get items => List.unmodifiable(_items);

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    _items = [];
    final raw = prefs.getString(storageKey);
    if (raw != null) {
      try {
        _items = (jsonDecode(raw) as List).whereType<Map>().map((e) => HealthReport.fromJson(e.cast<String, dynamic>())).toList();
      } catch (_) {
        _items = [];
      }
    }
    _loaded = true;
    pending.value = _items.length;
  }

  Future<void> _save() async {
    final prefs = await SharedPreferences.getInstance();
    if (_items.isEmpty) {
      await prefs.remove(storageKey);
    } else {
      await prefs.setString(storageKey, jsonEncode(_items.map((e) => e.toStored()).toList()));
    }
    pending.value = _items.length;
  }

  Future<void> add(HealthReport r) async {
    if (!_loaded) await load();
    _items.add(r);
    if (_items.length > maxItems) _items.removeRange(0, _items.length - maxItems);
    await _save();
  }

  Future<void> clear() async {
    if (!_loaded) await load();
    _items = [];
    await _save();
  }

  /// Sends oldest first; stops at the first one that must be kept. Concurrent calls share one run.
  Future<bool> flush(Future<SendVerdict> Function(HealthReport r) send) async {
    await (_flushing ??= _doFlush(send).whenComplete(() => _flushing = null));
    return _items.isEmpty;
  }

  Future<void> _doFlush(Future<SendVerdict> Function(HealthReport r) send) async {
    if (!_loaded) await load();
    while (_items.isNotEmpty) {
      SendVerdict v;
      try {
        v = await send(_items.first);
      } catch (_) {
        v = SendVerdict.keep;
      }
      if (v == SendVerdict.keep) return;
      _items.removeAt(0);
      await _save();
    }
  }
}

class PendingSos {
  final double lat;
  final double lng;
  final double? accuracyM;
  final String? note;
  final DateTime at; // UTC - when the supervisor pressed it
  const PendingSos({required this.lat, required this.lng, this.accuracyM, this.note, required this.at});

  Map<String, dynamic> toStored() => {
        'lat': lat,
        'lng': lng,
        'accuracyM': ?accuracyM,
        if (note != null && note!.trim().isNotEmpty) 'note': note!.trim(),
        'at': at.toUtc().toIso8601String(),
      };

  factory PendingSos.fromJson(Map<String, dynamic> j) => PendingSos(
        lat: (j['lat'] as num).toDouble(),
        lng: (j['lng'] as num).toDouble(),
        accuracyM: (j['accuracyM'] as num?)?.toDouble(),
        note: j['note'] as String?,
        at: DateTime.parse(j['at'] as String).toUtc(),
      );
}

class SosStore {
  SosStore({this.storageKey = 'vf_supervision_sos'});
  final String storageKey;
  final ValueNotifier<PendingSos?> pending = ValueNotifier<PendingSos?>(null);
  /// Why the last waiting SOS was refused (shown once).
  final ValueNotifier<String?> lastRejection = ValueNotifier<String?>(null);
  Future<void>? _sending;

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    PendingSos? p;
    final raw = prefs.getString(storageKey);
    if (raw != null) {
      try {
        p = PendingSos.fromJson((jsonDecode(raw) as Map).cast<String, dynamic>());
      } catch (_) {
        await prefs.remove(storageKey);
      }
    }
    pending.value = p;
  }

  Future<void> save(PendingSos p) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(storageKey, jsonEncode(p.toStored()));
    pending.value = p;
  }

  Future<void> clear() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(storageKey);
    pending.value = null;
  }

  /// Tries the waiting SOS once. true = it went (and is cleared).
  Future<bool> flush(Future<SendVerdict> Function(PendingSos p) send, {String Function(Object e)? describe}) async {
    if (_sending != null) {
      await _sending;
      return pending.value == null;
    }
    final p = pending.value;
    if (p == null) return true;
    final done = Completer<void>();
    _sending = done.future;
    try {
      final v = await send(p);
      if (v == SendVerdict.keep) return false;
      await clear();
      return v == SendVerdict.delivered;
    } catch (e) {
      lastRejection.value = describe?.call(e) ?? '$e';
      await clear();
      return false;
    } finally {
      _sending = null;
      done.complete();
    }
  }
}
