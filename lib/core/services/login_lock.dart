library;

import 'package:dio/dio.dart';

const int kRateLimitCode = 42900;

enum RateLimitScope {
  login,

  refresh,

  verification,

  other,
}

class RateLimitInfo {
  const RateLimitInfo({
    required this.message,
    required this.scope,
    this.retryAfter,
    this.isAccountLock = false,
  });

  final String message;

  final RateLimitScope scope;

  final Duration? retryAfter;

  final bool isAccountLock;

  Duration get cooldown {
    final ra = retryAfter;
    if (ra == null || ra <= Duration.zero) return const Duration(seconds: 60);
    if (ra < const Duration(seconds: 30)) return const Duration(seconds: 30);
    if (ra > const Duration(minutes: 2)) return const Duration(minutes: 2);
    return ra;
  }
}

bool looksLikeRateLimitMessage(String msg) {
  final m = msg.toLowerCase();
  const zh = ['次数过多', '过于频繁', '频率过高', '稍后再试', '请稍后重试', '已锁定', '锁定'];
  const en = [
    'too many',
    'rate limit',
    'ratelimit',
    'try again later',
    'too frequent',
    'locked',
    'temporarily blocked',
  ];
  return zh.any(m.contains) || en.any(m.contains);
}

bool _looksLikeAccountLock(String msg) {
  final m = msg.toLowerCase();
  return m.contains('锁定') || m.contains('locked') || m.contains('次数过多');
}

Duration? parseRetryAfter(Object? rawValue) {
  if (rawValue == null) return null;
  final raw = rawValue.toString().trim();
  if (raw.isEmpty) return null;
  final secs = int.tryParse(raw);
  if (secs != null) {
    return secs <= 0 ? Duration.zero : Duration(seconds: secs);
  }
  try {
    final when = HttpDateParser.tryParse(raw);
    if (when == null) return null;
    final diff = when.difference(DateTime.now().toUtc());
    return diff.isNegative ? Duration.zero : diff;
  } catch (_) {
    return null;
  }
}

class HttpDateParser {
  static const _months = {
    'jan': 1, 'feb': 2, 'mar': 3, 'apr': 4, 'may': 5, 'jun': 6,
    'jul': 7, 'aug': 8, 'sep': 9, 'oct': 10, 'nov': 11, 'dec': 12,
  };

  static DateTime? tryParse(String s) {
    // Wed, 21 Oct 2015 07:28:00 GMT
    final m = RegExp(r'^[A-Za-z]{3},\s*(\d{1,2})\s+([A-Za-z]{3})\s+(\d{4})\s+'
            r'(\d{2}):(\d{2}):(\d{2})\s+GMT$')
        .firstMatch(s.trim());
    if (m == null) return null;
    final mon = _months[m.group(2)!.toLowerCase()];
    if (mon == null) return null;
    return DateTime.utc(
      int.parse(m.group(3)!),
      mon,
      int.parse(m.group(1)!),
      int.parse(m.group(4)!),
      int.parse(m.group(5)!),
      int.parse(m.group(6)!),
    );
  }
}

RateLimitScope scopeForPath(String? path) {
  final p = (path ?? '').toLowerCase();
  if (p.contains('/auth/login')) return RateLimitScope.login;
  if (p.contains('/auth/refresh')) return RateLimitScope.refresh;
  if (p.contains('verification') ||
      p.contains('forgot-password') ||
      p.contains('reset-password')) {
    return RateLimitScope.verification;
  }
  return RateLimitScope.other;
}

Duration? _waitFromHeaders(Headers? h) {
  if (h == null) return null;
  final ra = parseRetryAfter(h.value('retry-after'));
  if (ra != null && ra > Duration.zero) return ra;
  final reset = h.value('x-ratelimit-reset');
  if (reset != null && reset.trim().isNotEmpty) {
    final when = HttpDateParser.tryParse(reset);
    if (when != null) {
      final d = when.difference(DateTime.now().toUtc());
      if (!d.isNegative) return d;
    }
  }
  return null;
}

Duration? parseWaitFromMessage(String msg) {
  final m = RegExp(r'(\d+)\s*(秒|分钟|分|小时|minutes?|mins?|min|seconds?|secs?|sec|hours?|hrs?|hr)',
          caseSensitive: false)
      .firstMatch(msg);
  if (m == null) return null;
  final n = int.tryParse(m.group(1)!);
  if (n == null || n <= 0) return null;
  final unit = m.group(2)!.toLowerCase();
  if (unit.startsWith('秒') || unit.startsWith('sec')) return Duration(seconds: n);
  if (unit.startsWith('小时') || unit.startsWith('hour') || unit.startsWith('hr')) {
    return Duration(hours: n);
  }
  return Duration(minutes: n);
}

RateLimitInfo? parseRateLimit(Object error, {String? path}) {
  final scope = scopeForPath(path);

  if (error is DioException) {
    final resp = error.response;
    final status = resp?.statusCode;
    final data = resp?.data;
    String? msg;
    int? code;
    if (data is Map) {
      final m = data['message'] ?? data['detail'] ?? data['error'];
      if (m != null) msg = m.toString();
      final c = data['code'];
      if (c is num) code = c.toInt();
      if (c is String) code = int.tryParse(c);
    } else if (data is String && data.trim().isNotEmpty) {
      msg = data.trim();
    }

    final isLimit = status == 429 || code == kRateLimitCode;
    if (isLimit) {
      final text = (msg == null || msg.trim().isEmpty)
          ? '请求过于频繁，请稍后再试'
          : msg.trim();
      return RateLimitInfo(
        message: text,
        scope: scope,
        // 顺序：Retry-After → X-RateLimit-Reset → 从文案里抠（后端只写了文案）
        retryAfter: _waitFromHeaders(resp?.headers) ?? parseWaitFromMessage(text),
        isAccountLock: _looksLikeAccountLock(text),
      );
    }
    // 429 之外：拿不到状态码时靠文案兜底（但仅限非登录失败语义）
    if (msg != null && looksLikeRateLimitMessage(msg)) {
      return RateLimitInfo(
        message: msg,
        scope: scope,
        isAccountLock: _looksLikeAccountLock(msg),
      );
    }
    return null;
  }

  // 非 Dio 异常：ApiException / 普通 Exception，只能看文案
  final text = _messageOf(error);
  if (looksLikeRateLimitMessage(text)) {
    return RateLimitInfo(
      message: text,
      scope: scope,
      retryAfter: parseWaitFromMessage(text),
      isAccountLock: _looksLikeAccountLock(text),
    );
  }
  return null;
}

String _messageOf(Object error) {
  try {
    final dynamic d = error;
    final m = d.message;
    if (m != null && m.toString().trim().isNotEmpty) return m.toString();
  } catch (_) {}
  return error.toString();
}

String formatRemaining(Duration d) {
  final s = d.inSeconds;
  if (s <= 0) return '';
  if (s < 60) return '$s 秒';
  final m = s ~/ 60;
  final rest = s % 60;
  if (rest == 0) return '$m 分钟';
  return '$m 分 $rest 秒';
}
