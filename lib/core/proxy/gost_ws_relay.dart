import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../models/models.dart';
import '../services/app_log.dart';

// Anycast 的 socks+gost（Shadowrocket 风格）节点：链路上没有可直连的 socks5，
// 而是「本机 socks5 → WebSocket(/gost) → 服务端 gost → 目标」。mihomo 不认
// gost 参数，所以由本文件在 127.0.0.1 上起一个真正的 socks5 入口：
//   mihomo(socks5 出站, 无认证) → 本中继 → ws(Authorization: Basic) → 远端 gost
// 远端 gost 的 socks5 要求 RFC1929 用户名/密码（握手回 0x02，只给 0x00 会被
// 回 0xFF），因此中继在把本地请求转发给远端之前，先用自己的凭据完成一次
// 远端握手，之后两侧都是原始 socks5 流，按字节双向转发即可（CONNECT/UDP
// ASSOCIATE 都透传）。
class GostWsRelay {
  GostWsRelay._();

  static final GostWsRelay instance = GostWsRelay._();

  final Map<String, _RelayListener> _listeners = {};

  static bool isGost(ProxyNode n) =>
      n.type == 'socks+gost' || n.raw['type'] == 'socks+gost';

  int? portFor(ProxyNode node) => _listeners[node.tag]?.port;

  // tag → 本地端口快照。配置生成在 compute isolate 里跑，拿不到本 isolate 的
  // 单例状态，所以调用方必须把这个 map 传进去（见 MihomoConfigBuilder）。
  Map<String, int> get ports => {
    for (final e in _listeners.entries) e.key: e.value.port,
  };

  bool get isRunning => _listeners.isNotEmpty;

  // 中继必须直连的远端真实 IP（mihomo tun.route-exclude-address 用 /32）。
  // 去重：任播节点可能解析到同一个 IP。
  List<String> get excludeAddresses {
    final out = <String>{};
    for (final l in _listeners.values) {
      for (final ip in l.spec.resolvedIps) {
        if (!_isFakeIp(ip)) out.add('$ip/32');
      }
    }
    return out.toList(growable: false);
  }

  // TUN 启动前把远端域名解析成真实 IPv4。顺序很重要：TUN 的 dns-hijack +
  // fake-ip 生效后，系统解析会返回 198.18.x.x，中继拿它建连就会自环。
  static Future<List<String>> resolveForTun(String host) async {
    if (host.isEmpty) return const [];
    final literal = InternetAddress.tryParse(host);
    if (literal != null) {
      // ipv6 不参与：TUN 配置固定 ipv6:false，排除项也按 /32 写
      if (literal.type != InternetAddressType.IPv4) return const [];
      return _isFakeIp(host) ? const [] : [host];
    }
    try {
      final list = await InternetAddress.lookup(
        host,
        type: InternetAddressType.IPv4,
      ).timeout(const Duration(seconds: 4));
      final out = <String>{};
      for (final a in list) {
        if (a.type != InternetAddressType.IPv4) continue;
        // TUN 已生效时系统 DNS 返回 fake-ip：不是真实可达地址，不能直连
        if (_isFakeIp(a.address)) continue;
        out.add(a.address);
      }
      return out.toList(growable: false);
    } catch (_) {
      return const [];
    }
  }

  // 198.18.0.0/16 是 mihomo 默认 fake-ip 段，不是可路由的真实地址。
  static bool _isFakeIp(String ip) {
    final a = InternetAddress.tryParse(ip);
    if (a == null || a.type != InternetAddressType.IPv4) return false;
    final b = a.rawAddress;
    return b.length == 4 && b[0] == 198 && b[1] == 18;
  }

  Future<Map<String, int>> startAll(
    Iterable<ProxyNode> nodes, {
    bool prune = true,
  }) async {
    final wanted = <String, ProxyNode>{};
    for (final n in nodes) {
      if (!isGost(n)) continue;
      wanted.putIfAbsent(n.tag, () => n);
    }
    if (prune) {
      for (final tag in _listeners.keys.toList()) {
        if (!wanted.containsKey(tag)) await _stopOne(tag);
      }
    }
    final out = <String, int>{};
    for (final n in wanted.values) {
      final port = await start(n);
      if (port != null) out[n.tag] = port;
    }
    return out;
  }

