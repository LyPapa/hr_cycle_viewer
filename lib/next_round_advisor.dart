import 'dart:math' as math;

/// Egy pulzusminta: t = másodperc a ciklus kezdetétől, hr = bpm.
class HrSample {
  final double t;
  final double hr;
  const HrSample(this.t, this.hr);
}

enum Light { green, yellow, red }

class CurveMetrics {
  final double hr0; // kezdő pulzus
  final double hrPeak; // simított csúcs
  final double tPeak; // a csúcs ideje (s)
  final double deltaHr; // csúcs - hr0
  final double relRise; // deltaHr / hr0 (kor és alkat nélkül is használható)
  final double tRef; // a terhelés vége (megadott, vagy a csúcs ideje)
  final double? loadDur; // terhelés hossza (s), ha ismert a vége
  final double? f60; // a kitérés hányad része ment le 60 s alatt
  final double? tRec; // visszaállás ideje a tRef-től (s), null ha nem állt vissza
  final double? tau; // lecsengés időállandója (s)
  final double? restLoadRatio; // tRec / loadDur
  final double? lateRise; // a terhelés utolsó harmadában a pulzus emelkedése / deltaHr

  const CurveMetrics({
    required this.hr0,
    required this.hrPeak,
    required this.tPeak,
    required this.deltaHr,
    required this.relRise,
    required this.tRef,
    this.loadDur,
    this.f60,
    this.tRec,
    this.tau,
    this.restLoadRatio,
    this.lateRise,
  });
}

class Advice {
  final Light light;
  final String action; // szöveges javaslat
  final double repChangePct; // javasolt ismétlésszám változás %-ban
  final List<String> reasons;
  final CurveMetrics metrics;

  const Advice(this.light, this.action, this.repChangePct, this.reasons, this.metrics);

  @override
  String toString() {
    final m = metrics;
    String f(double? v, [int d = 0]) => v == null ? '-' : v.toStringAsFixed(d);
    return '$action\n'
        '  HR0 ${f(m.hr0)}, csúcs ${f(m.hrPeak)}, dHR ${f(m.deltaHr)} '
        '(${f(m.relRise * 100)}% a HR0-hoz képest)\n'
        '  f60 ${f(m.f60 == null ? null : m.f60! * 100)}%, tau ${f(m.tau)} s, '
        'T_rec ${f(m.tRec)} s, pihenő/terhelés ${f(m.restLoadRatio, 1)}\n'
        '${reasons.map((r) => "  - $r").join("\n")}';
  }
}

/// Küszöbök. Mind kiindulópont, valós mérésekkel finomítandó.
class AdvisorConfig {
  final int smoothWindow;
  final double minDeltaBpm; // ennél kisebb kitérésnél a terhelés elhanyagolható
  final double lightRelRise; // ennél kisebb relatív emelkedés: könnyű terhelés
  final double f60Good, f60Bad; // zöld / piros határ
  final double tauGood, tauBad; // másodperc
  final double ratioWarn, ratioBad; // pihenő / terhelés
  final double lateRiseWarn; // még emelkedik a terhelés végén
  final double minLoadForPlateau; // ennél rövidebb terhelésnél nincs plató teszt

  const AdvisorConfig({
    this.smoothWindow = 3,
    this.minDeltaBpm = 6,
    this.lightRelRise = 0.15,
    this.f60Good = 0.70,
    this.f60Bad = 0.50,
    this.tauGood = 40,
    this.tauBad = 70,
    this.ratioWarn = 3,
    this.ratioBad = 5,
    this.lateRiseWarn = 0.25,
    this.minLoadForPlateau = 90,
  });
}

class NextRoundAdvisor {
  final AdvisorConfig cfg;
  const NextRoundAdvisor([this.cfg = const AdvisorConfig()]);

  List<double> _smooth(List<HrSample> s) {
    final w = cfg.smoothWindow ~/ 2;
    return List.generate(s.length, (i) {
      final a = math.max(0, i - w), b = math.min(s.length - 1, i + w);
      double sum = 0;
      for (var k = a; k <= b; k++) {
        sum += s[k].hr;
      }
      return sum / (b - a + 1);
    });
  }

  double _hrAt(List<HrSample> s, List<double> sm, double t) {
    if (t <= s.first.t) return sm.first;
    for (var i = 1; i < s.length; i++) {
      if (s[i].t >= t) {
        final dt = s[i].t - s[i - 1].t;
        if (dt <= 0) return sm[i];
        final f = (t - s[i - 1].t) / dt;
        return sm[i - 1] + f * (sm[i] - sm[i - 1]);
      }
    }
    return sm.last;
  }

