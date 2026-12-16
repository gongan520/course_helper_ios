import 'api_service.dart';
import '../utils/encrypt.dart';
import '../utils/logger.dart';
import '../models/active.dart';
import '../models/course.dart';

class CXCourseApi extends Api {
  CXCourseApi([super.user]);

  /// 获取课程列表
  static Future<Map<String, dynamic>?> getCourses({String? userId}) async {
    final url = 'https://mooc1-api.chaoxing.com/mycourse/backclazzdata?view=json&getTchClazzType=1&mcode=';
    
    final response = await ApiService.sendRequest(url, userId: userId);
    return response?.data;
  }

  /// 获取处理后的课程列表
  static Future<List<Course>?> getCoursesList({String? userId}) async {
    final coursesData = await getCourses(userId: userId);
    
    if (coursesData == null || coursesData['result'] != 1) {
      return null;
    }

    List<Course> courses = [];
    List<dynamic> channelList = coursesData['channelList'];

    for (var channel in channelList) {
      if (channel['content']['course'] != null) {
        courses.add(Course.fromCXJson(channel));
      }
    }

    return courses.where((course) => course.state).toList();
  }

  /// 获取加入课程时间作为参数
  Future<String?> getJoinClassTime(String courseId, String classId, String cpi) async {
    final url = 'https://mooc1-api.chaoxing.com/gas/clazzperson';
    final params = {
      'courseid': courseId,
      'clazzid': classId,
      'userid': user!.uid,
      'personid': cpi,
      'view': 'json',
      'fields': 'clazzid,popupagreement,personid,clazzname,createtime'
    };

    final response = await ApiService.sendRequest(url, params: params, userId: user?.requestKey);
    if (response == null) return null;

    return response.data['data'][0]['createtime'];
  }

  /// 获取任务活动列表
  Future<Map<String, dynamic>?> getTaskActivityList(String courseId, String classId, String cpi, String joinClassTime) async {
    final url = 'https://mobilelearn.chaoxing.com/ppt/activeAPI/taskactivelist';

    final params = {
      'courseId': courseId,
      'classId': classId,
      'uid': user!.uid,
      'cpi': cpi,
      'joinclasstime': joinClassTime
    };
    params.addAll(EncryptionUtil.getEncParams(params));

    final response = await ApiService.sendRequest(url, method: 'GET', params: params, userId: user?.requestKey);
    return response?.data;
  }

  /// 获取任务活动列表（Web）
  static Future<Map<String, dynamic>?> getTaskActivityListWeb(String courseId, String classId, {String? userId}) async {
    final url = 'https://mobilelearn.chaoxing.com/v2/apis/active/student/activelist';

    final timeStampMS = DateTime.now().millisecondsSinceEpoch.toString();
    final params = {
      'fid': '0',
      'courseId': courseId,
      'classId': classId,
      'showNotStartedActive': '0',
      '_': timeStampMS
    };

    final response = await ApiService.sendRequest(url, method: 'GET', params: params, userId: userId);
    return response?.data;
  }

  /// 获取合并处理后的活动列表
  Future<List<Active>?> getActiveList(String courseId, String classId, String cpi) async {
    final joinClassTime = await getJoinClassTime(courseId, classId, cpi) ?? '';
      
    final results = await Future.wait([
      getTaskActivityList(courseId, classId, cpi, joinClassTime),
      getTaskActivityListWeb(courseId, classId, userId: user?.requestKey),
    ]);
      
    final taskData = results[0];
    final webTaskData = results[1];

    if (taskData == null || webTaskData == null) {
      return null;
    }

    List<Active> contentList = [];
    List<dynamic> activeList = taskData['activeList'];
    List<dynamic> webActiveList = webTaskData['data']['activeList'];

    Map<String, dynamic> activeMap = {
      for (var activeItem in webActiveList) activeItem['id'].toString(): activeItem
    };

    for (var activeData in activeList) {
      Active active = Active.fromJson(activeData);
      String activeId = activeData['id'].toString();

      if (activeMap.containsKey(activeId)) {
        var activeItem = activeMap[activeId];
        if (active.status) {
          if (active.description.isEmpty) {
            active.description = activeItem['nameFour'];
          }
        }

        if (active.activeType == ActiveType.signIn ||
            active.activeType == ActiveType.signOut) {
          final otherId = activeItem['otherId'];
          if (otherId != null) {
            try {
              active.signType = getSignTypeFromIndex(int.parse(otherId));
            } catch (e) {
              logger.e('解析 otherId 失败：$otherId, 错误：$e');
            }
          }
        }
      }
      contentList.add(active);
    }

    return contentList;
  }
}

