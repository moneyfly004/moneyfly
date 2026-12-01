import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../models/models.dart';
import '../services/account_service.dart';
import '../services/app_log.dart';
import '../services/geo_lookup.dart';
import '../services/local_notify.dart';
import '../services/local_paths.dart';
import '../services/settings_store.dart';
import '../services/subscription_service.dart';
import '../services/speed_test_mode.dart';
import '../services/speed_tester.dart';
import 'geo_assets.dart';
import '../platform/elevation.dart';
import '../platform/mac_tun_helper.dart';
import 'speed_probe_kernel.dart';
import 'proxy_core_embedded.dart';
import 'proxy_core_cli.dart';
import 'mihomo_config.dart';
import 'gost_ws_relay.dart';
import 'system_proxy.dart';
import 'tun_failure.dart';
import '../../l10n/app_strings.dart';
import 'conn_error.dart';
export 'conn_error.dart';

enum HomeMode { smart, global, tun }

Map<String, dynamic> _buildConfigInIsolate(Map<String, dynamic> args) {
  final proxies = (args['proxies'] as List).cast<Map<String, dynamic>>();
  final nodes = proxies.map((m) => ProxyNode.fromClashMap(m)).toList();
  return MihomoConfigBuilder.build(
    nodes: nodes,
    selectedTag: args['selectedTag'] as String,
    smartMode: args['smartMode'] as bool,
    dns: args['dns'] as String,
    tunMode: args['tunMode'] as String,
    bypassLan: args['bypassLan'] as bool,
    localPort: (args['localPort'] as num?)?.toInt() ?? 2080,
    clashApiPort: (args['clashApiPort'] as num?)?.toInt() ?? 9090,
    geoReady: args['geoReady'] != false,
    logLevel: args['logLevel']?.toString() ?? 'warning',
    dnsMode: args['dnsMode']?.toString() ?? 'auto',
    tunStack: args['tunStack']?.toString() ?? 'gvisor',
    // 桌面：内核自己建 TUN 接口 + 推路由（无人注入 fd）；Android：路由由
    // VpnService 全量下发，必须 auto-route:false（见 MihomoConfigBuilder）
    tunAutoRoute: args['tunAutoRoute'] == true,
    // iOS：fd 由 PacketTunnel 扩展注入（socketpair 用户态桥）→ 生成器要关掉
    // Darwin 专属的 recvmsgx，否则内核建 TUN 时 setsockopt 失败、直接起不来
    tunFdInjected: args['tunFdInjected'] == true,
    // iOS：GEOSITE,cn 的建索引要 ~74MB 堆 → 换 .mrs 规则集（实测 +2MB）
    useMrsRuleSet: args['useMrsRuleSet'] == true,
    udpSkipCertVerify: args['udpSkipCertVerify'] != false,
    bypassDomains: (args['bypassDomains'] as List?)?.cast<String>() ?? const [],
    // 「必须走代理」名单（内置默认在生成器里，这里只传用户追加的）
    forceProxyDomains:
        (args['forceProxyDomains'] as List?)?.cast<String>() ?? const [],
    dnsNameservers:
        (args['dnsNameservers'] as List?)?.cast<String>() ?? const [],
    fakeIpFilterExtra:
        (args['fakeIpFilterExtra'] as List?)?.cast<String>() ?? const [],
    // socks+gost 中继端口由主 isolate 分配（ServerSocket），compute isolate
    // 只负责把端口写进配置
    gostRelayPorts: (args['gostRelayPorts'] as Map?)?.map(
      (k, v) => MapEntry(k.toString(), (v as num).toInt()),
    ),
    gostExcludeAddress:
        (args['gostExcludeAddress'] as List?)?.cast<String>() ?? const [],
  );
}

int _asPort(dynamic v, int fallback) {
  if (v is num) return v.toInt();
  final p = int.tryParse(v?.toString().trim() ?? '');
  return p ?? fallback;
}

enum _SwitchPolicy { none, best, auto }

enum ConnStatus {
  disconnected,
  disconnecting,
  testing,
  connecting,
  connected,
  reconnecting,
  error,
}

class SpeedSnapshot {
  const SpeedSnapshot({this.upMbps = 0, this.downMbps = 0});
  final double upMbps;
  final double downMbps;
}

abstract class ProxyCore {
  Future<void> start(Map<String, dynamic> config);

  Future<void> stop();

  Future<void> switchMode(bool smart);

  Future<void> switchNode(String tag);

  Future<int> testNodeDelay(
    String tag, {
    Duration timeout = const Duration(seconds: 5),
    String? url,
  });

  Future<void> setKernelLogLevel(String level) async {}

  bool get isRunning;

  String? get lastError;

  VoidCallback? get onUnexpectedExit;
  set onUnexpectedExit(VoidCallback? cb);

  void Function(double upMbps, double downMbps)? get onTraffic;
  set onTraffic(void Function(double upMbps, double downMbps)? cb);

  void dispose();

  Future<bool> checkAlive() async => isRunning;

  void onAppResumed() {}
}

class ProxyCoreFactory {
  static ProxyCore create() {
    // Android(VpnService) 与 iOS(NetworkExtension PacketTunnel) 共用同一实现：
    // 内核都是 gomobile 静态库，跑在系统提供的隧道里，由原生拿 tun fd 启动，
    // 控制面统一走 Clash API。原生通道契约同名同参。
    if (Platform.isAndroid || Platform.isIOS) return ProxyCoreEmbedded();
    return ProxyCoreCli();
  }
}

enum AutoConnectOutcome {
  started,

  disabled,

  alreadyTried,

  busy,

  noNodes,

  blocked,
}

enum CrashRecoveryAction { recover, giveUp }

CrashRecoveryAction decideCrashRecovery({
  required bool autoReconnect,
  required bool burst,
  required int reconnectCount,
  required int maxReconnect,
  required int kernelRecoverCount,
  required int maxKernelRecover,
}) {
  if (burst) return CrashRecoveryAction.giveUp;
  if (reconnectCount >= maxReconnect) return CrashRecoveryAction.giveUp;
  if (autoReconnect) return CrashRecoveryAction.recover;
  return kernelRecoverCount < maxKernelRecover
      ? CrashRecoveryAction.recover
      : CrashRecoveryAction.giveUp;
}

class ConnectionController extends ChangeNotifier {
  ConnectionController._() {
    _wireCore();
    // 订阅同步状态变化 → 转发给 UI；开始同步时顺手清掉上一会话残留的错误，
    // 免得刚登录时按钮下方挂着红色错误、让用户以为出错了
    SubscriptionService.instance.syncing.addListener(() {
      if (SubscriptionService.instance.syncing.value) {
        error = null;
        errorKind = ConnErrorKind.none;
      }
      notifyListeners();
    });
  }
  static final ConnectionController instance = ConnectionController._();

  ProxyCore _core = ProxyCoreFactory.create();

  @visibleForTesting
  void debugSetCore(ProxyCore core) {
    _core = core;
    _wireCore();
  }

  void _wireCore() {
    _core.onUnexpectedExit = onDisconnectedUnexpectedly;
    _core.onTraffic = _onTraffic;
  }

  ConnStatus status = ConnStatus.disconnected;
  List<ProxyNode> nodes = [];
  ProxyNode? current;
  String? error;

  ConnErrorKind errorKind = ConnErrorKind.none;

  static const defaultTestUrl = SettingsStore.defaultTestUrl;
  String testUrl = defaultTestUrl;

  SpeedTestMode speedTestMode = defaultSpeedTestMode;

  SpeedTestMode? lastSpeedTestMode;

  String? speedTestError;

  bool smartMode = true;

  String tunMode = 'off';

  bool get supportsTun => Platform.isWindows || Platform.isMacOS;

  bool get tunActive => supportsTun && tunMode == 'force';

  HomeMode get homeMode {
    if (tunActive) return HomeMode.tun;
    return smartMode ? HomeMode.smart : HomeMode.global;
  }

  bool switchingMode = false;

  bool autoTest = true;
  bool autoReconnect = true;
  String? lastSpeedTestTime;
  bool _modeUserSet = false;

  String? lockedCountry;

  String? pinnedTag;

  bool _tunStartupNormalized = false;

  @visibleForTesting
  void debugResetTunStartupNormalized() => _tunStartupNormalized = false;

  bool _selectionLoaded = false;

  Future<void> unlockSelection() async {
    final hadPin = pinnedTag;
    pinnedTag = null;
    lockedCountry = null;
    // 清除持久化：此后连接不再恢复旧节点/旧国家，走全局自动选优
    unawaited(_clearPersistedSelection());
    if (hadPin != null) {
      AppLog.conn('unpin node ($hadPin) → 全局自动选优');
    }
    notifyListeners();
    if (status == ConnStatus.connected && autoTest) {
      await _autoSpeedTestAndSwitch(_epoch, forceBest: true);
    }
  }

