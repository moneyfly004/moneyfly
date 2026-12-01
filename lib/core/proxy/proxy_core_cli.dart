import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import 'proxy_core.dart';
import 'geo_assets.dart';
import 'kernel_delay_api.dart';
import 'mihomo_config.dart';
import 'gost_ws_relay.dart';
import 'system_proxy.dart';
import '../platform/mac_tun_helper.dart';
import 'tun_failure.dart';
import '../services/app_log.dart';
import '../services/kernel_log.dart';
import '../services/local_paths.dart';

class ProxyCoreCli extends ProxyCore {

  static bool manageSystemProxy = true;

  static final String workDir = '${Directory.systemTemp.path}/moneyfly_core';
  static const _readyTimeout = Duration(seconds: 10);

  static final StreamController<String> kernelLogStream =
      StreamController<String>.broadcast();

  static List<String> logTailSnapshot() =>
      List.unmodifiable(_lastCoreLogs);

  bool _smartMode = true;

  String? _lastNodeTag;

  final Dio _api = Dio(BaseOptions(
    baseUrl: 'http://127.0.0.1:9090',
    connectTimeout: const Duration(seconds: 3),
    receiveTimeout: const Duration(seconds: 3),
  ));

  Process? _proc;

  bool _starting = false;
  bool _intentionalStop = false;

  bool _launchedViaSudo = false;

  String? _kernelDir;

  bool _tunFailureLogged = false;

  final List<String> _tunFatalContext = [];

  bool _tunSuspectSeen = false;
  String? _lastError;
  String? _configPath;

  int _localPort = SystemProxyManager.defaultPort;

  int _clashApiPort = 9090;

  Timer? _proxyKeepAlive;
  static const _proxyKeepAliveInterval = Duration(seconds: 20);

  VoidCallback? _onUnexpectedExit;

  void Function(double upMbps, double downMbps)? _onTraffic;

  @override
  VoidCallback? get onUnexpectedExit => _onUnexpectedExit;

  @override
  set onUnexpectedExit(VoidCallback? cb) => _onUnexpectedExit = cb;

  @override
  void Function(double upMbps, double downMbps)? get onTraffic => _onTraffic;

  @override
  set onTraffic(void Function(double upMbps, double downMbps)? cb) =>
      _onTraffic = cb;

  CancelToken? _trafficCancel;
  final List<int> _trafficBuf = [];

  final List<String> _logTail = [];
  static const _logKeep = 40;
  static final List<String> _lastCoreLogs = [];
  static const _coreLogKeep = 200;

  @override
  bool get isRunning => _proc != null;

  @override
  Future<bool> checkAlive() async => isRunning;

  @override
  String? get lastError => _lastError;

  Future<String> resolveBinary() => resolveKernelBinary();

  static Future<String> resolveKernelBinary() async {
    final override = Platform.environment['MONEYFLY_MIHOMO'];
    if (override != null && override.isNotEmpty && File(override).existsSync()) {
      return override;
    }
    // 用户内核副本优先（内核管理页切换/更新写入的位置）
    try {
      final support = await LocalPaths.supportDir();
      if (support != null) {
        final userBin =
            '${support.path}/kernel/mihomo${Platform.isWindows ? '.exe' : ''}';
        if (File(userBin).existsSync()) return userBin;
      }
    } catch (_) {}
    final exe = Platform.resolvedExecutable;
    final candidates = <String>[
      if (Platform.isMacOS) '${Directory(exe).parent.path}/mihomo',
      '${Directory(exe).parent.path}/mihomo${Platform.isWindows ? '.exe' : ''}',
    ];
    for (final c in candidates) {
      if (File(c).existsSync()) return c;
    }
    throw FileSystemException(
      '未找到 mihomo 内核二进制。\n'
      '开发环境请运行: bash tool/fetch_mihomo.sh\n'
      '发布包由 CI 自动内置内核，无需额外操作。',
    );
  }

  bool _tunForceMode = false;

