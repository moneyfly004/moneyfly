import '../api/api_client.dart';
import '../api/endpoints.dart';
import '../models/models.dart';

class OrderService {
  OrderService._();
  static final OrderService instance = OrderService._();

  Future<Map<String, dynamic>> previewDeviceUpgrade(
      {required int addDevices, int addDays = 0}) async {
    final data = await ApiClient.instance.post(Endpoints.ordersUpgradeDevices, data: {
      'additional_devices': addDevices,
      'additional_days': addDays,
      'preview_only': true,
    });
    return Map<String, dynamic>.from(data is Map ? data : {});
  }

  Future<Map<String, dynamic>> createDeviceUpgrade(
      {required int addDevices, int addDays = 0, String? paymentMethodKey}) async {
    final data = await ApiClient.instance.post(Endpoints.ordersUpgradeDevices, data: {
      'additional_devices': addDevices,
      'additional_days': addDays,
      'payment_method':
          (paymentMethodKey != null && paymentMethodKey.trim().isNotEmpty) ? paymentMethodKey.trim() : null,
    });
    return Map<String, dynamic>.from(data is Map ? data : {});
  }

  Future<Map<String, dynamic>> create({
    required int packageId,
    String? paymentMethodKey,
    String? couponCode,
  }) async {
    final data = await ApiClient.instance.post(Endpoints.orders, data: {
      'package_id': packageId,
      'coupon_code': (couponCode != null && couponCode.trim().isNotEmpty) ? couponCode.trim() : null,
      'payment_method':
          (paymentMethodKey != null && paymentMethodKey.trim().isNotEmpty) ? paymentMethodKey.trim() : null,
    });
    return Map<String, dynamic>.from(data as Map);
  }

  Future<PaymentResult> pay({required int orderId, required int paymentMethodId}) async {
    final data = await ApiClient.instance.post(Endpoints.payment, data: {
      'order_id': orderId,
      'payment_method_id': paymentMethodId,
    });
    return PaymentResult.fromJson(Map<String, dynamic>.from(data as Map));
  }

  Future<OrderStatus> status(String orderNo) async {
    final data = await ApiClient.instance.get('${Endpoints.orders}/$orderNo/status');
    return OrderStatus.fromJson(Map<String, dynamic>.from(data as Map));
  }

  Future<void> cancel(String orderNo) async {
    await ApiClient.instance.post('${Endpoints.orders}/$orderNo/cancel');
  }

  Future<List<OrderItem>> list({int page = 1, int size = 50, String? status}) async {
    final data = await ApiClient.instance.get(Endpoints.orders, query: {
      'page': page,
      'size': size,
      'status': ?status,
    });
    // 实测：/orders 返回分页对象 {orders:[...], page, pages, size, total}，兼容裸数组
    final list = data is List ? data : (data is Map ? data['orders'] : null);
    if (list is! List) return [];
    return list.map((e) => OrderItem.fromJson(Map<String, dynamic>.from(e as Map))).toList();
  }
}
