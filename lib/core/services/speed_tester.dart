import 'dart:io';

import 'package:flutter/foundation.dart';

import '../models/models.dart';

bool mfLatencyUsable(int ms) => ms > 0 && ms <= 5000;

class SpeedTester {
  SpeedTester({this.connectTimeout = const Duration(seconds: 5)});
  static final SpeedTester instance = SpeedTester();

  final Duration connectTimeout;
  static const _probeCount = 3;
  static const _maxConcurrent = 12;

  @visibleForTesting
  static Future<int> Function(ProxyNode node)? debugProbeOverride;

  Future<int> testOne(ProxyNode node) async {
    final override = debugProbeOverride;
    if (override != null) return override(node);
    if (node.isUdpOnly) return -1;
    if (node.isPanelPseudo) return -1;
    final samples = <int>[];
    for (var i = 0; i < _probeCount; i++) {
      final sw = Stopwatch()..start();
      Socket? socket;
      try {
        socket = await Socket.connect(node.server, node.port, timeout: connectTimeout);
        sw.stop();
        samples.add(sw.elapsedMilliseconds);
      } catch (_) {
        return -1;
      } finally {
        socket?.destroy();
      }
    }
    samples.sort();
    return samples[samples.length ~/ 2];
  }

  Future<List<ProxyNode>> testAll(List<ProxyNode> nodes,
      {void Function(int done, int total)? onProgress,
      void Function(String tag, int latencyMs, bool online)? onEach,
      bool Function()? shouldStop}) async {
    final result = [for (final n in nodes) n.clone()];
    final queue = List<int>.generate(result.length, (i) => i);
    var done = 0;

    Future<void> worker() async {
      while (queue.isNotEmpty) {
        if (shouldStop != null && shouldStop()) break;
        final idx = queue.removeLast();
        final n = result[idx];
        if (n.isPanelPseudo) {
          // 占位项：不给数字（也不判离线 —— 它本来就不是节点）
          n.latencyMs = -1;
          done++;
          onProgress?.call(done, result.length);
          onEach?.call(n.tag, -1, n.online);
          continue;
        }
        final udp = n.isUdpOnly;
        final ms = udp ? -1 : await testOne(n);
        n.latencyMs = ms;
        // UDP 协议裸 TCP 测不了，保持「在线但延迟未知」，等连接后内核实测
        n.online = udp ? true : mfLatencyUsable(ms);
        done++;
        onProgress?.call(done, result.length);
        onEach?.call(n.tag, ms, n.online);
      }
    }

    final count = result.isEmpty
        ? 1
        : (result.length < _maxConcurrent ? result.length : _maxConcurrent);
    await Future.wait(List.generate(count, (_) => worker()));
    return result;
  }

  static ProxyNode? selectBest(List<ProxyNode> nodes) {
    final online = nodes.where((n) => n.online && n.latencyMs >= 0).toList();
    if (online.isEmpty) return null;
    online.sort((a, b) {
      final la = a.latencyMs + _loadPenalty(a);
      final lb = b.latencyMs + _loadPenalty(b);
      return la.compareTo(lb);
    });
    return online.first;
  }

  static int _loadPenalty(ProxyNode n) {
    final load = n.raw['load'] is num ? (n.raw['load'] as num).toDouble() : 0;
    return (load * 10).round();
  }

  static Map<String, int> bestLatencyByCountry(List<ProxyNode> nodes) {
    final map = <String, int>{};
    for (final n in nodes) {
      if (!n.online || n.latencyMs < 0) continue;
      final code = n.countryCode ?? 'XX';
      final cur = map[code];
      if (cur == null || n.latencyMs < cur) map[code] = n.latencyMs;
    }
    return map;
  }
}
