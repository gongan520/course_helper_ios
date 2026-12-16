import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart' show SnackBar, Text, TextOverflow;
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

import '../api/active.dart';
import '../api/sign_in.dart';
import '../models/active.dart';
import '../models/course.dart';
import '../models/user.dart';
import '../api/course.dart';
import '../push/notification.dart';
import '../session/account.dart';
import '../setting/course_setting.dart';
import '../utils/logger.dart';
import '../utils/geocode.dart';
import '../utils/storage.dart';
import '../platform.dart';
import '../utils/tab_navigator.dart';
import 'live_activity.dart';
import 'ai_answer.dart';
import 'sign_history.dart';

/// 单个账号的签到模式
enum AutoSignMode {
  manual, // 手动：不自动，保持原样
  auto, // 托管：收到活动/检测到课程自动签到
  scheduled, // 定时：到时间点自动签到
}

/// 一个时间段（24 小时制）
class TimeRange {
  String start; // "HH:mm"
  String end;   // "HH:mm"
  TimeRange({required this.start, required this.end});

  Map<String, dynamic> toJson() => {'start': start, 'end': end};
  static TimeRange fromJson(Map<String, dynamic> j) => TimeRange(
        start: j['start']?.toString() ?? '',
        end: j['end']?.toString() ?? '',
      );
}

/// 单个账号的定时签到配置
class ScheduledAccountConfig {
  List<TimeRange> timeRanges; // 时间段列表
  String repeatType; // 'everyday' | 'workday' | 'weekend' | 'custom'
  List<int> weekdays; // 1-7（周一=1 ... 周日=7），repeatType=='custom' 时生效

  ScheduledAccountConfig({
    List<TimeRange>? timeRanges,
    this.repeatType = 'everyday',
    List<int>? weekdays,
  })  : timeRanges = timeRanges ?? [],
        weekdays = weekdays ?? [];

  Map<String, dynamic> toJson() => {
        'timeRanges': timeRanges.map((e) => e.toJson()).toList(),
        'repeatType': repeatType,
        'weekdays': weekdays,
      };

  static ScheduledAccountConfig fromJson(Map<String, dynamic>? j) {
    if (j == null) return ScheduledAccountConfig();
    return ScheduledAccountConfig(
      timeRanges: (j['timeRanges'] as List?)
              ?.map((e) => TimeRange.fromJson((e as Map).cast<String, dynamic>()))
              .toList() ??
          [],
      repeatType: j['repeatType']?.toString() ?? 'everyday',
      weekdays: (j['weekdays'] as List?)
              ?.map((e) => int.tryParse(e.toString()) ?? 0)
              .where((e) => e >= 1 && e <= 7)
              .toList() ??
          [],
    );
  }
}

/// 自动签到配置
class AutoSignConfig {
  int pollIntervalSeconds; // 轮询间隔（秒）
  // 每个账号 uid -> 定时签到配置
  Map<String, ScheduledAccountConfig> scheduledAccounts; // uid -> 时间段配置
  // 每个账号 uid -> 模式
  Map<String, String> accountModes; // uid -> AutoSignMode.name
  bool notifyOnResult; // 签到成功/失败时是否弹系统通知

  /// 雨课堂定位签到：是否自动跟随课堂中心坐标。
  ///
  /// 开启后，资格接口下发 centerLat/centerLng/radiusM 时直接用课堂中心提交，
  /// 不需要每门课手动配置位置；关闭后回退到旧的「按课程配置位置」行为。
  bool autoLocationCheckIn;

  AutoSignConfig({
    this.pollIntervalSeconds = 10,
    Map<String, ScheduledAccountConfig>? scheduledAccounts,
    Map<String, String>? accountModes,
    this.notifyOnResult = true,
    this.autoLocationCheckIn = true,
  })  : scheduledAccounts = scheduledAccounts ?? {},
        accountModes = accountModes ?? {};

  static const _key = 'auto_sign_config_v3';

  static Future<AutoSignConfig> load() async {
    final raw = StorageManager.prefs.getString(_key);
    if (raw == null || raw.isEmpty) return AutoSignConfig();
    try {
      final map = json.decode(raw) as Map<String, dynamic>;
      return AutoSignConfig(
        pollIntervalSeconds: map['pollIntervalSeconds'] ?? 10,
        scheduledAccounts: (map['scheduledAccounts'] as Map?)
                ?.map((k, v) => MapEntry(
                    k.toString(),
                    ScheduledAccountConfig.fromJson(
                        (v as Map).cast<String, dynamic>())))
                ??
            {},
        accountModes: (map['accountModes'] as Map?)
            ?.map((k, v) => MapEntry(k.toString(), v.toString()))
            ?? {},
        notifyOnResult: map['notifyOnResult'] ?? true,
        autoLocationCheckIn: map['autoLocationCheckIn'] ?? true,
      );
    } catch (e) {
      logger.e('加载自动签到配置失败: $e');
      return AutoSignConfig();
    }
  }

  Future<void> save() async {
    await StorageManager.prefs.setString(_key, json.encode({
      'pollIntervalSeconds': pollIntervalSeconds,
      'scheduledAccounts':
          scheduledAccounts.map((k, v) => MapEntry(k, v.toJson())),
      'accountModes': accountModes,
      'notifyOnResult': notifyOnResult,
      'autoLocationCheckIn': autoLocationCheckIn,
    }));
  }

  /// 获取指定账号的定时配置（不存在则创建并返回，保证可原地修改并持久化）
  ScheduledAccountConfig scheduledOf(String key) {
    final existing = scheduledAccounts[key];
    if (existing != null) return existing;
    final legacyKey = _legacyUid(key);
    final legacy = scheduledAccounts.remove(legacyKey);
    if (legacy != null) {
      scheduledAccounts[key] = legacy;
      return legacy;
    }
    final created = ScheduledAccountConfig();
    scheduledAccounts[key] = created;
    return created;
  }

  /// 设置指定账号的定时配置
  void setScheduled(String uid, ScheduledAccountConfig cfg) {
    scheduledAccounts[uid] = cfg;
  }

  /// 获取指定账号的签到模式，默认手动
  /// 旧版本按纯 uid 存，双平台后按「平台:uid」存；
  /// 读取时兼容旧键，写入时统一用新键并清掉旧键。
  static String _legacyUid(String key) =>
      key.contains(':') ? key.substring(key.indexOf(':') + 1) : key;

  AutoSignMode modeOf(String key) {
    final raw = accountModes[key] ?? accountModes[_legacyUid(key)];
    if (raw == null) return AutoSignMode.manual;
    return AutoSignMode.values.firstWhere(
      (m) => m.name == raw,
      orElse: () => AutoSignMode.manual,
    );
  }

  /// 设置指定账号的模式
  void setMode(String key, AutoSignMode mode) {
    accountModes[key] = mode.name;
    final legacy = _legacyUid(key);
    if (legacy != key) accountModes.remove(legacy);
  }

  /// 是否有任何账号开启了自动或定时签到
  bool get hasAnyActive {
    return accountModes.values.any(
      (v) => v == AutoSignMode.auto.name || v == AutoSignMode.scheduled.name,
    );
  }
}

/// 需要手动签到的记录（动态二维码等无法自动完成的场景）
class PendingManualSign {
  final String userName;
  final String courseName;
  final String courseId;
  final String lessonId;
  final DateTime time;

  PendingManualSign({
    required this.userName,
    required this.courseName,
    required this.courseId,
    required this.lessonId,
    required this.time,
  });
}

/// 学习通里无法自动完成的签到（二维码 / 手势 / 签到码），
/// 需要用户到 App 内手工完成，签到中心负责展示。
class PendingChaoxingManual {
  final String activeId;
  final String courseName;
  final String activeName;
  final String signTypeLabel;
  final List<String> accountNames;
  final DateTime detectedAt;

  PendingChaoxingManual({
    required this.activeId,
    required this.courseName,
    required this.activeName,
    required this.signTypeLabel,
    required this.accountNames,
    required this.detectedAt,
  });
}

/// 手动模式下「已自动准备好坐标、等用户点一下」的定位签到。
class PendingLocationSign {
  final String uid;
  final String requestKey;
  final String userName;
  final String courseName;
  final String courseId;
  final String lessonId;
  final double lat;
  final double lng;
  final double radiusM;
  final String address;
  final String? session;
  final DateTime detectedAt;

  PendingLocationSign({
    required this.uid,
    required this.requestKey,
    required this.userName,
    required this.courseName,
    required this.courseId,
    required this.lessonId,
    required this.lat,
    required this.lng,
    required this.address,
    required this.detectedAt,
    this.radiusM = 0,
    this.session,
  });

  String get key => '$requestKey|$lessonId';
}

/// 托管遇到 50070（服务端强制动态二维码校验）且确认未签时，
/// 放进待扫码清单，让用户一键去扫。
class PendingQrSign {
  final String uid;
  final String requestKey;
  final String userName;
  final String courseName;
  final String courseId;
  final String lessonId;
  final DateTime detectedAt;
  DateTime lastNotifiedAt;
  DateTime? lastAutoAttemptAt;

  PendingQrSign({
    required this.uid,
    required this.requestKey,
    required this.userName,
    required this.courseName,
    required this.courseId,
    required this.lessonId,
    required this.detectedAt,
    DateTime? lastNotifiedAt,
    this.lastAutoAttemptAt,
  }) : lastNotifiedAt = lastNotifiedAt ?? detectedAt;

  String get key => '$requestKey|$lessonId';
}

/// 手动模式下「有普通签到活动、等用户点一下」的记录。
///
/// 普通签到（无需定位、无需扫码）在托管模式里靠 checkIn 直接完成；
/// 手动模式不能自动调 checkIn（那就是签到动作），因此只把「正在上课 +
/// 未签 + 有资格 + 非定位」的课放进待签清单，用户点「一键签到」时才真正提交。
class PendingNormalSign {
  final String uid;
  final String requestKey;
  final String userName;
  final String courseName;
  final String courseId;
  final String lessonId;
  final String? session;
  final DateTime detectedAt;

