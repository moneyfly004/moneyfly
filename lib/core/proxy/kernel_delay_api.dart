library;

const String defaultKernelDelayUrl = 'https://www.gstatic.com/generate_204';

String kernelDelayPath(String tag) =>
    '/proxies/${Uri.encodeComponent(tag)}/delay';

int parseKernelDelayResponse(int? statusCode, Object? data) {
  if (statusCode != 200) return -1;
  if (data is! Map) return -1;
  final d = data['delay'];
  if (d is! num) return -1;
  final ms = d.toInt();
  // 内核偶发返回 0/负数（配置异常），按失败处理，不给假数字
  return ms > 0 ? ms : -1;
}

String? kernelDelayErrorMessage(int? statusCode, Object? data) {
  if (data is Map) {
    final m = data['message']?.toString().trim();
    if (m != null && m.isNotEmpty) return m;
  }
  return statusCode == 200 ? null : 'HTTP $statusCode';
}
