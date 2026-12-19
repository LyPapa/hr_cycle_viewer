import 'dart:convert';

import 'next_round_advisor.dart';

/// Az értékelő algoritmus verziója. Minden logikai változtatásnál emeld,
/// a mentett mérések ezt a verziót viszik magukkal.
const String kAlgorithmVersion = '1';

/// Egy ciklus (egy sorozat) mérése. A JSON formátum megegyezik az
/// eddigi alkalmazásodéval, kiegészítve opcionális mezőkkel:
/// reps, session, setNo, advice (a mentéskori értékelés).
class Measurement {
  final double loadStart; // abszolút idő (epoch s)
  final double loadEndRel; // a terhelés vége a start után (s)
  final double? vagusTime;
  final double? restTime;
  final double? pulseMin;
  final double? pulseMax;
  final List<HrSample> samples; // t: másodperc a terhelés kezdetétől
  final int? reps;
  final String? session;
  final int? setNo;
  final Map<String, dynamic>? savedAdvice;

  const Measurement({
    required this.loadStart,
    required this.loadEndRel,
    required this.samples,
    this.vagusTime,
    this.restTime,
    this.pulseMin,
    this.pulseMax,
    this.reps,
    this.session,
    this.setNo,
    this.savedAdvice,
  });

  DateTime get startTime =>
      DateTime.fromMillisecondsSinceEpoch((loadStart * 1000).round());

  Measurement copyWith({
    int? reps,
    String? session,
    int? setNo,
    Map<String, dynamic>? savedAdvice,
  }) {
    return Measurement(
      loadStart: loadStart,
      loadEndRel: loadEndRel,
      samples: samples,
      vagusTime: vagusTime,
      restTime: restTime,
      pulseMin: pulseMin,
      pulseMax: pulseMax,
      reps: reps ?? this.reps,
      session: session ?? this.session,
      setNo: setNo ?? this.setNo,
      savedAdvice: savedAdvice ?? this.savedAdvice,
    );
  }

  factory Measurement.parse(String text) {
    // A szöveg körül lehet felesleg, ezért az első { és az utolsó } közötti rész kell.
    final a = text.indexOf('{');
    final b = text.lastIndexOf('}');
    if (a < 0 || b <= a) {
      throw const FormatException('nem található JSON objektum');
    }
    final decoded = jsonDecode(text.substring(a, b + 1));
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('a JSON nem objektum');
    }
    final map = decoded;

    double req(String k) {
      final v = map[k];
      if (v is num) return v.toDouble();
      throw FormatException('hiányzó mező: $k');
    }

    double? opt(String k) {
      final v = map[k];
      return v is num ? v.toDouble() : null;
    }

    final loadStart = req('loadStartTime');
    final space = req('spaceAbsoluteTime');

    final raw = map['data'];
    if (raw is! List) throw const FormatException('hiányzik a data lista');

    final samples = <HrSample>[];
    for (final e in raw) {
      if (e is Map) {
        final t = e['t'];
        final hr = e['hr'];
        if (t is num && hr is num) {
          samples.add(HrSample(t.toDouble() - loadStart, hr.toDouble()));
        }
      }
    }
    if (samples.length < 6) {
      throw const FormatException('túl kevés pulzusminta');
    }
    samples.sort((p, q) => p.t.compareTo(q.t));

    final adv = map['advice'];
    final sess = map['session'];

    return Measurement(
      loadStart: loadStart,
      loadEndRel: space - loadStart,
      samples: samples,
      vagusTime: opt('vagusTime'),
      restTime: opt('restTime'),
      pulseMin: opt('pulseMin'),
      pulseMax: opt('pulseMax'),
      reps: opt('reps')?.round(),
      session: sess is String ? sess : null,
      setNo: opt('setNo')?.round(),
      savedAdvice: adv is Map<String, dynamic> ? adv : null,
    );
  }

  Map<String, dynamic> toJson() {
    final space = loadStart + loadEndRel;
    return {
      'loadStartTime': loadStart,
      'spaceAbsoluteTime': space,
      if (vagusTime != null) 'vagusTime': vagusTime,
      if (vagusTime != null) 'vagusAbsoluteTime': space + vagusTime!,
      if (restTime != null) 'restTime': restTime,
      if (pulseMin != null) 'pulseMin': pulseMin,
      if (pulseMax != null) 'pulseMax': pulseMax,
      if (reps != null) 'reps': reps,
      if (session != null) 'session': session,
      if (setNo != null) 'setNo': setNo,
      if (savedAdvice != null) 'advice': savedAdvice,
      'data': [
        for (final s in samples) {'t': loadStart + s.t, 'hr': s.hr}
      ],
    };
  }
}
