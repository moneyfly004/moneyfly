library;

import 'dart:async';

typedef SubscribeFetch = Future<String> Function(String url);

class SubscribeUrlFailover {
  SubscribeUrlFailover._();

  static String tokenOf(String url) {
    if (url.isEmpty) return '';
    final m = RegExp(r'[?&]token=([^&#]+)').firstMatch(url);
    return m?.group(1) ?? '';
  }

  static List<String> candidates({
    required String primary,
    Iterable<String> backups = const [],
    String? preferred,
    String? pinned,
    int Function(String url)? hostPriority,
  }) {
    final out = <String>[];
    void add(String? u) {
      final v = (u ?? '').trim();
      if (v.isEmpty || out.contains(v)) return;
      out.add(v);
    }

    final primaryToken = tokenOf(primary);
    // pinned 只在「与主地址同一份订阅」时采用：避免拿别的账号的 token 去请求
    final pinnedToken = tokenOf(pinned ?? '');
    if (pinnedToken.isNotEmpty && pinnedToken == primaryToken) {
      add(pinned);
    }
    final preferredToken = tokenOf(preferred ?? '');
    // preferred 只在「与主地址同一份订阅」时采用：避免续费/重建订阅后
    // 拿着旧 token 的地址反复失败（旧地址会 403/404）
    if (preferredToken.isNotEmpty && preferredToken == primaryToken) {
      add(preferred);
    }
    final rest = <String>[primary];
    for (final b in backups) {
      final t = tokenOf(b);
      // 备用地址必须与主地址同 token；不同 token 的一律跳过（可能是别的订阅/别的账号）
      if (t.isNotEmpty && primaryToken.isNotEmpty && t != primaryToken) continue;
      rest.add(b);
    }
    if (hostPriority != null) {
      // 稳定排序：快的在前（实测结果），相同则保持面板给的顺序
      final indexed = <({String url, int pri, int idx})>[
        for (var i = 0; i < rest.length; i++)
          (url: rest[i], pri: hostPriority(rest[i]), idx: i),
      ]..sort((a, b) => a.pri != b.pri ? a.pri.compareTo(b.pri) : a.idx.compareTo(b.idx));
      for (final e in indexed) {
        add(e.url);
      }
    } else {
      for (final u in rest) {
        add(u);
      }
    }
    return out;
  }

