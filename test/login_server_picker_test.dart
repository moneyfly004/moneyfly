import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:moneyfly/core/api/api_client.dart';
import 'package:moneyfly/core/api/server_pool.dart';
import 'package:moneyfly/l10n/app_strings.dart';
import 'package:moneyfly/pages/auth/login_page.dart';
import 'package:moneyfly/theme/app_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _DeadAdapter implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    throw DioException(
      requestOptions: options,
      type: DioExceptionType.connectionError,
      error: 'connection refused',
      message: 'connection refused',
    );
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    ServerPool.clearFallbackNotice();
    await ServerPool.instance.reset();
    ApiClient.debugDio = null;
    ApiClient.resetInstance();
  });

  tearDown(() async {
    ApiClient.debugDio = null;
    ApiClient.resetInstance();
    await ServerPool.instance.reset();
  });

  testWidgets('登录页展示「服务器N + 脱敏地址」，可切换并记住了选择',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
      theme: buildMoneyFlyTheme(),
      home: const LoginPage(),
    ));
    await tester.pumpAndSettle();

    // 登录页不应出现任何服务器明文域名。
    expect(find.textContaining('moneyfly'), findsNothing);
    expect(find.textContaining('dpdns'), findsNothing);
    expect(find.textContaining('fastora'), findsNothing);
    expect(find.textContaining('登录服务器'), findsWidgets);
    expect(find.textContaining('服务器1'), findsWidgets);
    expect(find.textContaining('***'), findsWidgets);

    await tester.tap(find.textContaining('登录服务器').first);
    await tester.pumpAndSettle();
    expect(find.text(AppStrings.t('server_picker_title')), findsOneWidget);
    expect(find.text(AppStrings.t('server_label_number', {'n': '2'})),
        findsOneWidget);

    await tester.tap(find.text(AppStrings.t('server_label_number', {'n': '2'})));
    await tester.pumpAndSettle();

    expect(ServerPool.instance.activeBase, ServerPool.domains[1]);
    expect(ServerPool.instance.userPinnedBase, ServerPool.domains[1]);
    expect(find.textContaining('服务器2'), findsWidgets);
    expect(find.textContaining('dpdns'), findsNothing);
  });

  testWidgets('服务器连不上时，登录失败会弹出服务器选择器', (tester) async {
    ApiClient.debugDio = Dio(BaseOptions(
      baseUrl: ServerPool.instance.activeBase,
      validateStatus: (_) => true,
    ))
      ..httpClientAdapter = _DeadAdapter();

    await tester.pumpWidget(MaterialApp(
      theme: buildMoneyFlyTheme(),
      home: const LoginPage(),
    ));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField).at(0), 'user');
    await tester.enterText(find.byType(TextField).at(1), 'password');
    await tester.runAsync(() async {
      await tester.tap(find.text(AppStrings.t('login_button')));
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    await tester.pumpAndSettle();

    expect(find.text(AppStrings.t('server_picker_title')), findsOneWidget);
    expect(find.textContaining('无法连接'), findsWidgets);

    await tester.tap(find.text(AppStrings.t('cancel_text')));
    await tester.pumpAndSettle();
    expect(find.text(AppStrings.t('server_picker_title')), findsNothing);
  });
}
