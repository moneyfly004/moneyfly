import '../api/api_client.dart';
import '../api/endpoints.dart';
import '../models/models.dart';

class CouponService {
  CouponService._();
  static final CouponService instance = CouponService._();

  Future<Map<String, dynamic>> verify({
    required String code,
    required double amount,
    int? packageId,
  }) async {
    final data = await ApiClient.instance.post(Endpoints.couponsVerify, data: {
      'code': code.trim(),
      'amount': amount,
      'package_id': ?packageId,
    });
    return Map<String, dynamic>.from(data as Map);
  }

  Future<List<Coupon>> my() async {
    final data = await ApiClient.instance.get(Endpoints.couponsMy);
    if (data is! List) return [];
    return data.map((e) => Coupon.fromJson(Map<String, dynamic>.from(e as Map))).toList();
  }
}