  Future<bool> switchCountry(String code) async {
    final cc = code.toUpperCase();
    final candidates = nodes
        .where((n) => (n.countryCode?.toUpperCase() ?? 'XX') == cc)
        .toList();
    if (candidates.isEmpty) return false;
    final best =
        SpeedTester.selectBest(candidates) ??
        candidates.firstWhere((n) => n.online, orElse: () => candidates.first);
    pinnedTag = null;
    lockedCountry = cc;
    unawaited(_persistCountry(cc, best));
    await _applyNodeSwitch(best);
    return true;
  }

  Future<void> _enqueueSettingsWrite(
    void Function(Map<String, dynamic>) mutate,
  ) async {
    try {
      await SettingsStore.instance.update(mutate);
    } catch (_) {}
  }

  Future<void> _persistSelection(ProxyNode node) => _enqueueSettingsWrite((s) {
    s['lastSelectedTag'] = node.tag;
    s['pinTag'] = node.tag;
    s.remove('lockCountry');
  });

  Future<void> _persistCountry(String code, ProxyNode node) =>
      _enqueueSettingsWrite((s) {
        s['lastSelectedTag'] = node.tag;
        s['lockCountry'] = code;
        s.remove('pinTag');
      });

  Future<void> _clearPersistedSelection() => _enqueueSettingsWrite((s) {
    s.remove('lastSelectedTag');
    s.remove('pinTag');
    s.remove('lockCountry');
  });

  Future<ProxyNode?> _restoreSelection(List<ProxyNode> list) async {
    final pin = pinnedTag;
    if (pin != null && pin.isNotEmpty) {
      for (final n in list) {
        if (n.tag == pin) return n;
      }
      // 固定节点已下架：解除固定，否则会一直连不上或连到不存在的线路
      AppLog.conn('pinned node gone from subscription: $pin → 解除固定');
      pinnedTag = null;
      unawaited(_clearPersistedSelection());
    }
    final cc = lockedCountry;
    if (cc != null && cc.isNotEmpty) {
      final remembered = await _restoreLastSelection(list);
      if (remembered != null &&
          (remembered.countryCode?.toUpperCase() ?? 'XX') == cc) {
        return remembered;
      }
      final candidates = list
          .where((n) => (n.countryCode?.toUpperCase() ?? 'XX') == cc)
          .toList();
      if (candidates.isNotEmpty) {
        return SpeedTester.selectBest(candidates) ?? candidates.first;
      }
      lockedCountry = null;
      unawaited(_clearPersistedSelection());
    }
    return _restoreLastSelection(list);
  }

  Future<ProxyNode?> _restoreLastSelection(List<ProxyNode> list) async {
    try {
      final s = await SettingsStore.instance.load();
      final tag = s['lastSelectedTag']?.toString();
      if (tag == null || tag.isEmpty) return null;
      for (final n in list) {
        if (n.tag == tag) return n;
      }
    } catch (_) {}
    return null;
  }

  bool speedTesting = false;

  bool get syncingSubscription => SubscriptionService.instance.syncing.value;
  @visibleForTesting
  void setSyncingForTest(bool v) {
    SubscriptionService.instance.syncing.value = v;
    notifyListeners();
  }

  double upSpeedMbps = 0;
  double downSpeedMbps = 0;

  // ---- 速率历史(首页迷你趋势曲线,最近 ~60s,1s 采样)----
  static const historyMax = 60;
  final List<double> upHistory = [];
  final List<double> downHistory = [];

  // ---- 会话统计(首页「已连接时长/本次流量」)----
  DateTime? connectedAt;
  double sessionUpMB = 0; // 本次连接累计上行(MB,1s 采样近似)
  double sessionDownMB = 0;
  String get sessionUptime {
    final t = connectedAt;
    if (t == null) return '';
    final d = DateTime.now().difference(t);
    final h = d.inHours.toString().padLeft(2, '0');
    final m = (d.inMinutes % 60).toString().padLeft(2, '0');
    final sec = (d.inSeconds % 60).toString().padLeft(2, '0');
    return '$h:$m:$sec';
  }

  final ValueNotifier<SpeedSnapshot> speedNotifier = ValueNotifier(
    const SpeedSnapshot(),
  );

  String? realCountry;
  bool realCountryFailed = false;
  int _geoEpoch = 0;

  Future<void> refreshRealCountry({bool force = false}) async {
    if (status != ConnStatus.connected) return;
    final epoch = ++_geoEpoch; // 本次代次；被后续调用超越即作废
    if (realCountryFailed) {
      realCountryFailed = false;
      notifyListeners(); // 失败态回到「检测中…」（点按重试的即时反馈）
    }
    for (var attempt = 0; attempt < 3; attempt++) {
      if (epoch != _geoEpoch || status != ConnStatus.connected) return;
      String? code;
      try {
        code = await GeoLookupService.instance.lookupViaProxy(force: force);
      } catch (_) {
        code = null; // 定位失败静默，走重试
      }
      // 仅当仍是最新一次请求、且仍连接时才写入：避免旧的慢请求覆盖新国家，
      // 也避免切国家后被 10 分钟缓存的旧值回填
      if (epoch != _geoEpoch || status != ConnStatus.connected) return;
      if (code != null) {
        realCountry = code;
        notifyListeners();
        return;
      }
      if (attempt < 2) await Future.delayed(const Duration(seconds: 3));
    }
    if (epoch == _geoEpoch && status == ConnStatus.connected) {
      realCountryFailed = true;
      // 三次都失败 → 用「内核测速当前节点」做交叉判据，把原因说清楚：
      //  - 节点测速也失败 → 基本可判定当前节点不可用（客户反馈里满屏 TLS 握手
      //    被中断，多半就是这种情况：出口定位三个源全挂 + 节点本身连不出）
      //  - 节点测速正常 → 节点可用，属目标站点/链路侧问题，不该误报成连接故障
      var nodeOk = false;
      if (current != null) {
        try {
          final ms = await _core.testNodeDelay(current!.tag, url: testUrl);
          nodeOk = mfLatencyUsable(ms);
        } catch (_) {}
      }
      final detail = GeoLookupService.instance.lastFailureDetail;
      if (nodeOk) {
        AppLog.log('GEO', '出口定位失败但节点测速正常（${current?.tag}）：$detail');
      } else {
        AppLog.error('节点疑似不可用：出口定位与节点测速均失败（${current?.tag}）：$detail');
      }
      notifyListeners();
    }
  }

  void applySettings(Map<String, dynamic> s) {
    // 首次加载时恢复持久化的「固定节点 / 锁定国家」（之后以内存态为准，
    // 避免设置变更把用户刚做的选择覆盖回去）
    if (!_selectionLoaded) {
      _selectionLoaded = true;
      final pin = s['pinTag']?.toString() ?? '';
      final lock = s['lockCountry']?.toString() ?? '';
      if (pin.isNotEmpty) {
        pinnedTag = pin;
      } else if (lock.isNotEmpty) {
        lockedCountry = lock.toUpperCase();
      }
    }
    if (s['autoTest'] is bool) autoTest = s['autoTest'] as bool;
    if (s['autoReconnect'] is bool) autoReconnect = s['autoReconnect'] as bool;
    final u = s['testUrl']?.toString();
    if (u != null && u.trim().isNotEmpty) testUrl = u.trim();
    // 测速方式：缺 key / 值损坏一律回落内核测速（parseSpeedTestMode 的策略）。
    // 方式**变了**就把列表里旧方式测出的延迟全部清掉 —— 内核测速与 TCP
    // 测速的数字不可比，混在一起展示等于骗用户（例如切到内核测速后，
    // 界面上仍留着 TCP 给假阳性节点的「12ms」）。
    final mode = parseSpeedTestMode(s['speedTestMode']);
    if (mode != speedTestMode) {
      final hadLatency = nodes.any((n) => n.latencyMs >= 0);
      speedTestMode = mode;
      lastSpeedTestMode = null;
      lastSpeedTestTime = null;
      speedTestError = null;
      if (hadLatency) {
        for (final n in nodes) {
          n.latencyMs = -1;
        }
        AppLog.log('SPEED', '测速方式切换为 ${speedTestModeKey(mode)}，已清空旧延迟');
      }
    }
    // 「为 TUN 提权重启」进来的实例：命令行带标记 → 直接按 TUN 续连处理，
    // 不依赖设置写入是否抢在退出前落盘（两条链路互为兜底）。
    if (Platform.isWindows &&
        Platform.executableArguments.contains('--admin-restart-for-tun')) {
      s = {...s, 'tunMode': 'force', 'pendingTunConnect': true};
    }
    // TUN 策略：桌面读设置；移动端恒为 auto（没有「关闭 TUN」语义）。
    // 启动第一次：除非是提权重启后的续连（pendingTunConnect），否则把上次
    // 残留的 force 归一化成 off —— 打开软件默认停在「智能模式」。
    // 命令行标记（提权重启）等价于「用户刚刚点过 TUN 并同意提权」：即使设置
    // 写入没抢到，也要自动续连一次。
    final adminRestartForTun =
        Platform.isWindows &&
        Platform.executableArguments.contains('--admin-restart-for-tun');
    final pendingTun = s['pendingTunConnect'] == true || adminRestartForTun;
    final rawTun = (Platform.isAndroid || Platform.isIOS)
        ? 'auto'
        : (s['tunMode']?.toString() ?? 'off');
    var tunFromSettings = rawTun;
    if (!_tunStartupNormalized) {
      _tunStartupNormalized = true;
      if (rawTun == 'force' && !pendingTun) {
        tunFromSettings = 'off';
        unawaited(_enqueueSettingsWrite((m) => m['tunMode'] = 'off'));
        AppLog.log('APP', '启动归一化：上次的强制 TUN 已重置为智能模式');
      }
    }
    if (tunFromSettings != tunMode) tunMode = tunFromSettings;
    // 仅在用户未手动切过模式时应用 defaultMode，避免首页选择被设置页静默重置
    if (!_modeUserSet) {
      if (s['defaultMode'] == 'global') {
        smartMode = false;
      } else if (s['defaultMode'] == 'smart') {
        smartMode = true;
      }
    }
    notifyListeners();
  }