  static Future<void> killStaleKernels({int? livePid, String? tag}) async {
    final t = tag ?? _workDirTag;
    try {
      if (Platform.isWindows) {
        await _reapStaleKernelsWindows(livePid, t);
        return;
      }
      await _reapStaleKernelsPosix(livePid, t);
    } catch (_) {}
  }

  @visibleForTesting
  static bool isStaleKernelCandidate({
    required int pid,
    required int? parentPid,
    required bool parentAlive,
    required bool parentIsApp,
    int? livePid,
  }) {
    if (pid <= 1) return false; // 0/1 是内核线程与 init，绝不碰
    if (livePid != null && pid == livePid) return false; // 本实例在跟踪的内核
    if (parentPid == null) return true; // 拿不到 ppid → 视为孤儿
    if (!parentAlive) return true; // 父进程没了
    return !parentIsApp; // 父进程活着：是 App → 别动，不是 App → PID 复用
  }

  static const _workDirTag = 'moneyfly_core';

  static Future<void> _reapStaleKernelsWindows(int? livePid, String tag) async {
    // 原始字符串 + 运行期替换 tag：`$($_.ParentProcessId)`、`$p`、`$_` 必须原样
    // 交给 PowerShell，绝不能被 Dart 插值（`$p` 会被当成 Dart 变量直接编译报错）。
    final script = r'''Get-CimInstance Win32_Process | Where-Object { $_.Name -match 'mihomo' -and $_.CommandLine -match '__MF_TAG__' } | ForEach-Object { $p = Get-CimInstance Win32_Process -Filter "ProcessId = $($_.ParentProcessId)" -ErrorAction SilentlyContinue; "$($_.ProcessId)|$($_.ParentProcessId)|$($p.Name)" }'''
        .replaceAll('__MF_TAG__', tag);
    final r = await Process.run('powershell', [
      '-NoProfile',
      '-Command',
      script,
    ]);
    if (r.exitCode != 0) return;
    for (final line in (r.stdout as String).split('\n')) {
      final parts = line.trim().split('|');
      if (parts.length < 3) continue;
      final pid = int.tryParse(parts[0].trim());
      if (pid == null) continue;
      final ppid = int.tryParse(parts[1].trim());
      final parentName = parts[2].trim();
      final parentAlive = parentName.isNotEmpty;
      if (!isStaleKernelCandidate(
        pid: pid,
        parentPid: ppid,
        parentAlive: parentAlive,
        parentIsApp: parentName.toLowerCase().contains('moneyfly'),
        livePid: livePid,
      )) {
        if (parentAlive) {
          AppLog.kernel(
              'keep running kernel pid=$pid (parent $ppid $parentName alive)');
        }
        continue;
      }
      AppLog.kernel('kill stale mihomo pid=$pid (parent ${ppid ?? '?'} gone)');
      // `$pid` 由 Dart 插值成真实 pid（PowerShell 侧不再有变量）；沿用
      // Stop-Process -Force（其终止码为 -1，与日志里「被自己人收掉」的现场
      // 特征一致，便于事后区分外部强杀）
      await Process.run('powershell', [
        '-NoProfile',
        '-Command',
        'Stop-Process -Id $pid -Force -ErrorAction SilentlyContinue',
      ]);
    }
  }

  static Future<void> _reapStaleKernelsPosix(int? livePid, String tag) async {
    final r = await Process.run('ps', ['-axo', 'pid,ppid,command'],
        environment: {'PATH': Platform.environment['PATH'] ?? ''});
    if (r.exitCode != 0) return;
    // pid → 命令行（用于判断父进程是否存活/是否本 App）
    final cmdByPid = <int, String>{};
    final candidates = <({int pid, int ppid})>[];
    for (final line in (r.stdout as String).split('\n')) {
      final m = RegExp(r'^\s*(\d+)\s+(\d+)\s+(.*)$').firstMatch(line);
      if (m == null) continue;
      final pid = int.tryParse(m.group(1)!);
      final ppid = int.tryParse(m.group(2)!);
      if (pid == null || ppid == null) continue;
      final cmd = m.group(3) ?? '';
      cmdByPid[pid] = cmd;
      if (cmd.contains('mihomo') && cmd.contains(tag)) {
        candidates.add((pid: pid, ppid: ppid));
      }
    }
    for (final c in candidates) {
      final parentCmd = cmdByPid[c.ppid];
      if (!isStaleKernelCandidate(
        pid: c.pid,
        parentPid: c.ppid,
        parentAlive: parentCmd != null,
        parentIsApp: (parentCmd ?? '').toLowerCase().contains('moneyfly'),
        livePid: livePid,
      )) {
        if (parentCmd != null) {
          AppLog.kernel(
              'keep running kernel pid=${c.pid} (parent ${c.ppid} alive)');
        }
        continue;
      }
      AppLog.kernel(
          'kill stale mihomo pid=${c.pid}: ${cmdByPid[c.pid]?.trim()}');
      await Process.run('kill', ['-9', '${c.pid}']);
    }
  }