  PendingNormalSign({
    required this.uid,
    required this.requestKey,
    required this.userName,
    required this.courseName,
    required this.courseId,
    required this.lessonId,
    required this.detectedAt,
    this.session,
  });

  String get key => '$requestKey|$lessonId';
}

/// 自动签到服务
///
/// 功能：
/// 1. 托管（自动）：雨课堂轮询正在上课的课自动签到；学习通收到环信推送自动签
/// 2. 定时：到固定时间点自动签到
/// 3. 手动：不自动提交，但会**自动检测并准备好坐标**，用户点一下即可签到
///
/// 每个账号独立设置模式（托管/定时/手动）。
class AutoSignService {
  AutoSignService._internal();
  static final AutoSignService _instance = AutoSignService._internal();
  factory AutoSignService() => _instance;

  AutoSignConfig _config = AutoSignConfig();
  AutoSignConfig get config => _config;

  // 配置是否已从本地加载完成。未加载完成时不要按「模式」过滤账号，
  // 否则所有账号都会被当成默认的「手动」，导致该签的也不签。
  bool _initialized = false;
  bool get isInitialized => _initialized;

  Timer? _pollTimer;
  Timer? _chaoxingTimer;
  bool _chaoxingBusy = false;

  // 灵动岛数据：今日签到次数、最近签到的账号、当前心情
  int _liveSignedCount = 0;
  String _liveLastAccounts = '';
  String _liveMood = PetMood.idle;
  DateTime _liveCountDate = DateTime.now();
  Timer? _liveMoodTimer;

  /// 灵动岛心跳：定期把状态同步给原生侧，顺便触发「活动丢了就重建」。
  /// 原生有看门狗兜底，这里是第二道保险。
  Timer? _liveHeartbeatTimer;

  // 已处理过的活动/课程 id，避免重复签到
  final Set<String> _processedIds = {};
  // 正在处理的 id，防止并发重复
  final Set<String> _inProgressIds = {};

  // 课程归属缓存：uid → 该账号选修的课程 id 集合（手动检测复用，5 分钟过期）
  final Map<String, Set<String>> _courseCache = {};
  final Map<String, DateTime> _courseCacheAt = {};
  static const _courseCacheTtl = Duration(minutes: 5);
  // 待手动签到清单：key 为 'rc|uid|lessonId'
  final Map<String, PendingManualSign> _pendingManualSigns = {};
  Map<String, PendingManualSign> get pendingManualSigns =>
      Map.unmodifiable(_pendingManualSigns);

  // 学习通待手动签到清单：无法自动签到的活动（二维码/手势/签到码）
  final Map<String, PendingChaoxingManual> _pendingChaoxingManualSigns = {};

  /// 待手动活动的完整信息，签到中心用来渲染卡片
  Map<String, PendingChaoxingManual> get pendingChaoxingManualSigns =>
      Map.unmodifiable(_pendingChaoxingManualSigns);

  Set<String> get pendingChaoxingManualIds =>
      Set.unmodifiable(_pendingChaoxingManualSigns.keys);

  /// 学习通活动是否在待手动清单中
  bool isChaoxingManualPending(String activeId) =>
      _pendingChaoxingManualSigns.containsKey(activeId);

  /// 手动签到完成后，从待手动清单移除
  void markChaoxingManuallySigned(String activeId) {
    if (_pendingChaoxingManualSigns.remove(activeId) != null) {
      _bumpPendingRevision();
    }
  }

  // 手动模式的雨课堂定位签到：已自动解析好坐标，等用户点一下
  final Map<String, PendingLocationSign> _pendingLocationSigns = {};
  Map<String, PendingLocationSign> get pendingLocationSigns =>
      Map.unmodifiable(_pendingLocationSigns);

  // 托管遇到 50070 且确认未签：待扫码清单，UI 显示「去扫码」卡片
  final Map<String, PendingQrSign> _pendingQrSigns = {};
  Map<String, PendingQrSign> get pendingQrSigns =>
      Map.unmodifiable(_pendingQrSigns);

  // 手动模式的普通签到：正在上课、未签、非定位非扫码，等用户点一下
  final Map<String, PendingNormalSign> _pendingNormalSigns = {};
  Map<String, PendingNormalSign> get pendingNormalSigns =>
      Map.unmodifiable(_pendingNormalSigns);

  /// 待签列表变化时自增，UI 用它触发重绘
  final ValueNotifier<int> pendingLocationRevision = ValueNotifier<int>(0);

  /// 失败通知冷却：key = requestKey|lessonId（学习通为 uid|activeId）。
  /// 托管会持续重试同一节课，不冷却会每轮弹一次通知。
  final Map<String, DateTime> _failNotifyAt = {};

  /// 同一节课的失败只写一条记录。
  /// 托管每轮都会重试，不去重的话签到中心会被同一条「失败」刷屏。
  final Set<String> _failLogged = {};

  void _bumpPendingRevision() {
    try {
      pendingLocationRevision.value = pendingLocationRevision.value + 1;
    } catch (_) {}
  }

  bool get isRunning => _pollTimer != null;

  /// 初始化并启动后台任务
  Future<void> initialize() async {
    _config = await AutoSignConfig.load();
    _initialized = true;
    _startTimers();
    logger.i('自动签到服务已初始化: 账号模式数=${_config.accountModes.length}');
  }

  /// 更新配置并重启定时器
  Future<void> updateConfig(AutoSignConfig config) async {
    _config = config;
    _initialized = true;
    await config.save();
    _startTimers();
  }

  void _startTimers() {
    _pollTimer?.cancel();
    _pollTimer = null;
    _liveHeartbeatTimer?.cancel();
    _liveHeartbeatTimer = null;

    // 没有任何账号需要关注（托管/定时/手动都没有）则完全不轮询。
    // 手动的账号也要轮询：只检测、不提交，把定位签到准备好等用户点一下。
    if (!_hasAnyAccountToWatch) {
      // 关闭灵动岛
      LiveActivity().hide();
      return;
    }

    // 周期轮询：托管模式 + 定时模式（时间段内）都走同一套托管轮询逻辑。
    // 定时模式账号是否在窗口内由 _accountsForPoll 动态判断，窗口外自动跳过。
    if (_config.pollIntervalSeconds > 0) {
      _pollTimer = Timer.periodic(
        Duration(seconds: _config.pollIntervalSeconds),
        (_) => _pollSignIns(),
      );
      // 启动后立即轮询一次
      Future.delayed(const Duration(seconds: 3), () => _pollSignIns());

      // 学习通没有可用的多账号推送，单独用短间隔轮询，把延迟压到 8 秒内
      _chaoxingTimer?.cancel();
      _chaoxingTimer = Timer.periodic(const Duration(seconds: 8), (_) async {
        if (_chaoxingBusy || !_hasAnyAccountToWatch) return;
        _chaoxingBusy = true;
        try {
          await _pollChaoxing(scheduledOnly: false);
        } catch (e) {
          logger.w('学习通轮询失败: $e');
        } finally {
          _chaoxingBusy = false;
        }
      });

      // 灵动岛 5 分钟心跳：只更新状态、不做任何会计数。
      // 作用是让活动定期被「摸一下」—— 万一被系统回收，update 会自动重建；
      // 也让活动的内容时间戳保持新鲜，不会被判定为长时间无更新。
      _liveHeartbeatTimer = Timer.periodic(const Duration(minutes: 5), (_) {
        LiveActivity().update(
          statusText: _liveMood == PetMood.happy
              ? '刚帮你签到成功啦'
              : '蜡笔小新正在守护你的课堂',
          stats: _liveStats,
          mood: _liveMood,
          signedCount: _liveSignedCount,
          signedAccounts: _liveLastAccounts,
        );
      });

      // 启动灵动岛：宠物上线，表示 App 正在后台运行。
      // 延后 2 秒再请求：冷启动瞬间 App 还未进入 active 状态，
      // 此时 Activity.request 可能被系统拒绝，导致「每次启动都不显示」。
      // 只有托管/定时账号才显示灵动岛，纯手动不显示。
      if (_config.hasAnyActive) {
        Future.delayed(const Duration(seconds: 2), () {
          if (_pollTimer == null) return; // 期间被关闭
          _rollLiveCountIfNeeded();
          LiveActivity().show(
            statusText: '蜡笔小新正在守护你的课堂',
            stats: _liveStats,
            mood: PetMood.idle,
            signedCount: _liveSignedCount,
            signedAccounts: _liveLastAccounts,
          );
        });
      }
    }
  }

  /// 供设置页 / 灵动岛展示用的账号统计（公开只读）。
  LiveActivityStats get liveStats => _liveStats;

  /// 灵动岛/锁屏卡片需要的账号统计：
  /// 托管、定时、手动各几个账号，以及开了 AI 答题的有几个。
  LiveActivityStats get _liveStats {
    var auto = 0;
    var scheduled = 0;
    var manual = 0;
    var ai = 0;

    final aiEnabled = AiAnswerService().enabledAccounts;
    final accounts = AccountManager.allAccounts;

    for (final user in accounts) {
      switch (_config.modeOf(user.requestKey)) {
        case AutoSignMode.auto:
          auto += 1;
          break;
        case AutoSignMode.scheduled:
          scheduled += 1;
          break;
        case AutoSignMode.manual:
          manual += 1;
          break;
      }
      if (aiEnabled[user.uid] == true) ai += 1;
    }

    // 极端情况（未登录 / 账号被移除）下退回按配置统计，避免全 0
    if (accounts.isEmpty) {
      auto = _config.accountModes.values
          .where((v) => v == AutoSignMode.auto.name)
          .length;
      scheduled = _config.accountModes.values
          .where((v) => v == AutoSignMode.scheduled.name)
          .length;
      manual = _config.accountModes.values
          .where((v) => v == AutoSignMode.manual.name)
          .length;
      ai = aiEnabled.values.where((v) => v).length;
    }

    return LiveActivityStats(
      autoCount: auto,
      scheduledCount: scheduled,
      manualCount: manual,
      aiCount: ai,
    );
  }

