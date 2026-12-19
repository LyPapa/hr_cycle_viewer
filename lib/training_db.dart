import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/services.dart' show MissingPluginException;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';

import 'measurement.dart';
import 'next_round_advisor.dart';

/// Séma:
///  practitioners  gyakorló neve
///  workouts       a gyakorlatsor: gyakorló, megnevezés (pl. "5x5 felhúzás 50kg"),
///                 dátum és időpont, a terv (sorozat x ismétlés)
///  sets           sorozatonként: ismétlésszám, időpontok, mérési adatok,
///                 a mentéskori értékelés és a számolt mutatók
///  samples        a pulzusgörbe mintái (idő a terhelés kezdetétől, pulzus)

class Practitioner {
  final int id;
  final String name;
  const Practitioner(this.id, this.name);
}

class WorkoutRow {
  final int id;
  final int practitionerId;
  final String practitioner;
  final String title;
  final DateTime startedAt;
  final int targetSets;
  final int targetReps;
  final int setCount;
  final int totalReps;

  const WorkoutRow({
    required this.id,
    required this.practitionerId,
    required this.practitioner,
    required this.title,
    required this.startedAt,
    required this.targetSets,
    required this.targetReps,
    required this.setCount,
    required this.totalReps,
  });
}

class StoredSet {
  final int id;
  final int setNo;
  final int reps;
  final Measurement meas; // a görbével együtt
  final String? oldLight; // a mentéskori értékelés
  final double? oldPct;
  final String? oldAlgo;

  const StoredSet({
    required this.id,
    required this.setNo,
    required this.reps,
    required this.meas,
    this.oldLight,
    this.oldPct,
    this.oldAlgo,
  });
}

class TrainingDb {
  TrainingDb._();
  static final TrainingDb instance = TrainingDb._();
  static const int _schemaVersion = 1;

  Database? _db;
  String? _path;

  Future<Database> get _database async => _db ??= await _open();

  /// Az adatbázis fájl helye (megnyitja az adatbázist, ha még nincs nyitva).
  Future<String> location() async {
    await _database;
    return _path ?? '';
  }

  /// Creates a consistent, portable copy of the database for export.
  Future<Uint8List> exportBackup() async {
    final db = await _database;
    final checkpoint = await db.rawQuery('PRAGMA wal_checkpoint(FULL)');
    if (checkpoint.isNotEmpty && checkpoint.first['busy'] == 1) {
      throw StateError(
        'Az adatbázis éppen használatban van. Próbáld újra később.',
      );
    }
    return File(_path!).readAsBytes();
  }

  /// Validates and atomically replaces the current database with a backup.
  Future<void> restoreBackup(Uint8List bytes) async {
    if (bytes.isEmpty) throw const FormatException('Az adatbázisfájl üres.');

    final path = await location();
    final liveFile = File(path);
    final tempFile = File('$path.importing');
    final rollbackFile = File('$path.rollback');

    if (await tempFile.exists()) await tempFile.delete();
    await tempFile.writeAsBytes(bytes, flush: true);

    Database? candidate;
    try {
      candidate = await openDatabase(
        tempFile.path,
        readOnly: true,
        singleInstance: false,
      );
      final integrity = await candidate.rawQuery('PRAGMA integrity_check');
      if (integrity.isEmpty || integrity.first.values.first != 'ok') {
        throw const FormatException('Az adatbázis ellenőrzése sikertelen.');
      }

      final tables = await candidate.rawQuery(
        "SELECT name FROM sqlite_master WHERE type = 'table'",
      );
      final names = tables.map((row) => row['name'] as String).toSet();
      const requiredTables = {'practitioners', 'workouts', 'sets', 'samples'};
      if (!names.containsAll(requiredTables)) {
        throw const FormatException(
          'A fájl nem a Gyakorlatsor adaptáció adatbázisa.',
        );
      }
      if (await candidate.getVersion() != _schemaVersion) {
        throw const FormatException(
          'Az adatbázis verziója nem kompatibilis ezzel az alkalmazással.',
        );
      }
    } catch (_) {
      final openedCandidate = candidate;
      candidate = null;
      await openedCandidate?.close();
      if (await tempFile.exists()) await tempFile.delete();
      rethrow;
    } finally {
      await candidate?.close();
    }

    final currentDb = await _database;
    await currentDb.close();
    _db = null;

    var movedCurrent = false;
    var installedBackup = false;
    try {
      if (await rollbackFile.exists()) await rollbackFile.delete();
      if (await liveFile.exists()) {
        await liveFile.rename(rollbackFile.path);
        movedCurrent = true;
      }
      await tempFile.rename(liveFile.path);
      installedBackup = true;
      _path = path;
      _db = await _open();
      if (movedCurrent) await rollbackFile.delete();
    } catch (_) {
      await _db?.close();
      _db = null;
      if (installedBackup && await liveFile.exists()) {
        await liveFile.delete();
      }
      if (movedCurrent && await rollbackFile.exists()) {
        await rollbackFile.rename(liveFile.path);
      }
      _path = path;
      _db = await _open();
      rethrow;
    } finally {
      if (await tempFile.exists()) await tempFile.delete();
    }
  }

