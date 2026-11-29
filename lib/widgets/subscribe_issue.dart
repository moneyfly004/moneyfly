import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../core/services/account_service.dart';
import '../core/proxy/proxy_core.dart';
import '../core/services/device_service.dart';
import '../core/services/app_log.dart';
import '../core/services/auth_service.dart';
import '../core/services/subscription_service.dart';
import '../core/services/user_service.dart';
import '../l10n/app_strings.dart';
import '../main.dart';
import '../pages/devices/devices_page.dart';
import '../theme/app_theme.dart';

class SubscribeIssuePrompt {
  SubscribeIssuePrompt._();

  static final Set<SubscribeIssue> _shownThisRun = {};

  static void resetForTest() => _shownThisRun.clear();

  static Future<bool> showIfAny(
    BuildContext context, {
    Future<void> Function()? onRetry,
    bool force = false,
  }) async {
    final issue = SubscriptionService.instance.lastIssue;
    if (issue == null) return false;
    // 首页/节点页已经有受限横幅解释的原因（到期/设备满/被禁用/未开通）不再弹框：
    // 横幅本身带 CTA，再弹一次对话框纯属打扰（也会让同一句文案出现两次）。
    // 但「本机被删除」这类**横幅不会显示**的原因必须弹 —— 否则用户完全没有线索。
    if (issue != SubscribeIssue.deviceKicked &&
        issue != SubscribeIssue.noSubscribeUrl &&
        issue != SubscribeIssue.network &&
        issue != SubscribeIssue.badContent &&
        AccountService.instance.isBlocked) {
      return false;
    }
    if (!force && _shownThisRun.contains(issue)) return false;
    _shownThisRun.add(issue);
    if (!context.mounted) return false;
    await _show(context, issue, onRetry: onRetry);
    return true;
  }

