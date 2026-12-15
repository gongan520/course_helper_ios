import 'dart:async';

import 'package:flutter/material.dart';

import '../api/course.dart';
import '../service/auto_sign.dart';
import '../service/sign_history.dart';
import '../session/account.dart';
import '../utils/logger.dart';
import '../utils/tab_navigator.dart';
import 'widget/scan.dart';

/// 签到中心：把雨课堂待签的定位签到、动态二维码，以及最近的签到记录集中在一页。
///
/// 学习通的签到走活动推送/课程页，这里只汇总需要用户动手或需要展示的内容。
class SignCenterPage extends StatefulWidget {
  const SignCenterPage({super.key});

  @override
  State<SignCenterPage> createState() => _SignCenterPageState();
}

class _SignCenterPageState extends State<SignCenterPage> {
  List<SignHistoryRecord> _history = [];
  final Set<String> _busy = {};
  Timer? _refreshTimer;

  /// 切到本页签时由 MainPage 调用，立刻刷新一次
  void refresh() => _loadHistory();

  @override
  void initState() {
    super.initState();
    AutoSignService().pendingLocationRevision.addListener(_onPendingChanged);
    // 后台自动签到会把记录直接写进存储，页面常驻在 IndexedStack 里不会重建，
    // 必须监听存储变更才能看到新的签到结果
    SignHistoryStore().revision.addListener(_onHistoryChanged);
    _loadHistory();
    // 事件可能有遗漏（比如课堂页在别的入口签的），每秒兜底重读。
    // 用户要的是「秒级」：签到完成最多 1 秒就要在页面上看到。
    _refreshTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      setState(() {});
      _loadHistory();
    });
  }

  @override
  void dispose() {
    _refreshTimer?.cancel();
    AutoSignService().pendingLocationRevision.removeListener(_onPendingChanged);
    SignHistoryStore().revision.removeListener(_onHistoryChanged);
    super.dispose();
  }

  void _onPendingChanged() {
    if (mounted) setState(() {});
  }

  void _onHistoryChanged() {
    _loadHistory();
  }

  Future<void> _loadHistory() async {
    final records = await SignHistoryStore().recent(limit: 12);
    if (!mounted) return;
    // 5 秒定时兜底，数据没变不重建
    if (records.length == _history.length) {
      var same = true;
      for (var i = 0; i < records.length; i++) {
        final a = records[i];
        final b = _history[i];
        if (a.time != b.time ||
            a.accountName != b.accountName ||
            a.target != b.target ||
            a.result != b.result) {
          same = false;
          break;
        }
      }
      if (same) return;
    }
    setState(() => _history = records);
  }

  Future<void> _signLocation(PendingLocationSign p) async {
    setState(() => _busy.add(p.key));
    String? err;
    try {
      err = await AutoSignService().signPendingLocation(p);
    } catch (e) {
      err = '签到异常：$e';
    }
    if (!mounted) return;
    setState(() => _busy.remove(p.key));
    _toast(err ?? '签到成功');
    _loadHistory();
  }

  Future<void> _signNormal(PendingNormalSign p) async {
    setState(() => _busy.add(p.key));
    String? err;
    try {
      err = await AutoSignService().signPendingNormal(p);
    } catch (e) {
      err = '签到异常：$e';
    }
    if (!mounted) return;
    setState(() => _busy.remove(p.key));
    _toast(err ?? '签到成功');
    _loadHistory();
  }

  Future<void> _scanFor(PendingQrSign p) async {
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (context) => ScanPage(
          onScanResult: (result) async {
            final user = AccountManager.getAccountByKey(p.requestKey);
            if (user == null) {
              _toast('账号不存在');
              return;
            }
            final code = await RCCourseApi(user)
                .scan(result, preferLessonId: p.lessonId);
            if (code == 0) {
              AutoSignService()
                  .resolveQrPending(p.lessonId, requestKey: user.requestKey);
              _toast('扫码签到成功');
              _loadHistory();
            } else {
              logger.w('扫码签到失败：${p.userName} · ${p.courseName} 返回 $code');
              _toast('扫码签到失败（$code）');
            }
          },
        ),
      ),
    );
    if (mounted) setState(() {});
  }

  void _toast(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final pendingLocations = AutoSignService().pendingLocationSigns.values.toList();
    final pendingNormals = AutoSignService().pendingNormalSigns.values.toList();
    final pendingQrs = AutoSignService().pendingQrSigns.values.toList();
    final pendingChaoxing =
        AutoSignService().pendingChaoxingManualSigns.values.toList();
    final hasPending = pendingLocations.isNotEmpty ||
        pendingNormals.isNotEmpty ||
        pendingQrs.isNotEmpty ||
        pendingChaoxing.isNotEmpty;

    return Scaffold(
      appBar: AppBar(
        title: const Text('签到中心'),
        backgroundColor: scheme.primary,
        foregroundColor: Colors.white,
        actions: [
          TextButton(
            onPressed: _loadHistory,
            child: Text('刷新', style: TextStyle(color: scheme.onPrimary)),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(12, 12, 12, 20),
        children: [
          _buildAccountSummary(scheme),
          const SizedBox(height: 12),
          if (!hasPending && _history.isEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 60),
              child: Center(
                child: Text(
                  '暂无待签到',
                  style: TextStyle(fontSize: 15, color: scheme.outline),
                ),
              ),
            ),
          if (pendingNormals.isNotEmpty) ...[
            _sectionTitle('待签到 · 普通签到', scheme),
            for (final p in pendingNormals) _buildNormalCard(p, scheme),
            const SizedBox(height: 8),
          ],
          if (pendingLocations.isNotEmpty) ...[
            _sectionTitle('待签到 · 定位', scheme),
            for (final p in pendingLocations) _buildLocationCard(p, scheme),
            const SizedBox(height: 8),
          ],
          if (pendingQrs.isNotEmpty) ...[
            _sectionTitle('待处理 · 动态二维码', scheme),
            for (final p in pendingQrs) _buildQrCard(p, scheme),
            const SizedBox(height: 8),
          ],
          if (pendingChaoxing.isNotEmpty) ...[
            _sectionTitle('待处理 · 学习通', scheme),
            for (final p in pendingChaoxing)
              _buildChaoxingCard(p, scheme),
            const SizedBox(height: 8),
          ],
          if (_history.isNotEmpty) ...[
            _sectionTitle('最近记录', scheme),
            for (final r in _history) _buildHistoryRow(r, scheme),
          ],
        ],
      ),
    );
  }

  Widget _buildAccountSummary(ColorScheme scheme) {
    final rain = AccountManager.accountsOf(true).length;
    final cx = AccountManager.accountsOf(false).length;
    final last = AutoSignService().lastPollAt;
    final pollText = last == null
        ? '还没检测过（等待首次轮询）'
        : '上次检查 ${_hhmmss(last)}';
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: scheme.secondaryContainer,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                '双平台同时在线',
                style:
                    TextStyle(fontSize: 12, color: scheme.onSecondaryContainer),
              ),
              const Spacer(),
              Text(
                '雨课堂 $rain · 学习通 $cx',
                style:
                    TextStyle(fontSize: 12, color: scheme.onSecondaryContainer),
              ),
            ],
          ),
          const SizedBox(height: 4),
          // 让用户能确认后台确实在检测，而不是「一点反应没有」
          Text(
            pollText,
            style: TextStyle(
              fontSize: 11,
              color: scheme.onSecondaryContainer,
            ),
          ),
        ],
      ),
    );
  }

  Widget _sectionTitle(String text, ColorScheme scheme) {
    return Padding(
      padding: const EdgeInsets.only(left: 4, bottom: 6, top: 4),
      child: Text(
        text,
        style: TextStyle(fontSize: 12, color: scheme.outline),
      ),
    );
  }

  Widget _buildNormalCard(PendingNormalSign p, ColorScheme scheme) {
    final busy = _busy.contains(p.key);
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: scheme.outlineVariant),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                _platformBadge(true, scheme),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    p.courseName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              '${p.userName} · 检测到普通签到，尚未签',
              style: TextStyle(fontSize: 12, color: scheme.outline),
            ),
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerRight,
              child: FilledButton(
                onPressed: busy ? null : () => _signNormal(p),
                child: busy
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Text('一键签到'),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildLocationCard(PendingLocationSign p, ColorScheme scheme) {
    final busy = _busy.contains(p.key);
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: scheme.outlineVariant),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                _platformBadge(true, scheme),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    p.courseName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              '${p.userName} · ${p.address}',
              style: TextStyle(fontSize: 12, color: scheme.outline),
            ),
            const SizedBox(height: 2),
            Text(
              '坐标已自动配置',
              style: TextStyle(fontSize: 12, color: scheme.outline),
            ),
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerRight,
              child: FilledButton(
                onPressed: busy ? null : () => _signLocation(p),
                child: busy
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Text('一键签到'),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildQrCard(PendingQrSign p, ColorScheme scheme) {
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: scheme.outlineVariant),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                _platformBadge(true, scheme),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    p.courseName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              '${p.userName} · 已确认未签',
              style: TextStyle(fontSize: 12, color: scheme.outline),
            ),
            const SizedBox(height: 2),
            Text(
              '动态码只有服务端能签发，扫一下补上',
              style: TextStyle(fontSize: 12, color: scheme.outline),
            ),
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerRight,
              child: OutlinedButton(
                onPressed: () => _scanFor(p),
                child: const Text('去扫码'),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _platformBadge(bool rain, ColorScheme scheme) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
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
    );
  }

  Widget _buildChaoxingCard(PendingChaoxingManual p, ColorScheme scheme) {
    final accounts = p.accountNames.join('、');
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: scheme.outlineVariant),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                _platformBadge(false, scheme),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    p.courseName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              '${p.signTypeLabel} · 待签：$accounts',
              style: TextStyle(fontSize: 12, color: scheme.outline),
            ),
            const SizedBox(height: 2),
            Text(
              p.activeName,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12, color: scheme.outline),
            ),
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerRight,
              child: OutlinedButton(
                onPressed: () => mainTabNotifier.value = 0,
                child: const Text('去课程页'),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildHistoryRow(SignHistoryRecord r, ColorScheme scheme) {
    final Color iconColor = r.success
        ? Colors.green
        : (r.isPending ? const Color(0xFFB8860B) : scheme.error);
    final IconData icon = r.success
        ? Icons.check_circle_outline
        : (r.isPending ? Icons.schedule : Icons.error_outline);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 7),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(icon, size: 16, color: iconColor),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '${r.platform} · ${r.accountName}',
                  style: const TextStyle(fontSize: 13),
                ),
                Text(
                  r.target,
                  style: TextStyle(fontSize: 11, color: scheme.outline),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                // 失败原因 / 待扫码 / 需手动：以前只写进存储不显示，等于白记
                if (r.result.isNotEmpty && r.result != '成功')
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      r.result,
                      style: TextStyle(fontSize: 11, color: iconColor),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Text(
            _timeLabel(r.time),
            style: TextStyle(fontSize: 11, color: scheme.outline),
          ),
        ],
      ),
    );
  }

  /// 今天只显示时分，更早的带上日期，跨天记录才分得清
  static String _timeLabel(DateTime d) {
    final now = DateTime.now();
    final hm = '${d.hour.toString().padLeft(2, '0')}:'
        '${d.minute.toString().padLeft(2, '0')}';
    final today = DateTime(now.year, now.month, now.day);
    final day = DateTime(d.year, d.month, d.day);
    if (day == today) return hm;
    if (today.difference(day).inDays == 1) return '昨天 $hm';
    return '${d.month.toString().padLeft(2, '0')}-'
        '${d.day.toString().padLeft(2, '0')} $hm';
  }

  /// 精确到秒：「上次检查」要能看出轮询在跳，时分看不出来
  static String _hhmmss(DateTime d) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${two(d.hour)}:${two(d.minute)}:${two(d.second)}';
  }
}