  /// 跨天时重置当日计数。
  void _rollLiveCountIfNeeded() {
    final now = DateTime.now();
    if (now.year != _liveCountDate.year ||
        now.month != _liveCountDate.month ||
        now.day != _liveCountDate.day) {
      _liveSignedCount = 0;
      _liveLastAccounts = '';
      _liveCountDate = now;
    }
  }

  /// App 回到前台时调用：补建可能被系统回收的灵动岛。
  ///
  /// ActivityKit 只允许前台发起请求，所以后台被回收后，只能等下次回前台补上。
  Future<void> resyncLiveActivity() async {
    if (!_initialized) return;
    _rollLiveCountIfNeeded();
    if (!_config.hasAnyActive) {
      await LiveActivity().hide();
      return;
    }
    await LiveActivity().show(
      statusText: _liveMood == PetMood.happy
          ? '刚帮你签到成功啦'
          : '蜡笔小新正在守护你的课堂',
      stats: _liveStats,
      mood: _liveMood,
      signedCount: _liveSignedCount,
      signedAccounts: _liveLastAccounts,
    );
  }

  void dispose() {
    _pollTimer?.cancel();
    _chaoxingTimer?.cancel();
    _liveMoodTimer?.cancel();
    _liveHeartbeatTimer?.cancel();
  }

  /// 定时模式账号：返回当前落在其任一时间段内的账号集合。
  /// 时间段外返回空（不轮询），时间段内持续返回（持续托管轮询）。
  Set<String> _scheduledInWindowUids() {
    final now = DateTime.now();
    final weekday = now.weekday; // 周一=1 ... 周日=7
    final nowStr = _hhmm(now);
    final inWindow = <String>{};

    for (final user in _accountsFor(AutoSignMode.scheduled)) {
      final cfg = _config.scheduledOf(user.requestKey);
      if (cfg == null) continue;
      if (!_matchesRepeat(cfg, weekday)) continue;
      if (cfg.timeRanges.isEmpty) continue;
      for (final range in cfg.timeRanges) {
        if (_inTimeRange(nowStr, range.start, range.end)) {
          inWindow.add(user.requestKey);
          break;
        }
      }
    }
    return inWindow;
  }

  /// repeatType 是否匹配当前星期几
  bool _matchesRepeat(ScheduledAccountConfig cfg, int weekday) {
    switch (cfg.repeatType) {
      case 'everyday':
        return true;
      case 'workday':
        return weekday >= 1 && weekday <= 5;
      case 'weekend':
        return weekday >= 6 && weekday <= 7;
      case 'custom':
        return cfg.weekdays.contains(weekday);
      default:
        return false;
    }
  }

  /// 当前时刻 "HH:mm" 是否落在 [start, end] 内（支持跨天）
  bool _inTimeRange(String nowStr, String start, String end) {
    final nowM = _minutesOfDay(nowStr);
    final startM = _minutesOfDay(start);
    final endM = _minutesOfDay(end);
    if (startM <= endM) {
      return nowM >= startM && nowM <= endM;
    }
    // 跨天时间段：如 22:00-01:00
    return nowM >= startM || nowM <= endM;
  }

  /// "HH:mm" -> 当日分钟数
  int _minutesOfDay(String hm) {
    final parts = hm.split(':');
    final h = int.tryParse(parts.isNotEmpty ? parts[0] : '') ?? 0;
    final m = int.tryParse(parts.length > 1 ? parts[1] : '') ?? 0;
    return h * 60 + m;
  }

  String _hhmm(DateTime d) =>
      '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';

  /// 收到推送活动消息时的自动签到入口（仅学习通环信推送）
  ///
  /// 由 EasemobIM 在收到签到类活动消息时调用。
  Future<void> onActivityPushed(Active active, String courseId, String classId) async {
    // 只处理签到类活动
    if (active.activeType != ActiveType.signIn &&
        active.activeType != ActiveType.scheduledSignIn) {
      return;
    }
    // 推送只属于当前会话账号，按该账号自己的模式判断是否自动签：
    // - 手动：不自动
    // - 托管：任何时间
    // - 定时：仅在其设定的时间段内
    final owner = AccountManager.currentUser;
    if (owner == null || !owner.status) return;
    if (_initialized) {
      final mode = _config.modeOf(owner.requestKey);
      if (mode == AutoSignMode.manual) return;
      if (mode == AutoSignMode.scheduled &&
          !_scheduledInWindowUids().contains(owner.uid)) {
        logger.i('账号 ${owner.name} 为定时模式但不在时间段内，忽略推送签到');
        return;
      }
    }
    logger.i('收到签到活动推送，准备自动签到: ${active.name}');
    await _autoSignChaoxingActive(active, courseId, classId,
        scheduledOnly: false, ownerUser: owner);
  }

  /// 周期轮询签到
  ///
  /// [scheduledOnly] 为 true 时只处理「定时」模式的账号，否则处理「托管」+「定时」。
  Future<void> _pollSignIns({bool scheduledOnly = false}) async {
    if (!_hasAnyAccountToWatch) return;
    try {
      // 学习通由独立的 8 秒短轮询处理，这里只跑雨课堂
      await _pollRainClassroom(scheduledOnly: scheduledOnly);
      _prunePendingQr();
      // 手动模式：只检测定位签到、准备好坐标，不提交
      await _scanManualLocationPending();
    } catch (e, st) {
      logger.e('轮询签到失败: $e\n$st');
    } finally {
      // 记录最后一次轮询时间，签到中心显示出来。
      // 用户抱怨「一点反应没有」时，这一行能直接看出轮询到底有没有在跑。
      _lastPollAt = DateTime.now();
      _bumpPendingRevision();
    }
  }

  /// 最近一次签到轮询完成的时间（签到中心用于显示「上次检查」）
  DateTime? get lastPollAt => _lastPollAt;
  DateTime? _lastPollAt;

  /// 是否有任何需要关注的账号（托管 / 定时 / 手动）
  bool get _hasAnyAccountToWatch =>
      _config.hasAnyActive || _hasManualAccounts;

  /// 是否存在状态正常的手动账号
  bool get _hasManualAccounts => AccountManager.allAccounts.any(
      (u) => u.status && _config.modeOf(u.requestKey) == AutoSignMode.manual);

  /// 当前应参与自动化（自动签到 / 后台自动答题）的账号：
  /// 托管模式 + 定时模式（且已落在设定时间段内）。
  ///
  /// 供 [AutoAnswerEngine] 等其它自动服务复用，避免各自重复实现筛选逻辑。
  List<User> get activeAccountsForAutomation =>
      _accountsForPoll(scheduledOnly: false);

  /// 筛选出指定模式下需要处理的账号
  List<User> _accountsFor(AutoSignMode mode) {
    return AccountManager.allAccounts.where((u) {
      if (!u.status) return false;
      return _config.modeOf(u.requestKey) == mode;
    }).toList();
  }

  /// 需要轮询签到的账号：
  /// - 托管模式：scheduledOnly=false 时始终处理
  /// - 定时模式：仅当其当前落在某个时间段内时处理（时间段内等同托管，持续轮询）
  List<User> _accountsForPoll({required bool scheduledOnly}) {
    // 定时模式账号当前所在窗口
    final inWindow = _scheduledInWindowUids();

    return AccountManager.allAccounts.where((u) {
      if (!u.status) return false;
      final m = _config.modeOf(u.requestKey);
      if (m == AutoSignMode.auto) {
        // 托管：scheduledOnly 时不处理
        return !scheduledOnly;
      }
      if (m == AutoSignMode.scheduled) {
        // 定时：必须落在时间段内才处理（时间段内持续轮询，等同托管）
        return inWindow.contains(u.requestKey);
      }
      return false;
    }).toList();
  }

  // ============ 雨课堂 ============