  void setAutoTest(bool v) {
    autoTest = v;
    notifyListeners();
    // 合并持久化：走全局单写队列 update()（在最新值上只改 autoTest 一个键），
    // 不再 load→save 整份快照回写 —— 否则与其它写者并发时会覆盖它们刚写入的
    // 字段（如 lastSelectedTag），正是 SettingsStore 注释警告的丢字段场景。
    unawaited(_enqueueSettingsWrite((s) => s['autoTest'] = v));
  }

  Timer? _reconnectTimer;
  Timer? _bgTestTimer;
  Timer? _wakeLockTimer;
  int _reconnectCount = 0;
  int _epoch = 0;
  bool _autoConnectTried = false;

  @visibleForTesting
  void debugResetAutoConnectLatch() => _autoConnectTried = false;

  int _maxReconnect = 3;

  Timer? _stableResetTimer;
  static const _stableResetAfter = Duration(seconds: 60);

  final List<DateTime> _unexpectedExitAt = [];
  static const _exitWindow = Duration(minutes: 10);
  static const _exitBurstLimit = 5;

  int _kernelRecoverCount = 0;

  bool _crashRecoveryChain = false;

  static const _maxKernelRecover = 3;

  bool get _autoRetryAllowed =>
      decideCrashRecovery(
        autoReconnect: autoReconnect,
        burst: false,
        reconnectCount: _reconnectCount,
        maxReconnect: _maxReconnect,
        kernelRecoverCount: _kernelRecoverCount,
        maxKernelRecover: _maxKernelRecover,
      ) ==
      CrashRecoveryAction.recover;

  Future<String?> _geoWorkDir() async {
    if (Platform.isAndroid || Platform.isIOS) {
      final support = await LocalPaths.supportDir(); // Android = filesDir
      if (support == null) return null;
      return '${support.path}/work';
    }
    return ProxyCoreCli.workDir;
  }

  Future<void> loadNodes(List<ProxyNode> list) async {
    nodes = _carryMeasuredLatency(list, nodes);
    _dropPinIfNodeGone();
    _retargetCurrent();
    notifyListeners();
  }

  void _retargetCurrent() {
    final c = current;
    if (c == null) return;
    for (final n in nodes) {
      if (n.tag == c.tag) {
        current = n;
        return;
      }
    }
    current = null;
    _dropLockIfCountryGone();
  }

  void _dropPinIfNodeGone() {
    final pin = pinnedTag;
    if (pin == null) return;
    if (!nodes.any((n) => n.tag == pin)) {
      pinnedTag = null;
      unawaited(_clearPersistedSelection());
      AppLog.conn('pinned node gone: $pin → 解除固定');
    }
  }

  void _dropLockIfCountryGone() {
    final lc = lockedCountry;
    if (lc == null) return;
    if (!nodes.any((n) => (n.countryCode?.toUpperCase() ?? 'XX') == lc)) {
      lockedCountry = null;
    }
  }

  List<ProxyNode> _carryMeasuredLatency(
    List<ProxyNode> fresh,
    List<ProxyNode> prev,
  ) {
    if (fresh.isEmpty || prev.isEmpty) return fresh;
    final prevByTag = <String, ProxyNode>{for (final n in prev) n.tag: n};
    for (final n in fresh) {
      if (n.latencyMs >= 0) continue;
      final old = prevByTag[n.tag];
      if (old != null && old.latencyMs >= 0) n.latencyMs = old.latencyMs;
    }
    return fresh;
  }

  Future<void> applySubscriptionNodes(List<ProxyNode> fresh) async {
    if (fresh.isEmpty) {
      final acc = AccountService.instance;
      if (acc.loaded && acc.isConnectionBlocked) {
        nodes = [];
        current = null;
        lockedCountry = null; // 受限清空：同时解除失效的国家锁
        notifyListeners();
      }
      return;
    }
    if (status == ConnStatus.connecting ||
        status == ConnStatus.testing ||
        status == ConnStatus.reconnecting ||
        status == ConnStatus.disconnecting) {
      return;
    }
    if (status == ConnStatus.connected &&
        current != null &&
        !fresh.any((n) => n.tag == current!.tag)) {
      return;
    }
    await loadNodes(fresh);
  }

  Future<AutoConnectOutcome> autoConnectIfEnabled() async {
    if (_autoConnectTried) return AutoConnectOutcome.alreadyTried;
    if (status != ConnStatus.disconnected) {
      // 已经在连接/已连接：启动自动连接的目标已达成（用户手动连的也一样）
      _autoConnectTried = true;
      return AutoConnectOutcome.busy;
    }
    _autoConnectTried = true; // 占位（下面有 await，必须先占）
    final s = await SettingsStore.instance.load();
    // 「以管理员身份重启」之后的一次性标记：用户点 TUN 时已经表达过连接意图，
    // 重启后的新实例不该等他再点一次连接（Clash Party 用命令行参数做同一件事）。
    final pendingTun = s['pendingTunConnect'] == true;
    if (pendingTun) {
      // 必须是 await：标记不落盘就被重复消费，每次启动都会再连一次；
      // 而且串行写队列未完成时紧接着的 load() 还会读到旧值（单测实测）。
      await _enqueueSettingsWrite((m) => m.remove('pendingTunConnect'));
    }
    if (s['autoConnect'] != true && !pendingTun) {
      // 开关关且不是提权重启后的续连：绝不连接，本次启动不用再看第二次
      return AutoConnectOutcome.disabled;
    }
    // 账号门禁：到期 / 设备满 / 被禁用 / 未开通 —— 与手动连接同一道拦截。
    // 不发起建连（connect() 的同一道门也只落到同一句文案），但**必须有可见
    // 结果**：文案落到 error（首页错误区可见），首页另有受限横幅带 CTA。
    final acc = AccountService.instance;
    if (acc.loaded && acc.isConnectionBlocked) {
      status = ConnStatus.disconnected;
      error = acc.blockText;
      errorKind = ConnErrorKind.none;
      notifyListeners();
      return AutoConnectOutcome.blocked;
    }
    if (nodes.isEmpty) {
      // 没有可用线路：不消费门闩 —— 线路到位后（订阅重试成功 / 回前台读到
      // 磁盘缓存）仍要补一次自动连接；用户可见的「为什么没连上」由订阅链路
      // 的提示给出（断网/订阅为空/被踢）。
      _autoConnectTried = false;
      return AutoConnectOutcome.noNodes;
    }
    await connect();
    return AutoConnectOutcome.started;
  }

  void _acquireWakeLock() {
    if (!Platform.isAndroid) return;
    _wakeLockTimer?.cancel();
    try {
      WakelockPlus.enable();
    } catch (_) {}
    _wakeLockTimer = Timer(const Duration(seconds: 5), _releaseWakeLock);
  }

  void _releaseWakeLock() {
    _wakeLockTimer?.cancel();
    _wakeLockTimer = null;
    if (!Platform.isAndroid) return;
    try {
      WakelockPlus.disable();
    } catch (_) {}
  }

