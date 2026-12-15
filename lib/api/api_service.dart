import 'dart:convert';
import 'package:dio/dio.dart';

import '../utils/encrypt.dart';
import '../utils/logger.dart';
import '../utils/storage.dart';
import '../session/cookie.dart';
import '../session/account.dart';
import '../platform.dart';
import '../models/user.dart';

class HeadersManager {
  static const _brand = 'google';
  static const _deviceModel = 'Pixel 9 Pro';
  static const _systemVersion = '16';
  static const _buildNumber = '1610';
  static const _incremental = '14624737'; // ro.build.version.incremental
  static const _systemHttpAgent = 'Dalvik/2.1.0 (Linux; U; Android 16; Pixel 9 Pro Build/BP4A.260205.002)';

  static const _cxProductId = '3';
  static const _cxVersion = '6.7.4';
  static const _cxVersionCode = '10940';
  static const _cxApiVersion = '314';

  static final _uniqueId = ApiService.uniqueId;

  static late String _cxUserAgent;

  static late Map<String, String> _cxHeaders;

  // ── 雨课堂请求头 ────────────────────────────────────────────────
  //
  // 我们的会话来自 `/api/v3/user/login/app`（app 登录），所以整条链路
  // 必须用 app 头，不能换成 web 头（web 头只对 web 登录的 sessionid 有效）。
  //
  // 2026-11 雨课堂收紧校验后，app 头新增两个硬要求：
  //   1. `deviceCode` / `device-code`：官方客户端必带，缺了部分接口直接拒绝
  //   2. UA 里的 `yuketang/<版本>` 要与官方当前版本一致（官方 1.3.7）
  // 这两点缺失时症状就是「能登录、能看课，但签到一直被拒」。
  static const _rcVersion = '1.3.7';

  static const _rcDeviceCode = 'a1b2c3d4e5f60718293a4b5c6d7e8f90';

  // UA 与下面的 brand/systemversion 必须指向同一台设备，
  // 不一致（Pixel 7 / Android 13 vs Pixel 9 Pro / Android 16）会被风控
  // 当成伪造客户端，直接 50070 / 400。
  static const _rcAppUA = 'Mozilla/5.0 (Linux; Android $_systemVersion; '
      '$_deviceModel Build/BP4A.260205.002) '
      'AppleWebKit/537.36 (KHTML, like Gecko) Chrome/119.0.0.0 '
      'Mobile Safari/537.36 yuketang/$_rcVersion';

  static final Map<String, String> _rcHeaders = {
    'user-agent': _rcAppUA,
    'brand': '$_brand $_deviceModel',
    'uuid': '',
    'buildnumber': _buildNumber,
    'xtua': 'client=app&tag=$_rcVersion&platform=Android',
    'systemversion': _systemVersion,
    'incremental': _incremental,
    'accept': 'application/json',
    'isphysicaldevice': 'true',
    'xtbz': 'ykt',
    'x-client': 'app',
    // 2026-12-11 雨课堂修复动态码校验时新增的两个必需头：
    // 缺少 x-app-flow / version 时 /api/v3/app/scan 返回 51203
    // 「请升级到最新版本后或前往微信扫码签到」，checkin 也一律 50070。
    'x-app-flow': 'v3',
    'version': _rcVersion,
    'deviceCode': _rcDeviceCode,
    'device-code': _rcDeviceCode,
  };

  /// 雨课堂请求头。
  ///
  /// 保留函数形式：将来若某个端点确实只吃 web 头（例如网页端专用接口），
  /// 在这里按 `pathOrUrl` 分流即可，调用方不用改。
  static Map<String, String> rcHeadersFor(String pathOrUrl, {String? domain}) {
    return Map<String, String>.from(_rcHeaders);
  }

