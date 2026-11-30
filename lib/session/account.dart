import 'dart:async';
import 'dart:convert';
import '../models/user.dart';
import '../platform.dart';
import 'cookie.dart';
import '../push/easemob.dart';
import '../utils/storage.dart';

class AccountChangeNotifier {
  static final AccountChangeNotifier _instance = AccountChangeNotifier._internal();
  factory AccountChangeNotifier() => _instance;
  AccountChangeNotifier._internal();

  final StreamController<void> _controller = StreamController.broadcast();

  Stream<void> get accountChanges => _controller.stream;

  void notifyAccountChanged() {
    _controller.add(null);
  }
}

/// 统一的账户管理器
class AccountManager {
  static const _chaoxingSessionKey = 'chaoxing_current_session';
  static const _rainClassroomSessionKey = 'rainclassroom_current_session';
  static const _chaoxingAccountsKey = 'chaoxing_accounts';
  static const _rainClassroomAccountsKey = 'rainclassroom_accounts';
  static const _mergedSessionKey = 'current_session_merged';

  /// 双平台并行后不再按“当前平台”分库，统一用一个会话键；
  /// 旧键只用于一次性迁移。
  static String get _sessionKey => _mergedSessionKey;

  static List<User> _accounts = [];
  static String? _currentSessionId;

  /// 获取所有账户（雨课堂 + 学习通，已合并）
  static List<User> get allAccounts => _accounts;

  /// 获取当前会话的用户 ID（同步，使用缓存）
  static String? get currentSessionId => _currentSessionId;

  static User? get currentUser => _currentSessionId != null ? getAccountById(_currentSessionId!) : null;

  /// 双平台账号列表（按平台过滤）
  static List<User> accountsOf(bool rainClassroom) =>
      _accounts.where((u) => u.isRainClassroom == rainClassroom).toList();


  /// 初始化账户管理器
  static Future<void> initialize() async {
    _accounts = await _getAllAccountsFromStorage();
    _currentSessionId = await getCurrentSession();
  }

  /// 从存储中读取两个平台的账号并合并
  static Future<List<User>> _getAllAccountsFromStorage() async {
    final result = <User>[];
    for (final key in const [_chaoxingAccountsKey, _rainClassroomAccountsKey]) {
      final raw = StorageManager.prefs.getString(key);
      if (raw == null || raw.isEmpty) continue;
      try {
        final list = json.decode(raw) as List;
        for (final item in list) {
          final user = User.fromJson(Map<String, dynamic>.from(item as Map));
          final exists = result.any((u) =>
              u.uid == user.uid && u.platform == user.platform);
          if (!exists) result.add(user);
        }
      } catch (_) {}
    }
    return result;
  }

  /// 保存账户列表。
  ///
  /// 与磁盘上已有的账号做合并后再写回：只覆盖同平台同 uid 的条目，
  /// 不会因为内存里某一刻只有部分账号，就把其它账号从存储里抹掉。
  /// 删除走 [removeAccounts] → [_removeFromStorage]。
  static Future<void> _saveAccounts() async {
    final stored = await _getAllAccountsFromStorage();
    final merged = <String, User>{};
    for (final user in stored) {
      merged['${user.platform}|${user.uid}'] = user;
    }
    for (final user in _accounts) {
      merged['${user.platform}|${user.uid}'] = user;
    }
    await _writeBuckets(merged.values.toList());
  }

  static Future<void> _writeBuckets(List<User> users) async {
    final cx = users.where((u) => !u.isRainClassroom).toList();
    final rc = users.where((u) => u.isRainClassroom).toList();
    await StorageManager.prefs.setString(
        _chaoxingAccountsKey, json.encode(cx.map((u) => u.toJson()).toList()));
    await StorageManager.prefs.setString(
        _rainClassroomAccountsKey, json.encode(rc.map((u) => u.toJson()).toList()));
  }

  /// 从存储里真正删除账号（保存时是合并写，不能靠覆盖删除）
  static Future<void> _removeFromStorage(List<String> userIds) async {
    final stored = await _getAllAccountsFromStorage();
    final keep = stored.where((u) => !userIds.contains(u.uid)).toList();
    await _writeBuckets(keep);
  }
  
  /// 获取当前会话的用户 ID
  static Future<String?> getCurrentSession() async {
    var value = StorageManager.prefs.getString(_mergedSessionKey);
    if (value == null || value.isEmpty) {
      // 迁移旧版本按平台存的会话
      final cx = StorageManager.prefs.getString(_chaoxingSessionKey);
      final rc = StorageManager.prefs.getString(_rainClassroomSessionKey);
      value = PlatformManager().isChaoxing ? (cx ?? rc) : (rc ?? cx);
      if (value != null && value.isNotEmpty) {
        await StorageManager.prefs.setString(_mergedSessionKey, value);
      }
    }
    _currentSessionId = value;
    return value;
  }