  Future<void> connect({
    bool runSpeedTest = true,
    bool fromReconnect = false,
  }) async {
    // 收掉「测速专用内核」（若有）：真连接期间内核测速直接复用连接中的内核，
    // 临时探测实例没有存在意义，留着白占内存与一个 socket 端口。
    unawaited(SpeedProbeKernel.instance.stop());
    // 账号门禁：到期 / 设备满 / 被禁用 / 未开通 —— 一律不允许建立 VPN。
    // 放在最前，自动连接、断线重连、首页点连接都走同一道拦截；
    // 会话内已判定过（AccountService.loaded）才生效，内核 e2e 直连不受影响。
    final acc = AccountService.instance;
    if (acc.loaded && acc.isConnectionBlocked) {
      status = ConnStatus.disconnected;
      error = acc.blockText;
      errorKind = ConnErrorKind.none;
      notifyListeners();
      return;
    }
    // 已在连接/重连中时忽略新的连接请求（重连自身的入口除外）：
    // 否则两次 connect() 会并发推进到内核启动（epoch 只能事后作废，拦不住双开），
    // 造成双开内核、_proc 被覆盖、失去跟踪的孤儿占死端口。
    if (!fromReconnect &&
        (status == ConnStatus.connecting ||
            status == ConnStatus.reconnecting)) {
      return;
    }
    if (nodes.isEmpty) {
      // 订阅正在同步（刚登录/刚刷新）→ 这是过程不是错误，由 UI 显示同步中
      if (syncingSubscription) {
        status = ConnStatus.disconnected;
        error = null;
        errorKind = ConnErrorKind.none;
        notifyListeners();
        return;
      }
      error = AppStrings.t('no_available_nodes');
      errorKind = ConnErrorKind.none;
      notifyListeners();
      return;
    }
    // 已连接时再次触发连接（首页「重新测速」「自动最优」）＝仅重新测速选优，
    // 不重启内核 —— 否则 start() 抛「内核已在运行」，误置错误态并还原系统代理，
    // 造成内核仍在运行但系统流量中断。
    if (status == ConnStatus.connected && _core.isRunning) {
      await retest();
      return;
    }
    final epoch = ++_epoch;
    _reconnectTimer?.cancel();
    // 用户手动发起的连接（含启动自动连接）：上一轮崩溃自愈链作废，额度重置 ——
    // 否则「连着崩三次后用户自己点了一次连接」会带着已耗尽的额度继续算账。
    if (!fromReconnect) {
      _crashRecoveryChain = false;
      _kernelRecoverCount = 0;
    }
    // 等待上一次断开(内核停止)真正完成，再启动新内核 —— 避免
    // disconnect 的 stop() 与本次 start() 并发：旧 stop 的
    // POST /shutdown / 系统代理 restore 可能误关刚就绪的新内核/新代理
    final pendingStop = _stopInFlight;
    if (pendingStop != null) {
      try {
        await pendingStop;
      } catch (_) {}
    }
    // 重连时确保旧内核已停干净（上次 start 可能半途失败留下残留进程）
    if (_core.isRunning) {
      try {
        await _core.stop();
      } catch (e) {
        AppLog.error('stop stale kernel failed: $e');
      }
    }
    // 从设置读取内核启动参数。smartMode / autoTest / autoReconnect 是运行时
    // 状态（启动时 applySettings 同步、设置页/首页开关即时更新），连接时不再
    // 用 defaultMode 覆盖，避免用户在首页的选择被静默重置。
    final settings = await SettingsStore.instance.load();
    final dns = settings['dns']?.toString() ?? '223.5.5.5';
    // 本机代理监听端口（设置页可改，默认 2080）：mixed 入站 + 系统代理共同指向
    final localPort = _asPort(settings['localPort'], 2080);
    // Clash API 端口（设置页可改，默认 9090）：内核管理通道（切节点/测速/流量）
    final clashApiPort = _asPort(settings['clashApiPort'], 9090);
    // 测速探测地址（设置页可改，默认 gstatic 204）
    final u = settings['testUrl']?.toString();
    if (u != null && u.trim().isNotEmpty) testUrl = u.trim();
    // 桌面端（macOS/Windows）默认「仅系统代理」：TUN 需要 root 权限，
    // 默认开启会导致用户一点连接就失败（operation not permitted）；
    // Android 默认「TUN + 系统代理双通道」：VpnService 授权后 TUN 接管全部流量。
    final defaultTunMode = (Platform.isAndroid || Platform.isIOS)
        ? 'auto'
        : 'off';
    // Android 必须走 TUN：平台没有桌面那种「系统代理」机制，若用户曾把
    // tunMode 设成 off，连接后内核只监听本地 mixed 端口、App 流量根本不进
    // 隧道 —— 表现为「已连接但没网」。移动端强制 auto。
    final effectiveTunMode = (Platform.isAndroid || Platform.isIOS)
        ? 'auto'
        : (settings['tunMode']?.toString() ?? defaultTunMode);
    final tunMode = effectiveTunMode;
    final bypassLan = settings['bypassLan'] != false;
    final intervalMin = (settings['testIntervalMin'] as num?)?.toInt() ?? 30;
    // 自动重连次数上限：读设置（旧实现硬编码 3，用户改了不生效）
    _maxReconnect = ((settings['reconnectTimes'] as num?)?.toInt() ?? 3).clamp(
      1,
      10,
    );
    if (epoch != _epoch) return;

    status = ConnStatus.connecting;
    error = null;
    errorKind = ConnErrorKind.none;
    _acquireWakeLock();
    notifyListeners();

    // 选连接节点：优先恢复「上次手动选择的节点」（跨重启/断开重连都保持
    // 固定国家不跳）→ 其次延迟最优 → 再次首个在线节点兜底。
    if (current == null) {
      final remembered = await _restoreSelection(nodes);
      if (remembered != null) {
        current = remembered;
        // 固定节点：不设国家锁（固定是最强约束，自动逻辑一律不动它）；
        // 否则恢复后继续锁定该国家：后台测速/自动选优只在该国范围，绝不乱跳
        if (pinnedTag == null) {
          lockedCountry ??= remembered.countryCode;
        }
      }
    }
    final best = SpeedTester.selectBest(nodes);
    current ??=
        best ?? nodes.firstWhere((n) => n.online, orElse: () => nodes.first);
    if (epoch != _epoch) return;
    if (current == null) {
      status = ConnStatus.error;
      error = AppStrings.t('all_nodes_offline');
      errorKind = ConnErrorKind.none;
      notifyListeners();
      return;
    }

    try {
      if (epoch != _epoch) return;
      // 离线 Geo 数据落盘（智能模式 CN 分流）：
      // - 桌面端：落到内核 workDir（mihomo -d 默认文件名加载）
      // - Android：落到 filesDir/work（与 VpnService 同一内核目录；原生层的
      //   assets 复制保留为启动兜底，此处 Dart 幂等复制为准，保证就绪状态
      //   真实可判）
      // 数据源是打包进 App 的 assets/rules/*（CI 构建时下载），这里是本地
      // 复制、零网络；落盘失败（内置文件缺失/IO 异常）→ geoReady=false →
      // 智能规则降级为全代理：内核不会因缺文件联网下载 geo，启动不被网络
      // 拖慢、不会失败。
      // iOS：geo 数据随 PacketTunnel 扩展 bundle 分发，由扩展在启动时复制进
      // 自己的可写目录（App 写不进扩展容器，扩展也读不到 App 容器）→ 这里不落盘、
      // 直接视为就绪。若因落盘失败置 false，生成配置会降级掉 GEOSITE/GEOIP
      // 规则，智能分流就没了。
      final geoReady = Platform.isIOS
          ? true
          : await GeoAssets.materialize(preferDir: await _geoWorkDir());
      if (epoch != _epoch) return;
      // socks+gost（Anycast）节点没有可直连的 socks5：必须在生成配置前把
      // ws-socks5 中继起起来，配置里的 socks5 端口才是活的。启动失败时该节点
      // 会被生成器跳过（其余节点照常连接）。
      var gostRelayPorts = const <String, int>{};
      if (nodes.any(GostWsRelay.isGost)) {
        try {
          gostRelayPorts = await GostWsRelay.instance.startAll(nodes);
        } catch (e) {
          AppLog.error('gost relay startAll 失败：$e');
        }
        if (epoch != _epoch) return;
      }
      final cfg = await compute(_buildConfigInIsolate, {
        'proxies': [for (final n in nodes) n.raw],
        'selectedTag': current!.tag,
        'smartMode': smartMode,
        'dns': dns,
        'tunMode': tunMode,
        'bypassLan': bypassLan,
        'localPort': localPort,
        'clashApiPort': clashApiPort,
        'geoReady': geoReady,
        'logLevel': settings['kernelLogLevel']?.toString() ?? 'warning',
        'dnsMode': settings['dnsMode']?.toString() ?? 'auto',
        'tunStack': settings['tunStack']?.toString() ?? 'gvisor',
        'tunAutoRoute': !(Platform.isAndroid || Platform.isIOS),
        // iOS 走「扩展注入 fd + socketpair 桥」，必须关 recvmsgx（见生成器注释）；
        // Android 是 Linux 侧 tun 实现、桌面由内核自建接口，都不需要
        'tunFdInjected': Platform.isIOS,
        // iOS：用 .mrs 规则集替代 GEOSITE,cn —— 后者启动期要 ~74MB 堆，
        // 超过 iOS 扩展内存上限会被系统直接杀掉（见 useMrsRuleSet 注释）
        'useMrsRuleSet': Platform.isIOS,
        'udpSkipCertVerify': settings['udpSkipCertVerify'] != false,
        'bypassDomains':
            (settings['bypassDomains'] as List?)?.cast<String>() ?? const [],
        'forceProxyDomains':
            (settings['forceProxyDomains'] as List?)?.cast<String>() ??
            const [],
        'dnsNameservers':
            (settings['dnsNameservers'] as List?)?.cast<String>() ?? const [],
        'fakeIpFilterExtra':
            (settings['fakeIpFilterExtra'] as List?)?.cast<String>() ??
            const [],
        'gostRelayPorts': gostRelayPorts,
        'gostExcludeAddress': GostWsRelay.instance.excludeAddresses,
      });
      await _core.start(cfg);
      if (epoch != _epoch) {
        // 连接建立期间用户已断开/发起新连接：内核此刻才起来，若直接 return
        // 会残留一个「在跑但 UI 显示已断开」的孤儿内核（流量仍走、再连报
        // 「内核已在运行」）。必须立刻停掉。
        unawaited(_core.stop());
        return;
      }
      status = ConnStatus.connected;
      connectedAt = DateTime.now();
      // 不立刻清零重连计数：只有稳定存活够久才算「真的连上了」，才允许把
      // 计数归零（见 _stableResetTimer 说明）
      _stableResetTimer?.cancel();
      _stableResetTimer = Timer(_stableResetAfter, () {
        // 稳定存活够久才算「真的连上了」→ 重连/崩溃自愈计数一并归零
        // （否则「能启动但几十秒后必崩」的内核会被计数逐步耗尽额度）
        _reconnectCount = 0;
        _kernelRecoverCount = 0;
        _crashRecoveryChain = false;
      });
      sessionUpMB = 0;
      sessionDownMB = 0;
      AppLog.conn('connected via ${current?.tag} (${current?.type})');
      // 内核就绪后回放一次「当前节点」到对应组（select=智能 / GLOBAL=全局）：
      // - 全局模式：内核内置 GLOBAL 组默认选中 proxies 首个节点，与用户预选
      //   (可能在列表中间)不一致 → 出口跳到别的线路，必须回放纠正；
      // - 智能模式：connect 期间(connecting 窗口)用户切换了节点只改了 current，
      //   内核 select 组仍是配置默认项，同样回放纠正 → 「选了谁就走谁」。
      if (current != null) {
        try {
          await _core.switchNode(current!.tag);
        } catch (_) {
          // 组指向失败不阻塞连接(自动测速/手动切换可再纠正)
        }
      }
      // 后台测速：不阻塞连接，完成后在同国范围内择优。
      // forceBest:false —— 尊重用户已选节点/已锁国家：当前节点在线且未明显
      // 劣化（<100ms）就不切换，避免「刚手动选的节点被无条件换掉→出口 IP
      // 跳动」；若用户从未选择过，current 即全局最优，行为与原先一致。
      if (runSpeedTest && autoTest) {
        unawaited(_autoSpeedTestAndSwitch(epoch, forceBest: false));
      }
      _startBackgroundTest(intervalMin);
      unawaited(refreshRealCountry(force: true)); // 实测真实出口国家（新隧道，强制重查）
    } catch (e) {
      if (epoch != _epoch) return;
      _releaseWakeLock();
      status = ConnStatus.error;
      AppLog.error('connect failed: $e');
      final TypedConnError? typedErr = e is TypedConnError ? e : null;
      errorKind = typedErr?.kind ?? ConnErrorKind.unknown;
      // StateError('内核已在运行') 是内部并发守卫触发的英文串（Bad state: ...），
      // 不该直接展示给用户；转成可读文案。
      // TUN 启动失败：按分类给出**可执行**的提示（提权 / 网卡冲突 / 驱动被拦），
      // 并把内核尾部日志落到日志中心 —— 比一句万能的「请以管理员身份运行」有用。
      final tunErr = e is TunStartException ? e : null;
      var errMsg = tunErr != null
          ? _tunFailureMessage(tunErr.failure)
          : (typedErr?.message ??
                (e is UnsupportedError
                    ? _core.lastError ?? e.message
                    : (e is StateError
                          ? AppStrings.t('kernel_busy')
                          : e.toString())));
      if (tunErr != null) {
        AppLog.error('[TUN] 启动失败（${tunErr.failure.name}）：${tunErr.tail}');
      }
      // 桌面 TUN 的权限提示兜底：只匹配**真正的权限类文本**。
      // 旧实现在这里还带一个 `'tun'` 子串 —— 任何提到 tun 的错误都会被改写成
      // 「需要管理员权限」，把「网卡冲突 / 驱动被拦」这类真因掩盖掉。
      if (tunErr == null &&
          typedErr == null &&
          (Platform.isMacOS || Platform.isWindows) &&
          (tunMode == 'force' || tunMode == 'auto')) {
        final errLower = errMsg?.toLowerCase() ?? '';
        if (errLower.contains('permission') ||
            errLower.contains('operation not permitted') ||
            errLower.contains('access is denied') ||
            errLower.contains('access denied')) {
          errMsg = Platform.isMacOS
              ? AppStrings.t('tun_need_admin_mac')
              : AppStrings.t('tun_need_admin_win');
        }
      }
      error = errMsg;
      // 注意：这里不再手动 restore 系统代理 —— 代理生命周期绑定内核
      // 启停（ProxyCoreCli.start/stop），且失败路径的异步 restore 可能与
      // 下一次重连成功后的 apply 交错，出现「已连接但系统代理被误关」；
      // 系统代理异常时由连接期的保活巡检自动恢复（见 SystemProxyManager）。
      // 重连链不中断：重连发起的连接失败 → 继续调度下一次重试（上限取自
      // 设置 reconnectTimes；内核崩溃自愈链在 autoReconnect 关闭时用自愈额度，
      // 见 [_autoRetryAllowed]）。例外：**确定性**失败不重试 ——
      //  - TUN 权限类失败：进程不可能运行中拿到管理员权限；
      //  - Android 多用户/分身空间拦截（androidMultiUserBlocked）：普通 App 不可能
      //    拿到 INTERACT_ACROSS_USERS，用户不换空间就永远失败（线上日志里连续
      //    3 次、每次白等 20s 就是这个）。
      if (fromReconnect &&
          _autoRetryAllowed &&
          errorKind != ConnErrorKind.androidMultiUserBlocked &&
          (tunErr == null || isRetryableTunFailure(tunErr.failure))) {
        _scheduleReconnect();
      }
    }
    notifyListeners();
  }

