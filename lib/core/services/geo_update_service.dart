import 'dart:io';

import 'package:dio/dio.dart';

import 'app_log.dart';

import '../api/api_client.dart';
import 'download_route.dart';
import '../proxy/geo_assets.dart';

class GeoUpdateService {
  GeoUpdateService._();
  static final GeoUpdateService instance = GeoUpdateService._();

  static const _repo = 'MetaCubeX/meta-rules-dat';
  static const _baseUrl =
      'https://github.com/$_repo/releases/latest/download';

  static const _minSize = 1 << 20;

  static final Dio _dio = Dio(BaseOptions(
    connectTimeout: const Duration(seconds: 15),
    receiveTimeout: const Duration(seconds: 120),
    sendTimeout: const Duration(seconds: 20),
    followRedirects: true,
    headers: {'User-Agent': ApiClient.userAgent},
  ));

  static const files = ['geosite.dat', 'country.mmdb'];

  static Future<bool> hasManualCopy(String file) async {
    final dir = await GeoAssets.updatedDir();
    if (dir == null) return false;
    try {
      final f = File('$dir/$file');
      return await f.exists() && await f.length() > 0;
    } catch (_) {
      return false;
    }
  }

  Future<({int ok, List<String> errors})> update(
      {void Function(int done, int total)? onFile}) async {
    final dir = await GeoAssets.updatedDir();
    if (dir == null) {
      return (ok: 0, errors: ['无法获取本地存储目录']);
    }
    try {
      await Directory(dir).create(recursive: true);
    } catch (_) {}

    var ok = 0;
    final errors = <String>[];
    for (var i = 0; i < files.length; i++) {
      final file = files[i];
      try {
        await _downloadOne(dir, file);
        ok++;
      } catch (e) {
        errors.add('$file: $e');
      }
      onFile?.call(i + 1, files.length);
    }
    // 只要有文件更新成功就记录时间（旧实现要求 ok == files.length）。
    // GeoAssets 依据这个时间戳决定是否把「手动副本」强制覆盖到内核目录；
    // 若部分成功（如 country.mmdb 失败）就不记，则已下载成功的新
    // geosite.dat 永远不会同步到内核目录 —— 用户看到「更新失败」，磁盘上
    // 却躺着一个永不生效的新副本。
    if (ok > 0) {
      await GeoAssets.markUpdatedAt(DateTime.now());
    }
    return (ok: ok, errors: errors);
  }

  Future<void> _downloadOne(String dir, String file) async {
    final tmp = File('$dir/.$file.part');
    final target = File('$dir/$file');
    // 已连接：走隧道直连（镜像站本身经常挂，翻墙状态下没必要再绕）；
    // 未连接：直连 + 加速镜像兜底。
    await DownloadRoute.applyTo(_dio);
    final candidates = DownloadRoute.candidates('$_baseUrl/$file');
    final failures = <String>[];

    for (final url in candidates) {
      final host = Uri.tryParse(url)?.host ?? 'direct';
      try {
        final r = await _dio.download(url, tmp.path, deleteOnError: true);
        if (r.statusCode != 200) {
          throw HttpException('HTTP ${r.statusCode}');
        }
        final size = await tmp.length();
        if (size < _minSize) {
          throw Exception('文件过小(${(size / 1024).round()}KB)');
        }
        // 原子替换：先删旧再改名（跨平台安全）
        if (await target.exists()) {
          try { await target.delete(); } catch (_) {}
        }
        await tmp.rename(target.path);
        AppLog.log('GEO', '分流数据 $file 下载成功（$host，${(size / 1024 / 1024).toStringAsFixed(1)}MB）');
        return; // 成功即止
      } catch (e) {
        failures.add('$host: ${_shortError(e)}');
        try { if (await tmp.exists()) await tmp.delete(); } catch (_) {}
      }
    }
    throw Exception('所有下载通道都失败 → ${failures.join(' / ')}');
  }

  static String _shortError(Object e) {
    final s = e.toString();
    if (s.contains('timeout') || s.contains('Timeout')) return '超时';
    if (e is HttpException) return s.replaceFirst('HttpException: ', '');
    if (s.contains('SocketException')) return '连接失败';
    if (s.contains('HandshakeException')) return 'TLS 握手失败';
    return s.length > 60 ? '${s.substring(0, 60)}…' : s;
  }
}