  @override
  Future<void> start(Map<String, dynamic> config) async {
    // 守卫覆盖**整个**启动过程（见 _starting 说明），否则并发启动会双开内核
    if (_proc != null || _starting) throw StateError('内核已在运行');
    _starting = true;
    try {
      await _startKernel(config);
    } finally {
      _starting = false;
    }
  }

  Future<void> _startKernel(Map<String, dynamic> config) async {
    _intentionalStop = false;
    _lastError = null;
    _logTail.clear();
    _tunFailureLogged = false;
    _tunFatalContext.clear();
    _tunSuspectSeen = false;
    // 桌面端兜底：清理上次异常退出残留的僵尸内核（避免端口/cache 锁冲突）。
    // 只收真孤儿 —— 父进程还活着的内核属于别的实例，杀了就是「好好的突然断线」。
    await killStaleKernels(livePid: _proc?.pid);
    // socks+gost 本地中继：内核启动前确认全部在监听（端口会回填进 config）
    try {
      await GostWsRelay.instance.ensureFromConfig(config);
    } catch (e) {
      AppLog.error('gost relay ensure failed: $e');
    }
    // 把内核日志落盘路径写进 app_log：用户导出 app_log 时能顺着找到完整内核输出
    KernelLog.announcePaths();

    // 从配置同步当前模式（rule=智能 / global=全局），热切节点时选对组
    _smartMode = config['mode']?.toString() != 'global';
    // tunMode='force' 时无 mixed 端口，不管理系统代理
    _tunForceMode = config.remove('_tunMode') == 'force';
    // 本机监听端口（设置页自定义，默认 2080）
    _localPort =
        (config.remove('_localPort') as num?)?.toInt() ?? SystemProxyManager.defaultPort;
    // Clash API 管理端口（设置页自定义，默认 9090）
    _clashApiPort = (config.remove('_clashApiPort') as num?)?.toInt() ?? 9090;
    final clashSecret = config.remove('_clashApiSecret')?.toString() ?? '';
    _api.options.baseUrl = 'http://127.0.0.1:$_clashApiPort';
    if (clashSecret.isNotEmpty) {
      _api.options.headers['Authorization'] = 'Bearer $clashSecret';
    }

    final binary = await resolveBinary();
    final dir = Directory(workDir);
    if (!dir.existsSync()) dir.createSync(recursive: true);
    _configPath = '${dir.path}/config.yaml';

    // 确保离线 geo 数据就位（connect 路径会提前落盘；集成测试/外部直接调
    // start 时自保。幂等：文件已存在且非空则跳过）。
    // 失败时移除配置中的 GEOSITE/GEOIP 规则：mihomo 一旦引用 geo 规则而文件
    // 缺失，会在启动时联网下载（默认 GitHub 源，国内常被墙 → 卡 90s/失败），
    // 内置 assets 理应就位，缺失属异常 → 宁可降级全代理也绝不联网下载。
    final geoOk = await GeoAssets.materialize(preferDir: workDir);
    if (!geoOk) {
      final rules = config['rules'];
      if (rules is List) {
        config['rules'] = rules.where((r) {
          final s = r.toString();
          return !(s.startsWith('GEOSITE,') || s.startsWith('GEOIP,'));
        }).toList();
      }
    }

    // mihomo 原生读 Clash YAML，配置用 MihomoConfigBuilder.encode 序列化
    await File(_configPath!).writeAsString(MihomoConfigBuilder.encode(config), flush: true);

    // macOS 的 TUN 必须 root：仅当「强制 TUN」且用户已一次性授权时走 sudo -n
    // （普通系统代理模式仍然以当前用户运行内核，完全不需要提权）。
    var useSudo = false;
    if (Platform.isMacOS && _tunForceMode) {
      useSudo = await MacTunHelper.isGranted(binary);
      if (!useSudo) {
        AppLog.kernel('macOS TUN：尚未授权（sudo -n 不可用），内核将以当前用户启动');
      }
    }
    _launchedViaSudo = useSudo;
    _kernelDir = dir.path;
    _proc = useSudo
        ? await Process.start(
            'sudo',
            ['-n', binary, '-d', dir.path],
            environment: {'PATH': Platform.environment['PATH'] ?? ''},
          )
        : await Process.start(
            binary,
            ['-d', dir.path],
            environment: {'PATH': Platform.environment['PATH'] ?? ''},
          );

    _proc!.stdout.transform(utf8.decoder).transform(const LineSplitter()).listen(_onLog);
    _proc!.stderr.transform(utf8.decoder).transform(const LineSplitter()).listen(_onLog);
    unawaited(_watchProcess());

    // 等内核就绪（Clash API 可访问 + 本地 mixed 端口真的在监听）
    final sw = Stopwatch()..start();
    var apiReadyButPortDead = false;
    while (sw.elapsed < _readyTimeout) {
      if (_proc == null) {
        // 内核**因 TUN 起不来而立即退出**是最常见的一种（Windows 未提权时
        // mihomo 打一行 `Start TUN listening error: configure tun interface:
        // Access is denied.` 就退出）。这种失败必须按 TUN 分类上报，
        // 否则用户只会看到「内核进程启动后立即退出」+ 一段与真实原因无关的
        // 提示（0xC0000005 / 杀毒拦截），永远不知道该提权。
        final tunFailure = detectTunStartFailure(_tunFatalContext);
        if (tunFailure != TunStartFailure.none) {
          throw TunStartException(tunFailure, _tunFatalContext.join(' | '));
        }
        // 进程启动后立即退出（_watchProcess 已记录退出码与尾部日志）：
        // 给出可诊断信息，而不是含糊的「（无输出）」
        final why = (_lastError?.isNotEmpty ?? false)
            ? _lastError!
            : '内核进程启动后立即退出';
        final tail = _tail();
        final tailPart = tail.startsWith('（无输出）') ? '' : '（$tail）';
        throw UnsupportedError('内核启动失败：$why$tailPart$_winKernelHint');
      }
      try {
        final r = await _api.get('/version', options: Options(validateStatus: (s) => true));
        if (r.statusCode == 200) {
          // API 200 **不代表内核在干活**：mixed-port 非法（越界）或被占用时，
          // 内核只打 error 日志却继续运行、Clash API 照样返回 200。若不复查
          // 本地监听端口，App 会把系统代理指向死端口 → 整机断网且零提示。
          // （TUN force 模式没有 mixed 入站，跳过探活。）
          if (!_tunForceMode && !await _portListening(_localPort)) {
            apiReadyButPortDead = true;
            await Future.delayed(const Duration(milliseconds: 200));
            continue;
          }
          // TUN 判定：只认「真的没起来」的致命串（见 tun_failure.dart），
          // 且用边收边判的 [_tunFatalContext]（不受 40 行缓冲与 debug 级别影响）。
          final tunFailure = detectTunStartFailure(_tunFatalContext);
          if (tunFailure != TunStartFailure.none) {
            if (_tunForceMode) {
              // force 模式只有 TUN 一条路 → 必须中断，否则是假连接
              await stop();
              throw TunStartException(tunFailure, _tunFatalContext.join(' | '));
            }
            // 自动模式（TUN + 系统代理）：TUN 挂了系统代理仍可用，不该中断连接；
            // 但绝不能静默 —— 用户以为游戏/UDP 走了代理，实际是直连。
            if (!_tunFailureLogged) {
              _tunFailureLogged = true;
              AppLog.error('[TUN] 启动失败（${tunFailure.name}），'
                  '本次连接仅系统代理生效（UDP/游戏等不走代理）：'
                  '${_tunFatalContext.join(' | ')}');
            }
          } else if (_tunSuspectSeen && !_tunFailureLogged) {
            // 弱判据：有「像 TUN 出错」的行但无法确认致命。不中断连接（不重演
            // 「正常连接被判死」），但留痕 —— 万一内核换了失败文案，至少日志里
            // 能查到线索，而不是静默假连接。
            _tunFailureLogged = true;
            AppLog.error('[TUN] 检测到 TUN 相关错误但无法确认是否致命'
                '（force 模式请确认是否有流量）：${_tail()}');
          }
          // 内核就绪后管理系统代理（仅有 mixed 端口时，TUN force 模式不需要）
          if (manageSystemProxy && !_tunForceMode) {
            await SystemProxyManager.apply(port: _localPort);
            _startProxyKeepAlive();
          }
          _startStatsTimer();
          return;
        }
      } catch (_) {
        // 未就绪，继续等
      }
      await Future.delayed(const Duration(milliseconds: 100));
    }
    await stop();
    throw UnsupportedError(apiReadyButPortDead
        ? '内核已启动但本地端口 $_localPort 未在监听（端口被占用或非法），'
            '已停止以避免误判为「已连接」。请在设置中更换端口。日志：${_tail()}'
        : '内核启动超时（${_readyTimeout.inSeconds}s）。日志：${_tail()}$_winKernelHint');
  }

