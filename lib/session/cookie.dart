import 'dart:convert';
import 'package:dio/dio.dart';
import 'package:cookie_jar/cookie_jar.dart';

import '../api/api_service.dart';
import '../api/login.dart';
import '../models/user.dart';
import 'account.dart';
import '../platform.dart';
import '../utils/storage.dart';
import '../utils/logger.dart';

class CookieInterceptor extends Interceptor {
  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) async {
    if (options.headers['Cookie'] == null) {
      final uri = options.uri;
      List<Cookie> cookies = [];
      final String? userId = options.extra['userId'];

      if (userId != null) {
        CookieJar? cookieJar = userId.isEmpty ?
        CookieManager.tempCookieJar : CookieManager.getCookieJarForUser(userId);

        if (cookieJar != null) {
          cookies = await cookieJar.loadForRequest(uri);
        }

        if (cookies.isNotEmpty) {
          final cookieStr = cookies.map((c) => '${c.name}=${c.value}').join('; ');
          options.headers['Cookie'] = cookieStr;

          final requestUser = userId == null
              ? null
              : AccountManager.getAccountById(userId);
          final rain = requestUser?.isRainClassroom ??
              PlatformManager().isRainClassroom;
          if (rain) {
            final cookieMap = Map.fromEntries(cookies.map((c) => MapEntry(c.name, c.value)));
            options.headers['x-csrftoken'] = cookieMap['csrftoken'];
            options.headers['x-uid'] = userId;
            options.headers['sessionid'] = cookieMap['sessionid'];
          }
        }
      }
    }

    handler.next(options);
  }

  @override
  void onResponse(Response response, ResponseInterceptorHandler handler) async {
    final setCookieHeaders = response.headers['set-cookie'];
    if (setCookieHeaders != null) {
      List<Cookie> cookies = [];
      for (var header in setCookieHeaders) {
        try {
          cookies.add(Cookie.fromSetCookieValue(header));
        } catch (e) {
          // sso_schooltime 存在非法字符 解析器存在问题
          logger.w('忽略错误Cookie: $header');
        }
      }

      final String? userId = response.requestOptions.extra['userId'];

      if (userId != null) {
        if (userId.isEmpty) {
          await CookieManager._tempCookieJar.saveFromResponse(response.realUri, cookies);
        } else {
          CookieJar? cookieJar = CookieManager.getCookieJarForUser(userId);

          if (cookieJar != null) {
            await cookieJar.saveFromResponse(response.realUri, cookies);
            CookieManager._saveCookiesToStorage(userId, cookieJar);
          }
        }
      }
    }
    handler.next(response);
  }
}

class CookieManager {
  /// 按账号所属平台给出 Cookie 域；拿不到账号时退回全局平台
  static Uri domainUriFor(User? user) {
    final rain = user?.isRainClassroom ?? PlatformManager().isRainClassroom;
    return rain
        ? Uri.parse(ApiService.serverBaseUrlMap[PlatformManager().currentServer]!)
        : Uri.parse('https://.chaoxing.com');
  }

  static Uri get domainUri => domainUriFor(AccountManager.currentUser);
  static final Map<String, CookieJar> _userCookieJars = {};
  static final CookieJar _tempCookieJar = CookieJar(); // 临时保存登录的 Cookie
  static CookieJar get tempCookieJar => _tempCookieJar;

  static int _refreshCounts = 0; // 只为每个平台刷新一次

  static Future<void> initialize() async {
    await loadAllCookies();
  }

  static Future<void> loadAllCookies() async {
    // 获取所有账号并预加载 CookieJar
    final accounts = AccountManager.allAccounts;
    if (accounts.isEmpty) {
      return;
    }

    await Future.wait(
      accounts.map((user) async {
        try {
          final cookieJar = CookieJar();
          _userCookieJars[user.uid] = cookieJar;
          await _loadCookiesForUser(user.uid, cookieJar);
        } catch (e) {
          logger.e('预加载账号 ${user.uid} 的 CookieJar 失败：$e');
        }
      }),
    );

    if (_refreshCounts < 2) {
      await _refreshAccounts();
    }
  }

