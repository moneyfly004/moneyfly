library;

import '../../l10n/app_strings.dart';
import 'conn_error.dart';

enum NativeStartFailure {
  none,

  crossUserBlocked,

  vpnNotPrepared,

  packageMissing,

  unknown,
}

const String kNativeKindCrossUser = 'cross_user';
const String kNativeKindVpnNotPrepared = 'vpn_not_prepared';
const String kNativeKindAppMissing = 'app_missing';

NativeStartFailure classifyNativeStartFailure({String? kind, String? detail}) {
  final k = (kind ?? '').trim().toLowerCase();
  final d = (detail ?? '').toLowerCase();

  // 1) 原生侧显式分类优先（新版 App / 新版扩展）
  switch (k) {
    case kNativeKindCrossUser:
      return NativeStartFailure.crossUserBlocked;
    case kNativeKindVpnNotPrepared:
      return NativeStartFailure.vpnNotPrepared;
    case kNativeKindAppMissing:
      return NativeStartFailure.packageMissing;
  }

  // 2) 回退：解析异常原文（老版本原生侧没有 kind 通道，只有一句英文）
  if (d.contains('interact_across_users')) {
    return NativeStartFailure.crossUserBlocked;
  }
  if (d.contains('missing vpn permission') ||
      d.contains('not prepared or is revoked')) {
    return NativeStartFailure.vpnNotPrepared;
  }
  if (d.contains('namenotfound')) return NativeStartFailure.packageMissing;

  // 3) 什么都没记录 → 不是启动失败（原生侧还没写、或该平台没这个通道）
  return k.isEmpty && d.trim().isEmpty
      ? NativeStartFailure.none
      : NativeStartFailure.unknown;
}

bool isRetryableNativeStartFailure(NativeStartFailure f) =>
    f != NativeStartFailure.crossUserBlocked;

ConnErrorKind? connErrorKindForNativeStartFailure(NativeStartFailure f) =>
    switch (f) {
      NativeStartFailure.crossUserBlocked => ConnErrorKind.androidMultiUserBlocked,
      NativeStartFailure.vpnNotPrepared => ConnErrorKind.noVpnPermission,
      _ => null,
    };

String? messageKeyForNativeStartFailure(NativeStartFailure f) => switch (f) {
      NativeStartFailure.crossUserBlocked => 'vpn_multiuser_blocked',
      NativeStartFailure.vpnNotPrepared => 'vpn_permission_needed',
      _ => null,
    };

String nativeStartFailureMessage(
  NativeStartFailure failure,
  String fallbackDetail,
) {
  final key = messageKeyForNativeStartFailure(failure);
  if (key != null) {
    final msg = AppStrings.t(key);
    // 详情仍带上（客服/日志用），但只在非空且不是同一句时追加
    return fallbackDetail.trim().isEmpty ? msg : '$msg\n$fallbackDetail';
  }
  final base = AppStrings.t('kernel_timeout');
  return fallbackDetail.trim().isEmpty ? base : '$base：$fallbackDetail';
}
