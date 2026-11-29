// 强制升级的回归测试。
//
// 背景：2.2.40 存在「订阅信息非 JSON 时误报套餐已被禁用」的客户端缺陷，
// 需要让低于最低支持版本的旧版本**无法跳过**升级提示。
//
// 覆盖：
//   1) belowMinSupported 的版本比较（0.0.1 < min ≤ 当前版本）；
//   2) 强制弹窗不提供「稍后」、标题带「强制」；
//   3) 普通（非强制）弹窗仍然提供「稍后」。
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:moneyfly/core/app_info.dart';
import 'package:moneyfly/core/services/update_service.dart';
import 'package:moneyfly/l10n/app_strings.dart';
import 'package:moneyfly/widgets/update_prompt.dart';
import 'package:shared_preferences/shared_preferences.dart';

UpdateInfo _info(String v) => UpdateService.trustInfoForTest(UpdateInfo(
      latestVersion: v,
      downloadUrl: 'https://example.com/$v.pkg',
      assetName: 'MoneyFly-macos-arm64-$v.dmg',
      sha256: 'a' * 64,
    ));

/// 打开升级弹窗并等待真实异步（磁盘探测）完成。
Future<void> _openDialog(
  WidgetTester tester, {
  required bool force,
}) async {
  await tester.pumpWidget(MaterialApp(
    home: Builder(
      builder: (ctx) => TextButton(
        onPressed: () =>
            UpdatePrompt.showUpdateDialog(ctx, info: _info('9.9.9'), force: force),
        child: const Text('open'),
      ),
    ),
  ));
  await tester.tap(find.text('open'));
  await tester.pump();
  for (var i = 0; i < 6; i++) {
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 30));
    });
    await tester.pump();
  }
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    UpdateService.resetForTest();
    UpdatePrompt.debugReset();
    tmp = await Directory.systemTemp.createTemp('mf_force_upgrade');
    UpdateService.debugCacheDir = () async => tmp;
  });

  tearDown(() async {
    UpdateService.currentVersionKnown = false;
    UpdateService.resetForTest();
    UpdatePrompt.debugReset();
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  group('最低支持版本判定', () {
    setUp(() => UpdateService.currentVersionKnown = true);
    tearDown(() => UpdateService.currentVersionKnown = false);

    test('低于最低支持版本 → belowMinSupported=true', () {
      UpdateInfo.currentVersion = '0.0.1';
      expect(UpdateInfo.belowMinSupported, isTrue);
    });

    test('等于最低支持版本 → false', () {
      UpdateInfo.currentVersion = AppInfo.minSupportedVersion;
      expect(UpdateInfo.belowMinSupported, isFalse);
    });

    test('高于最低支持版本 → false', () {
      UpdateInfo.currentVersion = '9.9.9';
      expect(UpdateInfo.belowMinSupported, isFalse);
    });
  });

  group('升级弹窗按钮', () {
    testWidgets('强制升级：不显示「稍后」，标题含「强制更新」', (tester) async {
      await _openDialog(tester, force: true);

      expect(find.textContaining('强制更新'), findsOneWidget,
          reason: '强制升级的标题必须明确是强制');
      expect(find.text(AppStrings.t('later')), findsNothing,
          reason: '强制升级不能给「稍后」——否则用户能绕过升级');
      expect(find.text(AppStrings.t('update_install_now')), findsOneWidget);
      expect(find.text(AppStrings.t('update_open_download_page')), findsOneWidget);
    });

    testWidgets('普通升级：仍然提供「稍后」', (tester) async {
      await _openDialog(tester, force: false);

      expect(find.text(AppStrings.t('later')), findsOneWidget,
          reason: '普通升级应保留「稍后」');
    });
  });
}
