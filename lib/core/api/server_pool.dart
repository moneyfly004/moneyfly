import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

class LineDiag {
  const LineDiag({
    required this.at,
    required this.host,
    required this.kind,
    required this.detail,
  });

  final DateTime at;
  final String host;

  final String kind;
  final String detail;

  String get line =>
      '${at.toIso8601String()} [$kind] $host — $detail';

  @override
  String toString() => line;
}

class ServerPool {
  ServerPool._();

  static final ServerPool instance = ServerPool._();

  static final List<String> domains = _decodeAll(const [
    // https://moneyfly.dpdns.org/api/v1 —— 主域名
    'Mi4uKilgdXU3NTQ/Izw2I3Q+Kj40KXQ1KD11OyozdSxr',
    // https://sub.moneyfly.dpdns.org/api/v1
    'Mi4uKilgdXUpLzh0NzU0PyM8NiN0Pio+NCl0NSg9dTsqM3Usaw==',
    // https://new.moneyfly.dpdns.org/api/v1
    'Mi4uKilgdXU0Py10NzU0PyM8NiN0Pio+NCl0NSg9dTsqM3Usaw==',
    // https://sub.fastora.top/api/v1
    'Mi4uKilgdXUpLzh0PDspLjUoO3QuNSp1OyozdSxr',
    // https://fastora.top/api/v1
    'Mi4uKilgdXU8OykuNSg7dC41KnU7KjN1LGs=',
  ]);

  static const _prefsKeyIndex = 'serverPoolIndex';
  static const _prefsKeyRank = 'serverPoolRank';
  static const _prefsKeyHasWorking = 'serverPoolHasWorking';
  static const _prefsKeyCustom = 'serverPoolCustomBase';
  static const _prefsKeyUserPin = 'serverPoolUserPin';
  static const _prefsKeyFailUntil = 'serverPoolFailUntil';
  // 域名池结构版本：移除失效主域名后，旧版本存的下标/排名需要按主机名迁移，
  // 否则「旧下标 1」会被错误解释成新列表里的另一台服务器。
  static const _prefsKeyPoolV2 = 'serverPoolDomainsV2';

  // 旧版（v2.2.43 及以前）域名池顺序，仅用于把旧持久化下标迁移到新列表。
  static const _legacyHosts = [
    'dy.moneyfly.top',
    'moneyfly.dpdns.org',
    'sub.moneyfly.dpdns.org',
    'new.moneyfly.dpdns.org',
    'sub.fastora.top',
    'fastora.top',
  ];

  // 已下线的域名不再作为服务器，但旧订阅 / 旧缓存里仍可能带有它：
  // 改写订阅地址时要认得出并换成当前服务器，不能让客户一直撞已经失效的域名。
  static const _retiredHosts = ['dy.moneyfly.top'];

  static const failCooldown = Duration(minutes: 10);

  static const _failedPenalty = 1 << 18;

  static List<String> _decodeAll(List<String> encoded) => [
        for (final e in encoded)
          String.fromCharCodes([
            for (final c in base64.decode(e)) c ^ 0x5A,
          ]),
      ];

  /// 内置服务器序号（从 0 开始）；自定义/未知返回 -1。
  int builtinIndexOf(String base) {
    final normalized = normalizeBase(base);
    if (normalized.isEmpty) return -1;
    return domains.indexOf(normalized);
  }

  int? builtinIndexOfHost(String host) {
    final h = host.trim().toLowerCase();
    if (h.isEmpty) return null;
    for (var i = 0; i < domains.length; i++) {
      final dh = Uri.tryParse(domains[i])?.host.toLowerCase();
      if (dh == h) return i;
    }
    return null;
  }

  int _index = 0;
  String _custom = '';
  bool _loaded = false;
  bool _hasWorking = false;
  List<int> _rank = const [];
  String _userPin = '';
  final Map<String, int> _failUntilMs = {};
  final List<LineDiag> _diag = [];

  List<String> get all => List.unmodifiable(domains);

  String get customBase => _custom;
  bool get usingCustom => _custom.isNotEmpty;

