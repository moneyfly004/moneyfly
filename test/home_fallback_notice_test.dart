import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:moneyfly/core/api/api_client.dart';
import 'package:moneyfly/core/api/server_pool.dart';
import 'package:moneyfly/core/proxy/proxy_core.dart';
import 'package:moneyfly/core/services/account_service.dart';
import 'package:moneyfly/core/services/subscription_service.dart';
import 'package:moneyfly/core/services/update_service.dart';
import 'package:moneyfly/l10n/app_strings.dart';
import 'package:moneyfly/main.dart';
import 'package:moneyfly/pages/home/home_page.dart';
import 'package:moneyfly/theme/app_theme.dart';

Map<String, dynamic> _subInfo() => {
      'subscribe_url':
          'https://moneyfly.dpdns.org/api/v1/client/subscribe?token=t',
      'subscribe_urls': [
        'https://moneyfly.dpdns.org/api/v1/client/subscribe?token=t',
      ],
      'expire_time': '2032-06-06 08:00:00',
      'device_limit': 600,
      'current_devices': 3,
      'remaining_days': 2104,
      'is_expired': false,
      'status': 'active',
    };

const _clashYaml = '''
proxies:
  - {name: 测试节点, type: ss, server: 1.2.3.4, port: 8388, cipher: aes-128-gcm, password: pw}
''';

/// 简单假后端：订阅接口返回可用数据，其余接口返回成功空数据，避免测试里
/// 因未 mock 的接口 404 弹出「订阅更新失败」对话框挡住断言。
class _FakeBackend implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    final uri = options.uri;
    if (uri.path.contains('/client/subscribe')) {
      return ResponseBody.fromString(_clashYaml, 200,
          headers: {
            Headers.contentTypeHeader: ['text/plain'],
          });
    }
    if (uri.path.endsWith('/user/subscribe')) {
      return ResponseBody.fromString(
          jsonEncode({
            'success': true,
            'code': 0,
            'message': '',
            'data': _subInfo(),
          }),
          200,
          headers: {
            Headers.contentTypeHeader: [Headers.jsonContentType],
          });
    }
    return ResponseBody.fromString(
        jsonEncode({
          'success': true,
          'code': 0,
          'message': '',
          'data': null,
        }),
        200,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
        });
  }

  @override
  void close({bool force = false}) {}
}

Widget _wrap(Widget child) => MaterialApp(
      theme: buildMoneyFlyTheme(),
      home: MultiProvider(
        providers: [
          ChangeNotifierProvider.value(value: SessionState()..setLoggedIn(true)),
          ChangeNotifierProvider.value(value: ConnectionController.instance),
          ChangeNotifierProvider.value(value: AccountService.instance),
        ],
        // 与 MainShell 一致：首页自己的 SnackBar 只属于首页
        child: ScaffoldMessenger(child: child),
      ),
    );

Future<void> _pumpHome(WidgetTester tester) async {
  final dio = Dio(BaseOptions(baseUrl: ServerPool.instance.activeBase));
  dio.httpClientAdapter = _FakeBackend();
  ApiClient.debugDio = dio;

  await ConnectionController.instance.loadNodes(const []);
  await tester.runAsync(() async {
    await tester.pumpWidget(_wrap(const HomePage()));
    await Future<void>.delayed(const Duration(milliseconds: 200));
  });
  await tester.pump();
  await tester.pump();
}

String _fallbackMsg(int usedIndex) => AppStrings.t(
      'settings_server_line_fallback',
      {
        'pinned': AppStrings.t('server_label_number', {'n': '2'}),
        'active':
            AppStrings.t('server_label_number', {'n': '${usedIndex + 1}'}),
      },
    );

Future<void> _triggerFallback(WidgetTester tester, int usedIndex) async {
  final pool = ServerPool.instance;
  await pool.markWorking(pool.all[1], userInitiated: true);
  pool.noteEffectiveLine(
    'https://${Uri.parse(pool.all[usedIndex]).host}/api/v1/client/subscribe?token=t',
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 100));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    // 避免测试环境版本号低于强制升级阈值而弹出升级框（会挡住首页路由）。
    UpdateInfo.currentVersion = '9.9.9';
    mainTabIndex.value = 0;
    await ServerPool.instance.reset();
    ServerPool.debugResetFallbackNotice();
  });

  tearDown(() {
    ApiClient.debugDio = null;
    ApiClient.resetInstance();
    AccountService.instance.reset();
    SubscriptionService.instance.clearCache();
    ServerPool.debugResetFallbackNotice();
    mainTabIndex.value = 0;
  });

  testWidgets('自动换线提示只弹一次，之后换到别的服务器也不再弹', (tester) async {
    await _pumpHome(tester);

    await _triggerFallback(tester, 2);
    expect(find.text(_fallbackMsg(2)), findsOneWidget,
        reason: '第一次兜底应提示一次');

    // 再触发另一组域名兜底 → 不会出现第二次提示
    await _triggerFallback(tester, 3);
    expect(find.text(_fallbackMsg(3)), findsNothing,
        reason: '整个进程只提示一次，不能反复遮挡首页');
    expect(ServerPool.fallbackNotice.value, isNull);
  });

  testWidgets('不在首页时先不弹，切回首页只补弹一次', (tester) async {
    await _pumpHome(tester);

    // 首页启动时可能弹了「订阅已更新」提示；先清掉，避免排队影响断言
    ScaffoldMessenger.of(tester.element(find.byType(HomePage)))
        .clearSnackBars();
    await tester.pump(const Duration(milliseconds: 500));

    mainTabIndex.value = 1; // 模拟切到「节点列表」
    await tester.pump();

    await _triggerFallback(tester, 2);
    expect(find.text(_fallbackMsg(2)), findsNothing,
        reason: '其他 tab 不能被首页的换线提示遮挡');
    expect(ServerPool.fallbackNotice.value, isNotNull,
        reason: '待展示的一次性提示应保留到回到首页');

    mainTabIndex.value = 0;
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text(_fallbackMsg(2)), findsOneWidget);
  });
}