  /// 雨课堂：轮询正在上课的课程，对托管/定时账号自动签到
  Future<void> _pollRainClassroom({required bool scheduledOnly}) async {
    final accounts = _accountsForPoll(scheduledOnly: scheduledOnly)
        .where((u) => u.isRainClassroom)
        .toList();
    if (accounts.isEmpty) return;

    for (final user in accounts) {
      final api = RCCourseApi(user);
      // 获取该账号正在上课的课程
      final onLesson = await RCCourseApi.getOnLesson(userId: user.requestKey);
      if (onLesson == null || onLesson.isEmpty) continue;

      // 课程归属的权威数据源：该账号自己选修的课程 ID 集合（learning_list）。
      // 之前用 getCoursesList(onLesson) 做过滤，它有多个失效点（接口失败返回 null、
      // 字段匹配不上返回空列表），一旦失效 canVerifyOwnership 就变 false，
      // 校验被跳过 → 该账号把 getOnLesson 返回的所有课（含被误拉进别人教室的脏课）
      // 全部签一遍，即「多账号同一时段把所有课都签上」的根因。
      final ownCourseIds = await RCCourseApi.getOwnCourseIds(userId: user.requestKey);

      // 拿不到权威课程列表时，无法确认每节课是否属于该账号。
      // 此时**跳过该账号本轮的自动签到**，宁可少签，也绝不串签别人课。
      if (ownCourseIds == null) {
        logger.w('雨课堂账号 ${user.name} 拉取自己的课程列表失败，'
            '本轮跳过自动签到（避免串签他人课程）');
        continue;
      }

      // 课程名映射：onLesson 仅含 courseId/lessonId，通过课程列表补全课程名（仅用于展示）
      final ownCourses = await RCCourseApi.getCoursesList(onLesson, user.requestKey);
      final courseByLesson = <String, Course>{};
      for (final c in ownCourses ?? const <Course>[]) {
        final lid = c.lessonId;
        if (lid != null && lid.isNotEmpty) courseByLesson[lid] = c;
      }

      for (final lesson in onLesson) {
        final lessonId = lesson['lessonId']?.toString();
        if (lessonId == null || lessonId.isEmpty) continue;

        final ownedCourse = courseByLesson[lessonId];
        final lessonCourseId = ownedCourse?.courseId ??
            lesson['courseId']?.toString() ??
            '';

        // 账号隔离校验：这节课所属课程必须在本账号自己选修的课程列表里，
        // 否则就是别人（或历史上被误拉进）的课，直接跳过。
        if (lessonCourseId.isEmpty || !ownCourseIds.contains(lessonCourseId)) {
          logger.w('雨课堂账号 ${user.name} 的上课记录 $lessonId'
              '（课程 $lessonCourseId）不在其课程列表中，跳过（避免跨账号误签）');
          continue;
        }

        final key = 'rc|${user.uid}|$lessonId';
        // 已成功签到或已判定需手动，则跳过，避免重复签到
        if (_processedIds.contains(key)) continue;
        // 防止并发轮询对同一 lesson 重复签到
        if (_inProgressIds.contains(key)) continue;
        _inProgressIds.add(key);

        try {
          final courseId = ownedCourse?.courseId ?? lessonCourseId;
          final courseName = ownedCourse?.name ??
              (lesson['courseName'] ??
                      lesson['name'] ??
                      lesson['course_name'] ??
                      lessonId)
                  .toString();

          // 直接签到（checkIn 内部会 joinIfNotIn 进班并返回结果）
          final result = await api.checkIn(lessonId);
          if (result == 0) {
            logger.i('雨课堂账号 ${user.name} 已进入课堂并完成普通签到: $courseName ($lessonId)');
            // 先判定签到方式：需要定位签到就走定位链路，否则就是普通签到。
            // 判定和提交都在 _autoRainLocationCheckIn 里完成。
            final loc = await _autoRainLocationCheckIn(
                user, api, courseName, courseId, lessonId,
                checkInSucceeded: true);
            if (loc == _LocResult.notNeeded) {
              _failLogged.remove('${user.requestKey}|$lessonId');
              _recordSignHistory(
                account: user.name,
                platform: '雨课堂',
                course: courseName,
                signType: '普通签到',
                result: '成功',
              );
              _showNotification(
                  '雨课堂签到成功', '${user.name} 已签到 $courseName', threadId: user.uid);
            }
            if (loc != _LocResult.retry) {
              _processedIds.add(key);
            }
          } else if (result == 50070) {
            // 确认状态：已签才标记终态；未签保留待扫码，下一轮继续复查，
            // 避免「一次没签上就被永久跳过」。
            final done = await _handleRainDynamicQrCode(
                user, api, courseName, courseId, lessonId);
            if (done) _processedIds.add(key);
          } else {
            // 有些课堂的定位签到是独立链路，普通签到会直接返回非 0。
            // 再查一次资格：确实要求定位签到就补交，不要求则保持原来的重试逻辑。
            final loc = await _autoRainLocationCheckIn(
                user, api, courseName, courseId, lessonId);
            if (loc == _LocResult.done) {
              _processedIds.add(key);
            } else {
              // 失败（如签到尚未开始）：不标记已处理，下一轮继续重试，
              // 保证老师中途发起的签到能被后续轮询捕获。
              // 必须带上服务端 msg：雨课堂更新后拒绝原因只在这个字段里
              final msg = api.lastCheckInMsg.trim();
              final reason = msg.isEmpty ? '返回码 $result' : '返回码 $result：$msg';
              logger.w('雨课堂账号 ${user.name} 课程 $courseName 签到失败: $reason');
              _notifySignFailure(
                '${user.requestKey}|$lessonId',
                '雨课堂签到失败',
                '${user.name} 课程 $courseName 签到未成功（$reason）',
                threadId: user.uid,
              );
              if (_failLogged.add('${user.requestKey}|$lessonId')) {
                _recordSignHistory(
                  account: user.name,
                  platform: '雨课堂',
                  course: courseName,
                  signType: '普通签到',
                  result: '失败($reason)',
                );
              }
            }
          }
        } finally {
          _inProgressIds.remove(key);
        }
      }
    }
  }

  /// 动态二维码（50070）处理。
  ///
  /// 50070 只说明「这节课要求动态码校验」，并不等于没签上：
  /// 先复查 eligibility，已签就直接记成功。
  ///
  /// 供课堂页调用：进课堂遇到 50070 时走完整的动态码补救链路。
  ///
  /// 返回 true 表示已签上（调用方可继续正常流程）；
  /// false 表示未签上，已进待扫码清单并记录。
  Future<bool> resolveRainDynamicQr({
    required User user,
    required String courseName,
    required String courseId,
    required String lessonId,
  }) {
    final api = RCCourseApi(user);
    return _handleRainDynamicQrCode(user, api, courseName, courseId, lessonId);
  }

  /// 确认未签时**不能标记终态**——动态码是服务端签发并登记在注册表里的短码，
  /// 客户端算不出来（伪造会返回 50033），只能等用户去扫。
  /// 因此这里放进待扫码清单、提供「去扫码」卡片，并返回 false 让下一轮继续复查：
  /// 万一下一轮服务端已记录，或老师切换了签到方式，都能自动接上。
  ///
  /// 返回 true 表示已处理完（已签），可以标记 processed。
  Future<bool> _handleRainDynamicQrCode(
    User user,
    RCCourseApi api,
    String courseName,
    String courseId,
    String lessonId,
  ) async {
    final key = '${user.requestKey}|$lessonId';
    final pendingKey = 'rc|${user.uid}|$lessonId';

    Map<String, dynamic>? status;
    try {
      if (api.bearerToken != null && api.bearerToken!.isNotEmpty) {
        status = await api.getCheckIn(lessonId: lessonId);
      } else {
        logger.i('雨课堂账号 ${user.name} 无 Authorization，跳过资格查询（必 401）');
      }
    } catch (e) {
      logger.w('雨课堂账号 ${user.name} 查询签到状态失败: $e');
    }

    if (status != null && status['signed'] == true) {
      logger.i('雨课堂账号 ${user.name} 课程 $courseName 已签到（动态二维码状态确认）');
      _pendingQrSigns.remove(key);
      _pendingManualSigns.remove(pendingKey);
      _bumpPendingRevision();
      _showNotification('雨课堂签到成功', '${user.name} 已签到 $courseName', threadId: user.uid);
      _recordSignHistory(
        account: user.name,
        platform: '雨课堂',
        course: courseName,
        signType: '普通签到',
        result: '成功',
      );
      return true;
    }

    // 未签时先尝试自动补救：换扫码入口 source、裸码 scan、抓服务端下发的动态码。
    // 60 秒冷却，避免每轮轮询都打一串请求。
    final now = DateTime.now();
    final prev = _pendingQrSigns[key];
    final canAutoTry = prev?.lastAutoAttemptAt == null ||
        now.difference(prev!.lastAutoAttemptAt!) > const Duration(seconds: 60);

    if (canAutoTry) {
      final ok = await _tryAutoDynamicQr(user, api, courseName, lessonId);
      if (ok) {
        _pendingQrSigns.remove(key);
        _pendingManualSigns.remove(pendingKey);
        _bumpPendingRevision();
        logger.i('雨课堂账号 ${user.name} 课程 $courseName 动态二维码自动签到成功');
        _showNotification(
            '雨课堂签到成功', '${user.name} 已签到 $courseName（动态码）', threadId: user.uid);
        _recordSignHistory(
          account: user.name,
          platform: '雨课堂',
          course: courseName,
          signType: '动态二维码',
          result: '成功',
        );
        return true;
      }
    }

    // 还没签上：进待扫码清单。通知做冷却，避免每轮轮询都弹一次
    final existed = _pendingQrSigns[key];
    _pendingQrSigns[key] = PendingQrSign(
      uid: user.uid,
      requestKey: user.requestKey,
      userName: user.name,
      courseName: courseName,
      courseId: courseId,
      lessonId: lessonId,
      detectedAt: existed?.detectedAt ?? now,
      lastNotifiedAt: existed?.lastNotifiedAt ?? now,
      lastAutoAttemptAt: canAutoTry ? now : existed?.lastAutoAttemptAt,
    );
    _pendingManualSigns[pendingKey] = PendingManualSign(
      userName: user.name,
      courseName: courseName,
      courseId: courseId,
      lessonId: lessonId,
      time: DateTime.now(),
    );

    final shouldNotify = existed == null ||
        now.difference(existed.lastNotifiedAt) > const Duration(minutes: 5);
    if (shouldNotify) {
      _pendingQrSigns[key]!.lastNotifiedAt = now;
      logger.w('雨课堂账号 ${user.name} 课程 $courseName 动态二维码未签，需扫码');
      _showNotification(
        '雨课堂需扫码',
        '${user.name} 课程 $courseName 要求动态二维码，点「去扫码」即可',
        threadId: user.uid,
      );
      _recordSignHistory(
        account: user.name,
        platform: '雨课堂',
        course: courseName,
        signType: '动态二维码',
        result: '待扫码',
      );
    }
    _bumpPendingRevision();
    return false;
  }

  /// 50070 自动补救链：任意一步成功就返回 true。
  ///
  /// 依次尝试：
  /// 1. 用扫码入口 source=42 / 通用 source=46 重新签到（部分服务端按 source 判定）
  /// 2. 把 lessonId 当裸码交给 `/api/v3/app/scan`
  /// 3. 从签到详情/课堂信息/签到列表里找服务端下发的动态码，再 scan
  Future<bool> _tryAutoDynamicQr(
    User user,
    RCCourseApi api,
    String courseName,
    String lessonId,
  ) async {
    // 0) 2026-12 起新版头（x-app-flow:v3 + version:1.3.7 + joinIfNotIn:true）
    //    已补齐，普通课直接 source 21/46 就能签；动态码课仍会 50070。
    //    先试一遍，成功即停止（不再无脑跑 7 个 source）。
    for (final source in const [46, 21]) {
      try {
        final code = await api.checkIn(lessonId, source: source);
        logger.i('动态码补救：${user.name} · $courseName source=$source 返回 $code');
        if (code == 0) return true;
        // 50070 说明这节课确实开启动态码，换 source 无用，直接进入取码
        if (code == 50070) break;
      } catch (e) {
        logger.w('动态码补救：source=$source 异常 $e');
      }
    }

    // 1) 从课堂接口取服务端下发的动态码（有的话走 verify → ticket → checkin）
    try {
      final payload = await api.fetchDynamicQrPayload(lessonId);
      if (payload == null || payload.isEmpty) {
        logger.i('动态码补救：${user.name} · $courseName 服务端未下发码，需扫码');
        return false;
      }
      final code = await api.scan(payload, preferLessonId: lessonId);
      logger.i('动态码补救：${user.name} · $courseName 抓到码后 scan 返回 $code');
      if (code == 0) return true;
    } catch (e) {
      logger.w('动态码补救：抓码异常 $e');
    }

    return false;
  }

