import 'dart:ffi';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../services/app_log.dart';

class Elevation {
  Elevation._();

  @visibleForTesting
  static bool? debugElevatedOverride;

  static bool get isDesktop =>
      Platform.isWindows || Platform.isMacOS || Platform.isLinux;

  static bool get isElevated {
    final override = debugElevatedOverride;
    if (override != null) return override;
    if (Platform.isWindows) return _isUserAnAdmin();
    if (Platform.isMacOS || Platform.isLinux) return _euid() == 0;
    return true;
  }

  static String get relaunchHint => Platform.isWindows
      ? 'TUN 需要创建虚拟网卡并修改路由表，Windows 必须由管理员运行。'
          '点「以管理员身份重启」后重新连接即可；不想提权就用「智能/全局」'
          '模式（系统代理），网页与 App 一样能走代理。'
      : 'TUN 需要 root 权限创建 utun 网卡并修改路由表。macOS 上请改用'
          '「智能/全局」模式（系统代理），或从终端以 root 启动本应用。';

  // ---------------------------------------------------------------- Windows

  static bool _isUserAnAdmin() {
    try {
      final shell32 = DynamicLibrary.open('shell32.dll');
      final fn = shell32.lookupFunction<Int32 Function(), int Function()>(
          'IsUserAnAdmin');
      return fn() != 0;
    } catch (e) {
      // 拿不到就按「未提权」处理：TUN 会失败，但提示是安全的（引导兜底路径）
      AppLog.log('APP', 'IsUserAnAdmin 探测失败: $e');
      return false;
    }
  }

  static Future<bool> relaunchElevated() async {
    if (!Platform.isWindows) return false;
    final exe = Platform.resolvedExecutable;
    // PowerShell 单引号字符串里把单引号转义成两个单引号
    final quoted = exe.replaceAll("'", "''");
    // --admin-restart-for-tun：告诉新实例「你是来接替旧进程的」，让它跳过
    // 单实例互斥量检查。旧实例（非提权）退出通常要 1~3s，只靠延迟等待会偶发
    // 「新实例被旧实例的 mutex 挡回去」，用户看到点完 TUN 应用闪一下就没了。
    final script = 'Start-Sleep -Milliseconds 1500; '
        "Start-Process -FilePath '$quoted' -ArgumentList '--admin-restart-for-tun' -Verb RunAs";
    try {
      await Process.start(
        'powershell.exe',
        ['-NoProfile', '-NonInteractive', '-WindowStyle', 'Hidden', '-Command', script],
        mode: ProcessStartMode.detached,
      );
      AppLog.log('APP', '已安排以管理员身份重启: $exe');
      return true;
    } catch (e) {
      AppLog.error('以管理员身份重启失败: $e');
      return false;
    }
  }

  // ---------------------------------------------------------------- POSIX

  static int _euid() {
    try {
      final fn = DynamicLibrary.process()
          .lookupFunction<Uint32 Function(), int Function()>('geteuid');
      return fn();
    } catch (_) {
      return -1;
    }
  }
}