  static Future<void> _show(
    BuildContext context,
    SubscribeIssue issue, {
    Future<void> Function()? onRetry,
  }) async {
    final acc = AccountService.instance;
    final title = _title(issue, acc);
    final body = _body(issue, acc);
    final primary = _primaryLabel(issue);

    final action = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: MFColors.card,
        title: Text(title, style: const TextStyle(fontSize: 15.5)),
        content: Text(body,
            style: TextStyle(
                fontSize: 13, color: MFColors.txt2, height: 1.55)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, 'cancel'),
            child: Text(AppStrings.t('cancel')),
          ),
          // 被踢场景的次选：重新登录（重新登记本机）——后端接口不可用时的兜底
          if (issue == SubscribeIssue.deviceKicked)
            TextButton(
              onPressed: () => Navigator.pop(ctx, 'relogin'),
              child: Text(AppStrings.t('issue_relogin')),
            ),
          // 状态类原因（到期/停用/设备数/被移除）都可能是后端还没刷新到最新：
          // 给一个「重新检查」，让用户续费/删设备后不必重开 App
          if (onRetry != null && _retryable(issue))
            TextButton(
              onPressed: () => Navigator.pop(ctx, 'retry'),
              child: Text(AppStrings.t('issue_recheck')),
            ),
          if (primary != null)
            TextButton(
              onPressed: () => Navigator.pop(ctx, 'primary'),
              child: Text(primary,
                  style: const TextStyle(fontWeight: FontWeight.w700)),
            ),
        ],
      ),
    );
    if (action == 'relogin') {
      if (!context.mounted) return;
      await _relogin(context);
      return;
    }
    if (action == 'retry' && onRetry != null) {
      _shownThisRun.remove(issue);
      await onRetry();
      return;
    }
    if (action != 'primary' || !context.mounted) return;

    switch (issue) {
      case SubscribeIssue.deviceKicked:
        // 首选「重新绑定本机」：token 仍然有效，一次调用就能恢复，用户不用重新输密码。
        // 后端没上这个接口（旧版后端）或失败 → 回退「重新登录」。
        if (await _rebind(context, onRetry)) return;
        if (context.mounted) await _relogin(context);
        return;
      case SubscribeIssue.noSubscribeUrl:
      case SubscribeIssue.authRequired:
        // 登录态失效：重新登录是唯一出路（重试/换网络都没用）
        await _relogin(context);
        return;
      case SubscribeIssue.expired:
      case SubscribeIssue.noSubscription:
        mainTabIndex.value = 2; // 套餐页
        return;
      case SubscribeIssue.deviceFull:
        await Navigator.of(context).push(
            MaterialPageRoute(builder: (_) => const DevicesPage()));
        return;
      case SubscribeIssue.subscriptionDisabled:
      case SubscribeIssue.accountDisabled:
        // 只能联系客服：不提供动作（上面 primary 为 null）
        return;
      case SubscribeIssue.network:
      case SubscribeIssue.badContent:
        if (onRetry != null) await onRetry();
        return;
    }
  }

  static Future<bool> _rebind(
      BuildContext context, Future<void> Function()? onRetry) async {
    final r = await DeviceService.instance.rebindCurrent();
    if (!context.mounted) return true;
    switch (r) {
      case DeviceRebindResult.ok:
        AppLog.conn('rebind device ok → 刷新账号与订阅');
        try {
          await AccountService.instance.refresh(force: true);
          final nodes =
              await SubscriptionService.instance.fetchNodes(force: true);
          await ConnectionController.instance.applySubscriptionNodes(nodes);
        } catch (e) {
          AppLog.error('refresh after rebind failed: $e');
        }
        if (!context.mounted) return true;
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(AppStrings.t('rebind_ok'))));
        if (onRetry != null) await onRetry();
        return true;
      case DeviceRebindResult.deviceLimit:
        // 名额已满：引导先删闲置设备（这里直接换成「设备管理」提示）
        await _show(context, SubscribeIssue.deviceFull, onRetry: onRetry);
        return true;
      case DeviceRebindResult.unsupported:
        AppLog.log('REBIND', '后端未提供 rebind 接口（404）→ 回退「重新登录」');
        return false;
      case DeviceRebindResult.failed:
        return false;
    }
  }

  static Future<void> _relogin(BuildContext context) async {
    try {
      await AuthService.instance.logout();
      UserService.instance.invalidateCache();
      if (!context.mounted) return;
      Navigator.of(context).popUntil((r) => r.isFirst);
      context.read<SessionState>().setLoggedIn(false);
    } catch (e) {
      debugPrint('relogin failed: $e');
    }
  }

  static String _title(SubscribeIssue issue, AccountService acc) {
    switch (issue) {
      case SubscribeIssue.deviceKicked:
        return AppStrings.t('issue_kicked_title');
      case SubscribeIssue.expired:
        return AppStrings.t('account_expired_title');
      case SubscribeIssue.noSubscription:
        return AppStrings.t('no_sub_title');
      case SubscribeIssue.subscriptionDisabled:
        return AppStrings.t('sub_disabled_title');
      case SubscribeIssue.accountDisabled:
        return AppStrings.t('account_disabled_title');
      case SubscribeIssue.deviceFull:
        // 上限 0 = 该订阅未开放设备使用（后台显式设置）：删除设备/升级名额都无效，
        // 正确出路是联系客服
        return (acc.sub?.deviceLimit ?? 0) <= 0
            ? AppStrings.t('device_zero_title')
            : AppStrings.t('device_full_title');
      case SubscribeIssue.noSubscribeUrl:
        return AppStrings.t('issue_no_url_title');
      case SubscribeIssue.authRequired:
        return AppStrings.t('issue_auth_title');
      case SubscribeIssue.network:
        return AppStrings.t('issue_network_title');
      case SubscribeIssue.badContent:
        return AppStrings.t('issue_bad_content_title');
    }
  }

  static String _body(SubscribeIssue issue, AccountService acc) {
    switch (issue) {
      case SubscribeIssue.deviceKicked:
        return AppStrings.t('issue_kicked_body');
      case SubscribeIssue.expired:
        return AppStrings.t('account_expired_block');
      case SubscribeIssue.noSubscription:
        return AppStrings.t('no_sub_block');
      case SubscribeIssue.subscriptionDisabled:
        return AppStrings.t('sub_disabled_block');
      case SubscribeIssue.accountDisabled:
        return acc.serverMessage ?? AppStrings.t('account_disabled_block');
      case SubscribeIssue.deviceFull:
        if ((acc.sub?.deviceLimit ?? 0) <= 0) {
          return AppStrings.t('device_zero_block');
        }
        return AppStrings.t('device_full_block', {
          'cur': '${acc.sub?.currentDevices ?? 0}',
          'limit': '${acc.sub?.deviceLimit ?? 0}',
        });
      case SubscribeIssue.noSubscribeUrl:
        return AppStrings.t('issue_no_url_body');
      case SubscribeIssue.authRequired:
        return AppStrings.t('issue_auth_body');
      case SubscribeIssue.network:
        return AppStrings.t('issue_network_body');
      case SubscribeIssue.badContent:
        return AppStrings.t('issue_bad_content_body');
    }
  }

  static bool _retryable(SubscribeIssue issue) => const {
        SubscribeIssue.expired,
        SubscribeIssue.noSubscription,
        SubscribeIssue.subscriptionDisabled,
        SubscribeIssue.deviceFull,
        SubscribeIssue.network,
        SubscribeIssue.badContent,
      }.contains(issue);

  static String? _primaryLabel(SubscribeIssue issue) {
    switch (issue) {
      case SubscribeIssue.deviceKicked:
        return AppStrings.t('issue_rebind');
      case SubscribeIssue.noSubscribeUrl:
      case SubscribeIssue.authRequired:
        return AppStrings.t('issue_auth_action');
      case SubscribeIssue.expired:
        return AppStrings.t('go_renew');
      case SubscribeIssue.noSubscription:
        return AppStrings.t('go_purchase');
      case SubscribeIssue.deviceFull:
        return AppStrings.t('device_manage');
      case SubscribeIssue.subscriptionDisabled:
      case SubscribeIssue.accountDisabled:
        return null; // 只能联系客服
      case SubscribeIssue.network:
      case SubscribeIssue.badContent:
        return AppStrings.t('retry_btn');
    }
  }
}
