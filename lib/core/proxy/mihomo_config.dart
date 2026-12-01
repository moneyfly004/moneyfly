import 'dart:math';

import '../models/models.dart';
import '../services/app_log.dart';
import 'gost_ws_relay.dart';

class MihomoConfigBuilder {
  static const _udpTlsTypes = {'hysteria', 'hysteria2', 'tuic'};

  MihomoConfigBuilder._();

  static String generateSecret() {
    final rng = Random.secure();
    return List.generate(
      16,
      (_) => rng.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }

  static Map<String, dynamic> build({
    required List<ProxyNode> nodes,
    required String selectedTag,
    required bool smartMode,
    String dns = '223.5.5.5',
    String tunMode = 'off',
    String logLevel = 'warning',
    String dnsMode = 'auto',
    bool bypassLan = true,
    int localPort = 2080,
    int clashApiPort = 9090,
    bool geoReady = true,
    String? clashApiSecret,
    String tunStack = 'gvisor',
    List<String> forceProxyDomains = const [],

    List<String> bypassDomains = const [],
    List<String> dnsNameservers = const [],
    List<String> fakeIpFilterExtra = const [],
    bool udpSkipCertVerify = true,
    bool tunAutoRoute = false,
    bool useMrsRuleSet = false,

    bool tunFdInjected = false,
    // socks+gost 节点的本地中继端口（tag → 127.0.0.1 端口）。配置生成在
    // compute isolate 里跑，拿不到主 isolate 的 GostWsRelay 单例，必须显式传入
    Map<String, int>? gostRelayPorts,

    List<String> gostExcludeAddress = const [],
  }) {
    final secret = clashApiSecret ?? generateSecret();
    final mode = smartMode ? 'rule' : 'global';
    final isTun = tunMode != 'off';
    // 端口健壮化：非法（<1024 / >65535 / 0）或两端口冲突时回退默认值。
    // 内核遇到非法端口只打 error 日志却**继续运行**、Clash API 仍返回 200，
    // App 因此误判「已连接」并把系统代理指向死端口 → 整机断网且无提示。
    final ports = _sanitizePorts(localPort, clashApiPort);
    // TUN 栈白名单：非法值会让内核 fatal 退出（Parse config error: invalid tun stack）
    final stack = const {'system', 'gvisor', 'mixed'}.contains(tunStack)
        ? tunStack
        : 'gvisor';
    // fake-ip 生效条件：显式选择，或 auto 且走 TUN（桌面 auto 保持传统解析）
    final useFakeIp =
        dnsMode == 'fake-ip' || (dnsMode != 'redir-host' && isTun);

    // 过滤掉面板伪节点（📢官网/⏰到期 等信息节点，server=baidu.com 等）
    final built = buildProxyMaps(
      nodes,
      udpSkipCertVerify: udpSkipCertVerify,
      gostRelayPorts: gostRelayPorts,
    );
    final proxies = built.proxies;
    final names = built.names;

    // select 组默认选中项放列表首位 —— mihomo 的 select 组启动时选中
    // proxies 列表第一项（无 YAML 指定选中的字段），保证重启后线路不丢
    final defaultNode = names.contains(selectedTag)
        ? selectedTag
        : (names.isNotEmpty ? names.first : null);
    final selectMembers = <String>[
      ?defaultNode,
      for (final n in names)
        if (n != defaultNode) n,
      'DIRECT',
    ];
    if (selectMembers.isEmpty) {
      // 无任何可用节点：仍给一个可解析的组，内核可启动（连接层会拦空节点）
      selectMembers.add('DIRECT');
    }

    // 规则列表（mihomo 首条匹配即停）
    final rules = <String>[
      // 用户自定义「直连名单」：优先级最高，名单内条目不走代理。
      // 三类条目按前缀映射：IP-CIDR: → IP-CIDR 规则；DOMAIN: → DOMAIN
      // 规则（精确域名）；其余（域名后缀）→ DOMAIN-SUFFIX 规则。
      for (final d in bypassDomains) ..._bypassRules(d),
      // 回环地址永远直连（内核 API / 本机服务必须可达）
      'IP-CIDR,127.0.0.0/8,DIRECT',
      // 局域网按设置直连
      if (bypassLan) ...[
        'IP-CIDR,10.0.0.0/8,DIRECT',
        'IP-CIDR,172.16.0.0/12,DIRECT',
        'IP-CIDR,192.168.0.0/16,DIRECT',
      ],
      // 「必须走代理」名单（内置默认 + 用户追加）：必须在 GEOSITE/GEOIP 之前。
      // 原因：chatgpt/gemini/linkedin/tiktok 这类站点，国内 DNS 常返回"被污染但
      // 落在 CN 段"的 IP → GEOIP,CN 命中 → DIRECT → 智能模式必然打不开；少数
      // 字节系 CDN 域名还被 geolocation-cn 收录 → GEOSITE,cn 命中 → 同样直连。
      // 显式置顶可以把这两种误判一次性盖掉（用户仍可用「直连名单」强制直连）。
      for (final d in _normalizeDomains([
        ...defaultForceProxyDomains,
        ...forceProxyDomains,
      ]))
        'DOMAIN-SUFFIX,$d,select',
      // 智能模式：国内直连（离线 country.mmdb / geosite.dat / cn.mrs；缺失则降级全代理）
      // iOS 走 RULE-SET,cn（.mrs 规则集）而不是 GEOSITE,cn —— 见 useMrsRuleSet
      if (geoReady) ...[
        if (useMrsRuleSet) 'RULE-SET,cn,DIRECT' else 'GEOSITE,cn,DIRECT',
        'GEOIP,CN,DIRECT',
      ],
      // 其余走代理（select 组，App 通过 Clash API 热切换选中）
      'MATCH,select',
    ];

    // 主 DNS 列表：显式传入的非空列表优先；否则回退单值 dns（兼容旧配置）
    final nameservers = dnsNameservers.isNotEmpty
        ? dnsNameservers
        : <String>[dns];

    final cfg = <String, dynamic>{
      // ===== 元数据（ProxyCore 读取后剥离，不写入配置文件）=====
      '_tunMode': tunMode,
      '_localPort': ports.localPort,
      '_clashApiPort': ports.clashApiPort,
      '_clashApiSecret': secret,

      // ===== mihomo 基础 =====
      // 本机 mixed 入站（HTTP + SOCKS5 同一端口，系统代理指向它）
      'mixed-port': ports.localPort,
      // Clash API 管理通道（切模式/切节点/测速/流量统计全部走这里）
      'external-controller': '127.0.0.1:${ports.clashApiPort}',
      'secret': secret,
      // 智能 = rule；全局 = global（PATCH /configs 热切换）
      'mode': mode,
      'log-level': logLevel,
      'ipv6': false,
      'allow-lan': false,
      // 入站连接不查进程（省资源；find-process-mode 需管理员权限）
      'find-process-mode': 'off',
      // 统一延迟计算口径（测速 UI 与内核一致）
      'unified-delay': true,
      'tcp-concurrent': false,
      // 显式关闭 geo 数据自动更新/下载：geosite.dat/country.mmdb 由 App 内置
      // assets 提供并随版本更新，内核不得在启动时联网检查/下载（国内网络直连
      // GitHub 被墙会卡 90s 甚至启动失败）。文件缺失时（异常）规则已降级，
      // 内核不会走到下载路径。
      'geo-auto-update': false,

      // ===== 域名嗅探（sniffer）=====
      // 为什么要开：TUN 场景下内核拿到的是**IP 包**，若 DNS 返回了被污染、
      // 或恰好落在国内网段的 IP，`GEOIP,CN` 就会把 chatgpt.com / linkedin.com
      // 这类站点判成直连 → 打不开（智能模式的典型故障）。嗅探从 TLS/HTTP
      // 握手里取回真实域名，规则改按域名匹配，路由判断立刻正确。
      // parse-pure-ip：只对「纯 IP 目标」嗅探，域名连接不额外解析（省开销）。
      // 只写 sniffer 最早期的三件套（enable / parse-pure-ip / sniff）：
      // iOS 内置的是 mihomo 1.10.0（gomobile 静态库），新版本才有的字段
      // （skip-domain / force-domain 等）在那上面会让内核 parse 失败直接退出。
      'sniffer': {
        'enable': true,
        'parse-pure-ip': true,
        'sniff': {
          'HTTP': {
            'ports': [80, 8080, 8880],
          },
          'TLS': {
            'ports': [443, 8443],
          },
        },
      },

      // ===== DNS =====
      // 桌面（系统代理/无 TUN）：内核内部解析用于 GEOSITE/GEOIP 规则匹配；
      // 不 listen（避免与本地 53/1053 冲突），不启用 fake-ip。
      // Android(TUN)：enhanced-mode fake-ip，域名路由防泄漏。
      //
      // 注意：不配置 fallback 到 8.8.8.8/1.1.1.1 —— 国内网络直连被墙，
      // 依赖 fallback 的解析会超时（实测会让 ssr 等「本地解析型」链路
      // 的 delay/建连全部失败）；nameserver 用用户主 DNS 列表（默认阿里
      // 223.5.5.5 / 腾讯 119.29.29.29），规则走域名直传。传入 dnsNameservers
      // 时用列表，否则回退单值 dns（旧配置兼容）。
      //
      // DNS 模式（dnsMode）：
      //   auto      默认 —— TUN 用 fake-ip；桌面不写 enhanced-mode
      //             （mihomo 默认 redir-host 传统解析，行为与旧版一致）
      //   fake-ip   全端 fake-ip（域名映射 198.18.x.x，TUN/防泄漏场景推荐）
      //   redir-host 全端传统模式（域名真实解析后直连）
      'dns': {
        'enable': true,
        if (useFakeIp) ...{
          'enhanced-mode': 'fake-ip',
          'fake-ip-range': '198.18.0.1/16',
          'fake-ip-filter': [
            // 本地/内网域名不做 fake-ip
            '*.local',
            'localhost.ptlogin2.qq.com',
            // 用户自定义追加（保持顺序、去空白行）
            ...fakeIpFilterExtra.where((e) => e.trim().isNotEmpty),
          ],
        } else if (dnsMode == 'redir-host')
          'enhanced-mode': 'redir-host',
        'nameserver': nameservers,
      },

      // ===== 规则集（iOS：.mrs，避免 GEOSITE 的 74MB 建索引开销）=====
      if (useMrsRuleSet && geoReady)
        'rule-providers': {
          'cn': {
            'type': 'file',
            'behavior': 'domain',
            'format': 'mrs',
            // 相对路径由内核按 homeDir 解析（扩展启动时把 cn.mrs 放到自己的 homeDir）
            'path': 'cn.mrs',
          },
        },

      // ===== 节点 =====
      // socks+gost 的原始节点元数据：ProxyCore 启动内核前用它确保本地中继
      // 真的在跑（_ 前缀不会写进 YAML，见 encode）
      if (nodes.any(GostWsRelay.isGost))
        '_gostRelayNodes': [
          for (final n in nodes)
            if (GostWsRelay.isGost(n))
              {
                ...n.raw,
                'name': n.tag,
                if (n.username != null) 'username': n.username,
                if (n.password != null) 'password': n.password,
              },
        ],
      'proxies': proxies,

      // ===== 代理组 =====
      // select：智能模式路由终点（规则 MATCH,select）。含 DIRECT 备用。
      'proxy-groups': [
        {'name': 'select', 'type': 'select', 'proxies': selectMembers},
        // GLOBAL 组由内核内置（全部节点 + DIRECT），无需在 YAML 声明；
        // 全局模式(mode=global)时流量自动走 GLOBAL，切节点用 PUT /proxies/GLOBAL
      ],

      // ===== 规则 =====
      'rules': rules,
    };

    // ===== TUN（仅 Android / 显式开启时）=====
    // Android：file-descriptor 由原生层注入（VpnService fd），路由与地址由
    // VpnService 全量下发 → 必须 auto-route:false（内核不改路由表，非 root 可用）。
    // 桌面：没有人注入 fd、也没有人下发路由，auto-route:false 等于内核完全不接管
    // 路由 → TUN 形同虚设（配 force 模式就是「显示已连接、零流量、零报错」）。
    // 桌面必须让内核自己建接口 + 推路由（需要管理员/root），故 auto-route:true。
    if (isTun) {
      cfg['tun'] = {
        'enable': true,
        'stack': stack,
        'auto-route': tunAutoRoute,
        // fd 注入场景（iOS PacketTunnel / Android VpnService）**必须**关掉自检：
        // 真机日志里 mihomo 的 monitor 会把 default interface 判成 `pdp_ip0`
        // （蜂窝），而设备实际走 Wi-Fi（en0）→ 所有出站 `dial tcp ...:443:
        // i/o timeout`，表现就是「连上了但一个网页都开不了」。
        // 关掉后由扩展注入的 `interface-name`（按 satisfied path 挑的真实网卡）
        // 独占生效；扩展在网络切换时会 PATCH /configs 更新它。
        'auto-detect-interface': !tunFdInjected,
        'dns-hijack': ['any:53'],
        // fd 注入场景（iOS 的 socketpair 桥）：关掉 Darwin 专属的 recvmsgx。
        // 见 tunFdInjected 的说明 —— 开着它内核会做 utun 专属 setsockopt 而启动失败。
        if (tunFdInjected) 'recvmsgx': false,
        // MTU 与 PacketTunnel 扩展下发的网络参数（1500）对齐：不写的话内核按默认
        // 9000 生成/重组报文，超过隧道 MTU 的包会被丢弃（大流量场景表现怪异）
        if (tunFdInjected) 'mtu': 1500,
        // 局域网在**路由层**就排除，与下面 bypassLan 的直连规则保持同一语义。
        // 只在规则层直连（旧行为）时，局域网包仍要先被 TUN 抓进去再靠规则绕回，
        // 对 NAS / 网络打印机 / mDNS、SSDP 局域网发现、局域网联机这类场景会变慢
        // 甚至找不到设备。bypassLan=false（用户明确要局域网走代理）时不排除。
        if (tunAutoRoute && (bypassLan || gostExcludeAddress.isNotEmpty))
          'route-exclude-address': [
            ...gostExcludeAddress,
            if (bypassLan) ...const [
              '127.0.0.0/8', // 回环（内核 API / 本机服务必须直连可达）
              '10.0.0.0/8',
              '172.16.0.0/12',
              '192.168.0.0/16',
              '169.254.0.0/16', // link-local
              '224.0.0.0/4', // 组播（mDNS/SSDP）
            ],
          ],
      };
    }

    return cfg;
  }

  static ({List<Map<String, dynamic>> proxies, List<String> names})
  buildProxyMaps(
    List<ProxyNode> nodes, {
    bool udpSkipCertVerify = true,
    Map<String, int>? gostRelayPorts,
  }) {
    // 没传端口时回退到本 isolate 的中继单例（同 isolate 的调用方/测试用）
    final relayPorts = gostRelayPorts ?? GostWsRelay.instance.ports;
    // 过滤掉面板伪节点（📢官网/⏰到期 等信息节点，server=baidu.com 等）
    final validNodes = nodes
        .where((n) => n.server.isNotEmpty && n.port > 0)
        .toList();
    // 去重（同名节点 mihomo 会静默覆盖，App 侧依赖 tag 唯一做测速/切换）
    final seen = <String>{};
    final proxies = <Map<String, dynamic>>[];
    for (final n in validNodes) {
      if (!seen.add(n.tag)) continue;
      // socks+gost（Anycast）：mihomo 不认 gost 参数，改指向本机 ws-socks5
      // 中继。中继没起来时**不要**输出指向死端口的 socks5（否则内核能加载、
      // 连接必超时），直接跳过该节点；连接路径会先 startAll 再生成配置。
      if (GostWsRelay.isGost(n)) {
        final relayPort = relayPorts[n.tag];
        if (relayPort == null || relayPort <= 0) {
          AppLog.error('gost 节点「${n.tag}」缺少本地中继端口，已从配置中跳过');
          continue;
        }
        proxies.add({
          'name': n.tag,
          'type': 'socks5',
          'server': '127.0.0.1',
          'port': relayPort,
          'udp': true,
        });
        continue;
      }
      // raw 以订阅解析为准；关键字段缺失（如测试构造/解析遗漏）时用
      // ProxyNode 字段兜底，保证内核能加载
      // （mihomo 对缺必填字段的节点直接报错：missing type / unset fields）
      final m = Map<String, dynamic>.from(n.raw);
      m.putIfAbsent('name', () => n.tag);
      m.putIfAbsent('type', () => n.type);
      m.putIfAbsent('server', () => n.server);
      m.putIfAbsent('port', () => n.port);
      m.putIfAbsent('uuid', () => n.uuid ?? '');
      m.putIfAbsent('password', () => n.password ?? '');
      m.putIfAbsent('cipher', () => n.cipher ?? '');
      final sni = n.sni;
      if (sni != null && sni.isNotEmpty) {
        m.putIfAbsent('servername', () => sni);
      }
      // 开启节点 UDP relay：不写则 mihomo 默认 udp=false，select/GLOBAL 组
      // 转发 UDP 时报「select UDP is not supported」，QUIC/HTTP3、游戏、
      // hysteria2/tuic 等 UDP 流量全部 fallback 到 DIRECT（走本地直连 →
      // 要么泄漏真实 IP、要么直接不通）。订阅节点已显式声明 udp 时尊重原值。
      m.putIfAbsent('udp', () => true);
      // 节点显式声明了 TLS（如 vless+tls），raw 缺失时补上，避免裸连 443
      if (n.tls == true && m['tls'] == null) {
        m['tls'] = true;
      }
      // base64/链接解析出的节点 raw 不是 Clash map 形态：把 network/ws
      // 路径/Host/flow 等转成 mihomo 认识的字段，否则 WS/TLS 节点会被按
      // 裸 TCP 直连处理（流量不通或 SNI 缺失）
      final network = n.network;
      if (network != null && network.isNotEmpty && m['network'] == null) {
        m['network'] = network;
        if (network == 'ws' && n.wsPath != null && n.wsPath!.isNotEmpty) {
          final wsOpts = <String, dynamic>{'path': n.wsPath};
          if (n.host != null && n.host!.isNotEmpty) {
            wsOpts['headers'] = {'Host': n.host};
          }
          m['ws-opts'] = wsOpts;
        }
      }
      if (n.flow != null && n.flow!.isNotEmpty && m['flow'] == null) {
        m['flow'] = n.flow;
      }
      // UDP + TLS 协议（hysteria / hysteria2 / tuic）的证书校验放宽。
      //
      // 实测（mihomo v1.19.30 + 本地内核实测某机场 17 个 hy2 节点）：
      // 链接里写 `insecure=0`（要求校验证书）时 **17/17 全部握手失败**，
      // 同一批节点改成不校验则 16/17 成功。原因是这类节点用「伪装 SNI」
      // （如 sni=api.push.apple.com），服务端证书根本不可能匹配该域名 ——
      // 只要校验就必然失败，而面板导出的链接又几乎都留着 insecure=0。
      // 结果是：节点能解析、能被内核加载，但一测速/一连接就失败，
      // 用户看到的是「这些节点测不了速」。
      //
      // 这里对这三种协议默认放宽（可在设置里关掉）；链接显式要求不校验时
      // 同样成立，节点自己写了 skip-cert-verify 则尊重订阅原值。
      if (udpSkipCertVerify && _udpTlsTypes.contains(n.type)) {
        m.putIfAbsent('skip-cert-verify', () => true);
      }
      proxies.add(m);
    }
    return (
      proxies: proxies,
      // 以真正写进配置的节点为准（gost 中继缺失时会被跳过，名字也不能留在
      // 代理组里，否则 mihomo 报 "proxy not found"）
      names: [for (final p in proxies) p['name'].toString()],
    );
  }

  static const List<String> defaultForceProxyDomains = [
    // AI
    'openai.com',
    'chatgpt.com',
    'chat.com',
    'oaistatic.com',
    'oaiusercontent.com',
    'anthropic.com',
    'claude.ai',
    'gemini.google.com',
    'aistudio.google.com',
    'generativelanguage.googleapis.com',
    'copilot.microsoft.com',
    'perplexity.ai',
    'grok.com',
    'x.ai',
    // 社交 / 内容
    'linkedin.com',
    'licdn.com',
    'tiktok.com',
    'tiktokv.com',
    'tiktokcdn.com',
    'tiktokcdn-us.com',
    'byteoversea.com',
    'ibytedtos.com',
    'musical.ly',
    'x.com',
    'twitter.com',
    'twimg.com',
    'facebook.com',
    'fbcdn.net',
    'instagram.com',
    'cdninstagram.com',
    'reddit.com',
    'redd.it',
    'redditmedia.com',
    'redditstatic.com',
    'telegram.org',
    't.me',
    'telegram.me',
    'telesco.pe',
    'discord.com',
    'discordapp.com',
    'discord.gg',
    'youtube.com',
    'youtu.be',
    'ytimg.com',
    'googlevideo.com',
    'ggpht.com',
    // 流媒体
    'netflix.com',
    'nflxvideo.net',
    'nflximg.net',
    'disneyplus.com',
    'spotify.com',
  ];

  static List<String> _normalizeDomains(Iterable<String> raw) {
    final out = <String>[];
    for (final v in raw) {
      var d = v.trim().toLowerCase();
      if (d.isEmpty) continue;
      if (d.contains('://')) d = d.split('://').last;
      if (d.contains('/')) d = d.split('/').first;
      if (d.startsWith('*.')) d = d.substring(2);
      d = d.replaceAll(RegExp(r'^\\.+'), '');
      if (d.isEmpty || out.contains(d)) continue;
      out.add(d);
    }
    return out;
  }

  static Map<String, dynamic> buildProbe({
    required List<ProxyNode> nodes,
    required int controllerPort,
    String? clashApiSecret,
    String dns = '223.5.5.5',
    List<String> dnsNameservers = const [],
    String logLevel = 'warning',
    bool udpSkipCertVerify = true,
    Set<String>? onlyTags,
    Map<String, int>? gostRelayPorts,
  }) {
    final secret = clashApiSecret ?? generateSecret();
    final pool = onlyTags == null
        ? nodes
        : nodes.where((n) => onlyTags.contains(n.tag)).toList();
    final proxies = buildProxyMaps(
      pool,
      udpSkipCertVerify: udpSkipCertVerify,
      gostRelayPorts: gostRelayPorts,
    ).proxies;
    final nameservers = dnsNameservers.isNotEmpty
        ? dnsNameservers
        : <String>[dns];
    return <String, dynamic>{
      '_clashApiPort': controllerPort,
      '_clashApiSecret': secret,
      'external-controller': '127.0.0.1:$controllerPort',
      'secret': secret,
      'mode': 'rule',
      'log-level': logLevel,
      'ipv6': false,
      'allow-lan': false,
      'find-process-mode': 'off',
      // 与生产同一口径：否则探测内核算出的数字与连接后显示的延迟对不上
      'unified-delay': true,
      'tcp-concurrent': false,
      'geo-auto-update': false,
      // 探测地址是域名时内核要自己解析；不配 fallback（国内直连被墙）
      'dns': {'enable': true, 'nameserver': nameservers},
      'proxies': proxies,
      // 无节点时也给一条可解析的规则，内核照常起来（延迟测试会全部失败，
      // 调用方按失败如实展示）
      'rules': const ['MATCH,DIRECT'],
    };
  }

  static ({int localPort, int clashApiPort}) _sanitizePorts(
    int localPort,
    int clashApiPort,
  ) {
    int fix(int v, int fallback) => (v >= 1024 && v <= 65535) ? v : fallback;
    final lp = fix(localPort, 2080);
    var ap = fix(clashApiPort, 9090);
    if (ap == lp) ap = lp == 9090 ? 9091 : 9090;
    return (localPort: lp, clashApiPort: ap);
  }

  static List<String> _bypassRules(String entry) {
    final e = entry.trim();
    if (e.isEmpty) return const [];
    final lower = e.toLowerCase();
    if (lower.startsWith('ip-cidr:')) {
      final cidr = e.substring('IP-CIDR:'.length).trim();
      return cidr.isEmpty ? const [] : ['IP-CIDR,$cidr,DIRECT'];
    }
    if (lower.startsWith('domain:')) {
      final domain = e.substring('DOMAIN:'.length).trim();
      return domain.isEmpty ? const [] : ['DOMAIN,$domain,DIRECT'];
    }
    return ['DOMAIN-SUFFIX,$e,DIRECT'];
  }

  static String encode(Map<String, dynamic> cfg) {
    final buf = StringBuffer();
    // 过滤 `_` 前缀的 app 元数据键（_localPort/_clashApiPort/_clashApiSecret/
    // _tunMode），防御性兜底：任何调用方直接 encode 都不会把它们写进 YAML
    // （ProxyCore 启动前仍会 remove 并读取这些值）
    final filtered = Map<String, dynamic>.fromEntries(
      cfg.entries.where((e) => !e.key.startsWith('_')),
    );
    _writeYaml(buf, filtered, 0);
    return buf.toString();
  }

  static void _writeYaml(StringBuffer buf, dynamic value, int indent) {
    final prefix = '  ' * indent;
    if (value is Map) {
      for (final e in value.entries) {
        final k = e.key.toString();
        final v = e.value;
        if (v is Map || v is List) {
          buf.writeln('$prefix$k:');
          _writeYaml(buf, v, indent + 1);
        } else {
          buf.writeln('$prefix$k: ${_scalarToYaml(v)}');
        }
      }
    } else if (value is List) {
      for (final item in value) {
        if (item is Map) {
          // 紧凑 flow 风格（proxies 大量节点时体积小、易读）
          buf.writeln('$prefix- ${_flowMap(item)}');
        } else if (item is List) {
          buf.writeln('$prefix-');
          _writeYaml(buf, item, indent + 1);
        } else {
          buf.writeln('$prefix- ${_scalarToYaml(item)}');
        }
      }
    }
  }

  static String _scalarToYaml(dynamic v) {
    if (v == null) return 'null';
    if (v is bool) return v ? 'true' : 'false';
    if (v is num) return '$v';
    final s = v.toString();
    if (s.isEmpty) return '""';
    // 仅「字母/数字开头，其余为字母数字或 . _ / -」才允许裸写；数字/布尔外观
    // 必须加引号，否则 YAML 会把它解析成 number/bool 而改变类型。
    final plainSafe = RegExp(r'^[A-Za-z0-9][A-Za-z0-9_./-]*$').hasMatch(s);
    final looksLikeNumber = num.tryParse(s) != null;
    final looksLikeBool =
        s == 'true' ||
        s == 'false' ||
        s == 'yes' ||
        s == 'no' ||
        s == 'null' ||
        s == 'on' ||
        s == 'off';
    if (!plainSafe || looksLikeNumber || looksLikeBool) {
      return '"${_escapeYamlDoubleQuoted(s)}"';
    }
    return s;
  }

  static String _escapeYamlDoubleQuoted(String s) {
    final b = StringBuffer();
    for (final r in s.runes) {
      switch (r) {
        case 0x22:
          b.write(r'\"');
          break;
        case 0x5C:
          b.write(r'\\');
          break;
        case 0x0A:
          b.write(r'\n');
          break;
        case 0x09:
          b.write(r'\t');
          break;
        case 0x0D:
          b.write(r'\r');
          break;
        case 0x00:
          b.write(r'\0');
          break;
        case 0x85:
          b.write(r'\u0085');
          break;
        case 0x2028:
          b.write(r'\u2028');
          break;
        case 0x2029:
          b.write(r'\u2029');
          break;
        default:
          if (r < 0x20 || r == 0x7F) {
            b.write(r'\x');
            b.write(r.toRadixString(16).padLeft(2, '0'));
          } else {
            b.writeCharCode(r);
          }
      }
    }
    return b.toString();
  }

  static String _flowMap(Map m) {
    final parts = <String>[];
    for (final e in m.entries) {
      final k = e.key.toString();
      final v = e.value;
      if (v is Map) {
        parts.add('$k: ${_flowMap(v)}');
      } else if (v is List) {
        parts.add('$k: [${v.map(_scalarToYaml).join(', ')}]');
      } else {
        parts.add('$k: ${_scalarToYaml(v)}');
      }
    }
    return '{${parts.join(', ')}}';
  }
}