  static Future<bool> _portListening(int port) async {
    if (port < 1 || port > 65535) return false;
    try {
      final s = await Socket.connect(InternetAddress.loopbackIPv4, port,
          timeout: const Duration(milliseconds: 800));
      s.destroy();
      return true;
    } catch (_) {
      return false;
    }
  }

  String get _winKernelHint => Platform.isWindows
      ? '。提示：若退出码为 0xC0000005/0xC000001D 多为 CPU 过老与新版内核不兼容'
          '(可到设置→内核管理更新兼容内核)；若反复「无日志即退出」多为杀毒软件/'
          'Windows 安全中心拦截 mihomo.exe，请将 MoneyFly 安装目录加入白名单'
      : '';

  @override
  Future<void> stop() async {
    _intentionalStop = true;
    _stopProxyKeepAlive();
    _trafficCancel?.cancel();
    final p = _proc;
    _proc = null;

    final killFut = () async {
      if (p == null) return;
      // 优先通过 Clash API 请求内核优雅退出（mihomo 清理 TUN/虚拟网卡），
      // SIGTERM 在 Windows 上无效，直接 kill 会残留虚拟网卡。
      try {
        await _api.request('/shutdown',
            options: Options(method: 'POST', validateStatus: (_) => true,
                receiveTimeout: const Duration(milliseconds: 800)));
        await p.exitCode.timeout(const Duration(milliseconds: 1500));
        return;
      } catch (_) {}
      // API 退出失败：回退信号/强杀
      try {
        p.kill(ProcessSignal.sigterm);
        await p.exitCode.timeout(const Duration(milliseconds: 1500));
      } catch (_) {
        p.kill(ProcessSignal.sigkill);
      }
    }();
    final restoreFut =
        manageSystemProxy ? SystemProxyManager.restore() : Future.value();

    await Future.wait([killFut, restoreFut]);
    // 内核已停：ws-socks5 中继的本地监听一并收掉，避免端口泄漏
    await GostWsRelay.instance.stopAll();
    // sudo 启动时：root 内核的优雅关闭会被 App 的 API 长连接拖住（10s 不释放
    // 9090），必须 SIGKILL 强杀；普通内核同样 SIGKILL 兜底。
    if (_launchedViaSudo && _kernelDir != null) {
      try {
        await Process.run('sudo',
            ['-n', 'pkill', '-9', '-f', 'moneyfly_core'],
            stdoutEncoding: utf8, stderrEncoding: utf8);
      } catch (_) {}
      _launchedViaSudo = false;
    } else if (p != null) {
      try {
        p.kill(ProcessSignal.sigkill);
      } catch (_) {}
    }
    // 等端口真正释放（最多 3s），否则下一个内核 bind 会撞「address already in use」。
    // 只有「本来真的有内核在跑」时才等：没内核时等也是白等，且在 widget 测试的
    // fake-clock 下 Socket.connect 不会返回，会拖死调用方（更新流程断连即如此）。
    if (p != null) {
      final deadline = DateTime.now().add(const Duration(seconds: 3));
      while (DateTime.now().isBefore(deadline)) {
        final apiBusy = await _portListening(_clashApiPort);
        final mixedBusy = (_tunForceMode || !manageSystemProxy)
            ? false
            : await _portListening(_localPort);
        if (!apiBusy && !mixedBusy) break;
        await Future.delayed(const Duration(milliseconds: 100));
      }
    }
  }