class RCCourseApi extends Api {
  RCCourseApi([super.user]);

  // userId -> [bearerToken, lessonToken]
  static final Map<String, List<String>> _tokens = {};

  /// 获取当前用户的 bearerToken
  ///
  /// 先看 checkIn 成功时记下的，再回退到拦截器从任意响应 set-auth
  /// 捕获的（登录等接口就下发）。没有它，/api/v3 的鉴权 GET 全 401。
  String? get bearerToken {
    final uid = user!.uid;
    final own = _tokens[uid]?[0];
    if (own != null && own.isNotEmpty) return own;
    final captured = ApiService.rainAuth[uid];
    return (captured != null && captured.isNotEmpty) ? captured : null;
  }

  String? get lessonToken => _tokens[user!.uid]?[1];

  void _setToken(String bearerToken, String lessonToken) {
    _tokens[user!.uid] = [bearerToken, lessonToken];
    if (bearerToken.isNotEmpty) {
      ApiService.rainAuth[user!.uid] = bearerToken;
    }
  }

  static Future<Map<String, dynamic>?> getCourses({String? userId}) async {
    final url = '/v/course_meta/learning_list/';
    final response = await ApiService.sendRequest(url, userId: userId);
    return response?.data;
  }

  /// 获取该账号自己选修的全部课程 ID 集合（权威归属数据源）。
  ///
  /// 直接来自 `/v/course_meta/learning_list/`（学习列表），这是账号真正选修的课，
  /// 不包含「历史上被 joinIfNotIn 误拉进别人教室」的脏数据。
  ///
  /// 返回 null 表示「拿不到权威数据」（接口失败 / 结构异常），
  /// 此时调用方应当**跳过该账号的自动签到**而不是放行 —— 宁可不签，不可串签。
  static Future<Set<String>?> getOwnCourseIds({String? userId}) async {
    final courses = await getCourses(userId: userId);
    if (courses == null) return null;

    final data = courses['data'];
    if (data is! List || data.isEmpty) return null;

    final ids = <String>{};
    for (final item in data) {
      if (item is! Map) continue;
      // 兼容多种字段名：course_id / courseId / id，以及嵌套的 course 对象
      final direct = item['course_id'] ??
          item['courseId'] ??
          item['id'];
      if (direct != null && direct.toString().isNotEmpty) {
        ids.add(direct.toString());
        continue;
      }
      // 有些版本把课程对象嵌在 course 字段下
      final nested = item['course'];
      if (nested is Map) {
        final nid = nested['course_id'] ?? nested['id'];
        if (nid != null && nid.toString().isNotEmpty) {
          ids.add(nid.toString());
        }
      }
    }
    if (ids.isEmpty) return null;
    return ids;
  }

  /// 获取正在上课的课程
  static Future<List<dynamic>?> getOnLesson({String? userId}) async {
    // final url = '/api/v3/classroom/on-lesson-upcoming-exam';
    final url = '/api/v3/classroom/on-lesson';
    final response = await ApiService.sendRequest(url, userId: userId);
    if (response?.data['code'] == 0){
      return response?.data['data']['onLessonClassrooms'];
    }
    return null;
  }

  /// 获取处理后的课程列表
  static Future<List<Course>?> getCoursesList([List<dynamic>? onLessonCourses, String? userId]) async {
    late Map<String, dynamic>? courses;
    if (onLessonCourses == null) {
      final results = await Future.wait([getCourses(userId: userId), getOnLesson(userId: userId)]);
      courses = results[0] as Map<String, dynamic>?;
      onLessonCourses = results[1] as List<dynamic>?;
    } else {
      courses = await getCourses(userId: userId);
    }

    if (courses == null || onLessonCourses == null) {
      return null;
    }
    final data = courses['data'];
    if (data == null || data.isEmpty || onLessonCourses.isEmpty) {
      return null;
    }

    Map<String, dynamic> coursesMap = {
      for (var courseItem in courses['data']) courseItem['course_id'].toString(): courseItem
    };

    List<Course> contentList = [];

    for (var onLessonCourseItem in onLessonCourses){
      final String courseId = onLessonCourseItem['courseId'];
      if (coursesMap.containsKey(courseId)) {
        var courseItem = coursesMap[courseId];
        courseItem['lesson_id'] = onLessonCourseItem['lessonId'];
        final courseObject = Course.fromRCJson(courseItem);
        contentList.add(courseObject);
      }
    }

    return contentList;
  }

