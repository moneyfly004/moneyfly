import 'package:flutter_test/flutter_test.dart';
import 'package:moneyfly/core/proxy/proxy_core_embedded.dart';

void main() {
  group('看门狗判定：内核能回 HTTP 就不能判死', () {
    test('轮询失败但没到阈值 → 保活（不急着断）', () {
      expect(
          decideWatchdog(
              pollOk: false,
              consecutiveFailures: 2,
              deadThreshold: 3,
              nativeAlive: false),
          WatchdogAction.keepAlive);
    });

    test('内核 API 回了 401/403（鉴权失败）→ 调用方已按 pollOk=true 处理，判健康', () {
      // 401/403 在上层被归一化成 pollOk=true（内核活着，只是鉴权不对）
      expect(
          decideWatchdog(
              pollOk: true,
              consecutiveFailures: 5,
              deadThreshold: 3,
              nativeAlive: false),
          WatchdogAction.healthy);
    });

    test('真连不上 API + 原生也说不存活 → 才判死', () {
      expect(
          decideWatchdog(
              pollOk: false,
              consecutiveFailures: 3,
              deadThreshold: 3,
              nativeAlive: false),
          WatchdogAction.declareDead);
    });

    test('原生说存活（隧道还在）→ 即使 API 连不上也保活（宁不断连）', () {
      expect(
          decideWatchdog(
              pollOk: false,
              consecutiveFailures: 9,
              deadThreshold: 3,
              nativeAlive: true),
          WatchdogAction.keepAlive);
    });
  });
}
