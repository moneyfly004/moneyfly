import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';

import 'package:url_launcher/url_launcher.dart';

import '../api/api_client.dart';
import '../api/endpoints.dart';
import '../app_info.dart';
import 'download_route.dart';
import '../api/user_agent.dart';
import 'app_log.dart';
import 'single_instance.dart';

enum MacInstallResult {
  installed,

  openedExternally,

  damaged,

  failed,
}

class UpdateInfo {
  final String latestVersion;
  final String? downloadUrl;
  final String? sizeText;
  final bool forced;

  final String? assetName;

  final String sha256;

  final int sizeBytes;

  UpdateInfo({
    required this.latestVersion,
    this.downloadUrl,
    this.sizeText,
    this.forced = false,
    this.assetName,
    this.sha256 = '',
    this.sizeBytes = 0,
  });

  bool get isNewer {
    final cur = _parse(currentVersion);
    final latest = _parse(latestVersion);
    if (cur == null || latest == null) return latestVersion != currentVersion;
    return latest.compareTo(cur) > 0;
  }

  static bool get belowMinSupported {
    if (!UpdateService.currentVersionKnown) return false;
    final cur = _parse(currentVersion);
    var min = _parse(AppInfo.minSupportedVersion);
    final server = _parse(UpdateService.serverMinVersion);
    if (server != null && (min == null || server.compareTo(min) > 0)) {
      min = server;
    }
    if (cur == null || min == null) return false;
    return min.compareTo(cur) > 0;
  }

  static String? _parse(String v) {
    final m = RegExp(r'(\d+)\.(\d+)\.(\d+)').firstMatch(v);
    if (m == null) return null;
    return '${int.parse(m.group(1)!).toString().padLeft(3, '0')}'
        '${int.parse(m.group(2)!).toString().padLeft(3, '0')}'
        '${int.parse(m.group(3)!).toString().padLeft(3, '0')}';
  }

  static String currentVersion = '0.0.1';
}

class UpdateService {
  UpdateService._();
  static final UpdateService instance = UpdateService._();

  Future<void> init() async {
    if (Platform.environment.containsKey('FLUTTER_TEST')) return;
    try {
      final info = await PackageInfo.fromPlatform();
      UpdateInfo.currentVersion = info.version;
      // 标记「已读到真实版本」：强制升级判定只在这之后生效，
      // 否则测试/初始化前 currentVersion 的占位值 0.0.1 会被误判成「版本过低」。
      currentVersionKnown = true;
      ApiClient.userAgent = await UserAgent.resolve(version: info.version);
    } catch (_) {}
  }

  static bool currentVersionKnown = false;

  static UpdateInfo? _cacheInfo;
  static DateTime _cacheAt = DateTime.fromMillisecondsSinceEpoch(0);

  static UpdateInfo? get lastInfo => _cacheInfo;

  static final ValueNotifier<bool> hasUpdate = ValueNotifier(false);

  static final ValueNotifier<double?> downloadProgress = ValueNotifier(null);

  static const String githubRepo = 'moneyfly004/moneyfly';