  /// 签到（进入课堂 + 获取 lessonToken）
  ///
  /// [source] 入口编号：21 扫码 / 42 App 扫码 / 46 通用 / 5 普通 / 1 普通。
  ///
  /// 2026-12 官方新版流程（所有可用实现一致）：
  ///   POST /api/v3/app/qr-code/verify {qrContent, qrTime} → ticket
  ///   POST /api/v3/lesson/checkin {source:21, lessonId,
  ///        joinIfNotIn:true, ticket} → code 0 + lessonToken
  /// 缺 `ticket` 对动态码课必返 50070；不扫码的普通课不带 ticket
  /// 且必须带 `joinIfNotIn:true`，否则同样可能被拒。
  Future<int?> checkIn(String lessonId,
      {int source = 46, String? ticket, bool joinIfNotIn = true}) async {
    final url = '/api/v3/lesson/checkin';
    final jsonData = <String, dynamic>{
      'source': source,
      'lessonId': lessonId,
      'joinIfNotIn': joinIfNotIn,
    };
    if (ticket != null && ticket.isNotEmpty) {
      jsonData['ticket'] = ticket;
    }
    final response = await ApiService.sendRequest(
      url,
      method: 'POST',
      body: jsonData,
      headers: _authHeaders,
      userId: user?.requestKey,
    );
    if (response == null) {
      lastCheckInCode = null;
      lastCheckInMsg = '网络请求失败';
      return null;
    }

    final data = response.data;
    // 服务端结构可能变（data 为空/为字符串），这里全部按宽松方式取，
    // 避免一个字段缺失就抛异常，让签到表现成「毫无反应」
    final int code =
        (data is Map && data['code'] is int) ? data['code'] as int : -1;
    lastCheckInCode = code;
    lastCheckInMsg =
        (data is Map ? (data['msg'] ?? data['message'] ?? '') : '').toString();

    if (code == 0) {
      // 雨课堂更新后可能不再下发 set-auth：以前这里 `!` 强解，
      // 缺失会直接抛空指针，整个签到链路中断且没有任何提示。
      final newBearer = response.headers.value('set-auth');
      final lesson = (data is Map && data['data'] is Map)
          ? (data['data']['lessonToken'] ?? '').toString()
          : '';
      final oldBearer = bearerToken;
      final oldLesson = lessonToken;

      final bearer = (newBearer != null && newBearer.isNotEmpty)
          ? newBearer
          : (oldBearer ?? '');
      final lessonOut = lesson.isNotEmpty ? lesson : (oldLesson ?? '');
      // 两个都空说明返回结构和预期完全不同，仍然算签到成功（code=0），
      // 但不覆盖已有 token，后面的课堂接口继续用 Cookie。
      if (bearer.isNotEmpty || lessonOut.isNotEmpty) {
        _setToken(bearer, lessonOut);
      }
      return 0;
    } else {
      return code;
    }
  }

  /// 最近一次 checkIn 的服务端原始返回。
  ///
  /// 失败时签到记录里光写「返回码 xxx」用户看不懂，
  /// msg 常常才是真正的拒签原因（不在签到范围、人脸校验、已截止等）。
  int? lastCheckInCode;
  String lastCheckInMsg = '';

