import 'package:material_ui/material_ui.dart';

import 'curve_painter.dart';
import 'measurement.dart';
import 'next_round_advisor.dart';

Color lightColor(Light l) {
  switch (l) {
    case Light.green:
      return const Color(0xFF2E7D32);
    case Light.yellow:
      return const Color(0xFFF9A825);
    case Light.red:
      return const Color(0xFFC62828);
  }
}

String fmt(double? v, [int d = 0]) => v == null ? '-' : v.toStringAsFixed(d);

class AdviceCard extends StatelessWidget {
  final Advice advice;
  final String prefix;
  const AdviceCard({super.key, required this.advice, this.prefix = ''});

  @override
  Widget build(BuildContext context) {
    final c = lightColor(advice.light);
    final pct = advice.repChangePct;
    final change = pct == 0
        ? 'Az ismétlésszám maradjon.'
        : 'Ismétlésszám változás: ${pct > 0 ? "+" : ""}${pct.toStringAsFixed(0)}%';
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        border: Border.all(color: c, width: 2),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        children: [
          CircleAvatar(radius: 22, backgroundColor: c),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('$prefix${advice.action}',
                    style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
                const SizedBox(height: 4),
                Text(change),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class MetricChips extends StatelessWidget {
  final Measurement meas;
  final CurveMetrics m;
  const MetricChips({super.key, required this.meas, required this.m});

  @override
  Widget build(BuildContext context) {
    final items = <String>[
      'HR0 ${fmt(m.hr0)}',
      'csúcs ${fmt(m.hrPeak)}',
      'dHR ${fmt(m.deltaHr)} (${fmt(m.relRise * 100)}%)',
      'f60 ${fmt(m.f60 == null ? null : m.f60! * 100)}%',
      'tau ${fmt(m.tau)} s',
      'T_rec ${fmt(m.tRec)} s',
      'pihenő/terhelés ${fmt(m.restLoadRatio, 1)}',
      'terhelés ${fmt(meas.loadEndRel, 1)} s',
      if (meas.vagusTime != null) 'vagus ${fmt(meas.vagusTime, 1)} s',
      if (meas.restTime != null) 'restTime ${fmt(meas.restTime, 1)} s',
      if (meas.pulseMin != null && meas.pulseMax != null)
        'min/max ${fmt(meas.pulseMin)}/${fmt(meas.pulseMax)}',
    ];
    return Wrap(
      spacing: 8,
      runSpacing: 4,
      children: [for (final s in items) Chip(label: Text(s))],
    );
  }
}

/// Teljes szélességű, érintésre optimalizált léptető.
class CompactStepper extends StatelessWidget {
  final String label;
  final int value;
  final int min;
  final int max;
  final ValueChanged<int>? onChanged;

  const CompactStepper({
    super.key,
    required this.label,
    required this.value,
    required this.min,
    required this.max,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final change = onChanged;
    return Row(
      children: [
        Expanded(child: Text(label)),
        IconButton(
          tooltip: '$label csökkentése',
          icon: const Icon(Icons.remove_circle_outline),
          constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
          onPressed: change != null && value > min
              ? () => change(value - 1)
              : null,
        ),
        SizedBox(
          width: 42,
          child: Text(
            '$value',
            textAlign: TextAlign.center,
            style: const TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
          ),
        ),
        IconButton(
          tooltip: '$label növelése',
          icon: const Icon(Icons.add_circle_outline),
          constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
          onPressed: change != null && value < max
              ? () => change(value + 1)
              : null,
        ),
      ],
    );
  }
}

class CurveCard extends StatelessWidget {
  final List<HrSample> samples;
  final double loadEnd;
  final double vagusTime;
  final CurveMetrics m;
  final Color color;
  final double height;
  final bool compact;

  const CurveCard({
    super.key,
    required this.samples,
    required this.loadEnd,
    required this.vagusTime,
    required this.m,
    required this.color,
    this.height = 340,
    this.compact = false,
  });

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: height,
      child: Card(
        margin: compact ? EdgeInsets.zero : null,
        child: Padding(
          padding: EdgeInsets.all(compact ? 4 : 8),
          child: CustomPaint(
            size: Size.infinite,
            painter: CurvePainter(
              samples: samples,
              loadEnd: loadEnd,
              vagusTime: vagusTime,
              m: m,
              lineColor: color,
            ),
          ),
        ),
      ),
    );
  }
}

/// Megerősítő párbeszédablak. Igazat ad vissza, ha a felhasználó az Igen gombot nyomta.
Future<bool> confirmDialog(BuildContext context, String text) async {
  final r = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      content: Text(text),
      actions: [
        TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('Mégse')),
        FilledButton(onPressed: () => Navigator.of(ctx).pop(true), child: const Text('Igen')),
      ],
    ),
  );
  return r ?? false;
}
