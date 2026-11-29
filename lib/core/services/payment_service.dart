import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../api/api_client.dart';
import '../api/endpoints.dart';
import '../models/models.dart';
import '../utils/serial_executor.dart';
import 'local_paths.dart';

class PaymentService {
  PaymentService._();
  static final PaymentService instance = PaymentService._();

  static const _cacheFileName = 'package_catalog.json';

  static final SerialExecutor _cacheIoQueue = SerialExecutor();

  List<Plan>? _plans;
  List<PayMethod>? _methods;

  Future<List<Plan>> plans({bool force = false}) async {
    if (!force && _plans != null) return _plans!;
    final data = await ApiClient.instance.get(Endpoints.packages);
    final list = (data is List ? data : <dynamic>[])
        .map((e) => Plan.fromJson(Map<String, dynamic>.from(e as Map)))
        .toList()
      ..sort((a, b) => a.price.compareTo(b.price));
    _plans = list;
    unawaited(_enqueueCacheIo(_persist));
    return list;
  }

  Future<List<PayMethod>> methods({bool force = false}) async {
    if (!force && _methods != null) return _methods!;
    final data = await ApiClient.instance.get(Endpoints.paymentMethods);
    final list = (data is List ? data : <dynamic>[])
        .map((e) => PayMethod.fromJson(Map<String, dynamic>.from(e as Map)))
        .where((m) => !m.isCrypto) // USDT/加密货币移动端不提供
        .toList()
      ..sort((a, b) => a.sortOrder.compareTo(b.sortOrder));
    _methods = list;
    unawaited(_enqueueCacheIo(_persist));
    return list;
  }

  Future<({List<Plan> plans, List<PayMethod> methods})?> loadCatalog() async {
    try {
      final f = await _cacheFile();
      if (f == null || !f.existsSync()) return null;
      final decoded = jsonDecode(await f.readAsString());
      if (decoded is Map) {
        final plans = (decoded['plans'] as List? ?? const [])
            .map((e) => Plan.fromJson(Map<String, dynamic>.from(e as Map)))
            .toList();
        final methods = (decoded['methods'] as List? ?? const [])
            .map((e) => PayMethod.fromJson(Map<String, dynamic>.from(e as Map)))
            .where((m) => !m.isCrypto) // 旧缓存里可能残留 USDT，移动端一并过滤
            .toList();
        if (plans.isEmpty && methods.isEmpty) return null;
        return (plans: plans, methods: methods);
      }
    } catch (_) {}
    return null;
  }

  void adoptCatalog(List<Plan> plans, List<PayMethod> methods) {
    _plans = plans;
    _methods = methods;
  }

  Future<File?> _cacheFile() async {
    final dir = await LocalPaths.supportDir();
    if (dir == null) return null;
    return File('${dir.path}/$_cacheFileName');
  }

  Future<void> _persist() async {
    try {
      final f = await _cacheFile();
      if (f == null) return;
      final plans = _plans;
      final methods = _methods;
      if (plans == null && methods == null) return;
      await f.writeAsString(
        jsonEncode({
          'plans': (plans ?? const []).map((p) => p.toJson()).toList(),
          'methods': (methods ?? const []).map((m) => m.toJson()).toList(),
        }),
        flush: true,
      );
    } catch (_) {}
  }

  static Future<void> _enqueueCacheIo(Future<void> Function() job) =>
      _cacheIoQueue.run(job);
}
