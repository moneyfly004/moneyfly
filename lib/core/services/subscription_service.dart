import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:yaml/yaml.dart';

import '../api/api_client.dart';
import '../api/server_pool.dart';
import '../api/endpoints.dart';
import '../models/models.dart';
import 'app_log.dart';
import 'settings_store.dart';
import 'subscribe_url_failover.dart';
import 'subscription_cache.dart';

enum SubscribeIssue {
  deviceKicked,

  expired,

  noSubscription,

  subscriptionDisabled,

  accountDisabled,

  deviceFull,

  noSubscribeUrl,

  authRequired,

  network,

  badContent,
}

class SubscriptionService {
  SubscriptionService._();
  static final SubscriptionService instance = SubscriptionService._();

  List<ProxyNode> _cache = [];
  DateTime _cacheTime = DateTime.fromMillisecondsSinceEpoch(0);
  static const _cacheTtl = Duration(minutes: 30);

  DateTime? get lastUpdatedAt {
    final t = _cacheTime;
    return t.millisecondsSinceEpoch <= 0 ? null : t;
  }

  int _epoch = 0;

  int _reqSeq = 0;

  void clearCache() {
    _lastIssue = null;
    _deviceRejected = false;
    _epoch++;
    _cache = [];
    _cacheTime = DateTime.fromMillisecondsSinceEpoch(0);
    unawaited(SubscriptionCache.instance.clear());
  }

  Future<List<ProxyNode>> loadCachedNodes() async {
    try {
      final cached = await SubscriptionCache.instance.readLatest();
      if (cached == null || cached.raw.isEmpty) return const [];
      return await compute(_parseInIsolate, cached.raw);
    } catch (_) {
      return const [];
    }
  }

  SubscribeIssue? get lastIssue => _lastIssue;
  SubscribeIssue? _lastIssue;

  Future<void> clearRejectionIfInRange(SubscriptionInfo info) async {
    if (!_deviceRejected) return;
    final limit = info.deviceLimit;
    final current = info.currentDevices;
    final inRange = limit > 0 && current < limit;
    if (!inRange) return;
    _deviceRejected = false;
    _lastIssue = null;
    // 本类不是 ChangeNotifier；调用方（AccountService.refresh）随后会 notifyListeners，
    // UI 会按最新的 deviceRejected 重绘。
  }

  bool get deviceRejected => _deviceRejected;
  bool _deviceRejected = false;

  static SubscribeIssue? classifyFromInfo(SubscriptionInfo s) {
    if (s.accountDisabled) return SubscribeIssue.accountDisabled;
    final subActive =
        s.isActive && (s.status.isEmpty || s.status.toLowerCase() == 'active');
    if (!subActive) return SubscribeIssue.subscriptionDisabled;
    if (s.isExpired) return SubscribeIssue.expired;
    if (s.deviceLimit > 0 && s.currentDevices >= s.deviceLimit) {
      return SubscribeIssue.deviceFull;
    }
    if (s.subscribeUrl.isEmpty) {
      // 有套餐（有到期时间/剩余天数）却没给订阅地址 = 后端异常；
      // 真·没套餐才是「未开通」
      return (s.remainingDays > 0 || s.expireTime != null)
          ? SubscribeIssue.noSubscribeUrl
          : SubscribeIssue.noSubscription;
    }
    return null;
  }

  static SubscribeIssue classifyFromError(String msg) {
    if (isKickedMessage(msg)) return SubscribeIssue.deviceKicked;
    if (_isDisableMessage(msg)) return SubscribeIssue.accountDisabled;
    final m = msg.toLowerCase();
    // 登录态失效：401 / 令牌过期 / 未授权 / 后端明确要求重新登录
    // （踢下线判定在上面已先行命中，不会被这里抢走）
    if (msg.contains('登录已过期') ||
        msg.contains('登录已失效') ||
        msg.contains('未授权') ||
        msg.contains('请重新登录') ||
        msg.contains('请登录') ||
        m.contains('unauthorized') ||
        m.contains('invalid token') ||
        m.contains('token expired') ||
        m.contains('token is expired')) {
      return SubscribeIssue.authRequired;
    }
    // 面板的下发文案有两种写法：「设备数量已达上限」与
    // 「设备数量超过限制(当前X/限制Y)」—— 两种都要认出来，否则会掉到 network
    if (msg.contains('设备') &&
        (msg.contains('上限') ||
            msg.contains('已达') ||
            msg.contains('超过限制') ||
            msg.contains('超限'))) {
      return SubscribeIssue.deviceFull;
    }
    if (m.contains('device limit') || m.contains('too many devices')) {
      return SubscribeIssue.deviceFull;
    }
    return SubscribeIssue.network;
  }

  static bool isMessageNode(ProxyNode n) =>
      n.server.trim().toLowerCase() == 'baidu.com' && n.port == 1234;

  static final RegExp _rejectionReasonRe = RegExp(r'❌ 原因:([^"\r\n,}]*)');

  static String? rejectionReasonFromRaw(String raw) {
    final m = _rejectionReasonRe.firstMatch(raw);
    if (m == null) return null;
    final reason = (m.group(1) ?? '').trim();
    return reason.isEmpty ? '订阅不可用' : reason;
  }

  static SubscribeIssue issueFromRejectionReason(String reason) {
    if (reason.contains('设备')) return SubscribeIssue.deviceFull;
    if (reason.contains('过期')) return SubscribeIssue.expired;
    if (reason.contains('失效') ||
        reason.contains('禁用') ||
        reason.contains('账户')) {
      return SubscribeIssue.subscriptionDisabled;
    }
    if (reason.contains('地址') || reason.contains('不存在')) {
      return SubscribeIssue.noSubscribeUrl;
    }
    return SubscribeIssue.badContent;
  }

  static List<ProxyNode> connectableNodes(
          List<ProxyNode> nodes, String? rejectionReason) =>
      rejectionReason == null
          ? nodes
          : nodes.where((n) => !isMessageNode(n)).toList();

  @visibleForTesting
  set deviceRejected(bool v) => _deviceRejected = v;

