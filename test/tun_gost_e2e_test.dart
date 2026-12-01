@Tags(['e2e'])
library;

// 真实 macOS TUN 端到端（A/B 对照）：
//   同一中继、同一内核、同一节点，唯一变量是 tun.route-exclude-address 是否
//   包含 gost 远端 IP：
//     A（EXPECT_FAIL=1，模拟修复前）：不排除 → 中继的 ws 连接被 TUN 抓回同一个
//       socks 出站 → 自环 → `curl --noproxy '*' gstatic/204` 必然超时；
//     B（默认，修复后）：排除远端 IP → 中继直连 → 204。
//
// 运行（TUN 需 root；本机测试包的 sudoers 已授权该内核路径）：
//   MONEYFLY_TUN_E2E=1 flutter test test/tun_gost_e2e_test.dart --tags e2e
//   MONEYFLY_TUN_E2E=1 MONEYFLY_TUN_E2E_EXPECT_FAIL=1 \
//     flutter test test/tun_gost_e2e_test.dart --tags e2e
//
// 安全性：不管理系统代理、不改其它 VPN 配置；内核用 `sudo -n <kernel> -d <tmp>`
// 启动，测完对 sudo 进程发 SIGTERM（已实测会转发给 root 内核），内核优雅退出并
// 删除 utun 路由。若检测到已有 TUN 在接管路由，直接 skip，绝不抢占。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:moneyfly/core/proxy/gost_ws_relay.dart';
import 'package:moneyfly/core/proxy/mihomo_config.dart';
import 'package:moneyfly/core/services/subscription_service.dart';

const _defaultSub = 'https://nodes.icandoit.eu.org/nodes/app_test_nodes.txt';
const _defaultKernel =
    '/Users/apple/Downloads/MoneyFly-gost-test.app/Contents/MacOS/mihomo';
const _workDir = '/tmp/mf_tun_e2e/kernel_tun';
const _apiPort = 19090;
const _mixedPort = 17890;
const _probeUrl = 'https://www.gstatic.com/generate_204';
// 本机 LAN DNS 对 www.gstatic.com 会返回被污染的 220.181.174.34（实测），
// 污染 IP 会让「TUN 是否自环」的 A/B 混入 DNS 因素；固定一个可用的 gstatic
// 边缘 IP（SNI 仍是 www.gstatic.com，证书校验正常）只测数据面：
// 不排除远端 IP 时它必然被 TUN 抓回自环，排除后应 204。
const _probeResolve = 'www.gstatic.com:443:142.250.66.196';

bool get _enabled =>
    Platform.environment['MONEYFLY_TUN_E2E'] == '1' && Platform.isMacOS;
bool get _expectFail =>
    Platform.environment['MONEYFLY_TUN_E2E_EXPECT_FAIL'] == '1';

Future<String> _fetchSub() async {
  final url = Platform.environment['MONEYFLY_SUB_URL'] ?? _defaultSub;
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 20);
  try {
    final req = await client.getUrl(Uri.parse(url));
    final res = await req.close();
    final body = await utf8.decodeStream(res);
    if (res.statusCode != 200) throw StateError('订阅 HTTP ${res.statusCode}');
    return body;
  } finally {
    client.close(force: true);
  }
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

Future<int> _directCode() async {
  final r = await _curl([
    '--noproxy',
    '*',
    '--resolve',
    _probeResolve,
    '-o',
    '/dev/null',
    '-w',
    '%{http_code}',
    _probeUrl,
  ]);
  return int.tryParse(r.out.trim()) ?? 0;
}

/// 目标 IP 当前走哪个网卡（route -n get）。
String _ifaceFor(String ip) {
  final r = Process.runSync('route', ['-n', 'get', ip]);
  for (final line in '${r.stdout}'.split('\n')) {
    final t = line.trim();
    if (t.startsWith('interface:')) return t.substring(10).trim();
  }
  return '';
}

bool _anyTunRoute() {
  final r = Process.runSync('netstat', ['-rn', '-f', 'inet']);
  return RegExp(r'\butun\d+\b').hasMatch('${r.stdout}');
}

