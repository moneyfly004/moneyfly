import 'dart:convert';
import 'dart:io';

import 'local_paths.dart';
import 'update_service.dart';

class SubscriptionCache {
  SubscriptionCache._();
  static final SubscriptionCache instance = SubscriptionCache._();

  static const fileName = 'subscription_cache.json';

  Future<File?> _file() async {
    final dir = await LocalPaths.supportDir();
    if (dir == null) return null;
    return File('${dir.path}/$fileName');
  }

  Future<void> write({required String subscribeUrl, required String raw}) async {
    final f = await _file();
    if (f == null || subscribeUrl.isEmpty || raw.isEmpty) return;
    try {
      final dir = f.parent;
      if (!dir.existsSync()) await dir.create(recursive: true);
      await f.writeAsString(
        jsonEncode({
          'v': 1,
          'subscribeUrl': subscribeUrl,
          'appVersion': UpdateInfo.currentVersion,
          'fetchedAt': DateTime.now().toIso8601String(),
          'raw': raw,
        }),
        flush: true,
      );
    } catch (_) {
      // 缓存写失败不影响主流程（下次成功拉取会重写）
    }
  }

  Future<({String subscribeUrl, String raw})?> readLatest() async {
    final f = await _file();
    if (f == null) return null;
    try {
      if (!await f.exists()) return null;
      final decoded = jsonDecode(await f.readAsString());
      if (decoded is! Map) {
        await LocalPaths.deleteBestEffort(f);
        return null;
      }
      final m = Map<String, dynamic>.from(decoded);
      final url = m['subscribeUrl']?.toString() ?? '';
      final raw = m['raw']?.toString() ?? '';
      final ver = m['appVersion']?.toString() ?? '';
      // 版本升级（或当前无法确定版本时）→ 旧缓存过期，删除并强制重拉
      if (raw.isEmpty || url.isEmpty || ver != UpdateInfo.currentVersion) {
        await LocalPaths.deleteBestEffort(f);
        return null;
      }
      return (subscribeUrl: url, raw: raw);
    } catch (_) {
      // 解析失败视为坏缓存，删除
      await LocalPaths.deleteBestEffort(f);
      return null;
    }
  }

  Future<void> clear() async {
    final f = await _file();
    if (f == null) return;
    await LocalPaths.deleteBestEffort(f);
  }
}
