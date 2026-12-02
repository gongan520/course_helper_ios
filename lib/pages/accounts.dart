import 'package:flutter/foundation.dart' show mapEquals;
import 'package:flutter/material.dart';
import 'package:flutter_speed_dial/flutter_speed_dial.dart';
import 'dart:async';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../session/account.dart';
import '../session/credential.dart';
import '../api/login.dart';
import '../models/user.dart';
import '../platform.dart';
import '../utils/logger.dart';
import '../push/easemob.dart';
import '../push/update.dart';
import '../service/auto_sign.dart';
import '../service/ai_answer.dart';
import '../service/sign_history.dart';
import 'widget/avatar.dart';
import 'login.dart';

class AccountsPage extends StatefulWidget {
  const AccountsPage({super.key});

  @override
  State<AccountsPage> createState() => _AccountsPageState();
}

class _AccountsPageState extends State<AccountsPage> with TickerProviderStateMixin {
  List<User> _accounts = [];
  final Set<String> _selectedAccounts = <String>{};
  bool _isMultiSelectMode = false;
  String? _currentAccountId;
  PlatformType _selectedPlatform = PlatformManager().currentPlatform;
  StreamSubscription? _accountChangeSubscription;
  Map<String, int> _todayCounts = {};
  bool _reloginShowPassword = false;

  /// 后台签到、账号状态变化都不会通知页面，靠定时重读兜底。
  /// 页面常驻在 IndexedStack 里，不主动刷就永远停在打开那一刻的数据。
  Timer? _refreshTimer;

  /// 切到本页签时由 MainPage 调用，立刻刷新一次
  void refresh() => _loadAccounts();