  static Future<void> updateChaoxingHeaders() async {
    // 内测版：@Azeroth
    // 正式版：@Kalimdor
    final userAgentTemp = '(device:$_deviceModel) Language/zh_CN com.chaoxing.mobile/ChaoXingStudy_${_cxProductId}_${_cxVersion}_android_phone_${_cxVersionCode}_$_cxApiVersion (@Kalimdor)_$_uniqueId';
    final schild = EncryptionUtil.md5Hash('(schild:${Constant.schildSalt}) $userAgentTemp');
    _cxUserAgent = '$_systemHttpAgent (schild:$schild) $userAgentTemp';

    _cxHeaders = {
      'User-Agent': _cxUserAgent,
      'Accept-Language': 'zh_CN',
      'Connection': 'keep-alive',
      'Accept-Encoding': 'gzip',
      'content-type': 'application/x-www-form-urlencoded'
      // 'X-Requested-With': 'com.chaoxing.mobile'
    };
  }

  static Map<String, String> get chaoxingHeaders => Map.unmodifiable(_cxHeaders);

  static Map<String, String> get rainClassroomHeaders => Map.unmodifiable(_rcHeaders);
}

class DioLoggerInterceptor extends Interceptor {
  static const Set<String> _maskRequestKeys = {
    'uname', 'to', 'phoneNumber', 'password', 'code', 'logininfo', 'uid', 'objectId', 'address', 'latitude', 'longitude', 'currentFaceId'
  };

