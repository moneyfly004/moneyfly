import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:moneyfly/core/services/subscription_service.dart';

void main() {
  test('真实 Clash 配置解析（828 节点规模）', () async {
    final f = File('/tmp/mf_clash.yaml');
    if (!f.existsSync()) {
      markTestSkipped('真实配置不存在，跳过（常规 CI）');
      return;
    }
    final raw = f.readAsStringSync();
    final sw = Stopwatch()..start();
    final nodes = SubscriptionService.parseClashYaml(raw);
    sw.stop();
    debugPrint('解析 ${nodes.length} 节点 耗时 ${sw.elapsedMilliseconds}ms');
    expect(nodes.length, greaterThan(0));
    final types = <String, int>{};
    for (final n in nodes) {
      types[n.type] = (types[n.type] ?? 0) + 1;
    }
    debugPrint('类型: ${types.toString()}');
    // 至少覆盖 vless/ss 两种核心协议
    expect(types.containsKey('vless'), isTrue);
    expect(types.containsKey('ss'), isTrue);
    // 无空 server 节点
    expect(nodes.where((n) => n.server.isEmpty || n.port <= 0), isEmpty);
  });
}