  Future<List<ProxyNode>> testAllNodes(
    List<ProxyNode> list, {
    void Function(int done, int total)? onProgress,
    void Function(String tag, int latencyMs, bool online)? onEach,
    bool Function()? shouldStop,
  }) async {
    if (speedTestMode == SpeedTestMode.tcp) {
      return SpeedTester.instance.testAll(
        list,
        onProgress: onProgress,
        onEach: onEach,
        shouldStop: shouldStop,
      );
    }
    if (status == ConnStatus.connected && _core.isRunning) {
      return _testViaKernel(
        list,
        onProgress: onProgress,
        onEach: onEach,
        shouldStop: shouldStop,
      );
    }
    return _testViaProbeKernel(
      list,
      onProgress: onProgress,
      onEach: onEach,
      shouldStop: shouldStop,
    );
  }

  Future<List<ProxyNode>> _testViaProbeKernel(
    List<ProxyNode> nodes, {
    void Function(int done, int total)? onProgress,
    void Function(String tag, int latencyMs, bool online)? onEach,
    bool Function()? shouldStop,
  }) async {
    if (nodes.isEmpty) return nodes;
    await SpeedProbeKernel.instance.ensureStarted(nodes);
    // 取消条件 = 上层的取消 + 本轮 epoch 失效（用户点了连接/断开：
    // connect() 会在开始处收掉探测内核，此刻在途的探测结果必须**作废**，
    // 否则会把「内核已被收掉」误记成「节点不可用」）。
    final probeEpoch = _epoch;
    // startedRunning 用「启动后是否真的在跑」做基线：只有**本来在跑、
    // 中途被收掉**才算取消（真的取消了就别再回填）；否则（例如测试注入的
    // 延迟桩）不该被当成取消。
    final startedRunning = SpeedProbeKernel.instance.isRunning;
    bool cancelled() =>
        (shouldStop?.call() ?? false) ||
        probeEpoch != _epoch ||
        (startedRunning && !SpeedProbeKernel.instance.isRunning);
    return _delayAllViaKernel(
      nodes,
      (tag) => SpeedProbeKernel.instance.testDelay(
        tag,
        timeout: speedTestTimeout,
        url: testUrl,
      ),
      onProgress: onProgress,
      onEach: onEach,
      shouldStop: cancelled,
    );
  }