  bool _keepAliveInFlight = false;

  void _startProxyKeepAlive() {
    _stopProxyKeepAlive();
    _keepAliveInFlight = false;
    _proxyKeepAlive = Timer.periodic(_proxyKeepAliveInterval, (_) async {
      if (_keepAliveInFlight) return;
      if (_proc == null || _tunForceMode || !manageSystemProxy) return;
      _keepAliveInFlight = true;
      try {
        await SystemProxyManager.ensureApplied(port: _localPort);
      } catch (_) {
      } finally {
        _keepAliveInFlight = false;
      }
    });
  }

  void _stopProxyKeepAlive() {
    _proxyKeepAlive?.cancel();
    _proxyKeepAlive = null;
  }

  @override
  Future<void> switchMode(bool smart) async {
    _smartMode = smart;
    // mihomo: rule=智能(规则分流) / global=全局(全部走 GLOBAL 组)。
    // 热切换 PATCH /configs 即可，内核不重启不断网。
    await _clash('PATCH', '/configs', {'mode': smart ? 'rule' : 'global'});
    if (!smart) {
      // 全局模式下流量走内置 GLOBAL 组：把 GLOBAL 指向当前节点，
      // 否则会回落到内核默认第一节点，线路跳变
      final tag = _lastNodeTag;
      if (tag != null) {
        try {
          await _clash('PUT', '/proxies/GLOBAL', {'name': tag});
        } catch (_) {
          // GLOBAL 组缺失/不可用时忽略（内核内置组通常总是存在）
        }
      }
    }
  }

