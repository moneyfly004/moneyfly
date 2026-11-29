import 'dart:io';

import 'package:shared_preferences/shared_preferences.dart';

import '../api/api_client.dart';
import 'local_paths.dart';
import 'subscription_cache.dart';

class AppDataCleaner {
  AppDataCleaner._();

  static Future<void> cleanupOnLaunch() async {
    try {
      final fresh = !await LocalPaths.markerExists();
      if (fresh) {
        // 全新安装 / 应用数据被清（卸载残留复活、手动清数据等）→ 全量清理
        await _wipeAll();
      } else {
        // 老安装（覆盖升级/正常启动）→ 仅让版本过期的订阅缓存失效并删除
        await SubscriptionCache.instance.readLatest();
      }
      await LocalPaths.writeMarker();
    } catch (_) {
      // 清理失败不阻塞启动
    }
  }

  static Future<void> wipeForLogout() async {
    try {
      await _wipeAll();
    } catch (_) {}
  }

  static Future<void> _wipeAll() async {
    // 1) 应用支持目录内容：订阅缓存 / http.log / 规则集 / Android 内核 work 等，
    //    保留安装标记（区分全新安装的依据）
    final support = await LocalPaths.supportDir();
    if (support != null) {
      await LocalPaths.clearDirectoryContents(
        support,
        keepFiles: {LocalPaths.markerFileName},
      );
    }
    // 2) 文档目录下的崩溃日志
    final docs = await LocalPaths.documentsDir();
    if (docs != null) {
      await LocalPaths.deleteBestEffort(Directory('${docs.path}/crash_logs'));
    }
    // 3) 系统缓存目录内容（Android cacheDir = libmoneyfly 临时文件）
    final cache = await LocalPaths.cacheDir();
    if (cache != null) {
      await LocalPaths.clearDirectoryContents(cache);
    }
    // 4) 桌面端内核工作目录（mihomo config.yaml + geo 数据）；
    //    Android 内核文件位于 filesDir（= 支持目录，第 1 步已清）
    if (!Platform.isAndroid && !Platform.isIOS) {
      await LocalPaths.deleteBestEffort(
        Directory('${Directory.systemTemp.path}/moneyfly_core'),
      );
    }
    // 5) 偏好全部清除（连接设置/自动登录/语言/主题…回出厂默认）
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.clear();
    } catch (_) {}
    // 6) 登录 token（内存 + 系统 Keychain / 加密存储）
    try {
      await ApiClient.clearTokens();
    } catch (_) {}
  }
}