  @override
  void initState() {
    super.initState();
    _loadAccounts();

    // 后台签到成功后「今日签到」计数要跟着变，否则卡片上的数字一直是旧的
    SignHistoryStore().revision.addListener(_onHistoryChanged);

    // 监听账户变更事件
    _accountChangeSubscription =
        AccountChangeNotifier().accountChanges.listen((_) {
          if (mounted) {
            _loadAccounts();
          }
        });

    // 监听环信连接状态变化
    EasemobIM().setConnectionCallback((connected) {
      if (mounted) {
        setState(() {});
      }
    });

    // 每秒重读一次账号与今日签到计数：账号在线状态、签到结果都是
    // 后台线程改的，没有事件通知页面，只能定时兜底。
    // 数据没变时 _loadAccounts 内部会直接 return，不会反复重建卡片。
    _refreshTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) _loadAccounts();
    });
  }

  void _onHistoryChanged() {
    if (mounted) _loadAccounts();
  }

  @override
  void dispose() {
    _refreshTimer?.cancel();
    SignHistoryStore().revision.removeListener(_onHistoryChanged);
    _accountChangeSubscription?.cancel();
    super.dispose();
  }

  Future<void> _loadAccounts() async {
    final counts = <String, int>{};
    try {
      final records = await SignHistoryStore().recent(limit: 50);
      final now = DateTime.now();
      for (final r in records) {
        if (!r.success) continue;
        if (r.time.year == now.year &&
            r.time.month == now.month &&
            r.time.day == now.day) {
          // 键带平台：两个平台的同名账号不能互相计数
          final plat = r.platform == '学习通' ? 'chaoxing' : 'rainClassroom';
          final k = '$plat|${r.accountName}';
          counts[k] = (counts[k] ?? 0) + 1;
        }
      }
    } catch (_) {}

    if (!mounted) return;

    // 定时兜底每 5 秒跑一次，数据没变就别 setState，
    // 否则整页 11 张卡片被反复重建，看着会闪
    final accounts = AccountManager.allAccounts;
    final sameCounts = mapEquals(counts, _todayCounts);
    final sameAccounts = accounts.length == _accounts.length &&
        accounts.every((u) => _accounts.any((o) =>
            o.uid == u.uid &&
            o.platform == u.platform &&
            o.status == u.status &&
            o.name == u.name));
    if (sameCounts &&
        sameAccounts &&
        _currentAccountId == AccountManager.currentSessionId) {
      return;
    }

    setState(() {
      _accounts = accounts;
      _currentAccountId = AccountManager.currentSessionId;
      _todayCounts = counts;
    });
  }

  void _toggleSelection(String userId) {
    setState(() {
      if (_selectedAccounts.contains(userId)) {
        _selectedAccounts.remove(userId);
      } else {
        _selectedAccounts.add(userId);
      }
      if (_selectedAccounts.isEmpty) _isMultiSelectMode = false;
    });
  }

  void _toggleMultiSelect() {
    setState(() {
      _isMultiSelectMode = !_isMultiSelectMode;
      if (!_isMultiSelectMode) _selectedAccounts.clear();
    });
  }

  Future<void> _deleteSelectedAccounts() async {
    if (_selectedAccounts.isNotEmpty) {
      await AccountManager.removeAccounts(_selectedAccounts.toList());
      await _loadAccounts();
      _toggleMultiSelect();
    }
  }

  Future<void> _switchToAccount(User user) async {
    if (user.uid == _currentAccountId) {
      return;
    }
    await AccountManager.setCurrentSession(user.uid);
  }

  Future<void> _navigateToPasswordLogin() async {
    final result = await Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const LoginPage(initialLoginType: 'password')),
    );
    FocusScope.of(context).unfocus();
    if (result == true) {
      await _loadAccounts();
    }
  }

  Future<void> _navigateToCaptchaLogin() async {
    final result = await Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const LoginPage(initialLoginType: 'captcha')),
    );
    FocusScope.of(context).unfocus();
    if (result == true) {
      await _loadAccounts();
    }
  }

  Future<void> _showQRCodeLoginDialog() async {
    final qrState = QRCodeLoginState();

    if (!await qrState.initialize()) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('获取二维码失败')),
        );
      }
      qrState.dispose();
      return;
    }

    qrState.startPolling((bool success) async {
      if (success) {
        final ok = await handleLoginSuccess(context);
        if (ok) {
          final u = AccountManager.currentUser;
          if (u != null) {
            await CredentialStore.save(u.requestKey,
                account: u.phone.isEmpty ? u.uid : u.phone, type: 'qr');
          }
        }
        if (ok && mounted) {
          FocusScope.of(context).unfocus();
          Navigator.pop(context, true);
          await _loadAccounts();
        }
        qrState.dispose();
        return;
      }
      qrState.dispose();
    });

    await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (BuildContext context) {
        return StatefulBuilder(
          builder: (context, setState) {
            qrState.onRefresh = () {
              setState(() {});
            };
            
            return PopScope(
              canPop: true,
              onPopInvokedWithResult: (bool didPop, Object? result) {
                if (didPop) {
                  qrState.isLoginActive = false;
                  qrState.dispose();
                }
              },
              child: AlertDialog(
                title: const Text('二维码登录'),
                content: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 220,
                      height: 220,
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(12),
                        boxShadow: [
                          BoxShadow(
                            color: Colors.grey.withValues(alpha: 0.1),
                            spreadRadius: 2,
                            blurRadius: 8,
                            offset: const Offset(0, 3),
                          ),
                        ],
                      ),
                      child: qrState.qrImageUrl != null
                          ? ClipRRect(
                        borderRadius: BorderRadius.circular(12),
                        child: Image.network(
                          qrState.qrImageUrl!,
                          fit: BoxFit.contain,
                        ),
                      )
                          : qrState.isLoading
                          ? const Center(
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            CircularProgressIndicator(),
                            SizedBox(height: 8),
                            Text('生成中...', style: TextStyle(fontSize: 12)),
                          ],
                        ),
                      )
                          : const Center(
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Icon(Icons.error_outline, size: 48, color: Colors.grey),
                            SizedBox(height: 8),
                            Text('二维码加载失败', style: TextStyle(color: Colors.grey)),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(height: 20),
                    Text(
                      PlatformManager().isChaoxing ?
                      '使用学习通APP扫码登录' : '使用微信扫码登录',
                      textAlign: TextAlign.center,
                      style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w500),
                    ),
                    const SizedBox(height: 8),
                    const Text(
                      '二维码失效时会自动刷新',
                      style: TextStyle(color: Colors.grey, fontSize: 12),
                      textAlign: TextAlign.center,
                    ),
                  ],
                ),
                actions: [
                  TextButton(
                    child: const Text('取消'),
                    onPressed: () {
                      qrState.isLoginActive = false;
                      qrState.dispose();
                      Navigator.pop(context);
                    }
                  ),
                ],
              ),
            );
          },
        );
      },
    );

    qrState.dispose();
  }

  Widget _buildTitle(User user, bool isCurrentAccount) {
    final rain = user.isRainClassroom;
    return Row(
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
          margin: const EdgeInsets.only(right: 6),
          decoration: BoxDecoration(
            color: rain ? const Color(0xFF0C447C) : const Color(0xFF085041),
            borderRadius: BorderRadius.circular(6),
          ),
          child: Text(
            rain ? '雨课堂' : '学习通',
            style: TextStyle(
              fontSize: 10,
              color: rain ? const Color(0xFFB5D4F4) : const Color(0xFF9FE1CB),
            ),
          ),
        ),
        Flexible(child: Text(user.name, overflow: TextOverflow.ellipsis)),
        if (isCurrentAccount)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
            margin: const EdgeInsets.only(left: 8),
            decoration: BoxDecoration(
              color: Theme.of(context).colorScheme.primary,
              borderRadius: BorderRadius.circular(10),
            ),
            child: const Text('当前', style: TextStyle(color: Colors.white, fontSize: 12)),
          ),
      ],
    );
  }

  Widget _buildAccountCard(User user, bool isSelected, bool isCurrent) {
    final scheme = Theme.of(context).colorScheme;
    final cfg = AutoSignService().config;
    final mode = cfg.modeOf(user.requestKey);
    final aiOn = AiAnswerService().isEnabledFor(user.requestKey);
    final today = _todayCounts['${user.platform}|${user.name}'] ?? 0;

    return Card(
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      color: isCurrent ? scheme.primaryContainer : null,
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: _isMultiSelectMode
            ? () => _toggleSelection(user.uid)
            : () => _switchToAccount(user),
        onLongPress: () {
          _toggleMultiSelect();
          _toggleSelection(user.uid);
        },
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  AvatarWidget(key: ValueKey(user.avatar), imageUrl: user.avatar),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        _buildTitle(user, isCurrent),
                        const SizedBox(height: 2),
                        Text(
                          'ID ${user.uid} · ${user.phone}',
                          style: TextStyle(fontSize: 11, color: scheme.outline),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                    ),
                  ),
                  if (!user.status)
                    const Icon(Icons.error_outline, color: Colors.red, size: 20),
                  if (_isMultiSelectMode)
                    Checkbox(
                      value: isSelected,
                      onChanged: (_) => _toggleSelection(user.uid),
                    ),
                ],
              ),
              const SizedBox(height: 6),
              Row(
                children: [
                  Text(
                    user.status ? '在线' : '失效',
                    style: TextStyle(
                      fontSize: 11,
                      color: user.status ? Colors.green : Colors.red,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Text('今日签到 $today',
                      style: TextStyle(fontSize: 11, color: scheme.outline)),
                  if (!user.status)
                    TextButton(
                      onPressed: () => _relogin(user),
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 6),
                        minimumSize: const Size(0, 28),
                      ),
                      child: const Text('重新登录',
                          style: TextStyle(fontSize: 11)),
                    ),
                  const Spacer(),
                  Text('AI',
                      style: TextStyle(fontSize: 11, color: scheme.outline)),
                  Transform.scale(
                    scale: 0.75,
                    child: Switch(
                      value: aiOn,
                      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      onChanged: (v) async {
                        await AiAnswerService()
                            .setEnabledFor(user.requestKey, v);
                        if (mounted) setState(() {});
                      },
                    ),
                  ),
                ],
              ),
              Wrap(
                spacing: 6,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  _modeChip(user, '托管', AutoSignMode.auto, mode),
                  _modeChip(user, '定时', AutoSignMode.scheduled, mode),
                  _modeChip(user, '手动', AutoSignMode.manual, mode),
                  if (mode == AutoSignMode.scheduled)
                    TextButton(
                      onPressed: () => _editSchedule(user),
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 6),
                      ),
                      child: Text(
                        _scheduleLabel(user),
                        style: const TextStyle(fontSize: 11),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _modeChip(
      User user, String label, AutoSignMode target, AutoSignMode current) {
    return ChoiceChip(
      label: Text(label, style: const TextStyle(fontSize: 11)),
      selected: target == current,
      visualDensity: VisualDensity.compact,
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      onSelected: (_) => _setMode(user, target),
    );
  }

  Future<void> _relogin(User user) async {
    _reloginShowPassword = false;
    // 先试着用现有 Cookie 静默恢复，能恢复就不用再登录
    if (await _trySessionRefresh(user)) return;
    final cred = CredentialStore.load(user.requestKey);
    final account =
        (cred?.account.isNotEmpty ?? false) ? cred!.account : user.phone;

    await showDialog<void>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) {
          final hasPassword = cred?.hasPassword == true;
          final showPwd = _reloginShowPassword;

          Widget hint(String text) => Text(
                text,
                style: TextStyle(
                  fontSize: 12,
                  color: Theme.of(context).colorScheme.outline,
                ),
              );

          return AlertDialog(
            title: Text('${user.name} · 重新登录'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('账号：$account'),
                const SizedBox(height: 8),
                if (hasPassword) ...[
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          '密码：${showPwd ? cred!.password : '••••••••'}',
                        ),
                      ),
                      TextButton(
                        onPressed: () => setDialogState(
                            () => _reloginShowPassword = !_reloginShowPassword),
                        style: TextButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          minimumSize: Size.zero,
                          padding: const EdgeInsets.symmetric(horizontal: 6),
                        ),
                        child: Text(showPwd ? '隐藏' : '显示',
                            style: const TextStyle(fontSize: 11)),
                      ),
                    ],
                  ),
                ] else if (cred?.type == 'captcha')
                  hint('未保存密码（上次是验证码登录），需要重新获取验证码')
                else
                  hint('未保存密码（上次是扫码登录），需要重新扫码'),
              ],
            ),
            actions: [
              if (hasPassword)
                FilledButton(
                  onPressed: () {
                    Navigator.pop(dialogContext);
                    _openLogin(user, 'password', cred);
                  },
                  child: const Text('登录'),
                ),
              if (hasPassword || cred?.type == 'captcha')
                TextButton(
                  onPressed: () {
                    Navigator.pop(dialogContext);
                    _openLogin(user, 'captcha', cred);
                  },
                  child: const Text('验证码登录'),
                ),
              TextButton(
                onPressed: () async {
                  Navigator.pop(dialogContext);
                  await _ensureLoginPlatform(user);
                  await _showQRCodeLoginDialog();
                  if (mounted) await _loadAccounts();
                },
                child: const Text('扫码登录'),
              ),
            ],
          );
        },
      ),
    );
  }

  /// 用账号现有 Cookie 拉一次用户信息：成功说明登录态还在，直接复活
  Future<bool> _trySessionRefresh(User user) async {
    try {
      await _ensureLoginPlatform(user);
      final refreshed = user.isRainClassroom
          ? await RCLoginApi(user).getUserInfo()
          : await CXLoginApi(user).getUserInfo();
      if (refreshed == null) return false;
      refreshed.server = user.server;
      await AccountManager.addAccount(refreshed);
      await _loadAccounts();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('${user.name} 登录态已恢复')),
        );
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 登录页按全局平台选接口，重新登录前先把平台切到该账号所属平台
  Future<void> _ensureLoginPlatform(User user) async {
    final target = user.isRainClassroom
        ? PlatformType.rainClassroom
        : PlatformType.chaoxing;
    if (PlatformManager().currentPlatform != target) {
      await PlatformManager().setPlatform(target);
    }
    // 雨课堂账号要回到它自己的服务器，别用另一个服务器的域名去登录
    if (user.isRainClassroom && user.server.isNotEmpty) {
      final server = RainClassroomServerType.values.firstWhere(
        (e) => e.name == user.server,
        orElse: () => PlatformManager().currentServer,
      );
      if (PlatformManager().currentServer != server) {
        await PlatformManager().setServer(server);
      }
    }
    if (mounted) setState(() {});
  }

  Future<void> _openLogin(
      User user, String type, LoginCredential? cred) async {
    await _ensureLoginPlatform(user);
    if (!mounted) return;
    final result = await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => LoginPage(
          initialLoginType: type == 'password' ? 'password' : 'captcha',
          prefillUsername:
              (cred?.account.isNotEmpty ?? false) ? cred!.account : user.phone,
          prefillPassword: type == 'password' ? cred?.password : null,
        ),
      ),
    );
    if (result == true) await _loadAccounts();
  }

  Future<void> _setMode(User user, AutoSignMode mode) async {
    final cfg = AutoSignService().config;
    cfg.setMode(user.requestKey, mode);
    await AutoSignService().updateConfig(cfg);
    if (mode == AutoSignMode.scheduled &&
        cfg.scheduledOf(user.requestKey).timeRanges.isEmpty) {
      await _editSchedule(user);
    }
    if (mounted) setState(() {});
  }

  String _scheduleLabel(User user) {
    final ranges = AutoSignService().config.scheduledOf(user.requestKey).timeRanges;
    if (ranges.isEmpty) return '设置时间';
    return ranges.map((r) => '${r.start}-${r.end}').join(' / ');
  }

  static String _fmtTime(TimeOfDay t) =>
      '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

  Future<void> _editSchedule(User user) async {
    final cfg = AutoSignService().config;
    final scheduled = cfg.scheduledOf(user.requestKey);

    await showDialog<void>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) {
          Future<void> addRange() async {
            final start = await showTimePicker(
              context: context,
              initialTime: const TimeOfDay(hour: 8, minute: 0),
            );
            if (start == null) return;
            final end = await showTimePicker(
              context: context,
              initialTime: start,
            );
            if (end == null) return;
            setDialogState(() {
              scheduled.timeRanges
                  .add(TimeRange(start: _fmtTime(start), end: _fmtTime(end)));
            });
          }

          return AlertDialog(
            title: Text('${user.name} · 定时时间段'),
            content: SizedBox(
              width: double.maxFinite,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (scheduled.timeRanges.isEmpty)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 12),
                      child: Text('还没有时间段'),
                    ),
                  for (var i = 0; i < scheduled.timeRanges.length; i++)
                    ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      title: Text(
                          '${scheduled.timeRanges[i].start} - ${scheduled.timeRanges[i].end}'),
                      trailing: IconButton(
                        icon: const Icon(Icons.delete_outline, size: 18),
                        onPressed: () => setDialogState(
                            () => scheduled.timeRanges.removeAt(i)),
                      ),
                    ),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton.icon(
                      onPressed: addRange,
                      icon: const Icon(Icons.add, size: 18),
                      label: const Text('添加时间段'),
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext),
                child: const Text('完成'),
              ),
            ],
          );
        },
      ),
    );

    await AutoSignService().updateConfig(cfg);
    if (mounted) setState(() {});
  }

  void _showAboutDialog() async {
    final packageInfo = await PackageInfo.fromPlatform();

    if (!mounted) return;

    await showDialog<void>(
      context: context,
      builder: (dialogContext) {
        final colorScheme = Theme.of(dialogContext).colorScheme;

        return AlertDialog(
          title: Row(
            children: [
              Image.asset(
                'images/logo.png',
                width: 40,
                height: 40,
              ),
              const SizedBox(width: 12),
              const Expanded(
                child: Text('JUST DO IT'),
              ),
            ],
          ),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '版本 ${packageInfo.version}',
                  style: TextStyle(color: colorScheme.outline),
                ),
                const SizedBox(height: 12),
                const Text('一个管理学习通、雨课堂课程的应用。'),
                const Text('支持多账号管理、课程查看、活动签到等功能。'),
                const SizedBox(height: 8),
                Row(
                  children: [
                    const Text('开发者：'),
                    GestureDetector(
                      onTap: () async {
                        final Uri url =
                        Uri.parse('https://github.com/gongan520');
                        if (await canLaunchUrl(url)) {
                          await launchUrl(
                            url,
                            mode: LaunchMode.inAppBrowserView
                          );
                        }
                      },
                      child: Text(
                        'gongan520',
                        style: TextStyle(color: colorScheme.primary)
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          actionsOverflowButtonSpacing: 8,
          actions: [
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.start,
                  children: [
                    TextButton.icon(
                      onPressed: () async {
                        Navigator.of(dialogContext).pop();
                        await Update.checkUpdate(ignoreSkip: true);
                      },
                      icon: const Icon(Icons.system_update_alt, size: 18),
                      label: const Text('检查更新'),
                    ),
                    const SizedBox(width: 4),
                    TextButton.icon(
                      onPressed: () async {
                        Navigator.of(dialogContext).pop();
                        final success = await exportLog();
                        if (mounted && success != null) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(content: Text(success ? '日志已分享' : '日志分享失败')),
                          );
                        }
                      },
                      icon: const Icon(Icons.file_upload_outlined, size: 18),
                      label: const Text('导出日志'),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Align(
                  alignment: Alignment.centerRight,
                  child: TextButton(
                    onPressed: () => Navigator.of(dialogContext).pop(),
                    child: const Text('关闭')
                  ),
                ),
              ],
            ),
          ],
        );
      },
    );
  }

  @override
  /// 按平台分组：学习通在前，雨课堂在后
  List<Widget> _buildAccountGroups() {
    final groups = <Widget>[];
    final cfg = AutoSignService().config;
    final cx = _accounts.where((u) => u.isChaoxing).toList();
    final rc = _accounts.where((u) => u.isRainClassroom).toList();

    var auto = 0;
    var scheduled = 0;
    var manual = 0;
    for (final user in _accounts) {
      switch (cfg.modeOf(user.requestKey)) {
        case AutoSignMode.auto:
          auto++;
          break;
        case AutoSignMode.scheduled:
          scheduled++;
          break;
        case AutoSignMode.manual:
          manual++;
          break;
      }
    }

    groups.add(_buildStatsHeader(auto, scheduled, manual));

    void addGroup(String label, List<User> users) {
      if (users.isEmpty) return;
      groups.add(Padding(
        padding: const EdgeInsets.fromLTRB(20, 14, 20, 0),
        child: Text(
          '$label · ${users.length}',
          style: TextStyle(
            fontSize: 12,
            color: Theme.of(context).colorScheme.outline,
          ),
        ),
      ));
      for (final user in users) {
        final isSelected = _selectedAccounts.contains(user.uid);
        final isCurrent = user.uid == _currentAccountId;
        groups.add(_buildAccountCard(user, isSelected, isCurrent));
      }
    }

    addGroup('雨课堂', rc);
    addGroup('学习通', cx);
    return groups;
  }

  Widget _buildStatsHeader(int auto, int scheduled, int manual) {
    final scheme = Theme.of(context).colorScheme;

    Widget item(String value, String label, Color color) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(value,
              style: TextStyle(
                  fontSize: 18, fontWeight: FontWeight.w600, color: color)),
          Text(label, style: TextStyle(fontSize: 11, color: scheme.outline)),
        ],
      );
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 14, 20, 4),
      child: Row(
        children: [
          item('${_accounts.length}', '账号', scheme.onSurface),
          const SizedBox(width: 22),
          item('$auto', '托管', Colors.green),
          const SizedBox(width: 22),
          item('$scheduled', '定时', Colors.orange),
          const SizedBox(width: 22),
          item('$manual', '手动', scheme.outline),
        ],
      ),
    );
  }

  Future<void> _selectPlatform(String key) async {
    if (key == 'chaoxing') {
      await PlatformManager().setPlatform(PlatformType.chaoxing);
    } else {
      final server = RainClassroomServerType.values.firstWhere(
        (e) => e.name == key,
        orElse: () => RainClassroomServerType.yuketang,
      );
      await PlatformManager().setPlatform(PlatformType.rainClassroom);
      await PlatformManager().setServer(server);
    }
    if (mounted) {
      setState(() => _selectedPlatform = PlatformManager().currentPlatform);
    }
  }

  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('账号'),
        backgroundColor: Theme.of(context).colorScheme.primary,
        foregroundColor: Colors.white,
        actions: [
          if (_isMultiSelectMode)
            IconButton(
              icon: const Icon(Icons.delete),
              onPressed: _deleteSelectedAccounts,
              tooltip: '删除选中账号',
            ),
          PopupMenuButton<String>(
            icon: const Icon(Icons.tune),
            tooltip: '平台与服务器',
            onSelected: _selectPlatform,
            itemBuilder: (BuildContext context) {
              final rain = PlatformManager().currentPlatform ==
                  PlatformType.rainClassroom;
              final server = PlatformManager().currentServer;

              Widget row(String label, bool checked) {
                return Row(
                  children: [
                    Expanded(child: Text(label)),
                    if (checked) const Icon(Icons.check, size: 16),
                  ],
                );
              }

              return [
                PopupMenuItem<String>(
                  value: 'chaoxing',
                  child: row('学习通', !rain),
                ),
                const PopupMenuDivider(),
                PopupMenuItem<String>(
                  value: 'yuketang',
                  child: row('雨课堂',
                      rain && server == RainClassroomServerType.yuketang),
                ),
                PopupMenuItem<String>(
                  value: 'pro',
                  child: row('荷塘 · 雨课堂',
                      rain && server == RainClassroomServerType.pro),
                ),
                PopupMenuItem<String>(
                  value: 'changjiang',
                  child: row('长江 · 雨课堂',
                      rain && server == RainClassroomServerType.changjiang),
                ),
                PopupMenuItem<String>(
                  value: 'huanghe',
                  child: row('黄河 · 雨课堂',
                      rain && server == RainClassroomServerType.huanghe),
                ),
              ];
            },
          ),
        ],
      ),
      body: _accounts.isEmpty
          ? const Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Text('暂无账号', style: TextStyle(fontSize: 18, color: Colors.grey)),
            SizedBox(height: 8),
            Text('点击右下角添加账号', style: TextStyle(color: Colors.grey)),
          ],
        ),
      )
          : ListView(
        children: _buildAccountGroups(),
      ),
      floatingActionButton: SpeedDial(
        icon: Icons.add,
        activeIcon: Icons.close,
        spacing: 5,
        spaceBetweenChildren: 2,
        overlayColor: Colors.transparent,
        overlayOpacity: 0.3,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12.0)),
        children: [
          SpeedDialChild(
            child: const Icon(Icons.qr_code),
            label: '二维码登录',
            onTap: _showQRCodeLoginDialog,
          ),
          SpeedDialChild(
            child: const Icon(Icons.sms),
            label: '验证码登录',
            onTap: _navigateToCaptchaLogin,
          ),
          SpeedDialChild(
            child: const Icon(Icons.password),
            label: '密码登录',
            onTap: _navigateToPasswordLogin,
          ),
        ],
      ),
    );
  }
}