  static final Dio _ghDio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 12),
      receiveTimeout: const Duration(seconds: 25),
      sendTimeout: const Duration(seconds: 15),
      headers: {
        'Accept': 'application/json',
        'User-Agent': ApiClient.userAgent,
      },
    ),
  );

  bool lastCheckFailed = false;

  @visibleForTesting
  static Dio? debugGhDio;

  static Dio get _gh => debugGhDio ?? _ghDio;

  static int _ghChannel = 0;

  static bool get usingGhMirror => _ghChannel > 0;

  static String mirroredUrl(String url) => url;

  static final Set<UpdateInfo> _trustedInfos = <UpdateInfo>{};

  @visibleForTesting
  static UpdateInfo trustInfoForTest(UpdateInfo info) {
    _trustedInfos.add(info);
    return info;
  }

  String? lastFailure;

  bool _trusted(UpdateInfo? info) =>
      info != null &&
      _trustedInfos.contains(info) &&
      RegExp(r'^[a-fA-F0-9]{64}$').hasMatch(info.sha256);

  static bool validAssetName(String name) =>
      name.isNotEmpty &&
      name.length <= 240 &&
      !RegExp(r'[<>:"/\\|?*\x00-\x1f]').hasMatch(name) &&
      !name.endsWith('.') &&
      !name.endsWith(' ') &&
      name != '.' &&
      name != '..' &&
      !RegExp(
        r'^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\.|$)',
        caseSensitive: false,
      ).hasMatch(name);

  static String _normalized(String path) {
    final normalized = File(path).absolute.uri.normalizePath().toFilePath();
    return Platform.isWindows ? normalized.toLowerCase() : normalized;
  }

  static bool _within(String root, String child) => _normalized(
    child,
  ).startsWith('${_normalized(root)}${Platform.pathSeparator}');

  Future<File?> _assetFile(String name) async {
    if (!validAssetName(name)) return null;
    final dir = await _updateDir();
    if (dir == null) return null;
    final root = dir.resolveSymbolicLinksSync();
    final file = File('$root${Platform.pathSeparator}$name');
    final type = FileSystemEntity.typeSync(file.path, followLinks: false);
    if (type != FileSystemEntityType.notFound &&
        type != FileSystemEntityType.file) {
      return null;
    }
    if (file.existsSync() && !_within(root, file.resolveSymbolicLinksSync())) {
      return null;
    }
    return file;
  }

  static Future<Response<dynamic>> _authoritativeGet(
    String url, {
    bool plain = false,
  }) async {
    var uri = Uri.parse(url);
    for (var hop = 0; hop < 5; hop++) {
      if (uri.scheme != 'https' ||
          uri.userInfo.isNotEmpty ||
          uri.port != 443 ||
          !{
            'api.github.com',
            'github.com',
            'release-assets.githubusercontent.com',
            'objects.githubusercontent.com',
          }.contains(uri.host)) {
        throw StateError('Untrusted update metadata origin');
      }
      final response = await _gh.get<dynamic>(
        uri.toString(),
        options: Options(
          followRedirects: false,
          responseType: plain ? ResponseType.plain : ResponseType.json,
          validateStatus: (s) =>
              s == 200 || {301, 302, 303, 307, 308}.contains(s),
        ),
      );
      if (response.statusCode == 200) return response;
      final location = response.headers.value('location');
      if (location == null) throw StateError('Missing metadata redirect');
      uri = uri.resolve(location);
    }
    throw StateError('Too many metadata redirects');
  }

  @visibleForTesting
  static Future<UpdateInfo?> Function()? debugCheckOverride;

  @visibleForTesting
  static Future<void> Function(String url, String savePath)?
  debugDownloadOverride;

  @visibleForTesting
  static Future<bool> Function(String path)? debugLaunchInstallerOverride;

  @visibleForTesting
  static Future<Directory?> Function()? debugCacheDir;

  static String serverMinVersion = '';

  static Future<void>? _serverMinFuture;

  Future<void> fetchServerMinVersion() {
    return _serverMinFuture ??= _doFetchServerMinVersion();
  }

  Future<void> _doFetchServerMinVersion() async {
    try {
      final data = await ApiClient.instance.get(Endpoints.minClientVersion);
      if (data is Map) {
        final v = data['min_version']?.toString().trim() ?? '';
        // 只接受合法版本号，避免后端配错把所有人都锁死
        if (RegExp(r'^\d+\.\d+\.\d+$').hasMatch(v)) {
          serverMinVersion = v;
        } else {
          serverMinVersion = '';
        }
      }
    } catch (_) {}
  }

  Future<UpdateInfo?> check() async {
    final override = debugCheckOverride;
    if (override != null) {
      final info = await override();
      _cacheInfo = info;
      hasUpdate.value = info?.isNewer ?? false;
      return info;
    }
    // 5 分钟缓存，避免重复请求限流
    if (_cacheInfo != null &&
        DateTime.now().difference(_cacheAt) < const Duration(minutes: 5)) {
      hasUpdate.value = _cacheInfo!.isNewer;
      return _cacheInfo;
    }
    // Trust metadata must come directly from the authoritative GitHub origin.
    lastCheckFailed = false;
    lastFailure = null;
    final info = await _checkViaGitHub();
    if (info == null) {
      // 两条路都没拿到结果 = **检查失败**，不是「已是最新」。
      // 旧实现在这里直接 return null，而 UI 只在抛异常/超时时才判 failed，
      // 于是国内网络（GitHub + 4 个镜像 + 面板全不通）会看到
      // 「已是最新版本」，实际早有新版 —— 用户永远停在旧版还自认为最新。
      lastCheckFailed = true;
      lastFailure = '无法从 GitHub 官方源获取可信更新校验信息；已停止自动更新。';
      return null;
    }
    _cacheInfo = info;
    _cacheAt = DateTime.now();
    hasUpdate.value = info.isNewer;
    return info;
  }

  Future<UpdateInfo?> _checkViaGitHub() async {
    try {
      final data = (await _authoritativeGet(
        'https://api.github.com/repos/$githubRepo/releases/latest',
      )).data;
      if (data is! Map) return null;
      final tag = data['tag_name']?.toString() ?? '';
      final version = tag.startsWith('v') ? tag.substring(1) : tag;
      if (version.isEmpty) return null;

      // 按平台匹配资产（同时取回被选中资产的体积，保证展示与实际下载一致）
      final assets = (data['assets'] as List? ?? const [])
          .whereType<Map>()
          .toList();
      final picked = await _pickAsset(assets);
      if (picked == null) return null;
      final assetUri = Uri.tryParse(picked.url);
      if (assetUri == null ||
          assetUri.scheme != 'https' ||
          assetUri.host != 'github.com' ||
          assetUri.userInfo.isNotEmpty ||
          !assetUri.path.startsWith('/$githubRepo/releases/download/')) {
        return null;
      }

      final hash = await _fetchSha256(assets, picked.name);
      if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(hash)) return null;
      final info = UpdateInfo(
        latestVersion: version,
        downloadUrl: picked.url,
        sizeText: _sizeText(picked.size),
        assetName: picked.name,
        // Mandatory authoritative checksum, not a publisher signature.
        sha256: hash,
        sizeBytes: picked.size,
      );
      _trustedInfos.add(info);
      return info;
    } catch (_) {
      return null;
    }
  }

  @visibleForTesting
  static Future<Map?> Function(String configKey)? debugPanelLatestOverride;

  static Future<({String url, int size, String name})?> _pickAsset(
    List<Map> assets,
  ) async {
    final entries = assets
        .map(
          (a) => (
            name: a['name']?.toString() ?? '',
            url: a['browser_download_url']?.toString() ?? '',
            size: (a['size'] as num?)?.toInt() ?? 0,
          ),
        )
        .toList();
    if (kIsWeb) return null;
    // 本平台的**可接受前缀集合**：兜底也只在集合内挑，避免把 Android APK
    // 或另一架构的包发给当前平台（旧兜底是「名字含 MoneyFly- 就用」）。
    final List<String> prefixes;
    switch (defaultTargetPlatform) {
      case TargetPlatform.android:
        // 主流机型 arm64-v8a(个别老 32 位机型请手动装对应 APK)
        prefixes = const ['MoneyFly-android-arm64-v8a-'];
        break;
      case TargetPlatform.iOS:
        // iOS 走侧载分发（IPA 挂 GitHub Releases）：TrollStore / 自签安装。
        // 只提示新版本 + 给出 IPA 下载地址，不在 App 内自更新（系统不允许）。
        prefixes = const ['MoneyFly-ios-'];
        break;
      case TargetPlatform.macOS:
        prefixes = await _isMacIntel()
            ? const ['MoneyFly-macos-x64-']
            : const ['MoneyFly-macos-arm64-'];
        break;
      case TargetPlatform.windows:
        prefixes = const ['MoneyFly-setup-'];
        break;
      default:
        return null; // 未知平台：宁可不提示更新，也不给错包
    }
    for (final p in prefixes) {
      for (final e in entries) {
        if (validAssetName(e.name) &&
            e.name.startsWith(p) &&
            e.url.isNotEmpty) {
          return (url: e.url, size: e.size, name: e.name);
        }
      }
    }
    return null;
  }

  static Future<bool> _isMacIntel() async {
    try {
      final r = await Process.run('uname', ['-m']);
      final out = (r.stdout as String).trim();
      return out.contains('x86_64');
    } catch (_) {
      return false;
    }
  }

  static String? _sizeText(int size) {
    if (size <= 0) return null;
    if (size >= 1 << 30) return '${(size / (1 << 30)).toStringAsFixed(1)} GB';
    if (size >= 1 << 20) return '${(size / (1 << 20)).toStringAsFixed(0)} MB';
    return '${(size / 1024).toStringAsFixed(0)} KB';
  }

  static Future<String> _fetchSha256(List<Map> assets, String assetName) async {
    // 候选校验和文件名：先平台/架构专属那份，再退回发布时合并的 SHA256SUMS.txt。
    // 两个都留着是有原因的：合并文件由 release job 生成（覆盖全部 10 个产物），
    // 而专属文件由各构建 job 生成 —— 任一步骤改动都不该让「校验」整条失效。
    final candidates = <String>[
      switch (defaultTargetPlatform) {
        TargetPlatform.android => 'SHA256SUMS-android-apk.txt',
        TargetPlatform.windows => 'SHA256SUMS-windows.txt',
        TargetPlatform.iOS => 'SHA256SUMS-ios.txt',
        TargetPlatform.macOS =>
          assetName.contains('-macos-arm64-')
              ? 'SHA256SUMS-macos-arm64.txt'
              : assetName.contains('-macos-universal-')
              ? 'SHA256SUMS-macos-universal.txt'
              : 'SHA256SUMS-macos-x64.txt',
        _ => '',
      },
      'SHA256SUMS.txt',
    ];
    for (final sumsName in candidates) {
      if (sumsName.isEmpty) continue;
      final sums = assets
          .where((a) => a['name'] == sumsName)
          .map((a) => a['browser_download_url']?.toString() ?? '')
          .firstWhere((u) => u.isNotEmpty, orElse: () => '');
      if (sums.isEmpty) continue;
      final uri = Uri.tryParse(sums);
      if (uri == null ||
          uri.host != 'github.com' ||
          !uri.path.startsWith('/$githubRepo/releases/download/')) {
        continue;
      }
      try {
        final text = (await _authoritativeGet(
          sums,
          plain: true,
        )).data.toString();
        for (final line in text.split('\n')) {
          final match = RegExp(
            r'^([a-fA-F0-9]{64})\s+\*?(.+)$',
          ).firstMatch(line.trim());
          if (match != null && match.group(2) == assetName) {
            return match.group(1)!.toLowerCase();
          }
        }
      } catch (_) {
        /* Try the other authoritative checksum asset. */
      }
    }
    return '';
  }

  // ==================== 下载 / 安装（对齐 mclash 的更新体验）====================

  @visibleForTesting
  static bool? debugCanInstallInApp;

  static bool get canInstallInApp =>
      debugCanInstallInApp ??
      (!kIsWeb && (Platform.isWindows || Platform.isMacOS));

  Future<Directory?> _updateDir() async {
    final base = debugCacheDir != null
        ? await debugCacheDir!()
        : await getApplicationCacheDirectory();
    if (base == null) return null;
    final dir = Directory('${base.path}/update');
    if (!dir.existsSync()) dir.createSync(recursive: true);
    if (!_within(
      base.resolveSymbolicLinksSync(),
      dir.resolveSymbolicLinksSync(),
    )) {
      return null;
    }
    return dir;
  }

  Future<String?> downloadedInstaller([UpdateInfo? info]) async {
    final i = info ?? _cacheInfo;
    final name = i?.assetName;
    if (name == null || name.isEmpty) return null;
    final f = await _assetFile(name);
    if (f == null) return null;
    if (!f.existsSync() || f.lengthSync() == 0) return null;
    final expect = i?.sizeBytes ?? 0;
    if (expect > 0 && f.lengthSync() != expect) {
      AppLog.error('更新包不完整（${f.lengthSync()} != $expect），丢弃重下: $name');
      try {
        f.deleteSync();
      } catch (_) {}
      return null;
    }
    return f.path;
  }

  Future<bool> verifyInstaller(String path, [UpdateInfo? info]) async {
    final i = info ?? _cacheInfo;
    if (!_trusted(i)) {
      lastFailure = '缺少 GitHub 官方源的 SHA-256 校验信息，拒绝安装。';
      return false;
    }
    try {
      final file = await _assetFile(i!.assetName ?? '');
      if (file == null ||
          !file.existsSync() ||
          _normalized(File(path).resolveSymbolicLinksSync()) !=
              _normalized(file.resolveSymbolicLinksSync()) ||
          file.lengthSync() == 0 ||
          (i.sizeBytes > 0 && file.lengthSync() != i.sizeBytes)) {
        return false;
      }
      final actual = await _sha256Of(file);
      if (actual == i.sha256.toLowerCase()) return true;
      lastFailure = '更新包 SHA-256 校验失败，拒绝安装。';
      return false;
    } catch (e) {
      lastFailure = '无法验证更新包：$e';
      return false;
    }
  }

  Future<String?> downloadInstaller({
    UpdateInfo? info,
    void Function(double progress)? onProgress,
  }) async {
    lastFailure = null;
    final i = info ?? _cacheInfo;
    final url = i?.downloadUrl;
    final name = i?.assetName;
    if (url == null || url.isEmpty || name == null || name.isEmpty) return null;
    if (!_trusted(i)) {
      lastFailure = '缺少 GitHub 官方源的 SHA-256 校验信息，拒绝下载及安装。';
      return null;
    }
    final dest = await _assetFile(name);
    if (dest == null) {
      lastFailure = '更新包文件名或缓存路径不安全。';
      return null;
    }
    final path = dest.path;
    if (dest.existsSync() && dest.lengthSync() > 0) {
      // 缓存命中也要「大小 + sha256」过关才算数（见 downloadedInstaller 的说明）
      final sizeOk = i!.sizeBytes <= 0 || dest.lengthSync() == i.sizeBytes;
      if (sizeOk && await verifyInstaller(path, i)) {
        downloadProgress.value = 1;
        return path;
      }
      try {
        dest.deleteSync();
      } catch (_) {}
    }
    // 并发去重：后台预下载与用户点「立即更新」会同时触发同一份下载，
    // 两个写入方写同一个文件会把包写坏 → 后来的等前一个的结果。
    final pending = _inFlight[name];
    if (pending != null) return pending;
    final task = _downloadTo(url, name, path, dest, onProgress, i!.sha256);
    _inFlight[name] = task;
    try {
      return await task;
    } finally {
      // ignore: unawaited_futures — Map.remove 返回被删的 Future，这里只是清理表项
      _inFlight.remove(name);
    }
  }

  static final Map<String, Future<String?>> _inFlight = {};

  static Future<String?> _downloadTo(
    String url,
    String name,
    String path,
    File dest,
    void Function(double progress)? onProgress,
    String expectSha,
  ) async {
    final override = debugDownloadOverride;
    downloadProgress.value = 0;
    try {
      if (override != null) {
        await override(url, path);
      } else {
        // 下载同样带镜像兜底：几十 MB 的包直连 github.com 在国内大概率半路断，
        // 逐个候选重试；每次重试前清掉半截文件，避免续写出一个坏包。
        // 已连接 → 隧道直连（候选只有直连一条）；未连接 → 直连 + 加速镜像。
        await DownloadRoute.applyTo(_gh);
        final all = DownloadRoute.candidates(url);
        // 先从「上次成功的通道」开始试，其余按顺序补齐（检查更新已探明直连
        // 不通时，下载不必再白等一次直连超时）。
        final order = <int>[];
        if (all.length > 1) {
          final start = _ghChannel.clamp(0, all.length - 1);
          for (var i = 0; i < all.length; i++) {
            order.add((start + i) % all.length);
          }
        } else {
          order.add(0);
        }
        Object? lastError;
        var downloaded = false;
        for (final idx in order) {
          final candidate = all[idx];
          try {
            await _gh.download(
              candidate,
              path,
              onReceiveProgress: (received, total) {
                if (total <= 0) return;
                final p = received / total;
                downloadProgress.value = p;
                onProgress?.call(p);
              },
            );
            _ghChannel = idx;
            downloaded = true;
            break;
          } catch (e) {
            lastError = e;
            downloadProgress.value = 0;
            try {
              if (dest.existsSync()) dest.deleteSync();
            } catch (_) {}
          }
        }
        if (!downloaded) {
          AppLog.error('安装包下载失败（直连 + 镜像均不可用）: $url（$lastError）');
          downloadProgress.value = null;
          return null;
        }
      }
      // 校验值取自**本次下载用的 info**：早先写成读全局缓存，导致「显式传 info
      // 的调用」压根不校验（单测直接抓到：给了错哈希仍然返回成功）。
      if (expectSha.isNotEmpty) {
        final actual = await _sha256Of(dest);
        if (actual != expectSha) {
          try {
            dest.deleteSync();
          } catch (_) {}
          downloadProgress.value = null;
          return null;
        }
      }
      downloadProgress.value = 1;
      return path;
    } catch (_) {
      try {
        if (dest.existsSync()) dest.deleteSync();
      } catch (_) {}
      downloadProgress.value = null;
      return null;
    }
  }

  static Future<String> _sha256Of(File f) async {
    final digest = await sha256.bind(f.openRead()).first;
    return digest.toString();
  }

  @visibleForTesting
  static String sha256HexForTest(List<int> bytes) =>
      sha256.convert(bytes).toString();

  Future<({String path, String version})?> pendingNewerInstaller() async {
    // Disk discovery is not authorization. No persisted authenticated manifest
    // exists yet, so unattended startup execution is deliberately disabled.
    return null;
  }

  static bool get runningFromInstalledLayout {
    if (!Platform.isWindows) return false;
    final local = (Platform.environment['LOCALAPPDATA'] ?? '')
        .replaceAll('\\', '/')
        .toLowerCase();
    if (local.isEmpty) return false;
    final exe = Platform.resolvedExecutable.replaceAll('\\', '/').toLowerCase();
    return exe.startsWith('$local/programs/moneyfly/');
  }

  static Future<bool> Function(String exe, List<String> args)?
  debugStartDetached;

  Future<bool> installWindowsSilently(String path, [UpdateInfo? info]) async {
    if (!await verifyInstaller(path, info)) return false;
    final args = const [
      '/SILENT',
      '/SP-',
      '/CLOSEAPPLICATIONS',
      '/NORESTART',
      '/SUPPRESSMSGBOXES',
    ];
    final start = debugStartDetached;
    if (start != null) return start(path, args);
    try {
      await Process.start(path, args, mode: ProcessStartMode.detached);
      return true;
    } catch (e) {
      AppLog.error('silent install failed: $e');
      return false;
    }
  }

  Future<bool> launchInstaller(String path, [UpdateInfo? info]) async {
    if (!await verifyInstaller(path, info)) return false;
    final override = debugLaunchInstallerOverride;
    if (override != null) return override(path);
    if (Platform.isMacOS) {
      // 旧实现这里是 `open <dmg>`：只是把安装包丢给 Finder，用户还得自己把
      // App 拖进「应用程序」—— 这不是「自动安装」，而且拖出来的 App 带着
      // 隔离属性时 Gatekeeper 会直接报「已损坏」。现在自己做完整流程。
      final r = await installMacDmg(path, info);
      return r == MacInstallResult.installed ||
          r == MacInstallResult.openedExternally;
    }
    if (Platform.isWindows) {
      try {
        return await launchUrl(
          Uri.file(path),
          mode: LaunchMode.externalApplication,
        );
      } catch (_) {
        return false;
      }
    }
    return false;
  }

  @visibleForTesting
  static Future<MacInstallResult> Function(String dmg)? debugInstallMacOverride;

  @visibleForTesting
  static Future<ProcessResult> Function(String exe, List<String> args)?
  debugRunProcess;

  @visibleForTesting
  static Future<bool> Function(String path)? debugOpenFileOverride;

  @visibleForTesting
  static String? debugAppBundlePath;

  Future<MacInstallResult> installMacDmg(
    String dmgPath, [
    UpdateInfo? info,
  ]) async {
    if (!await verifyInstaller(dmgPath, info)) return MacInstallResult.failed;
    final override = debugInstallMacOverride;
    if (override != null) return override(dmgPath);
    if (!Platform.isMacOS) return MacInstallResult.failed;
    final run =
        debugRunProcess ??
        (String exe, List<String> args) => Process.run(exe, args);
    if (!File(dmgPath).existsSync()) return MacInstallResult.failed;

    final target = currentAppBundlePath();
    if (target == null) {
      // 不是从 .app 里跑（开发模式/命令行）：只能退回「打开安装包」让用户手动装
      await clearQuarantine(dmgPath);
      return await _openFile(dmgPath)
          ? MacInstallResult.openedExternally
          : MacInstallResult.failed;
    }

    final tmp = await Directory.systemTemp.createTemp('moneyfly_upd_');
    final mnt = Directory('${tmp.path}/mnt')..createSync(recursive: true);
    var mounted = false;
    Directory? staging;
    try {
      // 1) 挂载（不弹 Finder、只读）。
      const attachArgs = ['attach', '-nobrowse', '-readonly'];
      var attach = await run('hdiutil', [
        ...attachArgs,
        '-mountpoint',
        mnt.path,
        dmgPath,
      ]);
      var err = '${attach.stderr}';
      // 「资源忙」= 这张 DMG 已经挂载过（上一次尝试留下的卷）→ 先卸载再试一次，
      // 不要把这种情况误判成「安装包损坏」（用户会以为自己下载坏了）
      if (attach.exitCode != 0 &&
          (err.contains('忙') ||
              err.contains('busy') ||
              err.contains('already'))) {
        await run('hdiutil', ['detach', '/Volumes/MoneyFly', '-force']);
        attach = await run('hdiutil', [
          ...attachArgs,
          '-mountpoint',
          mnt.path,
          dmgPath,
        ]);
        err = '${attach.stderr}';
      }
      if (attach.exitCode != 0) {
        // 只有「映像本身读不出来」才算损坏（半截下载的典型症状）；
        // 其它错误（权限、被占用）归为 failed，提示语不同、处理方式也不同
        AppLog.error('更新包挂载失败: $err');
        return _looksLikeCorruptImage(err)
            ? MacInstallResult.damaged
            : MacInstallResult.failed;
      }
      mounted = true;

      // 2) 找挂载卷里的 .app
      final src = mnt
          .listSync()
          .whereType<Directory>()
          .where((d) => d.path.endsWith('.app'))
          .toList();
      if (src.isEmpty) return MacInstallResult.damaged;

      // 3) 复制到**同一个卷**的暂存目录（才能原子替换）
      final stagingPath = '$target.new';
      staging = Directory(stagingPath);
      if (staging.existsSync()) staging.deleteSync(recursive: true);
      final copy = await run('ditto', [
        '--noqtn',
        '-rsrc',
        src.first.path,
        stagingPath,
      ]);
      if (copy.exitCode != 0) {
        AppLog.error('更新包复制失败: ${copy.stderr}');
        return MacInstallResult.failed;
      }
      // 双保险：清掉可能被继承的隔离属性（App 是 ad-hoc 签名，被隔离 = 报「已损坏」）
      await run('xattr', ['-dr', 'com.apple.quarantine', stagingPath]);

      // 4) 替换：旧 App 先改名让位，新 App 就位（运行中的进程不受影响）
      final backupPath = '$target.old-${DateTime.now().millisecondsSinceEpoch}';
      final oldDir = Directory(target);
      if (oldDir.existsSync()) oldDir.renameSync(backupPath);
      staging.renameSync(target);
      staging = null;
      mounted = false;
      await run('hdiutil', ['detach', mnt.path, '-force']);
      // 5) 清理备份（失败不影响结果）
      await run('rm', ['-rf', backupPath]);

      // 6) 起新版本。先把单实例锁放掉：新实例启动时会抢同一把排他锁，
      //    我们还持锁的话它会立刻自杀（用户看到「更新完什么都没发生」）。
      await SingleInstance.release();
      final open = await run('open', ['-n', target]);
      if (open.exitCode != 0) {
        AppLog.error('新版本启动失败: ${open.stderr}');
      }
      return MacInstallResult.installed;
    } catch (e) {
      AppLog.error('就地安装失败: $e');
      return MacInstallResult.failed;
    } finally {
      if (mounted) {
        try {
          await run('hdiutil', ['detach', mnt.path, '-force']);
        } catch (_) {}
      }
      try {
        if (staging != null && staging.existsSync()) {
          staging.deleteSync(recursive: true);
        }
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      } catch (_) {}
    }
  }

  static bool _looksLikeCorruptImage(String stderr) {
    final s = stderr.toLowerCase();
    const keys = [
      'not recognized', // hdiutil: attach failed - 无法识别映像
      '无法识别',
      'corrupt',
      'checksum',
      'damaged',
      'not a valid',
      'no mountable file systems',
    ];
    return keys.any(s.contains);
  }

  static Future<bool> _openFile(String path) async {
    final override = debugOpenFileOverride;
    if (override != null) return override(path);
    try {
      return await launchUrl(
        Uri.file(path),
        mode: LaunchMode.externalApplication,
      );
    } catch (_) {
      return false;
    }
  }

  @visibleForTesting
  static String? currentAppBundlePath() {
    if (debugAppBundlePath != null) return debugAppBundlePath;
    try {
      final exe = Platform.resolvedExecutable;
      final i = exe.indexOf('.app/Contents/MacOS/');
      if (i < 0) return null;
      return exe.substring(0, i + 4);
    } catch (_) {
      return null;
    }
  }

  @visibleForTesting
  static Future<void> clearQuarantine(String path) async {
    if (!Platform.isMacOS) return;
    try {
      await Process.run('xattr', ['-c', path]);
    } catch (_) {}
  }

  @visibleForTesting
  static void resetForTest() {
    _cacheInfo = null;
    _cacheAt = DateTime.fromMillisecondsSinceEpoch(0);
    hasUpdate.value = false;
    downloadProgress.value = null;
    debugCheckOverride = null;
    debugDownloadOverride = null;
    debugLaunchInstallerOverride = null;
    debugCacheDir = null;
    debugStartDetached = null;
    debugCanInstallInApp = null;
    debugInstallMacOverride = null;
    debugRunProcess = null;
    debugOpenFileOverride = null;
    debugAppBundlePath = null;
    debugGhDio = null;
    _ghChannel = 0;
    debugPanelLatestOverride = null;
    _trustedInfos.clear();
    instance.lastFailure = null;
    instance.lastCheckFailed = false;
  }
}