  Future<int?> start(ProxyNode node) async {
    if (!isGost(node)) return null;
    final spec = _RelaySpec.fromNode(node);
    if (spec == null) {
      AppLog.error('gost relay: 节点「${node.tag}」缺少 server/port，跳过');
      return null;
    }
    // 先解析（调用方保证此时 TUN 尚未生效，DNS 是真实的）。
    if (spec.resolvedIps.isEmpty) {
      spec.resolvedIps = await resolveForTun(spec.server);
    }
    final existing = _listeners[node.tag];
    if (existing != null && existing.spec.sameTarget(spec)) {
      return existing.port;
    }
    if (existing != null) await _stopOne(node.tag);
    try {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final listener = _RelayListener(server, spec);
      _listeners[node.tag] = listener;
      listener.serve();
      AppLog.conn(
        'gost relay「${node.tag}」127.0.0.1:${server.port} → '
        '${spec.tls ? 'wss' : 'ws'}://${spec.server}:${spec.port}${spec.path}',
      );
      return server.port;
    } catch (e) {
      AppLog.error('gost relay 启动失败（${node.tag}）：$e');
      return null;
    }
  }

  Future<void> _stopOne(String tag) async {
    final l = _listeners.remove(tag);
    if (l != null) {
      await l.close();
      AppLog.conn('gost relay「$tag」已停止');
    }
  }

  // 内核启动前的兜底：配置里带着 socks+gost 节点元数据（_gostRelayNodes，
  // 由 MihomoConfigBuilder 塞入、不会写进 YAML）。中继若因故没起来/端口变了，
  // 在这里补齐并把新端口回填到 proxies，保证内核拿到的是活端口。
  Future<void> ensureFromConfig(Map<String, dynamic> config) async {
    final raw = config.remove('_gostRelayNodes');
    if (raw is! List || raw.isEmpty) return;
    final nodes = <ProxyNode>[];
    for (final m in raw) {
      if (m is! Map) continue;
      final node = ProxyNode.fromClashMap(Map<String, dynamic>.from(m));
      if (isGost(node)) nodes.add(node);
    }
    if (nodes.isEmpty) return;
    final ports = await startAll(nodes);
    final proxies = config['proxies'];
    if (proxies is List) {
      for (final p in proxies) {
        if (p is! Map) continue;
        if (p['type'] != 'socks5' || p['server'] != '127.0.0.1') continue;
        final np = ports[p['name']?.toString()];
        if (np != null && np > 0) p['port'] = np;
      }
    }
    // 中继若是在这里才补起来的，配置生成时还没拿到 IP → TUN 排除项会漏，
    // 中继仍会被 TUN 抓回自环。把最终 IP 合并回配置再交给内核（幂等）。
    _mergeTunExclude(config);
  }

  // 只在 auto-route=true 时有效：fd 注入（iOS/Android）由系统下发路由，
  // 内核不建路由表，写了也不会生效。
  void _mergeTunExclude(Map<String, dynamic> config) {
    final tun = config['tun'];
    if (tun is! Map) return;
    if (tun['enable'] != true || tun['auto-route'] != true) return;
    final ips = excludeAddresses;
    if (ips.isEmpty) return;
    final merged = <String>{
      if (tun['route-exclude-address'] is List)
        for (final e in tun['route-exclude-address'] as List) e.toString(),
      ...ips,
    };
    tun['route-exclude-address'] = merged.toList(growable: false);
  }

  Future<void> stopAll() async {
    for (final tag in _listeners.keys.toList()) {
      await _stopOne(tag);
    }
  }
}

class _RelaySpec {
  _RelaySpec({
    required this.tag,
    required this.server,
    required this.port,
    required this.path,
    required this.wsHost,
    required this.user,
    required this.pass,
    required this.tls,
    required this.insecure,
  });

