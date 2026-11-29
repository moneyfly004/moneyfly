import '../models/models.dart';

List<MapEntry<String, ProxyNode>> selectCountrySlots(
  List<MapEntry<String, ProxyNode>> byLatency,
  int max, {
  String pinned = 'US',
}) {
  if (max <= 0 || byLatency.isEmpty) return const [];
  final picked = <MapEntry<String, ProxyNode>>[];
  final used = <String>{};
  for (final e in byLatency) {
    if (picked.length >= max) break;
    if (used.add(e.key)) picked.add(e);
  }
  // 美国必须在：没进前 max 就替换掉当前最后一个（最慢的那个）
  if (pinned.isNotEmpty && !used.contains(pinned)) {
    MapEntry<String, ProxyNode>? us;
    for (final e in byLatency) {
      if (e.key == pinned) {
        us = e;
        break;
      }
    }
    if (us != null) {
      if (picked.length >= max) {
        final dropped = picked.removeLast().key;
        used.remove(dropped);
      }
      if (used.add(us.key)) picked.add(us);
    }
  }
  // 仍然按延迟排序（美国顶进来后也回到它该在的位置）
  picked.sort((a, b) => a.value.latencyMs.compareTo(b.value.latencyMs));
  return picked;
}