  static const speedTestTimeout = Duration(seconds: 5);

  Future<List<ProxyNode>> _delayAllViaKernel(
    List<ProxyNode> nodes,
    Future<int> Function(String tag) probe, {
    void Function(int done, int total)? onProgress,
    void Function(String tag, int latencyMs, bool online)? onEach,
    bool Function()? shouldStop,
  }) async {
    final result = [for (final n in nodes) n.clone()];
    var nextIdx = 0;
    var done = 0;
    const maxConcurrent = 16;

    Future<void> worker() async {
      while (true) {
        // 用户中途发起新一轮测速 → 立即收尾（不再发新的探测请求）
        if (shouldStop != null && shouldStop()) break;
        final idx = nextIdx;
        if (idx >= result.length) break;
        nextIdx++;
        final tag = result[idx].tag;
        // 面板展示性伪节点（📢官网/💬客服 之类 server=baidu.com 的占位项）
        // 不是真节点：订阅解析阶段（SubscriptionService._nodesFromYamlMap）
        // 已把它们滤掉，正常路径到不了这里；这里是防御性兜底 —— 一旦有人
        // 从别的入口塞进来，也跳过并清零，绝不给它编一个延迟
        // （内核里没有这条 proxy，delay 会 404）。
        if (isPanelPseudoNode(tag, result[idx].server)) {
          result[idx].latencyMs = -1;
          done++;
          onProgress?.call(done, result.length);
          onEach?.call(tag, -1, true);
          continue;
        }
        final ms = await probe(tag);
        // 探测期间被取代（用户点了连接/断开、或用户又发起新一轮测速）：
        // 本次结果作废且**不回填** —— 绝不能把一次被打断的探测记成「节点不可用」。
        if (shouldStop != null && shouldStop()) break;
        result[idx].latencyMs = ms;
        result[idx].online = mfLatencyUsable(ms);
        done++;
        onProgress?.call(done, result.length);
        onEach?.call(tag, ms, mfLatencyUsable(ms));
      }
    }

    final count = result.length < maxConcurrent ? result.length : maxConcurrent;
    await Future.wait(List.generate(count, (_) => worker()));
    return result;
  }

  Future<List<ProxyNode>> _testViaKernel(
    List<ProxyNode> nodes, {
    void Function(int done, int total)? onProgress,
    void Function(String tag, int latencyMs, bool online)? onEach,
    bool Function()? shouldStop,
  }) async {
    if (nodes.isEmpty) return nodes;
    return _delayAllViaKernel(
      nodes,
      (tag) =>
          _core.testNodeDelay(tag, timeout: speedTestTimeout, url: testUrl),
      onProgress: onProgress,
      onEach: onEach,
      shouldStop: shouldStop,
    );
  }

  Future<void>? _speedTestInFlight;

  int _speedTestGen = 0;

  Future<int> speedTest({
    Set<String>? tags,
    bool switchToBest = true,
    bool userInitiated = true,
    void Function(int done, int total)? onProgress,
  }) async {
    if (nodes.isEmpty) return 0;
    final running = _speedTestInFlight;
    if (running != null) {
      if (!userInitiated) return 0; // 后台自动测速：忙就跳过，避免任务堆叠
      _speedTestGen++; // 让在跑的那轮尽快收尾
      await running;
    }
    final targets = tags == null
        ? List<ProxyNode>.of(nodes)
        : nodes.where((n) => tags.contains(n.tag)).toList();
    if (targets.isEmpty) return 0;
    final gen = ++_speedTestGen;
    final task = _runSpeedTest(
      targets,
      replaceAll: tags == null,
      switchPolicy: switchToBest ? _SwitchPolicy.best : _SwitchPolicy.none,
      onProgress: onProgress,
      gen: gen,
      epoch: _epoch,
    );
    _speedTestInFlight = task;
    try {
      return await task;
    } finally {
      if (identical(_speedTestInFlight, task)) _speedTestInFlight = null;
    }
  }

  Future<int> _runSpeedTest(
    List<ProxyNode> targets, {
    required bool replaceAll,
    required _SwitchPolicy switchPolicy,
    required int gen,
    required int epoch,
    void Function(int done, int total)? onProgress,
  }) async {
    bool cancelled() => gen != _speedTestGen || epoch != _epoch;
    speedTesting = true;
    // 记录**本轮实际使用的**测速方式：用户可能在测速途中改设置，结果必须归属
    // 于真正执行的那一种（否则 UI 会把 TCP 的数字标成「内核测速」）。
    final mode = speedTestMode;
    speedTestError = null;
    notifyListeners();
    try {
      final tested = await testAllNodes(
        targets,
        onProgress: onProgress,
        onEach: (tag, ms, online) {
          if (gen != _speedTestGen) return; // 已被更新的一轮取代：不再回填
          _mergeOneLatency(epoch, tag, ms, online);
        },
        shouldStop: cancelled,
      );
      if (cancelled()) return 0; // 被新请求取代：本轮结果作废
      if (replaceAll) {
        nodes = tested;
      } else {
        // 只替换被测节点：未列入的节点既不改延迟也不改在线状态
        final byTag = {for (final t in tested) t.tag: t};
        nodes = [for (final n in nodes) byTag[n.tag] ?? n];
      }
      _retargetCurrent();
      lastSpeedTestTime = _now();
      lastSpeedTestMode = mode;
      await _applySwitchPolicy(switchPolicy, tested);
      return tested.length;
    } on KernelProbeException catch (e) {
      // 内核测速不可用（移动端未连接 / 临时内核起不来）→ **如实报错**。
      // 绝不在这里退回 TCP：用户选的就是内核测速，退回 TCP 等于给他一个
      // 「有延迟」的假象 —— 那正是本次要修掉的问题。
      speedTestError = e.detail == null
          ? e.message
          : '${e.message}：${e.detail}';
      AppLog.error('内核测速失败: $speedTestError');
      return 0;
    } catch (e) {
      speedTestError = '$e';
      AppLog.error('测速失败: $e');
      return 0;
    } finally {
      speedTesting = false;
      notifyListeners();
    }
  }

  Future<void> _applySwitchPolicy(
    _SwitchPolicy policy,
    List<ProxyNode> tested,
  ) async {
    if (policy == _SwitchPolicy.none) return;
    // 用户固定了节点 → 任何自动策略都不换（测速只更新延迟数字）；
    // 「自动选择最优」是显式动作（unlockSelection），不走这里
    if (pinnedTag != null) return;
    if (status != ConnStatus.connected || !_core.isRunning) return;
    final best = selectBestRespectingLock(tested);
    if (best == null) return;
    if (policy == _SwitchPolicy.best) {
      await switchNode(best, userInitiated: false);
      return;
    }
    final cur = current;
    if (cur == null) {
      await switchNode(best, userInitiated: false);
      return;
    }
    final curOnline = nodes.firstWhere(
      (n) => n.tag == cur.tag,
      orElse: () => cur,
    );
    if (!curOnline.online ||
        (best.latencyMs >= 0 &&
            curOnline.latencyMs >= 0 &&
            best.latencyMs < curOnline.latencyMs - 100)) {
      await switchNode(best, userInitiated: false);
    }
  }

  ProxyNode? selectBestRespectingLock(List<ProxyNode> tested) {
    if (pinnedTag != null) return null;
    if (lockedCountry == null) return SpeedTester.selectBest(tested);
    final candidates = tested
        .where((n) => (n.countryCode?.toUpperCase() ?? 'XX') == lockedCountry)
        .toList();
    return SpeedTester.selectBest(candidates);
  }

  Future<int> testOneNode(ProxyNode node) async {
    if (isPanelPseudoNode(node.tag, node.server)) return -1;
    if (speedTestMode == SpeedTestMode.tcp) {
      return SpeedTester.instance.testOne(node);
    }
    if (status == ConnStatus.connected && _core.isRunning) {
      return _core.testNodeDelay(
        node.tag,
        timeout: speedTestTimeout,
        url: testUrl,
      );
    }
    try {
      await SpeedProbeKernel.instance.ensureStarted(
        nodes.isEmpty ? [node] : nodes,
      );
    } on KernelProbeException catch (e) {
      AppLog.log('SPEED', '单点内核测速不可用: $e');
      rethrow;
    }
    return SpeedProbeKernel.instance.testDelay(
      node.tag,
      timeout: speedTestTimeout,
      url: testUrl,
    );
  }

