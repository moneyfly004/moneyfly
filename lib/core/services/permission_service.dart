import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

class PermissionService {
  PermissionService._();
  static final PermissionService instance = PermissionService._();

  static const _channel = MethodChannel('top.moneyfly/vpn_permissions');

  static bool get _isAndroid => !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  Future<bool> prepareVpn() async {
    if (!_isAndroid) return true;
    try {
      final res = await _channel.invokeMethod<bool>('prepareVpn')
          .timeout(const Duration(seconds: 45), onTimeout: () => null);
      if (res != null) return res;
      // 原生回调超时（极少数 ROM 弹框被吞 / Activity 被系统强杀导致 result
      // 未回传）时，用 isVpnPrepared 兜底判定，避免连接流程永久挂起：
      // 弹框期间被静默拒绝 → prepare()!=null → false；已授权但回调丢失 → true。
      return await isVpnPrepared();
    } catch (_) {
      return false;
    }
  }

  Future<bool> isVpnPrepared() async {
    if (!_isAndroid) return true;
    try {
      return await _channel.invokeMethod<bool>('isVpnPrepared') ?? true;
    } catch (_) {
      return true;
    }
  }

  Future<bool> isBatteryOptimizationIgnored() async {
    if (!_isAndroid) return true;
    try {
      return await _channel.invokeMethod<bool>('isBatteryOptimizationIgnored') ?? false;
    } catch (_) {
      return true;
    }
  }

  Future<void> requestIgnoreBatteryOptimization() async {
    if (!_isAndroid) return;
    try {
      await _channel.invokeMethod<void>('requestIgnoreBatteryOptimization');
    } catch (_) {}
  }

  Future<void> openBatterySettings() async {
    if (!_isAndroid) return;
    try {
      await _channel.invokeMethod<void>('openBatterySettings');
    } catch (_) {}
  }

  Future<void> openVpnSettings() async {
    if (!_isAndroid) return;
    try {
      await _channel.invokeMethod<void>('openVpnSettings');
    } catch (_) {}
  }

  Future<String> getVendor() async {
    if (!_isAndroid) return 'desktop';
    try {
      return await _channel.invokeMethod<String>('getVendor') ?? 'unknown';
    } catch (_) {
      return 'unknown';
    }
  }

  Future<bool> requestNotificationPermission() async {
    if (!_isAndroid) return true;
    try {
      return await _channel.invokeMethod<bool>('requestNotificationPermission')
          .timeout(const Duration(seconds: 20), onTimeout: () => null) ?? true;
    } catch (_) {
      return true;
    }
  }

  Future<bool> ensureAllForConnect() async {
    final vpnOk = await prepareVpn();
    if (!vpnOk) return false;
    await requestNotificationPermission();
    return true;
  }
}
