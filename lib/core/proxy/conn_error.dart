library;

enum ConnErrorKind {
  none,

  unknown,

  noVpnPermission,

  noNotificationPermission,

  backgroundStartBlocked,

  kernelTimeout,

  kernelExited,

  androidMultiUserBlocked,
}

class TypedConnError implements Exception {
  final ConnErrorKind kind;
  final String message;
  const TypedConnError(this.kind, this.message);

  @override
  String toString() => message;
}

class ConnErrorUi {
  const ConnErrorUi({
    required this.showGrantVpn,
    required this.showGrantNotify,
    required this.showRetry,
    required this.foregroundHint,
  });

  final bool showGrantVpn;
  final bool showGrantNotify;
  final bool showRetry;
  final bool foregroundHint;
}

ConnErrorUi guideForConnError(ConnErrorKind kind) => switch (kind) {
      // 无错误态：不显示任何引导按钮
      ConnErrorKind.none => const ConnErrorUi(
          showGrantVpn: false, showGrantNotify: false, showRetry: false, foregroundHint: false),
      ConnErrorKind.noVpnPermission => const ConnErrorUi(
          showGrantVpn: true, showGrantNotify: false, showRetry: false, foregroundHint: false),
      ConnErrorKind.noNotificationPermission => const ConnErrorUi(
          showGrantVpn: false, showGrantNotify: true, showRetry: false, foregroundHint: false),
      ConnErrorKind.backgroundStartBlocked => const ConnErrorUi(
          showGrantVpn: false, showGrantNotify: false, showRetry: true, foregroundHint: true),
      // 多用户/分身拦截：授权按钮没用（不是没授权，是系统权限不可能拿到），
      // 保留「重试」—— 用户关掉分身/切回主空间后点一下就能连上。
      ConnErrorKind.androidMultiUserBlocked => const ConnErrorUi(
          showGrantVpn: false, showGrantNotify: false, showRetry: true, foregroundHint: false),
      _ => const ConnErrorUi(
          showGrantVpn: false, showGrantNotify: false, showRetry: true, foregroundHint: false),
    };