  // ---- Elérési út ----

  Directory _fallbackBase() {
    final env = Platform.environment;
    final home = Platform.isWindows ? env['USERPROFILE'] : env['HOME'];
    if (home == null || home.isEmpty) {
      throw Exception('Nem található a felhasználó mappája');
    }
    final docs = Directory('$home${Platform.pathSeparator}Documents');
    return docs.existsSync() ? docs : Directory(home);
  }

  Future<String> _dbPath() async {
    if (kIsWeb) {
      throw Exception(
        'Böngészőben nem támogatott az adatbázis. Futtasd az alkalmazást Windowson vagy Androidon.',
      );
    }
    if (Platform.isAndroid || Platform.isIOS) {
      return '${await getDatabasesPath()}${Platform.pathSeparator}hr_training.db';
    }
    // Asztali gép: Dokumentumok mappa, hr_measurements almappa
    Directory base;
    try {
      base = await getApplicationDocumentsDirectory();
    } on MissingPluginException {
      base = _fallbackBase();
    }
    final d = Directory('${base.path}${Platform.pathSeparator}hr_measurements');
    if (!await d.exists()) await d.create(recursive: true);
    return '${d.path}${Platform.pathSeparator}hr_training.db';
  }

  Future<Database> _open() async {
    final path = await _dbPath();
    _path = path;
    return openDatabase(
      path,
      version: _schemaVersion,
      onConfigure: (db) async {
        await db.execute('PRAGMA foreign_keys = ON');
      },
      onCreate: (db, version) async {
        const statements = <String>[
          '''CREATE TABLE practitioners (
               id INTEGER PRIMARY KEY AUTOINCREMENT,
               name TEXT NOT NULL UNIQUE COLLATE NOCASE
             )''',
          '''CREATE TABLE workouts (
               id INTEGER PRIMARY KEY AUTOINCREMENT,
               practitioner_id INTEGER NOT NULL REFERENCES practitioners(id),
               title TEXT NOT NULL,
               started_at INTEGER NOT NULL,
               target_sets INTEGER NOT NULL,
               target_reps INTEGER NOT NULL
             )''',
          '''CREATE TABLE sets (
               id INTEGER PRIMARY KEY AUTOINCREMENT,
               workout_id INTEGER NOT NULL REFERENCES workouts(id),
               set_no INTEGER NOT NULL,
               reps INTEGER NOT NULL,
               load_start REAL NOT NULL,
               load_end_rel REAL NOT NULL,
               vagus_time REAL,
               rest_time REAL,
               pulse_min REAL,
               pulse_max REAL,
               advice_algorithm TEXT,
               advice_light TEXT,
               advice_rep_change_pct REAL,
               hr0 REAL,
               hr_peak REAL,
               delta_hr REAL,
               f60 REAL,
               tau REAL,
               t_rec REAL,
               UNIQUE (workout_id, set_no)
             )''',
          '''CREATE TABLE samples (
               set_id INTEGER NOT NULL REFERENCES sets(id),
               t REAL NOT NULL,
               hr REAL NOT NULL
             )''',
          'CREATE INDEX idx_samples_set ON samples(set_id, t)',
          'CREATE INDEX idx_workouts_pract ON workouts(practitioner_id, started_at)',
        ];
        for (final s in statements) {
          await db.execute(s);
        }
      },
    );
  }

