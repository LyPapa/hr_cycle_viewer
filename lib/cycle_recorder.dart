import 'dart:math' as math;

import 'measurement.dart';
import 'next_round_advisor.dart';

enum RecState { idle, loading, recovering, done }

/// Egy terhelés-ciklus rögzítése élő pulzusmintákból.
///
/// A terhelés végét kézzel (markLoadEnd) vagy automatikusan lehet jelölni.
/// Automatikus észlelésnél a terhelés vége a pulzus csúcsának ideje, ha a
/// pulzus a csúcs alá esett legalább dropBpm értékkel dropSamples mintán át.
/// Ha a pihenő alatt új csúcs jön, a terhelés folytatódik (a csúcs felülíródik).
/// A kézi jelölés mindig felülír, és kikapcsolja az automatikát az adott ciklusra.
///
/// A rögzítés befejeződik, ha a vagus ablak lejárt és a pulzus visszaállt a
/// kezdőérték közelébe, vagy ha letelt a maxRestSeconds a terhelés vége óta.
class CycleRecorder {
  CycleRecorder({
    this.vagusTime = 60,
    this.maxSeconds = 900,
    this.maxRestSeconds = 300,
    this.autoLoadEnd = true,
    this.minLoadSeconds = 15,
    this.dropBpm = 4,
    this.dropSamples = 3,
  });

  final double vagusTime; // a terhelés vége utáni vagus ablak (s)
  final double maxSeconds; // biztonsági időkorlát a start óta
  final double maxRestSeconds; // legfeljebb ennyit vár a visszaállásra (s)
  final bool autoLoadEnd; // a terhelés végének automatikus észlelése
  final double minLoadSeconds; // ennél rövidebb terhelésnél nincs észlelés
  final double dropBpm; // ennyivel kell a pulzusnak a csúcs alá esnie
  final int dropSamples; // ennyi egymás utáni mintán át

  RecState state = RecState.idle;
  final List<HrSample> _abs = []; // t: epoch másodperc
  double? _loadStart;
  double? _loadEnd;
  bool _manualEnd = false;
  double _maxHr = 0;
  double _maxT = 0;
  int _dropCount = 0;

  double _now() => DateTime.now().microsecondsSinceEpoch / 1e6;

  double? get loadEndRel =>
      (_loadStart == null || _loadEnd == null) ? null : _loadEnd! - _loadStart!;

  /// Igaz, ha a terhelés végét a program észlelte (nem kézzel jelölték).
  bool get autoDetected => _loadEnd != null && !_manualEnd;

  double get elapsed => _loadStart == null ? 0 : _now() - _loadStart!;
  double get sinceLoadEnd => _loadEnd == null ? 0 : _now() - _loadEnd!;

  /// Az eddigi minták a terhelés kezdetétől számított idővel.
  List<HrSample> get relSamples {
    final s0 = _loadStart;
    if (s0 == null) return const [];
    return [for (final s in _abs) HrSample(s.t - s0, s.hr)];
  }

  void start() {
    _abs.clear();
    _loadStart = _now();
    _loadEnd = null;
    _manualEnd = false;
    _maxHr = 0;
    _maxT = 0;
    _dropCount = 0;
    state = RecState.loading;
  }

  /// Kézi jelölés: mindig felülírja az előzőt (az automatikusat is).
  void markLoadEnd() {
    if (state != RecState.loading && state != RecState.recovering) return;
    _loadEnd = _now();
    _manualEnd = true;
    state = RecState.recovering;
  }

  /// Új pulzusminta. Igazzal tér vissza, ha a rögzítés ezzel véget ért.
  bool onSample(double hr) {
    if (state != RecState.loading && state != RecState.recovering) return false;
    final now = _now();
    _abs.add(HrSample(now, hr));
    if (now - _loadStart! > maxSeconds) {
      state = RecState.done;
      return true;
    }
    if (autoLoadEnd && !_manualEnd) _detectLoadEnd(hr, now);
    if (state == RecState.recovering) {
      final since = now - _loadEnd!;
      if (since >= maxRestSeconds || (since >= vagusTime && _recovered())) {
        state = RecState.done;
        return true;
      }
    }
    return false;
  }

  void _detectLoadEnd(double hr, double now) {
    if (hr > _maxHr) {
      _maxHr = hr;
      _maxT = now;
      _dropCount = 0;
      if (state == RecState.recovering) {
        // új csúcs: a terhelés folytatódik
        state = RecState.loading;
        _loadEnd = null;
      }
      return;
    }
    if (state == RecState.loading &&
        now - _loadStart! >= minLoadSeconds &&
        _maxHr - hr >= dropBpm) {
      _dropCount++;
      if (_dropCount >= dropSamples) {
        _loadEnd = _maxT;
        state = RecState.recovering;
      }
    } else {
      _dropCount = 0;
    }
  }

  bool _recovered() {
    if (_abs.length < 8) return false;
    final hr0 = (_abs[0].hr + _abs[1].hr + _abs[2].hr) / 3;
    final peak = _abs.map((e) => e.hr).reduce(math.max);
    final tol = math.max(3.0, 0.1 * (peak - hr0));
    final n = _abs.length;
    final last3 = (_abs[n - 1].hr + _abs[n - 2].hr + _abs[n - 3].hr) / 3;
    return last3 <= hr0 + tol;
  }

  /// A futó rögzítés eldobása (nem készül mérés).
  void cancel() {
    _abs.clear();
    _loadStart = null;
    _loadEnd = null;
    _manualEnd = false;
    state = RecState.idle;
  }

  void finish() {
    if (state == RecState.loading || state == RecState.recovering) {
      state = RecState.done;
    }
  }

  /// A kész mérés, vagy null, ha nincs terhelés vége jelölés vagy kevés a minta.
  Measurement? build({int? reps}) {
    final s0 = _loadStart, e0 = _loadEnd;
    if (s0 == null || e0 == null || _abs.length < 6) return null;
    final hrs = _abs.map((e) => e.hr);
    return Measurement(
      loadStart: s0,
      loadEndRel: e0 - s0,
      vagusTime: vagusTime,
      restTime: _abs.last.t - e0,
      pulseMin: hrs.reduce(math.min),
      pulseMax: hrs.reduce(math.max),
      samples: relSamples,
      reps: reps,
    );
  }
}
