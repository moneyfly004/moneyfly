import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path_provider/path_provider.dart';

import '../utils/log_rotation.dart';
import '../utils/bounded_log_queue.dart';
import 'endpoints.dart';
import 'refresh_policy.dart';
import 'server_pool.dart';
import 'user_agent.dart';

class ApiClient {
  static Dio? debugDio;

  ApiClient._internal() {
    _dio =
        debugDio ??
        Dio(
          BaseOptions(
            baseUrl: Endpoints.baseUrl,
            connectTimeout: const Duration(seconds: 12),
            receiveTimeout: const Duration(seconds: 25),
            sendTimeout: const Duration(seconds: 15),
            headers: {'Accept': 'application/json', 'User-Agent': userAgent},
          ),
        );
    if (debugDio != null) return; // 测试环境：跳过 JWT 拦截器
    // Deliberately metadata-only: never format bodies, headers or exceptions.
    _dio.interceptors.add(buildLogInterceptor(_logHttp));
    _dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) async {
          // 每次请求都取「当前生效域名」：ServerPool 会在主域名不可达时切到备用域名，
          // 构造 Dio 时快照进 BaseOptions 的 baseUrl 不会跟着变，必须在这里刷新。
          options.baseUrl = ServerPool.instance.activeBase;
          // UA 每次请求强制覆盖：Dio 构造时会把 UA 快照进 BaseOptions，
          // 若 UpdateService 在单例创建后才更新 userAgent，直接赋值静态量
          // 不会生效；这里在发请求前统一刷新（与 Authorization 同机制）。
          // 例外：调用方通过 extra['_ua'] 传入的自定义 UA（按订阅配置）优先，
          // 否则会被这里无条件抹掉。
          final overrideUa = options.extra['_ua']?.toString();
          options.headers['User-Agent'] =
              (overrideUa != null && overrideUa.isNotEmpty)
              ? overrideUa
              : userAgent;
          // 注入设备详情头（型号/品牌/OS/类型），后端据此补充 UA 解析不全的设备信息
          for (final e in UserAgent.deviceHeaders.entries) {
            options.headers[e.key] = e.value;
          }
          final t = await readAccessToken();
          if (t != null && t.isNotEmpty) {
            options.headers['Authorization'] = 'Bearer $t';
            // 提前刷新：access token 剩余不足 10 分钟就静默续期，别等 401 再补
            // ——「401 → 刷新」那条路每次都是一次赌博，而客户大多开着代理，
            //   节点一抖刷新就失败（旧实现会因此登出，见 refresh_policy.dart）。
            if (options.extra['_noSessionExpired'] != true &&
                needsProactiveRefresh(t)) {
              unawaited(_tryRefresh());
            }
          }
          handler.next(options);
        },
        onError: (e, handler) async {
          final resp = e.response;
          final noSession = e.requestOptions.extra['_noSessionExpired'] == true;
          if (resp?.statusCode == 401 &&
              !noSession &&
              e.requestOptions.extra['_retried'] != true) {
            e.requestOptions.extra['_retried'] = true;
            final outcome = await _tryRefresh();
            if (outcome == RefreshOutcome.success) {
              final t = await readAccessToken();
              e.requestOptions.headers['Authorization'] = 'Bearer $t';
              try {
                final retried = await _dio.fetch(e.requestOptions);
                return handler.resolve(retried);
              } on DioException catch (e2) {
                return handler.next(e2);
              } catch (_) {
                return handler.next(e);
              }
            }
            if (shouldEndSession(outcome)) {
              // 服务端明确拒绝（令牌失效/被拉黑/账户禁用）→ 只能重新登录
              _onSessionExpired?.call();
              return handler.next(e);
            }
            // 传输层失败（超时/连不上/5xx…）：**不登出**，如实报「网络异常」。
            // 旧实现把这种情况也当会话失效 → 客户网络/代理一抖就被踢回登录页，
            // 这正是「软件无故退出」的主因（见 refresh_policy.dart 文件头注释）。
            _logHttp(
              '!!! 刷新失败（传输层）→ 保留会话，报网络错误: ${_maskUri(e.requestOptions.uri)}',
            );
            return handler.next(
              DioException(
                requestOptions: e.requestOptions,
                response: e.response,
                type: DioExceptionType.connectionError,
                error: '令牌刷新失败：网络不可用',
              ),
            );
          }
          handler.next(e);
        },
      ),
    );

    // 域名轮换拦截器（最后添加 → onError 最先执行）：见 server_pool.dart
    // 的实现与说明（只在「连接层失败」时换域名重试，4xx/5xx 业务错误不换）。
    _dio.interceptors.add(
      buildServerFailoverInterceptor(
        _dio,
        onLog: (_) => _logHttp('domain failover event'),
      ),
    );
  }

  static ApiClient? _instance;

  static ApiClient get instance => _instance ??= ApiClient._internal();

  @visibleForTesting
  static void resetInstance() => _instance = null;

  static const _storage = FlutterSecureStorage(
    aOptions: AndroidOptions(encryptedSharedPreferences: true),
    // macOS：默认 useDataProtectionKeyChain=true 走数据保护 Keychain，
    // adhoc 签名（未公证分发）无对应 entitlement → SecItem 报 -34018（登录失败）。
    // 显式关闭，改走传统 Keychain（无需 entitlement）。
    mOptions: MacOsOptions(useDataProtectionKeyChain: false),
  );

  static String userAgent = 'MoneyFly/0.0.1';

  static bool persistTokens = true;
  static String? _memAccess;
  static String? _memRefresh;

  late final Dio _dio;
  VoidCallback? _onSessionExpired;
  Future<RefreshOutcome>? _refreshing;

  // ---------- Token 存取 ----------
  static Future<String?> readAccessToken() async {
    if (_memAccess != null) return _memAccess;
    if (!persistTokens) return null;
    try {
      return await _storage.read(key: 'access_token');
    } catch (_) {
      return null;
    }
  }

  static Future<String?> readRefreshToken() async {
    if (_memRefresh != null) return _memRefresh;
    if (!persistTokens) return null;
    try {
      return await _storage.read(key: 'refresh_token');
    } catch (_) {
      return null;
    }
  }

  static Future<void> saveTokens(String access, String refresh) async {
    _memAccess = access;
    _memRefresh = refresh;
    if (!persistTokens) return;
    // 存储失败（如 macOS Keychain 异常）不阻塞登录：内存 token 仍可用
    try {
      await _storage.write(key: 'access_token', value: access);
      await _storage.write(key: 'refresh_token', value: refresh);
    } catch (e) {
      _logHttp('!!! token 持久化失败（内存兜底）: ${e.runtimeType}');
    }
  }

  static Future<void> clearTokens() async {
    _memAccess = null;
    _memRefresh = null;
    if (!persistTokens) return;
    // 与 saveTokens 对齐：删除失败（如 macOS Keychain 异常）不抛出中断登出，
    // 内存 token 已清空即已登出，持久层异常仅记日志。
    try {
      await _storage.delete(key: 'access_token');
      await _storage.delete(key: 'refresh_token');
    } catch (e) {
      _logHttp('!!! token 清除失败（内存已清空，视为已登出）: ${e.runtimeType}');
    }
  }

  void onSessionExpired(VoidCallback cb) => _onSessionExpired = cb;

  Future<RefreshOutcome> _tryRefresh() =>
      _refreshing ??= _doRefresh().whenComplete(() => _refreshing = null);

  Future<RefreshOutcome> _doRefresh() async {
    final rt = await _readRefreshTokenWithRetry();
    if (rt == null || rt.isEmpty) {
      // 本地没有可用的 refresh token：无法自愈，只能重新登录。
      // （读存储失败已在 _readRefreshTokenWithRetry 里兜一层，避免 Keychain
      //  抖动一次就把用户登出。）
      _logHttp('!!! 无可用 refresh token → 会话无法续期');
      return RefreshOutcome.rejected;
    }
    for (var attempt = 1; attempt <= kRefreshMaxAttempts; attempt++) {
      try {
        // 刷新请求自身标记 _retried + _noSessionExpired：若后端对失效 refresh_token
        // 也返 401，避免 onError 拦截器再次进入刷新分支 —— 那会重入 _tryRefresh()
        // 拿到「正在进行中的同一个 future」并 await 它，而该 future 正等这条 POST
        // 完成，形成自等待死锁。带上标记直接放行为普通失败。
        //
        // _noDomainFailover：刷新**禁止**换域名重试 —— 该接口会轮换并拉黑旧
        // refresh_token，第一次已成功而响应丢失时，换域名拿同一个旧 token 再刷
        // 必然 401，反而把用户登出。
        final r = await _dio.post(
          Endpoints.refresh,
          data: {'refresh_token': rt},
          options: Options(
            extra: {
              '_noSessionExpired': true,
              '_retried': true,
              '_noDomainFailover': true,
            },
          ),
        );
        final data = _unwrap(r.data);
        // 200 但正文不是标准信封（网关/WAF 页、维护页、后端改字段名）→ **不登出**：
        // 只当传输层异常，退避重试后如实报网络错误，会话留着。
        if (classifyRefreshSuccessBody(data) == RefreshOutcome.success) {
          final m = data as Map;
          await saveTokens(
            m['access_token'].toString(),
            (m['refresh_token'] as String?) ?? rt,
          );
          return RefreshOutcome.success;
        }
        _logHttp('!!! 刷新返回 2xx 但正文不含 access_token（疑似网关/契约变更）→ 按传输层异常处理，不登出');
        if (attempt == kRefreshMaxAttempts) break;
        await Future<void>.delayed(refreshBackoff(attempt));
      } catch (e) {
        final outcome = classifyRefreshError(e);
        if (outcome == RefreshOutcome.rejected) {
          _logHttp('!!! 刷新令牌被服务端拒绝 → 需要重新登录（${e.runtimeType}）');
          return RefreshOutcome.rejected;
        }
        _logHttp(
          '!!! 刷新令牌失败（第 $attempt/$kRefreshMaxAttempts 次，传输层）: ${e.runtimeType}',
        );
        if (attempt == kRefreshMaxAttempts) break;
        await Future<void>.delayed(refreshBackoff(attempt));
      }
    }
    // 全部尝试都是传输层失败 → **绝不能**据此登出：客户多半只是网络/代理抖了一下
    return RefreshOutcome.transient;
  }

  Future<String?> _readRefreshTokenWithRetry() async {
    for (var i = 0; i < 2; i++) {
      final t = await readRefreshToken();
      if (t != null && t.isNotEmpty) return t;
      if (i == 0) await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    return null;
  }

  static Future<List<String>> probeDomainLatency({
    Duration timeout = const Duration(seconds: 3),
    List<String>? bases,
  }) async {
    final list = bases ?? ServerPool.instance.all;
    final dio = Dio(
      BaseOptions(
        connectTimeout: timeout,
        receiveTimeout: timeout,
        headers: {'Accept': 'application/json', 'User-Agent': userAgent},
      ),
    );
    final ok = <({String base, int ms})>[];
    for (final base in list) {
      final sw = Stopwatch()..start();
      try {
        final r = await dio.getUri<List<int>>(
          Uri.parse('${base.replaceAll(RegExp(r'/+$'), '')}/software-config'),
          options: Options(responseType: ResponseType.bytes),
        );
        sw.stop();
        if ((r.statusCode ?? 0) == 200) {
          ok.add((base: base, ms: sw.elapsedMilliseconds));
        }
      } catch (_) {
        // 探测失败的不参与排名（会被排到已知可用的后面）
      }
    }
    ok.sort((a, b) => a.ms.compareTo(b.ms));
    dio.close(force: true);
    return [for (final e in ok) e.base];
  }

  static Future<File?>? _logFileFuture;

  static final _logQueue = BoundedLogQueue((batch) async {
    final f = await _resolveLogFile();
    if (f != null) await appendBoundedLog(f, batch);
  });

  static Future<File?> _resolveLogFile() async {
    _logFileFuture ??= () async {
      try {
        final dir = await getApplicationSupportDirectory();
        return File('${dir.path}/http.log');
      } catch (_) {
        return null;
      }
    }();
    return _logFileFuture;
  }

  static String _maskUri(Uri _) => '[URI omitted]';

  @visibleForTesting
  static Interceptor buildLogInterceptor(void Function(String) sink) =>
      InterceptorsWrapper(
        onRequest: (o, h) {
          sink('>>> request ${_maskUri(o.uri)} [body omitted]');
          h.next(o);
        },
        onResponse: (r, h) {
          sink('<<< status=${r.statusCode} [body omitted]');
          h.next(r);
        },
        onError: (e, h) {
          sink(
            '!!! type=${e.type.name} status=${e.response?.statusCode} '
            '[error and body omitted]',
          );
          h.next(e);
        },
      );

  static void _logHttp(String line) {
    if (kIsWeb) return;
    _logQueue.add('[${DateTime.now().toIso8601String()}] $line\n');
  }

  // ---------- 统一解包 ----------
  static dynamic _unwrap(dynamic body) {
    if (body is Map && body['success'] == false) {
      final msg = body['message'] ?? body['error'] ?? body['detail'];
      throw ApiException(msg?.toString() ?? '请求失败，请稍后重试');
    }
    if (body is Map && body['success'] == true && body.containsKey('data')) {
      return body['data'];
    }
    // 兼容 success 缺失但带 data 的信封 / XBoard 原始返回
    if (body is Map && body.containsKey('data')) return body['data'];
    return body;
  }

  Future<dynamic> get(
    String path, {
    Map<String, dynamic>? query,
    Map<String, dynamic>? extra,
  }) async {
    final r = await _dio.get(
      path,
      queryParameters: query,
      options: Options(extra: extra),
    );
    return _unwrap(r.data);
  }

  Future<dynamic> post(
    String path, {
    Object? data,
    bool raw = false,
    Map<String, dynamic>? extra,
  }) async {
    final r = await _dio.post(
      path,
      data: data,
      options: Options(extra: extra),
    );
    return raw ? r.data : _unwrap(r.data);
  }

  Future<dynamic> put(String path, {Object? data}) async {
    final r = await _dio.put(path, data: data);
    return _unwrap(r.data);
  }

  Future<dynamic> delete(String path, {Object? data}) async {
    final r = await _dio.delete(path, data: data);
    return _unwrap(r.data);
  }

  Future<String> fetchText(String url, {String? ua}) async {
    final r = await _dio.getUri<List<int>>(
      Uri.parse(url),
      options: Options(
        responseType: ResponseType.bytes,
        headers: {'Accept': '*/*'},
        extra: {if (ua != null && ua.trim().isNotEmpty) '_ua': ua.trim()},
      ),
    );
    final bytes = r.data ?? const <int>[];
    return utf8.decode(_maybeDecompress(bytes), allowMalformed: true);
  }

  static List<int> _maybeDecompress(List<int> bytes) {
    if (bytes.length >= 2 && bytes[0] == 0x1f && bytes[1] == 0x8b) {
      try {
        return gzip.decode(bytes);
      } catch (_) {}
    }
    if (bytes.length >= 2 && bytes[0] == 0x78) {
      try {
        return zlib.decode(bytes);
      } catch (_) {}
    }
    if (bytes.length >= 4 &&
        bytes[0] == 0x50 &&
        bytes[1] == 0x4b &&
        bytes[2] == 0x03 &&
        bytes[3] == 0x04) {
      throw ApiException('订阅返回的是 zip 压缩包，请在服务端改为直接返回 Clash 配置');
    }
    return bytes;
  }

  /// 该错误是否表示「服务器不可用」（连接失败 / 网关或服务端异常 / 接口不存在），
  /// 而不是账号或密码问题 —— 登录失败时据此提示用户换一台服务器。
  static bool isServerUnavailable(Object e) {
    if (ServerPool.isConnectionFailure(e)) return true;
    if (e is DioException) {
      final code = e.response?.statusCode;
      return code != null && (code == 404 || code >= 500);
    }
    return false;
  }

  // ---------- 错误归一化 ----------
  static String errorMsg(Object e) {
    if (e is ApiException) return e.message;
    if (e is DioException) {
      final d = e.response?.data;
      if (d is Map) {
        final msg = d['message'] ?? d['detail'] ?? d['error'];
        if (msg != null && msg.toString().isNotEmpty) return msg.toString();
      }
      if (d is String && d.isNotEmpty) {
        // 只在正文像「一句给人看的错误信息」时透出：短、且不是 HTML。
        // 网关/WAF/运营商的拦截页原样塞进提示框客户既看不懂，还会被
        // subscription_service 的关键词判据误用（把正在用的连接断开、清空节点）。
        final s = d.trim();
        final looksHtml =
            s.startsWith('<') ||
            s.contains('<html') ||
            s.contains('<!DOCTYPE') ||
            s.contains('<body');
        if (!looksHtml && s.length <= 200) return s;
      }
      switch (e.type) {
        case DioExceptionType.connectionTimeout:
        case DioExceptionType.connectionError:
          return '网络连接失败，请检查网络后重试';
        case DioExceptionType.receiveTimeout:
          return '服务器响应超时，请稍后重试';
        case DioExceptionType.sendTimeout:
          return '发送请求超时，请稍后重试';
        case DioExceptionType.cancel:
          return '请求已取消';
        default:
          final code = e.response?.statusCode;
          if (code == 401) return '登录已过期，请重新登录';
          if (code == 403) return '没有权限执行此操作';
          if (code == 404) return '请求的资源不存在';
          if (code == 429) return '操作过于频繁，请稍后再试';
          if (code == 500) return '服务器开小差了，请稍后重试';
          return '请求失败（${code ?? '未知'}）';
      }
    }
    if (e is FormatException) return '数据解析失败';
    return e.toString();
  }
}

class ApiException implements Exception {
  final String message;
  ApiException(this.message);

  @override
  String toString() => message;
}