  // ---- Gyakorlók ----

  /// A legutóbb gyakorlók elöl.
  Future<List<Practitioner>> practitioners() async {
    final d = await _database;
    final rows = await d.rawQuery('''
      SELECT p.id AS id, p.name AS name
      FROM practitioners p
      LEFT JOIN workouts w ON w.practitioner_id = p.id
      GROUP BY p.id
      ORDER BY MAX(w.started_at) DESC, p.name COLLATE NOCASE
    ''');
    return [
      for (final r in rows) Practitioner(r['id'] as int, r['name'] as String),
    ];
  }

  Future<Practitioner> addPractitioner(String name) async {
    final n = name.trim();
    final d = await _database;
    final existing = await d.query(
      'practitioners',
      where: 'name = ? COLLATE NOCASE',
      whereArgs: [n],
      limit: 1,
    );
    if (existing.isNotEmpty) {
      return Practitioner(
        existing.first['id'] as int,
        existing.first['name'] as String,
      );
    }
    final id = await d.insert('practitioners', <String, Object?>{'name': n});
    return Practitioner(id, n);
  }

  // ---- Gyakorlatsorok ----

  /// A gyakorló korábbi gyakorlatmegnevezései, a legutóbb használtak elöl.
  Future<List<String>> recentTitles(int practitionerId) async {
    final d = await _database;
    final rows = await d.rawQuery(
      '''
      SELECT title, MAX(started_at) AS last
      FROM workouts WHERE practitioner_id = ?
      GROUP BY title ORDER BY last DESC LIMIT 12
    ''',
      [practitionerId],
    );
    return [for (final r in rows) r['title'] as String];
  }

  Future<int> createWorkout({
    required int practitionerId,
    required String title,
    required DateTime startedAt,
    required int targetSets,
    required int targetReps,
  }) async {
    final d = await _database;
    return d.insert('workouts', <String, Object?>{
      'practitioner_id': practitionerId,
      'title': title,
      'started_at': startedAt.millisecondsSinceEpoch,
      'target_sets': targetSets,
      'target_reps': targetReps,
    });
  }

  Future<List<WorkoutRow>> workouts({int? practitionerId}) async {
    final d = await _database;
    final where = practitionerId == null ? '' : 'WHERE w.practitioner_id = ?';
    final rows = await d.rawQuery('''
      SELECT w.id AS id, w.practitioner_id AS practitioner_id, p.name AS practitioner,
             w.title AS title, w.started_at AS started_at,
             w.target_sets AS target_sets, w.target_reps AS target_reps,
             (SELECT COUNT(*) FROM sets s WHERE s.workout_id = w.id) AS set_count,
             (SELECT COALESCE(SUM(s.reps), 0) FROM sets s WHERE s.workout_id = w.id) AS total_reps
      FROM workouts w
      JOIN practitioners p ON p.id = w.practitioner_id
      $where
      ORDER BY w.started_at DESC
    ''', practitionerId == null ? null : [practitionerId]);
    return [
      for (final r in rows)
        WorkoutRow(
          id: r['id'] as int,
          practitionerId: r['practitioner_id'] as int,
          practitioner: r['practitioner'] as String,
          title: r['title'] as String,
          startedAt: DateTime.fromMillisecondsSinceEpoch(
            r['started_at'] as int,
          ),
          targetSets: r['target_sets'] as int,
          targetReps: r['target_reps'] as int,
          setCount: r['set_count'] as int,
          totalReps: (r['total_reps'] as num).toInt(),
        ),
    ];
  }