  final String tag;
  final String server;
  final int port;
  final String path;
  final String wsHost;
  final String user;
  final String pass;
  final bool tls;
  final bool insecure;

  /// TUN 启动前解析出的真实 IPv4（TUN 开启后 DNS 返回 fake-ip，必须用真实 IP 直连）。
  List<String> resolvedIps = const [];

  static _RelaySpec? fromNode(ProxyNode n) {
    if (n.server.isEmpty || n.port <= 0) return null;
    final gost = n.raw['gost'];
    final g = gost is Map ? gost : const {};
    final rawPath = n.wsPath ?? g['path']?.toString() ?? '/';
    final path = rawPath.isEmpty
        ? '/'
        : (rawPath.startsWith('/') ? rawPath : '/$rawPath');
    final wsHost = (n.host ?? g['host']?.toString() ?? '').trim();
    final route = g['route']?.toString().toLowerCase() ?? '';
    final tls = n.tls == true || route == 'wss';
    return _RelaySpec(
      tag: n.tag,
      server: n.server,
      port: n.port,
      path: path,
      wsHost: wsHost,
      user: (n.username ?? n.raw['username']?.toString() ?? '').trim(),
      pass: n.password ?? '',
      tls: tls,
      insecure: n.raw['skip-cert-verify'] == true,
    );
  }

  bool sameTarget(_RelaySpec o) =>
      server == o.server &&
      port == o.port &&
      path == o.path &&
      wsHost == o.wsHost &&
      user == o.user &&
      pass == o.pass &&
      tls == o.tls &&
      insecure == o.insecure;

  String get authHeader {
    if (user.isEmpty && pass.isEmpty) return '';
    return 'Basic ${base64.encode(utf8.encode('$user:$pass'))}';
  }
}

class _Spare {
  _Spare(this.ws, this.reader);

  final WebSocket ws;
  final _ByteReader reader;

  bool get usable => ws.readyState == WebSocket.open;
}

class _RelayListener {
  _RelayListener(this._server, this.spec);

