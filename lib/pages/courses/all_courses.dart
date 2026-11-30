import 'package:flutter/material.dart';

import '../../api/course.dart';
import '../../models/course.dart';
import '../../models/user.dart';
import '../../session/account.dart';
import '../../utils/logger.dart';
import 'content.dart';
import '../presentation.dart';

class _OwnedCourse {
  final User user;
  final Course course;
  _OwnedCourse(this.user, this.course);
}

/// 全部账号的课程聚合：雨课堂取正在上课的课，学习通取在修课程。
class AllCoursesPage extends StatefulWidget {
  const AllCoursesPage({super.key});

  @override
  State<AllCoursesPage> createState() => _AllCoursesPageState();
}

class _AllCoursesPageState extends State<AllCoursesPage> {
  List<_OwnedCourse> _items = [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    final accounts =
        AccountManager.allAccounts.where((u) => u.status).toList();

    final results = await Future.wait(accounts.map((user) async {
      try {
        final list = user.isRainClassroom
            ? await RCCourseApi.getCoursesList(null, user.requestKey)
            : await CXCourseApi.getCoursesList(userId: user.requestKey);
        return [for (final c in list ?? <Course>[]) _OwnedCourse(user, c)];
      } catch (e) {
        logger.w('聚合课程：${user.name} 拉取失败 $e');
        return <_OwnedCourse>[];
      }
    }));

    final all = results.expand((e) => e).toList();
    if (!mounted) return;
    setState(() {
      _items = all;
      _loading = false;
    });
  }

  void _open(_OwnedCourse item) {
    final course = item.course;
    if (item.user.isRainClassroom) {
      if (course.lessonId == null) return;
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => PresentationPage(
            lessonId: course.lessonId!,
            title: course.name,
          ),
        ),
      );
      return;
    }
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => CourseContentPage(
          courseId: course.courseId,
          courseName: course.name,
          classId: course.classId,
          cpi: course.cpi ?? '',
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: const Text('全部账号的课程'),
        backgroundColor: scheme.primary,
        foregroundColor: Colors.white,
      ),
      body: RefreshIndicator(
        onRefresh: _load,
        child: _loading
            ? const Center(child: CircularProgressIndicator())
            : _items.isEmpty
                ? ListView(
                    physics: const AlwaysScrollableScrollPhysics(),
                    padding: const EdgeInsets.only(top: 120),
                    children: [
                      Center(
                        child: Text('没有可显示的课程',
                            style: TextStyle(color: scheme.outline)),
                      ),
                    ],
                  )
                : ListView.builder(
                    physics: const AlwaysScrollableScrollPhysics(),
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    itemCount: _items.length,
                    itemBuilder: (context, index) =>
                        _buildCard(_items[index], scheme),
                  ),
      ),
    );
  }

  Widget _buildCard(_OwnedCourse item, ColorScheme scheme) {
    final user = item.user;
    final course = item.course;
    final rain = user.isRainClassroom;
    final subtitle = user.isRainClassroom
        ? '雨课堂 · ${user.name}'
        : '学习通 · ${user.name}';

    return Card(
      margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: scheme.outlineVariant),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: () => _open(item),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 6, vertical: 1),
                    decoration: BoxDecoration(
                      color: rain
                          ? const Color(0xFF0C447C)
                          : const Color(0xFF085041),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      rain ? '雨课堂' : '学习通',
                      style: TextStyle(
                        fontSize: 10,
                        color: rain
                            ? const Color(0xFFB5D4F4)
                            : const Color(0xFF9FE1CB),
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      course.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                          fontSize: 14, fontWeight: FontWeight.w600),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                '${course.teacher} · $subtitle',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11, color: scheme.outline),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
