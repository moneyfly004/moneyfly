import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:moneyfly/core/models/models.dart';
import 'package:moneyfly/core/proxy/gost_ws_relay.dart';
import 'package:moneyfly/core/proxy/mihomo_config.dart';
import 'package:moneyfly/core/services/subscription_service.dart';

// Shadowrocket 风格 socks+gost 链接（Anycast）
String _link({
  String user = 'pro:u5798857',
  String pass = '7cc69784-9387-42f0-8e40-6486e51da696',
  String host = '149.102.253.132',
  int port = 80,
  String path = '/gost',
  String remarks = '香港专线3 「推荐」',
}) {
  final userinfo = Uri.encodeComponent(user);
  final body = base64.encode(utf8.encode('$userinfo:$pass@$host:$port'));
  final gost = base64.encode(utf8.encode(jsonEncode({
    'path': path,
    'host': host,
    'route': 'ws',
  })));
  return 'socks://$body?remarks=${Uri.encodeComponent(remarks)}&udp=1&gost=$gost';
}

void main() {
  group('socks+gost 链接解析', () {
    test('base64(userinfo@host:port) + gost 参数', () {
      final nodes = SubscriptionService.parseBase64Nodes(_link());
      expect(nodes, hasLength(1));
      final n = nodes.single;
      expect(n.type, 'socks+gost');
      expect(n.server, '149.102.253.132');
      expect(n.port, 80);
      expect(n.wsPath, '/gost');
      expect(n.host, '149.102.253.132');
      expect(n.username, 'pro:u5798857');
      expect(n.password, '7cc69784-9387-42f0-8e40-6486e51da696');
      expect(n.tag, '香港专线3 「推荐」');
      expect(n.tls, isFalse);
      expect(n.raw['gost'], isA<Map>());
      expect((n.raw['gost'] as Map)['route'], 'ws');
    });

    test('普通 socks5 链接不受影响', () {
      final n = SubscriptionService.parseBase64Nodes(
              'socks5://user:pass@1.2.3.4:1080#普通')
          .single;
      expect(n.type, 'socks5');
      expect(n.server, '1.2.3.4');
      expect(n.port, 1080);
      expect(n.username, 'user');
      expect(n.password, 'pass');
    });

    test('gost.route=wss 时标记 tls', () {
      final body = base64.encode(utf8.encode('u:p@h.example.com:443'));
      final gost = base64.encode(utf8.encode(jsonEncode({
        'path': '/tunnel',
        'host': 'cdn.example.com',
        'route': 'wss',
      })));
      final n = SubscriptionService.parseBase64Nodes(
              'socks://$body?remarks=wss节点&gost=$gost')
          .single;
      expect(n.type, 'socks+gost');
      expect(n.tls, isTrue);
      expect(n.host, 'cdn.example.com');
      expect(n.wsPath, '/tunnel');
    });
  });

  group('mihomo 配置', () {
    test('socks+gost → 本地 socks5 中继端口', () async {
      final node = SubscriptionService.parseBase64Nodes(_link()).single;
      final port = await GostWsRelay.instance.start(node);
      addTearDown(GostWsRelay.instance.stopAll);
      expect(port, isNotNull);
      final cfg = MihomoConfigBuilder.build(
        nodes: [node],
        selectedTag: node.tag,
        smartMode: false,
        localPort: 2080,
        clashApiPort: 9090,
        geoReady: false,
      );
      final proxies = (cfg['proxies'] as List).cast<Map>();
      expect(proxies, hasLength(1));
      final p = proxies.single;
      expect(p['type'], 'socks5');
      expect(p['server'], '127.0.0.1');
      expect(p['port'], port);
      expect(p['name'], node.tag);
      expect(p['udp'], isTrue);
      expect(p.containsKey('gost'), isFalse);
      // 原始类型不能漏进内核配置
      expect(proxies.any((e) => e['type'] == 'socks+gost'), isFalse);
    });

    test('ensureFromConfig：内核启动前补齐中继并回填端口', () async {
      final node = SubscriptionService.parseBase64Nodes(_link()).single;
      final firstPort = await GostWsRelay.instance.start(node);
      final cfg = MihomoConfigBuilder.build(
        nodes: [node],
        selectedTag: node.tag,
        smartMode: false,
        geoReady: false,
      );
      expect(cfg['_gostRelayNodes'], isA<List>());
      await GostWsRelay.instance.stopAll();

      await GostWsRelay.instance.ensureFromConfig(cfg);
      addTearDown(GostWsRelay.instance.stopAll);
      expect(cfg.containsKey('_gostRelayNodes'), isFalse,
          reason: '_ 元数据不能漏进内核配置');
      final proxy = (cfg['proxies'] as List).cast<Map>().single;
      expect(proxy['type'], 'socks5');
      expect(proxy['server'], '127.0.0.1');
      expect(proxy['port'], GostWsRelay.instance.portFor(node));
      expect(proxy['port'], isNot(0));
      expect(firstPort, isNotNull);
    });

    test('中继未启动时跳过该节点（不产生死端口）', () async {
      await GostWsRelay.instance.stopAll();
      final node = SubscriptionService.parseBase64Nodes(_link()).single;
      final cfg = MihomoConfigBuilder.build(
        nodes: [node],
        selectedTag: node.tag,
        smartMode: false,
        geoReady: false,
        gostRelayPorts: const {},
      );
      expect(cfg['proxies'], isEmpty);
      final group = (cfg['proxy-groups'] as List).first as Map;
      expect(group['proxies'], ['DIRECT']);
    });
  });

  group('中继真实转发（本地假 gost 服务端）', () {
    late ServerSocket echo;
    late HttpServer fakeGost;
    late ProxyNode node;

    setUp(() async {
      echo = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      echo.listen((s) {
        s.listen(s.add, onDone: s.destroy, onError: (_) => s.destroy());
      });
      fakeGost = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      unawaited(_serveFakeGost(fakeGost));
      node = ProxyNode(
        tag: 'fake-gost',
        type: 'socks+gost',
        server: '127.0.0.1',
        port: fakeGost.port,
        username: 'pro:u5798857',
        password: 'token',
        wsPath: '/gost',
        host: '127.0.0.1',
        raw: const {
          'name': 'fake-gost',
          'type': 'socks+gost',
          'server': '127.0.0.1',
          'port': 0,
          'ws-opts': {
            'path': '/gost',
            'headers': {'Host': '127.0.0.1'},
          },
          'gost': {'path': '/gost', 'host': '127.0.0.1', 'route': 'ws'},
        },
      );
    });

    tearDown(() async {
      await GostWsRelay.instance.stopAll();
      await fakeGost.close(force: true);
      await echo.close();
    });

    test('本地 socks5 → ws → 远端 socks5 → echo', () async {
      final relayPort = await GostWsRelay.instance.start(node);
      expect(relayPort, isNotNull);

      final sock = await Socket.connect(InternetAddress.loopbackIPv4, relayPort!);
      final cr = _Reader(sock);
      sock.add([0x05, 0x01, 0x00]);
      final greet = await cr.read(2);
      expect(greet, [0x05, 0x00]);

      final targetPort = echo.port;
      final req = <int>[
        0x05, 0x01, 0x00, 0x01,
        127, 0, 0, 1,
        (targetPort >> 8) & 0xff, targetPort & 0xff,
      ];
      sock.add(req);
      final rep = await cr.read(10);
      expect(rep[1], 0x00, reason: '远端应回 CONNECT 成功');

      sock.write('ping-over-gost');
      final back = await cr.read(14);
      expect(utf8.decode(back), 'ping-over-gost');
      sock.destroy();
    });

    test('stopAll 关闭本地监听（不泄漏端口）', () async {
      final relayPort = await GostWsRelay.instance.start(node);
      expect(relayPort, isNotNull);
      await GostWsRelay.instance.stopAll();
      await expectLater(
        Socket.connect(InternetAddress.loopbackIPv4, relayPort!,
            timeout: const Duration(seconds: 1)),
        throwsA(anything),
      );
      expect(GostWsRelay.instance.portFor(node), isNull);
    });
  });
}

