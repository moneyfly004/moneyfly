// TUN 开启后 gost 中继必须绕过 TUN：
//   1. 配置层：mihomo tun.route-exclude-address 必须覆盖中继要直连的远端真实 IP；
//   2. 中继层：用真实 IP 建 WebSocket 时 Host 头必须是原域名（vhost），
//      否则远端 gost 会按 Host 匹配失败/连错站点。
//
// 背景（线上 bug）：TUN auto-route 会把中继自己到远端 ws://host/gost 的连接也
// 抓进内核，内核再按规则交给同一个 socks5 出站（127.0.0.1 中继）→ 自环，
// 表现为「TUN 一开所有节点都超时」，日志里是
// `[TCP] 198.18.0.1 → xxx error: context deadline exceeded`。
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:moneyfly/core/models/models.dart';
import 'package:moneyfly/core/proxy/gost_ws_relay.dart';
import 'package:moneyfly/core/proxy/mihomo_config.dart';

ProxyNode _gost({
  String server = '203.0.113.7',
  int port = 80,
  String wsHost = '',
  String path = '/gost',
}) =>
    ProxyNode(
      tag: 'gost 测试',
      type: 'socks+gost',
      server: server,
      port: port,
      username: 'pro:u1',
      password: 'p1',
      raw: {
        'type': 'socks+gost',
        'gost': {'path': path, 'host': wsHost, 'route': 'ws'},
      },
    );

Map<String, dynamic> _build({
  List<String> exclude = const [],
  String tunMode = 'force',
  bool tunAutoRoute = true,
  bool bypassLan = true,
}) =>
    MihomoConfigBuilder.build(
      nodes: [_gost()],
      selectedTag: 'gost 测试',
      smartMode: true,
      tunMode: tunMode,
      tunAutoRoute: tunAutoRoute,
      bypassLan: bypassLan,
      geoReady: false,
      // 中继端口与 IP 都由连接路径在 TUN 启动前算好传进来
      gostRelayPorts: const {'gost 测试': 12345},
      gostExcludeAddress: exclude,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // 本地假 ws 服务端 + 真实 DNS 解析：flutter_test 默认 mock HttpClient
  HttpOverrides.global = null;

  group('TUN 配置排除 gost 中继直连 IP', () {
    test('route-exclude-address 覆盖所有 gost 主机 IP（/32）', () {
      final tun = _build(exclude: ['203.0.113.7/32', '198.51.100.9/32'])['tun']
          as Map;
      final excludes = (tun['route-exclude-address'] as List).cast<String>();
      expect(excludes, contains('203.0.113.7/32'));
      expect(excludes, contains('198.51.100.9/32'));
      // 局域网排除项仍在（bypassLan 默认 true）
      expect(excludes, contains('192.168.0.0/16'));
    });

    test('bypassLan=false 时也必须排除 gost IP', () {
      final tun =
          _build(exclude: ['203.0.113.7/32'], bypassLan: false)['tun'] as Map;
      final excludes = (tun['route-exclude-address'] as List).cast<String>();
      expect(excludes, ['203.0.113.7/32'],
          reason: '关掉局域网直连不能连带把 gost 中继的排除项也关掉');
    });

    test('auto-route=false（移动端 fd 注入）由系统路由接管，不写排除项', () {
      final tun =
          _build(exclude: ['203.0.113.7/32'], tunAutoRoute: false)['tun']
              as Map;
      expect(tun.containsKey('route-exclude-address'), isFalse);
    });

    test('非 TUN 模式没有 tun 段', () {
      expect(_build(tunMode: 'off').containsKey('tun'), isFalse);
    });
  });

  group('TUN 前解析远端真实 IP', () {
    test('IP 字面量直接返回，不做 DNS', () async {
      expect(await GostWsRelay.resolveForTun('203.0.113.7'),
          ['203.0.113.7']);
    });

    test('域名解析出 IPv4（localhost 走 hosts，无需外网）', () async {
      final ips = await GostWsRelay.resolveForTun('localhost');
      expect(ips, contains('127.0.0.1'));
    });

    test('解析失败返回空，让中继退回域名直连（不阻断连接）', () async {
      final ips =
          await GostWsRelay.resolveForTun('no-such-host.invalid');
      expect(ips, isEmpty);
    });
  });

  group('中继：IP 建连 + Host 头 = 原域名', () {
    late HttpServer fake;
    String? seenHost;
    String? seenPath;
    String? seenAuth;

    setUp(() async {
      fake = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final got = Completer<void>();
      fake.listen((req) async {
        seenHost = req.headers.value('host') ?? '';
        seenPath = req.uri.path;
        seenAuth = req.headers.value('authorization') ?? '';
        try {
          final ws = await WebSocketTransformer.upgrade(req);
          // 中继连上后会先发 socks5 greeting：回「无需认证」让它继续
          ws.add(const [0x05, 0x00]);
          ws.listen((_) {}, onError: (_) {}, onDone: () {});
        } catch (_) {}
        if (!got.isCompleted) got.complete();
      });
      addTearDown(() => fake.close(force: true));
      addTearDown(GostWsRelay.instance.stopAll);
    });

    test('Host 头是 gost 原域名（而不是 127.0.0.1/IP）', () async {
      // server 用回环 IP（稳定可连），vhost 用不可解析域名：只有 Host 头
      // 正确、且中继用 IP 建连时，这条连接才可能成功。
      final node = _gost(
        server: '127.0.0.1',
        port: fake.port,
        wsHost: 'vhost.example',
      );
      final port = await GostWsRelay.instance.start(node);
      expect(port, isNotNull);

      // 本地 socks5 客户端触发中继建连（greeting：[5,1,0]）
      final client = await Socket.connect('127.0.0.1', port!);
      client.add(const [0x05, 0x01, 0x00]);

      // 等假服务端收到 ws 升级请求
      final sw = Stopwatch()..start();
      while (sw.elapsed < const Duration(seconds: 5) &&
          (seenHost == null || seenHost!.isEmpty)) {
        await Future.delayed(const Duration(milliseconds: 50));
      }
      client.destroy();
      expect(seenHost, 'vhost.example',
          reason: 'IP 直连时 Host 必须是原域名，否则远端按 vhost 分流会失败');
      expect(seenPath, '/gost');
      expect(seenAuth, startsWith('Basic '));
    });
  });
}
