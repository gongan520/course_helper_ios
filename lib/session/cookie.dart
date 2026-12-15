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
      final String? accountKey = options.extra['userId'];

      if (accountKey != null) {
        CookieJar? cookieJar = accountKey.isEmpty
            ? CookieManager.tempCookieJar
            : CookieManager.getCookieJarForUser(accountKey);

        if (cookieJar != null) {
          cookies = await cookieJar.loadForRequest(uri);
        }

        if (cookies.isNotEmpty) {
          final cookieStr = cookies.map((c) => '${c.name}=${c.value}').join('; ');
          options.headers['Cookie'] = cookieStr;

          final requestUser = accountKey.isEmpty
              ? null
              : AccountManager.getAccountByKey(accountKey);
          final rain = requestUser?.isRainClassroom ??
              PlatformManager().isRainClassroom;
          if (rain) {
            final cookieMap = Map.fromEntries(cookies.map((c) => MapEntry(c.name, c.value)));
            final csrf = cookieMap['csrftoken'];
            if (csrf != null && csrf.isNotEmpty) {
              options.headers['x-csrftoken'] = csrf;
            }
            // x-uid 必须是真实 uid，不能带平台前缀；
            // 找不到账号（登录流程）时干脆不发，避免把「chaoxing:」这类键发出去
            final uid = requestUser?.uid;
            if (uid != null && uid.isNotEmpty) {
              options.headers['x-uid'] = uid;
            }
            final sid = cookieMap['sessionid'];
            if (sid != null && sid.isNotEmpty) {
              options.headers['sessionid'] = sid;
            }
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
        ? Uri.parse(ApiService.serverHostOf(user))
        : Uri.parse('https://.chaoxing.com');
  }

  static Uri get domainUri => domainUriFor(AccountManager.currentUser);
  static final Map<String, CookieJar> _userCookieJars = {};
  static final CookieJar _tempCookieJar = CookieJar(); // 临时保存登录的 Cookie
  static CookieJar get tempCookieJar => _tempCookieJar;

  static int _refreshCounts = 0; // 只为每个平台刷新一次
  static final Map<String, int> _refreshFails = {};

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
          _userCookieJars[user.requestKey] = cookieJar;
          await _loadCookiesForUser(user.requestKey, cookieJar, user);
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
        final key = group[i].requestKey;
        if (user != null) {
          _refreshFails.remove(key);
          await AccountManager.addAccount(user);
          successCount++;
        } else {
          // 单次网络抖动不算失效：连续两次失败才标记为过期
          final fails = (_refreshFails[key] ?? 0) + 1;
          _refreshFails[key] = fails;
          if (fails >= 2) group[i].setStatus(false);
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
  static Future<void> _loadCookiesForUser(
      String accountKey, CookieJar cookieJar, User user) async {
    final uri = domainUriFor(user);
    // 旧版本按纯 uid 存，第一次读不到新键时迁移
    var cookiesJson = StorageManager.prefs.getString('cookies_$accountKey');
    cookiesJson ??= StorageManager.prefs.getString('cookies_${user.uid}');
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
      logger.e('用户 $accountKey 的 Cookie 加载失败：$e');
    }
  }

  /// 将 CookieJar 保存到存储
  static Future<void> _saveCookiesToStorage(
      String accountKey, CookieJar jar) async {
    final account = AccountManager.getAccountByKey(accountKey);
    final uri = domainUriFor(account);
    await _saveCookiesToStorageWithUri(accountKey, jar, uri);
  }

  static Future<void> _saveCookiesToStorageWithUri(
      String accountKey, CookieJar jar, Uri uri) async {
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

    await StorageManager.prefs.setString(
        'cookies_$accountKey', json.encode(cookiesData));
  }

  /// 清除指定用户的所有 Cookie
  static Future<void> clearCookiesForUser(String accountKey) async {
    _userCookieJars.remove(accountKey);
    await StorageManager.prefs.remove('cookies_$accountKey');
  }

  /// 登录过程中的临时 Cookie 域。
  ///
  /// 必须按**全局平台**（用户当前选的登录平台）判断，不能按当前浏览账号：
  /// 否则在学习通账号下登录雨课堂时，临时 Cookie 会被存到学习通域，登录直接失效。
  static Uri get loginDomainUri => PlatformManager().isRainClassroom
      ? Uri.parse(
          ApiService.serverBaseUrlMap[PlatformManager().currentServer]!)
      : Uri.parse('https://.chaoxing.com');

  /// 清空登录过程中的临时 Cookie。
  ///
  /// 登录失败时也必须清：残留的上一账号 sessionid 会让下一次登录
  /// 被服务端当成那个账号，造成串号。
  static Future<void> clearTempCookies() async {
    await _tempCookieJar.deleteAll();
  }

  /// 临时Cookie保存到账号
  static Future<void> saveTempCookies(String accountKey) async {
    final uri = loginDomainUri;
    final tempCookies = await _tempCookieJar.loadForRequest(uri);
    if (tempCookies.isEmpty) return;
    // 复制一份CookieJar
    final newCookieJar = CookieJar();
    await newCookieJar.saveFromResponse(uri, tempCookies);

    _userCookieJars[accountKey] = newCookieJar;
    await _saveCookiesToStorageWithUri(accountKey, newCookieJar, uri);
    await _tempCookieJar.deleteAll();
  }
}