Future<void> _serveFakeGost(HttpServer server) async {
  await for (final req in server) {
    if (req.uri.path != '/gost' ||
        req.headers.value('authorization') !=
            'Basic ${base64.encode(utf8.encode('pro:u5798857:token'))}') {
      req.response.statusCode = 401;
      await req.response.close();
      continue;
    }
    final ws = await WebSocketTransformer.upgrade(req);
    unawaited(_fakeSocksOverWs(ws));
  }
}

Future<void> _fakeSocksOverWs(WebSocket ws) async {
  final r = _Reader(ws.map<List<int>>((e) => e is String ? utf8.encode(e) : e as List<int>));
  try {
    final greet = await r.read(2);
    if (greet[0] != 5) return;
    final methods = await r.read(greet[1]);
    if (!methods.contains(2)) {
      ws.add([5, 0xff]);
      return;
    }
    ws.add([5, 2]);
    final auth = await r.read(2);
    final ulen = auth[1];
    final u = utf8.decode(await r.read(ulen));
    final plen = (await r.read(1))[0];
    final p = utf8.decode(await r.read(plen));
    if (u != 'pro:u5798857' || p != 'token') {
      ws.add([1, 1]);
      return;
    }
    ws.add([1, 0]);

    final head = await r.read(4);
    final atyp = head[3];
    String host;
    if (atyp == 1) {
      final a = await r.read(4);
      host = a.join('.');
    } else if (atyp == 3) {
      final l = (await r.read(1))[0];
      host = utf8.decode(await r.read(l));
    } else {
      host = (await r.read(16)).join(':');
    }
    final pb = await r.read(2);
    final port = (pb[0] << 8) | pb[1];
    final target = await Socket.connect(host, port);
    ws.add([5, 0, 0, 1, 0, 0, 0, 0, 0, 0]);
    target.listen(ws.add, onDone: target.destroy, onError: (_) => target.destroy());
    while (await r.next()) {
      target.add(r.current);
    }
    target.destroy();
  } catch (_) {
  } finally {
    await ws.close();
  }
}

class _Reader {
  _Reader(Stream<List<int>> s) : _it = StreamIterator(s);
  final StreamIterator<List<int>> _it;
  final List<int> _buf = [];

  Future<List<int>> read(int n) async {
    while (_buf.length < n) {
      if (!await _it.moveNext()) throw const SocketException('closed');
      _buf.addAll(_it.current);
    }
    final out = _buf.sublist(0, n);
    _buf.removeRange(0, n);
    return out;
  }

  Future<bool> next() => _it.moveNext();

  List<int> get current => _it.current;
}