  final ServerSocket _server;
  final _RelaySpec spec;
  final Set<Socket> _sockets = {};
  final Set<WebSocket> _websockets = {};
  final HttpClient _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 10)
    ..idleTimeout = const Duration(seconds: 30);
  bool _closed = false;
  _Spare? _spare;
  bool _spareWarming = false;

  int get port => _server.port;

  void serve() {
    _client.badCertificateCallback = (cert, host, p) => spec.insecure;
    _server.listen(
      (s) => unawaited(_handle(s)),
      onError: (_) {},
      cancelOnError: false,
    );
  }

  Future<void> close() async {
    _closed = true;
    final spare = _spare;
    _spare = null;
    if (spare != null) {
      try {
        await spare.ws.close().timeout(const Duration(milliseconds: 300));
      } catch (_) {}
    }
    await _server.close();
    for (final ws in _websockets.toList()) {
      try {
        // close() 会等对端回 close 帧：对方不响应时不能把 stopAll 拖死
        await ws.close().timeout(const Duration(milliseconds: 500));
      } catch (_) {}
    }
    for (final s in _sockets.toList()) {
      try {
        s.destroy();
      } catch (_) {}
    }
    _client.close(force: true);
  }

  // ---- WebSocket 预连池 ----
  // gost 链路每个新连接都要付出「WS 升级 + 远端 SOCKS5 认证」两次 RTT。
  // 这里提前把一条连接开好并完成认证，本地连接到来时直接取用；取用后异步补一条。
  Future<_Spare> _openAuthed() async {
    final ws = await _openWebSocket();
    final wr = _ByteReader(
      ws.map<List<int>>((e) => e is String ? utf8.encode(e) : e as List<int>),
    );
    await _remoteHandshake(ws, wr);
    _websockets.add(ws);
    return _Spare(ws, wr);
  }

  void _ensureSpare() {
    if (_closed || _spareWarming || _spare != null) return;
    _spareWarming = true;
    unawaited(() async {
      try {
        final sp = await _openAuthed();
        if (_closed) {
          await sp.ws.close().timeout(const Duration(milliseconds: 300));
          return;
        }
        _spare = sp;
      } catch (e) {
        AppLog.conn('gost relay「${spec.tag}」预热失败：$e');
      } finally {
        _spareWarming = false;
      }
    }());
  }

  Future<_Spare> _takeAuthed() async {
    for (var i = 0; i < 2; i++) {
      final sp = _spare;
      if (sp != null) {
        _spare = null;
        if (sp.usable) {
          _ensureSpare();
          return sp;
        }
        try {
          await sp.ws.close().timeout(const Duration(milliseconds: 200));
        } catch (_) {}
        continue;
      }
      final fresh = await _openAuthed();
      _ensureSpare();
      return fresh;
    }
    throw const _RelayFail('gost relay 预热连接不可用');
  }

  Future<void> _handle(Socket local) async {
    _sockets.add(local);
    local.setOption(SocketOption.tcpNoDelay, true);
    WebSocket? ws;
    final reader = _ByteReader(local);
    try {
      // 本地（mihomo）无认证握手：只接受 0x00
      final head = await reader.read(2);
      if (head[0] != 0x05) throw const _RelayFail('非 socks5 请求');
      final methods = await reader.read(head[1]);
      if (!methods.contains(0x00)) {
        local.add([0x05, 0xFF]);
        return;
      }
      // 远端 gost 的 socks5 需要用户名/密码认证：优先取预连池里已认证好的连接
      final sp = await _takeAuthed();
      ws = sp.ws;
      final wr = sp.reader;
      local.add(const [0x05, 0x00]);
      await local.flush();
      // 本地 CONNECT 请求原样转给远端（域名解析交给远端），再回传应答
      final req = await _readSocksRequest(reader);
      ws.add(req);
      final rep = await _readSocksReply(wr);
      local.add(rep);
      await local.flush();
      if (rep.length > 1 && rep[1] != 0x00) {
        // 远端明确拒绝（连接失败/命令不支持）：没有可转发的数据流
        return;
      }
      await Future.wait([
        _pump(
          reader,
          ws.add,
          onDone: () async {
            try {
              await ws!.close();
            } catch (_) {}
          },
        ),
        _pump(
          wr,
          local.add,
          onDone: () async {
            try {
              await local.flush();
            } catch (_) {}
          },
        ),
      ]);
    } catch (e) {
      if (e is! _RelayFail && e is! _RelayClosed && !_closed) {
        AppLog.conn('gost relay「${spec.tag}」连接结束：$e');
      }
    } finally {
      _sockets.remove(local);
      if (ws != null) _websockets.remove(ws);
      try {
        local.destroy();
      } catch (_) {}
      try {
        await ws?.close().timeout(const Duration(milliseconds: 500));
      } catch (_) {}
    }
  }

  Future<WebSocket> _openWebSocket() async {
    final scheme = spec.tls ? 'wss' : 'ws';
    // wss 时优先用 gost.host（server_name）作为 TLS SNI/证书域名；它解析失败
    // 再退回连接地址。ws(明文) 永远连 server，Host 头承载 vhost。
    final hosts = <String>[
      if (spec.tls && spec.wsHost.isNotEmpty) spec.wsHost,
      spec.server,
    ];
    Object? lastError;
    final vhost = spec.wsHost.isNotEmpty ? spec.wsHost : spec.server;
    final candidates = <String>[
      ...spec.resolvedIps,
      ...{...hosts}.where((h) => !spec.resolvedIps.contains(h)),
    ];
    for (final host in candidates) {
      final uri = Uri.parse('$scheme://$host:${spec.port}${spec.path}');
      final headers = <String, dynamic>{
        if (spec.authHeader.isNotEmpty) 'Authorization': spec.authHeader,
        if (vhost.isNotEmpty) 'Host': vhost,
      };
      try {
        return await WebSocket.connect(
          uri.toString(),
          headers: headers,
          customClient: _client,
        );
      } catch (e) {
        lastError = e;
        // 某些平台不允许覆盖 Host，去掉重试一次（IP 直连的节点本就不需要）
        if (headers.containsKey('Host')) {
          headers.remove('Host');
          try {
            return await WebSocket.connect(
              uri.toString(),
              headers: headers,
              customClient: _client,
            );
          } catch (e2) {
            lastError = e2;
          }
        }
      }
    }
    throw _RelayFail('WebSocket 连接失败：$lastError');
  }

  Future<void> _remoteHandshake(WebSocket ws, _ByteReader r) async {
    final useAuth = spec.user.isNotEmpty || spec.pass.isNotEmpty;
    ws.add([0x05, 0x01, useAuth ? 0x02 : 0x00]);
    final sel = await r.read(2);
    if (sel[0] != 0x05) throw const _RelayFail('远端 socks5 版本错误');
    if (sel[1] == 0xFF) throw const _RelayFail('远端拒绝认证方式');
    if (sel[1] == 0x02) {
      final u = utf8.encode(spec.user);
      final p = utf8.encode(spec.pass);
      if (u.length > 255 || p.length > 255) {
        throw const _RelayFail('凭据过长');
      }
      ws.add([0x01, u.length, ...u, p.length, ...p]);
      final ar = await r.read(2);
      if (ar[1] != 0x00) throw const _RelayFail('远端用户名/密码认证失败');
    } else if (sel[1] != 0x00) {
      throw _RelayFail('远端选择了不支持的认证方式 ${sel[1]}');
    }
  }

  Future<Uint8List> _readSocksRequest(_ByteReader r) async {
    final head = await r.read(4);
    final atyp = head[3];
    final tail = await _readAddrTail(r, atyp);
    return Uint8List.fromList([...head, ...tail]);
  }

  Future<Uint8List> _readSocksReply(_ByteReader r) async {
    final head = await r.read(4);
    final atyp = head[3];
    final tail = await _readAddrTail(r, atyp);
    return Uint8List.fromList([...head, ...tail]);
  }

  Future<List<int>> _readAddrTail(_ByteReader r, int atyp) async {
    switch (atyp) {
      case 0x01: // IPv4
        return r.read(4 + 2);
      case 0x03: // 域名
        final len = (await r.read(1))[0];
        return [len, ...await r.read(len + 2)];
      case 0x04: // IPv6
        return r.read(16 + 2);
      default:
        throw _RelayFail('不支持的地址类型 $atyp');
    }
  }

  Future<void> _pump(
    _ByteReader r,
    void Function(List<int>) sink, {
    required Future<void> Function() onDone,
  }) async {
    try {
      if (r.buffered.isNotEmpty) sink(r.buffered);
      while (await r.next()) {
        sink(r.current);
      }
    } catch (_) {
      // 任一端断开都算正常结束
    } finally {
      await onDone();
    }
  }
}

// 读 socks5 握手（定长字段）用的小缓冲：多读的字节要留给后续转发，
// 不能丢（mihomo 常把 greeting 与 CONNECT 一次写出来）。
class _ByteReader {
  _ByteReader(Stream<List<int>> stream)
    : _it = StreamIterator<List<int>>(stream);

  final StreamIterator<List<int>> _it;
  final List<int> _pending = [];

  List<int> get buffered => List<int>.unmodifiable(_pending);

  List<int> get current => _it.current;

  Future<bool> next() async {
    final ok = await _it.moveNext();
    return ok;
  }

  Future<Uint8List> read(int n) async {
    while (_pending.length < n) {
      if (!await _it.moveNext()) throw const _RelayClosed();
      _pending.addAll(_it.current);
    }
    final out = Uint8List.fromList(_pending.sublist(0, n));
    _pending.removeRange(0, n);
    return out;
  }
}

class _RelayClosed implements Exception {
  const _RelayClosed();
  @override
  String toString() => '连接已关闭';
}

class _RelayFail implements Exception {
  const _RelayFail(this.message);
  final String message;
  @override
  String toString() => message;
}
