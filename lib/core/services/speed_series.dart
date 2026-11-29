library;

import 'dart:ui';

List<double> smoothSeries(List<double> raw, {int window = 5}) {
  if (raw.isEmpty) return const [];
  if (window <= 1) return List<double>.from(raw);
  final n = raw.length;
  final out = List<double>.filled(n, 0);
  final half = window ~/ 2;
  for (var i = 0; i < n; i++) {
    final lo = (i - half) < 0 ? 0 : i - half;
    final hi = (i + half) >= n ? n - 1 : i + half;
    var sum = 0.0;
    for (var j = lo; j <= hi; j++) {
      sum += raw[j];
    }
    out[i] = sum / (hi - lo + 1);
  }
  return out;
}

double seriesPeak(List<double> values, {double floorMbps = 0.05}) {
  var maxV = 0.0;
  for (final v in values) {
    if (v > maxV) maxV = v;
  }
  if (maxV < floorMbps) return floorMbps;
  return maxV;
}

List<Offset> toPoints(List<double> values, Size size, double peak) {
  if (values.isEmpty || size.width <= 0 || size.height <= 0) return const [];
  final safePeak = peak <= 0 ? 1.0 : peak;
  const topPad = 0.10;
  final usable = size.height * (1 - topPad);
  final n = values.length;
  final pts = <Offset>[];
  for (var i = 0; i < n; i++) {
    final x = n == 1 ? 0.0 : size.width * i / (n - 1);
    final ratio = (values[i] / safePeak).clamp(0.0, 1.0);
    pts.add(Offset(x, size.height - ratio * usable));
  }
  return pts;
}

Path smoothPath(List<Offset> pts, {double baselineY = 0}) {
  final path = Path();
  if (pts.isEmpty) return path;
  if (pts.length == 1) {
    path.moveTo(pts.first.dx, baselineY == 0 ? pts.first.dy : baselineY);
    path.lineTo(pts.first.dx, pts.first.dy);
    return path;
  }
  path.moveTo(pts.first.dx, pts.first.dy);
  for (var i = 0; i < pts.length - 1; i++) {
    final p0 = i == 0 ? pts[0] : pts[i - 1];
    final p1 = pts[i];
    final p2 = pts[i + 1];
    final p3 = (i + 2) < pts.length ? pts[i + 2] : pts.last;
    // Catmull-Rom 切线 → 贝塞尔控制点（1/6 系数为标准写法）
    final c1 = Offset(p1.dx + (p2.dx - p0.dx) / 6, p1.dy + (p2.dy - p0.dy) / 6);
    final c2 = Offset(p2.dx - (p3.dx - p1.dx) / 6, p2.dy - (p3.dy - p1.dy) / 6);
    path.cubicTo(c1.dx, c1.dy, c2.dx, c2.dy, p2.dx, p2.dy);
  }
  return path;
}

Path closeToBottom(Path line, Size size) {
  final bounds = line.getBounds();
  final fill = Path.from(line);
  fill.lineTo(bounds.right <= 0 ? size.width : bounds.right, size.height);
  fill.lineTo(bounds.left < 0 ? 0 : bounds.left, size.height);
  fill.close();
  return fill;
}
