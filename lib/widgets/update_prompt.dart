import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../core/app_info.dart';
import '../core/proxy/proxy_core.dart';
import '../core/proxy/system_proxy.dart';
import '../core/services/app_log.dart';
import '../core/services/settings_store.dart';
import '../core/services/update_service.dart';
import '../l10n/app_strings.dart';
import '../theme/app_theme.dart';

abstract final class UpdatePrompt {
  UpdatePrompt._();

  static bool _busy = false;

  static final Set<String> _promptedThisRun = {};

  @visibleForTesting
  static Duration debugWaitInstallerLimit = const Duration(minutes: 3);

  static const Duration kManualCheckTimeout = Duration(seconds: 20);

  @visibleForTesting
  static void Function(int code)? debugExitOverride;

  @visibleForTesting
  static Future<void> Function(String url)? debugOpenUrlOverride;

  @visibleForTesting
  static bool get debugBusy => _busy;

  @visibleForTesting
  static void debugReset() {
    _busy = false;
    _promptedThisRun.clear();
    debugWaitInstallerLimit = const Duration(minutes: 3);
    debugExitOverride = null;
    debugOpenUrlOverride = null;
  }

  static Future<String> _dismissed() async {
    final s = await SettingsStore.instance.load();
    return s['dismissedUpdateVersion']?.toString() ?? '';
  }

  static Future<void> maybePromptOnLaunch(BuildContext context) async {
    // 低于最低支持版本 → 交给 maybeForceUpgrade（不可跳过），这里不再弹可关闭的提示
    if (UpdateInfo.belowMinSupported) return;
    final info = UpdateService.lastInfo;
    final version = info?.latestVersion ?? '';
    if (!UpdateService.hasUpdate.value || version.isEmpty) return;
    if (_busy || _promptedThisRun.contains(version)) return;
    if (await _dismissed() == version) return; // 用户点过「稍后」
    _promptedThisRun.add(version);
    if (!context.mounted) return;
    await showUpdateDialog(context, info: info);
  }

