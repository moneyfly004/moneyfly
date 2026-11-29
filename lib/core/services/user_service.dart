import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../api/api_client.dart';
import '../api/endpoints.dart';
import '../models/models.dart';
import '../utils/serial_executor.dart';
import 'local_paths.dart';

class UserService {
  UserService._();
  static final UserService instance = UserService._();

  static const _cacheFileName = 'dashboard_cache.json';

  static final SerialExecutor _cacheIoQueue = SerialExecutor();

  DashboardInfo? _dashboardCache;

  DashboardInfo? get cachedDashboard => _dashboardCache;

  Future<DashboardInfo> dashboard({bool force = false}) async {
    if (!force && _dashboardCache != null) return _dashboardCache!;
    if (!force) {
      final cached = await loadCachedDashboard();
      if (cached != null) {
        _dashboardCache = cached;
        return cached;
      }
    }
    final data = await ApiClient.instance.get(Endpoints.dashboardInfo);
    _dashboardCache =
        DashboardInfo.fromJson(Map<String, dynamic>.from(data as Map));
    unawaited(_enqueueCacheIo(() => _persist(_dashboardCache!)));
    return _dashboardCache!;
  }

  Future<DashboardInfo?> loadCachedDashboard() async {
    try {
      final f = await _cacheFile();
      if (f == null || !f.existsSync()) return null;
      final decoded = jsonDecode(await f.readAsString());
      if (decoded is Map) {
        return DashboardInfo.fromJson(Map<String, dynamic>.from(decoded));
      }
    } catch (_) {}
    return null;
  }

  void adoptCachedDashboard(DashboardInfo info) => _dashboardCache = info;

  void invalidateCache() {
    _dashboardCache = null;
    unawaited(_enqueueCacheIo(_deleteCacheFile));
  }

  Future<File?> _cacheFile() async {
    final dir = await LocalPaths.supportDir();
    if (dir == null) return null;
    return File('${dir.path}/$_cacheFileName');
  }

  Future<void> _persist(DashboardInfo info) async {
    try {
      final f = await _cacheFile();
      if (f == null) return;
      await f.writeAsString(jsonEncode(info.toJson()), flush: true);
    } catch (_) {}
  }

  Future<void> _deleteCacheFile() async {
    try {
      final f = await _cacheFile();
      if (f != null && f.existsSync()) await f.delete();
    } catch (_) {}
  }

  static Future<void> _enqueueCacheIo(Future<void> Function() job) =>
      _cacheIoQueue.run(job);

  Future<UserInfo> me() async {
    final data = await ApiClient.instance.get(Endpoints.me);
    return UserInfo.fromJson(Map<String, dynamic>.from(data as Map));
  }
}
