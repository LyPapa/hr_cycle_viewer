import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/services.dart';

/// A hangjelzések: az assets/sounds mappa start.wav, next.wav, end.wav fájljai.
///  start: a gyakorlatsor indítása (5 s várakozás után)
///  next:  a pihenő lejárt, indul a következő sorozat
///  end:   a gyakorlatsor vége (két füttyentés)
enum Cue { start, next, end }

class Sounds {
  final AudioPlayer _player = AudioPlayer();

  /// Lejátssza a hangot. Hiba esetén a hibaüzenettel tér vissza, és tartalékként
  /// rendszerhangot ad (start: 1, next: 2, end: 3 sípszó), így a hang útvonala
  /// (hangszóró, hangerő) ellenőrizhető. Siker esetén null.
  Future<String?> play(Cue cue) async {
    try {
      await _player.stop();
      await _player.setVolume(1.0);
      await _player.play(AssetSource('sounds/${cue.name}.wav'));
      return null;
    } catch (e) {
      await _fallback(cue);
      return '$e';
    }
  }

  Future<void> _fallback(Cue cue) async {
    final n = cue == Cue.start ? 1 : (cue == Cue.next ? 2 : 3);
    for (var i = 0; i < n; i++) {
      await SystemSound.play(SystemSoundType.alert);
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
  }

  Future<void> dispose() => _player.dispose();
}