  /// 刷新所有账号的Cookie和用户信息（按平台分别调用各自的接口）
  static Future<void> _refreshAccounts() async {
    _refreshCounts++;
    final accounts = AccountManager.allAccounts;
    if (accounts.isEmpty) return;

    int successCount = 0;
    int failCount = 0;

    Future<void> refreshGroup(List<User> group, bool rain) async {
      if (group.isEmpty) return;
      final results = await ApiService.sendForEachUser<User?>(
        group,
        (user) => rain
            ? RCLoginApi(user).getUserInfo()
            : CXLoginApi(user).getUserInfo(),
      );
      for (var i = 0; i < group.length; i++) {
        final user = results[i];
        if (user != null) {
          await AccountManager.addAccount(user);
          successCount++;
        } else {
          group[i].setStatus(false);
          failCount++;
        }
      }
    }

    await refreshGroup(accounts.where((u) => !u.isRainClassroom).toList(), false);
    await refreshGroup(accounts.where((u) => u.isRainClassroom).toList(), true);

    if (successCount > 0 || failCount > 0) {
      logger.i('账号刷新完成：成功 $successCount 个，失败 $failCount 个');
    }
  }

  /// 从内存中获取用户 CookieJar
  static CookieJar? getCookieJarForUser(String userId) {
    return _userCookieJars[userId];
  }

  /// 加载用户的 Cookie
  static Future<void> _loadCookiesForUser(String userId, CookieJar cookieJar) async {
    final uri = domainUriFor(AccountManager.getAccountById(userId));
    final String? cookiesJson = StorageManager.prefs.getString('cookies_$userId');
    if (cookiesJson == null) return;

    try {
      final List<dynamic> cookiesData = json.decode(cookiesJson);
      final List<Cookie> cookies = [];
      
      for (var cookieData in cookiesData) {
        final cookie = Cookie(cookieData['name'], cookieData['value']);
        cookie.domain = cookieData['domain'];
        cookie.path = cookieData['path'] ?? '/';
        cookie.secure = cookieData['secure'] ?? false;
        cookie.httpOnly = cookieData['httpOnly'] ?? false;
        
        cookies.add(cookie);
      }
      await cookieJar.saveFromResponse(uri, cookies);
    } catch (e) {
      logger.e('用户 $userId 的 Cookie 加载失败：$e');
    }
  }

  /// 将 CookieJar 保存到存储
  static Future<void> _saveCookiesToStorage(String userId, CookieJar jar) async {
    final uri = domainUriFor(AccountManager.getAccountById(userId));
    await _saveCookiesToStorageWithUri(userId, jar, uri);
  }

  static Future<void> _saveCookiesToStorageWithUri(
      String userId, CookieJar jar, Uri uri) async {
    final cookies = await jar.loadForRequest(uri);
    final List<Map<String, dynamic>> cookiesData = [];
    for (var cookie in cookies) {
      cookiesData.add({
        'name': cookie.name,
        'value': cookie.value,
        'domain': cookie.domain,
        'path': cookie.path ?? '/',
        'secure': cookie.secure,
        'httpOnly': cookie.httpOnly
      });
    }

    await StorageManager.prefs.setString('cookies_$userId', json.encode(cookiesData));
  }

  /// 清除指定用户的所有 Cookie
  static Future<void> clearCookiesForUser(String userId) async {
    _userCookieJars.remove(userId);
    await StorageManager.prefs.remove('cookies_$userId');
  }

  /// 登录过程中的临时 Cookie 域。
  ///
  /// 必须按**全局平台**（用户当前选的登录平台）判断，不能按当前浏览账号：
  /// 否则在学习通账号下登录雨课堂时，临时 Cookie 会被存到学习通域，登录直接失效。
  static Uri get loginDomainUri => PlatformManager().isRainClassroom
      ? Uri.parse(
          ApiService.serverBaseUrlMap[PlatformManager().currentServer]!)
      : Uri.parse('https://.chaoxing.com');

  /// 临时Cookie保存到账号
  static Future<void> saveTempCookies(String userId) async {
    final uri = loginDomainUri;
    final tempCookies = await _tempCookieJar.loadForRequest(uri);
    if (tempCookies.isEmpty) return;
    // 复制一份CookieJar
    final newCookieJar = CookieJar();
    await newCookieJar.saveFromResponse(uri, tempCookies);

    _userCookieJars[userId] = newCookieJar;
    await _saveCookiesToStorageWithUri(userId, newCookieJar, uri);
    await _tempCookieJar.deleteAll();
  }
}