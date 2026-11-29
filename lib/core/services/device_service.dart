import 'package:dio/dio.dart';

import '../api/api_client.dart';
import '../api/endpoints.dart';
import '../models/models.dart';

enum DeviceRebindResult {
  ok,

  deviceLimit,

  unsupported,

  failed,
}

class DeviceService {
  DeviceService._();
  static final DeviceService instance = DeviceService._();

  static const _pageSize = 100;

  Future<DeviceListResult> listWithPolicy() async {
    final all = <DeviceInfo>[];
    var allowDelete = false;
    var sawFlag = false;
    var page = 1;
    while (true) {
      // /subscriptions/devices 返回 {devices:[...], total, page, size,
      // allow_delete_device}，且 location 有真实地理位置
      final data = await ApiClient.instance.get(Endpoints.subscriptionsDevices,
          query: {'page': '$page', 'size': '$_pageSize'});
      if (!sawFlag) {
        allowDelete = parseAllowDeleteDevice(data);
        sawFlag = true;
      }
      final list = data is List ? data : (data is Map ? data['devices'] : null);
      if (list is! List) break;
      all.addAll(list
          .map((e) => DeviceInfo.fromJson(Map<String, dynamic>.from(e as Map)))
          .toList());
      final total = data is Map ? (data['total'] as num?)?.toInt() ?? 0 : 0;
      if (total <= 0 || all.length >= total) break;
      page++;
    }
    return DeviceListResult(devices: all, allowDelete: allowDelete);
  }

  Future<List<DeviceInfo>> list() async => (await listWithPolicy()).devices;

  Future<void> delete(int deviceId) async {
    await ApiClient.instance.delete('${Endpoints.devices}/$deviceId');
  }

  Future<DeviceRebindResult> rebindCurrent() async {
    try {
      await ApiClient.instance.post(Endpoints.devicesRebind);
      return DeviceRebindResult.ok;
    } on DioException catch (e) {
      final code = e.response?.statusCode;
      final msg = ApiClient.errorMsg(e);
      if (code == 403 && (msg.contains('名额') || msg.contains('上限'))) {
        return DeviceRebindResult.deviceLimit;
      }
      if (code == 404) return DeviceRebindResult.unsupported;
      return DeviceRebindResult.failed;
    } catch (_) {
      return DeviceRebindResult.failed;
    }
  }

  Future<void> updateRemark(int deviceId, String remark) async {
    await ApiClient.instance.put(
      '${Endpoints.subscriptionsDevices}/$deviceId/remark',
      data: {'remark': remark},
    );
  }
}
