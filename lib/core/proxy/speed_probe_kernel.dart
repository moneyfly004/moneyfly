import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import '../models/models.dart';
import '../services/app_log.dart';
import 'kernel_delay_api.dart';
import 'mihomo_config.dart';
import 'gost_ws_relay.dart';
import 'proxy_core_cli.dart';

class KernelProbeException implements Exception {
  KernelProbeException(this.message, {this.detail});
  final String message;
  final String? detail;
  @override
  String toString() => detail == null ? message : '$message（$detail）';
}

class SpeedProbeKernel {
  SpeedProbeKernel._();
  static final SpeedProbeKernel instance = SpeedProbeKernel._();

  static const workDirTag = 'moneyfly_probe';

  static const idleTimeout = Duration(seconds: 90);

  static const readyTimeout = Duration(seconds: 12);

  static bool get isSupported =>
      !Platform.isAndroid && !Platform.isIOS;

  @visibleForTesting
  static String? debugStartFailure;

  @visibleForTesting
  static Future<int> Function(String tag)? debugDelayOverride;

  static String get workDir =>
      '${Directory.systemTemp.path}/$workDirTag';

  Process? _proc;
  int _port = 0;
  String _secret = '';
  bool _starting = false;
  bool _stopping = false;
  String? _lastError;
  Timer? _idle;
  final List<String> _logTail = [];
  static const _logKeep = 40;

  String? get lastError => _lastError;

  bool get isRunning => _proc != null;

  int get controllerPort => _port;

  Dio get _api => Dio(BaseOptions(
        baseUrl: 'http://127.0.0.1:$_port',
        connectTimeout: const Duration(seconds: 3),
        receiveTimeout: const Duration(seconds: 10),
        headers: _secret.isEmpty ? null : {'Authorization': 'Bearer $_secret'},
      ));

  Future<void> ensureStarted(
    List<ProxyNode> nodes, {
    Set<String>? onlyTags,
    String logLevel = 'warning',
  }) async {
    _touchIdle();
    if (debugStartFailure != null) {
      _lastError = debugStartFailure;
      throw KernelProbeException('测速内核不可用', detail: debugStartFailure);
    }
    // 测试注入：延迟结果已被替换 → 不需要真内核（否则单测要依赖内核二进制）。
    if (debugDelayOverride != null) return;
    if (_proc != null) return;
    if (!isSupported) {
      _lastError = 'platform-unsupported';
      throw KernelProbeException('当前平台不支持单独启动测速内核');
    }
    if (_starting) {
      // 并发调用（用户连点 / 多页面同时测速）：等第一轮启动结束
      final sw = Stopwatch()..start();
      while (_starting && sw.elapsed < readyTimeout) {
        await Future.delayed(const Duration(milliseconds: 100));
      }
      if (_proc != null) return;
      throw KernelProbeException('测速内核启动失败',
          detail: _lastError ?? '启动超时');
    }
    _starting = true;
    try {
      await _start(nodes, onlyTags: onlyTags, logLevel: logLevel);
    } on KernelProbeException {
      rethrow;
    } catch (e) {
      _lastError = '$e';
      throw KernelProbeException('测速内核启动失败', detail: '$e');
    } finally {
      _starting = false;
    }
  }