  /// 未固定服务器、也未使用自定义地址 → 自动选择模式。
  bool get isAuto => _userPin.isEmpty && _custom.isEmpty;

  String get userPinnedBase => _userPin;

  String get userPinnedHost => _hostOf(_userPin);

  bool get hasUserPin => _userPin.isNotEmpty;

  bool get onUserPinnedLine =>
      _userPin.isEmpty || normalizeBase(_userPin) == normalizeBase(activeBase);

  bool get fellBackFromPin => _userPin.isNotEmpty && !onUserPinnedLine;

  String get activeBase {
    if (_custom.isNotEmpty) return _custom;
    // 还没实测出可用域名时，直接用**实测最快**的那个；一旦有过成功记录，
    // 就用上次成功的那个（它已被证明在本机网络可用）。
    if (!_hasWorking && _rank.isNotEmpty) return _ordered[_rank.first];
    return domains[_index];
  }

  List<String> get _ordered {
    final out = <String>[];
    final seen = <int>{};
    for (final i in _rank) {
      if (i >= 0 && i < domains.length && seen.add(i)) out.add(domains[i]);
    }
    for (var i = 0; i < domains.length; i++) {
      if (seen.add(i)) out.add(domains[i]);
    }
    return out;
  }

  int priorityOfHost(String host) {
    final h = host.trim().toLowerCase();
    if (h.isEmpty) return 1 << 20;
    final base = _rankedPriority(h);
    return isRecentlyFailed(h) ? base + _failedPenalty : base;
  }

  int _rankedPriority(String hostLower) {
    final ordered = _ordered;
    for (var i = 0; i < ordered.length; i++) {
      if (Uri.tryParse(ordered[i])?.host.toLowerCase() == hostLower) return i;
    }
    return (1 << 20) + hostLower.hashCode.abs() % 1000;
  }

  bool isRecentlyFailed(String host) {
    final h = host.trim().toLowerCase();
    if (h.isEmpty) return false;
    final until = _failUntilMs[h];
    if (until == null) return false;
    if (until <= DateTime.now().millisecondsSinceEpoch) {
      _failUntilMs.remove(h); // 已过期，顺手清掉
      return false;
    }
    return true;
  }

  void noteDomainFailure(String urlOrBase, {String kind = 'connect'}) {
    final host = _hostOf(urlOrBase);
    if (host.isEmpty) return;
    _failUntilMs[host] =
        DateTime.now().add(failCooldown).millisecondsSinceEpoch;
    noteDiag(host, kind, '连接失败，${failCooldown.inMinutes} 分钟内降级为兜底项');
    _persistFailures();
  }

  void noteDomainSuccess(String urlOrBase) {
    final host = _hostOf(urlOrBase);
    if (host.isEmpty) return;
    if (_failUntilMs.remove(host) != null) _persistFailures();
  }

  @visibleForTesting
  void debugSetFailureUntil(String host, DateTime until) {
    final h = host.trim().toLowerCase();
    if (h.isEmpty) return;
    _failUntilMs[h] = until.millisecondsSinceEpoch;
  }

  void clearFailureCooldown([String? host]) {
    if (host == null || host.trim().isEmpty) {
      if (_failUntilMs.isEmpty) return;
      _failUntilMs.clear();
    } else {
      if (_failUntilMs.remove(host.trim().toLowerCase()) == null) return;
    }
    _persistFailures();
  }

  static String hostOf(String urlOrBase) => _hostOf(urlOrBase);

  static String _hostOf(String urlOrBase) {
    final v = urlOrBase.trim();
    if (v.isEmpty) return '';
    final u = Uri.tryParse(v.contains('://') ? v : 'https://$v');
    final h = u?.host.toLowerCase() ?? '';
    if (h.isNotEmpty) return h;
    // 允许直接传裸主机名
    return v.toLowerCase();
  }

