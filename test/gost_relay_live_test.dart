@Tags(['e2e'])
library;

// 真实 Anycast 节点全链路测试（需要外网 + 会员 token）：
//   线上 /account/connect 拿 server_node → 生成 Shadowrocket socks+gost 链接
//   → 解析 → 本地 ws-socks5 中继 → curl --socks5-hostname 访问 gstatic 204
//   →（可选）mihomo 用生成的配置走同一中继再验 204
//
// 运行：
//   ANYCAST_TOKEN=... ANYCAST_DEVICE_UID=... \
//   flutter test test/gost_relay_live_test.dart --tags e2e
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:moneyfly/core/proxy/gost_ws_relay.dart';
import 'package:moneyfly/core/proxy/mihomo_config.dart';
import 'package:moneyfly/core/services/subscription_service.dart';

bool get _hasToken =>
    (Platform.environment['ANYCAST_TOKEN'] ?? '').isNotEmpty;

const _api = 'https://api.emuvz.com';
const _node = 'HKBN-Nevigator';

Future<Map<String, dynamic>> _connect() async {
  final token = Platform.environment['ANYCAST_TOKEN'] ?? '';
  final uid = Platform.environment['ANYCAST_DEVICE_UID'] ??
      '54cf378b-0491-4cde-a818-65bfb143e315';
  if (token.isEmpty) throw StateError('缺少 ANYCAST_TOKEN');
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
  try {
    final req = await client.postUrl(Uri.parse('$_api/account/connect'));
    req.headers.contentType = ContentType.json;
    req.headers.set('Authorization', 'Bearer $token');
    req.write(jsonEncode({
      'device_uid': uid,
      'device_name': 'Mac',
      'node_id_name': _node,
      'use_hn_host': false,
    }));
    final res = await req.close();
    final body = await utf8.decodeStream(res);
    final obj = jsonDecode(body) as Map<String, dynamic>;
    if (obj['success'] != true) {
      throw StateError('connect 失败: ${body.substring(0, body.length.clamp(0, 300))}');
    }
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
  final sni = server['server_name']?.toString() ??
      server['host']?.toString() ??
      host;
  final username = account['username']?.toString() ?? '';
  final user = username.startsWith('pro') ? username : 'pro:u$username';
  final pass = (data['proxy_token'] ?? data['proxyToken'])?.toString() ?? '';
  final name = server['name']?.toString() ?? _node;
  if (host.isEmpty || port <= 0 || user.isEmpty || pass.isEmpty) {
    throw StateError('server_node 不完整: $server');
  }
  final userinfo = Uri.encodeComponent(user);
  final body = base64.encode(utf8.encode('$userinfo:$pass@$host:$port'));
  final gost = base64.encode(utf8.encode(jsonEncode({
    'path': path,
    'host': sni,
    'route': 'ws',
  })));
  return 'socks://$body?remarks=${Uri.encodeComponent(name)}&udp=1&gost=$gost';
}

Future<({int code, String body})> _curl(List<String> args) async {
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
  return (code: r.exitCode, body: '${r.stdout}${r.stderr}'.trim());
}

Future<int> _freePort() async {
  final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final p = s.port;
  await s.close();
  return p;
}

void main() {
  test('线上节点：中继 + curl --socks5-hostname 得 204', () async {
    if (!_hasToken) {
      // ignore: avoid_print
      print('SKIP: 未设置 ANYCAST_TOKEN（线上会员节点测试）');
      return;
    }
    final data = await _connect();
    final link = _buildLink(data);
    // ignore: avoid_print
    print('LINK=$link');
    final node = SubscriptionService.parseBase64Nodes(link).single;
    expect(node.type, 'socks+gost');
    expect(node.username, startsWith('pro:u'));

    final port = await GostWsRelay.instance.start(node);
    addTearDown(GostWsRelay.instance.stopAll);
    expect(port, isNotNull);
    // ignore: avoid_print
    print('RELAY=127.0.0.1:$port -> ${node.server}:${node.port}${node.wsPath}');

    final r = await _curl([
      '--socks5-hostname',
      '127.0.0.1:$port',
      '-o',
      '/dev/null',
      '-w',
      '%{http_code}',
      'https://www.gstatic.com/generate_204',
    ]);
    // ignore: avoid_print
    print('RELAY_CURL=http=${r.body} exit=${r.code}');
    expect(r.code, 0);
    expect(r.body, '204', reason: '中继链路未拿到 204: ${r.body}');
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('mihomo 用生成的配置走中继：curl 得 204', () async {
    if (!_hasToken) {
      // ignore: avoid_print
      print('SKIP: 未设置 ANYCAST_TOKEN（线上会员节点测试）');
      return;
    }
    final bin = File('mihomo-bin/mihomo-darwin-arm64');
    if (!bin.existsSync()) {
      // ignore: avoid_print
      print('SKIP: 本地无 mihomo 内核二进制');
      return;
    }
    final data = await _connect();
    final node = SubscriptionService.parseBase64Nodes(_buildLink(data)).single;
    final relayPort = await GostWsRelay.instance.start(node);
    addTearDown(GostWsRelay.instance.stopAll);
    expect(relayPort, isNotNull);

    final mixedPort = await _freePort();
    final apiPort = await _freePort();
    final cfg = MihomoConfigBuilder.build(
      nodes: [node],
      selectedTag: node.tag,
      smartMode: false,
      localPort: mixedPort,
      clashApiPort: apiPort,
      geoReady: false,
      clashApiSecret: 'live-test',
      gostRelayPorts: GostWsRelay.instance.ports,
    );
    final proxies = (cfg['proxies'] as List).cast<Map>();
    expect(proxies.single['server'], '127.0.0.1');
    expect(proxies.single['port'], relayPort);

    final dir = await Directory.systemTemp.createTemp('mf_gost_live_');
    final configPath = '${dir.path}/config.yaml';
    await File(configPath)
        .writeAsString(MihomoConfigBuilder.encode(cfg), flush: true);
    final proc = await Process.start(
      bin.absolute.path,
      ['-d', dir.path],
      environment: {'PATH': Platform.environment['PATH'] ?? ''},
    );
    final logs = <String>[];
    proc.stdout.transform(utf8.decoder).transform(const LineSplitter()).listen(logs.add);
    proc.stderr.transform(utf8.decoder).transform(const LineSplitter()).listen(logs.add);
    addTearDown(() async {
      proc.kill(ProcessSignal.sigkill);
      await proc.exitCode;
      await dir.delete(recursive: true);
    });

    final client = HttpClient();
    var ready = false;
    for (var i = 0; i < 60; i++) {
      try {
        final req = await client.getUrl(Uri.parse('http://127.0.0.1:$apiPort/version'));
        req.headers.set('Authorization', 'Bearer live-test');
        final res = await req.close();
        await res.drain<void>();
        if (res.statusCode == 200) {
          ready = true;
          break;
        }
      } catch (_) {}
      await Future.delayed(const Duration(milliseconds: 200));
    }
    client.close(force: true);
    expect(ready, isTrue, reason: 'mihomo 未就绪: ${logs.take(20).join(' | ')}');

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
    print('MIHOMO_CURL=http=${r.body} exit=${r.code} config=$configPath');
    expect(r.code, 0);
    expect(r.body, '204', reason: 'mihomo 链路未拿到 204: ${r.body}');
  }, timeout: const Timeout(Duration(minutes: 3)));
}
