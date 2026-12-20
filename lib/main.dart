import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:material_ui/material_ui.dart';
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
  int _mobileTab = 0;
  bool _mobileSettings = false;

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
    if (_useMobileLayout(context)) return _buildMobile(context);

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

  // ---- Mobil felület ----
  // A lapváltás csak a widgeteket cseréli; a mérés, BLE és időzítők
  // továbbra is ugyanebben a HomePageState-ben futnak.
  bool _useMobileLayout(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final phone = !kIsWeb && (Platform.isAndroid || Platform.isIOS);
    return size.width < 600 || (phone && size.shortestSide < 600);
  }

  void _selectMobileTab(int index) {
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      _mobileTab = index;
      _mobileSettings = false;
    });
  }

  Widget _buildMobile(BuildContext context) {
    const titles = ['Előkészítés', 'Mérés', 'Eredmény', 'Mentett'];
    return Focus(
      autofocus: true,
      onKeyEvent: _onKey,
      child: Scaffold(
        appBar: AppBar(
          title: Text(_mobileSettings ? 'Beállítások' : titles[_mobileTab]),
          actions: [
            if (_connected)
              const Padding(
                padding: EdgeInsets.symmetric(horizontal: 8),
                child: Tooltip(
                  message: 'Pulzusforrás csatlakoztatva',
                  child: Icon(Icons.bluetooth_connected),
                ),
              ),
            IconButton(
              tooltip: _mobileSettings ? 'Beállítások bezárása' : 'Beállítások',
              icon: Icon(_mobileSettings ? Icons.close : Icons.settings_outlined),
              onPressed: () {
                FocusManager.instance.primaryFocus?.unfocus();
                setState(() => _mobileSettings = !_mobileSettings);
              },
            ),
          ],
        ),
        body: SafeArea(
          top: false,
          bottom: false,
          child: _mobileSettings
              ? _mobileSettingsPage()
              : _mobilePage(),
        ),
        bottomNavigationBar: NavigationBar(
          height: 64,
          selectedIndex: _mobileTab,
          onDestinationSelected: _selectMobileTab,
          destinations: const [
            NavigationDestination(icon: Icon(Icons.tune), label: 'Előkészítés'),
            NavigationDestination(icon: Icon(Icons.favorite_border), label: 'Mérés'),
            NavigationDestination(icon: Icon(Icons.insights), label: 'Eredmény'),
            NavigationDestination(icon: Icon(Icons.folder_open), label: 'Mentett'),
          ],
        ),
      ),
    );
  }

  Widget _mobilePage() {
    switch (_mobileTab) {
      case 0:
        return _mobilePreparation();
      case 1:
        return _mobileMeasurement();
      case 2:
        return _mobileResults();
      default:
        return _mobileSaved();
    }
  }

  Widget _mobileList(String key, List<Widget> children) {
    return ListView(
      key: PageStorageKey<String>(key),
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 16),
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      children: [
        for (var i = 0; i < children.length; i++) ...[
          if (i > 0) const SizedBox(height: 8),
          children[i],
        ],
      ],
    );
  }

  Widget _mobileButton({
    required String label,
    required IconData icon,
    required VoidCallback? onPressed,
    bool primary = false,
  }) {
    const style = ButtonStyle(
      minimumSize: WidgetStatePropertyAll(Size(0, 48)),
      padding: WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 12, vertical: 8)),
    );
    return SizedBox(
      width: double.infinity,
      child: primary
          ? FilledButton.icon(
              style: style,
              onPressed: onPressed,
              icon: Icon(icon),
              label: Text(label, textAlign: TextAlign.center),
            )
          : OutlinedButton.icon(
              style: style,
              onPressed: onPressed,
              icon: Icon(icon),
              label: Text(label, textAlign: TextAlign.center),
            ),
    );
  }

  List<Widget> _mobileMessages({bool includeStatus = false}) {
    return [
      if (_error != null)
        Text(_error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
      if (includeStatus && _status != null)
        Text(_status!, style: const TextStyle(fontSize: 12)),
      if (_saveInfo != null)
        Text(_saveInfo!, style: const TextStyle(fontSize: 12)),
    ];
  }

  Widget _mobileConnection() {
    final busy = _shouldKeepScreenAwake;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(_connected ? Icons.bluetooth_connected : Icons.bluetooth),
                const SizedBox(width: 8),
                Expanded(child: Text(
                  _connected
                      ? (_simulated ? 'Szimulált pulzusforrás csatlakoztatva' : 'Pulzusöv csatlakoztatva')
                      : 'Pulzusforrás nincs csatlakoztatva',
                )),
              ],
            ),
            const SizedBox(height: 8),
            _mobileButton(
              label: _connected ? 'Lecsatlakozás' : 'Pulzusöv csatlakoztatása',
              icon: _connected ? Icons.bluetooth_disabled : Icons.bluetooth,
              onPressed: busy ? null : (_connected ? _disconnect : _connect),
              primary: !_connected,
            ),
          ],
        ),
      ),
    );
  }

  Widget _mobilePreparation() {
    final busy = _shouldKeepScreenAwake;
    return _mobileList('preparation', [
      _setupPanel(compact: true, extraLocked: busy),
      Card(
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Gyakorlatsor terve', style: Theme.of(context).textTheme.titleMedium),
              CompactStepper(
                label: 'Sorozat', value: _plan.targetSets, min: 1, max: 10,
                onChanged: busy ? null : (v) => setState(() => _plan.targetSets = v),
              ),
              CompactStepper(
                label: 'Cél ismétlés', value: _plan.targetReps, min: 4, max: 30,
                onChanged: busy ? null : (v) => setState(() {
                  _plan.targetReps = v;
                  if (_plan.sets.isEmpty) _repsDone = v;
                }),
              ),
              if (_workoutId != null)
                const Text('A terv a mentéskor rögzült.', style: TextStyle(fontSize: 12)),
              const SizedBox(height: 8),
              _planStrip(compact: true),
              const SizedBox(height: 8),
              _summary(),
            ],
          ),
        ),
      ),
      _mobileConnection(),
      ..._mobileMessages(includeStatus: true),
      _mobileButton(
        label: 'Tovább a méréshez',
        icon: Icons.arrow_forward,
        primary: true,
        onPressed: () => _selectMobileTab(1),
      ),
      _mobileButton(
        label: 'Új gyakorlatsor',
        icon: Icons.restart_alt,
        onPressed: busy ? null : _reset,
      ),
    ]);
  }

  Widget _mobileMeasurement() {
    return LayoutBuilder(
      builder: (context, constraints) {
        final sideBySide = constraints.maxWidth >= 560;
        final double graphHeight = sideBySide
            ? (constraints.maxHeight - 80).clamp(140.0, 260.0).toDouble()
            : (constraints.maxHeight * 0.39).clamp(160.0, 260.0).toDouble();
        final details = _mobileList('measurement', [
          if (_countdown != null)
            Card(
              color: Theme.of(context).colorScheme.primaryContainer,
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Row(
                  children: [
                    Text('$_countdown', style: Theme.of(context).textTheme.displaySmall),
                    const SizedBox(width: 12),
                    const Expanded(child: Text('Készülj: a hangjelzésre indul az első sorozat.')),
                  ],
                ),
              ),
            )
          else if (_auto)
            Text(
              '${_plan.sets.length + 1}. sorozat · $_repsDone ismétlés',
              style: Theme.of(context).textTheme.titleLarge,
            ),
          _livePanel(mobile: true, graphHeight: graphHeight),
          _planStrip(compact: true),
          _summary(),
          if (_plan.shouldStop) _stopBanner(),
          ..._mobileMessages(),
          if (_advice != null)
            AdviceCard(advice: _advice!, prefix: 'Utolsó sorozat: '),
        ]);
        final controls = _mobileMeasurementActions();
        if (sideBySide) {
          return Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(child: details),
              const VerticalDivider(width: 1),
              SizedBox(
                width: (constraints.maxWidth * 0.40).clamp(230.0, 340.0).toDouble(),
                child: controls,
              ),
            ],
          );
        }
        // A fő gomb mindig a grafikon görgethető területe alatt marad.
        return Column(
          children: [
            Expanded(child: details),
            const Divider(height: 1),
            ConstrainedBox(
              constraints: BoxConstraints(maxHeight: constraints.maxHeight * 0.53),
              child: controls,
            ),
          ],
        );
      },
    );
  }

  Widget _mobileMeasurementActions() {
    final st = _rec.state;
    final active = st == RecState.loading || st == RecState.recovering;
    final canStart = _connected && !_auto && !active;
    final unsaved = _setMeas.isNotEmpty && _anyUnsaved;
    final buttons = <Widget>[
      if (_countdown != null)
        _mobileButton(
          label: 'Automata leállítása ($_countdown s)',
          icon: Icons.stop,
          onPressed: _stopAuto,
          primary: true,
        )
      else if (st == RecState.loading)
        _mobileButton(
          label: 'Terhelés VÉGE',
          icon: Icons.flag,
          onPressed: _markLoadEnd,
          primary: true,
        )
      else if (st == RecState.recovering)
        _mobileButton(
          label: 'Mérés kézi befejezése',
          icon: Icons.check_circle_outline,
          onPressed: _manualFinish,
          primary: true,
        )
      else if (!_connected)
        _mobileButton(
          label: 'Pulzusöv csatlakoztatása',
          icon: Icons.bluetooth,
          onPressed: _auto ? null : _connect,
          primary: true,
        )
      else
        _mobileButton(
          label: 'Automata gyakorlatsor indítása',
          icon: Icons.play_arrow,
          onPressed: canStart ? _startAuto : null,
          primary: true,
        ),
      if (_auto && _countdown == null)
        _mobileButton(
          label: 'Leállítás (a futó mérés elvész)',
          icon: Icons.stop,
          onPressed: _stopAuto,
        ),
      if (active && !_auto)
        _mobileButton(
          label: 'Megszakítás',
          icon: Icons.close,
          onPressed: _cancel,
        ),
      CompactStepper(
        label: 'Elvégzett ismétlés',
        value: _repsDone, min: 1, max: 40,
        onChanged: (v) => setState(() => _repsDone = v),
      ),
      if (st == RecState.recovering)
        _mobileButton(
          label: 'Terhelés VÉGE jelölése',
          icon: Icons.flag_outlined,
          onPressed: _markLoadEnd,
        ),
      if (canStart)
        _mobileButton(
          label: 'Terhelés indul (kézi mérés)',
          icon: Icons.play_arrow,
          onPressed: _startLoad,
        ),
      if (!active && !_auto && unsaved)
        _mobileButton(
          label: 'Mentés az adatbázisba',
          icon: Icons.save_outlined,
          onPressed: _saveUnsaved,
        ),
      if (!active && !_auto && _plan.finished)
        _mobileButton(
          label: 'Új gyakorlatsor',
          icon: Icons.restart_alt,
          onPressed: _reset,
        ),
    ];
    return Material(
      color: Theme.of(context).colorScheme.surface,
      child: LayoutBuilder(
        builder: (context, constraints) {
          // A fő művelet a másodlagos gomboktól függetlenül látható.
          // Extrém alacsony ablaknál az egész panel görgethető.
          if (constraints.maxHeight < 120) {
            return SingleChildScrollView(
              padding: const EdgeInsets.all(8),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var i = 0; i < buttons.length; i++) ...[
                    if (i > 0) const SizedBox(height: 6),
                    buttons[i],
                  ],
                ],
              ),
            );
          }
          return Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                buttons.first,
                const SizedBox(height: 6),
                Flexible(
                  child: SingleChildScrollView(
                    key: ValueKey<String>('actions-${st.name}-${_countdown != null}-$_auto-$_connected'),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        for (var i = 1; i < buttons.length; i++) ...[
                          if (i > 1) const SizedBox(height: 6),
                          buttons[i],
                        ],
                      ],
                    ),
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  Widget _mobileResults() {
    final meas = _meas;
    final advice = _advice;
    final busy = _shouldKeepScreenAwake;
    return _mobileList('results', [
      _planStrip(compact: true),
      _summary(showDetails: true),
      if (_plan.shouldStop) _stopBanner(),
      if (advice == null)
        const Card(
          child: Padding(
            padding: EdgeInsets.all(16),
            child: Text('Nincs még megjeleníthető sorozateredmény.'),
          ),
        ),
      if (advice != null)
        AdviceCard(advice: advice, prefix: 'Utolsó sorozat: '),
      if (meas != null && advice != null) ...[
        CurveCard(
          samples: meas.samples,
          loadEnd: meas.loadEndRel,
          vagusTime: meas.vagusTime ?? 60,
          m: advice.metrics,
          color: lightColor(advice.light),
          height: 250,
          compact: true,
        ),
        MetricChips(meas: meas, m: advice.metrics),
        for (final r in advice.reasons) Text('• $r'),
      ],
      ..._mobileMessages(),
      _mobileButton(
        label: _anyUnsaved || _setMeas.isEmpty ? 'Mentés az adatbázisba' : 'Elmentve',
        icon: _anyUnsaved || _setMeas.isEmpty ? Icons.save : Icons.check,
        onPressed: !busy && _setMeas.isNotEmpty && _anyUnsaved ? _saveUnsaved : null,
        primary: _anyUnsaved,
      ),
      _mobileButton(
        label: 'Mérés beillesztése',
        icon: Icons.content_paste,
        onPressed: busy ? null : _paste,
      ),
      _mobileButton(
        label: 'Utolsó sorozat törlése',
        icon: Icons.undo,
        onPressed: busy || _plan.sets.isEmpty ? null : _undo,
      ),
      _mobileButton(
        label: 'Gyakorlatsor másolása',
        icon: Icons.copy,
        onPressed: _plan.sets.isEmpty ? null : _copySession,
      ),
      _mobileButton(
        label: 'Új gyakorlatsor',
        icon: Icons.restart_alt,
        onPressed: busy ? null : () async {
          await _reset();
          if (mounted && _plan.sets.isEmpty) _selectMobileTab(0);
        },
      ),
    ]);
  }

  Widget _mobileSaved() {
    return _mobileList('saved', [
      _mobileButton(
        label: 'Mentett gyakorlatsorok megnyitása',
        icon: Icons.folder_open,
        onPressed: _shouldKeepScreenAwake ? null : _openSaved,
        primary: true,
      ),
      Text('Adatbázis', style: Theme.of(context).textTheme.titleMedium),
      _mobileButton(
        label: 'Adatbázis helye',
        icon: Icons.storage_outlined,
        onPressed: _showDatabaseLocation,
      ),
      _mobileButton(
        label: 'Adatbázis mentése',
        icon: Icons.upload_file,
        onPressed: _databaseTransferAllowed ? _exportDatabaseBackup : null,
      ),
      _mobileButton(
        label: 'Adatbázis visszatöltése',
        icon: Icons.download,
        onPressed: _databaseTransferAllowed ? _importDatabaseBackup : null,
      ),
      if (_dbTransferBusy) const LinearProgressIndicator(),
      ..._mobileMessages(),
    ]);
  }

  Widget _mobileSettingsPage() {
    return _mobileList('settings', [
      Card(
        child: Column(
          children: [
            SwitchListTile(
              title: const Text('Automatikus mentés'),
              value: _autoSave,
              onChanged: _auto ? null : (v) => setState(() => _autoSave = v),
            ),
            SwitchListTile(
              title: const Text('Hangjelzések'),
              value: _sound,
              onChanged: (v) => setState(() => _sound = v),
            ),
            SwitchListTile(
              title: const Text('Szimulált pulzusöv'),
              value: _simulated,
              onChanged: _connected || _shouldKeepScreenAwake
                  ? null
                  : (v) => setState(() {
                      _simulated = v;
                      _source = v ? SimulatedHrSource() : FlutterBluePlusHrSource();
                    }),
            ),
          ],
        ),
      ),
      _mobileConnection(),
      Text('Hangpróba', style: Theme.of(context).textTheme.titleMedium),
      for (final c in Cue.values)
        _mobileButton(
          label: c == Cue.start ? 'Indító' : (c == Cue.next ? 'Csengő' : 'Füttyök'),
          icon: Icons.volume_up_outlined,
          onPressed: () => _testSound(c),
        ),
      ..._mobileMessages(includeStatus: true),
    ]);
  }

  Widget _setupPanel({bool compact = false, bool extraLocked = false}) {
    final locked = _workoutId != null || extraLocked;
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
                    key: compact ? ValueKey<int?>(_practitioner?.id) : null,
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
              decoration: InputDecoration(
                labelText: compact ? 'Gyakorlat megnevezése' : 'A gyakorlat megnevezése (pl. 5x5 felhúzás 50kg)',
                border: const OutlineInputBorder(),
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
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  extraLocked
                      ? 'A futó mérés alatt a gyakorló és a megnevezés nem módosítható.'
                      : 'A gyakorlatsor már mentve van, a gyakorló és a megnevezés zárolva. Az Új gyakorlatsor gomb oldja fel.',
                  style: const TextStyle(fontSize: 12),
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
    bool compact = false,
  }) {
    return Container(
      width: compact ? 48 : 60,
      height: compact ? 40 : 46,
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

  Widget _planStrip({bool compact = false}) {
    final boxes = <Widget>[];
    for (var i = 0; i < _plan.targetSets; i++) {
      if (i < _plan.sets.length) {
        final s = _plan.sets[i];
        boxes.add(_setBox('${s.reps}', lightColor(s.advice.light), compact: compact));
      } else if (i == _plan.sets.length) {
        boxes.add(
          _setBox(
            '${_plan.nextReps}',
            Theme.of(context).colorScheme.primary,
            outlined: true,
            compact: compact,
          ),
        );
      } else {
        boxes.add(_setBox('${_plan.targetReps}', Colors.grey, faded: true, compact: compact));
      }
    }
    return Wrap(spacing: compact ? 6 : 8, runSpacing: compact ? 6 : 8, children: boxes);
  }

  Widget _summary({bool showDetails = false}) {
    final compact = !showDetails && _useMobileLayout(context);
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

  Widget _livePanel({bool mobile = false, double graphHeight = 260}) {
    final compact = mobile || MediaQuery.sizeOf(context).width < 600;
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
        padding: EdgeInsets.all(mobile ? 8 : 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Text(
                  _liveBpm == null ? '--' : _liveBpm!.toStringAsFixed(0),
                  style: TextStyle(
                    fontSize: mobile ? 44 : 48,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const SizedBox(width: 6),
                const Padding(
                  padding: EdgeInsets.only(bottom: 10),
                  child: Text('bpm'),
                ),
                SizedBox(width: mobile ? 12 : 24),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.only(bottom: 10),
                    child: Text(stateText),
                  ),
                ),
              ],
            ),
            if (_screenAwake && !mobile && MediaQuery.sizeOf(context).width >= 600)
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
                height: graphHeight,
                compact: mobile,
              ),
            ] else if (!mobile && MediaQuery.sizeOf(context).width >= 600) ...[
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