  Future<void> retest() async {
    if (nodes.isEmpty) return;
    // 用户主动触发（首页「重新测速/自动最优」）：排队执行，不被后台测速吃掉
    await speedTest(switchToBest: true, userInitiated: true);
  }

  DateTime _lastLiveNotify = DateTime.fromMillisecondsSinceEpoch(0);
  static const _liveNotifyGap = Duration(milliseconds: 100);

  void _throttledNotify() {
    final now = DateTime.now();
    if (now.difference(_lastLiveNotify) >= _liveNotifyGap) {
      _lastLiveNotify = now;
      notifyListeners();
    }
  }

  void _mergeOneLatency(int epoch, String tag, int latencyMs, bool online) {
    if (epoch != _epoch) return;
    for (final n in nodes) {
      if (n.tag == tag) {
        n.latencyMs = latencyMs;
        n.online = online;
        break;
      }
    }
    _throttledNotify();
  }

  Future<int> retestAll({
    bool switchToBest = true,
    bool userInitiated = true,
    void Function(int done, int total)? onProgress,
  }) => speedTest(
    switchToBest: switchToBest,
    userInitiated: userInitiated,
    onProgress: onProgress,
  );

  Future<void> _autoSpeedTestAndSwitch(
    int epoch, {
    bool forceBest = false,
  }) async {
    // 已有测速在跑（用户手动或上一轮后台）→ 跳过本轮，绝不与用户抢
    if (nodes.isEmpty || _speedTestInFlight != null) return;
    final gen = ++_speedTestGen;
    final task = _runSpeedTest(
      List<ProxyNode>.of(nodes),
      replaceAll: true,
      switchPolicy: forceBest ? _SwitchPolicy.best : _SwitchPolicy.auto,
      gen: gen,
      epoch: epoch,
    );
    _speedTestInFlight = task;
    try {
      await task;
    } finally {
      if (identical(_speedTestInFlight, task)) _speedTestInFlight = null;
    }
  }

  void _clearState() {
    speedTesting = false;
    upSpeedMbps = 0;
    downSpeedMbps = 0;
    speedNotifier.value = const SpeedSnapshot();
    status = ConnStatus.disconnected;
    error = null;
    errorKind = ConnErrorKind.none;
    realCountry = null;
    realCountryFailed = false;
    lockedCountry = null;
    connectedAt = null;
    sessionUpMB = 0;
    sessionDownMB = 0;
    upHistory.clear();
    downHistory.clear();
    // 用户主动断开/登出：本轮崩溃自愈链作废（下次内核崩了重新给满额度）
    _crashRecoveryChain = false;
    _kernelRecoverCount = 0;
  }

  Future<void>? _stopInFlight;

  Future<void> disconnect() async {
    _epoch++;
    // 断开时一并收掉测速专用内核：断开后用户若再测速会重新拉起，
    // 但不该让它在后台一直挂着（探针内核与连接状态机无关，必须显式收）。
    unawaited(SpeedProbeKernel.instance.stop());
    AppLog.conn('disconnect requested');
    _reconnectTimer?.cancel();
    _stableResetTimer?.cancel();
    _bgTestTimer?.cancel();
    _releaseWakeLock();
    status = ConnStatus.disconnecting;
    notifyListeners();
    _clearState();
    final stopFut = _core.stop().catchError((e) {
      AppLog.error('disconnect stop failed: $e');
    });
    _stopInFlight = stopFut;
    try {
      await stopFut;
    } catch (_) {}
    if (identical(_stopInFlight, stopFut)) _stopInFlight = null;
    notifyListeners();
  }

  Future<void> resetForLogout() async {
    _epoch++;
    _reconnectTimer?.cancel();
    _stableResetTimer?.cancel();
    _bgTestTimer?.cancel();
    _clearState();
    // 登出/切号：清掉持久化的节点选择（含固定节点/锁定国家），
    // 避免旧账号的固定线路残留到新账号
    pinnedTag = null;
    lockedCountry = null;
    unawaited(_clearPersistedSelection());
    final stopFut = _core.stop().catchError((e) {
      AppLog.error('resetForLogout stop failed: $e');
    });
    _stopInFlight = stopFut;
    try {
      await stopFut;
    } catch (_) {}
    if (identical(_stopInFlight, stopFut)) _stopInFlight = null;
    nodes = [];
    current = null;
    _autoConnectTried = false;
    notifyListeners();
  }

  Future<void> switchNode(ProxyNode node, {bool userInitiated = true}) async {
    if (userInitiated) {
      pinnedTag = node.tag;
      lockedCountry = null; // 固定节点是国家锁的更强形式，二者互斥
      // 持久化：跨重启 / 断开重连后恢复（固定节点不跳的前提）
      unawaited(_persistSelection(node));
    }
    await _applyNodeSwitch(node);
  }

  Future<void> _applyNodeSwitch(ProxyNode node) async {
    current = node;
    notifyListeners();
    if (status == ConnStatus.connected && _core.isRunning) {
      try {
        await _core.switchNode(node.tag);
        realCountry = null;
        realCountryFailed = false;
        notifyListeners(); // 立即清掉旧国家显示（切换后先显示「检测中」，不停在旧值）
        // 出口已变，强制重查绕过 TTL 缓存 —— 否则 10 分钟内真实出口显示不更新
        unawaited(refreshRealCountry(force: true));
      } catch (e) {
        error = AppStrings.t('node_switch_fail', {'err': '$e'});
        errorKind = ConnErrorKind.none;
        notifyListeners();
      }
    }
  }

  Future<void> switchHomeMode(HomeMode target) async {
    if (!supportsTun && target == HomeMode.tun) return;
    if (target == homeMode) return;
    if (target == HomeMode.tun && !Elevation.isElevated) {
      // macOS 不走「整个 App 提权」，而是给内核装一条一次性 sudoers 免密规则；
      // 已授权时这里必须放行（否则用户刚授权完又被拒绝，来回弹窗）。
      var granted = false;
      if (Platform.isMacOS) {
        // 内核路径可能解析失败（测试环境/内核缺失）：那是另一条错误路径，
        // 不要让它把「是否已授权」的判定也一起吞掉。
        String core = '';
        try {
          core = await ProxyCoreCli.resolveKernelBinary();
        } catch (_) {}
        granted = await MacTunHelper.isGranted(core);
      }
      if (!granted) throw StateError('tun_needs_admin');
    }
    _modeUserSet = true;
    final wasConnected = status == ConnStatus.connected && _core.isRunning;
    // 必须在改 tunMode 之前算：TUN ↔ 非 TUN 才需要重连
    final tunChanged = (target == HomeMode.tun) != tunActive;
    if (target == HomeMode.tun) {
      tunMode = 'force';
    } else {
      tunMode = 'off';
      smartMode = target == HomeMode.smart;
    }
    notifyListeners();
    await _enqueueSettingsWrite((s) {
      s['tunMode'] = tunMode;
      s['defaultMode'] = smartMode ? 'smart' : 'global';
    });
    if (!wasConnected) return;
    if (tunChanged) {
      try {
        await disconnect();
        await connect();
      } catch (e) {
        AppLog.error('切换 TUN 模式失败: $e');
      }
      return;
    }
    await toggleMode(smartMode);
  }

  Future<void> toggleMode(bool smart) async {
    _modeUserSet = true;
    smartMode = smart;
    notifyListeners();
    if (status != ConnStatus.connected || !_core.isRunning) return;
    if (Platform.isAndroid) {
      if (switchingMode) return; // 切换中忽略再次点击
      // Android 内核以 embed(cmfa)模式运行：Clash API 禁 PATCH /configs(405)，
      // 无法热切模式 → 自动断开并以新模式重连（1~2s）。
      // 参考：mihomo cmfa 构建 SetEmbedMode(true) 禁 update/patch configs。
      switchingMode = true;
      notifyListeners();
      unawaited(_modeRestartByReconnect());
      return;
    }
    try {
      await _core.switchMode(smart);
    } catch (e) {
      AppLog.error('mode switch failed: $e');
      error = AppStrings.t('mode_switch_fail', {'err': '$e'});
      errorKind = ConnErrorKind.none;
      notifyListeners();
    }
  }

