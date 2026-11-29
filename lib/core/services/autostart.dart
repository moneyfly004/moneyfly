import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:launch_at_startup/launch_at_startup.dart';

import 'app_log.dart';

abstract class AutostartBackend {
  void setup({required String appName, required String appPath});
  Future<bool> enable();
  Future<bool> disable();
  Future<bool> isEnabled();
}

class _PluginBackend implements AutostartBackend {
  @override
  void setup({required String appName, required String appPath}) =>
      launchAtStartup.setup(appName: appName, appPath: appPath);

  @override
  Future<bool> enable() => launchAtStartup.enable();

  @override
  Future<bool> disable() => launchAtStartup.disable();

  @override
  Future<bool> isEnabled() => launchAtStartup.isEnabled();
}

class AutostartService {
  AutostartService._();

  static const appName = 'MoneyFly';

  @visibleForTesting
  static AutostartBackend? debugBackend;

  static final AutostartBackend _plugin = _PluginBackend();
  static AutostartBackend get _backend => debugBackend ?? _plugin;

  static bool _inited = false;

  static bool get supported =>
      !kIsWeb && (Platform.isWindows || Platform.isMacOS || Platform.isLinux);

  @visibleForTesting
  static String resolveLaunchPath({String? resolvedExecutable, bool? isMacOS}) {
    final exe = resolvedExecutable ?? Platform.resolvedExecutable;
    final mac = isMacOS ?? (!kIsWeb && Platform.isMacOS);
    if (!mac) return exe;
    // …/MoneyFly.app/Contents/MacOS/MoneyFly → …/MoneyFly.app
    //
    // 两种分隔符都认：喂进来的既然是 macOS 路径（语义上恒为 POSIX '/'），
    // 就不该取决于**宿主平台** —— 否则同一段逻辑在 Windows 上跑单测会失败
    // （实测：CI 的 Windows job 就是这么红掉的），也会让「跨平台构造路径」的
    // 调用方踩坑。谁先出现用谁。
    final slash = exe.indexOf('/Contents/');
    final backslash = exe.indexOf(r'\Contents\');
    final i = switch ((slash, backslash)) {
      (< 0, < 0) => -1,
      (< 0, _) => backslash,
      (_, < 0) => slash,
      _ => slash < backslash ? slash : backslash,
    };
    return i > 0 ? exe.substring(0, i) : exe;
  }

  static String get launchPath => resolveLaunchPath();

  static void _ensureInit() {
    if (_inited) return;
    _inited = true;
    _backend.setup(appName: appName, appPath: launchPath);
  }

  static Future<bool> enable() async {
    if (!supported) {
      AppLog.log('APP', 'autostart: 当前平台不支持');
      return false;
    }
    try {
      _ensureInit();
      final ok = await _backend.enable();
      AppLog.log('APP',
          ok ? 'autostart: 已注册（$launchPath）' : 'autostart: 注册未生效');
      return ok;
    } catch (e) {
      // macOS 侧的原生通道由 macos/Runner/MainFlutterWindow.swift 提供
      // （SMAppService，macOS 13+）。这里若真抛 MissingPluginException /
      // PlatformException，说明原生通道没挂上或系统版本过低 —— 必须留痕，
      // 而不是像旧实现那样被 unawaited 静默吞掉。
      AppLog.error('autostart enable failed: $e');
      return false;
    }
  }

  static Future<bool> disable() async {
    if (!supported) return false;
    try {
      _ensureInit();
      final ok = await _backend.disable();
      AppLog.log('APP', ok ? 'autostart: 已取消注册' : 'autostart: 取消注册未生效');
      return ok;
    } catch (e) {
      AppLog.error('autostart disable failed: $e');
      return false;
    }
  }

  static Future<bool?> isEnabled() async {
    if (!supported) return null;
    try {
      _ensureInit();
      return await _backend.isEnabled();
    } catch (e) {
      AppLog.error('autostart isEnabled failed: $e');
      return null;
    }
  }

  static Future<void> syncOnStartup({required bool prefEnabled}) async {
    if (!supported) return;
    final osEnabled = await isEnabled();
    if (osEnabled == null) return;
    if (!prefEnabled) {
      if (osEnabled) {
        AppLog.log('APP', 'autostart: 设置已关闭但系统里仍注册着 → 清理');
        await disable();
      }
      return;
    }
    if (osEnabled) return;
    AppLog.log('APP',
        'autostart: 设置已开启但系统里没有 → 重新注册（换目录安装/被清理后自愈）');
    await enable();
  }

  @visibleForTesting
  static void resetForTest() {
    _inited = false;
    debugBackend = null;
  }
}
