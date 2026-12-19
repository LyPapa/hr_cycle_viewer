import 'dart:math' as math;

import 'next_round_advisor.dart';

/// Egy elvégzett sorozat: hány ismétlés volt, és mit javasolt a görbéje.
class SetRecord {
  final int reps;
  final Advice advice;
  const SetRecord(this.reps, this.advice);
}

/// A gyakorlatsor (pl. 5x10) és a sorozatonkénti adaptáció.
class SessionPlanner {
  int targetSets;
  int targetReps;
  final List<SetRecord> sets = [];

  SessionPlanner({this.targetSets = 5, this.targetReps = 10});

  int get minReps => math.max(3, (targetReps * 0.5).round());
  int get maxReps => (targetReps * 1.5).ceil();

  bool get finished => sets.length >= targetSets;

  /// A következő sorozat javasolt ismétlésszáma az utolsó görbe alapján.
  /// Az első sorozat a cél ismétlésszámmal indul.
  int get nextReps {
    if (sets.isEmpty) return targetReps;
    final last = sets.last;
    final pct = last.advice.repChangePct;
    var next = (last.reps * (1 + pct / 100)).round();
    if (pct > 0 && next <= last.reps) next = last.reps + 1;
    if (pct < 0 && next >= last.reps) next = last.reps - 1;
    return next.clamp(minReps, maxReps).toInt();
  }

  /// Két egymást követő piros: a pihenő vagy a gyakorlat befejezése javasolt.
  bool get shouldStop {
    if (sets.length < 2) return false;
    final a = sets[sets.length - 1].advice.light;
    final b = sets[sets.length - 2].advice.light;
    return a == Light.red && b == Light.red;
  }

  int get totalReps => sets.fold<int>(0, (a, s) => a + s.reps);
  int get plannedTotal => targetSets * targetReps;

  String get pattern => sets.map((s) => s.reps).join(', ');

  double? _mean(Iterable<double?> v) {
    final l = v.whereType<double>().toList();
    if (l.isEmpty) return null;
    return l.reduce((a, b) => a + b) / l.length;
  }

  double? get meanF60 => _mean(sets.map((s) => s.advice.metrics.f60));
  double? get meanTau => _mean(sets.map((s) => s.advice.metrics.tau));

  /// Mentéshez vagy későbbi alkalmak összehasonlításához.
  Map<String, dynamic> toJson() => {
        'date': DateTime.now().toIso8601String(),
        'targetSets': targetSets,
        'targetReps': targetReps,
        'totalReps': totalReps,
        'plannedTotal': plannedTotal,
        'sets': [
          for (final s in sets)
            {
              'reps': s.reps,
              'light': s.advice.light.name,
              'repChangePct': s.advice.repChangePct,
              'hr0': s.advice.metrics.hr0,
              'hrPeak': s.advice.metrics.hrPeak,
              'f60': s.advice.metrics.f60,
              'tau': s.advice.metrics.tau,
              'tRec': s.advice.metrics.tRec,
            }
        ],
      };
}
