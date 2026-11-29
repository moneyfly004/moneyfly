library;

enum SpeedTestMode {
  kernel,

  tcp,
}

const SpeedTestMode defaultSpeedTestMode = SpeedTestMode.kernel;

String speedTestModeKey(SpeedTestMode mode) =>
    mode == SpeedTestMode.tcp ? 'tcp' : 'kernel';

SpeedTestMode parseSpeedTestMode(Object? raw) {
  final v = raw?.toString().trim().toLowerCase() ?? '';
  if (v == 'tcp' || v == 'ping') return SpeedTestMode.tcp;
  if (v == 'kernel' || v == 'connect') return SpeedTestMode.kernel;
  return defaultSpeedTestMode;
}