  CurveMetrics measure(List<HrSample> s, {double? loadEndT}) {
    if (s.length < 6) throw ArgumentError('Túl kevés minta');
    final sm = _smooth(s);

    final n0 = math.min(3, s.length);
    final hr0 = s.take(n0).map((e) => e.hr).reduce((a, b) => a + b) / n0;

    var pk = 0;
    for (var i = 1; i < sm.length; i++) {
      if (sm[i] > sm[pk]) pk = i;
    }
    final hrPeak = sm[pk];
    final tPeak = s[pk].t;
    final delta = hrPeak - hr0;

    final tRef = loadEndT ?? tPeak;
    final loadDur = loadEndT == null ? null : loadEndT - s.first.t;

    // f60: a csúcshoz képest mennyi esett le a terhelés vége utáni 60. mp-re
    double? f60;
    if (delta > 0 && s.last.t >= tRef + 60) {
      f60 = (hrPeak - _hrAt(s, sm, tRef + 60)) / delta;
    }

    // T_rec: a terhelés vége után az első pont, ami hr0 + tűrés alatt van
    final tol = math.max(3.0, 0.1 * delta);
    double? tRec;
    var endIdx = s.length - 1;
    for (var i = pk; i < s.length; i++) {
      if (s[i].t >= tRef && sm[i] <= hr0 + tol) {
        tRec = s[i].t - tRef;
        endIdx = i;
        break;
      }
    }

    // tau: ln(hr - hr0) egyenesillesztése a csúcstól a visszaállásig
    double? tau;
    final xs = <double>[], ys = <double>[];
    for (var i = pk; i <= endIdx; i++) {
      final y = sm[i] - hr0;
      if (y > 2) {
        xs.add(s[i].t - tPeak);
        ys.add(math.log(y));
      }
    }
    if (xs.length >= 4) {
      final mx = xs.reduce((a, b) => a + b) / xs.length;
      final my = ys.reduce((a, b) => a + b) / ys.length;
      double sxy = 0, sxx = 0;
      for (var i = 0; i < xs.length; i++) {
        sxy += (xs[i] - mx) * (ys[i] - my);
        sxx += (xs[i] - mx) * (xs[i] - mx);
      }
      if (sxx > 0 && sxy / sxx < 0) tau = -sxx / sxy;
    }

    // Plató teszt: emelkedik-e még a pulzus a terhelés utolsó harmadában
    double? lateRise;
    if (loadDur != null && loadDur >= cfg.minLoadForPlateau && delta > 0) {
      final t1 = loadEndT! - loadDur / 3;
      lateRise = (_hrAt(s, sm, loadEndT) - _hrAt(s, sm, t1)) / delta;
    }

    return CurveMetrics(
      hr0: hr0,
      hrPeak: hrPeak,
      tPeak: tPeak,
      deltaHr: delta,
      relRise: hr0 > 0 ? delta / hr0 : 0,
      tRef: tRef,
      loadDur: loadDur,
      f60: f60,
      tRec: tRec,
      tau: tau,
      restLoadRatio: (tRec != null && loadDur != null && loadDur > 0) ? tRec / loadDur : null,
      lateRise: lateRise,
    );
  }

  Advice advise(List<HrSample> samples, {double? loadEndT}) {
    final m = measure(samples, loadEndT: loadEndT);

    // Elhanyagolható terhelés
    if (m.deltaHr < cfg.minDeltaBpm) {
      return Advice(
        Light.green,
        'ZÖLD: jelentősen növelhető',
        25,
        ['A pulzus alig emelkedett (${m.deltaHr.toStringAsFixed(1)} bpm), a terhelés túl könnyű'],
        m,
      );
    }

    final red = <String>[], warn = <String>[];

    if (m.tRec == null) {
      red.add('A pulzus nem állt vissza a kezdeti értékre');
    }
    if (m.f60 != null) {
      final t = 'Az első percben a kitérés ${(m.f60! * 100).toStringAsFixed(0)}%-a ment le';
      if (m.f60! < cfg.f60Bad) {
        red.add(t);
      } else if (m.f60! < cfg.f60Good) {
        warn.add(t);
      }
    }
    if (m.tau != null) {
      final t = 'Lecsengési időállandó ${m.tau!.toStringAsFixed(0)} s';
      if (m.tau! > cfg.tauBad) {
        red.add(t);
      } else if (m.tau! > cfg.tauGood) {
        warn.add(t);
      }
    }
    if (m.restLoadRatio != null) {
      final t = 'A visszaállás ${m.restLoadRatio!.toStringAsFixed(1)}-szer hosszabb a terhelésnél';
      if (m.restLoadRatio! > cfg.ratioBad) {
        red.add(t);
      } else if (m.restLoadRatio! > cfg.ratioWarn) {
        warn.add(t);
      }
    }
    if (m.lateRise != null && m.lateRise! > cfg.lateRiseWarn) {
      warn.add('A pulzus a terhelés végén is még emelkedett (nincs egyensúlyi szakasz)');
    }

    final hasEvidence = m.f60 != null || m.tau != null;

    if (red.isNotEmpty) {
      // Ha nem állt vissza, vagy nagyon lassú: erősebb csökkentés
      final strong = m.tRec == null || red.length >= 2;
      return Advice(Light.red, 'PIROS: csökkentendő',
          strong ? -25 : -15, [...red, ...warn], m);
    }
    if (warn.isEmpty && hasEvidence) {
      final light = m.relRise < cfg.lightRelRise;
      return Advice(
        Light.green,
        'ZÖLD: növelhető',
        light ? 20 : 10,
        [
          'Gyors, teljes visszaállás',
          if (light) 'A pulzusemelkedés kicsi a kiinduláshoz képest (${(m.relRise * 100).toStringAsFixed(0)}%)',
        ],
        m,
      );
    }
    return Advice(
      Light.yellow,
      'SÁRGA: tartható',
      0,
      warn.isEmpty ? ['Kevés adat a döntéshez, a mérés legyen hosszabb'] : warn,
      m,
    );
  }
}
