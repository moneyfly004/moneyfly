import 'dart:io';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../proxy/proxy_core.dart';
import 'app_log.dart';
import 'settings_store.dart';

enum KernelVariant { standard, compatible }

extension KernelVariantX on KernelVariant {
  String get key => this == KernelVariant.compatible ? 'compatible' : 'standard';

  String get label => this == KernelVariant.compatible ? '兼容版' : '标准版';
}

class KernelManager {
  KernelManager._();
  static final KernelManager instance = KernelManager._();

  static String get _exeName =>
      Platform.isWindows ? 'mihomo.exe' : 'mihomo';

  static Future<Directory?> userKernelDir() async {
    try {
      final base = await getApplicationSupportDirectory();
      final dir = Directory('${base.path}/kernel');
      if (!await dir.exists()) await dir.create(recursive: true);
      return dir;
    } catch (_) {
      return null;
    }
  }

  static Future<String?> userActivePath() async {
    try {
      final dir = await userKernelDir();
      if (dir == null) return null;
      final f = File('${dir.path}/$_exeName');
      return await f.exists() ? f.path : null;
    } catch (_) {
      return null;
    }
  }

  static Future<bool> hasUserKernel() async =>
      (await userActivePath()) != null;

  static Future<String?> resolveKernelPath() async {
    final override = Platform.environment['MONEYFLY_MIHOMO'];
    if (override != null && override.isNotEmpty && File(override).existsSync()) {
      return override;
    }
    final user = await userActivePath();
    if (user != null) return user;
    final exe = Platform.resolvedExecutable;
    final candidates = <String>[
      if (Platform.isMacOS) '${Directory(exe).parent.path}/$_exeName',
      '${Directory(exe).parent.path}/$_exeName',
    ];
    for (final c in candidates) {
      if (File(c).existsSync()) return c;
    }
    return null;
  }

  static Future<bool> restoreBuiltin() async {
    try {
      final dir = await userKernelDir();
      if (dir == null) return false;
      for (final name in [_exeName, '.$_exeName.bak']) {
        try {
          final f = File('${dir.path}/$name');
          if (await f.exists()) await f.delete();
        } catch (_) {}
      }
      // 复查主副本确实已删除：Windows 上「运行中的 exe」删除会因文件锁失败,
      // 上面静默吞掉 —— 若不复查会出现「提示已恢复内置、实际用户副本还在」
      // 的假成功（下次连接仍用旧副本）。
      return !await File('${dir.path}/$_exeName').exists();
    } catch (_) {
      return false;
    }
  }

  static Future<KernelVariant> builtinVariantForPlatform() async {
    if (Platform.isMacOS && (await KernelManager.instance._macArch()) != 'arm64') {
      return KernelVariant.compatible;
    }
    if (Platform.isWindows) {
      final arch = Platform.environment['PROCESSOR_ARCHITECTURE'] ?? 'AMD64';
      if (!arch.toUpperCase().contains('ARM64')) return KernelVariant.compatible;
    }
    return KernelVariant.standard;
  }

  static bool get isDesktop => !Platform.isAndroid && !Platform.isIOS;

  static String norm(String? v) {
    if (v == null) return '';
    var s = v.trim();
    if (s.startsWith('v')) s = s.substring(1);
    final m = RegExp(r'(\d+)\.(\d+)\.(\d+)').firstMatch(s);
    if (m == null) return s;
    return '${m.group(1)}.${m.group(2)}.${m.group(3)}';
  }

  static int compare(String a, String b) {
    final pa = norm(a).split('.').map((s) => int.tryParse(s) ?? 0).toList();
    final pb = norm(b).split('.').map((s) => int.tryParse(s) ?? 0).toList();
    for (var i = 0; i < 3; i++) {
      final x = i < pa.length ? pa[i] : 0;
      final y = i < pb.length ? pb[i] : 0;
      if (x != y) return x - y;
    }
    return 0;
  }

  KernelVariant _variant = KernelVariant.compatible;
  bool _variantLoaded = false;

  Future<KernelVariant> currentVariant() async {
    if (!_variantLoaded) {
      try {
        final s = await SettingsStore.instance.load();
        final k = s['kernelVariant']?.toString();
        _variant = k == 'standard' ? KernelVariant.standard : KernelVariant.compatible;
      } catch (_) {}
      _variantLoaded = true;
    }
    return _variant;
  }

  Future<void> setVariant(KernelVariant v) async {
    _variant = v;
    try {
      await SettingsStore.instance.update((s) => s['kernelVariant'] = v.key);
    } catch (_) {}
  }

  static Future<bool> get supportsVariant async {
    if (!isDesktop) return false;
    if (Platform.isMacOS) {
      final arch = await KernelManager.instance._macArch();
      return arch != 'arm64';
    }
    if (Platform.isWindows) {
      final arch = Platform.environment['PROCESSOR_ARCHITECTURE'] ?? 'AMD64';
      return !arch.toUpperCase().contains('ARM64');
    }
    return false;
  }