  Future<void> deleteWorkout(int workoutId) async {
    final d = await _database;
    await d.transaction((txn) async {
      await txn.rawDelete(
        'DELETE FROM samples WHERE set_id IN (SELECT id FROM sets WHERE workout_id = ?)',
        [workoutId],
      );
      await txn.delete('sets', where: 'workout_id = ?', whereArgs: [workoutId]);
      await txn.delete('workouts', where: 'id = ?', whereArgs: [workoutId]);
    });
  }

  // ---- Sorozatok és görbék ----

  Future<int> insertSet({
    required int workoutId,
    required int setNo,
    required int reps,
    required Measurement meas,
    required Advice advice,
  }) async {
    final d = await _database;
    final m = advice.metrics;
    return d.transaction((txn) async {
      final id = await txn.insert('sets', <String, Object?>{
        'workout_id': workoutId,
        'set_no': setNo,
        'reps': reps,
        'load_start': meas.loadStart,
        'load_end_rel': meas.loadEndRel,
        'vagus_time': meas.vagusTime,
        'rest_time': meas.restTime,
        'pulse_min': meas.pulseMin,
        'pulse_max': meas.pulseMax,
        'advice_algorithm': kAlgorithmVersion,
        'advice_light': advice.light.name,
        'advice_rep_change_pct': advice.repChangePct,
        'hr0': m.hr0,
        'hr_peak': m.hrPeak,
        'delta_hr': m.deltaHr,
        'f60': m.f60,
        'tau': m.tau,
        't_rec': m.tRec,
      });
      final b = txn.batch();
      for (final s in meas.samples) {
        b.insert('samples', <String, Object?>{
          'set_id': id,
          't': s.t,
          'hr': s.hr,
        });
      }
      await b.commit(noResult: true);
      return id;
    });
  }

  Future<void> deleteSet(int setId) async {
    final d = await _database;
    await d.transaction((txn) async {
      await txn.delete('samples', where: 'set_id = ?', whereArgs: [setId]);
      await txn.delete('sets', where: 'id = ?', whereArgs: [setId]);
    });
  }

  double? _num(Object? v) => v == null ? null : (v as num).toDouble();

  /// Egy gyakorlatsor sorozatai a görbékkel együtt.
  Future<List<StoredSet>> setsOfWorkout(int workoutId) async {
    final d = await _database;
    final rows = await d.query(
      'sets',
      where: 'workout_id = ?',
      whereArgs: [workoutId],
      orderBy: 'set_no',
    );
    final out = <StoredSet>[];
    for (final r in rows) {
      final id = r['id'] as int;
      final sr = await d.query(
        'samples',
        columns: ['t', 'hr'],
        where: 'set_id = ?',
        whereArgs: [id],
        orderBy: 't',
      );
      final samples = [
        for (final s in sr)
          HrSample((s['t'] as num).toDouble(), (s['hr'] as num).toDouble()),
      ];
      final meas = Measurement(
        loadStart: (r['load_start'] as num).toDouble(),
        loadEndRel: (r['load_end_rel'] as num).toDouble(),
        samples: samples,
        vagusTime: _num(r['vagus_time']),
        restTime: _num(r['rest_time']),
        pulseMin: _num(r['pulse_min']),
        pulseMax: _num(r['pulse_max']),
        reps: r['reps'] as int,
        setNo: r['set_no'] as int,
      );
      out.add(
        StoredSet(
          id: id,
          setNo: r['set_no'] as int,
          reps: r['reps'] as int,
          meas: meas,
          oldLight: r['advice_light'] as String?,
          oldPct: _num(r['advice_rep_change_pct']),
          oldAlgo: r['advice_algorithm'] as String?,
        ),
      );
    }
    return out;
  }
}