  /// 扫码签到总入口（扫老师屏幕上的二维码，或自动取到的动态码）。
  ///
  /// 2026-12-11 官方新版动态二维码完整链路（多个可用实现一致）：
  ///   1. POST /api/v3/app/qr-code/verify  {qrContent, qrTime}
  ///        → data.{ticket, lessonId, role}
  ///   2. POST /api/v3/app/scan {url}
  ///        → data.value = lessonId（旧链接/普通码也靠它）
  ///   3. POST /api/v3/lesson/checkin
  ///        {source:21, lessonId, joinIfNotIn:true, ticket}
  /// ticket 是「本账号用二维码原文 + 当前时间」向服务端换的一次性凭证；
  /// 以前把 URL 里的 c 直接当 ticket，服务端不认 → 50070。
  /// 必须带 x-app-flow:v3 + version:1.3.7 请求头，否则 scan 直接 51203。
  Future<int?> scan(String qrCodeUrl, {String? preferLessonId}) async {
    final raw = qrCodeUrl.trim();
    if (raw.isEmpty) return null;

    // 纯数字（lessonId）不是二维码，直接拒绝，别浪费请求
    if (RegExp(r'^\d+$').hasMatch(raw)) {
      logger.w('扫码内容为纯数字，不是二维码: $raw');
      lastCheckInCode = 50033;
      lastCheckInMsg = '扫码内容不是有效二维码';
      return 50033;
    }

    final host = ApiService.serverHostOf(user);
    final qrContent = raw.startsWith('/') ? '$host$raw' : raw;

    // 裸 c 值（服务端字段拼不出完整 URL 时的兜底）：直接走 ticket 提交流程
    if (!qrContent.contains('/') && qrContent.length >= 16) {
      return _signInWithTicket(qrContent, preferLessonId: preferLessonId);
    }

    // 1) verify 换票
    String? ticket;
    String? verifyLessonId;
    try {
      final resp = await ApiService.sendRequest(
        '/api/v3/app/qr-code/verify',
        method: 'POST',
        body: {
          'qrContent': qrContent,
          'qrTime': DateTime.now().millisecondsSinceEpoch,
        },
        headers: _authHeaders,
        userId: user?.requestKey,
      );
      final body = resp?.data;
      if (body is Map && body['code'] is int) {
        final code = body['code'] as int;
        final msg = (body['msg'] ?? '').toString();
        logger.i('动态码 verify: code=$code msg=$msg');
        if (code == 0 && body['data'] is Map) {
          final d = body['data'] as Map;
          ticket = (d['ticket'] ?? '').toString();
          verifyLessonId =
              (d['lessonId'] ?? d['lesson_id'] ?? '').toString();
          logger.i(
              '动态码 verify 成功: lessonId=$verifyLessonId ticket长度=${ticket.length}');
        }
      }
    } catch (e) {
      logger.w('动态码 verify 异常: $e');
    }

    // 2) app/scan 换 lessonId（兼容旧版链接 / 普通二维码 / 邀请码）
    String? lessonId = verifyLessonId;
    int? scanCode;
    try {
      final resp = await ApiService.sendRequest(
        '/api/v3/app/scan',
        method: 'POST',
        body: {'url': qrContent},
        headers: _authHeaders,
        userId: user?.requestKey,
      );
      final body = resp?.data;
      if (body is Map && body['code'] is int) {
        scanCode = body['code'] as int;
        final msg = (body['msg'] ?? '').toString();
        logger.i('扫码 scan: code=$scanCode msg=$msg');
        if (scanCode == 0 && body['data'] is Map) {
          final d = body['data'] as Map;
          final v = d['value'] ?? d['lessonId'];
          if (v != null && v.toString().isNotEmpty) {
            lessonId = v.toString();
          }
        } else if (scanCode != 0 && (lessonId == null || lessonId.isEmpty)) {
          lastCheckInCode = scanCode;
          lastCheckInMsg = msg;
        }
      }
    } catch (e) {
      logger.w('扫码 scan 异常: $e');
    }

    // 3) 仍没有 lessonId：从当前正在上的课里取（动态码 URL 不含 lessonId）
    if (lessonId == null || lessonId.isEmpty) {
      lessonId = await _pickOnLessonId(preferLessonId: preferLessonId);
    }
    if (lessonId == null || lessonId.isEmpty) {
      logger.w('扫码后仍未拿到 lessonId（scanCode=$scanCode）');
      return lastCheckInCode ?? scanCode ?? 50033;
    }

    // 4) 带 ticket 提交（新版动态码的标准路径）
    if (ticket != null && ticket.isNotEmpty) {
      for (final source in const [21, 46]) {
        final code = await checkIn(lessonId, source: source, ticket: ticket);
        logger.i('动态码 ticket 提交 source=$source 返回 $code');
        if (code == 0) return 0;
      }
    }

    // 5) 旧链路：不带 ticket 直签（普通二维码 / 邀请码课堂）
    for (final source in const [21, 42, 46]) {
      final code = await checkIn(lessonId, source: source);
      logger.i('扫码后直接签到 source=$source 返回 $code');
      if (code == 0) return 0;
    }

    // 6) 兜底：把 URL 里的 c 当 ticket 再提交一次（兼容旧服务端）
    final c = Uri.tryParse(qrContent)?.queryParameters['c'] ?? '';
    if (c.isNotEmpty && c != ticket) {
      for (final source in const [21, 46]) {
        final code = await checkIn(lessonId, source: source, ticket: c);
        logger.i('动态码 c 值 ticket 提交 source=$source 返回 $code');
        if (code == 0) return 0;
      }
    }
    return lastCheckInCode;
  }