  Future<String?> detectCurrent() async {
    try {
      if (Platform.isAndroid) {
        const ch = MethodChannel('top.moneyfly/vpn_core');
        final v = await ch.invokeMethod<String>('kernelVersion');
        return norm(v);
      }
      final bin = await resolveKernelPath();
      if (bin == null) return null;
      final r = await Process.run(bin, ['-v'],
          environment: {'PATH': Platform.environment['PATH'] ?? ''});
      if (r.exitCode != 0) return null;
      final first = (r.stdout as String).split('\n').firstWhere(
          (l) => l.contains('Mihomo') || l.contains('mihomo'),
          orElse: () => '');
      final m = RegExp(r'v?(\d+\.\d+\.\d+)').firstMatch(first);
      return m?.group(1) ?? norm(first);
    } catch (e) {
      AppLog.error('detectCurrent failed: $e');
      return null;
    }
  }

  Future<String?> fetchLatest() async {
    try {
      final dio = await _dio(receiveTimeout: const Duration(seconds: 8));
      final r = await dio.get('https://api.github.com/repos/MetaCubeX/mihomo/releases/latest');
      if (r.statusCode == 200 && r.data is Map) {
        final tag = (r.data as Map)['tag_name']?.toString();
        return tag == null ? null : norm(tag);
      }
      return null;
    } catch (e) {
      AppLog.error('fetchLatest failed: $e');
      return null;
    }
  }

  Future<Dio> _dio({required Duration receiveTimeout}) async {
    final dio = Dio(BaseOptions(
      connectTimeout: const Duration(seconds: 15),
      receiveTimeout: receiveTimeout,
    ));
    if (ConnectionController.instance.status == ConnStatus.connected) {
      var port = 2080;
      try {
        final s = await SettingsStore.instance.load();
        port = (s['localPort'] as num?)?.toInt() ?? 2080;
      } catch (_) {}
      dio.httpClientAdapter = IOHttpClientAdapter(
        createHttpClient: () {
          final c = HttpClient();
          c.connectionTimeout = const Duration(seconds: 15);
          c.findProxy = (_) => 'PROXY 127.0.0.1:$port';
          return c;
        },
      );
    }
    return dio;
  }

  Future<String> updateTo(String version,
      {KernelVariant? variant, void Function(double progress)? onProgress}) async {
    final dl =
        await downloadToCache(version, variant: variant, onProgress: onProgress);
    if (dl.isNotEmpty) return dl;
    return activateCached(version, variant: variant);
  }

  File _cacheFileOf(Directory dir, KernelVariant v, String version) =>
      File('${dir.path}/cache/${v.key}_$version$_exeName');

  Future<String> downloadToCache(String version,
      {KernelVariant? variant, void Function(double progress)? onProgress}) async {
    if (!isDesktop) return 'not supported on this platform';
    final v = variant ?? await currentVariant();
    final asset = await _assetName(version, v);
    if (asset == null) return 'unsupported platform/arch';
    final dir = await userKernelDir();
    if (dir == null) return 'no writable kernel dir';
    final cacheFile = _cacheFileOf(dir, v, version);

    // 缓存命中 → 无需下载（切换回该 (变体,版本) 秒切）
    if (await cacheFile.exists() && await cacheFile.length() > 0) return '';

    final tmp = Directory.systemTemp.createTempSync('mf_kernel_update');
    try {
      final url =
          'https://github.com/MetaCubeX/mihomo/releases/download/v$version/$asset';
      final dio = await _dio(receiveTimeout: const Duration(minutes: 5));
      final archive = '${tmp.path}/$asset';
      await dio.download(url, archive, onReceiveProgress: (a, b) {
        if (b > 0) onProgress?.call(a / b);
      });

      final exePath = await _extract(archive, tmp.path);
      if (exePath == null) return 'extract failed: $asset';
      if (!Platform.isWindows) {
        await Process.run('chmod', ['+x', exePath]);
      }
      // 新内核自检
      final check = await Process.run(exePath, ['-v'],
          environment: {'PATH': Platform.environment['PATH'] ?? ''});
      if (check.exitCode != 0) return 'downloaded kernel failed self-check';

      // 写缓存（保留，切换回该 (变体,版本) 不再下载）
      try {
        await Directory('${dir.path}/cache').create(recursive: true);
        File(exePath).copySync(cacheFile.path);
        if (!Platform.isWindows) {
          await Process.run('chmod', ['+x', cacheFile.path]);
        }
      } catch (e) {
        return 'cache write failed: $e';
      }
      return '';
    } on DioException catch (e) {
      return 'download failed: ${e.message ?? e.type.name}';
    } catch (e) {
      return 'download failed: $e';
    } finally {
      try {
        tmp.deleteSync(recursive: true);
      } catch (_) {}
    }
  }