  Future<void> _start(List<ProxyNode> nodes,
      {Set<String>? onlyTags, required String logLevel}) async {
    _lastError = null;
    _logTail.clear();
    // 先收掉上次异常退出残留的探测内核（只收真孤儿，见 killStaleKernels）
    await ProxyCoreCli.killStaleKernels(tag: workDirTag);

    final binary = await ProxyCoreCli.resolveKernelBinary();
    final dir = Directory(workDir);
    if (!dir.existsSync()) dir.createSync(recursive: true);

    // 端口：bind(0) 让系统给一个当前空闲端口，再立刻释放交给内核。
    // 比"猜 9091"可靠：不会踩用户改过的 clashApiPort，也不会踩别的软件占用的端口。
    // socks+gost 节点也要有本地中继端口才能被探测内核加载。prune:false ——
    // 连接中的内核可能正用着别的中继，测速不能把它们关掉（同 tag 的目标不变
    // 时 start 直接复用已有监听）。
    var gostRelayPorts = const <String, int>{};
    if (nodes.any(GostWsRelay.isGost)) {
      try {
        gostRelayPorts =
            await GostWsRelay.instance.startAll(nodes, prune: false);
      } catch (_) {}
    }

    final port = await _pickFreePort();
    _port = port;
    final cfg = MihomoConfigBuilder.buildProbe(
      nodes: nodes,
      controllerPort: port,
      onlyTags: onlyTags,
      logLevel: logLevel,
      gostRelayPorts: gostRelayPorts,
    );
    _secret = cfg['_clashApiSecret']?.toString() ?? '';
    cfg.remove('_clashApiPort');
    cfg.remove('_clashApiSecret');

    // 必须叫 config.yaml：mihomo `-d <homeDir>` 只会自动加载 homeDir 下的
    // config.yaml，写成别的文件名它会**静默地**用内置默认配置启动
    // （端口 7890 / 外部控制器 9090）—— 于是我们指定的控制器端口永远不响应，
    // 表现为「启动超时」，同时还在用户机器上多占两个默认端口。
    // 实测踩到过：日志里出现 `Mixed(http+socks) proxy listening at: 127.0.0.1:7890`。
    final configPath = '${dir.path}/config.yaml';
    await File(configPath)
        .writeAsString(MihomoConfigBuilder.encode(cfg), flush: true);

    final proc = await Process.start(
      binary,
      ['-d', dir.path],
      environment: {'PATH': Platform.environment['PATH'] ?? ''},
    ).catchError((Object e) {
      throw KernelProbeException('无法启动测速内核', detail: '$e');
    });
    _proc = proc;
    proc.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(_onLog);
    proc.stderr
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(_onLog);
    unawaited(proc.exitCode.then((code) {
      if (identical(_proc, proc)) {
        _proc = null;
        if (!_stopping) {
          _lastError = '测速内核意外退出（code=$code）';
          AppLog.error('[probe] 测速内核意外退出 code=$code: ${_tail()}');
        }
      }
    }));

    // 就绪等待：/version 200 才算可用（内核加载 800+ 节点需要一点时间）
    final sw = Stopwatch()..start();
    while (sw.elapsed < readyTimeout) {
      if (_proc == null) {
        throw KernelProbeException('测速内核启动失败',
            detail: _lastError ?? _tail());
      }
      try {
        final r = await _api.get('/version',
            options: Options(validateStatus: (s) => true));
        if (r.statusCode == 200) {
          AppLog.kernel('[probe] 测速内核就绪 port=$_port pid=${proc.pid}');
          _touchIdle();
          return;
        }
      } catch (_) {}
      await Future.delayed(const Duration(milliseconds: 250));
    }
    await stop();
    throw KernelProbeException('测速内核启动超时', detail: _tail());
  }

  Future<int> testDelay(String tag,
      {Duration timeout = const Duration(seconds: 5), String? url}) async {
    final override = debugDelayOverride;
    if (override != null) return override(tag);
    if (_proc == null) return -1;
    _touchIdle();
    try {
      final r = await _api.get(
        kernelDelayPath(tag),
        queryParameters: {
          'timeout': timeout.inMilliseconds,
          'url': url == null || url.trim().isEmpty
              ? defaultKernelDelayUrl
              : url.trim(),
        },
        options: Options(
            validateStatus: (s) => true,
            receiveTimeout: timeout + const Duration(seconds: 2)),
      );
      final ms = parseKernelDelayResponse(r.statusCode, r.data);
      if (ms < 0) {
        final why = kernelDelayErrorMessage(r.statusCode, r.data);
        if (why != null) {
          AppLog.log('PROBE', 'delay 失败 $tag → $why');
        }
      }
      return ms;
    } catch (e) {
      // 探测内核在测速途中死掉：如实返回失败（不给假数字）
      AppLog.log('PROBE', 'delay 异常 $tag → $e');
      return -1;
    } finally {
      _touchIdle();
    }
  }

  Future<int> rawGetStatus(String path) async {
    if (_proc == null) return -1;
    try {
      final r = await _api.get(path,
          options: Options(validateStatus: (s) => true));
      return r.statusCode ?? -1;
    } catch (_) {
      return -1;
    }
  }

  Future<void> stop() async {
    _idle?.cancel();
    _idle = null;
    final proc = _proc;
    _proc = null;
    if (proc == null) return;
    _stopping = true;
    try {
      proc.kill(ProcessSignal.sigkill);
      await proc.exitCode.timeout(const Duration(seconds: 3), onTimeout: () => -1);
    } catch (_) {
    } finally {
      _stopping = false;
      AppLog.kernel('[probe] 测速内核已退出 pid=${proc.pid}');
    }
  }

  void _touchIdle() {
    _idle?.cancel();
    _idle = Timer(idleTimeout, () {
      if (_proc != null) {
        AppLog.kernel('[probe] 空闲 ${idleTimeout.inSeconds}s，回收测速内核');
      }
      unawaited(stop());
    });
  }

  static Future<int> _pickFreePort() async {
    final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final p = s.port;
    await s.close();
    return p;
  }

  void _onLog(String line) {
    _logTail.add(line);
    if (_logTail.length > _logKeep) _logTail.removeAt(0);
  }

  String _tail() {
    if (_logTail.isEmpty) return '（无输出）';
    final start = _logTail.length > 6 ? _logTail.length - 6 : 0;
    return _logTail.sublist(start).join(' | ');
  }

  @visibleForTesting
  void resetForTest() {
    _idle?.cancel();
    _idle = null;
    _proc = null;
    _port = 0;
    _secret = '';
    _lastError = null;
    _logTail.clear();
    _starting = false;
    _stopping = false;
  }
}