  /// 从「正在上的课」里取 lessonId；有 preferLessonId 时优先匹配它。
  Future<String?> _pickOnLessonId({String? preferLessonId}) async {
    try {
      final onLesson = await getOnLesson(userId: user?.requestKey);
      if (onLesson == null || onLesson.isEmpty) return preferLessonId;
      final ids = <String>[];
      for (final e in onLesson) {
        if (e is Map && e['lessonId'] != null) {
          final id = e['lessonId'].toString();
          if (id.isNotEmpty) ids.add(id);
        }
      }
      if (preferLessonId != null &&
          preferLessonId.isNotEmpty &&
          (ids.isEmpty || ids.contains(preferLessonId))) {
        return preferLessonId;
      }
      return ids.isNotEmpty ? ids.first : preferLessonId;
    } catch (e) {
      logger.w('动态码取 on-lesson 失败: $e');
      return preferLessonId;
    }
  }

  /// 裸 ticket（服务端字段直接给出的码值）提交。
  Future<int?> _signInWithTicket(String ticket, {String? preferLessonId}) async {
    final lessonId =
        await _pickOnLessonId(preferLessonId: preferLessonId);
    if (lessonId == null || lessonId.isEmpty) return null;

    for (final source in const [21, 46, 1]) {
      final code = await checkIn(lessonId, source: source, ticket: ticket);
      logger.i('动态码 ticket 签到 source=$source 返回 $code');
      if (code == 0) return 0;
    }
    return lastCheckInCode;
  }

  /// 从课堂相关接口里找「当前动态二维码」的内容。
  ///
  /// 50070 的码由服务端签发，客户端算不出；但如果服务端把码下发给学生端
  /// （签到详情 / 课堂信息 / 签到列表里的某个 url、code 字段），这里就能捞到，
  /// 再交给 `/api/v3/app/scan` 完成自动签到。
  ///
  /// 全部接口都没有码时返回 null，调用方回退到「去扫码」卡片。
  Future<String?> fetchDynamicQrPayload(String lessonId) async {
    // 之前这里要求必须有 Bearer——但 2026-12 服务端所有响应都不下发
    // set-auth（诊断日志：响应无 set-auth: /api/v3/user/login/app），
    // 08:14 日志实证：这四个接口在 50070 窗口内没有 Bearer 时全部 401
    // 空 body（每轮 4 个 401 + 堆栈）。不要再白发请求，
    // 明确记录「无 Bearer 跳过取码」，和「服务端未下发码」区分开。
    final token = bearerToken;
    if (token == null || token.isEmpty) {
      logger.i('动态二维码：无 Authorization，跳过取码（这些接口必 401）');
      return null;
    }

    final paths = <String>[
      '/api/v3/lesson/checkin/detail?lessonId=$lessonId',
      '/api/v3/lesson/basic-info?lessonId=$lessonId',
      '/api/v3/lesson/checkin-list?lessonId=$lessonId',
      '/api/v3/lesson/location-checkin/eligibility?lessonId=$lessonId',
    ];
    for (final path in paths) {
      try {
        final response = await ApiService.sendRequest(
          path,
          headers: {..._webHeaders, ...?_authHeaders},
          overrideBaseHeaders: true,
          userId: user?.requestKey,
        );
        final payload = _findQrPayload(response?.data);
        if (payload != null && payload.isNotEmpty) {
          final full = _normalizeQrPayload(payload);
          logger.i('动态二维码：从 $path 拿到候选内容');
          return full;
        }
        // 服务端不一定下发整条 URL，也可能只把码值拆成 c / t / s 字段
        final assembled = _assembleDynamicQr(response?.data);
        if (assembled != null) {
          logger.i('动态二维码：从 $path 的 c/t/s 字段拼出链接');
          return assembled;
        }
      } catch (e) {
        logger.w('动态二维码：查询 $path 失败 $e');
      }
    }
    return null;
  }