  static const Set<String> _maskResponsePaths = {
    // 'msg.schoolname',
    'msg.uname',
    'msg.fullpinyin',
    'msg.simplepinyin',
    'msg.name',
    'msg.phone',
    'msg.puid',
    'msg.nick',
    'msg.dept',
    // 'msg.unitConfigInfos.uname',
    // 'msg.unitConfigInfos.schoolname',
    'msg.accountInfo.imAccount.uid',
    'msg.accountInfo.imAccount.username',
    'msg.accountInfo.imAccount.password',
    'msg.accountInfo.cx_fanya.cxid',
    'data.user_profile.name',
    'data.user_profile.phone_number',
    // 'data.user_profile.school',
    'data.user_profile.school_number',
    'data.user_profile.nickname',
    'data.user_profile.user_id',
    'data.id',
    'data.name',
    // 'data.school',
    'data.schoolNumber',
    'data.lessonToken',
    'data.token',
    '_token'
  };

  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    logger.i('${options.method} ${_redactUri(options.uri)}');
    if (options.data != null) {
      logger.d('Body: ${_format(_redactRequest(options.data))}');
    }
    handler.next(options);
  }

  @override
  void onResponse(Response response, ResponseInterceptorHandler handler) {
    final options = response.requestOptions;
    logger.i('${response.statusCode} ${options.method} ${_redactUri(options.uri)}');
    final data = response.data;

    // 任何响应带 set-auth 都捕获（不只是 checkIn 成功那一次）。
    // 同一个 token 会按多个可能的 uid 键归档：登录响应 data.id 与
    // user_info 的 user_profile.user_id 未必是同一个值，只存一个键
    // 就会出现「存了 token 但 bearerToken 查不到」→ 接口继续 401。
    try {
      final auth = response.headers.value('set-auth');
      final path = options.uri.path;
      if (auth != null && auth.isNotEmpty) {
        final ids = <String>{};
        final key = options.extra['userId']?.toString() ?? '';
        final uid = key.contains(':') ? key.split(':').last : key;
        if (uid.isNotEmpty) ids.add(uid);
        if (data is Map) {
          final inner = data['data'];
          if (inner is Map) {
            for (final k in const ['id', 'user_id', 'userId']) {
              final v = inner[k]?.toString() ?? '';
              if (v.isNotEmpty) ids.add(v);
            }
            final up = inner['user_profile'];
            if (up is Map) {
              for (final k in const ['user_id', 'id']) {
                final v = up[k]?.toString() ?? '';
                if (v.isNotEmpty) ids.add(v);
              }
            }
          }
        }
        for (final id in ids) {
          ApiService.rainAuth[id] = auth;
        }
        if (path.contains('login') || path.contains('checkin') || ids.isEmpty) {
          logger.i('set-auth 捕获: path=$path ids=$ids');
        }
      } else if (path.contains('login') || path.contains('checkin')) {
        // 登录/签到响应没有 set-auth 头——说明这个接口不下发授权 token，
        // 后续鉴权 GET 的 401 就源于此，日志里能一眼看出
        logger.i('响应无 set-auth: $path');
      }
    } catch (_) {}

    // 跳过二进制
    if (data != null && data is! List<int>) {
      logger.d('Body: ${_format(_redactResponse(data))}');
    }
    handler.next(response);
  }

  @override
  void onError(DioException err, ErrorInterceptorHandler handler) {
    logger.e(
      '✗ ${err.response?.statusCode ?? '-'} ${err.requestOptions.method} '
      '${_redactUri(err.requestOptions.uri)}',
      error: err
    );
    final data = err.response?.data;
    if (data != null && data is! List<int>) {
      logger.d('Error body: ${_format(_redactResponse(data))}');
    }
    handler.next(err);
  }

  static dynamic _redactRequest(dynamic data) {
    if (data is Map) {
      return data.map((key, value) {
        if (_maskRequestKeys.contains(key.toString())) {
          return MapEntry(key, '*');
        }
        return MapEntry(key, _redactRequest(value));
      });
    }
    if (data is List) {
      return data.map(_redactRequest).toList();
    }
    if (data is FormData) {
      final map = <String, dynamic>{};
      for (final e in data.fields) {
        map[e.key] = _maskRequestKeys.contains(e.key) ? '*' : e.value;
      }
      for (final e in data.files) {
        map[e.key] = '<file>';
      }
      return map;
    }
    return data;
  }

  static dynamic _redactResponse(dynamic data, [String prefix = '']) {
    if (data is String) {
      try {
        final decoded = jsonDecode(data);
        if (decoded is Map || decoded is List) {
          return jsonEncode(_redactResponse(decoded, prefix));
        }
      } catch (_) {}
      return data;
    }
    if (data is Map) {
      return data.map((key, value) {
        final k = key.toString();
        final path = prefix.isEmpty ? k : '$prefix.$k';
        if (_maskResponsePaths.contains(path)) {
          return MapEntry(key, '*');
        }
        return MapEntry(key, _redactResponse(value, path));
      });
    }
    if (data is List) {
      return data.map((e) => _redactResponse(e, prefix)).toList();
    }
    return data;
  }

  static String _redactUri(Uri uri) {
    final q = uri.queryParameters.map((k, v) =>
        MapEntry(k, _maskRequestKeys.contains(k) ? '*' : v));
    return uri.replace(queryParameters: q).toString();
  }

  static String _format(dynamic data) {
    if (data is Map || data is List) {
      try {
        return jsonEncode(data);
      } catch (_) {
        return data.toString();
      }
    }
    return data.toString();
  }
}



class ApiService {
  static late Dio _dio;
  static void Function()? onPlatformChange;

  /// 运行时捕获的雨课堂授权 token（uid -> token）。
  ///
  /// 2026-12 起 /api/v3 的鉴权接口（location-checkin/eligibility、
  /// checkin/detail、checkin-list 等）必须带 Authorization，不带会被
  /// 网关直接 401（空包）。而 token 不是只有 checkin 成功时才下发——
  /// 登录和其它接口的 `set-auth` 响应头也会给。
  /// 以前只在 checkIn 成功那一次读 set-auth，登录拿到的 token 直接丢了，
  /// 于是「未签上」时所有查详情/查资格的接口全 401。
  /// 现在拦截器把每个响应的 set-auth 都按 uid 存下来，全局可用。
  static final Map<String, String> rainAuth = {};

  static const _uniqueIdKey = 'app_unique_id';

