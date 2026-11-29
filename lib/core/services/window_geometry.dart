import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:window_manager/window_manager.dart';

import 'app_log.dart';

class WindowGeometry {
  WindowGeometry._();

  static const double _saneLimit = 20000;
  static const double _saneMin = -20000;

  @visibleForTesting
  static bool isOffScreen(Rect bounds) {
    if (bounds.width < 200 || bounds.height < 200) return true;
    if (bounds.left < _saneMin || bounds.top < _saneMin) return true;
    if (bounds.left > _saneLimit || bounds.top > _saneLimit) return true;
    return false;
  }

  static Future<void> centerOnLaunch() async {
    if (kIsWeb || !(Platform.isWindows || Platform.isMacOS || Platform.isLinux)) {
      return;
    }
    try {
      await windowManager.ensureInitialized();
    } catch (_) {
      return; // main 里已经 ensure 过；失败说明窗口系统不可用，直接放弃
    }
    try {
      final size = await windowManager.getSize();
      if (size.width < 320 || size.height < 480) {
        await windowManager.setSize(const Size(420, 780));
      }
    } catch (e) {
      AppLog.error('窗口尺寸校正失败: $e');
    }
    try {
      // center() 会按「光标所在显示器」的可见区域（去掉任务栏）计算位置
      await windowManager.center();
      AppLog.log('WINDOW', '启动居中完成');
    } catch (e) {
      AppLog.error('窗口居中失败: $e');
    }
  }

  static Future<void> showAndFocus() async {
    try {
      await windowManager.show();
    } catch (e) {
      AppLog.error('窗口显示失败: $e');
    }
    try {
      if (await windowManager.isMinimized()) {
        await windowManager.restore();
      }
    } catch (_) {}
    await ensureOnScreen();
    try {
      await windowManager.focus();
    } catch (e) {
      AppLog.error('窗口置前失败: $e');
    }
  }

  static Future<void> ensureOnScreen() async {
    try {
      final bounds = await windowManager.getBounds();
      if (!isOffScreen(bounds)) return;
      AppLog.error('窗口在屏幕外（$bounds）→ 拉回屏幕正中间');
      try {
        if (bounds.width < 320 || bounds.height < 480) {
          await windowManager.setSize(const Size(420, 780));
        }
      } catch (_) {}
      await windowManager.center();
    } catch (e) {
      AppLog.error('窗口位置自愈失败: $e');
    }
  }
}