  /// 扫码完成后清掉待扫码条目（扫码入口调用）
  void resolveQrPending(String lessonId, {String? requestKey}) {
    // 指定账号时只清该账号的条目，避免把同节课其他账号的待办一起清掉
    if (requestKey != null && requestKey.isNotEmpty) {
      _pendingQrSigns.remove('$requestKey|$lessonId');
      final uid = requestKey.contains(':')
          ? requestKey.split(':').last
          : requestKey;
      _pendingManualSigns.remove('rc|$uid|$lessonId');
      _bumpPendingRevision();
      return;
    }
    final keys = _pendingQrSigns.keys
        .where((k) => k.endsWith('|$lessonId'))
        .toList();
    for (final k in keys) {
      _pendingQrSigns.remove(k);
    }
    final manualKeys = _pendingManualSigns.keys
        .where((k) => k.endsWith('|$lessonId'))
        .toList();
    for (final k in manualKeys) {
      _pendingManualSigns.remove(k);
    }
    _bumpPendingRevision();
  }

  /// 清理过期的待扫码条目（课堂结束后不会再有轮询，避免一直挂卡片）
  void _prunePendingQr() {
    final now = DateTime.now();
    final stale = _pendingQrSigns.entries
        .where((e) => now.difference(e.value.detectedAt) > const Duration(hours: 2))
        .map((e) => e.key)
        .toList();
    if (stale.isEmpty) return;
    for (final k in stale) {
      _pendingQrSigns.remove(k);
    }
    _bumpPendingRevision();
  }

  /// 位置签到补全：checkIn 成功后若需要位置签到，自动读取课堂中心坐标提交。
  ///
  /// 雨课堂学生端「定位签到资格」接口会下发 `centerLat / centerLng / radiusM`
  /// （老师设定的课堂中心与允许半径）。拿到中心点后直接按 `source: 54`
  /// 提交该坐标即可 —— 服务端只校验「上报坐标是否在半径内」，
  /// 所以**不需要伪造系统定位**，也不需要越狱。
  ///
  /// 服务端没下发坐标（老版本 / 字段缺失）或用户关掉「自动定位签到」时，
  /// 回退到课程里手工配置的位置。
  Future<_LocResult> _autoRainLocationCheckIn(
    User user,
    RCCourseApi api,
    String courseName,
    String courseId,
    String lessonId, {
    bool checkInSucceeded = false,
  }) async {
    // 08:14/08:16 日志实证：资格接口必须带 lesson 级 Bearer，
    // 没有 Authorization 就是 401 空包。之前每次失败都白打一个 401。
    if (api.bearerToken == null || api.bearerToken!.isEmpty) {
      // checkIn 已经返回 0：服务端认定签到成功，只是拿不到资格详情，
      // 按普通签到处理，绝不能因为少一个查询把成功漏记。
      if (checkInSucceeded) return _LocResult.notNeeded;
      return _LocResult.retry;
    }
    Map<String, dynamic>? status;
    try {
      status = await api.getCheckIn(lessonId: lessonId);
    } catch (e) {
      logger.w('雨课堂账号 ${user.name} 查询位置签到状态失败: $e');
    }
    if (status == null) return _LocResult.retry;
    if (status['signed'] == true) {
      // checkIn 刚成功、资格接口回 signed:true：属于普通签到成功，
      // 必须返回 notNeeded 让调用方记成功记录 + 弹成功通知；
      // 返回 done 会走「已处理完但不记成功」分支（08:17 日志的 bug）。
      return checkInSucceeded ? _LocResult.notNeeded : _LocResult.done;
    }
    if (status['needLocationSignIn'] != true) return _LocResult.notNeeded; // 无需位置签到

    // 资格接口明确说不能签（旁听身份不在签到名单、课堂限制等）：
    // 提交也只会被拒，记下原因停止重试，避免反复失败刷屏。
    // 必须返回 done 而不是 notNeeded：notNeeded 的语义是「普通签到成功了」，
    // 调用点会再记一条「成功」并弹「签到成功」通知——旁听课就成了
    // 一条失败 + 一条成功的双记录，通知也是错的。
    if (status['canSign'] == false) {
      final reason = (status['reason'] ?? status['msg'] ?? '').toString().trim();
      logger.w('雨课堂账号 ${user.name} 课程 $courseName 无定位签到资格: $reason');
      _showNotification(
          '雨课堂无法签到',
          reason.isEmpty
              ? '${user.name} 课程 $courseName 无签到资格'
              : '${user.name} 课程 $courseName：$reason',
          threadId: user.uid);
      _recordSignHistory(
        account: user.name,
        platform: '雨课堂',
        course: courseName,
        signType: '位置签到',
        result: reason.isEmpty ? '无签到资格' : '无资格：$reason',
      );
      return _LocResult.done;
    }

    // session 可能是字符串 id，也可能是对象（{id:...} / {session:...}）
    final rawSession = status['session'];
    final session = rawSession is String
        ? rawSession
        : (rawSession is Map
            ? (rawSession['id'] ?? rawSession['session'])?.toString()
            : null);
    final radius = _asDouble(status['radiusM']) ?? 0;

    _GeoPoint? target;
    var address = '';

    // 1) 优先：服务端下发的课堂中心坐标（老师设定的定位点）
    if (_config.autoLocationCheckIn) {
      target = _readCenter(status);
      if (target != null) {
        address =
            (status['address'] ?? status['locationName'] ?? '').toString().trim();
        logger.i('雨课堂账号 ${user.name} 课程 $courseName 定位签到：'
            '课堂中心 ${target.lat.toStringAsFixed(6)},${target.lng.toStringAsFixed(6)}'
            ' 半径 ${radius.toStringAsFixed(0)}m');

        // 自动回写课程配置：课程设置页能直接看到这次检测到的定位点，
        // 以后服务端没下发坐标时也能拿它兜底，不用再手动填。
        try {
          await CourseSetting.updateLocation(
            courseId,
            CourseLocation(
              address: address.isEmpty ? '课堂定位点' : address,
              latitude: target.lat.toStringAsFixed(6),
              longitude: target.lng.toStringAsFixed(6),
            ),
          );
        } catch (e) {
          logger.w('雨课堂账号 ${user.name} 回写课程定位失败: $e');
        }
      }
    }

    // 2) 回退：课程里手工配置的位置
    if (target == null) {
      final settings = await CourseSetting.getSettings(courseId);
      final location = settings?.location;
      if (location != null) {
        final lat = _asDouble(location.latitude);
        final lng = _asDouble(location.longitude);
        if (lat != null && lng != null) {
          target = _GeoPoint(lat, lng);
          if (address.isEmpty) address = location.address;
        }
      }
    }

    if (target == null) {
      logger.w('雨课堂账号 ${user.name} 课程 $courseName 需要位置签到，'
          '但服务端未下发课堂坐标且未配置位置');
      _showNotification(
          '雨课堂需手动签到', '${user.name} 课程 $courseName 需要位置签到，请手动签到', threadId: user.uid);
      _recordSignHistory(
        account: user.name,
        platform: '雨课堂',
        course: courseName,
        signType: '位置签到',
        result: '未获取到定位点',
      );
      return _LocResult.done;
    }

    // 在允许半径内做小幅随机偏移：多账号坐标完全重合太机械，
    // 偏移量控制在半径 20% 且不超过 30 米，不会影响「是否在范围内」的判定。
    final point = _jitterWithinRadius(target, radius);
    if (address.isEmpty) address = '课堂定位点';

    // 提交失败时在本次调用内重试两次（间隔 4 秒），避免要等下一轮轮询
    Map<String, dynamic>? submit;
    for (var attempt = 0; attempt < 3; attempt++) {
      submit = await api.submitLocationCheckIn(
        lessonId,
        point.lat,
        point.lng,
        address,
        session: session,
      );
      if (submit != null && submit['code'] == 0) break;
      if (attempt < 2) {
        await Future.delayed(const Duration(seconds: 4));
      }
    }

    if (submit != null && submit['code'] == 0) {
      logger.i('雨课堂账号 ${user.name} 课程 $courseName 位置签到成功'
          '（${point.lat.toStringAsFixed(6)},${point.lng.toStringAsFixed(6)}）');
      _failLogged.remove('${user.requestKey}|$lessonId');
      _showNotification('雨课堂签到成功', '${user.name} 已签到 $courseName（位置）', threadId: user.uid);
      _recordSignHistory(
        account: user.name,
        platform: '雨课堂',
        course: courseName,
        signType: '位置签到',
        result: '成功',
      );
      return _LocResult.done;
    } else {
      // 把服务端给的拒绝原因带进记录，签到中心能直接看到为什么失败
      final msg =
          (submit?['msg'] ?? submit?['data'] ?? '').toString().trim();
      logger.w('雨课堂账号 ${user.name} 课程 $courseName 位置签到失败: $submit');
      _notifySignFailure(
        '${user.requestKey}|$lessonId',
        '雨课堂签到失败',
        msg.isEmpty
            ? '${user.name} 课程 $courseName 位置签到被拒绝'
            : '${user.name} 课程 $courseName 位置签到失败：$msg',
        threadId: user.uid,
      );
      if (_failLogged.add('${user.requestKey}|$lessonId')) {
        _recordSignHistory(
          account: user.name,
          platform: '雨课堂',
          course: courseName,
          signType: '位置签到',
          result: msg.isEmpty ? '失败' : '失败：$msg',
        );
      }
      return _LocResult.retry;
    }
  }

