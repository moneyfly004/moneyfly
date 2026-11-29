import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import '../api/api_client.dart';
import '../proxy/proxy_core.dart';
import 'account_service.dart';
import 'local_notify.dart';
import 'subscription_service.dart';

class SubscriptionScheduler {
  SubscriptionScheduler._();
  static final SubscriptionScheduler instance = SubscriptionScheduler._();

  static const interval = Duration(minutes: 30);

  static const resumeMinGap = Duration(minutes: 10);

  Timer? _timer;
  bool _started = false;
  bool _busy = false;

  DateTime _lastAttempt = DateTime.fromMillisecondsSinceEpoch(0);

  int _failStreak = 0;
  static const _backoffMax = Duration(minutes: 60);

  Duration get _minGap {
    if (_failStreak <= 0) return resumeMinGap;
    final minutes = resumeMinGap.inMinutes * (1 << _failStreak.clamp(0, 3));
    return Duration(
        minutes: minutes.clamp(resumeMinGap.inMinutes, _backoffMax.inMinutes));
  }

  bool get started => _started;

  int _notifiedDays = 0;

  void start() {
    if (_started) return;
    // 测试环境不启定时器（flutter_test 会因残留周期 Timer 报错）
    if (!kIsWeb && Platform.environment.containsKey('FLUTTER_TEST')) return;
    _started = true;
    _timer?.cancel();
    _timer = Timer.periodic(interval, (_) => unawaited(_tick()));
  }

  void stop() {
    _started = false;
    _timer?.cancel();
    _timer = null;
    _failStreak = 0;
  }

  Future<void> onAppResumed() async {
    if (!_started) return;
    if (DateTime.now().difference(_lastAttempt) < _minGap) return;
    await _tick();
  }

  Future<void> _tick() async {
    if (_busy) return;
    _busy = true;
    _lastAttempt = DateTime.now();
    try {
      final ok = await _refreshOnce();
      if (ok) {
        _failStreak = 0;
      } else {
        _failStreak++;
      }
    } finally {
      _busy = false;
    }
  }

  Future<bool> _refreshOnce() async {
    // 未登录（token 缺失）时跳过
    final token = await ApiClient.readAccessToken();
    if (token == null || token.isEmpty) return false;
    // 1) 订阅信息 + 账号状态判定（失败不阻塞，保留上次判定）
    try {
      await AccountService.instance.refresh(force: true);
    } catch (_) {}
    // 到期提醒：剩余 ≤7 天且未过期时提醒一次(按天数去重,避免每 30 分钟重复弹)
    final acc = AccountService.instance;
    final sub = acc.sub;
    if (acc.status == AccountStatus.expired) {
      _notifiedDays = -1; // 已到期:复位,续费后可再次提醒
    } else if (sub != null &&
        sub.remainingDays > 0 &&
        sub.remainingDays <= 7 &&
        _notifiedDays != sub.remainingDays) {
      _notifiedDays = sub.remainingDays;
      try {
        await LocalNotify.instance.showExpiryWarning(sub.remainingDays);
      } catch (_) {}
    }
    // 2) 强制重拉订阅原文（成功覆盖本地缓存 + 内存），失败回退本地缓存
    try {
      final nodes =
          await SubscriptionService.instance.fetchNodes(force: true);
      // 3) 安全合并：不打断正在使用的连接
      await ConnectionController.instance.applySubscriptionNodes(nodes);
      // 拉取成功即算成功 —— 即使节点为空（后端下发占位节点/无可线路，例如
      // 到期或禁用），那也是一次**成功的**响应，不该触发失败退避。
      return true;
    } catch (e) {
      // 设备被踢下线：后端对该设备的订阅请求返回 **403** → 主动断开当前连接，
      // 让被删设备尽快下线（下次手动刷新/回前台也会再次收到提示）。
      //
      // 必须要求 403 这个**结构化证据**：旧实现只看错误文案里的关键词
      // （含 'removed'/'kicked'/'禁止' 即算），而 errorMsg 可能返回网关/WAF 的
      // 整页文本 —— 一张恰好含这些词的拦截页就能把客户正在用的连接断开、
      // 清空订阅缓存，并告诉他「账号已被禁用」。
      final msg = ApiClient.errorMsg(e);
      final serverRejected = e is DioException &&
          (e.response?.statusCode == 403 || e.response?.statusCode == 401);
      if (serverRejected && SubscriptionService.isKickedMessage(msg)) {
        SubscriptionService.instance.clearCache();
        final conn = ConnectionController.instance;
        if (conn.status == ConnStatus.connected ||
            conn.status == ConnStatus.connecting ||
            conn.status == ConnStatus.reconnecting) {
          try {
            await conn.disconnect();
          } catch (_) {}
        }
      }
      return false;
    }
  }
}
