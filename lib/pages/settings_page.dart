import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../platform.dart';
import '../push/notification.dart';
import '../push/update.dart';
import '../service/ai_answer.dart';
import '../service/auto_sign.dart';
import '../service/live_activity.dart';
import '../service/sign_history.dart';
import '../session/account.dart';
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

  @override
  void initState() {
    super.initState();
    _config = AutoSignService().config;
    _liveEnabled = LiveActivity().isEnabled;
    _loadVersion();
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
    final options = const [10, 30, 60, 120];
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
