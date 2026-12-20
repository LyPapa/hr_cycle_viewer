import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import 'next_round_advisor.dart';

// ---------------------------------------------------------------------------
// Görbe rajzolása
// ---------------------------------------------------------------------------

class CurvePainter extends CustomPainter {
  final List<HrSample> samples;
  final double loadEnd;
  final double vagusTime;
  final CurveMetrics m;
  final Color lineColor;

  CurvePainter({
    required this.samples,
    required this.loadEnd,
    required this.vagusTime,
    required this.m,
    required this.lineColor,
  });

  void _text(Canvas c, String s, Offset o,
      {double size = 11,
      Color color = const Color(0xFF555555),
      bool centerX = false,
      bool rightAlign = false,
      bool bold = false}) {
    final tp = TextPainter(
      text: TextSpan(
        text: s,
        style: TextStyle(
          fontSize: size,
          color: color,
          fontWeight: bold ? FontWeight.bold : FontWeight.normal,
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    var dx = o.dx;
    if (centerX) dx -= tp.width / 2;
    if (rightAlign) dx -= tp.width;
    tp.paint(c, Offset(dx, o.dy));
  }

  void _dashed(Canvas c, Offset a, Offset b, Paint p,
      {double dash = 6, double gap = 4}) {
    final total = (b - a).distance;
    if (total == 0) return;
    final dir = (b - a) / total;
    double d = 0;
    while (d < total) {
      final e = math.min(d + dash, total);
      c.drawLine(a + dir * d, a + dir * e, p);
      d += dash + gap;
    }
  }

  @override
  void paint(Canvas canvas, Size size) {
    const left = 44.0, right = 12.0, top = 12.0, bottom = 28.0;
    final w = size.width - left - right;
    final h = size.height - top - bottom;
    if (w <= 0 || h <= 0 || samples.isEmpty) return;

    final tMax = samples.last.t;
    var hMin = samples.map((e) => e.hr).reduce(math.min);
    var hMax = samples.map((e) => e.hr).reduce(math.max);
    hMin = (hMin / 10).floor() * 10.0;
    hMax = (hMax / 10).ceil() * 10.0;
    if (hMax - hMin < 20) hMax = hMin + 20;

    double x(double t) => left + (t / tMax) * w;
    double y(double v) => top + (1 - (v - hMin) / (hMax - hMin)) * h;

    // Terhelés és vagus ablak sávja
    if (loadEnd > 0) {
      canvas.drawRect(
        Rect.fromLTRB(x(0), top, x(math.min(loadEnd, tMax)), top + h),
        Paint()..color = const Color.fromRGBO(255, 152, 0, 0.13),
      );
      _text(canvas, 'terhelés', Offset(x(0) + 4, top + 2));
    }
    if (vagusTime > 0 && loadEnd < tMax) {
      canvas.drawRect(
        Rect.fromLTRB(x(loadEnd), top, x(math.min(loadEnd + vagusTime, tMax)), top + h),
        Paint()..color = const Color.fromRGBO(33, 150, 243, 0.13),
      );
      _text(canvas, 'vagus ablak', Offset(x(loadEnd) + 4, top + 2));
    }

    // Rács és tengelycímkék
    final grid = Paint()
      ..color = const Color(0xFFE0E0E0)
      ..strokeWidth = 1;
    final yStep = (hMax - hMin) > 80 ? 20.0 : 10.0;
    for (double v = hMin; v <= hMax + 0.001; v += yStep) {
      canvas.drawLine(Offset(left, y(v)), Offset(left + w, y(v)), grid);
      _text(canvas, v.toStringAsFixed(0), Offset(left - 6, y(v) - 7), rightAlign: true);
    }
    double xStep = 10;
    for (final s in [10.0, 20.0, 30.0, 60.0, 120.0]) {
      xStep = s;
      if (tMax / s <= 8) break;
    }
    for (double t = 0; t <= tMax + 0.001; t += xStep) {
      canvas.drawLine(Offset(x(t), top), Offset(x(t), top + h), grid);
      _text(canvas, '${t.toStringAsFixed(0)} s', Offset(x(t), top + h + 6), centerX: true);
    }

    // Kezdő pulzus vonala
    _dashed(
      canvas,
      Offset(left, y(m.hr0)),
      Offset(left + w, y(m.hr0)),
      Paint()
        ..color = const Color(0xFF757575)
        ..strokeWidth = 1.2,
    );

    // Pulzusgörbe
    final path = Path();
    for (var i = 0; i < samples.length; i++) {
      final px = x(samples[i].t), py = y(samples[i].hr);
      if (i == 0) {
        path.moveTo(px, py);
      } else {
        path.lineTo(px, py);
      }
    }
    canvas.drawPath(
      path,
      Paint()
        ..color = lineColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2,
    );

    // Terhelés vége
    if (loadEnd > 0 && loadEnd < tMax) {
      _dashed(
        canvas,
        Offset(x(loadEnd), top),
        Offset(x(loadEnd), top + h),
        Paint()
          ..color = const Color(0xFFEF6C00)
          ..strokeWidth = 1.5,
      );
    }

    // Visszaállás pontja
    if (m.tRec != null) {
      final tx = m.tRef + m.tRec!;
      if (tx <= tMax) {
        _dashed(
          canvas,
          Offset(x(tx), top),
          Offset(x(tx), top + h),
          Paint()
            ..color = const Color(0xFF2E7D32)
            ..strokeWidth = 1.5,
        );
        _text(canvas, 'visszaállt', Offset(x(tx) - 4, top + 2),
            rightAlign: true, color: const Color(0xFF2E7D32));
      }
    }

    // Csúcs
    canvas.drawCircle(
        Offset(x(m.tPeak), y(m.hrPeak)), 4, Paint()..color = const Color(0xFFC62828));
    _text(canvas, m.hrPeak.toStringAsFixed(0),
        Offset(x(m.tPeak) + 6, y(m.hrPeak) - 14),
        bold: true, color: const Color(0xFFC62828));
  }

  @override
  bool shouldRepaint(covariant CurvePainter old) => true;
}