  /// 界面脱敏：`moneyfly.dpdns.org` → `mo***ly.d***s.org`。
  /// 保留 TLD、各段首尾字符，中间一律替换为 `***`；IP 每段同样打码。
  static String maskHost(String urlOrHost) {
    final raw = urlOrHost.trim();
    if (raw.isEmpty) return '';
    final u = Uri.tryParse(raw.contains('://') ? raw : 'https://$raw');
    final host = (u != null && u.host.isNotEmpty) ? u.host : raw;
    final h = host.toLowerCase();
    if (h.isEmpty) return '';
    if (h.contains(':')) {
      // IPv6：只保留首尾，避免泄漏完整地址
      if (h.length <= 6) return '***';
      return '${h.substring(0, 2)}***${h.substring(h.length - 2)}';
    }
    final parts = h.split('.').where((p) => p.isNotEmpty).toList();
    if (parts.isEmpty) return '';
    final isIpv4 =
        parts.length == 4 && parts.every((p) => int.tryParse(p) != null);
    if (isIpv4) return parts.map(_maskLabel).join('.');
    final tld = parts.removeLast();
    if (parts.isEmpty) return _maskLabel(tld);
    return '${parts.map(_maskLabel).join('.')}.$tld';
  }

  static String maskBase(String base) {
    final raw = base.trim();
    if (raw.isEmpty) return '';
    final u = Uri.tryParse(raw.contains('://') ? raw : 'https://$raw');
    if (u == null || u.host.isEmpty) return maskHost(raw);
    final port = u.hasPort ? ':${u.port}' : '';
    return '${maskHost(u.host)}$port';
  }

  static String _maskLabel(String s) {
    if (s.isEmpty) return '';
    if (s.length <= 2) return '***';
    if (s.length <= 4) {
      return '${s.substring(0, 1)}***${s.substring(s.length - 1)}';
    }
    return '${s.substring(0, 2)}***${s.substring(s.length - 2)}';
  }

  void _persistFailures() {
    final now = DateTime.now().millisecondsSinceEpoch;
    final live = <String, int>{
      for (final e in _failUntilMs.entries)
        if (e.value > now) e.key: e.value,
    };
    _failUntilMs
      ..clear()
      ..addAll(live);
    try {
      SharedPreferences.getInstance().then((p) {
        p.setString(_prefsKeyFailUntil, jsonEncode(live));
      });
    } catch (_) {}
  }

  // ---------- 线路诊断（⑦：客服可查"哪个域名、什么原因失败"）----------

  void noteDiag(String host, String kind, String detail) {
    _diag.add(LineDiag(
        at: DateTime.now(), host: host, kind: kind, detail: detail));
    if (_diag.length > diagLimit) {
      _diag.removeRange(0, _diag.length - diagLimit);
    }
  }

  static const diagLimit = 60;

  static final ValueNotifier<({String pinned, String active})?> fallbackNotice =
      ValueNotifier(null);

  static String _notifiedPair = '';

  // 自动换线提示整个进程只弹一次：用户明确要求「只提示一次即可」，
  // 不能因为每次请求换到的备用域名不同（或反复切 tab / 进设置）就反复出现。
  static bool _fallbackNoticeShown = false;

  @visibleForTesting
  static void debugResetFallbackNotice() {
    _notifiedPair = '';
    _fallbackNoticeShown = false;
    fallbackNotice.value = null;
  }

  void noteEffectiveLine(String usedBaseOrUrl, {String? failedBaseOrUrl}) {
    final usedHost = _hostOf(usedBaseOrUrl);
    if (usedHost.isEmpty) return;
    final pinHost = userPinnedHost;
    String failedHost = '';
    if (pinHost.isNotEmpty && usedHost != pinHost) {
      failedHost = pinHost; // 用户所选线路不可达 → 优先说明所选线路
    } else if (failedBaseOrUrl != null) {
      // 没有固定线路时：本次请求从哪个域名失败并换了线路，也要提示用户。
      final fh = _hostOf(failedBaseOrUrl);
      if (fh.isNotEmpty && fh != usedHost) failedHost = fh;
    }
    if (failedHost.isEmpty) return;
    final pair = '$failedHost→$usedHost';
    if (pair == _notifiedPair) return;
    _notifiedPair = pair;
    noteDiag(usedHost, 'fallback', '$failedHost 不可达，已改用 $usedHost');
    if (_fallbackNoticeShown) return;
    _fallbackNoticeShown = true;
    fallbackNotice.value = (pinned: failedHost, active: usedHost);
  }

