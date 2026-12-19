import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:file_picker/file_picker.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import 'ble_hr_source.dart';
import 'cycle_recorder.dart';
import 'hr_source.dart';
import 'measurement.dart';
import 'next_round_advisor.dart';
import 'saved_page.dart';
import 'sounds.dart';
import 'session_planner.dart';
import 'training_db.dart';
import 'ui_parts.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Asztali gépen az FFI alapú SQLite kell, Androidon a beépített.
  if (!kIsWeb && (Platform.isWindows || Platform.isLinux || Platform.isMacOS)) {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  }
  runApp(const ViewerApp());
}

class ViewerApp extends StatelessWidget {
  const ViewerApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'hrm_tester',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(useMaterial3: true, colorSchemeSeed: Colors.teal),
      home: const HomePage(),
    );
  }
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final TrainingDb _db = TrainingDb.instance;
  final SessionPlanner _plan = SessionPlanner(targetSets: 5, targetReps: 10);
  final CycleRecorder _rec = CycleRecorder();

  // Gyakorló és gyakorlat
  List<Practitioner> _practitioners = [];
  Practitioner? _practitioner;
  final TextEditingController _titleCtl = TextEditingController();
  List<String> _titleSuggestions = [];

  // A gyakorlatsor sorozatai: a mérés és az adatbázis azonosítója (null: nincs mentve)
  final List<Measurement> _setMeas = [];
  final List<int?> _setDbIds = [];
  int? _workoutId;

  // Pulzusforrás
  HrSource _source = FlutterBluePlusHrSource();
  bool _simulated = false;
  bool _autoSave = true;
  bool _sound = true;
  final Sounds _sounds = Sounds();
  bool _auto = false; // az automata gyakorlatsor fut
  int? _countdown; // a kezdő visszaszámlálás hátralévő másodperce
  Timer? _cdTimer;
  StreamSubscription<double>? _sub;
  bool _connected = false;
  bool _screenAwake = false;
  bool? _screenAwakeRequested;
  int _screenAwakeRequest = 0;
  bool _dbTransferBusy = false;
  String? _status;
  double? _liveBpm;

  Measurement? _meas;
  Advice? _advice;
  String? _error;
  String? _saveInfo;
  int _repsDone = 10; // az éppen elvégzett sorozat ismétlésszáma

  bool get _anyUnsaved => _setDbIds.any((e) => e == null);

  @override
  void initState() {
    super.initState();
    _loadPractitioners();
  }

  @override
  void dispose() {
    _sub?.cancel();
    _source.stop();
    _cdTimer?.cancel();
    _sounds.dispose();
    unawaited(WakelockPlus.disable());
    _titleCtl.dispose();
    super.dispose();
  }

  // ---- Gyakorlók és gyakorlatok ----

  Future<void> _loadPractitioners({int? select}) async {
    try {
      final list = await _db.practitioners();
      final wantId = select ?? _practitioner?.id;
      Practitioner? sel;
      for (final p in list) {
        if (p.id == wantId) sel = p;
      }
      sel ??= list.isEmpty ? null : list.first;
      if (!mounted) return;
      setState(() {
        _practitioners = list;
        _practitioner = sel;
      });
      await _loadTitles();
    } catch (e) {
      if (mounted) setState(() => _error = 'Adatbázis hiba: $e');
    }
  }

  Future<void> _loadTitles() async {
    final p = _practitioner;
    try {
      final t = p == null ? <String>[] : await _db.recentTitles(p.id);
      if (mounted) setState(() => _titleSuggestions = t);
    } catch (_) {}
  }

  Future<void> _newPractitioner() async {
    final ctl = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Új gyakorló'),
        content: TextField(
          controller: ctl,
          autofocus: true,
          decoration: const InputDecoration(labelText: 'Név'),
          onSubmitted: (v) => Navigator.of(ctx).pop(v),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Mégse'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(ctl.text),
            child: const Text('Mentés'),
          ),
        ],
      ),
    );
    if (name == null || name.trim().isEmpty) return;
    try {
      final p = await _db.addPractitioner(name);
      await _loadPractitioners(select: p.id);
    } catch (e) {
      if (mounted) setState(() => _error = 'Adatbázis hiba: $e');
    }
  }

  // ---- Pulzusforrás ----

  Future<void> _connect() async {
    setState(() => _status = 'Pulzusöv keresése és csatlakozás...');
    try {
      await _source.start();
      _sub = _source.bpm.listen(
        _onBpm,
        onError: (Object e) {
          if (mounted) setState(() => _status = 'Hiba: $e');
        },
      );
      if (!mounted) return;
      setState(() {
        _connected = true;
        _status = '${_source.name} csatlakoztatva';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _status = 'Nem sikerült csatlakozni: $e');
    }
  }

  Future<void> _disconnect() async {
    await _sub?.cancel();
    _sub = null;
    await _source.stop();
    if (!mounted) return;
    setState(() {
      _connected = false;
      _liveBpm = null;
      _status = 'Lecsatlakoztatva';
    });
    _syncScreenAwake();
  }

  void _onBpm(double hr) {
    if (!mounted) return;
    var finished = false;
    setState(() {
      _liveBpm = hr;
      finished = _rec.onSample(hr);
    });
    _syncScreenAwake();
    if (finished) _finishRecording();
  }

  bool get _shouldKeepScreenAwake =>
      _auto ||
      _rec.state == RecState.loading ||
      _rec.state == RecState.recovering;

  Future<void> _syncScreenAwake() async {
    final shouldBeAwake = _shouldKeepScreenAwake;
    if (shouldBeAwake == _screenAwake ||
        shouldBeAwake == _screenAwakeRequested) {
      return;
    }
    final request = ++_screenAwakeRequest;
    _screenAwakeRequested = shouldBeAwake;
    try {
      if (shouldBeAwake) {
        await WakelockPlus.enable();
      } else {
        await WakelockPlus.disable();
      }
      if (request == _screenAwakeRequest) {
        _screenAwake = shouldBeAwake;
        _screenAwakeRequested = null;
        if (mounted) setState(() {});
      }
    } catch (e) {
      if (request == _screenAwakeRequest) {
        _screenAwake = false;
        if (mounted) {
          setState(() => _status = 'Nem sikerült ébren tartani a kijelzőt: $e');
        }
      }
    }
  }

  void _startLoad() {
    if (_plan.finished) {
      setState(
        () => _error = 'A gyakorlatsor elkészült. Indíts új gyakorlatsort.',
      );
      return;
    }
    if (_meas != null && _anyUnsaved) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Van el nem mentett sorozat.')),
      );
    }
    final src = _source;
    if (src is SimulatedHrSource) src.loadStarted();
    setState(() {
      _rec.start();
      _error = null;
    });
    _syncScreenAwake();
  }

  void _markLoadEnd() {
    final src = _source;
    if (src is SimulatedHrSource && _rec.state == RecState.loading) {
      src.loadEnded();
    }
    setState(_rec.markLoadEnd);
  }

  void _manualFinish() {
    _rec.finish();
    _syncScreenAwake();
    _finishRecording();
  }

  void _cancel() {
    final src = _source;
    if (src is SimulatedHrSource) src.loadEnded();
    setState(() {
      _rec.cancel();
      _error = null;
    });
    _syncScreenAwake();
  }

  void _finishRecording() {
    final raw = _rec.build();
    if (raw == null) {
      setState(
        () => _error = 'A mérésből hiányzik a Terhelés VÉGE jelölés, vagy kevés a minta. A mérés nem került mentésre.',
      );
      return;
    }
    _addSet(raw).then((_) => _afterSet());
  }

  // ---- Automata gyakorlatsor és hangjelzések ----

  Future<void> _play(Cue cue) async {
    if (!_sound) return;
    final err = await _sounds.play(cue);
    if (err != null && mounted) {
      setState(() => _status = 'A hang nem játszható le: $err');
    }
  }

  Future<void> _testSound(Cue cue) async {
    final err = await _sounds.play(cue);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        duration: const Duration(seconds: 8),
        content: Text(
          err == null
              ? 'Lejátszás elindítva: ${cue.name}. Ha nem hallod, nézd a hangerőt és a kimeneti eszközt.'
              : 'A hang nem játszható le, rendszerhang szólt helyette. Hiba: $err',
        ),
      ),
    );
  }

  /// 5 s várakozás, indító hangjelzés, majd a sorozatok automatikusan követik egymást.
  void _startAuto() {
    if (_practitioner == null || _titleCtl.text.trim().isEmpty) {
      setState(
        () => _error = 'Az automata gyakorlatsorhoz válaszd ki a gyakorlót, és add meg a gyakorlat megnevezését.',
      );
      return;
    }
    if (_plan.finished) {
      setState(
        () => _error = 'A gyakorlatsor elkészült. Indíts új gyakorlatsort.',
      );
      return;
    }
    setState(() {
      _auto = true;
      _autoSave = true;
      _countdown = 5;
      _error = null;
    });
    _syncScreenAwake();
    _cdTimer?.cancel();
    _cdTimer = Timer.periodic(const Duration(seconds: 1), (t) {
      final left = (_countdown ?? 0) - 1;
      if (left > 0) {
        setState(() => _countdown = left);
        return;
      }
      t.cancel();
      setState(() => _countdown = null);
      _play(Cue.start);
      _startLoad();
    });
  }

  void _stopAuto() {
    _cdTimer?.cancel();
    final src = _source;
    if (src is SimulatedHrSource) src.loadEnded();
    setState(() {
      _auto = false;
      _countdown = null;
      _rec.cancel();
    });
    _syncScreenAwake();
  }

  /// Egy sorozat mentése után: következő sorozat vagy a gyakorlatsor vége.
  Future<void> _afterSet() async {
    if (!_auto || !mounted) return;
    if (_plan.finished) {
      setState(() {
        _auto = false;
        _status = 'A gyakorlatsor vége.';
      });
      _syncScreenAwake();
      await _play(Cue.end);
      return;
    }
    if (_plan.shouldStop) {
      setState(() {
        _auto = false;
        _status = 'Az automata leállt: két egymást követő piros sorozat.';
      });
      _syncScreenAwake();
      await _play(Cue.end);
      return;
    }
    await _play(Cue.next);
    if (_auto && mounted) _startLoad();
  }

  // ---- Sorozat felvétele (élő mérésből vagy beillesztésből) ----

  Future<void> _addSet(Measurement raw) async {
    final reps = _repsDone;
    final advice = const NextRoundAdvisor().advise(
      raw.samples,
      loadEndT: raw.loadEndRel,
    );
    final meas = raw.copyWith(
      reps: reps,
      setNo: _plan.sets.length + 1,
      savedAdvice: {
        'algorithm': kAlgorithmVersion,
        'light': advice.light.name,
        'repChangePct': advice.repChangePct,
      },
    );
    setState(() {
      _plan.sets.add(SetRecord(reps, advice));
      _setMeas.add(meas);
      _setDbIds.add(null);
      _meas = meas;
      _advice = advice;
      _error = null;
      _repsDone = _plan.nextReps;
    });
    if (_autoSave) await _saveUnsaved();
  }

  /// Az el nem mentett sorozatok mentése az adatbázisba. Az első mentésnél
  /// létrejön a gyakorlatsor is (gyakorló, megnevezés, dátum és időpont).
  Future<void> _saveUnsaved() async {
    final p = _practitioner;
    final title = _titleCtl.text.trim();
    if (p == null || title.isEmpty) {
      setState(
        () => _error = 'A mentéshez válaszd ki a gyakorlót, és add meg a gyakorlat megnevezését.',
      );
      return;
    }
    try {
      var wid = _workoutId;
      if (wid == null) {
        wid = await _db.createWorkout(
          practitionerId: p.id,
          title: title,
          startedAt: _setMeas.first.startTime,
          targetSets: _plan.targetSets,
          targetReps: _plan.targetReps,
        );
        _workoutId = wid;
      }
      var saved = 0;
      for (var i = 0; i < _setMeas.length; i++) {
        if (_setDbIds[i] != null) continue;
        _setDbIds[i] = await _db.insertSet(
          workoutId: wid,
          setNo: i + 1,
          reps: _plan.sets[i].reps,
          meas: _setMeas[i],
          advice: _plan.sets[i].advice,
        );
        saved++;
      }
      if (!mounted) return;
      setState(() {
        _error = null;
        _saveInfo = 'Adatbázisba mentve: ${p.name}, $title ($saved új sorozat)';
      });
      _loadTitles();
    } catch (e) {
      if (mounted) setState(() => _error = 'A mentés nem sikerült: $e');
    }
  }

  Future<void> _paste() async {
    if (_plan.finished) {
      setState(
        () => _error = 'A gyakorlatsor elkészült. Indíts új gyakorlatsort.',
      );
      return;
    }
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text;
    if (text == null || text.trim().isEmpty) {
      setState(() => _error = 'A vágólap üres.');
      return;
    }
    try {
      await _addSet(Measurement.parse(text));
    } catch (e) {
      if (mounted) setState(() => _error = 'Nem sikerült beolvasni: $e');
    }
  }

  Future<void> _undo() async {
    if (_plan.sets.isEmpty) return;
    final id = _setDbIds.last;
    if (id != null &&
        !await confirmDialog(
          context,
          'Az utolsó sorozat már az adatbázisban van. Onnan is törlöd?',
        )) {
      return;
    }
    try {
      if (id != null) await _db.deleteSet(id);
      final wid = _workoutId;
      if (_plan.sets.length == 1 && wid != null) {
        await _db.deleteWorkout(wid);
        _workoutId = null;
      }
    } catch (e) {
      if (mounted) setState(() => _error = 'A törlés nem sikerült: $e');
      return;
    }
    if (!mounted) return;
    setState(() {
      _repsDone = _plan.sets.removeLast().reps;
      _setMeas.removeLast();
      _setDbIds.removeLast();
      _meas = null;
      _advice = null;
      _error = null;
    });
  }

  Future<void> _reset() async {
    if (_anyUnsaved &&
        !await confirmDialog(
          context,
          'Van el nem mentett sorozat. Biztosan új gyakorlatsort kezdesz?',
        )) {
      return;
    }
    final src = _source;
    if (src is SimulatedHrSource) src.resetFatigue();
    if (!mounted) return;
    setState(() {
      _plan.sets.clear();
      _setMeas.clear();
      _setDbIds.clear();
      _workoutId = null;
      _meas = null;
      _advice = null;
      _error = null;
      _saveInfo = null;
      _repsDone = _plan.targetReps;
    });
  }

  Future<void> _copySession() async {
    final text = const JsonEncoder.withIndent('  ').convert(_plan.toJson());
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('A gyakorlatsor JSON-ja a vágólapra került.'),
      ),
    );
  }

  void _openSaved() {
    Navigator.of(context)
        .push(MaterialPageRoute(builder: (_) => const SavedPage()));
  }

  bool get _databaseTransferAllowed =>
      !_dbTransferBusy &&
      !_auto &&
      _rec.state != RecState.loading &&
      _rec.state != RecState.recovering;

  Future<void> _exportDatabaseBackup() async {
    if (!_databaseTransferAllowed) return;
    if (_anyUnsaved) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Exportálás előtt mentsd az el nem mentett sorozatokat.',
          ),
        ),
      );
      return;
    }

    setState(() => _dbTransferBusy = true);
    try {
      final bytes = await _db.exportBackup();
      final now = DateTime.now();
      String twoDigits(int value) => value.toString().padLeft(2, '0');
      final fileName =
          'hr_training_${now.year}${twoDigits(now.month)}${twoDigits(now.day)}_'
          '${twoDigits(now.hour)}${twoDigits(now.minute)}.db';
      final savedUri = await FilePicker.saveFile(
        dialogTitle: 'Adatbázis biztonsági mentése',
        fileName: fileName,
        bytes: bytes,
        type: FileType.custom,
        allowedExtensions: const ['db'],
      );
      if (!mounted || savedUri == null) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('A biztonsági mentés elkészült: $savedUri')),
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Az exportálás nem sikerült: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _dbTransferBusy = false);
    }
  }

  Future<void> _importDatabaseBackup() async {
    if (!_databaseTransferAllowed) return;
    try {
      final backup = await FilePicker.pickFile(
        type: FileType.custom,
        allowedExtensions: const ['db', 'sqlite'],
      );
      if (backup == null || !mounted) return;
      final confirmed = await confirmDialog(
        context,
        'A „${backup.name}” fájl teljesen lecseréli az ezen az eszközön lévő adatbázist. '
        'A még el nem mentett sorozatok is elvesznek. Folytatod?',
      );
      if (!confirmed || !mounted) return;

      setState(() => _dbTransferBusy = true);
      final bytes = await backup.readAsBytes();
      await _db.restoreBackup(bytes);
      if (!mounted) return;
      setState(() {
        _plan.sets.clear();
        _setMeas.clear();
        _setDbIds.clear();
        _workoutId = null;
        _meas = null;
        _advice = null;
        _error = null;
        _saveInfo = 'Az adatbázis visszatöltése sikerült.';
        _repsDone = _plan.targetReps;
        _practitioner = null;
        _titleCtl.clear();
      });
      await _loadPractitioners();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Az adatbázis visszatöltése sikerült.')),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('A visszatöltés nem sikerült: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _dbTransferBusy = false);
    }
  }

  Future<void> _showDatabaseLocation() async {
    try {
      final path = await _db.location();
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('Adatbázis helye'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SelectableText(path),
              if (Platform.isAndroid) ...[
                const SizedBox(height: 12),
                const Text(
                  'Az adatbázis az alkalmazás privát tárhelyén van; fájlkezelőből általában nem érhető el.',
                  style: TextStyle(fontSize: 12),
                ),
              ],
            ],
          ),
          actions: [
            TextButton(
              onPressed: () async {
                await Clipboard.setData(ClipboardData(text: path));
                if (!dialogContext.mounted) return;
                Navigator.of(dialogContext).pop();
                if (mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text('Az adatbázis útvonala másolva.'),
                    ),
                  );
                }
              },
              child: const Text('Másolás'),
            ),
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('Bezárás'),
            ),
          ],
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Nem sikerült lekérni az adatbázis helyét: $e')),
      );
    }
  }

  // ---- Billentyűk ----

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    // Szövegmezőben a Szóköz és a Ctrl+V a szövegbevitelé marad.
    final primary = FocusManager.instance.primaryFocus;
    final inText =
        primary?.context?.findAncestorWidgetOfExactType<EditableText>() != null;
    if (inText) return KeyEventResult.ignored;

    if (event.logicalKey == LogicalKeyboardKey.space) {
      _markLoadEnd();
      return KeyEventResult.handled;
    }
    final kb = HardwareKeyboard.instance;
    if (event.logicalKey == LogicalKeyboardKey.keyV &&
        (kb.isControlPressed || kb.isMetaPressed)) {
      _paste();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  // ---- Felület ----

  @override
  Widget build(BuildContext context) {
    final meas = _meas;
    final advice = _advice;

    return Focus(
      autofocus: true,
      onKeyEvent: _onKey,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('hrm_tester'),
          actions: [
            IconButton(
              tooltip: 'Fütty teszt',
              onPressed: () => _testSound(Cue.end),
              icon: const Icon(Icons.notifications_active_outlined),
            ),
          ],
        ),
        body: SafeArea(
          top: false,
          child: LayoutBuilder(
            builder: (context, constraints) {
              final horizontalPadding = constraints.maxWidth < 480
                  ? 12.0
                  : 20.0;
              return Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 1000),
                  child: ListView(
                    padding: EdgeInsets.fromLTRB(
                      horizontalPadding,
                      12,
                      horizontalPadding,
                      24,
                    ),
                    children: [
                      _setupPanel(),
                      const SizedBox(height: 12),
                      _targetRow(),
                      const SizedBox(height: 12),
                      _planStrip(),
                      const SizedBox(height: 8),
                      _summary(),
                      if (_plan.shouldStop) _stopBanner(),
                      const SizedBox(height: 12),
                      _livePanel(),
                      const SizedBox(height: 12),
                      _autoPanel(),
                      const SizedBox(height: 12),
                      _measurementControlsPanel(),
                      const SizedBox(height: 12),
                      _controls(),
                      if (_error != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 12),
                          child: Text(
                            _error!,
                            style: TextStyle(
                              color: Theme.of(context).colorScheme.error,
                            ),
                          ),
                        ),
                      if (_saveInfo != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 8),
                          child: Text(
                            _saveInfo!,
                            style: const TextStyle(
                              fontSize: 12,
                              color: Color(0xFF757575),
                            ),
                          ),
                        ),
                      if (advice != null) ...[
                        const SizedBox(height: 16),
                        AdviceCard(advice: advice, prefix: 'Utolsó sorozat: '),
                      ],
                      if (meas != null && advice != null) ...[
                        const SizedBox(height: 16),
                        CurveCard(
                          samples: meas.samples,
                          loadEnd: meas.loadEndRel,
                          vagusTime: meas.vagusTime ?? 60,
                          m: advice.metrics,
                          color: lightColor(advice.light),
                        ),
                        const SizedBox(height: 8),
                        MetricChips(meas: meas, m: advice.metrics),
                        const SizedBox(height: 12),
                        for (final r in advice.reasons) Text('\u2022 $r'),
                      ],
                    ],
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _setupPanel() {
    final locked = _workoutId != null;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: DropdownButtonFormField<int>(
                    isExpanded: true,
                    initialValue: _practitioner?.id,
                    hint: const Text('Válassz...'),
                    decoration: const InputDecoration(
                      labelText: 'Gyakorló',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                    items: [
                      for (final p in _practitioners)
                        DropdownMenuItem<int>(value: p.id, child: Text(p.name)),
                    ],
                    onChanged: locked
                        ? null
                        : (id) {
                            setState(() {
                              for (final p in _practitioners) {
                                if (p.id == id) _practitioner = p;
                              }
                            });
                            _loadTitles();
                          },
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.person_add),
                  tooltip: 'Új gyakorló',
                  onPressed: locked ? null : _newPractitioner,
                ),
              ],
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _titleCtl,
              enabled: !locked,
              decoration: const InputDecoration(
                labelText: 'A gyakorlat megnevezése (pl. 5x5 felhúzás 50kg)',
                border: OutlineInputBorder(),
              ),
            ),
            if (!locked && _titleSuggestions.isNotEmpty) ...[
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 4,
                children: [
                  for (final t in _titleSuggestions)
                    ActionChip(
                      label: Text(t),
                      onPressed: () => setState(() => _titleCtl.text = t),
                    ),
                ],
              ),
            ],
            if (locked)
              const Padding(
                padding: EdgeInsets.only(top: 8),
                child: Text(
                  'A gyakorlatsor már mentve van, a gyakorló és a megnevezés zárolva. Az Új gyakorlatsor gomb oldja fel.',
                  style: TextStyle(fontSize: 12),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _stepper(
    String label,
    int value,
    int min,
    int max,
    ValueChanged<int> onChanged,
  ) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(label),
        IconButton(
          icon: const Icon(Icons.remove_circle_outline),
          onPressed: value > min ? () => onChanged(value - 1) : null,
        ),
        Text(
          '$value',
          style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
        ),
        IconButton(
          icon: const Icon(Icons.add_circle_outline),
          onPressed: value < max ? () => onChanged(value + 1) : null,
        ),
      ],
    );
  }

  Widget _targetRow() {
    final locked = _workoutId != null;
    return Wrap(
      spacing: 8,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        _stepper(
          'Sorozat',
          _plan.targetSets,
          1,
          10,
          (v) => setState(() => _plan.targetSets = v),
        ),
        _stepper('Cél ismétlés', _plan.targetReps, 4, 30, (v) {
          setState(() {
            _plan.targetReps = v;
            if (_plan.sets.isEmpty) _repsDone = v;
          });
        }),
        if (locked && MediaQuery.sizeOf(context).width >= 600)
          const Text(
            '(a terv a mentéskor rögzült)',
            style: TextStyle(fontSize: 12),
          ),
      ],
    );
  }

  Widget _setBox(
    String text,
    Color color, {
    bool outlined = false,
    bool faded = false,
  }) {
    return Container(
      width: 60,
      height: 46,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: outlined || faded ? null : color,
        border: outlined
            ? Border.all(color: color, width: 2)
            : (faded ? Border.all(color: const Color(0xFFBDBDBD)) : null),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 18,
          fontWeight: FontWeight.bold,
          color: outlined
              ? color
              : (faded ? const Color(0xFF9E9E9E) : Colors.white),
        ),
      ),
    );
  }

  Widget _planStrip() {
    final boxes = <Widget>[];
    for (var i = 0; i < _plan.targetSets; i++) {
      if (i < _plan.sets.length) {
        final s = _plan.sets[i];
        boxes.add(_setBox('${s.reps}', lightColor(s.advice.light)));
      } else if (i == _plan.sets.length) {
        boxes.add(
          _setBox(
            '${_plan.nextReps}',
            Theme.of(context).colorScheme.primary,
            outlined: true,
          ),
        );
      } else {
        boxes.add(_setBox('${_plan.targetReps}', Colors.grey, faded: true));
      }
    }
    return Wrap(spacing: 8, runSpacing: 8, children: boxes);
  }

  Widget _summary() {
    final compact = MediaQuery.sizeOf(context).width < 600;
    if (_plan.sets.isEmpty) {
      return Text(
        compact
            ? '1. sorozat · ${_plan.targetReps} ismétlés'
            : '1. sorozat: ${_plan.targetReps} ismétlés. Csatlakoztasd a pulzusövet, indítsd a mérést a terheléssel, vagy illessz be egy mérést.',
      );
    }
    final next = _plan.finished
        ? 'A gyakorlatsor kész.'
        : 'Következő (${_plan.sets.length + 1}. sorozat): javasolt ${_plan.nextReps} ismétlés.';
    if (compact) return Text(next);
    return Text(
      '$next\n'
      'Eddig: ${_plan.pattern}  |  összesen ${_plan.totalReps} a tervezett ${_plan.plannedTotal}-ből\n'
      'Átlagos f60: ${fmt(_plan.meanF60 == null ? null : _plan.meanF60! * 100)}%, '
      'átlagos tau: ${fmt(_plan.meanTau)} s',
    );
  }

  Widget _stopBanner() {
    return Container(
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: const Color.fromRGBO(198, 40, 40, 0.10),
        borderRadius: BorderRadius.circular(8),
      ),
      child: const Text(
        'Két egymást követő piros sorozat: érdemes hosszabb pihenőt tartani, vagy befejezni a gyakorlatot.',
      ),
    );
  }

  Widget _controls() {
    return Wrap(
      spacing: 12,
      runSpacing: 8,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        _stepper(
          'Elvégzett ismétlés',
          _repsDone,
          1,
          40,
          (v) => setState(() => _repsDone = v),
        ),
        OutlinedButton.icon(
          onPressed: _paste,
          icon: const Icon(Icons.content_paste),
          label: const Text('Mérés beillesztése (Ctrl+V)'),
        ),
        OutlinedButton(
          onPressed: _plan.sets.isEmpty ? null : _undo,
          child: const Text('Utolsó sorozat törlése'),
        ),
        OutlinedButton(onPressed: _reset, child: const Text('Új gyakorlatsor')),
        OutlinedButton(
          onPressed: _plan.sets.isEmpty ? null : _copySession,
          child: const Text('Gyakorlatsor másolása'),
        ),
        FilledButton.tonalIcon(
          onPressed: _openSaved,
          icon: const Icon(Icons.folder_open),
          label: const Text('Mentett gyakorlatsorok'),
        ),
        OutlinedButton.icon(
          onPressed: _showDatabaseLocation,
          icon: const Icon(Icons.storage_outlined),
          label: const Text('Adatbázis helye'),
        ),
        FilledButton.tonalIcon(
          onPressed: _databaseTransferAllowed ? _exportDatabaseBackup : null,
          icon: const Icon(Icons.upload_file),
          label: const Text('Adatbázis mentése'),
        ),
        OutlinedButton.icon(
          onPressed: _databaseTransferAllowed ? _importDatabaseBackup : null,
          icon: const Icon(Icons.download),
          label: const Text('Adatbázis visszatöltése'),
        ),
      ],
    );
  }

  Widget _autoPanel() {
    final scheme = Theme.of(context).colorScheme;
    final setNo = _plan.sets.length + 1;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (_countdown != null)
              Row(
                children: [
                  Text(
                    '$_countdown',
                    style: TextStyle(
                      fontSize: 56,
                      fontWeight: FontWeight.bold,
                      color: scheme.primary,
                    ),
                  ),
                  const SizedBox(width: 16),
                  const Expanded(
                    child: Text(
                      'Készülj: a hangjelzésre indul az első sorozat.',
                    ),
                  ),
                ],
              )
            else if (_auto)
              Text(
                '$setNo. sorozat: $_repsDone ismétlés',
                style: TextStyle(
                  fontSize: 28,
                  fontWeight: FontWeight.bold,
                  color: scheme.primary,
                ),
              )
            else
              const Text(
                'Automata gyakorlatsor',
                style: TextStyle(fontWeight: FontWeight.bold),
              ),
            const SizedBox(height: 4),
            if (MediaQuery.sizeOf(context).width >= 600)
              const Text(
                '5 s várakozás és hangjelzés után indul az első sorozat. A terhelés végét a pulzus csúcsából '
                'észleli (a Szóköz felülírja), a pihenő a pulzus visszaállásáig tart, utána mentés, '
                'jelzőhang és a következő sorozat. Az utolsó után két füttyentés. '
                'Ha az elvégzett ismétlés eltér, a pihenő alatt állítsd át.',
                style: TextStyle(fontSize: 12),
              ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton.icon(
                  onPressed: (!_auto && _connected) ? _startAuto : null,
                  icon: const Icon(Icons.play_arrow),
                  label: const Text('Automata gyakorlatsor indítása'),
                ),
                OutlinedButton.icon(
                  onPressed: _auto ? _stopAuto : null,
                  icon: const Icon(Icons.stop),
                  label: const Text('Leállítás (a futó mérés elvész)'),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                const Text('Hangpróba:', style: TextStyle(fontSize: 12)),
                for (final c in Cue.values)
                  OutlinedButton(
                    onPressed: () => _testSound(c),
                    child: Text(
                      c == Cue.start
                          ? 'indító'
                          : (c == Cue.next ? 'csengő' : 'füttyök'),
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  CurveMetrics? _liveMetrics(List<HrSample> s) {
    if (s.length < 6) return null;
    try {
      return const NextRoundAdvisor().measure(s, loadEndT: _rec.loadEndRel);
    } catch (_) {
      return null;
    }
  }

  Widget _livePanel() {
    final compact = MediaQuery.sizeOf(context).width < 600;
    final st = _rec.state;
    String stateText;
    switch (st) {
      case RecState.idle:
        stateText = 'Nincs aktív mérés';
        break;
      case RecState.loading:
        stateText = 'Terhelés: ${_rec.elapsed.toStringAsFixed(0)} s';
        break;
      case RecState.recovering:
        stateText = compact
            ? 'Pihenő: ${_rec.sinceLoadEnd.toStringAsFixed(0)} s'
            : 'Pihenő${_rec.autoDetected ? " (a terhelés végét észleltem)" : ""}: ${_rec.sinceLoadEnd.toStringAsFixed(0)} s '
                  '(a vagus ablak ${_rec.vagusTime.toStringAsFixed(0)} s, utána a visszaállásig tart)';
        break;
      case RecState.done:
        stateText = 'A mérés kész';
        break;
    }

    final samples = _rec.relSamples;
    final m = _liveMetrics(samples);

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Text(
                  _liveBpm == null ? '--' : _liveBpm!.toStringAsFixed(0),
                  style: const TextStyle(
                    fontSize: 48,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const SizedBox(width: 6),
                const Padding(
                  padding: EdgeInsets.only(bottom: 10),
                  child: Text('bpm'),
                ),
                const SizedBox(width: 24),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.only(bottom: 10),
                    child: Text(stateText),
                  ),
                ),
              ],
            ),
            if (_screenAwake && MediaQuery.sizeOf(context).width >= 600)
              const Padding(
                padding: EdgeInsets.only(bottom: 6),
                child: Row(
                  children: [
                    Icon(Icons.screen_lock_portrait, size: 16),
                    SizedBox(width: 4),
                    Text(
                      'A kijelző ébren marad a mérés alatt',
                      style: TextStyle(fontSize: 12),
                    ),
                  ],
                ),
              ),
            if (_status != null)
              Text(_status!, style: const TextStyle(fontSize: 12)),
            if (m != null) ...[
              const SizedBox(height: 8),
              CurveCard(
                samples: samples,
                loadEnd: _rec.loadEndRel ?? double.infinity,
                vagusTime: _rec.vagusTime,
                m: m,
                color: Theme.of(context).colorScheme.primary,
                height: 260,
              ),
            ] else if (MediaQuery.sizeOf(context).width >= 600) ...[
              const SizedBox(height: 8),
              Container(
                height: 170,
                width: double.infinity,
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.surfaceContainerHighest
                      .withValues(alpha: 0.35),
                  borderRadius: BorderRadius.circular(12),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _measurementControlsPanel() {
    final st = _rec.state;
    final canStart = _connected && (st == RecState.idle || st == RecState.done);
    final canEnd = st == RecState.loading || st == RecState.recovering;
    final unsaved = _setMeas.isNotEmpty && _anyUnsaved;

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'Mérés és kapcsolat',
              style: TextStyle(fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 4),
            Wrap(
              spacing: 16,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Text('Automatikus mentés'),
                    Switch(
                      value: _autoSave,
                      onChanged: (v) => setState(() => _autoSave = v),
                    ),
                  ],
                ),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Text('Hangjelzések'),
                    Switch(
                      value: _sound,
                      onChanged: (v) => setState(() => _sound = v),
                    ),
                  ],
                ),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Text('Szimulált pulzusöv'),
                    Switch(
                      value: _simulated,
                      onChanged: _connected
                          ? null
                          : (v) => setState(() {
                              _simulated = v;
                              _source = v
                                  ? SimulatedHrSource()
                                  : FlutterBluePlusHrSource();
                            }),
                    ),
                  ],
                ),
              ],
            ),
            const SizedBox(height: 4),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                if (!_connected)
                  FilledButton.icon(
                    onPressed: _connect,
                    icon: const Icon(Icons.bluetooth),
                    label: const Text('Pulzusöv csatlakoztatása'),
                  )
                else
                  OutlinedButton(
                    onPressed: canEnd ? null : _disconnect,
                    child: const Text('Lecsatlakozás'),
                  ),
                FilledButton(
                  onPressed: canStart ? _startLoad : null,
                  child: const Text('Terhelés indul'),
                ),
                FilledButton(
                  onPressed: canEnd ? _markLoadEnd : null,
                  child: const Text('Terhelés VÉGE (Szóköz)'),
                ),
                OutlinedButton(
                  onPressed: st == RecState.recovering ? _manualFinish : null,
                  child: const Text('Mérés vége'),
                ),
                OutlinedButton(
                  onPressed: canEnd ? _cancel : null,
                  child: const Text('Megszakítás'),
                ),
                FilledButton.icon(
                  onPressed: unsaved ? _saveUnsaved : null,
                  icon: Icon(
                    unsaved || _setMeas.isEmpty ? Icons.save : Icons.check,
                  ),
                  label: Text(
                    unsaved || _setMeas.isEmpty
                        ? 'Mentés az adatbázisba'
                        : 'Elmentve',
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