  /// 获取当前设备唯一标识（伪）
  static String get uniqueId {
    late String uniqueId;
    final prefs = StorageManager.prefs;
    if (prefs.containsKey(_uniqueIdKey)){
      uniqueId = prefs.getString(_uniqueIdKey)!;
    } else {
      uniqueId = EncryptionUtil.getUniqueId();
      prefs.setString(_uniqueIdKey, uniqueId);
    }
    return uniqueId;
  }

  /// 获取雨课堂服务器对应的 baseUrl
  static const serverBaseUrlMap = {
    RainClassroomServerType.yuketang: 'https://www.yuketang.cn',
    RainClassroomServerType.pro: 'https://pro.yuketang.cn',
    RainClassroomServerType.changjiang: 'https://changjiang.yuketang.cn',
    RainClassroomServerType.huanghe: 'https://huanghe.yuketang.cn'
  };


  // 初始化平台变化回调函数
  static void _setupPlatformChangeCallback() {
    onPlatformChange = () async {
      if (PlatformManager().isChaoxing) {
        _dio.options.baseUrl = '';
        // 请求头统一由 sendRequest 按平台/账号拼接。
        // 不能再写进 BaseOptions：Dio 会把它复制进每个请求，
        // overrideBaseHeaders 的纯 web 头会被残留的 app 头污染
        // （x-client: app + desktop UA 混用 → 网关 401）。
        _dio.options.headers = const {};
      } else if (PlatformManager().isRainClassroom) {
        _dio.options.baseUrl = serverBaseUrlMap[PlatformManager().currentServer]!;
        _dio.options.headers = const {};
      }
    };
  }

  static Future<void> initialize() async {
    await HeadersManager.updateChaoxingHeaders();
    
    _dio = Dio(BaseOptions(
      connectTimeout: const Duration(seconds: 3),
      receiveTimeout: const Duration(seconds: 10),
      sendTimeout: const Duration(seconds: 10),
      followRedirects: false,
      validateStatus: (status) => status != null && status >= 200 && status < 400
      // contentType: Headers.formUrlEncodedContentType, // application/x-www-form-urlencoded
      // headers: HeadersManager.chaoxingHeaders,
    ));

    /*
    // 初始化平台变化回调
    (_dio.httpClientAdapter as IOHttpClientAdapter).createHttpClient = () {
      final client = HttpClient();
      client.userAgent = HeadersManager._cxUserAgent;
      return client;
    }; // dio 自动重定向会使用默认的 User-Agent
    // 似乎无法在初始化结束后进行更改
     */
    _setupPlatformChangeCallback();

    _dio.interceptors.add(CookieInterceptor());

    _dio.interceptors.add(DioLoggerInterceptor());
  }

  /// 解析请求所属账号（用于决定平台、baseUrl、请求头）
  ///
  /// - `userId == null`：未指定，按当前浏览账号
  /// - `userId == ''`：登录/匿名请求，按全局平台（PlatformManager），
  ///   不能回落到当前账号，否则雨课堂登录会被套上学习通的域名和请求头
  /// - 其他：按账号 id
  static User? _userFor(String? userId) {
    if (userId == null) return AccountManager.currentUser;
    if (userId.isEmpty) return null;
    if (userId.contains(':')) return AccountManager.getAccountByKey(userId);
    return AccountManager.getAccountById(userId);
  }

  /// 从「平台:uid」键里直接判断平台，账号对象没取到也不会退回全局平台
  static bool? _platformFromKey(String? id) {
    if (id == null) return null;
    final index = id.indexOf(':');
    if (index <= 0) return null;
    final platform = id.substring(0, index);
    if (platform == 'rainClassroom') return true;
    if (platform == 'chaoxing') return false;
    return null;
  }

  /// 该请求是否走雨课堂（双平台并行时按账号判断，而不是全局当前平台）
  static bool _isRainRequest(User? user, String? rawId) =>
      user?.isRainClassroom ??
      _platformFromKey(rawId) ??
      PlatformManager().isRainClassroom;

