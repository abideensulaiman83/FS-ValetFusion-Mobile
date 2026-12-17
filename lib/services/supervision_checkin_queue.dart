// lib/services/supervision_checkin_queue.dart
//
// A check-in made without signal (basement, lift lobby) is kept on the phone - property, GPS fix,
// the time it was made and the path of its photo - and sent as soon as the network is back. The
// screen shows "Waiting to send" meanwhile. Only one check-in can wait (a second one makes no
// sense until the first is on the server). Rules match the ping queue: a network failure keeps it,
// a server refusal (4xx, e.g. "A photo is required") drops it and tells the supervisor why.
import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'supervision_models.dart';

class PendingCheckIn {
  final int propertyId;
  final String propertyName;
  final double lat;
  final double lng;
  final double? accuracyM;
  final DateTime at; // UTC
  /// Copy of the photo in the app's own folder (survives the picker's temp files being cleared).
  final String? selfiePath;
  const PendingCheckIn({
    required this.propertyId,
    required this.propertyName,
    required this.lat,
    required this.lng,
    this.accuracyM,
    required this.at,
    this.selfiePath,
  });

  Map<String, dynamic> toJson() => {
        'propertyId': propertyId,
        'propertyName': propertyName,
        'lat': lat,
        'lng': lng,
        'accuracyM': ?accuracyM,
        'at': at.toUtc().toIso8601String(),
        'selfiePath': ?selfiePath,
      };

  factory PendingCheckIn.fromJson(Map<String, dynamic> j) => PendingCheckIn(
        propertyId: (j['propertyId'] as num).toInt(),
        propertyName: '${j['propertyName'] ?? ''}',
        lat: (j['lat'] as num).toDouble(),
        lng: (j['lng'] as num).toDouble(),
        accuracyM: (j['accuracyM'] as num?)?.toDouble(),
        at: DateTime.parse(j['at'] as String).toUtc(),
        selfiePath: j['selfiePath'] as String?,
      );
}

/// What happened when the waiting check-in was tried.
enum CheckInFlushResult { nothing, sent, kept, rejected }

class CheckInStore {
  CheckInStore({this.storageKey = 'vf_supervision_checkin'});
  final String storageKey;

  final ValueNotifier<PendingCheckIn?> pending = ValueNotifier<PendingCheckIn?>(null);
  /// Why the last waiting check-in was refused (shown once, then cleared by the screen).
  final ValueNotifier<String?> lastRejection = ValueNotifier<String?>(null);

  Future<void>? _sending;

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(storageKey);
    PendingCheckIn? p;
    if (raw != null) {
      try {
        p = PendingCheckIn.fromJson((jsonDecode(raw) as Map).cast<String, dynamic>());
      } catch (_) {
        await prefs.remove(storageKey); // unreadable - do not crash the screen over it
      }
    }
    pending.value = p;
  }

  Future<void> save(PendingCheckIn p) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(storageKey, jsonEncode(p.toJson()));
    pending.value = p;
  }

  Future<void> clear() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(storageKey);
    pending.value = null;
  }

  /// Sends the waiting check-in with [send]. [isNetwork] says whether a failure means "no signal"
  /// (keep it) - anything else is a refusal (drop it, remember the message). [onDone] runs after a
  /// send or a refusal, e.g. to delete the photo file. Concurrent calls share one attempt.
  Future<(CheckInFlushResult, SvVisit?)> flush(
    Future<SvVisit> Function(PendingCheckIn p) send, {
    required bool Function(Object e) isNetwork,
    Future<void> Function(PendingCheckIn p)? onDone,
  }) async {
    if (_sending != null) {
      await _sending;
      return (CheckInFlushResult.nothing, null);
    }
    final p = pending.value;
    if (p == null) return (CheckInFlushResult.nothing, null);
    final done = Completer<void>();
    _sending = done.future;
    try {
      final v = await send(p);
      await clear();
      await onDone?.call(p);
      return (CheckInFlushResult.sent, v);
    } catch (e) {
      if (isNetwork(e)) return (CheckInFlushResult.kept, null);
      lastRejection.value = e.toString().replaceAll('Exception: ', '');
      await clear();
      await onDone?.call(p);
      return (CheckInFlushResult.rejected, null);
    } finally {
      _sending = null;
      done.complete();
    }
  }
}