  @override
  Future<void> switchNode(String tag) async {
    _lastNodeTag = tag;
    // 智能模式切 select 组；全局模式切内置 GLOBAL 组
    final group = _smartMode ? 'select' : 'GLOBAL';
    await _clash('PUT', '/proxies/$group', {'name': tag});
  }

  @override
  Future<void> setKernelLogLevel(String level) async {
    // mihomo PATCH /configs 支持 log-level 热更（debug/info/warning/error/silent）
    await _clash('PATCH', '/configs', {'log-level': level});
  }

  @override
  Future<int> testNodeDelay(String tag,
      {Duration timeout = const Duration(seconds: 5), String? url}) async {
    if (_proc == null) return -1;
    try {
      final r = await _api.get(
        // 节点名必须 URL 编码（emoji/空格/斜杠/中文），见 kernelDelayPath
        kernelDelayPath(tag),
        queryParameters: {
          'timeout': timeout.inMilliseconds,
          'url': url ?? defaultKernelDelayUrl,
        },
        options: Options(
            validateStatus: (s) => true,
            receiveTimeout: timeout + const Duration(seconds: 2)),
      );
      // 只有 200 + {'delay': <num>} 才算成功；超时/不可达 → -1（绝不给假数字）
      return parseKernelDelayResponse(r.statusCode, r.data);
    } catch (_) {
      return -1;
    }
  }

  Future<void> _clash(String method, String path, Object body) async {
    if (_proc == null) throw StateError('内核未运行');
    await _api.request(path,
        data: body,
        options: Options(
            method: method, validateStatus: (s) => s != null && s >= 200 && s < 300));
  }

