import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_blue_plus/flutter_blue_plus.dart';

import 'hr_source.dart';

/// Bluetooth LE mellkasi pulzusöv a szabványos Heart Rate szolgáltatással
/// (0x180D) és Heart Rate Measurement jellemzővel (0x2A37).
/// Az első olyan eszközhöz csatlakozik, amelyik a 180D szolgáltatást hirdeti.
class FlutterBluePlusHrSource implements HrSource {
  FlutterBluePlusHrSource({this.scanTimeout = const Duration(seconds: 15)});

  final Duration scanTimeout;

  static final Guid _hrService = Guid('180D');
  static final Guid _hrChar = Guid('2A37');

  final StreamController<double> _ctrl = StreamController<double>.broadcast();
  BluetoothDevice? _device;
  StreamSubscription<List<ScanResult>>? _scanSub;
  StreamSubscription<List<int>>? _valueSub;
  StreamSubscription<BluetoothConnectionState>? _connSub;
  String _name = 'Bluetooth pulzusöv';

  @override
  String get name => _name;

  @override
  Stream<double> get bpm => _ctrl.stream;

  @override
  Future<void> start() async {
    try {
      await _start();
    } catch (_) {
      await stop();
      rethrow;
    }
  }

  Future<void> _start() async {
    if (await FlutterBluePlus.isSupported == false) {
      throw Exception('A Bluetooth nem támogatott ezen az eszközön');
    }

    await FlutterBluePlus.adapterState
        .where((s) => s == BluetoothAdapterState.on)
        .first
        .timeout(
          const Duration(seconds: 10),
          onTimeout: () =>
              throw Exception('A Bluetooth ki van kapcsolva, vagy nincs engedély'),
        );

    // Keresés: az első eszköz, amelyik a Heart Rate szolgáltatást hirdeti
    final found = Completer<BluetoothDevice>();
    _scanSub = FlutterBluePlus.onScanResults.listen(
      (results) {
        if (results.isNotEmpty && !found.isCompleted) {
          found.complete(results.last.device);
        }
      },
      onError: (Object e) {
        if (!found.isCompleted) found.completeError(e);
      },
    );
    await FlutterBluePlus.startScan(withServices: [_hrService], timeout: scanTimeout);
    final device = await found.future.timeout(
      scanTimeout + const Duration(seconds: 2),
      onTimeout: () =>
          throw Exception('Nem található pulzusöv. Ellenőrizd, hogy fel van-e fűzve, és más nem csatlakozik-e hozzá.'),
    );
    await FlutterBluePlus.stopScan();
    await _scanSub?.cancel();
    _scanSub = null;

    // Csatlakozás
    // A flutter_blue_plus 2.3-tól kötelező megadni a licenc fajtáját.
    // Személyes, nonprofit és oktatási használatra ingyenes (License.nonprofit),
    // kereskedelmi célra License.commercial és fizetett licenc kell.
    // Régebbi 2.x verziókban az ingyenes érték neve License.free.
    await device.connect(license: License.nonprofit);
    _device = device;
    _name = device.platformName.isEmpty ? device.remoteId.str : device.platformName;

    // Heart Rate Measurement jellemző megkeresése
    final services = await device.discoverServices();
    BluetoothCharacteristic? hr;
    for (final s in services) {
      if (s.uuid == _hrService) {
        for (final c in s.characteristics) {
          if (c.uuid == _hrChar) hr = c;
        }
      }
    }
    if (hr == null) {
      throw Exception('Az eszközön nincs pulzus (0x2A37) jellemző');
    }

    // Értesítések
    _valueSub = hr.onValueReceived.listen((value) {
      final v = parseHeartRateMeasurement(Uint8List.fromList(value));
      if (v != null && v > 0) _ctrl.add(v.toDouble());
    });
    await hr.setNotifyValue(true);

    // Kapcsolatvesztés jelzése a felületnek
    _connSub = device.connectionState.listen((st) {
      if (st == BluetoothConnectionState.disconnected) {
        _ctrl.addError('A pulzusöv lecsatlakozott');
      }
    });
  }

  @override
  Future<void> stop() async {
    await _valueSub?.cancel();
    _valueSub = null;
    await _connSub?.cancel();
    _connSub = null;
    await _scanSub?.cancel();
    _scanSub = null;
    try {
      await FlutterBluePlus.stopScan();
    } catch (_) {}
    try {
      await _device?.disconnect();
    } catch (_) {}
    _device = null;
  }
}
