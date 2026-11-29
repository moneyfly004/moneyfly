// 订阅信息解析的回归测试：**网络/网关异常绝不能被伪装成「已禁用」**。
//
// 背景（用户实测）：网站启用 Cloudflare 小黄云后，偶发 `/user/subscribe`
// 返回 HTML 拦截页 / 空响应。旧实现 `fetchInfo()` 在 `data is! Map` 时直接
// 返回一份 `isActive:false, isExpired:true` 的空订阅，于是：
//   · classify() → subscriptionDisabled
//   · 界面显示「套餐已被禁用」，且到期「未设置」、设备「0/0」、剩余「0天」
// 用户完全看不出这是网络/网关问题，只会以为号被封了。
//
// 修复后：非 JSON 对象 → 抛 ApiException（走网络错误分支，保留旧状态/提示重试），
// 绝不返回「已禁用」；空 JSON 对象 `{}` → 归为「未开通订阅」，也不误判禁用。
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:moneyfly/core/api/api_client.dart';
import 'package:moneyfly/core/models/models.dart';
import 'package:moneyfly/core/services/account_service.dart';
import 'package:moneyfly/core/services/subscription_service.dart';

/// 返回固定原始响应体的 stub adapter（不联网、不解析 JSON）。
class _RawAdapter implements HttpClientAdapter {
  _RawAdapter(this.body, {this.status = 200, this.contentType = 'text/html'});
  final String body;
  final int status;
  final String contentType;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    return ResponseBody.fromString(body, status, headers: {
      Headers.contentTypeHeader: [contentType],
    });
  }

  @override
  void close({bool force = false}) {}
}

Dio _stub(String body, {int status = 200, String contentType = 'text/html'}) =>
    Dio(BaseOptions(baseUrl: 'https://dy.moneyfly.top/api/v1'))
      ..httpClientAdapter = _RawAdapter(body, status: status, contentType: contentType);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    ApiClient.resetInstance();
  });

  tearDown(() {
    ApiClient.debugDio = null;
    ApiClient.resetInstance();
  });

  group('fetchInfo：非 JSON 响应必须抛错，不能伪造成「已禁用」', () {
    test('Cloudflare/WAF 返回 HTML 拦截页 → 抛 ApiException', () async {
      ApiClient.debugDio = _stub(
          '<!DOCTYPE html><html><body>Just a moment... 请稍候</body></html>');

      await expectLater(
        SubscriptionService.instance.fetchInfo(),
        throwsA(isA<ApiException>()),
        reason: 'HTML 拦截页是网络/网关问题，绝不能当「订阅已禁用」',
      );
    });

    test('空响应体 → 抛 ApiException', () async {
      ApiClient.debugDio = _stub('');

      await expectLater(
        SubscriptionService.instance.fetchInfo(),
        throwsA(isA<ApiException>()),
      );
    });

    test('JSON 数组（非对象）→ 抛 ApiException', () async {
      ApiClient.debugDio = _stub('[1,2,3]', contentType: 'application/json');

      await expectLater(
        SubscriptionService.instance.fetchInfo(),
        throwsA(isA<ApiException>()),
      );
    });
  });

  group('分类：空对象是「未开通」而不是「套餐已被禁用」', () {
    test('SubscriptionInfo.fromJson({}) → AccountStatus.noSubscription', () {
      final info = SubscriptionInfo.fromJson(<String, dynamic>{});
      expect(
        AccountService.classify(info),
        AccountStatus.noSubscription,
        reason: '后端查不到订阅返回 {} 时，应显示「未开通」，而不是「套餐已被禁用」',
      );
    });

    test('is_active:false 才归为 subscriptionDisabled', () {
      final info = SubscriptionInfo.fromJson(<String, dynamic>{
        'is_active': false,
        'status': 'disabled',
      });
      expect(AccountService.classify(info), AccountStatus.subscriptionDisabled);
    });
  });
}
