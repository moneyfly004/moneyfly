import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

import '../../l10n/app_strings.dart';
import 'settings_store.dart';

class LocalNotify {
  LocalNotify._();
  static final LocalNotify instance = LocalNotify._();

  final _plugin = FlutterLocalNotificationsPlugin();
  bool _initialized = false;

  Future<void> init() async {
    if (_initialized || kIsWeb) return;
    try {
      const android = AndroidInitializationSettings('@drawable/ic_stat_vpn');
      const darwin = DarwinInitializationSettings();
      await _plugin.initialize(const InitializationSettings(
        android: android, macOS: darwin, iOS: darwin,
      ));
      _initialized = true;
    } catch (_) {
      // 测试环境或平台插件不可用时静默跳过
    }
  }

  Future<bool> _enabled() async {
    try {
      final s = await SettingsStore.instance.load();
      return s['notify'] != false;
    } catch (_) {
      return true; // 读不到设置时不阻断通知（与默认值 true 行为一致）
    }
  }

  Future<void> showExpiryWarning(int remainingDays) async {
    if (!_initialized) return;
    if (!await _enabled()) return;
    final title = AppStrings.t('expiry_notify_title');
    final body = AppStrings.t('expiry_notify_body', {'days': '$remainingDays'});
    await _plugin.show(
      2001,
      title,
      body,
      NotificationDetails(
        android: AndroidNotificationDetails(
          'moneyfly_expiry', 'Subscription Expiry',
          importance: Importance.high, priority: Priority.high,
        ),
        macOS: const DarwinNotificationDetails(),
      ),
    );
  }

  Future<void> showReconnectFailed() async {
    if (!_initialized) return;
    if (!await _enabled()) return;
    await _plugin.show(
      2002,
      AppStrings.t('reconnect_fail_notify_title'),
      AppStrings.t('reconnect_fail_notify_body'),
      NotificationDetails(
        android: AndroidNotificationDetails(
          'moneyfly_conn', 'Connection Status',
          importance: Importance.defaultImportance,
        ),
        macOS: const DarwinNotificationDetails(),
      ),
    );
  }
}