  /// 清掉当前待展示的提示；不会重置「整个进程只提示一次」的标记。
  static void clearFallbackNotice() => fallbackNotice.value = null;

  List<LineDiag> get diagnostics => List.unmodifiable(_diag.reversed);

  String lineSummary() {
    final eff = activeHost;
    if (_userPin.isEmpty) return '自动 ｜ 实际：$eff';
    if (onUserPinnedLine) return '你选：$userPinnedHost ｜ 实际：$eff';
    return '你选：$userPinnedHost ｜ 实际：$eff（该线路不可达，已自动兜底）';
  }

  Future<void> applyLatencyRanking(List<String> fastestFirst) async {
    final rank = <int>[];
    for (final base in fastestFirst) {
      final i = domains.indexOf(normalizeBase(base));
      if (i >= 0 && !rank.contains(i)) rank.add(i);
    }
    if (rank.isEmpty) return;
    _rank = rank;
    try {
      final p = await SharedPreferences.getInstance();
      await p.setString(_prefsKeyRank, rank.join(','));
    } catch (_) {}
  }

  String get activeHost {
    final u = Uri.tryParse(activeBase);
    return u?.host ?? activeBase;
  }

  String get activeAuthority {
    final u = Uri.tryParse(activeBase);
    if (u == null || u.host.isEmpty) return '';
    return '${u.scheme}://${u.authority}';
  }

  String rewriteToActiveLine(String url) {
    final raw = url.trim();
    if (raw.isEmpty) return '';
    final u = Uri.tryParse(raw);
    if (u == null || u.host.isEmpty) return '';
    final scheme = u.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') return '';
    // 池外域名不改写（用户自建面板 / 第三方后端）；已下线域名的旧地址例外，
    // 它们仍属于同一套后端，必须改写到当前可用服务器。
    if (!_isPoolHost(u.host) && !_isRetiredHost(u.host)) return '';
    final authority = activeAuthority;
    if (authority.isEmpty) return '';
    final target = Uri.tryParse(authority);
    if (target != null && u.scheme == target.scheme && u.authority == target.authority) {
      return ''; // 已经是当前线路，无需改写
    }
    // query 可能含 token 明文，保持不变
    final rebuilt = '$authority${u.path}${u.hasQuery ? '?${u.query}' : ''}';
    if (rebuilt == raw) return '';
    return rebuilt;
  }

  static bool _isPoolHost(String host) {
    final h = host.trim().toLowerCase();
    if (h.isEmpty) return false;
    for (final base in domains) {
      if (Uri.tryParse(base)?.host.toLowerCase() == h) return true;
    }
    return false;
  }

  static bool isPoolHost(String host) => _isPoolHost(host);

  static bool _isRetiredHost(String host) {
    final h = host.trim().toLowerCase();
    return _retiredHosts.contains(h);
  }

  int get activeIndex => _index;

  int _migratedIndex(int legacyIndex) {
    if (legacyIndex < 0 || legacyIndex >= _legacyHosts.length) return 0;
    final host = _legacyHosts[legacyIndex];
    final i = domains
        .indexWhere((d) => Uri.tryParse(d)?.host.toLowerCase() == host);
    return i >= 0 ? i : 0;
  }

  List<int> _migrateRank(String raw) {
    final out = <int>[];
    for (final part in raw.split(',')) {
      final old = int.tryParse(part.trim());
      if (old == null || old < 0 || old >= _legacyHosts.length) continue;
      final host = _legacyHosts[old];
      final i = domains
          .indexWhere((d) => Uri.tryParse(d)?.host.toLowerCase() == host);
      if (i >= 0 && !out.contains(i)) out.add(i);
    }
    return out;
  }

