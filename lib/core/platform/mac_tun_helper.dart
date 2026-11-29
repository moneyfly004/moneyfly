import 'dart:convert';
import 'dart:io';


import '../services/app_log.dart';

class MacTunHelper {
  MacTunHelper._();

  static const sudoersFile = '/etc/sudoers.d/moneyfly-tun';

  static bool? debugGrantedOverride;

  static Future<bool> isGranted(String corePath) async {
    final override = debugGrantedOverride;
    if (override != null) return override;
    if (!Platform.isMacOS) return false;
    try {
      final r = await Process.run(
        'sudo',
        ['-n', corePath, '-v'],
        stdoutEncoding: utf8,
        stderrEncoding: utf8,
      ).timeout(const Duration(seconds: 8));
      return r.exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> grant(String corePath) async {
    if (!Platform.isMacOS) return false;
    final user = await _currentUser();
    if (user.isEmpty) {
      AppLog.error('macOS TUN 授权失败：拿不到当前用户名');
      return false;
    }
    // sudoers 里空格必须转义成 "\ "（.app 路径可能带空格，例如 "MoneyFly 2.app"）
    final escapedCore = corePath.replaceAll(r'\', r'\\').replaceAll(' ', r'\ ');
    // 用 printf 写内容（避免 heredoc 与多层引号）；visudo -c 校验不过就不落地。
    final script = '''
set -e
tmp="\$(mktemp /tmp/mf-sudoers.XXXXXX)"
printf '%s\\n' '# MoneyFly TUN —— 允许该用户免密以 root 运行内核 + 强制清理残留内核进程' '$user ALL=(root) NOPASSWD: $escapedCore' '$user ALL=(root) NOPASSWD: /usr/bin/pkill -9 -f moneyfly_core' > "\$tmp"
VISUDO="/usr/sbin/visudo"
"\$VISUDO" -cf "\$tmp" >/dev/null
install -m 0440 -o root -g wheel "\$tmp" $sudoersFile
rm -f "\$tmp"
''';
    // 整段脚本 base64 再交给 do shell script：绕开 AppleScript 的双层转义
    final b64 = base64Encode(utf8.encode(script));
    final osascript = 'do shell script "echo $b64 | base64 -D | /bin/sh" '
        'with administrator privileges';
    try {
      final r = await Process.run(
        'osascript',
        ['-e', osascript],
        stdoutEncoding: utf8,
        stderrEncoding: utf8,
      ).timeout(const Duration(minutes: 2));
      if (r.exitCode != 0) {
        AppLog.error('macOS TUN 授权被取消/失败: ${r.stderr}');
        return false;
      }
      final ok = await isGranted(corePath);
      AppLog.log('APP', 'macOS TUN 授权完成: $ok（$corePath）');
      return ok;
    } catch (e) {
      AppLog.error('macOS TUN 授权异常: $e');
      return false;
    }
  }

  static Future<bool> revoke() async {
    if (!Platform.isMacOS) return false;
    try {
      final r = await Process.run('sudo', ['-n', 'rm', '-f', sudoersFile]);
      return r.exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  static Future<String> _currentUser() async {
    final env = Platform.environment['USER'] ?? '';
    if (env.isNotEmpty) return env;
    try {
      final r = await Process.run('id', ['-un']);
      return (r.stdout as String).trim();
    } catch (_) {
      return '';
    }
  }
}