  Future<void> _modeRestartByReconnect() async {
    // 断开会清 lockedCountry（_clearState），但模式切换只是重启内核，
    // 用户锁定的国家/线路不应丢 —— 先记住，重连后若未恢复则补回。
    final keepLock = lockedCountry;
    final keepTag = current?.tag;
    try {
      await disconnect();
    } catch (_) {}
    try {
      if (status == ConnStatus.disconnected && nodes.isNotEmpty) {
        await connect();
      }
    } catch (_) {}
    // connect 已按持久化记忆恢复 lastSelectedTag 与锁；无记忆时用 keepLock 补
    if (lockedCountry == null && keepLock != null) {
      final stillHas = nodes.any(
        (n) => (n.countryCode?.toUpperCase() ?? 'XX') == keepLock,
      );
      if (stillHas) lockedCountry = keepLock;
    }
    if (current == null && keepTag != null) {
      for (final n in nodes) {
        if (n.tag == keepTag) {
          current = n;
          break;
        }
      }
    }
    switchingMode = false;
    notifyListeners();
  }

  Future<bool> setKernelLogLevel(String level) async {
    var liveApplied = false;
    if (!Platform.isAndroid) {
      // 桌面内核可热更 log-level；Android embed 模式禁 PATCH(405)，
      // 仅保存设置，下次连接按该级别启动
      try {
        if (status == ConnStatus.connected && _core.isRunning) {
          await _core.setKernelLogLevel(level);
          liveApplied = true;
        }
      } catch (_) {}
    }
    try {
      await SettingsStore.instance.update((s) => s['kernelLogLevel'] = level);
    } catch (_) {}
    return liveApplied;
  }

  void onNetworkChanged() {
    if (status != ConnStatus.connected || !_core.isRunning) return;
    if (!autoTest) return;
    unawaited(retest());
  }

  Future<void> verifyTunnelOnResume() async {
    if (status != ConnStatus.connected) return;
    // 先复位看门狗计数并给宽限期：刚回前台时网络可能仍在重连，
    // 立刻按 /version 失败判死会造成「一回来就断」。
    _core.onAppResumed();
    bool alive;
    try {
      alive = await _core.checkAlive();
    } catch (_) {
      alive = true; // 查询异常保守放行，避免误杀正常隧道
    }
    if (alive) return;
    // 二次确认：系统恢复隧道（reasserting）需要一点时间
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    try {
      alive = await _core.checkAlive();
    } catch (_) {
      alive = true;
    }
    if (alive) return;
    AppLog.kernel('回前台校验：隧道已不存在 → 按异常退出处理');
    onDisconnectedUnexpectedly();
  }

  void onDisconnectedUnexpectedly() {
    AppLog.kernel(
      'unexpected exit, status=$status, autoReconnect=$autoReconnect, '
      'count=$_reconnectCount, recover=$_kernelRecoverCount',
    );
    if (status != ConnStatus.connected && status != ConnStatus.reconnecting) {
      return; // 用户主动断开/未连接时不重连
    }
    // 熔断：短时间内反复异常退出（内核被 OOM/安全软件反复杀、端口/缓存锁
    // 持续冲突）→ 停止自动重连。否则「启动成功但几秒后必崩」的内核会无限
    // connect→崩→reconnect 循环。
    final now = DateTime.now();
    _unexpectedExitAt.removeWhere((t) => now.difference(t) > _exitWindow);
    _unexpectedExitAt.add(now);
    final burst = _unexpectedExitAt.length > _exitBurstLimit;
    // 本次是「内核进程消失」触发 → 标记为崩溃自愈链：即使 autoReconnect 关闭，
    // 也必须拉起来（额度见 [_maxKernelRecover]，判定见 [decideCrashRecovery]）
    _crashRecoveryChain = true;
    final action = decideCrashRecovery(
      autoReconnect: autoReconnect,
      burst: burst,
      reconnectCount: _reconnectCount,
      maxReconnect: _maxReconnect,
      kernelRecoverCount: _kernelRecoverCount,
      maxKernelRecover: _maxKernelRecover,
    );
    if (action == CrashRecoveryAction.giveUp) {
      status = ConnStatus.disconnected;
      // 文案分层：开了自动重连却「重连次数耗尽」沿用原文案；内核反复异常退出
      // 则直接指向「谁在杀内核」的排查方向（安全软件拦截 / 端口与缓存锁冲突 /
      // 旧 CPU 指令集与新版内核不兼容），而不是含糊的「连接已断开」。
      final exhausted =
          !burst && autoReconnect && _reconnectCount >= _maxReconnect;
      error = _withKernelReason(
        exhausted
            ? AppStrings.t('reconnect_exhausted')
            : AppStrings.t('kernel_crash_recover_failed'),
      );
      errorKind = ConnErrorKind.none;
      unawaited(SystemProxyManager.restore());
      LocalNotify.instance.showReconnectFailed();
      notifyListeners();
      return;
    }
    _scheduleReconnect();
  }

  String _withKernelReason(String base) {
    final raw = _core.lastError;
    if (raw == null || raw.trim().isEmpty) return base;
    final first = raw.trim().split('\n').first.trim();
    if (first.isEmpty) return base;
    final brief = first.length > 120 ? '${first.substring(0, 120)}…' : first;
    return '$base：$brief';
  }

  String _tunFailureMessage(TunStartFailure failure) => switch (failure) {
    TunStartFailure.privilege => AppStrings.t('tun_fail_privilege'),
    TunStartFailure.adapterBusy => AppStrings.t('tun_fail_adapter_busy'),
    TunStartFailure.driver => AppStrings.t('tun_fail_driver'),
    _ => AppStrings.t('tun_fail_unknown'),
  };

  void _scheduleReconnect() {
    status = ConnStatus.reconnecting;
    notifyListeners();
    _reconnectCount++;
    if (_crashRecoveryChain) {
      _kernelRecoverCount++;
      AppLog.conn(
        'kernel crash recovery #$_kernelRecoverCount '
        '(autoReconnect=$autoReconnect)',
      );
    }
    final delay = [1, 2, 5][(_reconnectCount - 1).clamp(0, 2)];
    _reconnectTimer?.cancel();
    _reconnectTimer = Timer(
      Duration(seconds: delay),
      () => connect(runSpeedTest: true, fromReconnect: true),
    );
  }

  void _onTraffic(double upMbps, double downMbps) {
    upSpeedMbps = upMbps;
    downSpeedMbps = downMbps;
    // 会话累计(采样≈1s 一次,按 MB 近似累加)
    sessionUpMB += upMbps;
    sessionDownMB += downMbps;
    // 速率历史(环形裁剪)
    upHistory.add(upMbps);
    if (upHistory.length > historyMax) upHistory.removeAt(0);
    downHistory.add(downMbps);
    if (downHistory.length > historyMax) downHistory.removeAt(0);
    // 只更新速率快照，不 notifyListeners —— 首页速率卡片用
    // ValueListenableBuilder(speedNotifier) 局部刷新，整页不重建
    speedNotifier.value = SpeedSnapshot(upMbps: upMbps, downMbps: downMbps);
  }

  void _startBackgroundTest(int intervalMin) {
    _bgTestTimer?.cancel();
    if (intervalMin <= 0 || !autoTest) return;
    _bgTestTimer = Timer.periodic(Duration(minutes: intervalMin), (_) async {
      if (status != ConnStatus.connected || nodes.isEmpty || !_core.isRunning)
        return;
      if (!autoTest) return;
      final epoch = _epoch;
      final tested = await testAllNodes(
        nodes,
        onEach: (tag, ms, online) => _mergeOneLatency(epoch, tag, ms, online),
      );
      if (epoch != _epoch) return;
      if (status != ConnStatus.connected || !autoTest) return;
      nodes = tested;
      _retargetCurrent(); // 列表整体替换后 current 重指向新实例
      // 用户固定了节点 → 只更新延迟，绝不换线（与 _applySwitchPolicy 同一规则）
      if (pinnedTag != null) {
        lastSpeedTestTime = _now();
        notifyListeners();
        return;
      }
      final best = selectBestRespectingLock(tested);
      final cur = current;
      if (best == null || cur == null) return;
      final curOnline = nodes.firstWhere(
        (n) => n.tag == cur.tag,
        orElse: () => cur,
      );
      if (!curOnline.online ||
          (best.latencyMs >= 0 &&
              curOnline.latencyMs >= 0 &&
              best.latencyMs < curOnline.latencyMs - 100)) {
        await switchNode(best, userInitiated: false);
      }
      lastSpeedTestTime = _now();
      notifyListeners();
    });
  }

  String _now() {
    final t = DateTime.now();
    return '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
  }

  @override
  void dispose() {
    _reconnectTimer?.cancel();
    _bgTestTimer?.cancel();
    _wakeLockTimer?.cancel();
    // 测速专用内核是独立子进程：不显式收会变成孤儿（App 退出后仍占内存）
    unawaited(SpeedProbeKernel.instance.stop());
    // 本地 ws-socks5 中继：退出时必须关掉监听，避免端口泄漏
    unawaited(GostWsRelay.instance.stopAll());
    _core.dispose();
    super.dispose();
  }
}