  static bool looksLikeSubscription(String raw) {
    final t = raw.trim();
    if (t.isEmpty) return false; // 空正文单独按「空订阅」处理，不算异常
    final lower = t.toLowerCase();
    // ① Clash 形态：必须是**行首的段名**（HTML/注释里出现的同名文字不算）
    if (RegExp(r'^\s*proxies\s*:', multiLine: true).hasMatch(t) ||
        RegExp(r'^\s*proxy-providers\s*:', multiLine: true).hasMatch(t) ||
        lower.contains('"proxies"')) {
      return true;
    }
    // ② 明文节点链接：要求**行首**是已知协议（HTML 里的 href 不会在行首成段）
    if (_linkLineRe.hasMatch(t)) return true;
    // ③ base64 订阅：解出来必须含节点链接或 proxies: 段才算
    final compact = t.replaceAll(RegExp(r'\s'), '');
    if (compact.length > 24 &&
        RegExp(r'^[A-Za-z0-9+/=]+$').hasMatch(compact)) {
      try {
        final dec = utf8.decode(base64.decode(base64.normalize(compact)),
            allowMalformed: true);
        return _linkLineRe.hasMatch(dec) || dec.contains('proxies:');
      } catch (_) {}
    }
    // ④ 其余（JSON 信封、HTML 故障页、跳登录页…）一律不算订阅 —— 宁可当成
    //    「内容异常」保留用户已有线路，也不要拿错误页去覆盖它。
    return false;
  }

  static final RegExp _linkLineRe = RegExp(
    r'^(vmess|vless|trojan|ss|ssr|socks|socks5|hysteria|hysteria2|hy2|tuic|anytls|wireguard)://',
    multiLine: true,
    caseSensitive: false,
  );

  static bool _isServerSentence(String msg) {
    final s = msg.trim();
    if (s.isEmpty || s.length > 160) return false;
    if (s.startsWith('<') ||
        s.contains('<html') ||
        s.contains('<!DOCTYPE') ||
        s.contains('<body') ||
        s.contains('</')) {
      return false;
    }
    return true;
  }

  Future<SubscriptionInfo> fetchInfo() async {
    final data = await ApiClient.instance.get(Endpoints.userSubscribe);
    if (data is! Map) {
      final kind = data == null ? 'null' : data.runtimeType.toString();
      final raw = data is String ? data.replaceAll(RegExp(r'\s+'), ' ').trim() : '';
      final snippet = raw.length > 160 ? '${raw.substring(0, 160)}…' : raw;
      AppLog.error('订阅信息非 JSON 对象（$kind）：$snippet');
      throw ApiException('订阅信息格式异常（可能被网关或 CDN 拦截），请稍后重试');
    }
    return SubscriptionInfo.fromJson(Map<String, dynamic>.from(data));
  }

  final ValueNotifier<bool> syncing = ValueNotifier<bool>(false);
  int _syncingDepth = 0;

  void _enterSync() {
    _syncingDepth++;
    syncing.value = true;
  }

  void _exitSync() {
    _syncingDepth--;
    if (_syncingDepth <= 0) {
      _syncingDepth = 0;
      syncing.value = false;
    }
  }

  Future<List<ProxyNode>> fetchNodes({bool force = false}) async {
    final epoch = _epoch;
    _enterSync();
    try {
      final info = await fetchInfo();
      _lastIssue = classifyFromInfo(info);
      if (info.subscribeUrl.isEmpty) return [];
      if (!info.hasSubscription) {
        // 到期 / 订阅被停用 / 状态异常：清空缓存，加载「失效」而非老配置
        _dropAllCaches();
        return [];
      }
      // 账号正常且内存缓存仍在 30 分钟 TTL 内 → 直接返回缓存
      // （判定放在缓存命中之前：禁止用「到期前的缓存」跳过到期判定）
      // 被后端拒绝 / 账号受限时**不吃节点缓存**：这类状态最需要"后台一改就跟着变"
      // （例如上限从 1 改成 500 后要立刻能重新拉到真实节点），
      // 30 分钟缓存会让用户以为"永远恢复不了"。
      final deviceLimited = _deviceRejected ||
          (info.deviceLimit > 0 && info.currentDevices >= info.deviceLimit);
      if (!force &&
          !deviceLimited &&
          _cache.isNotEmpty &&
          DateTime.now().difference(_cacheTime) < _cacheTtl) {
        return List.of(_cache);
      }
      return await _pullAndCache(info, epoch);
    } catch (e) {
      final msg = ApiClient.errorMsg(e);
      _lastIssue = classifyFromError(msg);
      // 账号被禁用：后端业务接口统一 403「账户已被禁用…」→ 视为受限，
      // 清空缓存返回空，避免把禁用误当网络错误后回退到老配置
      if (_lastIssue == SubscribeIssue.accountDisabled) {
        _dropAllCaches();
        return [];
      }
      // 设备被踢下线：后端对「被删除设备的订阅请求」返回 403
      // 「此设备已被移除并踢下线…」→ 清空本地订阅缓存（该设备不能再
      // 使用任何旧配置），断开与提示由调用方（UI / 调度器）处理
      if (_lastIssue == SubscribeIssue.deviceKicked) {
        _dropAllCaches();
      }
      // 其余失败（断网/超时/服务端异常）：缓存新鲜（TTL 内）时回退内存缓存，
      // 保证离线不丢已拉到的线路；缓存过期则按原错误抛出由调用方提示
      if (!force &&
          _cache.isNotEmpty &&
          DateTime.now().difference(_cacheTime) < _cacheTtl) {
        return List.of(_cache);
      }
      rethrow;
    } finally {
      _exitSync();
    }
  }

  static bool isKickedMessage(String msg) =>
      _isServerSentence(msg) &&
      (msg.contains('已被移除') ||
       msg.contains('踢下线') ||
       msg.toLowerCase().contains('removed') ||
       msg.toLowerCase().contains('kicked'));