  String _migratePin(String oldPin) {
    if (oldPin.isEmpty) return '';
    final host = _hostOf(oldPin);
    if (host == 'dy.moneyfly.top') return ''; // 已下线主域名，不再固定到它
    for (final d in domains) {
      if (Uri.tryParse(d)?.host.toLowerCase() == host) return d;
    }
    return oldPin; // 用户自定义域名保持不变
  }

  Future<void> ensureLoaded() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final p = await SharedPreferences.getInstance();
      final migrated = p.getBool(_prefsKeyPoolV2) ?? false;
      if (!migrated) {
        // 旧域名池（含已失效的 dy.moneyfly.top）→ 新域名池：按主机名迁移，
        // 避免旧下标被错误解释成新列表里的另一台服务器。
        final legacyIndex = p.getInt(_prefsKeyIndex) ?? 0;
        _index = _migratedIndex(legacyIndex);
        _custom = (p.getString(_prefsKeyCustom) ?? '').trim();
        _hasWorking = p.getBool(_prefsKeyHasWorking) ?? false;
        _rank = _migrateRank(p.getString(_prefsKeyRank) ?? '');
        _userPin = _migratePin(normalizeBase(p.getString(_prefsKeyUserPin) ?? ''));
        await p.setBool(_prefsKeyPoolV2, true);
        await p.setInt(_prefsKeyIndex, _index);
        if (_rank.isEmpty) {
          await p.remove(_prefsKeyRank);
        } else {
          await p.setString(_prefsKeyRank, _rank.join(','));
        }
        if (_userPin.isEmpty) {
          await p.remove(_prefsKeyUserPin);
        } else {
          await p.setString(_prefsKeyUserPin, _userPin);
        }
      } else {
        final idx = p.getInt(_prefsKeyIndex) ?? 0;
        if (idx >= 0 && idx < domains.length) _index = idx;
        _custom = (p.getString(_prefsKeyCustom) ?? '').trim();
        _hasWorking = p.getBool(_prefsKeyHasWorking) ?? false;
        _rank = (p.getString(_prefsKeyRank) ?? '')
            .split(',')
            .map((e) => int.tryParse(e.trim()) ?? -1)
            .where((i) => i >= 0 && i < domains.length)
            .toList();
        _userPin = normalizeBase(p.getString(_prefsKeyUserPin) ?? '');
      }
      final failRaw = p.getString(_prefsKeyFailUntil) ?? '';
      if (failRaw.isNotEmpty) {
        final decoded = jsonDecode(failRaw);
        if (decoded is Map) {
          final now = DateTime.now().millisecondsSinceEpoch;
          decoded.forEach((k, v) {
            final until = v is int ? v : int.tryParse('$v');
            if (until != null && until > now) {
              _failUntilMs['$k'.toLowerCase()] = until;
            }
          });
        }
      }
    } catch (_) {
      // 读取失败按默认（主域名）处理，不影响使用
    }
  }

  Future<void> markWorking(String base, {bool userInitiated = false}) async {
    final normalized = normalizeBase(base);
    if (normalized.isEmpty) return;
    if (userInitiated) {
      _userPin = normalized;
      // 用户刚选了这条 → 立刻清掉它的失败冷却，保证"选了就用它"
      clearFailureCooldown(_hostOf(normalized));
    }
    final i = domains.indexOf(normalized);
    if (i >= 0) {
      _index = i;
      _custom = '';
      _hasWorking = true;
    } else {
      _custom = normalized;
    }
    noteDomainSuccess(normalized);
    try {
      final p = await SharedPreferences.getInstance();
      await p.setInt(_prefsKeyIndex, _index);
      await p.setString(_prefsKeyCustom, _custom);
      await p.setBool(_prefsKeyHasWorking, _hasWorking);
      if (_userPin.isEmpty) {
        await p.remove(_prefsKeyUserPin);
      } else {
        await p.setString(_prefsKeyUserPin, _userPin);
      }
    } catch (_) {}
  }

  Future<void> retryUserPinnedLine() async {
    if (_userPin.isEmpty) return;
    clearFailureCooldown(_hostOf(_userPin));
    await markWorking(_userPin, userInitiated: true);
  }

  String? nextUntried(List<String> tried) {
    // 顺序 = 当前生效域名 → 用户选的线路 → 实测排名（快到慢）→ 其余；
    // 其中**刚失败的域名排到最后**（冷却期），避免每次请求都先白等一次超时。
    final current = activeBase;
    final head = <String>[
      if (_custom.isNotEmpty) _custom,
      current,
      if (_userPin.isNotEmpty) _userPin,
      ..._ordered,
      ...domains,
    ];
    final fresh = <String>[];
    final cooling = <String>[];
    for (final c in head) {
      if (tried.contains(c) || fresh.contains(c) || cooling.contains(c)) continue;
      (isRecentlyFailed(_hostOf(c)) ? cooling : fresh).add(c);
    }
    final candidates = <String>[...fresh, ...cooling];
    return candidates.isEmpty ? null : candidates.first;
  }

  Future<void> reset() async {
    _index = 0;
    _custom = '';
    _hasWorking = false;
    _userPin = '';
    clearFailureCooldown();
    try {
      final p = await SharedPreferences.getInstance();
      await p.setInt(_prefsKeyIndex, 0);
      await p.remove(_prefsKeyCustom);
      await p.remove(_prefsKeyUserPin);
    } catch (_) {}
  }

  Future<void> setCustom(String input) async {
    final normalized = normalizeBase(input);
    if (normalized.isEmpty) return;
    await markWorking(normalized, userInitiated: true);
  }

  Future<void> clearCustom() async {
    _custom = '';
    _userPin = '';
    try {
      final p = await SharedPreferences.getInstance();
      await p.remove(_prefsKeyCustom);
      await p.remove(_prefsKeyUserPin);
    } catch (_) {}
  }

  static bool isLoopbackOrPrivateHost(String host) {
    final h = host.toLowerCase();
    if (h == 'localhost' || h.endsWith('.localhost')) return true;
    if (h == '::1' || h.startsWith('fe80:') || h.startsWith('fc') ||
        h.startsWith('fd')) {
      return true; // IPv6 回环 / 链路本地 / ULA
    }
    final p = h.split('.');
    if (p.length != 4) return false;
    final a = int.tryParse(p[0]);
    final b = int.tryParse(p[1]);
    if (a == null || b == null) return false;
    if (a == 127 || a == 10) return true;
    if (a == 192 && b == 168) return true;
    if (a == 172 && b >= 16 && b <= 31) return true;
    if (a == 169 && b == 254) return true;
    return false;
  }

  static String normalizeBase(String input) {
    var v = input.trim();
    if (v.isEmpty) return '';
    if (!v.contains('://')) v = 'https://$v';
    while (v.endsWith('/')) {
      v = v.substring(0, v.length - 1);
    }
    v = v.replaceAll(RegExp(r'/+$'), '');
    // 只给了主机名（或带路径但不是 /api/v1）时补上接口前缀
    final u = Uri.tryParse(v);
    if (u == null || u.host.isEmpty) return '';
    final scheme = u.scheme.toLowerCase();
    if (scheme != 'https' && scheme != 'http') return '';
    if (scheme == 'http' && !isLoopbackOrPrivateHost(u.host)) return '';
    final path = u.path.replaceAll(RegExp(r'/+$'), '');
    if (path.isEmpty) {
      // 用 authority（含端口）而不是 host：否则 `http://host:8000` 会被重建为
      // `http://host/api/v1`，端口丢失 → 自建服务器在非标准端口上必然连错。
      return '${u.scheme}://${u.authority}/api/v1';
    }
    return v;
  }

  static bool isConnectionFailure(Object error) {
    if (error is DioException) {
      switch (error.type) {
        case DioExceptionType.connectionTimeout:
        case DioExceptionType.connectionError:
        case DioExceptionType.receiveTimeout:
        case DioExceptionType.sendTimeout:
          return true;
        default:
          // 有响应 = 服务端可达；无响应且类型未知时按连接失败处理（保守重试一次）
          if (error.response != null) return false;
          return error.error is SocketException ||
              error.error is HandshakeException ||
              error.message?.toLowerCase().contains('socket') == true;
      }
    }
    return error is SocketException || error is HandshakeException;
  }

  static bool isRetryableOnRotation(Object error, String method,
      {String? path}) {
    // 刷新令牌**绝不换域名重试**：该接口一旦成功就会轮换并拉黑旧 refresh_token，
    // 若第一次已成功而响应在途中丢失，换域名拿同一个旧 token 再刷必然 401
    // 「刷新令牌已失效」→ 反而把用户登出（见 refresh_policy.dart）。
    if (path != null && path.contains('/auth/refresh')) return false;
    if (!isConnectionFailure(error)) return false;
    final m = method.toUpperCase();
    final idempotent = m == 'GET' || m == 'HEAD' || m == 'OPTIONS';
    if (idempotent) return true;
    if (error is! DioException) return false;
    return error.type == DioExceptionType.connectionError ||
        error.type == DioExceptionType.connectionTimeout;
  }
}