  void _onLog(String line) {
    _logTail.add(line);
    if (_logTail.length > _logKeep) _logTail.removeAt(0);
    _lastCoreLogs.add(line);
    if (_lastCoreLogs.length > _coreLogKeep) _lastCoreLogs.removeAt(0);
    // 落盘：内存里的尾部会随进程/App 退出消失，而「内核为什么死」只能靠它查
    KernelLog.append(line);
    _trackTunLog(line);
    if (!kernelLogStream.isClosed) {
      kernelLogStream.add(line);
    }
  }

  void _trackTunLog(String line) {
    if (_tunFatalContext.isNotEmpty) {
      // 已在收集致命行之后的上下文（OS 错误常另起一行），最多留 8 行
      if (_tunFatalContext.length < 8) _tunFatalContext.add(line);
      return;
    }
    if (isFatalTunLine(line)) {
      _tunFatalContext.add(line);
    } else if (looksLikeTunTrouble([line])) {
      _tunSuspectSeen = true;
    }
  }

  String _tail() => _logTail.isEmpty ? '（无输出）' : _logTail.join(' | ');

  Future<void> _watchProcess() async {
    final p = _proc;
    if (p == null) return;
    final code = await p.exitCode;
    if (_proc == p && !_intentionalStop) {
      _proc = null;
      _trafficCancel?.cancel();
      _lastError = '内核进程退出（code $code）：${_tail()}';
      AppLog.kernel('process exited unexpectedly, code=$code, log=${_tail()}');
      // 崩溃现场独立成文件：app_log 里那行会被 120 字截断 + 512KB 旋转滚掉，
      // 想定因（被安全软件杀 / OOM / 端口与锁冲突 / CPU 指令集不兼容）必须
      // 有完整尾部 + 退出码，且要活过 App 重启。
      unawaited(KernelLog.recordCrash(
        code: code,
        tail: List<String>.of(_lastCoreLogs),
        note: 'unexpected exit',
      ).then((path) {
        if (path != null) AppLog.kernel('crash dump saved: $path');
      }));
      _onUnexpectedExit?.call();
    }
  }

  void _startStatsTimer() {
    _trafficCancel?.cancel();
    _trafficCancel = CancelToken();
    _trafficBuf.clear();
    // 流任务自管理生命周期（内核停止/取消令牌时退出），无需持有引用
    unawaited(_streamTraffic(_trafficCancel!));
  }

  Future<void> _streamTraffic(CancelToken cancel) async {
    while (_proc != null && !cancel.isCancelled) {
      try {
        final resp = await _api.get(
          '/traffic',
          cancelToken: cancel,
          options: Options(responseType: ResponseType.stream),
        );
        final stream = resp.data.stream as Stream<List<int>>;
        await for (final chunk in stream) {
          if (cancel.isCancelled || _proc == null) break;
          _trafficBuf.addAll(chunk);
          if (_trafficBuf.length > 64 * 1024) _trafficBuf.removeRange(0, _trafficBuf.length - 4096);
          // 按行解析 JSON（流式，跨 chunk 的行由缓冲区拼接）
          while (true) {
            final nl = _trafficBuf.indexOf(0x0A); // '\n'
            if (nl < 0) break;
            final line = utf8.decode(_trafficBuf.sublist(0, nl)).trim();
            _trafficBuf.removeRange(0, nl + 1);
            if (line.isEmpty) continue;
            try {
              final obj = jsonDecode(line);
              if (obj is Map && obj['up'] is num && obj['down'] is num) {
                // 值即每秒增量字节 → 直接换算 MB/s
                _onTraffic?.call(
                  (obj['up'] as num) / 1024 / 1024,
                  (obj['down'] as num) / 1024 / 1024,
                );
              }
            } catch (_) {
              // 忽略无法解析的行
            }
          }
        }
      } catch (_) {
        // 流中断：稍后重连（内核仍在运行则继续尝试）
      }
      if (_proc == null || cancel.isCancelled) break;
      await Future.delayed(const Duration(seconds: 2));
    }
  }

  @override
  void dispose() {
    _trafficCancel?.cancel();
    _api.close(force: true);
    unawaited(stop());
  }
}