  Future<List<ProxyNode>> _pullAndCache(
      SubscriptionInfo info, int epoch) async {
    // 请求序号：同一账号下可能并发拉取（手动刷新 + 定时刷新 + 回前台 + 购买后
    // 刷新）。没有序号时「谁最后返回谁说了算」——一个在准入状态变化前发出的旧
    // 请求，可能在「到期/禁用后已返回占位节点」的新请求之后落地，把老配置写回去，
    // 使过期用户重新拿到可用线路。序号让**过期的在途结果一律作废**。
    final seq = ++_reqSeq;
    // 订阅地址轮换：主地址打不开（域名被墙/线路不通）时自动改试备用地址。
    // 顺序 = 上次成功的地址 → 主地址 → 备用地址（后端 subscribe_urls 下发）；
    // 全部失败才回退本地缓存；实际使用的地址会写进磁盘缓存，下次优先使用。
    final cachedLatest = await SubscriptionCache.instance.readLatest();
    final preferred = (cachedLatest != null &&
            SubscribeUrlFailover.tokenOf(cachedLatest.subscribeUrl) ==
                SubscribeUrlFailover.tokenOf(info.subscribeUrl))
        ? cachedLatest.subscribeUrl
        : null;
    // **当前服务器线路优先**（用户在设置里换过线路时尤其重要）：
    // 把后端下发的订阅地址改写到当前线路的域名（token 不变，同一份订阅），
    // 让它排在最前。否则换线路后仍会先试「上次成功的旧域名地址」——
    // 而用户换线路通常正是因为旧域名在其网络打不开，结果就是"换了线路还是拉取失败"。
    final pinned = _pinToActiveLine(info.subscribeUrl);

    String raw;
    var usedSubscribeUrl = info.subscribeUrl;
    try {
      final fetched = await SubscribeUrlFailover.fetchFirst(
        primary: info.subscribeUrl,
        backups: info.subscribeUrls,
        preferred: preferred,
        pinned: pinned,
        // 谁快用谁：用客户端域名实测结果排序（国内各地 ISP 差别大，实测优先）。
        // priorityOfHost 里已包含"刚失败的域名排到最后"的冷却惩罚（③）。
        hostPriority: (u) =>
            ServerPool.instance.priorityOfHost(Uri.tryParse(u)?.host ?? ''),
        fetch: _fetchSubscribeUrl,
        // 连上了但返回的不是订阅内容（机房拦截页/运营商提示页常是 200 + HTML）
        // → 视为该地址失败，继续换下一个，避免用户拿到解析不出节点的"空订阅"
        looksUsable: looksLikeSubscription,
        // 线路诊断（⑦）：哪个域名、什么原因失败 —— 写运行日志，日志中心可见
        onAttemptFailed: _noteLineFailure,
      );
      raw = fetched.raw;
      usedSubscribeUrl = fetched.url;
      AppLog.log('LINE',
          '订阅拉取成功：${Uri.tryParse(usedSubscribeUrl)?.host ?? usedSubscribeUrl}'
          '（${raw.length} 字节）');
    } catch (e) {
      // 所有地址都失败 → 回退本地缓存（同一份订阅即可，域名不同也算）
      //
      // 但**拒绝载荷不能当内容回退**：面板在「超限/到期/禁用」时下发的是
      // 4 个消息节点（❌ 原因…）。这种内容一旦被当成"可用缓存"回退，用户就会
      // 永久停在"设备数量超限/无法拉取订阅"——即使后台早已把上限调好。
      // 用户实测（账号 henry11）：能访问 API 域名，但拉节点的订阅域名在其网络
      // 不可达 → 全部地址失败 → 静默回退到旧的拒绝载荷 → 一直显示超限，
      // 而服务端根本收不到任何拉取请求（日志里 0 次）。
      final cachedIsRejection = cachedLatest != null &&
          rejectionReasonFromRaw(cachedLatest.raw) != null;
      if (cachedLatest == null ||
          cachedIsRejection ||
          SubscribeUrlFailover.tokenOf(cachedLatest.subscribeUrl) !=
              SubscribeUrlFailover.tokenOf(info.subscribeUrl)) {
        // 明确暴露"订阅地址都打不开"，而不是静默给旧内容：
        // UI 据此提示，首页限制状态自动重试会把恢复做掉
        _lastIssue = SubscribeIssue.network;
        rethrow;
      }
      raw = cachedLatest.raw;
      usedSubscribeUrl = cachedLatest.subscribeUrl;
    }
    // 订阅地址轮换兜底：续费/换套餐/后台重建订阅后 subscribe_url 可能变化，
    // 旧地址会 403/404 —— 这里重新问一次订阅信息，拿到新地址就再试一次，
    // 避免用户「续了费还是拿不到节点」（必须重新登录才能恢复的体验）
    try {
      if (raw.trim().isEmpty) {
        final fresh = await fetchInfo();
        if (fresh.subscribeUrl.isNotEmpty &&
            fresh.subscribeUrl != info.subscribeUrl) {
          final again = await SubscribeUrlFailover.fetchFirst(
            primary: fresh.subscribeUrl,
            backups: fresh.subscribeUrls,
            // 续费/重建订阅后的新地址同样要按当前线路改写域名
            pinned: _pinToActiveLine(fresh.subscribeUrl),
            fetch: _fetchSubscribeUrl,
            looksUsable: looksLikeSubscription,
            onAttemptFailed: _noteLineFailure,
          );
          raw = again.raw;
          usedSubscribeUrl = again.url;
        }
      }
    } catch (_) {}
    // 大订阅解析放到后台 isolate，避免阻塞 UI 线程
    final nodes = await compute(_parseInIsolate, raw);
    if (nodes.isEmpty && raw.trim().isNotEmpty && !looksLikeSubscription(raw)) {
      // 后端返回的不是订阅内容（故障页/HTML/跳登录）→ 别拿它清空用户线路
      _lastIssue = SubscribeIssue.badContent;
      return List.of(_cache);
    }
    // 拉取期间发生登出/清缓存（epoch 变化）或已有更新的请求发出 → 结果作废：
    // **返回空而不是旧节点**。旧实现返回 nodes，会让「已过期/已禁用账号的
    // 在途旧请求」把可用线路重新注入连接器，绕过准入闸门。
    if (epoch != _epoch || seq != _reqSeq) return const [];
    // 后端「拒绝载荷」处理：面板在受限状态下只下发消息节点（❌ 原因 写明缘由）。
    // 这一步把「真·被拒绝」与「设备数已达上限但本机仍在范围内」彻底分开：
    //   - 有 ❌ 原因 → 确实拒绝：过滤掉不可连接的假节点（留给 UI 展示原因），
    //     记录 deviceRejected，只有这种情况才允许连接门禁拦人；
    //   - 无 ❌ 原因 → 正常响应（含范围内的第 N 台）→ deviceRejected 清零。
    final reason = rejectionReasonFromRaw(raw);
    if (reason != null) {
      final real = connectableNodes(nodes, reason);
      _deviceRejected = true;
      _lastIssue = issueFromRejectionReason(reason);
      _cache = real;
      _cacheTime = DateTime.now();
      // 拒绝载荷**不写磁盘缓存**：它只是"此刻被拒"的快照，写进去以后一旦
      // 订阅域名不可达，回退分支就会把它当成可用内容（见上面的 cachedIsRejection
      // 判定）。内存里保留（本次会话展示原因），磁盘不落。
      if (rejectionReasonFromRaw(raw) == null) {
        await SubscriptionCache.instance
            .write(subscribeUrl: usedSubscribeUrl, raw: raw);
      }
      return real;
    }
    _deviceRejected = false;
    // 注意：这里**不因「解析结果为空」而跳过覆盖**。订阅是准入闸门的执行者：
    // 到期/被禁用/未开通套餐时后端返回占位（虚假）节点，必须覆盖掉本地老配置，
    // 否则老用户能继续用缓存里的可用线路。每次成功拉取都要覆盖内存与磁盘缓存。
    _cache = nodes;
    _cacheTime = DateTime.now();
    // 串行写完磁盘缓存再返回：保证「登出删除磁盘缓存」发生在成功写入之后，
    // 杜绝删完又被异步写回旧数据的竞态。
    // 这里存**实际取到内容的那个地址**（可能是轮换后的备用域名）：下次拉取
    // 会优先用它，避免每次都先撞一遍打不开的主域名。
    await SubscriptionCache.instance
        .write(subscribeUrl: usedSubscribeUrl, raw: raw);
    _lastIssue = null;
    return nodes;
  }