  Map<String, String>? get _authHeaders {
    final token = bearerToken;
    if (token == null || token.isEmpty) return null;
    return {'authorization': 'Bearer $token'};
  }

  /// 网页端请求头（xtbz + 同源 Referer）。
  ///
  /// 2026-12 起 app 头 + app 会话调 eligibility / checkin/detail 这类
  /// 网页端接口会被网关 401（空 body）——而且服务端根本不下发 set-auth，
  /// 拿不到 Bearer。网页端是用 cookie + Referer 调这些接口的，
  /// 所以这里直接按网页端那套头发。
  Map<String, String> get _webHeaders {
    final host = ApiService.serverHostOf(user);
    return {
      'user-agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) '
          'AppleWebKit/537.36 (KHTML, like Gecko) Chrome/123.0.0.0 Safari/537.36',
      'xtbz': 'ykt',
      'accept': 'application/json, text/plain, */*',
      'content-type': 'application/json',
      'referer': '$host/v2/web/index',
    };
  }

  /// 相对路径补上当前雨课堂域名；裸码原样返回（scan 会按 ticket 处理）。
  String _normalizeQrPayload(String p) {
    final v = p.trim();
    if (v.startsWith('http')) return v;
    if (v.startsWith('/')) {
      return '${ApiService.serverHostOf(user)}$v';
    }
    return v;
  }

  /// 从接口响应里找同时带 c / s 的对象，拼成动态码链接。
  /// 服务端不一定下发整条 URL，但常把码值拆成 c、t、s 字段。
  String? _assembleDynamicQr(dynamic data, [int depth = 0]) {
    if (depth > 8 || data == null) return null;
    if (data is List) {
      for (final item in data) {
        final hit = _assembleDynamicQr(item, depth + 1);
        if (hit != null) return hit;
      }
      return null;
    }
    if (data is Map) {
      final c = data['c'] ?? data['dynamicQrCode'];
      final s = data['s'] ?? data['sign'] ?? data['signature'];
      if (c != null && s != null && c.toString().length >= 16) {
        final qp = <String, String>{
          'c': c.toString(),
          if (data['t'] != null) 't': data['t'].toString(),
          's': s.toString(),
          'v': (data['v'] ?? 2).toString(),
        };
        return Uri.parse(ApiService.serverHostOf(user))
            .replace(
              path: '/api/v3/lesson/check-in/dynamic-qr-code',
              queryParameters: qp,
            )
            .toString();
      }
      for (final v in data.values) {
        final hit = _assembleDynamicQr(v, depth + 1);
        if (hit != null) return hit;
      }
    }
    return null;
  }

  /// 在任意 JSON 里递归找疑似二维码内容（URL 或短码）。
  ///
  /// 优先认 `/dynamic-qr-code` 链接（含相对路径）；没有才按宽松规则
  /// 找 key 带 qr/dynamic/url/code 的 URL 或短码。
  static String? _findQrPayload(dynamic data, [int depth = 0]) {
    if (depth > 8 || data == null) return null;

    if (data is String) {
      return data.contains('/dynamic-qr-code') ? data : null;
    }

    if (data is List) {
      for (final item in data) {
        final hit = _findQrPayload(item, depth + 1);
        if (hit != null) return hit;
      }
      return null;
    }

    if (data is Map) {
      for (final entry in data.entries) {
        final key = entry.key.toString().toLowerCase();
        final value = entry.value;

        if (value is String && value.isNotEmpty) {
          final isUrl = value.startsWith('http') || value.startsWith('/');
          final isShortCode =
              RegExp(r'^[A-Za-z0-9_-]{8,64}$').hasMatch(value);
          final keyHit = key.contains('qr') ||
              key.contains('dynamic') ||
              ((key.contains('url') || key.contains('code')) &&
                  (isUrl || isShortCode));
          if (keyHit && (isUrl || isShortCode)) {
            return value;
          }
        }

        final hit = _findQrPayload(value, depth + 1);
        if (hit != null) return hit;
      }
    }
    return null;
  }

