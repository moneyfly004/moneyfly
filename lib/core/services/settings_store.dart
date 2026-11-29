import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../utils/serial_executor.dart';
import 'speed_test_mode.dart';

class SettingsStore {
  SettingsStore._();
  static final SettingsStore instance = SettingsStore._();
  static const _p = 'moneyfly_settings_v1';

  static const schemaVersion = 2;

  static const defaultTestUrl = 'https://www.gstatic.com/generate_204';

  static const legacyHttpTestUrl = 'http://www.gstatic.com/generate_204';

  static SerialExecutor _writeQueue = SerialExecutor();

  @visibleForTesting
  static void resetForTest() {
    _writeQueue = SerialExecutor();
  }

  Map<String, dynamic> _defaults() => {
        // #10：启动自动连接 / 断线自动重连 默认关闭（手动点击连接）
        'autoConnect': false,
        'autoTest': true,
        'autoReconnect': false,
        'reconnectTimes': 3,
        'testIntervalMin': 30,
        'dns': '223.5.5.5',
        // 主 DNS 列表(多源,提升解析成功率);fake-ip 过滤追加域名
        'dnsNameservers': <String>['223.5.5.5', '119.29.29.29'],
        'fakeIpFilterExtra': <String>[],
        'defaultMode': 'smart', // smart / global
        // 本机代理监听端口（mixed 入站 + 系统代理指向的端口），默认 2080
        'localPort': 2080,
        // Clash API 管理端口（切节点/测速/流量统计），默认 9090
        'clashApiPort': 9090,
        // 测速探测地址（内核 delay 测试；网络环境特殊时可改）
        'testUrl': defaultTestUrl,
        // 测速方式：tcp=仅 TCP 端口连通（**默认**）/ kernel=内核测速(真连接)。
        // **老用户本地设置里没有这个 key** —— load() 会把 _defaults() 合并进
        // 读到的快照，缺 key 时自然取到这里的 'tcp'；即使有人手改坏了值，
        // parseSpeedTestMode 也会回落到默认（TCP 测速），绝不因缺 key 异常。
        // 显式选了内核测速的用户不受影响：'kernel' 被显式识别，不会被回落吃掉。
        'speedTestMode': speedTestModeKey(defaultSpeedTestMode),
        'schemaVersion': schemaVersion,
        // 桌面端默认「仅系统代理」（TUN 需 root，默认开会导致连接失败）；
        // Android/iOS 默认「TUN + 系统代理双通道」（VpnService 授权后 TUN 接管）
        'tunMode': (Platform.isAndroid || Platform.isIOS) ? 'auto' : 'off',
        // TUN 用户态栈（Android 机型兼容性切换：gvisor 兼容性最好 / mixed 更快）
        'tunStack': 'gvisor',
        // 内核日志级别（debug/info/warning/error；连接启动与实时页热更共用）
        'kernelLogLevel': 'warning',
        // DNS 解析模式：auto / fake-ip / redir-host
        'dnsMode': 'auto',
        // hysteria/hysteria2/tuic 放宽证书校验（默认开：这些协议普遍用伪装
        // SNI + 不匹配证书，校验开着必然连不上；实测 17/17 失败 vs 16/17 成功）
        'udpSkipCertVerify': true,
        // 按 App 分流/排除（Android）：all / selected / denied + 包名列表
        'accessControlMode': 'all',
        'accessControlApps': <String>[],
        // 用户自定义「直连名单」（域名后缀列表，命中直接不走代理）
        'bypassDomains': <String>[],
        // 用户追加的「必须走代理」域名（内置默认名单见 mihomo_config）
        'forceProxyDomains': <String>[],
        'bypassLan': true,
        // 外观模式：light / warm / gray / darkgray / darkblue / black
        'appearance': 'light',
        // 订阅自定义 User-Agent（空 = 用默认 MoneyFly/<版本>）
        'subscribeUserAgent': '',
        'language': 'zh',
        'notify': true,
        'crashReport': false,
        'analytics': false,
        'launchAtStartup': false,
        // 桌面端关闭窗口行为：ask 每次询问 / hide 最小化到托盘 / quit 退出
        'closeAction': 'ask',
        // 用户最后手动选择的节点 tag（跨重启恢复固定线路用）
        'lastSelectedTag': '',
        // 内核变体偏好:compatible / standard(桌面 amd64)
        'kernelVariant': 'compatible',
        // 检测到新版本时后台预下载安装包（下载+校验，用户点「立即更新」无需等待）
        'autoDownloadUpdatePkg': true,
        // 用户点过「稍后」的版本号：同一版本不再重复弹更新提示
        'dismissedUpdateVersion': '',
      };

  Future<Map<String, dynamic>> load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_p);
    if (raw == null) return _defaults();
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        final stored = Map<String, dynamic>.from(decoded);
        // 版本号必须在合并**之前**读：合并会让快照恒带当前版本，那样
        // 「老快照没版本」这个信号就丢了，迁移永远不会触发。
        final rawVersion = stored['schemaVersion'];
        return _migrateLegacyTestUrl(_migrateLegacyDns(_migrateSpeedTestModeToKernel(
            {..._defaults(), ...stored},
            rawVersion: rawVersion)));
      }
    } catch (_) {}
    return _defaults();
  }

  static Map<String, dynamic> _migrateSpeedTestModeToKernel(
    Map<String, dynamic> s, {
    required Object? rawVersion,
  }) {
    final version = switch (rawVersion) {
      final num n => n.toInt(),
      final String v => int.tryParse(v.trim()) ?? 0,
      _ => 0,
    };
    if (version >= schemaVersion) return s;
    final mode = parseSpeedTestMode(s['speedTestMode']);
    s['speedTestMode'] =
        speedTestModeKey(mode == SpeedTestMode.tcp ? defaultSpeedTestMode : mode);
    s['schemaVersion'] = schemaVersion;
    return s;
  }

  static Map<String, dynamic> _migrateLegacyTestUrl(Map<String, dynamic> s) {
    final u = s['testUrl']?.toString().trim() ?? '';
    if (u == legacyHttpTestUrl) {
      s['testUrl'] = defaultTestUrl;
    }
    return s;
  }

  static Map<String, dynamic> _migrateLegacyDns(Map<String, dynamic> s) {
    const defaultDns = '223.5.5.5';
    const defaultList = ['223.5.5.5', '119.29.29.29'];
    final dns = (s['dns']?.toString() ?? '').trim();
    if (dns.isEmpty || dns == defaultDns) return s;
    final list = (s['dnsNameservers'] as List?)
        ?.map((e) => e.toString())
        .toList(growable: false);
    if (list == null || list.length != defaultList.length) return s;
    for (var i = 0; i < list.length; i++) {
      if (list[i] != defaultList[i]) return s; // 用户已自行改过列表 → 不干预
    }
    s['dnsNameservers'] = <String>[dns, ...defaultList.skip(1)];
    return s;
  }

  Future<void> save(Map<String, dynamic> settings) {
    return _enqueue(() async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_p, jsonEncode(settings));
    });
  }

  Future<void> update(void Function(Map<String, dynamic> current) mutate) {
    return _enqueue(() async {
      final s = await load();
      mutate(s);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_p, jsonEncode(s));
    });
  }

  Future<void> reset() => update((s) => s.clear());

  static Future<void> _enqueue(Future<void> Function() job) => _writeQueue.run(job);
}