  static bool _isDisableMessage(String msg) {
    if (!_isServerSentence(msg)) return false;
    final m = msg.toLowerCase();
    return msg.contains('禁用') ||
        msg.contains('禁止') ||
        m.contains('disabled') ||
        m.contains('banned');
  }

  void _dropAllCaches() {
    // 递增代次：作废所有在途拉取 —— 受限清缓存后，任何尚未完成的旧请求
    // （旧 epoch）都不能再把数据写回内存/磁盘缓存（防"清完又复活"）
    _epoch++;
    _cache = [];
    _cacheTime = DateTime.fromMillisecondsSinceEpoch(0);
    unawaited(SubscriptionCache.instance.clear());
  }

  static Future<String> _fetchSubscribeUrl(String url) async {
    try {
      final raw =
          await ApiClient.instance.fetchText(url, ua: await _subscriptionUa());
      ServerPool.instance.noteDomainSuccess(url);
      // ② 若"用户选的线路"没用上（自动兜底到别的域名），置位一次性提示
      ServerPool.instance.noteEffectiveLine(url);
      // 成功日志不在这里打：并行竞速会让 2~3 个地址同时成功，逐条打会刷出
      // 3 条"订阅拉取成功"（客户日志里就是这样，看着像重复拉取）。
      // 采用哪个地址由调用方在拿到结果后统一打一条。
      return raw;
    } catch (e) {
      // 具体原因由 onAttemptFailed（_noteLineFailure）分类记录，这里只补异常文本
      AppLog.log('LINE', '订阅拉取异常：${Uri.tryParse(url)?.host ?? url} → $e');
      rethrow;
    }
  }

  static void _noteLineFailure(String url, String reason) {
    final host = Uri.tryParse(url)?.host ?? url;
    ServerPool.instance.noteDomainFailure(url, kind: reason);
    AppLog.log('LINE', '订阅地址不可用 [$reason]：$host');
  }

  static String _pinToActiveLine(String subscribeUrl) {
    if (SubscribeUrlFailover.tokenOf(subscribeUrl).isEmpty) return '';
    try {
      return ServerPool.instance.rewriteToActiveLine(subscribeUrl);
    } catch (_) {
      return '';
    }
  }

  Future<String> fetchRawWithCacheFallback(String subscribeUrl) async {
    try {
      return await ApiClient.instance
          .fetchText(subscribeUrl, ua: await _subscriptionUa());
    } catch (e) {
      final cached = await SubscriptionCache.instance.readLatest();
      if (cached == null ||
          SubscribeUrlFailover.tokenOf(cached.subscribeUrl) !=
              SubscribeUrlFailover.tokenOf(subscribeUrl)) {
        rethrow;
      }
      return cached.raw;
    }
  }

  static Future<String?> _subscriptionUa() async {
    try {
      final s = await SettingsStore.instance.load();
      final ua = (s['subscribeUserAgent']?.toString() ?? '').trim();
      return ua.isEmpty ? null : ua;
    } catch (_) {
      return null;
    }
  }

  static bool _isPanelPseudoNode(ProxyNode n) => n.isPanelPseudo;

  static List<ProxyNode> _parseInIsolate(String raw) => parseClashYaml(raw);

  static final RegExp _b64Noise = RegExp(r'[\s\u200b\ufeff]+');

  static String? _b64DecodeLoose(String raw) {
    var s = raw.replaceAll(_b64Noise, '');
    if (s.isEmpty) return null;
    s = s.replaceAll('-', '+').replaceAll('_', '/');
    final rem = s.length % 4;
    if (rem == 1) return null; // 长度不可能合法，别浪费时间
    if (rem > 0) s = s.padRight(s.length + (4 - rem), '=');
    try {
      return utf8.decode(base64.decode(s));
    } catch (_) {
      try {
        // 少量面板会混入非法字节（如 GBK 注释），别因此丢掉全部节点
        return utf8.decode(base64.decode(s), allowMalformed: true);
      } catch (_) {
        return null;
      }
    }
  }

  static List<ProxyNode> parseClashYaml(String raw) {
    if (raw.trim().isEmpty) return [];
    dynamic doc;
    try {
      doc = loadYaml(raw);
    } catch (_) {
      return parseBase64Nodes(raw);
    }
    if (doc is! Map) {
      // loadYaml 对「base64 原文 / 明文 vmess:// 链接列表 / 其它非映射文本」
      // 不抛异常而是返回一个 String 标量 —— 以前直接 return []，最常见的
      // 两种 v2ray 订阅形态(base64 串、链接列表)会被静默丢成空列表。
      // 这里交给 base64/链接解析兜底，解析不到自然返回空。
      final nodes = parseBase64Nodes(raw);
      if (nodes.isNotEmpty) return nodes;
      // 还有面板把**整份 Clash YAML** base64 后再下发，这里补一层解码。
      final decoded = _b64DecodeLoose(raw);
      if (decoded != null && decoded.contains('proxies:')) {
        try {
          final inner = loadYaml(decoded);
          if (inner is Map && inner['proxies'] is List) {
            return _nodesFromYamlMap(inner);
          }
        } catch (_) {}
      }
      return nodes;
    }
    return _nodesFromYamlMap(doc);
  }

  static List<ProxyNode> _nodesFromYamlMap(Map<dynamic, dynamic> doc) {
    final proxies = doc['proxies'];
    if (proxies is! List) return [];
    return proxies
        .whereType<Map>()
        .map((e) => ProxyNode.fromClashMap(Map<String, dynamic>.from(e)))
        .where((n) => n.server.isNotEmpty && n.port > 0)
        .where((n) => !_isPanelPseudoNode(n))
        .toList();
  }

  static List<ProxyNode> parseBase64Nodes(String raw) {
    String text = raw;
    final decoded = _b64DecodeLoose(raw);
    if (decoded != null && decoded.contains('://')) text = decoded;
    final nodes = <ProxyNode>[];
    for (final line in text.split('\n')) {
      final s = line.trim();
      if (s.isEmpty) continue;
      final n = _parseLink(s);
      if (n != null) nodes.add(n);
    }
    return nodes;
  }