Interceptor buildServerFailoverInterceptor(Dio dio,
    {void Function(String message)? onLog}) {
  return InterceptorsWrapper(
    onResponse: (r, h) {
      final base = r.requestOptions.baseUrl;
      // 成功即解除该域名的失败冷却（③）；失败冷却只在连接层失败时写入
      if (base.isNotEmpty) ServerPool.instance.noteDomainSuccess(base);
      if (base.isNotEmpty && base != ServerPool.instance.activeBase) {
        unawaited(ServerPool.instance.markWorking(base));
      }
      h.next(r);
    },
    onError: (e, h) async {
      final opts = e.requestOptions;
      // 请求方显式声明「不要换域名重试」（如 /auth/refresh：换了反而会把用户登出）
      if (opts.extra['_noDomainFailover'] == true) {
        h.next(e);
        return;
      }
      // 写操作只在"压根没连上"时重试，避免服务端已执行过又被重试（重复下单/签到）
      if (!ServerPool.isRetryableOnRotation(e, opts.method, path: opts.path)) {
        h.next(e);
        return;
      }
      final tried = <String>[
        ...?(opts.extra['_domainTried'] as List?)?.map((v) => v.toString()),
      ];
      final current =
          opts.baseUrl.isNotEmpty ? opts.baseUrl : ServerPool.instance.activeBase;
      if (!tried.contains(current)) tried.add(current);
      // 连接层失败 → 该域名进入冷却（③）+ 记一条线路诊断（⑦）。
      // 冷却只影响**排序**（仍在候选里），TTL 10 分钟，用户手动换线路时立即清空。
      ServerPool.instance.noteDomainFailure(current, kind: 'connect');
      ServerPool.instance.noteDiag(
          ServerPool.hostOf(current), 'connect', '${opts.method} ${opts.path} 连接失败（${e.type}）');
      opts.extra['_domainTried'] = tried;

      Object lastError = e;
      while (true) {
        final next = ServerPool.instance.nextUntried(tried);
        if (next == null) break; // 池内域名都试过了 → 如实报错
        tried.add(next);
        opts.extra['_domainTried'] = tried;
        opts.baseUrl = next;
        onLog?.call('[线路切换] $current 连接失败（${e.type}）→ 改试 $next');
        try {
          final retried = await dio.fetch(opts);
          ServerPool.instance.noteDomainSuccess(next);
          ServerPool.instance
              .noteEffectiveLine(next, failedBaseOrUrl: current);
          unawaited(ServerPool.instance.markWorking(next));
          h.resolve(retried);
          return;
        } catch (e2) {
          lastError = e2 is DioException ? e2 : e;
          ServerPool.instance.noteDomainFailure(next, kind: 'connect');
          if (!ServerPool.isRetryableOnRotation(lastError, opts.method,
              path: opts.path)) {
            break;
          }
        }
      }
      h.next(lastError is DioException ? lastError : e);
    },
  );
}
