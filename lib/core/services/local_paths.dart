import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

class LocalPaths {
  LocalPaths._();

  @visibleForTesting
  static Future<Directory> Function()? debugSupportDir;

  static const markerFileName = 'install_id';

  static Future<Directory?> _supportDir() async {
    if (debugSupportDir != null) {
      try {
        return await debugSupportDir!();
      } catch (_) {
        return null;
      }
    }
    try {
      return await getApplicationSupportDirectory();
    } catch (_) {
      return null;
    }
  }

  static Future<Directory?> supportDir() => _supportDir();

  static Future<Directory?> documentsDir() async {
    try {
      return await getApplicationDocumentsDirectory();
    } catch (_) {
      return null;
    }
  }

  static Future<Directory?> cacheDir() async {
    try {
      return await getApplicationCacheDirectory();
    } catch (_) {
      return null;
    }
  }

  static Future<File?> markerFile() async {
    final dir = await _supportDir();
    if (dir == null) return null;
    return File('${dir.path}/$markerFileName');
  }

  static Future<bool> markerExists() async {
    final f = await markerFile();
    if (f == null) return false;
    try {
      return f.existsSync();
    } catch (_) {
      return false;
    }
  }

  static Future<String> readMarker() async {
    final f = await markerFile();
    if (f == null) return '';
    try {
      return (await f.readAsString()).trim();
    } catch (_) {
      return '';
    }
  }

  static Future<void> writeMarker() async {
    final f = await markerFile();
    if (f == null) return;
    try {
      if (f.existsSync()) return; // 已有标记保持不变
      final dir = f.parent;
      if (!dir.existsSync()) await dir.create(recursive: true);
      final rnd = Random.secure();
      final id = List.generate(
        16,
        (_) => rnd.nextInt(256).toRadixString(16).padLeft(2, '0'),
      ).join();
      await f.writeAsString(id, flush: true);
    } catch (_) {
      // 标记写入失败不阻塞启动
    }
  }

  static Future<void> deleteBestEffort(FileSystemEntity e) async {
    try {
      if (e is Directory && await e.exists()) {
        await e.delete(recursive: true);
      } else if (e is File && await e.exists()) {
        await e.delete();
      }
    } catch (_) {}
  }

  static Future<void> clearDirectoryContents(
    Directory dir, {
    Set<String>? keepFiles,
  }) async {
    try {
      if (!await dir.exists()) return;
      await for (final e in dir.list()) {
        if (keepFiles != null &&
            e is File &&
            keepFiles.contains(e.uri.pathSegments.last)) {
          continue;
        }
        await deleteBestEffort(e);
      }
    } catch (_) {}
  }
}