  static ProxyNode? _parseLink(String s) {
    if (s.startsWith('vmess://')) return _parseVmess(s);
    if (s.startsWith('vless://')) return _parseVless(s);
    if (s.startsWith('trojan://')) return _parseTrojan(s);
    if (s.startsWith('ss://')) return _parseSs(s);
    if (s.startsWith('ssr://')) return _parseSsr(s);
    if (s.startsWith('socks://') || s.startsWith('socks5://')) return _parseSocks(s);
    // `hy2://` 是 sing-box / v2rayN 生态通用的 hysteria2 简写，参数与
    // hysteria2:// 完全一致。旧实现只认长写法 → 整份订阅里所有 hy2 节点被
    // 静默丢弃（本次 zefly 订阅 69 节点中 17 个 hy2 全丢）。
    if (s.startsWith('hysteria2://') || s.startsWith('hy2://')) {
      return _parseHysteria2(s);
    }
    if (s.startsWith('hysteria://')) return _parseHysteria(s);
    if (s.startsWith('tuic://')) return _parseTuic(s);
    if (s.startsWith('anytls://')) return _parseAnyTls(s);
    if (s.startsWith('wireguard://')) return _parseWireguard(s);
    return null;
  }

  static (String, int)? _hostPort(String s) {
    final colon = s.lastIndexOf(':');
    if (colon <= 0) return null;
    final port = int.tryParse(s.substring(colon + 1));
    if (port == null || port <= 0) return null;
    return (s.substring(0, colon), port);
  }

  static Map<String, String> _queryParams(String q) {
    final params = <String, String>{};
    for (final kv in q.split('&')) {
      if (kv.isEmpty) continue;
      final i = kv.indexOf('=');
      final k = i >= 0 ? kv.substring(0, i) : kv;
      final v = i >= 0 ? kv.substring(i + 1) : '';
      // 少数面板把 remarks 里的中文原样塞进 query（未百分号编码），
      // decodeQueryComponent 会抛 Illegal percent encoding → 整条链接被丢。
      params[_safeDecodeQuery(k)] = _safeDecodeQuery(v);
    }
    return params;
  }

  static String _safeDecodeQuery(String raw) {
    try {
      return Uri.decodeQueryComponent(raw);
    } catch (_) {
      return raw;
    }
  }

  static String _safeDecode(String raw) {
    try {
      return Uri.decodeComponent(raw);
    } catch (_) {
      return raw;
    }
  }

  static String _b64UrlDecode(String s) {
    if (s.isEmpty) return '';
    return _b64DecodeLoose(s) ?? s;
  }

  static String? _uriTag(String uri) {
    final hash = uri.indexOf('#');
    return hash >= 0 ? _safeDecode(uri.substring(hash + 1)) : null;
  }

  static ({String cred, String host, int port, Map<String, String> q})?
      _parseUserinfoUri(String scheme, String uri) {
    // 按 URI 自己声明的协议长度切前缀，**不能**按传入的 scheme 长度切：
    // `hy2://` 与 `hysteria2://` 指向同一个解析器，用后者长度(12)去切前者的
    // 链接(6)会多切 6 个字符 —— UUID 密码被静默截成半截，节点永远连不上。
    final sep = uri.indexOf('://');
    final without = uri.substring(sep >= 0 ? sep + 3 : '$scheme://'.length);
    final hash = without.indexOf('#');
    final body = hash >= 0 ? without.substring(0, hash) : without;
    final at = body.indexOf('@');
    if (at < 0) return null;
    final cred = body.substring(0, at);
    final rest = body.substring(at + 1);
    final qm = rest.indexOf('?');
    final hostPort = qm >= 0 ? rest.substring(0, qm) : rest;
    final hp = _hostPort(hostPort);
    if (hp == null) return null;
    final q = qm >= 0 ? _queryParams(rest.substring(qm + 1)) : <String, String>{};
    return (cred: cred, host: hp.$1, port: hp.$2, q: q);
  }

  static ProxyNode? _parseVmess(String uri) {
    try {
      final b64 = uri.substring('vmess://'.length).split('#').first;
      final decoded = _b64DecodeLoose(b64);
      if (decoded == null) return null;
      final m = jsonDecode(decoded) as Map<String, dynamic>;
      final tag = _uriTag(uri) ?? m['ps']?.toString() ?? 'vmess';
      final server = m['add']?.toString() ?? '';
      final port = int.tryParse(m['port']?.toString() ?? '') ?? 0;
      final uuid = m['id']?.toString() ?? '';
      final tls = m['tls']?.toString() == 'tls';
      final net = m['net']?.toString() ?? 'tcp';
      final sni = m['sni']?.toString();
      // 转成 mihomo 标准 vmess map：避免 vmess JSON 的 `type`(加密) 与
      // mihomo 的 `type`(协议) 冲突导致内核把节点当成 type=none 而加载失败
      final raw = <String, dynamic>{
        'name': tag,
        'type': 'vmess',
        'server': server,
        'port': port,
        'uuid': uuid,
        'alterId': int.tryParse(m['aid']?.toString() ?? '') ?? 0,
        'cipher': m['scy']?.toString() ?? 'auto',
      };
      if (tls) {
        raw['tls'] = true;
        if (sni != null && sni.isNotEmpty) raw['servername'] = sni;
        if (m['alpn']?.toString().isNotEmpty == true) {
          raw['alpn'] = m['alpn']!.toString().split(',');
        }
        if (m['fp']?.toString().isNotEmpty == true) raw['client-fingerprint'] = m['fp'];
      }
      if (net != 'tcp') raw['network'] = net;
      if (net == 'ws') {
        final wsOpts = <String, dynamic>{
          if (m['path']?.toString().isNotEmpty == true) 'path': m['path'],
        };
        if (m['host']?.toString().isNotEmpty == true) {
          wsOpts['headers'] = {'Host': m['host']};
        }
        if (wsOpts.isNotEmpty) raw['ws-opts'] = wsOpts;
      } else if (net == 'grpc') {
        raw['grpc-opts'] = {'grpc-service-name': m['path']?.toString() ?? ''};
      } else if (net == 'h2' || net == 'httpupgrade') {
        final opts = <String, dynamic>{
          if (m['path']?.toString().isNotEmpty == true) 'path': m['path'],
          if (m['host']?.toString().isNotEmpty == true) 'host': [m['host']],
        };
        raw[net == 'h2' ? 'h2-opts' : 'ws-opts'] = opts;
      }
      return ProxyNode(
        tag: tag,
        type: 'vmess',
        server: server,
        port: port,
        uuid: uuid,
        cipher: raw['cipher']?.toString(),
        tls: tls,
        sni: sni,
        network: net,
        wsPath: m['path']?.toString(),
        host: m['host']?.toString(),
        raw: raw,
      );
    } catch (_) {
      return null;
    }
  }