  // ============ 手动模式：检测并准备定位/普通签到 ============

  /// 只检测、不提交。
  ///
  /// 手动账号也会跟着轮询：把「正在上课且未签」的课堂放进待签清单——
  /// 定位签到会自动取好坐标，普通签到直接等用户点一下。用户点「一键签到」时才真正提交。
  Future<void> _scanManualLocationPending() async {
    final manualAccounts = _accountsFor(AutoSignMode.manual)
        .where((u) => u.isRainClassroom)
        .toList();
    if (manualAccounts.isEmpty) {
      if (_pendingLocationSigns.isNotEmpty || _pendingNormalSigns.isNotEmpty) {
        _pendingLocationSigns.clear();
        _pendingNormalSigns.clear();
        _bumpPendingRevision();
      }
      return;
    }

    final alive = <String>{};

    for (final user in manualAccounts) {
      List<dynamic>? onLesson;
      try {
        onLesson = await RCCourseApi.getOnLesson(userId: user.requestKey);
      } catch (e) {
        logger.w('手动检测：拉取 ${user.name} 上课列表失败: $e');
        continue;
      }
      if (onLesson == null || onLesson.isEmpty) continue;

      Set<String>? ownCourseIds = _courseCache[user.uid];
      final cachedAt = _courseCacheAt[user.uid];
      final expired =
          cachedAt == null || DateTime.now().difference(cachedAt) > _courseCacheTtl;
      if (ownCourseIds == null || expired) {
        try {
          ownCourseIds = await RCCourseApi.getOwnCourseIds(userId: user.requestKey);
          if (ownCourseIds != null && ownCourseIds.isNotEmpty) {
            _courseCache[user.uid] = ownCourseIds;
            _courseCacheAt[user.uid] = DateTime.now();
          }
        } catch (_) {}
      }
      if (ownCourseIds == null) continue;

      for (final lesson in onLesson) {
        final lessonId = lesson['lessonId']?.toString();
        if (lessonId == null || lessonId.isEmpty) continue;

        final courseId = lesson['courseId']?.toString() ?? '';
        if (courseId.isEmpty || !ownCourseIds.contains(courseId)) continue;

        final api = RCCourseApi(user);
        Map<String, dynamic>? status;
        try {
          status = await api.getCheckIn(lessonId: lessonId);
        } catch (_) {}
        // 拿不到资格就当未知，本轮不动（避免把已签的误加回来）
        if (status == null) continue;

        final key = '${user.requestKey}|$lessonId';
        final courseName = (lesson['courseName'] ??
                lesson['name'] ??
                lesson['course_name'] ??
                courseId)
            .toString();

        // 已签：从所有待签清单移除
        if (status['signed'] == true) {
          var removed = _pendingLocationSigns.remove(key) != null;
          removed |= _pendingNormalSigns.remove(key) != null;
          if (removed) _bumpPendingRevision();
          continue;
        }

        // 无签到资格（旁听不在名单等）：不进待签清单，点了也只会被拒
        if (status['canSign'] == false) {
          var removed = _pendingLocationSigns.remove(key) != null;
          removed |= _pendingNormalSigns.remove(key) != null;
          if (removed) _bumpPendingRevision();
          continue;
        }

        // 定位签到：准备坐标，等用户点「一键签到」
        if (status['needLocationSignIn'] == true) {
          final center = _readCenter(status);
          if (center == null) continue;
          alive.add(key);
          _upsertManualLocation(
            user, status, lessonId, courseId, courseName, center, key,
          );
          _pendingNormalSigns.remove(key);
          continue;
        }

        // 普通签到（无需定位）：只检测不提交，放进待签清单由用户点一下。
        // 动态二维码签到在资格接口这里和「无签到」长得一样，无法预先区分；
        // 用户点一键签到时若服务端返回 50070，会提示改去扫码，不会有副作用。
        alive.add(key);
        _upsertManualNormal(user, status, lessonId, courseId, courseName, key);
      }
    }

    // 已签到 / 已结束的从两个清单移除
    final staleLoc =
        _pendingLocationSigns.keys.where((k) => !alive.contains(k)).toList();
    final staleNorm =
        _pendingNormalSigns.keys.where((k) => !alive.contains(k)).toList();
    if (staleLoc.isNotEmpty || staleNorm.isNotEmpty) {
      for (final k in staleLoc) {
        _pendingLocationSigns.remove(k);
      }
      for (final k in staleNorm) {
        _pendingNormalSigns.remove(k);
      }
      _bumpPendingRevision();
    }
  }

  /// 写入/更新一条手动定位待签（保留首次检测时间）
  void _upsertManualLocation(
    User user,
    Map<String, dynamic> status,
    String lessonId,
    String courseId,
    String courseName,
    _GeoPoint center,
    String key,
  ) {
    final address =
        (status['address'] ?? status['locationName'] ?? '').toString().trim();
    final rawSession = status['session'];
    final session = rawSession is String
        ? rawSession
        : (rawSession is Map
            ? (rawSession['id'] ?? rawSession['session'])?.toString()
            : null);
    final radius = _asDouble(status['radiusM']) ?? 0;

    final existed = _pendingLocationSigns[key];
    _pendingLocationSigns[key] = PendingLocationSign(
      uid: user.uid,
      requestKey: user.requestKey,
      userName: user.name,
      courseName: courseName,
      courseId: courseId,
      lessonId: lessonId,
      lat: center.lat,
      lng: center.lng,
      radiusM: radius,
      address: address.isEmpty ? '课堂定位点' : address,
      session: session,
      detectedAt: existed?.detectedAt ?? DateTime.now(),
    );

    if (existed == null) {
      logger.i('手动模式检测到定位签到：${user.name} · $courseName'
          '（坐标 ${center.lat.toStringAsFixed(6)},${center.lng.toStringAsFixed(6)}）');
      _showNotification(
        '待签到：$courseName',
        '${user.name} 有定位签到，坐标已自动配好，点一下即可',
        threadId: user.uid,
      );
    }
    _bumpPendingRevision();
  }

  /// 写入/更新一条手动普通签到待签（保留首次检测时间）
  void _upsertManualNormal(
    User user,
    Map<String, dynamic> status,
    String lessonId,
    String courseId,
    String courseName,
    String key,
  ) {
    final rawSession = status['session'];
    final session = rawSession is String
        ? rawSession
        : (rawSession is Map
            ? (rawSession['id'] ?? rawSession['session'])?.toString()
            : null);

    final existed = _pendingNormalSigns[key];
    _pendingNormalSigns[key] = PendingNormalSign(
      uid: user.uid,
      requestKey: user.requestKey,
      userName: user.name,
      courseName: courseName,
      courseId: courseId,
      lessonId: lessonId,
      session: session,
      detectedAt: existed?.detectedAt ?? DateTime.now(),
    );

    if (existed == null) {
      logger.i('手动模式检测到普通签到：${user.name} · $courseName');
      _showNotification(
        '待签到：$courseName',
        '${user.name} 有普通签到，点一下即可',
        threadId: user.uid,
      );
    }
    _bumpPendingRevision();
  }

  /// 手动模式的「一键签到」：用户点击后才真正提交。
  ///
  /// 先 checkIn 拿到 lessonToken（同时完成进课堂），再提交已准备好的坐标。
  /// 成功返回 null，失败返回错误文案。
  Future<String?> signPendingLocation(PendingLocationSign p) async {
    final user = AccountManager.getAccountByKey(p.requestKey);
    if (user == null) return '账号不存在';

    final api = RCCourseApi(user);
    final code = await api.checkIn(p.lessonId);
    if (code == 50070) return '这节课已变成动态二维码签到，请扫码';
    if (code != 0) {
      logger.w('手动定位签到：${p.userName} checkIn 返回 $code，仍尝试定位提交');
    }

    // 重新取一次资格，拿最新的 session / 中心点；拿不到就用检测时的
    var center = _GeoPoint(p.lat, p.lng);
    var radius = p.radiusM;
    var address = p.address;
    var session = p.session;
    try {
      final st = await api.getCheckIn(lessonId: p.lessonId);
      if (st != null) {
        final c = _readCenter(st);
        if (c != null) center = c;
        radius = _asDouble(st['radiusM']) ?? radius;
        final a = (st['address'] ?? st['locationName'] ?? '').toString().trim();
        if (a.isNotEmpty) address = a;
        final raw = st['session'];
        final s = raw is String
            ? raw
            : (raw is Map ? (raw['id'] ?? raw['session'])?.toString() : null);
        if (s != null && s.isNotEmpty) session = s;
      }
    } catch (_) {}

    final point = _jitterWithinRadius(center, radius);

    Map<String, dynamic>? resp;
    for (var attempt = 0; attempt < 3; attempt++) {
      resp = await api.submitLocationCheckIn(
        p.lessonId,
        point.lat,
        point.lng,
        address,
        session: session,
      );
      if (resp != null && resp['code'] == 0) break;
      if (attempt < 2) {
        await Future.delayed(const Duration(seconds: 3));
      }
    }

    if (resp != null && resp['code'] == 0) {
      _pendingLocationSigns.remove(p.key);
      _bumpPendingRevision();
      logger.i('手动定位签到成功：${p.userName} · ${p.courseName}');
      _showNotification('雨课堂签到成功', '${p.userName} 已签到 ${p.courseName}（位置）',
          threadId: p.uid);
      _recordSignHistory(
        account: p.userName,
        platform: '雨课堂',
        course: p.courseName,
        signType: '位置签到',
        result: '成功',
      );
      return null;
    }

    logger.w('手动定位签到失败：${p.userName} · ${p.courseName} $resp');
    final msg = (resp?['msg'] ?? resp?['data'] ?? '').toString().trim();
    _recordSignHistory(
      account: p.userName,
      platform: '雨课堂',
      course: p.courseName,
      signType: '位置签到',
      result: msg.isEmpty ? '失败' : '失败：$msg',
    );
    return resp == null
        ? '网络请求失败'
        : (msg.isEmpty ? '签到失败（${resp['code']}）' : '签到失败：$msg');
  }

