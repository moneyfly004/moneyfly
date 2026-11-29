import 'dart:io';

import 'package:flutter/foundation.dart';

import '../utils/log_rotation.dart';
import '../utils/bounded_log_queue.dart';
import 'app_log.dart';
import 'local_paths.dart';

class KernelLog {
  KernelLog._();

  static File? _file;
  static File? _crashFile;
  static const _maxSize = 512 * 1024; // 512KB，与 app_log.txt 同量级

  static final BoundedLogQueue _queue = BoundedLogQueue((batch) async {
    final f = await _resolveLog();
    if (f != null) await appendBoundedLog(f, batch, maxBytes: _maxSize);
  });
  static final BoundedLogQueue _crashQueue = BoundedLogQueue((batch) async {
    final f = await _resolveCrash();
    if (f != null) await appendBoundedLog(f, batch, maxBytes: _maxSize);
  });

  static Future<File?> _resolveLog() async {
    if (_file != null) return _file;
    try {
      final dir = await LocalPaths.supportDir();
      if (dir == null) return null;
      _file = File('${dir.path}/kernel_log.txt');
      return _file;
    } catch (_) {
      return null;
    }
  }

  static Future<File?> _resolveCrash() async {
    if (_crashFile != null) return _crashFile;
    try {
      final dir = await LocalPaths.supportDir();
      if (dir == null) return null;
      _crashFile = File('${dir.path}/kernel_crash.log');
      return _crashFile;
    } catch (_) {
      return null;
    }
  }

  static Future<String?> get filePath async => (await _resolveLog())?.path;

  static Future<String?> get crashFilePath async =>
      (await _resolveCrash())?.path;

  static void append(String line) {
    if (kIsWeb) return;
    _queue.add('${capLogRecord(line)}\n');
  }

  static Future<String?> recordCrash({
    required int code,
    required List<String> tail,
    String? note,
  }) async {
    if (kIsWeb) return null;
    _crashQueue.add(
      '===== kernel exit ${DateTime.now().toIso8601String()} '
      'code=$code ${capLogRecord(note ?? "", maxBytes: 4096)} =====\n',
    );
    for (final line in tail) {
      _crashQueue.add('${capLogRecord(line)}\n');
    }
    await _crashQueue.flush();
    return (await _resolveCrash())?.path;
  }

  static Future<void> clear() async {
    Future<void> clearFile(Future<File?> Function() resolve) async {
      try {
        final file = await resolve();
        if (file != null && await file.exists()) await file.writeAsString('');
      } catch (_) {}
    }

    final log = _queue.run(() => clearFile(_resolveLog));
    final crash = _crashQueue.run(() => clearFile(_resolveCrash));
    await Future.wait([log, crash]);
  }

  static Future<String> read() => _queue.run(() async {
    final f = await _resolveLog();
    if (f == null || !f.existsSync()) return '';
    try {
      return await readLogTail(f);
    } catch (_) {
      return '';
    }
  });

  static void announcePaths() {
    _queue.run(() async {
      final log = await filePath;
      final crash = await crashFilePath;
      AppLog.kernel(
        'kernel log file: ${log ?? '(unavailable)'}'
        '${crash == null ? '' : ' | crash dump: $crash'}',
      );
    });
  }

  @visibleForTesting
  static Future<void> flush() async {
    await _queue.flush();
    await _crashQueue.flush();
  }

  @visibleForTesting
  static void resetForTest() {
    _file = null;
    _crashFile = null;
  }
}