  static ProxyNode? _parseVless(String uri) {
    final p = _parseUserinfoUri('vless', uri);
    if (p == null) return null;
    final tag = _uriTag(uri) ?? 'vless';
    final security = p.q['security'] ?? '';
    final tls = security == 'tls' || security == 'reality' || p.q['tls'] == '1';
    final net = p.q['type'] ?? 'tcp';
    final sni = p.q['sni'] ?? p.q['peer'] ?? p.q['host'];
    final raw = <String, dynamic>{
      'name': tag,
      'type': 'vless',
      'server': p.host,
      'port': p.port,
      'uuid': p.cred,
    };
    if (tls) {
      raw['tls'] = true;
      if (sni != null && sni.isNotEmpty) raw['servername'] = sni;
      if ((p.q['fp'] ?? '').isNotEmpty) raw['client-fingerprint'] = p.q['fp'];
    }
    if (security == 'reality') {
      final pbk = p.q['pbk'];
      final sid = p.q['sid'];
      if (pbk != null && pbk.isNotEmpty) {
        raw['reality-opts'] = {
          'public-key': pbk,
          if (sid != null && sid.isNotEmpty) 'short-id': sid,
        };
      }
    }
    if (net != 'tcp') raw['network'] = net;
    if (net == 'ws') {
      final wsOpts = <String, dynamic>{
        if ((p.q['path'] ?? '').isNotEmpty) 'path': p.q['path'],
      };
      if ((p.q['host'] ?? '').isNotEmpty) wsOpts['headers'] = {'Host': p.q['host']};
      if (wsOpts.isNotEmpty) raw['ws-opts'] = wsOpts;
    } else if (net == 'grpc') {
      raw['grpc-opts'] = {'grpc-service-name': p.q['serviceName'] ?? ''};
    }
    if ((p.q['flow'] ?? '').isNotEmpty) raw['flow'] = p.q['flow'];
    if (p.q['insecure'] == '1' || p.q['allowInsecure'] == '1') {
      raw['skip-cert-verify'] = true;
    }
    return ProxyNode(
      tag: tag,
      type: 'vless',
      server: p.host,
      port: p.port,
      uuid: p.cred,
      tls: tls,
      sni: sni,
      network: net,
      wsPath: p.q['path'],
      host: p.q['host'],
      flow: p.q['flow'],
      raw: raw,
    );
  }

  static ProxyNode? _parseTrojan(String uri) {
    final p = _parseUserinfoUri('trojan', uri);
    if (p == null) return null;
    final tag = _uriTag(uri) ?? 'trojan';
    final sni = p.q['sni'] ?? p.q['peer'];
    final net = p.q['type'] ?? 'tcp';
    final raw = <String, dynamic>{
      'name': tag,
      'type': 'trojan',
      'server': p.host,
      'port': p.port,
      'password': p.cred,
    };
    if (sni != null && sni.isNotEmpty) raw['sni'] = sni;
    if ((p.q['alpn'] ?? '').isNotEmpty) raw['alpn'] = p.q['alpn']!.split(',');
    if ((p.q['fp'] ?? '').isNotEmpty) raw['client-fingerprint'] = p.q['fp'];
    if (p.q['insecure'] == '1' || p.q['allowInsecure'] == '1') {
      raw['skip-cert-verify'] = true;
    }
    if (net != 'tcp') raw['network'] = net;
    if (net == 'ws') {
      final wsOpts = <String, dynamic>{
        if ((p.q['path'] ?? '').isNotEmpty) 'path': p.q['path'],
      };
      if ((p.q['host'] ?? '').isNotEmpty) wsOpts['headers'] = {'Host': p.q['host']};
      if (wsOpts.isNotEmpty) raw['ws-opts'] = wsOpts;
    } else if (net == 'grpc') {
      raw['grpc-opts'] = {'grpc-service-name': p.q['serviceName'] ?? ''};
    }
    return ProxyNode(
      tag: tag,
      type: 'trojan',
      server: p.host,
      port: p.port,
      password: p.cred,
      tls: true,
      sni: sni,
      network: net,
      wsPath: p.q['path'],
      host: p.q['host'],
      raw: raw,
    );
  }

  static ProxyNode? _parseSs(String uri) {
    try {
      final withoutScheme = uri.substring('ss://'.length);
      final hash = withoutScheme.indexOf('#');
      final tag = hash >= 0 ? _safeDecode(withoutScheme.substring(hash + 1)) : 'ss';
      var body = hash >= 0 ? withoutScheme.substring(0, hash) : withoutScheme;
      // legacy：整串 base64，无明文 @ → 先整体解出 method:password@host:port
      if (!body.contains('@')) {
        body = _b64DecodeLoose(body) ?? body;
      }
      final at = body.indexOf('@');
      if (at < 0) return null;
      final credPart = body.substring(0, at);
      final hp = _hostPort(body.substring(at + 1).split('?').first);
      if (hp == null) return null;
      // SIP002 的 userinfo 是 base64(method:password)；legacy 已是明文
      var cred = credPart;
      if (!cred.contains(':')) {
        cred = _b64DecodeLoose(cred) ?? cred;
      }
      final sep = cred.indexOf(':');
      final method = sep > 0 ? cred.substring(0, sep) : cred;
      final password = sep >= 0 ? cred.substring(sep + 1) : '';
      return ProxyNode(
        tag: tag,
        type: 'ss',
        server: hp.$1,
        port: hp.$2,
        cipher: method,
        password: password,
        raw: {
          'name': tag,
          'type': 'ss',
          'server': hp.$1,
          'port': hp.$2,
          'cipher': method,
          'password': password,
        },
      );
    } catch (_) {
      return null;
    }
  }

