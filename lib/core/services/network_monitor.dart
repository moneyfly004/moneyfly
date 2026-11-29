import 'dart:async';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';

import '../api/api_client.dart';
import '../api/server_pool.dart';
import '../proxy/proxy_core.dart';
import 'app_log.dart';

class NetworkMonitor {
  NetworkMonitor._();
  static final NetworkMonitor instance = NetworkMonitor._();

  StreamSubscription<List<ConnectivityResult>>? _sub;
  Timer? _debounce;
  List<ConnectivityResult>? _prev;

  void start() {
    if (kIsWeb || !(Platform.isAndroid || Platform.isIOS)) return;
    stop();
    _sub = Connectivity().onConnectivityChanged.listen(_onChange);
  }

  void stop() {
    _sub?.cancel();
    _sub = null;
    _debounce?.cancel();
    _debounce = null;
    _prev = null;
  }

  static List<ConnectivityResult> _underlying(List<ConnectivityResult> r) =>
      r.where((e) => e != ConnectivityResult.other).toList();

  void _onChange(List<ConnectivityResult> results) {
    final now = _underlying(results);
    final prevUnderlying = _prev == null ? null : _underlying(_prev!);
    final changed = _prev != null &&
        !listEquals(now, prevUnderlying ?? const <ConnectivityResult>[]) &&
        !results.contains(ConnectivityResult.none);
    _prev = results;
    if (changed) {
      AppLog.net('network changed: $prevUnderlying → $now');
      _debounce?.cancel();
      _debounce = Timer(const Duration(seconds: 3), () {
        // ⑥ 网络变了（WiFi↔蜂窝 / 断网→恢复）→ 之前"哪个域名可达/多快"的结论
        //    可能已经失效：清掉失败冷却，并重新实测排序（探测是约 1KB 的小接口）。
        ServerPool.instance.clearFailureCooldown();
        unawaited(() async {
          try {
            final ranked = await ApiClient.probeDomainLatency();
            if (ranked.isNotEmpty) {
              await ServerPool.instance.applyLatencyRanking(ranked);
            }
          } catch (e) {
            AppLog.error('网络变化后线路重排失败: $e');
          }
        }());
        ConnectionController.instance.onNetworkChanged();
      });
    }
  }
}
