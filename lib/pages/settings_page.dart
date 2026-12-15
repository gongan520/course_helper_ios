import 'dart:async';

import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:permission_handler/permission_handler.dart';

import '../platform.dart';
import '../push/notification.dart';
import '../push/update.dart';
import '../service/ai_answer.dart';
import '../service/auto_sign.dart';
import '../service/live_activity.dart';
import '../service/sign_history.dart';
import '../session/account.dart';
import '../utils/logger.dart';
import '../utils/tab_navigator.dart';
import 'ai_settings_page.dart';

/// 设置总览：通用 / AI 答题 / 平台 / 数据
class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key});

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  late AutoSignConfig _config;
  bool _liveEnabled = false;
  String _version = '';

  /// 通知权限是否授予（null = 还在查）
  bool? _notifyAllowed;
  Timer? _refreshTimer;

  /// 切到本页签时由 MainPage 调用
  void refresh() {
    if (mounted) setState(() {});
    _checkNotifyPermission();
  }

  @override
  void initState() {
    super.initState();
    _config = AutoSignService().config;
    _liveEnabled = LiveActivity().isEnabled;
    _loadVersion();
    _checkNotifyPermission();
    // 本页数据全是从单例现取的，但页面常驻 IndexedStack 不会自己重建，
    // 不主动刷就会一直显示打开时的旧数据（AI 启用账号数就是典型）。
    // 用 1 秒：用户要的是「秒级」，不能等 5 秒。
    var tick = 0;
    _refreshTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      // 重新绑定配置对象：updateConfig 会替换单例里的 config 引用，
      // 本页若一直拿着旧对象，开关状态会和实际配置脱节
      setState(() => _config = AutoSignService().config);
      // 权限状态不用每秒查，10 秒一次
      if (++tick % 10 == 0) _checkNotifyPermission();
    });
  }

  @override
  void dispose() {
    _refreshTimer?.cancel();
    super.dispose();
  }

  /// 系统通知权限：关着的话签到再成功也弹不出来，
  /// 必须在界面上明说，否则用户只会觉得「通知功能坏了」
  Future<void> _checkNotifyPermission() async {
    bool allowed;
    try {
      final status = await Permission.notification.status;
      allowed = status.isGranted;
    } catch (_) {
      allowed = false;
    }
    if (mounted && allowed != _notifyAllowed) {
      setState(() => _notifyAllowed = allowed);
    }
  }

  Future<void> _openNotificationSettings() async {
    // iOS/Android 都能打开本应用的系统设置页
    await openAppSettings();
    // 从设置页回来再查一次
    await Future.delayed(const Duration(milliseconds: 500));
    await _checkNotifyPermission();
  }

  /// 发一条测试通知，让用户当场判断通知到底通不通
  Future<void> _sendTestNotification() async {
    await _checkNotifyPermission();
    await NotificationService().showTest();
    if (!mounted) return;
    final denied = _notifyAllowed == false;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        duration: const Duration(seconds: 4),
        content: Text(denied
            ? '系统通知权限没开，所以收不到。点上面的提示去设置里打开。'
            : '已发送测试通知。没弹出来的话，去系统设置 → 通知 → 本应用，'
                '确认「允许通知」和「横幅」都开着。'),
      ),
    );
  }

  Future<void> _loadVersion() async {
    try {
      final info = await PackageInfo.fromPlatform();
      if (mounted) setState(() => _version = info.version);
    } catch (_) {}
  }

  Future<void> _saveConfig() async {
    await AutoSignService().updateConfig(_config);
    if (mounted) setState(() {});
  }

  Future<void> _pickInterval() async {
    // 5 秒是实测可用的下限：再快容易被服务端限流
    final options = const [5, 10, 30, 60, 120];
    final value = await showDialog<int>(
      context: context,
      builder: (context) => SimpleDialog(
        title: const Text('检测间隔'),
        children: [
          for (final s in options)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(context, s),
              child: Row(
                children: [
                  Expanded(child: Text(s < 60 ? '$s 秒' : '${s ~/ 60} 分钟')),
                  if (_config.pollIntervalSeconds == s)
                    const Icon(Icons.check, size: 16),
                ],
              ),
            ),
        ],
      ),
    );
    if (value == null) return;
    _config.pollIntervalSeconds = value;
    await _saveConfig();
  }

  Future<void> _pickPlatform() async {
    final rain = PlatformManager().currentPlatform ==
        PlatformType.rainClassroom;
    final server = PlatformManager().currentServer;

    final key = await showDialog<String>(
      context: context,
      builder: (context) => SimpleDialog(
        title: const Text('平台与服务器'),
        children: [
          SimpleDialogOption(
            onPressed: () => Navigator.pop(context, 'chaoxing'),
            child: Row(
              children: [
                const Expanded(child: Text('学习通')),
                if (!rain) const Icon(Icons.check, size: 16),
              ],
            ),
          ),
          const Divider(height: 1),
          for (final entry in const [
            ('yuketang', '雨课堂'),
            ('pro', '荷塘 · 雨课堂'),
            ('changjiang', '长江 · 雨课堂'),
            ('huanghe', '黄河 · 雨课堂'),
          ])
            SimpleDialogOption(
              onPressed: () => Navigator.pop(context, entry.$1),
              child: Row(
                children: [
                  Expanded(child: Text(entry.$2)),
                  if (rain && server.name == entry.$1)
                    const Icon(Icons.check, size: 16),
                ],
              ),
            ),
        ],
      ),
    );
    if (key == null) return;

    if (key == 'chaoxing') {
      await PlatformManager().setPlatform(PlatformType.chaoxing);
    } else {
      final target = RainClassroomServerType.values
          .firstWhere((e) => e.name == key,
              orElse: () => RainClassroomServerType.yuketang);
      await PlatformManager().setPlatform(PlatformType.rainClassroom);
      await PlatformManager().setServer(target);
    }
    if (mounted) setState(() {});
  }

  String get _platformLabel {
    if (PlatformManager().currentPlatform == PlatformType.chaoxing) {
      return '学习通';
    }
    const names = {
      RainClassroomServerType.yuketang: '雨课堂',
      RainClassroomServerType.pro: '荷塘 · 雨课堂',
      RainClassroomServerType.changjiang: '长江 · 雨课堂',
      RainClassroomServerType.huanghe: '黄河 · 雨课堂',
    };
    return names[PlatformManager().currentServer] ?? '雨课堂';
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final rainCount = AccountManager.accountsOf(true).length;
    final cxCount = AccountManager.accountsOf(false).length;
    // 按当前账号列表逐个判定，避免直接数 map 时把历史残留的旧键
    // （纯 uid / 平台:uid 重复）也算进去导致「4/4」虚高。
    final aiEnabled = AccountManager.allAccounts
        .where((u) => AiAnswerService().isEnabledFor(u.requestKey))
        .length;
    final aiModel = AiAnswerService().config.model;

    return Scaffold(
      appBar: AppBar(
        title: const Text('设置'),
        backgroundColor: scheme.primary,
        foregroundColor: Colors.white,
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(12, 12, 12, 24),
        children: [
          _group('通用', [
            SwitchListTile(
              title: const Text('签到结果通知'),
              subtitle: Text(_config.notifyOnResult
                  ? '签到成功或失败时弹系统通知'
                  : '已关闭，签到结果不再提醒'),
              value: _config.notifyOnResult,
              onChanged: (v) {
                setState(() => _config.notifyOnResult = v);
                _saveConfig();
                // 打开时发一条示例，顺手验证系统通知权限
                if (v) NotificationService().showTest();
              },
            ),
            // 权限状态必须明着写：开关开着但系统拦了通知，
            // 用户只会以为「通知功能坏了」，永远查不到原因
            ListTile(
              dense: true,
              leading: Icon(
                _notifyAllowed == null
                    ? Icons.help_outline
                    : (_notifyAllowed!
                        ? Icons.check_circle
                        : Icons.error_outline),
                size: 18,
                color: _notifyAllowed == null
                    ? scheme.outline
                    : (_notifyAllowed! ? Colors.green : scheme.error),
              ),
              title: Text(
                _notifyAllowed == null
                    ? '正在检查系统通知权限…'
                    : (_notifyAllowed!
                        ? '系统通知权限已开启'
                        : '系统通知权限未开启，点此去打开'),
                style: TextStyle(
                  fontSize: 12,
                  color: _notifyAllowed == false ? scheme.error : scheme.outline,
                ),
              ),
              trailing: TextButton(
                onPressed: _sendTestNotification,
                child: const Text('发测试通知', style: TextStyle(fontSize: 12)),
              ),
              onTap: _notifyAllowed == false ? _openNotificationSettings : null,
            ),
            // 发送日志：证明代码有没有走到发通知这一步。
            // 有「已提交系统」但还是收不到 → 系统层问题（权限/横幅/专注模式）；
            // 日志是空的 → 触发路径没执行。省得来回猜。
            if (NotificationService().recentLog.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('最近通知发送记录',
                        style: TextStyle(fontSize: 11, color: scheme.outline)),
                    const SizedBox(height: 2),
                    for (final line
                        in NotificationService().recentLog.take(3))
                      Text(
                        line,
                        style: TextStyle(
                            fontSize: 11, color: scheme.outline),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                  ],
                ),
              ),
            SwitchListTile(
              title: const Text('灵动岛'),
              subtitle: Text(_liveEnabled ? '正在显示' : '后台挂机时显示状态'),
              value: _liveEnabled,
              onChanged: (v) async {
                setState(() => _liveEnabled = v);
                await LiveActivity().setEnabled(v);
                if (v) {
                  await LiveActivity().show(
                    statusText: '蜡笔小新正在守护你的课堂',
                    stats: AutoSignService().liveStats,
                  );
                } else {
                  await LiveActivity().hide();
                }
              },
            ),
            ListTile(
              title: const Text('检测间隔'),
              trailing: Text(
                _config.pollIntervalSeconds < 60
                    ? '${_config.pollIntervalSeconds} 秒'
                    : '${_config.pollIntervalSeconds ~/ 60} 分钟',
                style: TextStyle(fontSize: 12, color: scheme.outline),
              ),
              onTap: _pickInterval,
            ),
            SwitchListTile(
              title: const Text('自动定位签到'),
              subtitle: const Text('托管/定时自动提交；手动模式只配好坐标，由你点一下'),
              value: _config.autoLocationCheckIn,
              onChanged: (v) {
                setState(() => _config.autoLocationCheckIn = v);
                _saveConfig();
              },
            ),
          ]),
          _group('AI 答题', [
            ListTile(
              title: const Text('模型'),
              trailing: Text(aiModel,
                  style: TextStyle(fontSize: 12, color: scheme.outline)),
              onTap: _openAiSettings,
            ),
            ListTile(
              title: const Text('启用的账号'),
              trailing: Text('$aiEnabled / ${AccountManager.allAccounts.length}',
                  style: TextStyle(fontSize: 12, color: scheme.outline)),
              onTap: _openAiSettings,
            ),
          ]),
          _group('平台', [
            ListTile(
              title: const Text('当前平台'),
              subtitle: Text('雨课堂 $rainCount 个 · 学习通 $cxCount 个'),
              trailing: Text(_platformLabel,
                  style: TextStyle(fontSize: 12, color: scheme.outline)),
              onTap: _pickPlatform,
            ),
            const ListTile(
              title: Text('双平台同时运行'),
              subtitle: Text('账号合并显示，托管两条链路并行'),
              trailing: Icon(Icons.check_circle_outline, size: 18),
            ),
          ]),
          _group('数据', [
            ListTile(
              title: const Text('签到记录 / 待签清单'),
              trailing: const Icon(Icons.chevron_right, size: 18),
              onTap: () => mainTabNotifier.value = 1,
            ),
            ListTile(
              title: const Text('清空签到记录'),
              onTap: _clearHistory,
            ),
          ]),
          _group('关于', [
            ListTile(
              title: const Text('版本'),
              trailing: Text(_version.isEmpty ? '—' : _version,
                  style: TextStyle(fontSize: 12, color: scheme.outline)),
            ),
            ListTile(
              title: const Text('检查更新'),
              trailing: const Icon(Icons.chevron_right, size: 18),
              onTap: () => Update.checkUpdate(ignoreSkip: true),
            ),
            ListTile(
              leading: const Icon(Icons.file_upload_outlined, size: 20),
              title: const Text('导出日志'),
              subtitle: const Text('签到失败时把日志发给开发者，直接看服务端返回'),
              trailing: const Icon(Icons.chevron_right, size: 18),
              onTap: () async {
                final success = await exportLog();
                if (!mounted || success == null) return;
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text(success ? '日志已分享' : '日志分享失败')),
                );
              },
            ),
          ]),
        ],
      ),
    );
  }

  Widget _group(String title, List<Widget> children) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(left: 6, bottom: 4),
            child: Text(title,
                style: TextStyle(fontSize: 12, color: scheme.outline)),
          ),
          Card(
            elevation: 0,
            margin: EdgeInsets.zero,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
              side: BorderSide(color: scheme.outlineVariant),
            ),
            child: Column(children: children),
          ),
        ],
      ),
    );
  }

  void _openAiSettings() {
    Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const AiSettingsPage()),
    ).then((_) {
      if (mounted) setState(() {});
    });
  }

  Future<void> _clearHistory() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('清空签到记录'),
        content: const Text('只清空本机的记录，不影响任何平台数据。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('清空'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await SignHistoryStore().clear();
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('已清空')));
  }
}
