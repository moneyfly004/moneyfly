import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../utils/log_rotation.dart';
import '../utils/bounded_log_queue.dart';

class AppLog {
  AppLog._();

  static File? _file;
  static const _maxSize = 512 * 1024; // 512KB

  static final BoundedLogQueue _queue = BoundedLogQueue((batch) async {
    final f = await _resolve();
    if (f != null) await appendBoundedLog(f, batch, maxBytes: _maxSize);
  });

  static Future<File?> _resolve() async {
    if (_file != null) return _file;
    try {
      final dir = await getApplicationSupportDirectory();
      _file = File('${dir.path}/app_log.txt');
      return _file;
    } catch (_) {
      return null;
    }
  }

  static Future<String?> get filePath async {
    final f = await _resolve();
    return f?.path;
  }

  static Future<String> read() => _queue.run(() async {
    final f = await _resolve();
    return f == null ? '' : readLogTail(f);
  });

  static Future<void> clear() {
    return _queue.run(() async {
      final f = await _resolve();
      if (f != null && f.existsSync()) {
        await f.writeAsString('');
      }
    });
  }

  static void log(String tag, String message) {
    if (kIsWeb) return;
    _writeAsync(
      '[${DateTime.now().toIso8601String()}] [${capLogRecord(tag, maxBytes: 1024)}] ${capLogRecord(message)}\n',
    );
  }

  static void conn(String message) => log('CONN', message);

  static void kernel(String message) => log('KERNEL', message);

  static void error(String message) => log('ERROR', message);

  static void net(String message) => log('NET', message);

  static void _writeAsync(String line) => _queue.add(line);
}
