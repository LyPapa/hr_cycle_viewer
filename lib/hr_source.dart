import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

/// A pulzusadat forrása. A felület csak ezt ismeri, így a Bluetooth
/// csomag cserélhető anélkül, hogy a többi kód változna.
///
/// Egy valódi (BLE) forrásnak ezt a 4 dolgot kell tudnia:
///  - name: megjelenítendő név
///  - bpm: a pulzusértékek folyama (egy érték minden értesítésnél)
///  - start(): csatlakozás és feliratkozás
///  - stop(): leállítás és lecsatlakozás
abstract class HrSource {
  String get name;
  Stream<double> get bpm;
  Future<void> start();
  Future<void> stop();
}

/// A szabványos Heart Rate Measurement jellemző (0x2A37) értelmezése.
/// Az első bájt a flags: a 0. bit 0 esetén 8 bites, 1 esetén 16 bites pulzus.
int? parseHeartRateMeasurement(Uint8List data) {
  if (data.length < 2) return null;
  final is16 = (data[0] & 0x01) != 0;
  if (is16) {
    if (data.length < 3) return null;
    return data[1] | (data[2] << 8);
  }
  return data[1];
}

/// Szimulált pulzusöv a kipróbáláshoz. A terhelés indításakor (loadStarted)
/// a pulzus elsőrendű rendszerként emelkedik a csúcs felé, a terhelés végén
/// (loadEnded) lecseng a nyugalmi értékre, +-1 bpm zajjal. Minden újabb
/// terhelésnél a lecsengés 15%-kal lassabb (fáradás), így a javaslat színei
/// is kipróbálhatók. A resetFatigue új gyakorlatsornál nullázza a fáradást.
class SimulatedHrSource implements HrSource {
  static const double base = 76;
  static const double peakBase = 107;
  static const double tauUp = 10; // emelkedés időállandója (s)
  static const double tauDownBase = 30; // lecsengés időállandója az első sorozatnál (s)

  final StreamController<double> _ctrl = StreamController<double>.broadcast();
  final math.Random _rnd = math.Random();
  Timer? _timer;
  final Stopwatch _loadWatch = Stopwatch();

  /// Ennyi idő után a szimulált gyakorló magától abbahagyja a terhelést.
  final double loadSeconds;

  SimulatedHrSource({this.loadSeconds = 30});
  double _hr = base;
  double _target = base;
  double _tauDown = tauDownBase;
  bool _loading = false;
  int _loads = 0;

  @override
  String get name => 'Szimulált pulzusöv';

  @override
  Stream<double> get bpm => _ctrl.stream;

  /// A felület hívja a Terhelés indul gombnál.
  void loadStarted() {
    _loads++;
    _loading = true;
    _loadWatch
      ..reset()
      ..start();
    _target = peakBase + (_rnd.nextDouble() - 0.5) * 6;
    _tauDown = tauDownBase * (1 + 0.15 * (_loads - 1));
  }

  /// A felület hívja a Terhelés VÉGE gombnál (vagy megszakításnál).
  void loadEnded() {
    _loading = false;
    _target = base;
  }

  void resetFatigue() => _loads = 0;

  @override
  Future<void> start() async {
    _hr = base;
    _target = base;
    _loading = false;
    _timer?.cancel();
    const dt = 0.5;
    _timer = Timer.periodic(const Duration(milliseconds: 500), (_) {
      if (_loading && _loadWatch.elapsedMilliseconds / 1000 >= loadSeconds) {
        loadEnded();
      }
      final tau = _loading ? tauUp : _tauDown;
      _hr += (_target - _hr) * (1 - math.exp(-dt / tau));
      _ctrl.add((_hr + (_rnd.nextDouble() - 0.5) * 2).roundToDouble());
    });
  }

  @override
  Future<void> stop() async {
    _timer?.cancel();
    _timer = null;
  }
}
