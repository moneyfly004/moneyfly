import 'package:flutter_test/flutter_test.dart';

import 'package:moneyfly/core/services/win_single_instance.dart';

void main() {
  test('非 Windows 平台 ensure() 返回 false 且不抛', () {
    // 测试运行于 macOS/Linux CI：Platform.isWindows=false → 直接放行
    bool result;
    try {
      result = WinSingleInstance.ensure();
    } catch (e) {
      fail('ensure() 不应抛异常: $e');
    }
    expect(result, isFalse,
        reason: '非 Windows 平台不得判定"已有实例"（防止误杀正常启动）');
  });
}