  /// 手动模式的普通签到「一键签到」：用户点击后才真正调 checkIn 提交。
  ///
  /// 成功返回 null，失败返回错误文案。若服务端返回 50070（临时改成动态码），
  /// 提示用户去扫码，清掉普通待签并转进扫码清单。
  Future<String?> signPendingNormal(PendingNormalSign p) async {
    final user = AccountManager.getAccountByKey(p.requestKey);
    if (user == null) return '账号不存在';

    final api = RCCourseApi(user);
    final code = await api.checkIn(p.lessonId);

    if (code == 0) {
      _pendingNormalSigns.remove(p.key);
      _bumpPendingRevision();
      logger.i('手动普通签到成功：${p.userName} · ${p.courseName}');
      _showNotification('雨课堂签到成功', '${p.userName} 已签到 ${p.courseName}（普通）',
          threadId: p.uid);
      _recordSignHistory(
        account: p.userName,
        platform: '雨课堂',
        course: p.courseName,
        signType: '普通签到',
        result: '成功',
      );
      return null;
    }

    if (code == 50070) {
      // 临时变成动态二维码：转进扫码清单，提示去扫码
      _pendingNormalSigns.remove(p.key);
      final now = DateTime.now();
      _pendingQrSigns[p.key] = PendingQrSign(
        uid: p.uid,
        requestKey: p.requestKey,
        userName: p.userName,
        courseName: p.courseName,
        courseId: p.courseId,
        lessonId: p.lessonId,
        detectedAt: now,
      );
      _bumpPendingRevision();
      _showNotification('雨课堂需扫码', '${p.userName} 课程 ${p.courseName} 要求动态二维码，请扫码',
          threadId: p.uid);
      return '这节课要求动态二维码，已转入扫码清单';
    }

    if (code == null) return '网络请求失败';
    // 服务端 msg 是唯一能说明「为什么签不上」的字段，必须带出来
    final msg = api.lastCheckInMsg.trim();
    final reason = msg.isEmpty ? '返回码 $code' : '返回码 $code：$msg';
    _recordSignHistory(
      account: p.userName,
      platform: '雨课堂',
      course: p.courseName,
      signType: '普通签到',
      result: '失败($reason)',
    );
    return '签到失败（$reason）';
  }

  /// 数值兼容：服务端可能给 int / double / 字符串
  static double? _asDouble(dynamic v) {
    if (v == null) return null;
    if (v is num) return v.toDouble();
    return double.tryParse(v.toString());
  }

  /// 读取课堂中心坐标；0,0 与越界值一律视为无效
  static _GeoPoint? _readCenter(Map<String, dynamic> s) {
    final lat = _asDouble(s['centerLat'] ?? s['center_lat']);
    final lng = _asDouble(s['centerLng'] ?? s['center_lng']);
    if (lat == null || lng == null) return null;
    if (lat.abs() < 1e-6 && lng.abs() < 1e-6) return null;
    if (lat.abs() > 90 || lng.abs() > 180) return null;
    return _GeoPoint(lat, lng);
  }

  static final math.Random _rand = math.Random();

  /// 在以 [p] 为圆心、半径 [radiusM] 的圆内随机取一点（最远取半径的 20%，上限 30 米）
  static _GeoPoint _jitterWithinRadius(_GeoPoint p, double radiusM) {
    final maxOffset = math.min(radiusM > 0 ? radiusM * 0.2 : 5.0, 30.0);
    if (maxOffset <= 0.5) return p;

    final theta = _rand.nextDouble() * 2 * math.pi;
    final dist = math.sqrt(_rand.nextDouble()) * maxOffset;
    final dLat = dist * math.cos(theta) / 111320.0;
    final cosLat = math.cos(p.lat * math.pi / 180).abs();
    final dLng =
        cosLat < 1e-6 ? 0.0 : dist * math.sin(theta) / (111320.0 * cosLat);
    return _GeoPoint(p.lat + dLat, p.lng + dLng);
  }

  // ============ 学习通 ============

  /// 学习通：轮询活动列表，对托管/定时账号自动签到
  Future<void> _pollChaoxing({required bool scheduledOnly}) async {
    _pruneChaoxingManualPending();
    final accounts = _accountsForPoll(scheduledOnly: scheduledOnly)
        .where((u) => !u.isRainClassroom)
        .toList();
    if (accounts.isEmpty) return;

    // 按账号遍历：每个托管账号各自拉取课程与活动，避免只签当前会话账号
    for (final user in accounts) {
      final courseList = await CXCourseApi.getCoursesList(userId: user.requestKey);
      if (courseList == null || courseList.isEmpty) continue;

      final api = CXCourseApi(user);
      for (final course in courseList) {
        final classId = course.classId;
        final cpi = course.cpi;
        if (classId.isEmpty || cpi == null || cpi.isEmpty) continue;

        final activeList = await api.getActiveList(course.courseId, classId, cpi);
        if (activeList == null) continue;

        for (final active in activeList) {
          if (active.activeType != ActiveType.signIn &&
              active.activeType != ActiveType.scheduledSignIn) {
            continue;
          }
          if (!active.status) continue;
          // 去重键带账号维度，避免两个账号选了同一门课时互相漏签
          if (_processedIds.contains('${active.id}|${user.uid}')) continue;
          logger.i('轮询发现新签到活动: ${active.name} (账号 ${user.name})');
          await _autoSignChaoxingActive(
              active, course.courseId, classId,
              scheduledOnly: scheduledOnly, courseName: course.name,
              ownerUser: user);
        }
      }
    }
  }

  /// 学习通待手动条目超过 30 分钟自动清理：
  /// 签到活动早已结束，留在清单里只会让用户以为还能签。
  void _pruneChaoxingManualPending() {
    if (_pendingChaoxingManualSigns.isEmpty) return;
    final now = DateTime.now();
    final stale = _pendingChaoxingManualSigns.entries
        .where((e) =>
            now.difference(e.value.detectedAt) > const Duration(minutes: 30))
        .map((e) => e.key)
        .toList();
    if (stale.isEmpty) return;
    for (final k in stale) {
      _pendingChaoxingManualSigns.remove(k);
    }
    _bumpPendingRevision();
  }

  /// 执行学习通单个签到活动的自动签到
  ///
  /// [ownerUser] 为发现该活动的账号（即拥有这门课程的账号）。
  /// 托管签到只应针对「拥有该课程」的账号，不能跨账号误签他人课程。
  Future<void> _autoSignChaoxingActive(
    Active active,
    String courseId,
    String classId, {
    required bool scheduledOnly,
    String? courseName,
    User? ownerUser,
  }) async {
    // 去重键统一带账号维度（activeId|uid），避免多账号选同一门课时互相漏签/误签
    final dedupKey = '${active.id}|${ownerUser?.uid ?? 'unknown'}';
    // 已处理过（成功或已判定无法自动）则不再重复处理，避免重复签到
    if (_processedIds.contains(dedupKey)) return;
    if (_inProgressIds.contains(dedupKey)) return;
    _inProgressIds.add(dedupKey);

    try {
      // 确定签到类型
      SignType signType;
      if (active.signType != null) {
        signType = active.signType!;
      } else {
        final info = await ActiveApi.getActiveInfoWeb(active.id);
        final otherId = info?['otherId'];
        if (otherId == null) {
          _processedIds.add(dedupKey);
          return;
        }
        try {
          signType = getSignTypeFromIndex(int.parse(otherId.toString()));
        } catch (e) {
          _processedIds.add(dedupKey);
          return;
        }
      }

      // 获取需要签到的账号：
      // 只处理「拥有该课程」的账号（ownerUser），而非所有托管账号，
      // 避免账号 A 的课程活动把账号 B 也拉去签到（跨账号误签 bug）。
      // 若未明确传入 ownerUser（如极少数无法归属的调用），则回退到全部托管账号。
      final accounts = ownerUser != null
          ? <User>[ownerUser]
          : _accountsForPoll(scheduledOnly: scheduledOnly);
      if (accounts.isEmpty) {
        _processedIds.add(dedupKey);
        return;
      }

      // 查询各账号签到状态，仅对明确「未签到」(status == 0) 的账号签到，避免重复签到
      final needSign = <User>[];
      for (final user in accounts) {
        final attendInfo = await SignInApi.getAttendInfoWeb(active.id, userId: user.requestKey);
        final status = attendInfo?['status'];
        if (status == 0) {
          // 明确未签到
          needSign.add(user);
        } else if (status == null) {
          // 状态查询失败，无法确定是否已签，跳过以免重复签到
          logger.w('账号 ${user.name} 签到状态查询失败，跳过（避免重复签到）');
        } else {
          // status: 1 已签 / 2 教师代签 / 4-12 请假、缺勤、迟到、早退、过期等，均视为已处理
          logger.i('账号 ${user.name} 已处理（status=$status），跳过');
        }
      }

      if (needSign.isEmpty) {
        logger.i('活动 ${active.name} 所有账号已签到，跳过');
        _processedIds.add(dedupKey);
        return;
      }

      // 二维码/手势/签到码需要现场扫码、手势密码、签到码，均无法从活动详情获取，
      // 记入待手动签到清单，而不是静默跳过
      if (signType == SignType.qrCode ||
          signType == SignType.pattern ||
          signType == SignType.code) {
        final label = _signTypeLabel(signType);
        final courseLabel = courseName ?? active.name;
        final names = needSign.map((u) => u.name).join('、');
        _pendingChaoxingManualSigns[active.id] = PendingChaoxingManual(
          activeId: active.id,
          courseName: courseLabel,
          activeName: active.name,
          signTypeLabel: label,
          accountNames: needSign.map((u) => u.name).toList(),
          detectedAt: DateTime.now(),
        );
        _bumpPendingRevision();
        logger.w('活动「${active.name}」为$label，无法自动签到，'
            '已加入待手动签到清单（待签账号：$names）');
        for (final user in needSign) {
          _recordSignHistory(
            account: user.name,
            platform: '学习通',
            course: courseLabel,
            signType: label,
            result: '需手动签到',
          );
        }
        _processedIds.add(dedupKey);
        return;
      }

      // 加载课程配置（位置/图片自动填充）
      final settings = await CourseSetting.getSettings(courseId);
      final location = settings?.location;
      final imageObjectIds = settings?.imageObjectIds ?? [];

      // 针对不同签到类型执行
      final courseLabel = courseName ?? active.name;
      var allSigned = true;
      for (final user in needSign) {
        final result = await _signForType(
          signType, user, active, courseId, classId, location, imageObjectIds);
        if (result == 'success') {
          logger.i('账号 ${user.name} 自动签到成功: ${active.name}');
          // 标题统一带平台前缀，和雨课堂通知保持一致
          _showNotification(
              '学习通签到成功', '${user.name} 已签到 ${active.name}',
              threadId: user.uid);
          _recordSignHistory(
            account: user.name,
            platform: '学习通',
            course: courseLabel,
            signType: _signTypeLabel(signType),
            result: '成功',
          );
        } else {
          allSigned = false;
          logger.w('账号 ${user.name} 自动签到结果: $result');
          _notifySignFailure(
            '${user.requestKey}|${active.id}',
            '学习通签到失败',
            '${user.name} 课程 $courseLabel 签到未成功'
                '${(result == null || result.isEmpty) ? '' : '：$result'}',
            threadId: user.uid,
          );
          _recordSignHistory(
            account: user.name,
            platform: '学习通',
            course: courseLabel,
            signType: _signTypeLabel(signType),
            result: (result == null || result.isEmpty) ? '失败' : result,
          );
        }
      }

      // 全部签上了：从待手动清单摘掉（可能之前是二维码，后来老师改成了普通签到）
      if (allSigned) markChaoxingManuallySigned(active.id);

      _processedIds.add(dedupKey);
    } catch (e, st) {
      logger.e('自动签到异常: $e\n$st');
    } finally {
      _inProgressIds.remove(dedupKey);
    }
  }

