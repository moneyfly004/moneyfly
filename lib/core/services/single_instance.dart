import 'dart:io';

import 'package:flutter/foundation.dart';

import 'app_log.dart';

class SingleInstance {
  SingleInstance._();

  static RandomAccessFile? _lock;

  @visibleForTesting
  static Future<Directory> Function()? debugDir;

  static Future<bool> acquire({String name = 'moneyfly'}) async {
    if (kIsWeb) return true;
    if (Platform.environment['MONEYFLY_ALLOW_MULTI'] == '1') return true;
    if (_lock != null) return true;
    try {
      final dir = debugDir != null ? await debugDir!() : Directory.systemTemp;
      final f = File('${dir.path}/$name.lock');
      final raf = await f.open(mode: FileMode.write);
      try {
        raf.lockSync(FileLock.exclusive);
      } on FileSystemException {
        await raf.close();
        return false;
      }
      _lock = raf;
      return true;
    } catch (e) {
      AppLog.log('APP', 'single instance lock unavailable: $e');
      return true;
    }
  }

  static Future<void> release() async {
    try {
      _lock?.unlockSync();
      await _lock?.close();
    } catch (_) {}
    _lock = null;
  }

  @visibleForTesting
  static Future<void> releaseForTest() => release();
}