  static ProxyNode? _parseSocks(String uri) {
    try {
      final sep = uri.indexOf('://');
      final without = uri.substring(sep >= 0 ? sep + 3 : 'socks://'.length);
      final hash = without.indexOf('#');
      final bodyWithQuery = hash >= 0 ? without.substring(0, hash) : without;
      final qm = bodyWithQuery.indexOf('?');
      final body = qm >= 0 ? bodyWithQuery.substring(0, qm) : bodyWithQuery;
      final rawQuery = qm >= 0 ? bodyWithQuery.substring(qm + 1) : '';
      final q = rawQuery.isEmpty ? <String, String>{} : _queryParams(rawQuery);
      // Shadowrocket 的 socks+gost 形态：
      //   socks://b64(userinfo@host:port)?remarks=..&udp=1&gost=b64(json)
      // 整段 body 是 base64，不能直接按明文 host:port 解析。
      var main = body;
      if (!main.contains('@')) {
        final decoded = _b64DecodeLoose(main);
        if (decoded != null && decoded.contains('@')) main = decoded;
      }
      final at = main.lastIndexOf('@');
      String? username;
      String? password;
      String host;
      int port;
      if (at >= 0) {
        var cred = main.substring(0, at);
        if (cred.isNotEmpty) {
          if (!cred.contains(':')) {
            final decoded = _b64DecodeLoose(cred);
            if (decoded != null && decoded.contains(':')) cred = decoded;
          }
          final c = cred.indexOf(':');
          // 用户名里的冒号在链接里是 %3A（如 pro%3Au5798857）→ 必须先按
          // 编码后的分隔符切开再解码，否则用户名会被截成 "pro"。
          username = _safeDecode(c >= 0 ? cred.substring(0, c) : cred);
          password = c >= 0 ? _safeDecode(cred.substring(c + 1)) : '';
        }
        final hp = _hostPort(main.substring(at + 1));
        if (hp == null) return null;
        host = hp.$1;
        port = hp.$2;
      } else {
        final hp = _hostPort(main);
        if (hp == null) return null;
        host = hp.$1;
        port = hp.$2;
      }
      if (host.isEmpty || port <= 0) return null;

      // gost 参数拿**原始** query 值再 decodeComponent：通用 query 解码会把
      // base64 里的 '+' 变成空格，导致 JSON 解不出来。
      final gostRaw = _rawQueryValue(rawQuery, 'gost');
      var gost = <String, dynamic>{};
      if (gostRaw != null && gostRaw.isNotEmpty) {
        String candidate;
        try {
          candidate = Uri.decodeComponent(gostRaw);
        } catch (_) {
          candidate = gostRaw;
        }
        final decoded = _b64DecodeLoose(candidate) ?? _b64DecodeLoose(gostRaw);
        if (decoded != null) {
          final obj = jsonDecode(decoded);
          if (obj is Map) gost = Map<String, dynamic>.from(obj);
        }
      }

      final gostPath = gost['path']?.toString() ?? '';
      final gostHost = gost['host']?.toString() ?? '';
      final gostRoute = gost['route']?.toString().toLowerCase() ?? '';
      // host 缺省时回退到连接地址（gost 的 Host 头/SNI 与 server 相同）
      final isGost = gostRaw != null &&
          gostRaw.isNotEmpty &&
          (gostHost.isNotEmpty || gostRoute == 'ws' || gostRoute == 'wss');
      final wsHost = gostHost.isNotEmpty ? gostHost : host;
      final tag = (hash >= 0
              ? _safeDecode(without.substring(hash + 1))
              : (q['remarks']?.trim().isNotEmpty == true
                  ? q['remarks']!.trim()
                  : null)) ??
          (isGost ? 'socks+gost' : 'socks5');
      if (isGost) {
        final path = gostPath.isEmpty
            ? '/'
            : (gostPath.startsWith('/') ? gostPath : '/$gostPath');
        final tls = gostRoute == 'wss' ||
            gost['tls'] == true ||
            gost['secure'] == true;
        return ProxyNode(
          tag: tag,
          type: 'socks+gost',
          server: host,
          port: port,
          username: username,
          password: password,
          tls: tls,
          wsPath: path,
          host: wsHost,
          raw: {
            'name': tag,
            'type': 'socks+gost',
            'server': host,
            'port': port,
            if (username != null && username.isNotEmpty) 'username': username,
            if (password != null && password.isNotEmpty) 'password': password,
            'udp': q['udp'] != '0',
            'ws-opts': {
              'path': path,
              'headers': {'Host': wsHost},
            },
            'gost': {'path': path, 'host': wsHost, 'route': gostRoute},
            if (tls) 'tls': true,
            if (q['insecure'] == '1' || q['allowInsecure'] == '1')
              'skip-cert-verify': true,
          },
        );
      }
      return ProxyNode(
        tag: tag,
        type: 'socks5',
        server: host,
        port: port,
        username: username,
        password: password,
        raw: {
          'name': tag,
          'type': 'socks5',
          'server': host,
          'port': port,
          if (username != null && username.isNotEmpty) 'username': username,
          if (password != null && password.isNotEmpty) 'password': password,
        },
      );
    } catch (_) {
      return null;
    }
  }

  static String? _rawQueryValue(String rawQuery, String key) {
    if (rawQuery.isEmpty) return null;
    for (final kv in rawQuery.split('&')) {
      final i = kv.indexOf('=');
      final k = i >= 0 ? kv.substring(0, i) : kv;
      String decodedKey;
      try {
        decodedKey = Uri.decodeQueryComponent(k);
      } catch (_) {
        decodedKey = k;
      }
      if (decodedKey != key) continue;
      return i >= 0 ? kv.substring(i + 1) : '';
    }
    return null;
  }

  static ProxyNode? _parseHysteria2(String uri) {
    final p = _parseUserinfoUri('hysteria2', uri);
    if (p == null) return null;
    final tag = _uriTag(uri) ?? 'hysteria2';
    final sni = p.q['sni'];
    final raw = <String, dynamic>{
      'name': tag,
      'type': 'hysteria2',
      'server': p.host,
      'port': p.port,
      'password': p.cred,
      if (sni != null && sni.isNotEmpty) 'sni': sni,
      if (p.q['insecure'] == '1' || p.q['allowInsecure'] == '1')
        'skip-cert-verify': true,
    };
    return ProxyNode(
      tag: tag,
      type: 'hysteria2',
      server: p.host,
      port: p.port,
      password: p.cred,
      sni: sni,
      raw: raw,
    );
  }

