import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../services/app_log.dart';
import '../services/update_service.dart';

class GeoAssets {
  GeoAssets._();

  static const files = ['geosite.dat', 'country.mmdb'];

  static String? _updatedDirPath;

  static Future<String?> updatedDir() async {
    if (_updatedDirPath != null) return _updatedDirPath;
    try {
      final base = await getApplicationSupportDirectory();
      _updatedDirPath = '${base.path}/geo';
      return _updatedDirPath;
    } catch (_) {
      return null;
    }
  }

  static Future<Uint8List?> readSource(String file) async {
    // 1) 手动更新副本（设置页下载的最新版，优先）
    try {
      final dir = await updatedDir();
      if (dir != null) {
        final f = File('$dir/$file');
        if (await f.exists() && await f.length() > 0) {
          return await f.readAsBytes();
        }
      }
    } catch (_) {}
    // 2) 内置 assets（随 App 打包，构建时下载）
    try {
      final data = await rootBundle.load('assets/rules/$file');
      return data.buffer
          .asUint8List(data.offsetInBytes, data.lengthInBytes);
    } catch (_) {}
    return null;
  }

  static Future<DateTime?> manualUpdatedAt() async {
    try {
      final dir = await updatedDir();
      if (dir == null) return null;
      final f = File('$dir/.updated.json');
      if (!await f.exists()) return null;
      final m = jsonDecode(await f.readAsString());
      if (m is Map && m['updatedAt'] is String) {
        return DateTime.tryParse(m['updatedAt'] as String);
      }
    } catch (_) {}
    return null;
  }

  static Future<void> markUpdatedAt(DateTime at) async {
    try {
      final dir = await updatedDir();
      if (dir == null) return;
      await Directory(dir).create(recursive: true);
      await File('$dir/.updated.json').writeAsString(jsonEncode({
        'updatedAt': at.toIso8601String(),
        'appVersion': UpdateInfo.currentVersion,
      }));
    } catch (_) {}
  }

  static Future<bool> materialize({String? preferDir}) async {
    try {
      final dirPath = preferDir ?? await _defaultDir();
      if (dirPath == null) return false;
      final dir = Directory(dirPath);
      if (!await dir.exists()) await dir.create(recursive: true);

      final manualAt = await manualUpdatedAt();
      var force = false;

      // 1) 手动副本更新 → 强制覆盖
      if (manualAt != null) {
        force = true;
        final stampFile = File('${dir.path}/.geo_synced');
        try {
          if (await stampFile.exists()) {
            final last = DateTime.tryParse(await stampFile.readAsString());
            if (last != null && !manualAt.isAfter(last)) force = false;
          }
        } catch (_) {
          force = true;
        }
      }
      // 2) App 升级(内置 geo 版本变化) → 强制覆盖(用手动副本或新版内置)
      if (!force) {
        final verFile = File('${dir.path}/.geo_app_ver');
        try {
          if (await verFile.exists()) {
            final syncedVer = (await verFile.readAsString()).trim();
            if (syncedVer == UpdateInfo.currentVersion) {
              force = false;
            } else {
              force = true;
            }
          } else {
            force = true; // 从未记录版本(旧安装首次连接) → 覆盖一次
          }
        } catch (_) {
          force = true;
        }
      }

      var ok = true;
      for (final file in files) {
        final target = File('${dir.path}/$file');
        if (!force && await target.exists() && await target.length() > 0) {
          continue;
        }
        final data = await readSource(file);
        if (data == null) {
          AppLog.error('GeoAssets 源缺失(内置/副本均不可用): $file');
          ok = false;
          continue;
        }
        try {
          // 原子替换：先写 .tmp 再 rename。直接覆盖最终文件名时，断电/被强杀
          // 会留下截断的 geosite.dat / country.mmdb；而跳过判定只看
          // `length() > 0`，这个坏文件会被之后每次启动「幂等跳过」，
          // materialize 反而返回 true → 不再降级 GEOSITE/GEOIP 规则 → 内核读到
          // 坏 geo 数据、智能分流静默失效（配置里 geo-auto-update:false，
          // 内核也不会自救）。
          final tmp = File('${target.path}.tmp');
          await tmp.writeAsBytes(data, flush: true);
          await tmp.rename(target.path);
        } catch (e) {
          AppLog.error('GeoAssets 写入 $file 失败: $e');
          ok = false;
        }
      }
      // 只有**全部成功**才记录版本/时间戳（旧实现在 ok==false 时也无条件写
      // .geo_app_ver，等于把一次失败「盖章」成已同步）。
      if (ok) {
        try {
          await File('${dir.path}/.geo_app_ver')
              .writeAsString(UpdateInfo.currentVersion);
        } catch (_) {}
        if (manualAt != null) {
          try {
            await File('${dir.path}/.geo_synced')
                .writeAsString(manualAt.toIso8601String());
          } catch (_) {}
        }
      }
      return ok;
    } catch (e) {
      AppLog.error('GeoAssets.materialize 失败: $e');
      return false;
    }
  }

  static Future<String?> _defaultDir() async {
    try {
      final base = await getApplicationSupportDirectory();
      return '${base.path}/rules';
    } catch (_) {
      return null;
    }
  }
}