  static User? _findByUidAndPlatform(String uid, String platform) {
    for (final acc in _accounts) {
      if (acc.uid == uid && acc.platform == platform) return acc;
    }
    return null;
  }

  /// 设置当前会话的用户 ID（只影响“浏览哪个账号”，不影响后台托管）
  static Future<void> setCurrentSession(String? userId,
      {String? platform}) async {
    _currentSessionId = userId;

    if (userId != null) {
      StorageManager.prefs.setString(_sessionKey, userId);
      final user = platform == null
          ? getAccountById(userId)
          : (_findByUidAndPlatform(userId, platform) ?? getAccountById(userId));
      if (user == null) {
        AccountChangeNotifier().notifyAccountChanged();
        return;
      }
      _accounts.remove(user);
      _accounts.insert(0, user);
      _saveAccounts();

      if (user.imAccount != null && user.isChaoxing) {
        if (EasemobIM().isLoggedIn) {
          EasemobIM().logout().then((_) {
            EasemobIM().loginCurrentAccount();
          });
        }
      }
    } else {
      StorageManager.prefs.remove(_sessionKey);
      if (EasemobIM().isLoggedIn) {
        EasemobIM().logout();
      }
    }
    AccountChangeNotifier().notifyAccountChanged();
  }

  /// 临时设置当前会话的用户 ID 修改内存
  static void setCurrentSessionTemp(String? userId) {
    _currentSessionId = userId;
  }

  /// 检查是否存在活跃会话（同步，使用内存缓存）
  static bool hasActiveSession() {
    return _currentSessionId != null && _currentSessionId!.isNotEmpty;
  }

  /// 根据「平台:uid」键获取账户（双平台唯一）
  static User? getAccountByKey(String key) {
    final index = key.indexOf(':');
    if (index <= 0) return getAccountById(key);
    final platform = key.substring(0, index);
    final uid = key.substring(index + 1);
    for (final acc in _accounts) {
      if (acc.uid == uid && acc.platform == platform) return acc;
    }
    return null;
  }

  /// 根据ID获取账户（同步，使用缓存）
  ///
  /// 双平台合并后 uid 理论上可能重复：优先返回「当前浏览账号」同平台的，
  /// 再退回第一个匹配项。
  static User? getAccountById(String userId) {
    final matches = _accounts.where((acc) => acc.uid == userId).toList();
    if (matches.isEmpty) return null;
    if (matches.length == 1) return matches.first;

    final current = _currentSessionId == null
        ? null
        : _accounts.where((u) => u.uid == _currentSessionId).toList();
    if (current != null && current.isNotEmpty) {
      final same = matches
          .where((u) => u.platform == current.first.platform)
          .toList();
      if (same.isNotEmpty) return same.first;
    }
    return matches.first;
  }

  /// 添加账户（同平台 uid 相同则更新）
  static Future<void> addAccount(User user) async {
    final index = _accounts.indexWhere(
        (acc) => acc.uid == user.uid && acc.platform == user.platform);

    // 将临时Cookie迁移到该账号
    await CookieManager.saveTempCookies(user.requestKey);

    if (index != -1) {
      _accounts[index] = user;
    } else {
      _accounts.add(user);
      // 如果没有当前会话，自动设置为当前账户
      if (!hasActiveSession()) {
        await setCurrentSession(user.uid, platform: user.platform);
        if (user.imAccount != null) {
          EasemobIM().login(user.imAccount!['userName']!, user.imAccount!['password']!);
        }
      }
    }
    _saveAccounts();
    // 新增/更新后都通知，保证账号页立即刷新（双平台并行时尤其重要）
    AccountChangeNotifier().notifyAccountChanged();
  }

  /// 批量删除账户
  static Future<void> removeAccounts(List<String> userIds) async {
    final removed = _accounts
        .where((acc) => userIds.contains(acc.uid))
        .toList();
    _accounts.removeWhere((acc) => userIds.contains(acc.uid));
    await _removeFromStorage(userIds);

    for (final account in removed) {
      if (account.uid == currentSessionId) {
        await setCurrentSession(null);
      }
      await CookieManager.clearCookiesForUser(account.requestKey);
    }
  }

  /// 兼容旧调用：平台切换不再换整份账号库，统一返回合并列表
  static Future<void> switchToPlatformAccounts() async {
    _accounts = await _getAllAccountsFromStorage();
    await CookieManager.loadAllCookies();
    _currentSessionId = await getCurrentSession();
  }
}