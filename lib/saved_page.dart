import 'package:material_ui/material_ui.dart';

import 'measurement.dart';
import 'next_round_advisor.dart';
import 'training_db.dart';
import 'ui_parts.dart';

class _SetView {
  final StoredSet set;
  final Advice? now; // az aktuális algoritmus értékelése
  final Light? oldLight; // a mentéskori értékelés
  const _SetView(this.set, this.now, this.oldLight);

  bool get changed {
    final n = now;
    if (n == null || oldLight == null) return false;
    final op = set.oldPct;
    return n.light != oldLight || (op != null && n.repChangePct != op);
  }
}

class _WorkoutView {
  final WorkoutRow workout;
  final List<_SetView> sets;
  const _WorkoutView(this.workout, this.sets);
  bool get changed => sets.any((s) => s.changed);
}

/// A mentett gyakorlatsorok az adatbázisból. Minden sorozat újraértékelődik
/// az aktuális algoritmussal, a mentéskori értékeléssel egymás mellett.
class SavedPage extends StatefulWidget {
  const SavedPage({super.key});

  @override
  State<SavedPage> createState() => _SavedPageState();
}

class _SavedPageState extends State<SavedPage> {
  final TrainingDb _db = TrainingDb.instance;
  List<Practitioner> _practitioners = [];
  int? _filter; // null: mindenki
  List<_WorkoutView>? _items;
  String? _path;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Light? _lightFrom(String? name) {
    for (final l in Light.values) {
      if (l.name == name) return l;
    }
    return null;
  }

  _SetView _evaluate(StoredSet s) {
    Advice? now;
    try {
      now = const NextRoundAdvisor().advise(s.meas.samples, loadEndT: s.meas.loadEndRel);
    } catch (_) {
      now = null;
    }
    return _SetView(s, now, _lightFrom(s.oldLight));
  }

  Future<void> _load() async {
    try {
      final ps = await _db.practitioners();
      final ws = await _db.workouts(practitionerId: _filter);
      final views = <_WorkoutView>[];
      for (final w in ws) {
        final sets = await _db.setsOfWorkout(w.id);
        views.add(_WorkoutView(w, [for (final s in sets) _evaluate(s)]));
      }
      final path = await _db.location();
      if (!mounted) return;
      setState(() {
        _practitioners = ps;
        _items = views;
        _path = path;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = '$e');
    }
  }

  Future<void> _deleteWorkout(WorkoutRow w) async {
    final ok = await confirmDialog(
        context, 'Törlöd ezt a gyakorlatsort az összes sorozatával és görbéjével?\n${w.title}');
    if (!ok) return;
    try {
      await _db.deleteWorkout(w.id);
      await _load();
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    }
  }

  String _date(DateTime d) {
    String p(int v) => v.toString().padLeft(2, '0');
    return '${d.year}.${p(d.month)}.${p(d.day)} ${p(d.hour)}:${p(d.minute)}';
  }

  String _pct(double? v) => v == null ? '-' : '${v > 0 ? "+" : ""}${v.toStringAsFixed(0)}%';

  Widget _dot(Color c) => Container(
        width: 16,
        height: 16,
        decoration: BoxDecoration(color: c, shape: BoxShape.circle),
      );

  Widget _setTile(_SetView v) {
    final s = v.set;
    final n = v.now;
    final sub = 'régi: ${_pct(s.oldPct)}'
        '${s.oldAlgo != null ? " (alg. ${s.oldAlgo})" : ""}'
        '   új: ${n == null ? "nem értékelhető" : _pct(n.repChangePct)}';
    return ListTile(
      dense: true,
      leading: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _dot(v.oldLight == null ? const Color(0xFFBDBDBD) : lightColor(v.oldLight!)),
          const SizedBox(width: 6),
          _dot(n == null ? const Color(0xFFBDBDBD) : lightColor(n.light)),
        ],
      ),
      title: Text('${s.setNo}. sorozat, ${s.reps} ismétlés'),
      subtitle: Text(sub),
      trailing: v.changed ? const Icon(Icons.change_circle, color: Color(0xFFEF6C00)) : null,
      onTap: n == null
          ? null
          : () => Navigator.of(context).push(MaterialPageRoute(
                builder: (_) => MeasurementDetailPage(meas: s.meas, advice: n),
              )),
    );
  }

  @override
  Widget build(BuildContext context) {
    final items = _items;
    var setCount = 0;
    var changedCount = 0;
    if (items != null) {
      for (final w in items) {
        setCount += w.sets.length;
        changedCount += w.sets.where((s) => s.changed).length;
      }
    }

    return Scaffold(
      appBar: AppBar(
        title: const Text('Mentett gyakorlatsorok'),
        actions: [
          IconButton(icon: const Icon(Icons.refresh), tooltip: 'Újratöltés', onPressed: _load),
        ],
      ),
      body: _error != null
          ? Padding(padding: const EdgeInsets.all(16), child: Text('Hiba: $_error'))
          : items == null
              ? const Center(child: CircularProgressIndicator())
              : Column(
                  children: [
                    Padding(
                      padding: const EdgeInsets.all(12),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              const Text('Gyakorló: '),
                              DropdownButton<int?>(
                                value: _filter,
                                items: [
                                  const DropdownMenuItem<int?>(value: null, child: Text('Mindenki')),
                                  for (final p in _practitioners)
                                    DropdownMenuItem<int?>(value: p.id, child: Text(p.name)),
                                ],
                                onChanged: (v) {
                                  setState(() => _filter = v);
                                  _load();
                                },
                              ),
                            ],
                          ),
                          Text('${items.length} gyakorlatsor, $setCount sorozat, ebből $changedCount értékelése eltér a mentéskori értéktől.'),
                          const SizedBox(height: 4),
                          const Text('Bal pont: mentéskori értékelés. Jobb pont: az aktuális algoritmus.',
                              style: TextStyle(fontSize: 12)),
                          if (_path != null)
                            SelectableText('Adatbázis: $_path', style: const TextStyle(fontSize: 12)),
                        ],
                      ),
                    ),
                    const Divider(height: 1),
                    Expanded(
                      child: ListView.builder(
                        itemCount: items.length,
                        itemBuilder: (context, i) {
                          final v = items[i];
                          final w = v.workout;
                          return ExpansionTile(
                            leading: v.changed
                                ? const Icon(Icons.change_circle, color: Color(0xFFEF6C00))
                                : const Icon(Icons.fitness_center),
                            title: Text('${_date(w.startedAt)}  ${w.practitioner}'),
                            subtitle: Text(
                                '${w.title}\n${w.setCount} sorozat, ${w.totalReps} ismétlés (terv ${w.targetSets}x${w.targetReps})'),
                            children: [
                              for (final s in v.sets) _setTile(s),
                              Align(
                                alignment: Alignment.centerRight,
                                child: TextButton.icon(
                                  onPressed: () => _deleteWorkout(w),
                                  icon: const Icon(Icons.delete_outline),
                                  label: const Text('Gyakorlatsor törlése'),
                                ),
                              ),
                            ],
                          );
                        },
                      ),
                    ),
                  ],
                ),
    );
  }
}

class MeasurementDetailPage extends StatelessWidget {
  final Measurement meas;
  final Advice advice;
  const MeasurementDetailPage({super.key, required this.meas, required this.advice});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Sorozat részletei')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          AdviceCard(advice: advice, prefix: 'Aktuális algoritmus: '),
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
      ),
    );
  }
}
