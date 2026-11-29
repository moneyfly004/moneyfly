library;

enum TunStartFailure {
  none,

  privilege,

  adapterBusy,

  driver,

  unknown,
}

const _fatalMarkers = <String>[
  'start tun listening error',
  'start tun interface timeout',
];

const _knownBenignMarkers = <String>[
  'auto detect interface', // auto-detect-interface 探不到出口接口（多网卡/Hyper-V/VPN）
  'default interface changed', // 网卡切换监控
  'default interface lost',
  'tun name failed', // 取设备名失败，会用回退名继续
  'unsupported tunname',
];

const _privilegeMarkers = <String>[
  'access is denied',
  'access denied',
  'permission denied',
  'operation not permitted',
  'requires elevation',
  'administrator',
  'run as root',
];

const _busyMarkers = <String>[
  'already exists',
  'already in use',
  'address already in use',
  'file exists',
  'device is in use',
  'in use',
];

const _driverMarkers = <String>[
  'wintun',
  'unable to load library',
  'load library',
  'driver',
  '.dll',
  'not found',
];

bool isFatalTunLine(String line) =>
    _fatalMarkers.any((m) => line.toLowerCase().contains(m));

TunStartFailure detectTunStartFailure(Iterable<String> lines) {
  final all = [for (final l in lines) l.toLowerCase()];
  var lastFatal = -1;
  for (var i = 0; i < all.length; i++) {
    if (_fatalMarkers.any((m) => all[i].contains(m))) lastFatal = i;
  }
  if (lastFatal < 0) return TunStartFailure.none;

  // 致命行及其之后的若干行一起看：内核有时把 OS 错误另起一行
  final window = all.sublist(lastFatal, (lastFatal + 4).clamp(0, all.length));
  bool has(List<String> markers) =>
      window.any((l) => markers.any(l.contains));

  // 顺序即优先级：权限 → 驱动 → 冲突。
  // 「Access is denied」在驱动加载被打断时也会出现，但提权是用户真能立刻做的
  // 动作，所以优先给权限提示；纯驱动失败（无权限特征）才报被拦截。
  if (has(_privilegeMarkers)) return TunStartFailure.privilege;
  if (has(_driverMarkers)) return TunStartFailure.driver;
  if (has(_busyMarkers)) return TunStartFailure.adapterBusy;
  return TunStartFailure.unknown;
}

bool looksLikeTunTrouble(Iterable<String> lines) {
  for (final l in lines) {
    final s = l.toLowerCase();
    if (!s.contains('tun')) continue;
    if (!(s.contains('error') || s.contains('failed') || s.contains('unable'))) {
      continue;
    }
    if (_knownBenignMarkers.any(s.contains)) continue; // 已核实的正常日志
    return true;
  }
  return false;
}

bool isRetryableTunFailure(TunStartFailure failure) =>
    failure != TunStartFailure.none && failure != TunStartFailure.privilege;

class TunStartException implements Exception {
  TunStartException(this.failure, this.tail);

  final TunStartFailure failure;

  final String tail;

  @override
  String toString() => 'TUN 启动失败（${failure.name}）：$tail';
}
