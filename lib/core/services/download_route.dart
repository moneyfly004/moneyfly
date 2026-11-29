import 'dart:io';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';

import '../api/gh_mirror.dart';
import '../proxy/proxy_core.dart';
import 'settings_store.dart';

class DownloadRoute {
  DownloadRoute._();

  static bool get tunneled =>
      (Platform.isWindows || Platform.isMacOS || Platform.isLinux) &&
      ConnectionController.instance.status == ConnStatus.connected;

  static Future<int> localPort() async {
    try {
      final s = await SettingsStore.instance.load();
      return (s['localPort'] as num?)?.toInt() ?? 2080;
    } catch (_) {
      return 2080;
    }
  }

  static List<String> candidates(String url) =>
      tunneled ? [url] : GhMirror.candidates(url);

  static final Set<Dio> _proxied = <Dio>{};

  static Future<void> applyTo(Dio dio) async {
    if (tunneled) {
      final port = await localPort();
      dio.httpClientAdapter = IOHttpClientAdapter(
        createHttpClient: () {
          final c = HttpClient();
          c.connectionTimeout = const Duration(seconds: 15);
          c.findProxy = (_) => 'PROXY 127.0.0.1:$port';
          return c;
        },
      );
      _proxied.add(dio);
    } else if (_proxied.remove(dio)) {
      dio.httpClientAdapter = IOHttpClientAdapter();
    }
  }
}
