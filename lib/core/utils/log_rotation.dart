import 'dart:convert';
import 'dart:io';

String capLogRecord(String text, {int maxBytes = 64 * 1024}) {
  const marker = '\n[truncated]\n';
  final budget = maxBytes - marker.length;
  if (budget < 0) throw ArgumentError.value(maxBytes);
  var bytes = 0;
  var end = 0;
  for (final rune in text.runes) {
    final n = rune <= 0x7f ? 1 : (rune <= 0x7ff ? 2 : (rune <= 0xffff ? 3 : 4));
    if (bytes + n > budget) return '${text.substring(0, end)}$marker';
    bytes += n;
    end += rune > 0xffff ? 2 : 1;
  }
  return text;
}

Future<String> readLogTail(File file, {int maxBytes = 512 * 1024}) async {
  if (!await file.exists()) return '';
  final handle = await file.open();
  try {
    final length = await handle.length();
    final start = length > maxBytes ? length - maxBytes : 0;
    await handle.setPosition(start);
    final bytes = await handle.read(maxBytes);
    var cut = 0;
    if (start > 0) {
      while (cut < bytes.length && bytes[cut] & 0xc0 == 0x80) {
        cut++;
      }
      final nl = bytes.indexOf(10, cut);
      if (nl >= 0 && nl + 1 < bytes.length) cut = nl + 1;
    }
    return utf8.decode(bytes.sublist(cut), allowMalformed: true);
  } finally {
    await handle.close();
  }
}

Future<void> appendBoundedLog(
  File file,
  String text, {
  int maxBytes = 512 * 1024,
}) async {
  final record = capLogRecord(text, maxBytes: maxBytes);
  final bytes = utf8.encode(record);
  final length = await file.exists() ? await file.length() : 0;
  if (length + bytes.length > maxBytes) {
    final budget = (maxBytes - bytes.length) ~/ 2;
    final tail = budget == 0 ? '' : await readLogTail(file, maxBytes: budget);
    await file.writeAsString(
      budget < 13 ? '' : capLogRecord(tail, maxBytes: budget),
    );
  }
  await file.writeAsBytes(bytes, mode: FileMode.append);
}

String keepSecondHalf(String content) {
  final nl = content.indexOf('\n', content.length ~/ 2);
  if (nl >= 0 && nl + 1 < content.length) return content.substring(nl + 1);
  // 无可用换行 → 保留后半段，并把起点对齐到非 UTF-16 代理对边界，
  // 避免首字符是半个 emoji
  var cut = content.length ~/ 2;
  if (cut > 0 && _isLowSurrogate(content.codeUnitAt(cut))) cut++;
  return cut < content.length ? content.substring(cut) : content;
}

bool _isLowSurrogate(int codeUnit) => codeUnit >= 0xDC00 && codeUnit <= 0xDFFF;
