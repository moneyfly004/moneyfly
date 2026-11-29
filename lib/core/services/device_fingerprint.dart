import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

class DeviceFingerprint {
  DeviceFingerprint._();

  static const _channel = MethodChannel('top.moneyfly/device_id');

  static String? _cache;

  @visibleForTesting
  static Future<String> Function()? debugRawValue;

  static Future<String> resolve() async {
    if (kIsWeb) return '';
    if (_cache != null) return _cache!;
    String raw = '';
    try {
      raw = await _rawValue();
    } catch (_) {
      raw = '';
    }
    _cache = raw.isEmpty ? '' : _digest(raw);
    return _cache!;
  }

  @visibleForTesting
  static void resetCache() => _cache = null;

  static String _digest(String raw) {
    // 加固定前缀避免与其它哈希用途混淆；截断 32 位十六进制足够唯一，
    // 且稳稳落在后端 device_hw_fp varchar(64) 内。
    final hex = sha256.convert(utf8.encode('moneyfly-hwfp:$raw')).toString();
    return hex.substring(0, 32);
  }

  static Future<String> _rawValue() async {
    if (debugRawValue != null) {
      try {
        return await debugRawValue!();
      } catch (_) {
        return '';
      }
    }
    switch (defaultTargetPlatform) {
      case TargetPlatform.windows:
        return await _windowsRaw();
      case TargetPlatform.macOS:
        return await _macosRaw();
      case TargetPlatform.android:
        return await _androidRaw();
      case TargetPlatform.iOS:
        return await _iosRaw();
      default:
        return '';
    }
  }

  // ---------- Windows ----------

  static Future<String> _windowsRaw() async {
    final guid = await _queryMachineGuid();
    if (guid.isNotEmpty) return 'win:$guid';
    try {
      final w = await DeviceInfoPlugin().windowsInfo;
      if (w.deviceId.trim().isNotEmpty) return 'win-sqm:${w.deviceId.trim()}';
    } catch (_) {}
    return '';
  }

  static Future<String> _queryMachineGuid() async {
    try {
      final r = await Process.run(
        'reg.exe',
        ['query', r'HKLM\SOFTWARE\Microsoft\Cryptography', '/v', 'MachineGuid'],
        runInShell: false,
      ).timeout(const Duration(seconds: 5));
      if (r.exitCode != 0) return '';
      final out = '${r.stdout}';
      for (final line in out.split('\n')) {
        if (!line.contains('MachineGuid')) continue;
        final parts = line.trim().split(RegExp(r'\s+'));
        if (parts.length >= 3) {
          final v = parts.last.trim();
          if (v.isNotEmpty) return v;
        }
      }
    } catch (_) {}
    return '';
  }

  // ---------- macOS ----------

  static Future<String> _macosRaw() async {
    try {
      final m = await DeviceInfoPlugin().macOsInfo;
      final g = (m.systemGUID ?? '').trim();
      if (g.isNotEmpty) return 'mac:$g';
    } catch (_) {}
    try {
      final r = await Process.run(
        'ioreg',
        ['-rd1', '-c', 'IOPlatformExpertDevice'],
        runInShell: false,
      ).timeout(const Duration(seconds: 5));
      if (r.exitCode != 0) return '';
      final m = RegExp(r'"IOPlatformUUID"\s*=\s*"([^"]+)"').firstMatch('${r.stdout}');
      final v = (m?.group(1) ?? '').trim();
      if (v.isNotEmpty) return 'mac:$v';
    } catch (_) {}
    return '';
  }

  // ---------- Android ----------

  static Future<String> _androidRaw() async {
    try {
      final v = await _channel.invokeMethod<String>('getAndroidId');
      final id = (v ?? '').trim();
      // 出厂/异常环境下 ANDROID_ID 可能是空或 "9774d56d682e549c"（旧版全 0 值）
      if (id.isNotEmpty && id != '9774d56d682e549c') return 'android:$id';
    } catch (_) {}
    return '';
  }

  // ---------- iOS ----------

  static Future<String> _iosRaw() async {
    try {
      final i = await DeviceInfoPlugin().iosInfo;
      final v = (i.identifierForVendor ?? '').trim();
      if (v.isNotEmpty) return 'ios:$v';
    } catch (_) {}
    return '';
  }
}