  /// 获取签到状态 / 定位签到资格
  ///
  /// [lessonId] 必须传：服务端按这节课返回定位签到要求，并下发课堂中心坐标
  /// `centerLat / centerLng / radiusM`（老师设定的定位点与允许半径）。
  /// 不传 lessonId 时只能拿到账号级的粗粒度状态，定位签到多半判断不出来。
  ///
  /// 返回字段（兼容两种外层结构，统一拍平成一层）：
  /// - needLocationSignIn / signed / canSign / reason
  /// - centerLat / centerLng / radiusM（课堂中心，不是老师实时位置）
  /// - address / locationName / session / startMs / endMs / isLate / wouldBeLate
  Future<Map<String, dynamic>?> getCheckIn({String? lessonId}) async {
    var url = '/api/v3/lesson/location-checkin/eligibility';
    if (lessonId != null && lessonId.isNotEmpty) {
      url = '$url?lessonId=$lessonId';
    }
    // 走网页端头（cookie + Referer）：app 头 + app 会话这个接口会 401；
    // 有 Bearer 就顺带带上。
    final response = await ApiService.sendRequest(
      url,
      headers: {..._webHeaders, ...?_authHeaders},
      overrideBaseHeaders: true,
      userId: user?.requestKey,
    );
    if (response == null) return null;

    final body = response.data;
    if (body is! Map) return null;

    // 服务端可能返回 {code, data:{...}}，也可能直接平铺。
    final flat = <String, dynamic>{};
    final inner = body['data'];
    if (inner is Map) {
      flat.addAll(inner.cast<String, dynamic>());
    } else {
      flat.addAll(body.cast<String, dynamic>());
    }
    // 保留外层 code/msg，方便调用方判错，但不覆盖内层同名字段
    for (final k in const ['code', 'msg']) {
      if (body[k] != null && !flat.containsKey(k)) flat[k] = body[k];
    }
    return flat;
  }

  /// 提交定位签到
  ///
  /// [session] 是资格接口下发的本次签到会话标识，带上更稳（服务端用它校验
  /// 这一次签到窗口），老版本没有该字段时可以不传。
  Future<Map<String, dynamic>?> submitLocationCheckIn(
    String lessonId,
    double latitude,
    double longitude,
    String address, {
    String? session,
  }) async {
    final url = '/api/v3/lesson/location-checkin/submit';
    final headers = {'authorization': 'Bearer $bearerToken'};
    final jsonData = <String, dynamic>{
      "lat": latitude,
      "lng": longitude,
      "lessonId": lessonId,
      // 54 = 定位入口，与 App 原生定位签到一致
      "source": 54,
      "address": address
    };
    if (session != null && session.isNotEmpty) {
      jsonData['session'] = session;
    }
    final response = await ApiService.sendRequest(url, method: 'POST', headers: headers, body: jsonData, userId: user?.requestKey);
    if (response == null) return null;

    return response.data;
  }

  Future<Map<String, dynamic>?> getPresentation(String presentationId) async {
    final url = '/api/v3/lesson/presentation/fetch?presentation_id=$presentationId';
    if (bearerToken == null) {
      return null;
    }
    final headers = {'authorization': 'Bearer $bearerToken'};
    final response = await ApiService.sendRequest(url, headers: headers, userId: user?.requestKey);
    return response?.data['data'];
  }

  /// 提交答案
  Future<Map<String, dynamic>?> answer(String problemId, int problemType,
      {bool retry = false, int? time, List<String>? options, String? content, List<String>? imageUrls}) async {
    final url = retry ?
    '/api/v3/lesson/problem/retry' : '/api/v3/lesson/problem/answer';
    if (bearerToken == null) {
      return null;
    }
    final headers = {'authorization': 'Bearer $bearerToken'};
    final timeStampMS = time ?? DateTime.now().millisecondsSinceEpoch;
    late dynamic result;
    if (problemType == 5) {
      var pics = [];
      if (imageUrls != null) {
        for (var imageUrl in imageUrls) {
          pics.add({
            'pic': imageUrl,
            'thumb': '$imageUrl?imageView2/2/w/568'
          });
        }
      } else {
        pics = [{'pic': '', 'thumb': ''}];
      }
      result = {'content': content ?? '', 'pics': pics, 'videos': []};
    } else {
      result = options;
    }
    var jsonData = {
      'problemId': problemId,
      'dt': timeStampMS,
      'problemType': problemType,
      'result': result
    };
    if (retry) {
      jsonData['retry_times'] = null;
      jsonData = {'problems': [jsonData]};
    }
    final response = await ApiService.sendRequest(url, method: 'POST', headers: headers, body: jsonData, userId: user?.requestKey);
    return response?.data;
  }
}