Future<bool> _apiReady(String secret) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
  try {
    final req =
        await client.getUrl(Uri.parse('http://127.0.0.1:$_apiPort/version'));
    if (secret.isNotEmpty) req.headers.set('Authorization', 'Bearer $secret');
    final res = await req.close();
    await res.drain<void>();
    return res.statusCode == 200;
  } catch (_) {
    return false;
  } finally {
    client.close(force: true);
  }
}

Future<Map<String, dynamic>?> _apiConfigs(String secret) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 3);
  try {
    final req =
        await client.getUrl(Uri.parse('http://127.0.0.1:$_apiPort/configs'));
    if (secret.isNotEmpty) req.headers.set('Authorization', 'Bearer $secret');
    final res = await req.close();
    final body = await utf8.decodeStream(res);
    return jsonDecode(body) as Map<String, dynamic>;
  } catch (_) {
    return null;
  } finally {
    client.close(force: true);
  }
}

Future<void> _waitFor(Future<bool> Function() cond, Duration timeout) async {
  final sw = Stopwatch()..start();
  while (sw.elapsed < timeout) {
    if (await cond()) return;
    await Future.delayed(const Duration(milliseconds: 300));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // flutter_test 默认 mock HttpClient（返回 400）：本测试要真连订阅/Clash API
  HttpOverrides.global = null;

  final skip = _enabled ? null : '需 MONEYFLY_TUN_E2E=1 且 macOS';

  test(
    'TUN 下 gost 节点：排除远端 IP 后应 204（A/B 对照见注释）',
    skip: skip,
    timeout: const Timeout(Duration(minutes: 4)),
    () async {
      final raw = await _fetchSub();
      final nodes = SubscriptionService.parseClashYaml(raw);
      final gost = nodes.where(GostWsRelay.isGost).toList();
      expect(gost, isNotEmpty);
      final node = gost.first;
      if (node.tls == true) {
        // 这批订阅全是 ws；wss 的 SNI 由中继用 SecureSocket host=域名 保证，
        // 本用例不覆盖（避免依赖本机证书环境）。
        // ignore: avoid_print
        print('SKIP: 选中节点是 wss，本用例只覆盖 ws');
        return;
      }
      // 其它 VPN/App 的 TUN 正在接管路由时，绝不抢占：直接 skip。
      if (_anyTunRoute()) {
        // ignore: avoid_print
        print('SKIP: 已有 utun 路由在生效（其它 VPN/App TUN），不抢占');
        return;
      }
      // ignore: avoid_print
      print('NODE=${node.tag} server=${node.server}:${node.port}');

      final port = await GostWsRelay.instance.start(node);
      addTearDown(GostWsRelay.instance.stopAll);
      expect(port, isNotNull);
      final excludes = _expectFail
          ? const <String>[]
          : GostWsRelay.instance.excludeAddresses;
      // ignore: avoid_print
      print('EXCLUDE=$excludes');
      expect(_expectFail || excludes.isNotEmpty, isTrue,
          reason: '修复后中继必须能给出远端 IP 的排除项');

      final cfg = MihomoConfigBuilder.build(
        nodes: [node],
        selectedTag: node.tag,
        smartMode: true,
        tunMode: 'force',
        tunAutoRoute: true,
        localPort: _mixedPort,
        clashApiPort: _apiPort,
        geoReady: false,
        gostRelayPorts: GostWsRelay.instance.ports,
        gostExcludeAddress: excludes,
      );
      // 修复组只让探针 IP 走 select，其余 DIRECT：App 真实配置有
      // GEOSITE/GEOIP,CN 直连，不会把全部系统流量压进同一条 gost 中继；
      // 本用例没有 geo 数据，用显式规则等价隔离（否则中继被系统流量淹没，
      // 测到的是过载而不是自环修复）。
      if (!_expectFail) {
        cfg['rules'] = [
          'IP-CIDR,142.250.66.196/32,select',
          'MATCH,DIRECT',
        ];
      }
      final secret = cfg['secret']?.toString() ?? '';
      final tun = cfg['tun'] as Map;
      // ignore: avoid_print
      print('TUN_SECTION=$tun');
      cfg.remove('_gostRelayNodes');

      final dir = Directory(_workDir);
      if (dir.existsSync()) dir.deleteSync(recursive: true);
      dir.createSync(recursive: true);
      final configPath = '${dir.path}/config.yaml';
      await File(configPath)
          .writeAsString(MihomoConfigBuilder.encode(cfg), flush: true);

      final kernel =
          Platform.environment['MONEYFLY_TUN_MIHOMO'] ?? _defaultKernel;
      expect(File(kernel).existsSync(), isTrue, reason: '缺少内核：$kernel');

      final before = _ifaceFor(node.server);
      final proc = await Process.start(
        'sudo',
        ['-n', kernel, '-d', dir.path],
        environment: {'PATH': Platform.environment['PATH'] ?? ''},
      );
      final logs = StringBuffer();
      proc.stdout.transform(utf8.decoder).listen(logs.write);
      proc.stderr.transform(utf8.decoder).listen(logs.write);

      var stopped = false;
      Future<void> stopKernel() async {
        if (stopped) return;
        stopped = true;
        try {
          Process.killPid(proc.pid, ProcessSignal.sigterm);
        } catch (_) {}
        try {
          await proc.exitCode.timeout(const Duration(seconds: 8));
        } catch (_) {
          try {
            Process.killPid(proc.pid, ProcessSignal.sigkill);
          } catch (_) {}
        }
      }

      addTearDown(() async {
        await stopKernel();
        await Future.delayed(const Duration(seconds: 1));
      });

      await _waitFor(() => _apiReady(secret), const Duration(seconds: 20));
      expect(await _apiReady(secret), isTrue,
          reason: '内核未就绪（TUN 需要 root）：${logs.toString().trim()}');
      final apiCfg = await _apiConfigs(secret);
      final dev = (apiCfg?['tun'] as Map?)?['device']?.toString() ?? '';
      // ignore: avoid_print
      print('TUN_DEVICE=$dev tun.enable=${(apiCfg?['tun'] as Map?)?['enable']}');
      expect(dev, isNotEmpty, reason: 'TUN 没有起来：${logs.toString()}');
      // 等路由真正生效（不同 mihomo 版本取到的 utun 号不同）
      await _waitFor(
        () async => _ifaceFor('1.1.1.1').startsWith('utun'),
        const Duration(seconds: 10),
      );

      final targetIface = _ifaceFor(node.server);
      // ignore: avoid_print
      print('TARGET_IFACE=$before -> $targetIface');

      final code = await _directCode();
      // ignore: avoid_print
      print('TUN_DIRECT_204=$code');
      final tail = logs.toString();
      final loop = tail
          .split('\n')
          .where((l) =>
              l.contains('deadline exceeded') ||
              l.contains('198.18.') ||
              l.contains('hanshake error'))
          .take(6)
          .join('\n');
      // ignore: avoid_print
      print('KERNEL_LOOP_LINES:\n$loop');

      if (_expectFail) {
        // 修复前：中继被 TUN 抓回同一个 socks 出站 → 必然不是 204
        expect(code, isNot(204),
            reason: '对照组（未排除远端 IP）竟然通了，A/B 前提不成立');
        // 目标 IP 应该被 TUN 抓走（证明自环链路存在）
        expect(targetIface, startsWith('utun'),
            reason: '未排除时目标 IP 应走 utun，否则 TUN 未真正接管');
      } else {
        expect(code, 204,
            reason: 'TUN 下无法上网（修复后应 204）：\n'
                '${tail.split('\n').take(60).join('\n')}');
        expect(targetIface, isNot(startsWith('utun')),
            reason: '远端 IP 必须被 route-exclude-address 排除在 TUN 之外');
      }

      await stopKernel();
      await _waitFor(
        () async => !(await _apiReady(secret)),
        const Duration(seconds: 8),
      );
      await Future.delayed(const Duration(seconds: 1));
      // 清理后直连必须恢复（不把用户的网卡/路由留在 TUN 上）
      final restored = await _directCode();
      // ignore: avoid_print
      print('RESTORED_DIRECT_204=$restored');
      expect(restored, 204, reason: '测试后直连未恢复，可能残留 TUN 路由');
    },
  );
}
