library;

import 'package:dio/dio.dart';

enum RefreshOutcome {
  success,

  rejected,

  transient,
}

const int kRefreshMaxAttempts = 3;

Duration refreshBackoff(int attempt) {
  switch (attempt) {
    case 1:
      return const Duration(milliseconds: 500);
    case 2:
      return const Duration(milliseconds: 1500);
    default:
      return const Duration(seconds: 3);
  }
}

RefreshOutcome classifyRefreshSuccessBody(Object? data) {
  if (data is Map) {
    final token = data['access_token'];
    if (token != null && token.toString().isNotEmpty) {
      return RefreshOutcome.success;
    }
  }
  return RefreshOutcome.transient;
}

bool shouldEndSession(RefreshOutcome outcome) =>
    outcome == RefreshOutcome.rejected;

bool isAppErrorEnvelope(Object? data) {
  if (data is! Map) return false;
  return data.containsKey('success') && data.containsKey('code');
}

RefreshOutcome classifyRefreshError(Object error) {
  if (error is DioException) {
    final status = error.response?.statusCode;
    if (status == 401 || status == 400) return RefreshOutcome.rejected;
    if (status == 403 && isAppErrorEnvelope(error.response?.data)) {
      return RefreshOutcome.rejected;
    }
    return RefreshOutcome.transient;
  }
  // 非 Dio 异常（本地存储读写失败等）：不据它登出，交给重试/下次再试
  return RefreshOutcome.transient;
}

DateTime? jwtExpiry(String? token) {
  if (token == null || token.isEmpty) return null;
  final parts = token.split('.');
  if (parts.length < 2) return null;
  try {
    var payload = parts[1].replaceAll('-', '+').replaceAll('_', '/');
    payload = payload.padRight((payload.length + 3) & ~3, '=');
    final decoded = String.fromCharCodes(base64Decode(payload));
    final exp = RegExp(r'"exp"\s*:\s*(\d+)').firstMatch(decoded);
    if (exp == null) return null;
    final secs = int.tryParse(exp.group(1)!);
    if (secs == null || secs <= 0) return null;
    return DateTime.fromMillisecondsSinceEpoch(secs * 1000, isUtc: true);
  } catch (_) {
    return null;
  }
}

List<int> base64Decode(String s) {
  const table = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
  final out = <int>[];
  var buffer = 0;
  var bits = 0;
  for (final ch in s.split('')) {
    if (ch == '=') break;
    final v = table.indexOf(ch);
    if (v < 0) continue; // 容忍空白/换行
    buffer = (buffer << 6) | v;
    bits += 6;
    if (bits >= 8) {
      bits -= 8;
      out.add((buffer >> bits) & 0xFF);
    }
  }
  return out;
}

bool needsProactiveRefresh(
  String? accessToken, {
  Duration lead = const Duration(minutes: 10),
  DateTime? now,
}) {
  final exp = jwtExpiry(accessToken);
  if (exp == null) return false;
  final t = (now ?? DateTime.now()).toUtc();
  return exp.difference(t) <= lead;
}
