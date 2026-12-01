@Tags(['e2e'])
library;

// Anycast socks+gost 的 ProxyCore 全链路测试（真实内核 + 真实线上节点）：
//   线上 /account/connect → 生成/解析链接 →（模拟连接前）起中继并生成配置
//   → 故意 stopAll（模拟中继丢失）→ ProxyCoreCli.start 的 ensureFromConfig 兜底
//   → 内核就绪 → curl 走 mixed 端口拿 204 → stop 后中继监听全部关闭（无端口泄漏）
//
// 不改系统代理（manageSystemProxy=false）、不建 TUN（tunMode=off）。用 TMPDIR
// 隔离内核 workDir，避免与正在运行的 MoneyFly 实例抢同一个 moneyfly_core。
//
// 运行：
//   ANYCAST_TOKEN=... MONEYFLY_MIHOMO=$PWD/mihomo-bin/mihomo-darwin-arm64 \
//   TMPDIR=/tmp/mf_gost_tmp flutter test test/gost_proxy_core_e2e_test.dart --tags e2e
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:moneyfly/core/proxy/gost_ws_relay.dart';
import 'package:moneyfly/core/proxy/mihomo_config.dart';
import 'package:moneyfly/core/proxy/proxy_core_cli.dart';
import 'package:moneyfly/core/services/subscription_service.dart';

const _api = 'https://api.emuvz.com';
const _node = 'HKBN-Nevigator';

String? get _token {
  final t = Platform.environment['ANYCAST_TOKEN'] ?? '';
  return t.isEmpty ? null : t;
}

String _findBinary() {
  final env = Platform.environment['MONEYFLY_MIHOMO'];
  if (env != null && File(env).existsSync()) return env;
  final local = '${Directory.current.path}/mihomo-bin/mihomo-darwin-arm64';
  if (File(local).existsSync()) return local;
  return '${Directory.current.path}/build/mihomo/mihomo';
}

Future<Map<String, dynamic>> _connect() async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
  try {
    final req = await client.postUrl(Uri.parse('$_api/account/connect'));
    req.headers.contentType = ContentType.json;
    req.headers.set('Authorization', 'Bearer ${_token!}');
    req.write(jsonEncode({
      'device_uid': Platform.environment['ANYCAST_DEVICE_UID'] ??
          '54cf378b-0491-4cde-a818-65bfb143e315',
      'device_name': 'Mac',
      'node_id_name': _node,
      'use_hn_host': false,
    }));
    final res = await req.close();
    final body = await utf8.decodeStream(res);
    final obj = jsonDecode(body) as Map<String, dynamic>;
    if (obj['success'] != true) throw StateError('connect 失败: $body');
    return obj['data'] as Map<String, dynamic>;
  } finally {
    client.close(force: true);
  }
}

String _buildLink(Map<String, dynamic> data) {
  final server = (data['server_node'] ?? data['serverNode']) as Map;
  final account = (data['account'] ?? const {}) as Map;
  final host = server['host']?.toString() ?? '';
  final port = (server['port'] as num?)?.toInt() ?? 0;
  final path = server['path']?.toString() ?? '/';
  final sni = server['server_name']?.toString() ?? host;
  final username = account['username']?.toString() ?? '';
  final user = username.startsWith('pro') ? username : 'pro:u$username';
  final pass = (data['proxy_token'] ?? data['proxyToken'])?.toString() ?? '';
  final name = server['name']?.toString() ?? _node;
  final userinfo = Uri.encodeComponent(user);
  final body = base64.encode(utf8.encode('$userinfo:$pass@$host:$port'));
  final gost = base64.encode(utf8.encode(jsonEncode({
    'path': path,
    'host': sni,
    'route': 'ws',
  })));
  return 'socks://$body?remarks=${Uri.encodeComponent(name)}&udp=1&gost=$gost';
}

Future<int> _freePort() async {
  final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final p = s.port;
  await s.close();
  return p;
}

Future<({int code, String out})> _curl(List<String> args) async {
  final r = await Process.run('curl', [
    '-sS',
    '--max-time',
    '25',
    ...args,
  ], environment: {
    'PATH': Platform.environment['PATH'] ?? '/usr/bin:/bin',
    'HOME': Platform.environment['HOME'] ?? '',
    'ALL_PROXY': '',
    'all_proxy': '',
    'HTTP_PROXY': '',
    'HTTPS_PROXY': '',
  });
  return (code: r.exitCode, out: '${r.stdout}${r.stderr}'.trim());
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // flutter_test 默认 mock HttpClient（全 400）；本测试要真实访问 Clash API
  HttpOverrides.global = null;

  final binary = _findBinary();
  final skip = _token == null
      ? '未设置 ANYCAST_TOKEN'
      : (File(binary).existsSync() ? null : '未找到 mihomo 内核二进制');

  test('ProxyCore：gost 中继兜底 + 内核 204 + 停止后无端口泄漏',
      skip: skip, timeout: const Timeout(Duration(minutes: 3)), () async {
    ProxyCoreCli.manageSystemProxy = false;
    final data = await _connect();
    final node = SubscriptionService.parseBase64Nodes(_buildLink(data)).single;
    expect(node.type, 'socks+gost');

    final mixedPort = await _freePort();
    final apiPort = await _freePort();
    // 模拟 ConnectionController.connect：先起中继、拿端口，再生成配置
    final ports = await GostWsRelay.instance.startAll([node]);
    expect(ports[node.tag], isNotNull);
    final cfg = MihomoConfigBuilder.build(
      nodes: [node],
      selectedTag: node.tag,
      smartMode: false,
      localPort: mixedPort,
      clashApiPort: apiPort,
      geoReady: false,
      clashApiSecret: 'gost-core-test',
      gostRelayPorts: ports,
    );
    expect((cfg['proxies'] as List).single['port'], ports[node.tag]);

    // 模拟中继丢失：ensureFromConfig 必须在启动内核前把它补回来并回填端口
    await GostWsRelay.instance.stopAll();
    expect(GostWsRelay.instance.isRunning, isFalse);

    final core = ProxyCoreCli();
    int? usedPort;
    try {
      await core.start(cfg);
      expect(core.isRunning, isTrue);
      usedPort = GostWsRelay.instance.portFor(node);
      expect(usedPort, isNotNull,
          reason: 'ProxyCore.start 前必须确保 gost 中继已启动');
      // ignore: avoid_print
      print('CORE_RELAY=127.0.0.1:${GostWsRelay.instance.portFor(node)} '
          'mixed=$mixedPort api=$apiPort');

      final delay = await core.testNodeDelay(node.tag);
      // ignore: avoid_print
      print('CORE_DELAY=${delay}ms');
      expect(delay, greaterThan(0), reason: 'gost 节点经内核测速应成功');

      final r = await _curl([
        '-x',
        'socks5h://127.0.0.1:$mixedPort',
        '-o',
        '/dev/null',
        '-w',
        '%{http_code}',
        'https://www.gstatic.com/generate_204',
      ]);
      // ignore: avoid_print
      print('CORE_CURL=http=${r.out} exit=${r.code}');
      expect(r.code, 0);
      expect(r.out, '204');
    } finally {
      await core.stop();
    }

    expect(core.isRunning, isFalse);
    expect(GostWsRelay.instance.isRunning, isFalse,
        reason: '内核停止后中继必须全部关闭');
    final oldPort = usedPort ?? ports[node.tag]!;
    await expectLater(
      Socket.connect(InternetAddress.loopbackIPv4, oldPort,
          timeout: const Duration(seconds: 1)),
      throwsA(anything),
      reason: '停止后旧中继端口不应再监听',
    );
  });
}
