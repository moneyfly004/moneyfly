import 'package:flutter/foundation.dart';

import '../../l10n/app_strings.dart';
import '../api/api_client.dart';
import '../models/models.dart';
import 'subscription_service.dart';
import 'user_service.dart';

enum AccountStatus {
  ok,
  unknown,
  noSubscription,
  expired,
  deviceFull,
  subscriptionDisabled,
  accountDisabled,
}

class AccountService extends ChangeNotifier {
  AccountService._();
  static final AccountService instance = AccountService._();

  SubscriptionInfo? sub;

  AccountStatus status = AccountStatus.unknown;

  bool loaded = false;

  String? serverMessage;

  static bool _isDisableMessage(String msg) {
    final m = msg.toLowerCase();
    return msg.contains('禁用') ||
        msg.contains('禁止') ||
        m.contains('disabled') ||
        m.contains('banned');
  }

  static AccountStatus classify(SubscriptionInfo s) {
    // 账号被管理员禁用优先判定：封号 ≠ 套餐停用，文案/动作必须不同
    // （封号提示联系客服解封；套餐停用提示续费/升级）。
    if (s.accountDisabled) return AccountStatus.accountDisabled;
    final subActive =
        s.isActive && (s.status.isEmpty || s.status == 'active');
    if (!subActive) return AccountStatus.subscriptionDisabled;
    // 到期判定以「后端返回的 is_expired」为准（服务器时间，权威），
    // 不用本地时钟与 expire_time 比较 —— 用户时钟偏差(快/慢)不再被误判
    // 到期而清缓存/拦截连接。
    final expired = s.isExpired;
    if (expired) return AccountStatus.expired;
    if (s.deviceLimit > 0 && s.currentDevices >= s.deviceLimit) {
      // ⚠️ 这里是「已达到上限」而不是「本机超限」：
      // 后端不会把超限设备计入 currentDevices，所以**第 6 台看到的数字同样是 5/5**。
      // 也就是说这个状态无法区分"我是被允许的第 5 台"和"我是多出来的第 6 台"。
      // 因此它只用于**提示**（首页 / 我的 → 琥珀色横幅 + 「管理设备」入口），
      // 绝不用于拦截连接 —— 否则第 5 台（合法范围内）会被自己拦死，
      // 表现为"更新订阅后点连接提示要升级设备"（用户实测反馈的缺陷）。
      // 拦截交给后端判定：超限设备拉订阅时后端只下发错误节点，
      // 客户端据此（SubscribeIssue.deviceFull）拒绝连接，见 isConnectionBlocked。
      return AccountStatus.deviceFull;
    }
    if (s.subscribeUrl.isEmpty) return AccountStatus.noSubscription;
    return AccountStatus.ok;
  }

  bool get isBlocked =>
      status == AccountStatus.expired ||
      status == AccountStatus.subscriptionDisabled ||
      status == AccountStatus.accountDisabled ||
      status == AccountStatus.noSubscription;

  bool get needsAttention =>
      isBlocked || status == AccountStatus.deviceFull;

  bool get isConnectionBlocked =>
      isBlocked || SubscriptionService.instance.deviceRejected;

  static const Duration freshTtl = Duration(seconds: 60);
  DateTime? _fetchedAt;

  DateTime? get fetchedAt => _fetchedAt;

  bool get isStale {
    final at = _fetchedAt;
    if (at == null) return true;
    return DateTime.now().difference(at) > freshTtl;
  }

  Future<AccountStatus> refresh({bool force = false}) async {
    final needFresh = force ||
        !loaded ||
        isStale ||
        status == AccountStatus.deviceFull ||
        status == AccountStatus.expired ||
        status == AccountStatus.subscriptionDisabled ||
        status == AccountStatus.accountDisabled ||
        status == AccountStatus.noSubscription;
    if (!needFresh) return status;
    try {
      final info = await SubscriptionService.instance.fetchInfo();
      sub = info;
      status = classify(info);
      serverMessage = null;
      _fetchedAt = DateTime.now();
      // 后端已经不再拒绝本机（例如管理员把设备上限从 1 改成 500）：
      // 立刻清掉"被拒绝"的粘滞标记与旧提示，让订阅/连接恢复
      await SubscriptionService.instance.clearRejectionIfInRange(info);
    } catch (e) {
      final msg = ApiClient.errorMsg(e);
      // 禁用账号：后端所有业务接口 403「账户已被禁用…」→ 明确判定为禁用，
      // 而不是当网络错误处理（否则会出现登录后无任何提示却连不上 VPN）
      if (_isDisableMessage(msg)) {
        status = AccountStatus.accountDisabled;
        serverMessage = msg;
      }
      // 其余失败（断网/超时等）：保留旧判定；若从未成功过则维持 unknown，
      // 连接门禁放行由内核报错兜底，不把网络抖动误判为「到期/禁用」
    }
    loaded = true;
    notifyListeners();
    return status;
  }

  Future<List<ProxyNode>> refreshAfterPurchase() async {
    UserService.instance.invalidateCache();
    final accF = refresh(force: true);
    final nodesF = SubscriptionService.instance.fetchNodes(force: true);
    await accF;
    return nodesF;
  }

  void reset() {
    _fetchedAt = null;
    sub = null;
    status = AccountStatus.unknown;
    loaded = false;
    serverMessage = null;
    notifyListeners();
  }

  String get blockText {
    switch (status) {
      case AccountStatus.expired:
        return AppStrings.t('account_expired_block');
      case AccountStatus.deviceFull:
        return AppStrings.t('device_full_block', {
          'cur': '${sub?.currentDevices ?? 0}',
          'limit': '${sub?.deviceLimit ?? 0}',
        });
      case AccountStatus.accountDisabled:
        return serverMessage?.isNotEmpty == true
            ? serverMessage!
            : AppStrings.t('account_disabled_block');
      case AccountStatus.subscriptionDisabled:
        return AppStrings.t('sub_disabled_block');
      case AccountStatus.noSubscription:
        return AppStrings.t('no_sub_block');
      case AccountStatus.ok:
      case AccountStatus.unknown:
        return '';
    }
  }

  String get blockTitle {
    switch (status) {
      case AccountStatus.expired:
        return AppStrings.t('account_expired_title');
      case AccountStatus.deviceFull:
        return AppStrings.t('device_full_title');
      case AccountStatus.accountDisabled:
        return AppStrings.t('account_disabled_title');
      case AccountStatus.subscriptionDisabled:
        return AppStrings.t('sub_disabled_title');
      case AccountStatus.noSubscription:
        return AppStrings.t('no_sub_title');
      case AccountStatus.ok:
      case AccountStatus.unknown:
        return '';
    }
  }
}
