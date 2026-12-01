import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../utils/storage.dart';

/// 单条签到历史记录
class SignHistoryRecord {
  final DateTime time;
  final String accountName; // 账号名
  final String platform; // 平台显示名（学习通 / 雨课堂）
  final String target; // 课程 · 签到类型
  final String result; // 结果描述：成功 / 失败：<原因> / 待扫码 / 需手动签到
  final bool success; // 是否签到成功

  SignHistoryRecord({
    required this.time,
    required this.accountName,
    required this.platform,
    required this.target,
    this.result = '',
    bool? success,
  }) : success = success ?? (result == '成功');

  factory SignHistoryRecord.fromJson(Map<String, dynamic> json) {
    final result = json['result']?.toString() ?? '';
    return SignHistoryRecord(
      time: DateTime.fromMillisecondsSinceEpoch(
        (json['time'] as num?)?.toInt() ?? 0,
      ),
      accountName: json['accountName']?.toString() ?? '',
      platform: json['platform']?.toString() ?? '',
      target: json['target']?.toString() ?? '',
      result: result,
      // 旧数据没有 result 字段，只能退回 success
      success: json['success'] as bool? ?? (result == '成功'),
    );
  }

  Map<String, dynamic> toJson() => {
        'time': time.millisecondsSinceEpoch,
        'accountName': accountName,
        'platform': platform,
        'target': target,
        'result': result,
        'success': success,
      };

  /// 结果不适合用绿色对勾展示（待扫码、需手动）时，UI 用中性色
  bool get isPending => result.contains('待扫码') || result.contains('需手动');
}

/// 签到历史记录存储（持久化到本地）
class SignHistoryStore {
  SignHistoryStore._internal();
  static final SignHistoryStore _instance = SignHistoryStore._internal();
  factory SignHistoryStore() => _instance;

  static const _key = 'auto_sign_history';
  static const _maxEntries = 50;

  /// 记录写入/清空时自增，页面监听它自动刷新
  final ValueNotifier<int> revision = ValueNotifier<int>(0);

  List<SignHistoryRecord> _records = [];
  bool _loaded = false;

  Future<void> _ensureLoaded() async {
    if (_loaded) return;
    final raw = StorageManager.prefs.getString(_key);
    if (raw != null && raw.isNotEmpty) {
      try {
        final list = json.decode(raw) as List;
        _records = list
            .map((e) => SignHistoryRecord.fromJson(e as Map<String, dynamic>))
            .toList();
      } catch (_) {
        _records = [];
      }
    }
    _loaded = true;
  }

  /// 最近 [limit] 条记录，按时间倒序
  Future<List<SignHistoryRecord>> recent({int limit = 10}) async {
    await _ensureLoaded();
    final sorted = List<SignHistoryRecord>.from(_records)
      ..sort((a, b) => b.time.compareTo(a.time));
    return sorted.take(limit).toList();
  }

  /// 新增一条记录
  Future<void> add(SignHistoryRecord record) async {
    await _ensureLoaded();
    _records.insert(0, record);
    if (_records.length > _maxEntries) {
      _records = _records.sublist(0, _maxEntries);
    }
    await _save();
    _bump();
  }

  /// 清空所有记录
  Future<void> clear() async {
    await _ensureLoaded();
    _records.clear();
    await _save();
    _bump();
  }

  void _bump() {
    revision.value = revision.value + 1;
  }

  Future<void> _save() async {
    await StorageManager.prefs.setString(
      _key,
      json.encode(_records.map((e) => e.toJson()).toList()),
    );
  }
}

/// 统一的签到记录入口。
///
/// 以前只有 AutoSignService 的自动签到链路会写记录，课堂页批量签到、
/// 学习通签到页手动签到都不写——用户明明签了一堆课，账号页还是
/// 「今日签到 0」、签到中心一条记录都没有。所有签到入口都必须走这里。
void recordSignResult({
  required String accountName,
  required bool rainClassroom,
  required String courseName,
  required String signType,
  required String result,
}) {
  final course = courseName.trim().isEmpty ? '课堂' : courseName.trim();
  unawaited(SignHistoryStore().add(SignHistoryRecord(
    time: DateTime.now(),
    accountName: accountName,
    platform: rainClassroom ? '雨课堂' : '学习通',
    target: '$course · $signType',
    result: result,
    success: result == '成功',
  )));
}