  static ProxyNode? _parseTuic(String uri) {
    final p = _parseUserinfoUri('tuic', uri);
    if (p == null) return null;
    final tag = _uriTag(uri) ?? 'tuic';
    // tuic://uuid:password@host:port（: 常被百分号编码为 %3A）
    final cred = _safeDecode(p.cred);
    final sep = cred.indexOf(':');
    final uuid = sep > 0 ? cred.substring(0, sep) : cred;
    final password = sep >= 0 ? cred.substring(sep + 1) : '';
    final raw = <String, dynamic>{
      'name': tag,
      'type': 'tuic',
      'server': p.host,
      'port': p.port,
      'uuid': uuid,
      'password': password,
      if ((p.q['sni'] ?? '').isNotEmpty) 'sni': p.q['sni'],
      if ((p.q['alpn'] ?? '').isNotEmpty) 'alpn': p.q['alpn']!.split(','),
      if ((p.q['congestion_control'] ?? p.q['congestion-controller'] ?? '').isNotEmpty)
        'congestion-controller': p.q['congestion_control'] ?? p.q['congestion-controller'],
      if (p.q['insecure'] == '1' || p.q['allowInsecure'] == '1')
        'skip-cert-verify': true,
    };
    return ProxyNode(
      tag: tag,
      type: 'tuic',
      server: p.host,
      port: p.port,
      uuid: uuid,
      password: password,
      sni: p.q['sni'],
      raw: raw,
    );
  }

  static ProxyNode? _parseAnyTls(String uri) {
    final p = _parseUserinfoUri('anytls', uri);
    if (p == null) return null;
    final tag = _uriTag(uri) ?? 'anytls';
    final raw = <String, dynamic>{
      'name': tag,
      'type': 'anytls',
      'server': p.host,
      'port': p.port,
      'password': p.cred,
      if ((p.q['sni'] ?? '').isNotEmpty) 'sni': p.q['sni'],
      if (p.q['insecure'] == '1' || p.q['allowInsecure'] == '1')
        'skip-cert-verify': true,
    };
    return ProxyNode(
      tag: tag,
      type: 'anytls',
      server: p.host,
      port: p.port,
      password: p.cred,
      sni: p.q['sni'],
      raw: raw,
    );
  }

  static ProxyNode? _parseSsr(String uri) {
    try {
      final decoded = _b64UrlDecode(uri.substring('ssr://'.length));
      final qm = decoded.indexOf('?');
      final main = qm >= 0 ? decoded.substring(0, qm) : decoded;
      final qs = qm >= 0 ? decoded.substring(qm + 1) : '';
      final p = main.split(':');
      if (p.length < 6) return null;
      final server = p[0];
      final port = int.tryParse(p[1]) ?? 0;
      final protocol = p[2];
      final method = p[3];
      final obfs = p[4];
      final password = _b64UrlDecode(p[5].split('/').first);
      final params = <String, String>{};
      for (final kv in qs.split('&')) {
        if (kv.isEmpty) continue;
        final i = kv.indexOf('=');
        final k = i >= 0 ? kv.substring(0, i) : kv;
        final v = i >= 0 ? kv.substring(i + 1) : '';
        params[k] = _b64UrlDecode(v);
      }
      final tag = params['remarks']?.isNotEmpty == true ? params['remarks']! : 'ssr';
      final raw = <String, dynamic>{
        'name': tag,
        'type': 'ssr',
        'server': server,
        'port': port,
        'cipher': method,
        'password': password,
        'protocol': protocol,
        'obfs': obfs,
        if (params['obfsparam']?.isNotEmpty == true) 'obfs-param': params['obfsparam'],
        if (params['protoparam']?.isNotEmpty == true)
          'protocol-param': params['protoparam'],
      };
      return ProxyNode(
        tag: tag,
        type: 'ssr',
        server: server,
        port: port,
        cipher: method,
        password: password,
        raw: raw,
      );
    } catch (_) {
      return null;
    }
  }

  static ProxyNode? _parseHysteria(String uri) {
    try {
      final without = uri.substring('hysteria://'.length);
      final hash = without.indexOf('#');
      final tag = hash >= 0 ? _safeDecode(without.substring(hash + 1)) : 'hysteria';
      final body = hash >= 0 ? without.substring(0, hash) : without;
      final qm = body.indexOf('?');
      final hostPort = qm >= 0 ? body.substring(0, qm) : body;
      final hp = _hostPort(hostPort);
      if (hp == null) return null;
      final q = qm >= 0 ? _queryParams(body.substring(qm + 1)) : <String, String>{};
      final auth = q['auth'] ?? '';
      final sni = q['peer'] ?? q['sni'];
      final raw = <String, dynamic>{
        'name': tag,
        'type': 'hysteria',
        'server': hp.$1,
        'port': hp.$2,
        if (auth.isNotEmpty) 'auth_str': auth,
        if (sni != null && sni.isNotEmpty) 'sni': sni,
        if ((q['upmbps'] ?? '').isNotEmpty) 'up': int.tryParse(q['upmbps']!) ?? 0,
        if ((q['downmbps'] ?? '').isNotEmpty)
          'down': int.tryParse(q['downmbps']!) ?? 0,
        if ((q['alpn'] ?? '').isNotEmpty) 'alpn': q['alpn']!.split(','),
        if ((q['obfs'] ?? '').isNotEmpty) 'obfs': q['obfs'],
        if ((q['obfsParam'] ?? q['obfs-param'] ?? '').isNotEmpty)
          'obfs-param': q['obfsParam'] ?? q['obfs-param'],
        if (q['insecure'] == '1') 'skip-cert-verify': true,
      };
      return ProxyNode(
        tag: tag,
        type: 'hysteria',
        server: hp.$1,
        port: hp.$2,
        password: auth,
        sni: sni,
        raw: raw,
      );
    } catch (_) {
      return null;
    }
  }

  static ProxyNode? _parseWireguard(String uri) {
    try {
      final conf = _b64UrlDecode(uri.substring('wireguard://'.length).split('#').first);
      final tag = _uriTag(uri) ?? 'wireguard';
      final kv = <String, String>{};
      for (final line in conf.split('\n')) {
        final l = line.trim();
        if (l.isEmpty || l.startsWith('[')) continue;
        final i = l.indexOf('=');
        if (i < 0) continue;
        kv[l.substring(0, i).trim().toLowerCase()] = l.substring(i + 1).trim();
      }
      final endpoint = kv['endpoint'];
      if (endpoint == null) return null;
      final hp = _hostPort(endpoint);
      if (hp == null) return null;
      final raw = <String, dynamic>{
        'name': tag,
        'type': 'wireguard',
        'server': hp.$1,
        'port': hp.$2,
        'udp': true,
        if (kv['privatekey'] != null) 'private-key': kv['privatekey'],
        if (kv['publickey'] != null) 'public-key': kv['publickey'],
        if (kv['address'] != null) 'ip': kv['address']!.split(',').first.trim(),
        if (kv['presharedkey'] != null) 'preshared-key': kv['presharedkey'],
      };
      return ProxyNode(
        tag: tag,
        type: 'wireguard',
        server: hp.$1,
        port: hp.$2,
        raw: raw,
      );
    } catch (_) {
      return null;
    }
  }
}
