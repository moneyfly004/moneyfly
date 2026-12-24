import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http_mock_adapter/http_mock_adapter.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:moneyfly/core/api/api_client.dart';
import 'package:moneyfly/core/proxy/proxy_core.dart';
import 'package:moneyfly/core/services/account_service.dart';
import 'package:moneyfly/core/services/subscription_service.dart';
import 'package:moneyfly/main.dart';
import 'package:moneyfly/pages/profile/profile_page.dart';
import 'package:moneyfly/theme/app_theme.dart';


Map<String, dynamic> _env(dynamic data) =>
    {'success': true, 'code': 0, 'message': '', 'data': data};

Dio _mockDio(void Function(DioAdapter adapter) routes) {
  final dio = Dio(BaseOptions(baseUrl: 'https://moneyfly.dpdns.org/api/v1'));
  final adapter = DioAdapter(dio: dio);
  dio.httpClientAdapter = adapter;
  routes(adapter);
  return dio;
}

Future<void> _pump(WidgetTester tester, Widget page) async {
  await tester.runAsync(() async {
    await tester.pumpWidget(page);
    await Future<void>.delayed(const Duration(milliseconds: 150));
  });
  await tester.pump();
  await tester.pump();
}

Widget _wrap(Widget child) => MaterialApp(
      theme: buildMoneyFlyTheme(),
      home: MultiProvider(
        providers: [
          ChangeNotifierProvider.value(value: SessionState()..setLoggedIn(true)),
          ChangeNotifierProvider.value(value: ConnectionController.instance),
          ChangeNotifierProvider.value(value: AccountService.instance),
        ],
        child: child,
      ),
    );

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));
  tearDown(() {
    ApiClient.debugDio = null;
    ApiClient.resetInstance();
    AccountService.instance.reset();
    SubscriptionService.instance.clearCache();
  });

  testWidgets('我的页设备数字取订阅信息（与首页同源），dashboard 旧数据不覆盖',
      (tester) async {
    ApiClient.debugDio = _mockDio((a) {
      // 首页用的订阅信息：已用 7 / 上限 8
      a.onGet('/user/subscribe', (s) => s.reply(200, _env({
            'subscribe_url': 'https://x/api/v1/client/subscribe?token=t',
            'expire_time': '2032-06-06 08:00:00',
            'device_limit': 8,
            'current_devices': 7,
            'remaining_days': 2104,
            'is_expired': false,
            'status': 'active',
          })));
      // dashboard 里还是旧的 6 / 8（模拟刷新时机不同造成的滞后）
      a.onGet('/users/dashboard-info', (s) => s.reply(200, _env({
            'username': 'tracy',
            'email': 'tracycheung0722@outlook.com',
            'balance': '0.00',
            'membership': 'VIP',
            'online_devices': 6,
            'total_devices': 8,
            'expire_time': '2032-06-06 08:00:00',
            'remaining_days': 2104,
            'has_subscription': true,
          })));
    });
    // 注意：不要在这里直接 await 网络请求 —— flutter_test 的测试体不在真实
    // 异步区，网络调用会永久挂住。页面自身在 _load 里就会强刷两个接口，
    // 由 _pump 的 runAsync 真实异步区完成。
    await _pump(tester, _wrap(const ProfilePage()));
    expect(find.text('7/8'), findsWidgets,
        reason: '我的页必须与首页显示同一组数字 7/8');
    expect(find.text('6/8'), findsNothing,
        reason: 'dashboard 的滞后数字不得展示（否则首页 7、我的 6）');
  });
}