  Future<String> activateCached(String version, {KernelVariant? variant}) async {
    if (!isDesktop) return 'not supported on this platform';
    final st = ConnectionController.instance.status;
    if (st != ConnStatus.disconnected && st != ConnStatus.error) {
      return 'kernel_running';
    }
    final v = variant ?? await currentVariant();
    final dir = await userKernelDir();
    if (dir == null) return 'no writable kernel dir';
    final cacheFile = _cacheFileOf(dir, v, version);
    if (!await cacheFile.exists() || await cacheFile.length() == 0) {
      return 'no cached kernel for ${v.key} v$version';
    }
    return _activate(dir, cacheFile);
  }

  Future<String> _activate(Directory dir, File cacheFile) async {
    final active = File('${dir.path}/$_exeName');
    final bak = File('${dir.path}/.$_exeName.bak');
    try {
      if (await active.exists()) {
        if (await bak.exists()) await bak.delete();
        await active.rename(bak.path);
      }
      await cacheFile.copy(active.path);
      if (!Platform.isWindows) {
        await Process.run('chmod', ['+x', active.path]);
      }
    } catch (e) {
      // 回滚
      try {
        if (!await active.exists() && await bak.exists()) {
          await bak.rename(active.path);
        }
      } catch (_) {}
      return 'activate failed: $e';
    }
    // 自检
    final verify = await Process.run(active.path, ['-v'],
        environment: {'PATH': Platform.environment['PATH'] ?? ''});
    if (verify.exitCode != 0) {
      try {
        if (await active.exists()) await active.delete();
        if (await bak.exists()) await bak.rename(active.path);
      } catch (_) {}
      return 'kernel failed self-check, rolled back';
    }
    try {
      if (await bak.exists()) await bak.delete();
    } catch (_) {}
    return '';
  }

  Future<String?> _assetName(String version, KernelVariant variant) async {
    if (Platform.isMacOS) {
      final arch = await _macArch();
      if (arch == 'arm64') return 'mihomo-darwin-arm64-v$version.gz';
      // x64：标准版按新指令集(v3)编译，老 Intel/Rosetta 会启动即崩 → 默认兼容版
      return variant == KernelVariant.compatible
          ? 'mihomo-darwin-amd64-compatible-v$version.gz'
          : 'mihomo-darwin-amd64-v$version.gz';
    }
    if (Platform.isWindows) {
      final arch = Platform.environment['PROCESSOR_ARCHITECTURE'] ?? 'AMD64';
      if (arch.toUpperCase().contains('ARM64')) {
        return 'mihomo-windows-arm64-v$version.zip';
      }
      // amd64 默认兼容版(老 CPU 0xC0000005 崩溃防护)，用户可在内核管理切换标准版
      return variant == KernelVariant.compatible
          ? 'mihomo-windows-amd64-compatible-v$version.zip'
          : 'mihomo-windows-amd64-v$version.zip';
    }
    return null;
  }

  Future<String> _macArch() async {
    try {
      final r = await Process.run('uname', ['-m']);
      final out = (r.stdout as String).trim();
      return out.contains('arm') || out.contains('aarch64') ? 'arm64' : 'amd64';
    } catch (_) {
      return 'arm64';
    }
  }

  Future<String?> _extract(String archive, String dir) async {
    if (Platform.isMacOS) {
      final out = archive.replaceFirst('.gz', '');
      final r = await Process.run('gunzip', ['-f', '-k', archive]);
      if (r.exitCode != 0) return null;
      return File(out).existsSync() ? out : null;
    }
    if (Platform.isWindows) {
      final dest = '$dir/unzipped';
      Directory(dest).createSync(recursive: true);
      final winZip = archive.replaceAll('/', r'\');
      final winDest = dest.replaceAll('/', r'\');
      final r = await Process.run('powershell', [
        '-NoProfile', '-Command',
        'Expand-Archive -Path "$winZip" -DestinationPath "$winDest" -Force',
      ]);
      if (r.exitCode != 0) return null;
      // 定位内核 exe（官方 zip 内文件名带平台前缀：mihomo-windows-amd64.exe，
      // 按 .exe 扩展名取唯一文件）
      final found = Directory(dest)
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) =>
              f.path.toLowerCase().endsWith('.exe') &&
              !f.path.toLowerCase().endsWith('mihomo.exe.old'))
          .toList();
      if (found.isEmpty) return null;
      final exe = found.first.path;
      // 拷到 dir 根，统一返回路径
      final target = '$dir/mihomo.exe';
      File(exe).copySync(target);
      return target;
    }
    return null;
  }
}