  static Future<({String url, String raw})> fetchFirst({
    required String primary,
    Iterable<String> backups = const [],
    String? preferred,
    String? pinned,
    int Function(String url)? hostPriority,
    required SubscribeFetch fetch,
    bool Function(String raw)? looksUsable,
    void Function(String url)? onSuccess,
    void Function(String url, String reason)? onAttemptFailed,
    // 上限必须覆盖「面板下发的全部域名 + 上次记住的那个」：
    // 线上 `/user/subscribe` 会下发 5~8 个订阅域名（moneyfly.dpdns.org /
    // moneyfly.dpdns.org / sub.moneyfly.dpdns.org / new.moneyfly.dpdns.org /
    // sub.fastora.top / fastora.top）。旧上限 4 时，如果只有最后那个域名能用
    // （前面的都被屏蔽），客户端会**静默放弃**——而需求是「任意一个能拉到就行」。
    //
    // 但候选还会按**实测测速**重排（快的在前），于是"唯一能用的那个"完全可能被
    // 排到上限之外、永远轮不到（客户 henry11：直连 IP 的 ddns 域名在其网络不可达，
    // 只有 Cloudflare 那个能用）→ 上限放宽到 8，并且用"整体时间预算"来兜底：
    // 只要还没超预算就继续往下试，避免被排序+截断卡死，也不会无限拖。
    int maxAttempts = 8,
    Duration overallBudget = const Duration(seconds: 30),
    Duration firstAttemptTimeout = const Duration(seconds: 8),
    int raceWidth = 2,
  }) async {
    final list = candidates(
        primary: primary,
        backups: backups,
        preferred: preferred,
        pinned: pinned,
        hostPriority: hostPriority);
    if (list.isEmpty) {
      throw StateError('没有可用的订阅地址');
    }

    var attempts = 0;
    Object? lastError;
    final deadline = DateTime.now().add(overallBudget);

    Future<({String url, String raw})?> tryOnce(String url,
        {Duration? timeout}) async {
      attempts++;
      try {
        final Future<String> f = fetch(url);
        final raw = timeout == null ? await f : await f.timeout(timeout);
        if (raw.trim().isEmpty) {
          onAttemptFailed?.call(url, 'empty');
          lastError = StateError('订阅地址返回空内容: $url');
          return null;
        }
        final usable = looksUsable;
        if (usable != null && !usable(raw)) {
          onAttemptFailed?.call(url, 'content');
          lastError = StateError('订阅地址返回的不是订阅内容: $url');
          return null;
        }
        onSuccess?.call(url);
        return (url: url, raw: raw);
      } catch (e) {
        onAttemptFailed?.call(url, _classify(e));
        lastError = e;
        return null;
      }
    }

    Future<({String url, String raw})?> race(List<String> urls) {
      final completer = Completer<({String url, String raw})?>();
      var pending = urls.length;
      for (final u in urls) {
        unawaited(tryOnce(u).then((r) {
          if (r != null) {
            if (!completer.isCompleted) completer.complete(r);
          } else if (--pending == 0) {
            if (!completer.isCompleted) completer.complete(null);
          }
        }));
      }
      return completer.future;
    }

    // ① 首个候选（当前线路 / 用户选的线路）单独先试，用更短的超时
    var idx = 0;
    final first = await tryOnce(list[idx], timeout: firstAttemptTimeout);
    if (first != null) return first;
    idx++;

    // ①' 只有一个候选时，短超时失败**不能直接判死**：大订阅在慢速网络上就是会
    //    超过 firstAttemptTimeout —— 用完整超时给同一个地址再试一次。
    var firstFullTried = false;
    if (list.length == 1) {
      firstFullTried = true;
      final retry = await tryOnce(list.first);
      if (retry != null) return retry;
    }

    // ② 首尝试失败 → 接下来 raceWidth 个候选并行竞速
    while (idx < list.length && attempts < maxAttempts) {
      final batch = <String>[];
      for (var i = 0; i < raceWidth && idx + i < list.length; i++) {
        if (attempts + batch.length >= maxAttempts) break;
        batch.add(list[idx + i]);
      }
      if (batch.isEmpty) break;
      idx += batch.length;
      final won = batch.length == 1
          ? await tryOnce(batch.first)
          : await race(batch);
      if (won != null) return won;
      // 至少要试 2 个（单次超时可能是这个域名慢/被墙），之后按整体预算收敛
      if (attempts >= 2 && DateTime.now().isAfter(deadline)) break;
    }

    // ② 最后的兜底：首地址此前只被**短超时**试过一次（慢但可用的地址会被误判），
    //    这里用完整超时再给它一次机会，避免"其实能通却报拉取失败"。
    //
    //    只在还没用满 maxAttempts 时才补这一次：maxAttempts 的语义是"别让用户
    //    干等太久"，已经试满上限就如实报错（单候选的情形在上面的 ①' 已单独处理，
    //    因为那种情况多试一次是成功与失败的分界）。
    if (!firstFullTried && attempts < maxAttempts) {
      firstFullTried = true;
      final lastChance = await tryOnce(list.first);
      if (lastChance != null) return lastChance;
    }

    throw lastError ?? StateError('订阅地址全部不可用');
  }

  static String _classify(Object e) {
    final s = e.toString().toLowerCase();
    if (e is TimeoutException || s.contains('timeout')) return 'timeout';
    if (s.contains('socket') || s.contains('connection')) return 'connect';
    if (s.contains('handshake') || s.contains('certificate')) return 'tls';
    if (s.contains('host') || s.contains('dns') || s.contains('name')) return 'dns';
    return 'error';
  }
}