  /// 按签到类型执行签到（不含 UI，直接调 API）
  Future<String?> _signForType(
    SignType signType,
    User user,
    Active active,
    String courseId,
    String classId,
    CourseLocation? location,
    List<String> imageObjectIds,
  ) async {
    final api = SignInApi(user);
    final address = location?.address;
    final lat = double.tryParse(location?.latitude ?? '');
    final lng = double.tryParse(location?.longitude ?? '');

    switch (signType) {
      case SignType.normal:
        String? objectId;
        if (imageObjectIds.isNotEmpty) {
          objectId = imageObjectIds[0];
        }
        return await api.normalSign(courseId, active.id, objectId: objectId);

      case SignType.qrCode:
        logger.w('二维码签到无法自动完成（需要动态二维码内容）: ${active.name}');
        return '二维码签到需要手动扫码';

      case SignType.pattern:
        logger.w('手势签到无法自动完成（需要手势密码）: ${active.name}');
        return '手势签到需要手动输入';

      case SignType.code:
        logger.w('签到码签到无法自动完成（需要签到码）: ${active.name}');
        return '签到码签到需要手动输入';

      case SignType.location:
        var addr = address;
        var la = lat;
        var ln = lng;

        // 没有缓存坐标时：活动详情里有「指定签到地点」文本，地理编码成坐标。
        // 这样托管/定时账号也不用每门课手动配位置。
        if (addr == null || la == null || ln == null) {
          try {
            final info =
                await ActiveApi.getActiveInfoWeb(active.id, userId: user.requestKey);
            final place = info?['locationText']?.toString().trim() ?? '';
            if (place.isNotEmpty) {
              final coord = await geocodePlace(place);
              if (coord != null) {
                addr = place;
                la = coord.latitude;
                ln = coord.longitude;
                await CourseSetting.updateLocation(
                  courseId,
                  CourseLocation(
                    address: place,
                    latitude: la.toString(),
                    longitude: ln.toString(),
                  ),
                );
                logger.i('学习通定位签到：$place 已解析为 '
                    '${la.toStringAsFixed(6)},${ln.toStringAsFixed(6)}');
              }
            }
          } catch (e) {
            logger.w('学习通定位签到：解析地点失败 $e');
          }
        }

        if (addr == null || la == null || ln == null) {
          logger.w('位置签到缺少位置配置: ${active.name}');
          return '位置签到需要先配置位置';
        }
        return await api.locationSign(
          courseId, active.id, addr, la, ln);

      default:
        return '未知签到类型';
    }
  }

  /// 签到失败通知（带冷却）。
  ///
  /// 以前失败只写日志和记录，一条通知都没有——用户以为「通知坏了」，
  /// 或者根本没发现签到没成功。
  void _notifySignFailure(
    String key,
    String title,
    String body, {
    String? threadId,
  }) {
    final now = DateTime.now();
    final last = _failNotifyAt[key];
    if (last != null && now.difference(last) < const Duration(minutes: 10)) {
      return;
    }
    _failNotifyAt[key] = now;
    // 通知列表只留最近 200 条 key，避免长期运行无限增长
    if (_failNotifyAt.length > 200) {
      final cutoff = now.subtract(const Duration(hours: 6));
      _failNotifyAt.removeWhere((_, t) => t.isBefore(cutoff));
    }
    _showNotification(title, body, threadId: threadId);
  }

  void _showNotification(String title, String body, {String? threadId}) {
    // 只看用户开关。以前还附带 `_initialized &&`，服务未初始化时
    // 反而会绕过开关统一发出去，逻辑是反的。
    if (!_config.notifyOnResult) return;

    // 界面内也提示一次：环信 SDK 会注册自己的通知代理，
    // App 在前台时本地通知有可能被它吞掉，这是最后一道保险。
    _showInAppBanner(title, body);

    try {
      NotificationService().show(
        title: title,
        body: body,
        threadId: threadId,
        androidDetails: const AndroidNotificationDetails(
          'auto_sign_channel',
          '自动签到',
          channelDescription: '自动签到结果通知',
          importance: Importance.high,
          priority: Priority.high,
          visibility: NotificationVisibility.public,
        ),
      );

      // 联动灵动岛：签到结果同步到宠物实时活动
      if (title.contains('成功')) {
        _rollLiveCountIfNeeded();
        _liveSignedCount += 1;
        _liveMood = PetMood.happy;
        final account = _extractAccountName(body);
        if (account.isNotEmpty) _liveLastAccounts = account;

        LiveActivity().update(
          statusText: '刚帮你签到成功啦',
          signedAccounts: _liveLastAccounts,
          stats: _liveStats,
          mood: PetMood.happy,
          signedCount: _liveSignedCount,
        );

        // 60 秒后恢复平常心情
        _liveMoodTimer?.cancel();
        _liveMoodTimer = Timer(const Duration(seconds: 60), () {
          _liveMood = PetMood.idle;
          LiveActivity().update(
            statusText: '蜡笔小新正在守护你的课堂',
            signedAccounts: _liveLastAccounts,
            stats: _liveStats,
            mood: PetMood.idle,
            signedCount: _liveSignedCount,
          );
        });
      } else if (title.contains('需手动')) {
        LiveActivity().update(
          statusText: '有个签到你得亲自来',
          signedAccounts: _liveLastAccounts,
          stats: _liveStats,
          mood: PetMood.busy,
          signedCount: _liveSignedCount,
        );
      }
    } catch (e) {
      logger.e('通知失败: $e');
    }
  }

  /// 界面内提示：App 在前台时至少能看到「签到了」。
  /// 批量签到时会有多条，只保留最新一条，避免排队几十秒。
  void _showInAppBanner(String title, String body) {
    final messenger = rootMessengerKey.currentState;
    if (messenger == null) return;
    final now = DateTime.now();
    if (_lastBannerAt != null &&
        now.difference(_lastBannerAt!) < const Duration(milliseconds: 800)) {
      return;
    }
    _lastBannerAt = now;
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(SnackBar(
      duration: const Duration(seconds: 4),
      content: Text(
        '$title · $body',
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
    ));
  }

  DateTime? _lastBannerAt;

  /// 从通知 body 里提取账号名（body 形如「张三 已签到 计算机网络技术A」）。
  String _extractAccountName(String body) {
    final parts = body.split(' ');
    return parts.isNotEmpty ? parts.first : '';
  }

  /// 写入一条签到历史记录（异步、不阻塞签到流程）
  void _recordSignHistory({
    required String account,
    required String platform,
    required String course,
    required String signType,
    required String result,
  }) {
    // 统一走 recordSignResult：课堂页、签到页等其它入口写的是同一条链路，
    // 记录格式和「今日签到」统计口径必须一致
    recordSignResult(
      accountName: account,
      rainClassroom: platform != '学习通',
      courseName: course,
      signType: signType,
      result: result,
    );
  }
}

/// 签到类型的中文描述
String _signTypeLabel(SignType type) {
  switch (type) {
    case SignType.normal:
      return '普通签到';
    case SignType.qrCode:
      return '二维码签到';
    case SignType.pattern:
      return '手势签到';
    case SignType.location:
      return '位置签到';
    case SignType.code:
      return '签到码签到';
  }
}

/// 定位签到处理结果
enum _LocResult {
  /// 这节课不要求定位签到（普通签到成功即可，失败时下一轮照常重试）
  notNeeded,

  /// 已处理完（已签 / 提交成功 / 需手动），可以标记为终态
  done,

  /// 提交失败，下一轮轮询再试
  retry,
}

/// 经纬度点
class _GeoPoint {
  final double lat;
  final double lng;
  const _GeoPoint(this.lat, this.lng);
}