  /// 雨课堂接口用相对路径，这里补全主机；学习通接口本身都是绝对地址
  static String _absoluteUrl(String url, bool rain, User? user) {
    if (!rain) return url;
    if (url.startsWith('http')) return url;
    final host = serverHostOf(user);
    return '$host$url';
  }

  /// 账号自己的雨课堂服务器；老账号没记服务器时退回全局设置
  static String serverHostOf(User? user) {
    final name = user?.server ?? '';
    for (final entry in serverBaseUrlMap.entries) {
      if (entry.key.name == name) return entry.value;
    }
    return serverBaseUrlMap[PlatformManager().currentServer]!;
  }

  /// 取请求的 origin（scheme://host），用于拼同源 Referer。
  static String _domainOf(String url) {
    final u = Uri.tryParse(url);
    if (u == null || u.host.isEmpty) return 'https://www.yuketang.cn';
    return '${u.scheme}://${u.host}';
  }

  /// 发送 HTTP 请求
  static Future<Response?> sendRequest(
      String url,
      {
        String method = 'GET',
        Map<String, String>? params,
        Map<String, String>? headers,
        dynamic body,
        ResponseType responseType = ResponseType.json,
        int? receiveTimeoutSeconds,
        bool allowRedirects = true,
        String? userId,
        bool overrideBaseHeaders = false
      }
      ) async {
    try {
      final requestUser = _userFor(userId);
      final rain = _isRainRequest(requestUser, userId);
      final finalUrl = _absoluteUrl(url, rain, requestUser);

      final baseHeaders = rain
          ? HeadersManager.rcHeadersFor(url, domain: _domainOf(finalUrl))
          : HeadersManager.chaoxingHeaders;
      final mergedHeaders = <String, String>{
        // overrideBaseHeaders：完全用调用方给的头，不带 app 头那套
        // （x-client / deviceCode / brand…）。web 会话接口需要纯 Referer 头。
        if (!overrideBaseHeaders) ...baseHeaders,
        ...?headers,
      };

      final options = Options(
        method: method,
        headers: mergedHeaders,
        responseType: responseType,
        receiveTimeout: Duration(seconds: receiveTimeoutSeconds ?? 10),
        // Cookie 按「平台:uid」分桶，避免两个平台 uid 相同时串用登录态
        extra: {
          'userId': requestUser?.requestKey ??
              userId ??
              AccountManager.currentSessionId
        }
      );

      var response = await _dio.request(finalUrl, queryParameters: params, data: body, options: options);

      if (allowRedirects) {
        int redirectCount = 0;
        const maxRedirects = 3;
        
        while (redirectCount < maxRedirects) {
          var locationUrl = response.headers['location']?.first;
          if (locationUrl == null) break;
          
          // 只有路径
          if (!locationUrl.startsWith('http')){
            final uri = response.realUri;
            final baseUri = '${uri.scheme}://${uri.host}${uri.hasPort ? ':${uri.port}' : ''}';
            locationUrl = baseUri + locationUrl;
          }
          
          response = await _dio.get(locationUrl, options: options);
          redirectCount++;
        }
      }

      if (options.responseType == ResponseType.json) {
        if (response.data is String) {
          response.data = jsonDecode(response.data);
        }
      } // dio 的 json 解析有问题

      return response;
    } catch (e, stackTrace) {
      logger.e('HTTP Exception [$url]: $e\n$stackTrace');
    }
    return null;
  }

  /// 并发用户请求
  static Future<List<T?>> sendForEachUser<T>(
      List<User> users,
      Future<T?> Function(User user) apiFunction,
      ) async {
    if (users.isEmpty) {
      return [];
    }

    final futures = users.map((user) async {
      try {
        return await apiFunction(user);
      } catch (e) {
        logger.e('用户 ${user.name} 请求失败: $e');
        return null;
      }
    }).toList();

    return await Future.wait(futures);
  }
}

abstract class Api {
  final User? user;

  Api([User? user]) : user = user ?? AccountManager.currentUser;
}