  static Future<void> maybeForceUpgrade(BuildContext context) async {
    // 先确保拿到服务端下发的最低版本（会话内只拉一次；失败则退化为本地阈值）
    await UpdateService.instance.fetchServerMinVersion();
    if (!UpdateInfo.belowMinSupported) return;
    if (_busy) return;

    var info = UpdateService.lastInfo;
    if (info == null || info.latestVersion.isEmpty) {
      try {
        info = await UpdateService.instance.check();
      } catch (_) {}
    }
    if (!context.mounted) return;

    if (info == null || info.latestVersion.isEmpty) {
      // 连最新版本都拿不到：仍然拦住旧版本，只给「打开下载页」+「重试」。
      await showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => AlertDialog(
          backgroundColor: MFColors.card2,
          title: Text(
            AppStrings.t('new_version_forced'),
            style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
          ),
          content: Text(
            AppStrings.t('update_forced_offline', {
              'cur': UpdateInfo.currentVersion,
              'min': AppInfo.minSupportedVersion,
            }),
            style: TextStyle(fontSize: 13, color: MFColors.txt2, height: 1.6),
          ),
          actions: [
            TextButton(
              onPressed: () {
                Navigator.pop(ctx);
                openDownloadPage(downloadPageUrl);
              },
              child: Text(AppStrings.t('update_open_download_page')),
            ),
            TextButton(
              onPressed: () {
                Navigator.pop(ctx);
                if (context.mounted) unawaited(maybeForceUpgrade(context));
              },
              child: Text(AppStrings.t('retry')),
            ),
          ],
        ),
      );
      return;
    }
    _promptedThisRun.add(info.latestVersion);
    await showUpdateDialog(context, info: info, force: true);
  }

  static Future<void> maybeAutoInstallPending(BuildContext context) async {
    if (!Platform.isWindows) return;
    if (!UpdateService.canInstallInApp) return;
    if (!UpdateService.runningFromInstalledLayout) return;

    final pending = await UpdateService.instance.pendingNewerInstaller();
    if (pending == null) return;
    if (_busy) return;

    final tried =
        (await SettingsStore.instance.load())['autoInstallTriedVersion']
            ?.toString() ??
        '';
    if (tried == pending.version) {
      AppLog.log('UPDATE', '已自动安装过 ${pending.version} 但仍未生效 → 不再自动重试，改走手动更新');
      return;
    }
    // 先记账再动手：即使进程在安装过程中被结束，也不会陷入「启动→安装→失败」循环
    await SettingsStore.instance.update(
      (s) => s['autoInstallTriedVersion'] = pending.version,
    );
    if (!context.mounted) return;

    _busy = true;
    AppLog.log('UPDATE', '启动时发现已下载的 ${pending.version}，开始静默安装');
    unawaited(
      showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (_) => AlertDialog(
          backgroundColor: MFColors.card,
          title: Text(
            AppStrings.t('update_installing_title'),
            style: const TextStyle(fontSize: 15),
          ),
          content: Text(
            AppStrings.t('update_installing_body', {'v': pending.version}),
            style: TextStyle(fontSize: 13, color: MFColors.txt2),
          ),
        ),
      ),
    );

    // 与手动安装同一条路径：先断开内核 + 还原系统代理，避免文件占用与
    // 「代理指向死端口导致整机断网」的残留
    try {
      await ConnectionController.instance.disconnect();
    } catch (e) {
      AppLog.error('disconnect before auto install failed: $e');
    }
    try {
      await SystemProxyManager.restore();
    } catch (_) {}

    final ok = await UpdateService.instance.installWindowsSilently(
      pending.path,
    );
    if (!ok) {
      _busy = false;
      if (context.mounted) Navigator.of(context, rootNavigator: true).pop();
      AppLog.error('静默安装启动失败，回退到手动更新弹窗');
      return; // 常规弹窗/设置页仍可手动更新
    }
    // 安装器接手后本进程必须退出（否则文件被占用装不进去）
    (debugExitOverride ?? exit)(0);
  }

  static Future<void> checkManually(BuildContext context) async {
    if (_busy || !context.mounted) return;
    _busy = true;
    final loading = _showLoadingDialog(
      context,
      AppStrings.t('update_checking'),
    );
    UpdateInfo? info;
    var failed = false;
    try {
      info = await UpdateService.instance.check().timeout(kManualCheckTimeout);
    } on TimeoutException {
      failed = true;
    } catch (e) {
      failed = true;
      AppLog.error('check update failed: $e');
    } finally {
      loading.close();
      _busy = false;
    }
    if (!context.mounted) return;
    // 失败 = 抛异常/超时 **或** UpdateService 明确回报「没拿到结果」
    final checkFailed = failed || UpdateService.instance.lastCheckFailed;
    if (info == null || !info.isNewer) {
      await _alert(
        context,
        checkFailed
            ? (UpdateService.instance.lastFailure ??
                  AppStrings.t('update_check_failed'))
            : AppStrings.t('update_up_to_date', {
                'v': UpdateInfo.currentVersion,
              }),
      );
      return;
    }
    _promptedThisRun.add(info.latestVersion);
    await showUpdateDialog(context, info: info, force: true);
  }

  static Future<void> showUpdateDialog(
    BuildContext context, {
    required UpdateInfo? info,
    bool force = false,
  }) async {
    final version = info?.latestVersion ?? '';
    if (version.isEmpty || !context.mounted) return;
    if (_busy) return;
    _busy = true;
    try {
      // 后台可能已经下好了 → 文案要如实区分「已就绪」与「正在后台下载」
      final downloaded =
          await UpdateService.instance.downloadedInstaller(info) != null;
      if (!context.mounted) return;
      final ok = await showDialog<bool>(
        context: context,
        barrierDismissible: !force,
        builder: (ctx) => AlertDialog(
          backgroundColor: MFColors.card2,
          title: Text(
            '${AppStrings.t(force ? 'new_version_forced' : 'new_version')} v$version',
            style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                downloaded
                    ? AppStrings.t('update_ready_body')
                    : (UpdateService.canInstallInApp
                          ? AppStrings.t('update_downloading_body')
                          : AppStrings.t('update_manual_body', {'v': version})),
                style: TextStyle(
                  fontSize: 13,
                  color: MFColors.txt2,
                  height: 1.6,
                ),
              ),
              if (info!.sizeText != null && info.sizeText!.isNotEmpty) ...[
                const SizedBox(height: 6),
                Text(
                  AppStrings.t('update_body', {
                    'cur': 'v${UpdateInfo.currentVersion}',
                    'latest': 'v$version',
                    'size': ' · ${info.sizeText}',
                  }),
                  style: TextStyle(
                    fontSize: 12,
                    color: MFColors.txt3,
                    height: 1.6,
                  ),
                ),
              ],
            ],
          ),
          actions: [
            // 手动兜底常驻：自动更新这条路无论因为什么走不通（网络、权限、
            // 被安全软件拦、安装包损坏），用户手上都得有一个能真正完成的入口
            TextButton(
              onPressed: () {
                Navigator.pop(ctx, false);
                openDownloadPage(downloadPageUrl);
              },
              child: Text(AppStrings.t('update_open_download_page')),
            ),
            // 强制升级时**不提供「稍后」**：旧版本有已知缺陷或后端已不兼容，
            // 允许关闭只会让用户继续踩坑（例如 2.2.40 的「套餐已被禁用」误报）。
            if (!force)
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: Text(AppStrings.t('later')),
              ),
            TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(
                AppStrings.t('update_install_now'),
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
            ),
          ],
        ),
      );
      if (ok == true && context.mounted) {
        await installNow(context, info: info);
      } else if (ok == false) {
        // 记住「稍后」：同一个版本不再反复弹
        await SettingsStore.instance.update(
          (s) => s['dismissedUpdateVersion'] = version,
        );
      }
    } finally {
      _busy = false;
    }
  }

  static Future<void> installNow(
    BuildContext context, {
    required UpdateInfo? info,
  }) async {
    var path = await UpdateService.instance.downloadedInstaller(info);
    var cancelled = false;
    if (path == null && context.mounted) {
      final r = await _downloadWithProgress(context, info);
      path = r.path;
      cancelled = r.cancelled;
    }
    if (cancelled) {
      // 用户主动取消：不再等待下载（下载本身在后台继续，见弹窗里的说明），
      // 也**不能**当成「下载失败」去弹「是否打开下载页」——那是在反着用户的意思。
      return;
    }
    if (path == null) {
      if (!context.mounted) return;
      // 连下载地址都没有（发布方还没传产物）：这条要单独说清楚，别甩「下载失败」
      final hasUrl = (info?.downloadUrl ?? '').isNotEmpty;
      if (!hasUrl) {
        await _alert(context, AppStrings.t('no_download_url'));
        return;
      }
      await _fallback(
        context,
        info: info,
        reason:
            UpdateService.instance.lastFailure ??
            AppStrings.t('update_download_failed'),
      );
      return;
    }
    if (!context.mounted) return;
    if (!UpdateService.canInstallInApp) {
      await openDownloadPage(downloadPageUrl);
      return;
    }

    // 安装前最后一道完整性校验：**缓存命中的包也要过**。
    // 旧实现只判「文件存在且非空」，一个下载到一半的残包会被当成「已就绪」，
    // 每次点更新都拿它去装 —— macOS 上就是挂载失败（用户看到「磁盘损坏」）。
    if (!await UpdateService.instance.verifyInstaller(path, info)) {
      if (!context.mounted) return;
      await _fallback(
        context,
        info: info,
        reason:
            UpdateService.instance.lastFailure ??
            AppStrings.t('update_pkg_corrupt'),
      );
      return;
    }
    if (!context.mounted) return;

    // 装之前先断开：停内核 + 还原系统代理。
    // 否则安装器替换文件时可能被占用，且系统代理会残留指向死端口（整机断网）。
    try {
      await ConnectionController.instance.disconnect();
    } catch (e) {
      AppLog.error('disconnect before install failed: $e');
    }
    try {
      await SystemProxyManager.restore();
    } catch (_) {}

    // macOS：直接就地安装（挂载 DMG → 复制出 .app（不带隔离属性）→ 替换 → 起新版本）
    if (Platform.isMacOS) {
      final r = await UpdateService.instance.installMacDmg(path, info);
      if (!context.mounted) return;
      switch (r) {
        case MacInstallResult.installed:
          await _alert(
            context,
            AppStrings.t('update_installed_restart', {
              'v': info?.latestVersion ?? '',
            }),
          );
          (debugExitOverride ?? exit)(0);
          return;
        case MacInstallResult.openedExternally:
          // 开发模式运行（不是 .app）或权限不足：安装包已打开，交给用户手动拖
          await _alert(context, AppStrings.t('update_manual_open_hint'));
          (debugExitOverride ?? exit)(0);
          return;
        case MacInstallResult.damaged:
          await _fallback(
            context,
            info: info,
            reason:
                UpdateService.instance.lastFailure ??
                AppStrings.t('update_pkg_corrupt'),
          );
          return;
        case MacInstallResult.failed:
          await _fallback(
            context,
            info: info,
            reason: AppStrings.t('update_install_failed'),
          );
          return;
      }
    }

    final launched = await UpdateService.instance.launchInstaller(path, info);
    if (!context.mounted) return;
    if (!launched) {
      await _fallback(
        context,
        info: info,
        reason: AppStrings.t('update_install_launch_failed'),
      );
      return;
    }
    if (Platform.isAndroid) {
      // 系统包安装器接管，本进程继续运行即可（用户装完自行返回）
      return;
    }
    await _alert(context, AppStrings.t('update_installing_exit'));
    // 让安装器独占文件（Windows Inno）
    (debugExitOverride ?? exit)(0);
  }

  static String get downloadPageUrl =>
      'https://github.com/${UpdateService.githubRepo}/releases/latest';

  static Future<void> _fallback(
    BuildContext context, {
    required UpdateInfo? info,
    required String reason,
  }) async {
    if (!context.mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: MFColors.card2,
        title: Text(
          AppStrings.t('update_fallback_title'),
          style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              reason,
              style: TextStyle(fontSize: 13, color: MFColors.txt2, height: 1.6),
            ),
            const SizedBox(height: 10),
            Text(
              AppStrings.t('update_fallback_body'),
              style: TextStyle(fontSize: 12, color: MFColors.txt3, height: 1.6),
            ),
          ],
        ),
        actions: [
          if (Platform.isMacOS)
            TextButton(
              onPressed: () {
                Navigator.pop(ctx);
                _showMacManualHelp(context);
              },
              child: Text(AppStrings.t('update_manual_help')),
            ),
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(AppStrings.t('cancel')),
          ),
          TextButton(
            onPressed: () {
              Navigator.pop(ctx);
              openDownloadPage(downloadPageUrl);
            },
            child: Text(
              AppStrings.t('update_open_download_page'),
              style: const TextStyle(fontWeight: FontWeight.w600),
            ),
          ),
        ],
      ),
    );
  }

  static Future<void> _showMacManualHelp(BuildContext context) async {
    if (!context.mounted) return;
    const cmd = 'xattr -dr com.apple.quarantine /Applications/MoneyFly.app';
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: MFColors.card2,
        title: Text(
          AppStrings.t('update_manual_help'),
          style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
        ),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                AppStrings.t('update_manual_steps'),
                style: TextStyle(
                  fontSize: 12.5,
                  color: MFColors.txt2,
                  height: 1.7,
                ),
              ),
              const SizedBox(height: 12),
              Text(
                AppStrings.t('update_manual_damaged_hint'),
                style: TextStyle(
                  fontSize: 12,
                  color: MFColors.txt3,
                  height: 1.6,
                ),
              ),
              const SizedBox(height: 8),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: MFColors.card,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: MFColors.line),
                ),
                child: SelectableText(
                  cmd,
                  style: TextStyle(
                    fontSize: 11.5,
                    color: MFColors.txt,
                    fontFamily: kNumFont,
                  ),
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () {
              Clipboard.setData(const ClipboardData(text: cmd));
              Navigator.pop(ctx);
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(content: Text(AppStrings.t('update_manual_copied'))),
              );
            },
            child: Text(AppStrings.t('update_manual_copy_cmd')),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(AppStrings.t('confirm')),
          ),
        ],
      ),
    );
  }

  static Future<({String? path, bool cancelled})> _downloadWithProgress(
    BuildContext context,
    UpdateInfo? info,
  ) async {
    if (info?.downloadUrl == null || info!.downloadUrl!.isEmpty) {
      return (path: null, cancelled: false);
    }
    if (!context.mounted) return (path: null, cancelled: false);
    final progress = ValueNotifier<double?>(0);
    // 进度以全局 notifier 为准：后台预下载与用户点击可能共用同一份下载，
    // 谁在真正下载都会更新它。
    //
    // alive 闸门：取消/超时后我们会 dispose 上面这个 notifier，而底层下载
    // **还在继续**并不断回调 onProgress —— 直接写已 dispose 的 notifier 会在
    // debug 下抛「used after being disposed」。取消让它成为常见路径。
    var alive = true;
    void onTick() {
      if (alive) progress.value = UpdateService.downloadProgress.value;
    }

    UpdateService.downloadProgress.addListener(onTick);
    var cancelled = false;
    final cancelSignal = Completer<void>();
    final dialog = _showProgressDialog(
      context,
      progress,
      onCancel: () {
        if (cancelled) return;
        cancelled = true;
        if (!cancelSignal.isCompleted) cancelSignal.complete();
      },
    );
    final download = UpdateService.instance.downloadInstaller(
      info: info,
      onProgress: (p) {
        if (alive) progress.value = p;
      },
    );
    String? path;
    try {
      // 下载与「取消」赛跑：取消后不再卡在等待上（Future.any 会吞掉落败分支
      // 之后才到达的错误，不会产生 unhandled async error）
      path = await Future.any<String?>([
        download.timeout(debugWaitInstallerLimit),
        cancelSignal.future.then((_) => null),
      ]);
    } catch (e) {
      AppLog.error('download installer failed: $e');
    } finally {
      alive = false;
      UpdateService.downloadProgress.removeListener(onTick);
      progress.dispose();
      dialog.close();
    }
    return (path: path, cancelled: cancelled && path == null);
  }

  static Future<void> openDownloadPage(String url) async {
    if (url.isEmpty) return;
    final override = debugOpenUrlOverride;
    if (override != null) return override(url);
    final target = UpdateService.mirroredUrl(url);
    try {
      await launchUrl(Uri.parse(target), mode: LaunchMode.externalApplication);
    } catch (e) {
      AppLog.error('open download page failed: $e');
    }
  }

  // ==================== 小工具（弹窗句柄，保证一定能关掉）====================

  static _DialogHandle _showLoadingDialog(BuildContext context, String text) {
    final nav = Navigator.of(context, rootNavigator: true);
    var closed = false;
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      useRootNavigator: true,
      builder: (_) => PopScope(
        canPop: false,
        child: AlertDialog(
          backgroundColor: MFColors.card2,
          content: Row(
            children: [
              const SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(strokeWidth: 2.2),
              ),
              const SizedBox(width: 14),
              Expanded(child: Text(text, style: const TextStyle(fontSize: 13))),
            ],
          ),
        ),
      ),
    );
    return _DialogHandle(() {
      if (closed) return;
      closed = true;
      // 用弹窗自己的 navigator 关闭，且只关一次（历史上踩过「pop 错 navigator
      // 导致弹窗关不掉、用户只能重启」的坑）
      if (nav.canPop()) nav.pop();
    });
  }

  static _DialogHandle _showProgressDialog(
    BuildContext context,
    ValueListenable<double?> progress, {
    VoidCallback? onCancel,
  }) {
    final nav = Navigator.of(context, rootNavigator: true);
    var closed = false;
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      useRootNavigator: true,
      builder: (_) => PopScope(
        canPop: false,
        child: AlertDialog(
          backgroundColor: MFColors.card2,
          title: Text(
            AppStrings.t('update_downloading_pkg'),
            style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
          ),
          content: ValueListenableBuilder<double?>(
            valueListenable: progress,
            builder: (_, v, _) => Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                LinearProgressIndicator(value: v?.clamp(0, 1)),
                const SizedBox(height: 10),
                Text(
                  v == null
                      ? ''
                      : '${(v * 100).clamp(0, 100).toStringAsFixed(0)}%',
                  style: TextStyle(fontSize: 12, color: MFColors.txt3),
                ),
                const SizedBox(height: 8),
                // 取消的真实语义写清楚：不再等待、不会安装；底层下载（与后台
                // 预下载共享）无法从 UI 侧 abort，所以如实说明而不是假装停掉
                Text(
                  AppStrings.t('update_cancel_hint'),
                  style: TextStyle(
                    fontSize: 11,
                    color: MFColors.txt3,
                    height: 1.5,
                  ),
                ),
              ],
            ),
          ),
          actions: [
            if (onCancel != null)
              TextButton(
                onPressed: onCancel,
                child: Text(AppStrings.t('cancel')),
              ),
          ],
        ),
      ),
    );
    return _DialogHandle(() {
      if (closed) return;
      closed = true;
      if (nav.canPop()) nav.pop();
    });
  }

  static Future<void> _alert(BuildContext context, String text) async {
    if (!context.mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: MFColors.card2,
        content: Text(text, style: const TextStyle(fontSize: 13, height: 1.6)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(AppStrings.t('confirm')),
          ),
        ],
      ),
    );
  }
}

class _DialogHandle {
  _DialogHandle(this.close);
  final VoidCallback close;
}
