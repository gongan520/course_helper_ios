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
  /// [source] 入口编号：46 通用 / 5 普通 / 21 扫码 / 42 App 扫码 / 14 暗号 / 54 定位。
  ///
  /// 默认值从 21 改成 **46**：2026-11-16 同一节课实测
  ///   source=5  → {"code":50070,"msg":"DYNAMIC_QR_CHECK_IN_REFUSED"}
  ///   source=46 → {"code":0,"msg":"OK"} + Set-Auth
  /// 服务端对 21/5 会误判成动态二维码直接拒绝（用户看到的就是「签不上」），
  /// 46 是当前唯一稳定通过的通用入口。
  /// 46 仍失败时上层 [42, 5, 21] 补救链还会依次再试。
  Future<int?> checkIn(String lessonId,
      {int source = 46, String? ticket, bool webHeaders = false}) async {
    final url = '/api/v3/lesson/checkin';
    final jsonData = <String, dynamic>{
      'source': source,
      'lessonId': lessonId,
      // 只允许这两个字段。2026-11 服务端收紧后，额外的 joinIfNotIn 会被当成
      // 「想跳过校验」的信号打回（实测：带它返回非 0，去掉即正常）。
      // 串课防护已经前移到调用前用 getOwnCourseIds 校验课程归属，
      // 不属于自己的课根本不会走到这里，不需要靠这个字段兜底。
    };
    // 动态二维码凭证：扫码得到的动态码 URL 里的 c 值。
    // 不扫码时不带这个字段（官方客户端不扫码时是 ticket:null，等价于不带）。
    if (ticket != null && ticket.isNotEmpty) {
      jsonData['ticket'] = ticket;
    }
    // 带上 Authorization（登录等接口下发的 set-auth）：
    // 官方客户端全程带这个头，签到也带；不带时服务端对动态码课的判定
    // 更容易直接 50070，其它鉴权接口则直接 401。
    // webHeaders=true：换网页端头（Referer）再试——app 头一律 50070 时的备选。
    final response = await ApiService.sendRequest(
      url,
      method: 'POST',
      body: jsonData,
      headers: webHeaders ? {..._webHeaders, ...?_authHeaders} : _authHeaders,
      overrideBaseHeaders: webHeaders,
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

  Future<int?> scan(String qrCodeUrl) async {
    final trimmed = qrCodeUrl.trim();
    // 补救链里还会把 lessonId 丢进来（scan(lessonId)，19 位纯数字）。
    // 纯数字不是码，不能走下面的裸码分支，否则会被当 ticket 提交。
    final isNumericOnly = RegExp(r'^\d+$').hasMatch(trimmed);
    // 裸 c 值（从服务端接口字段里直接捞到的码，不含 URL 结构）：
    // 直接当 ticket 走 checkin；丢给 /app/scan 只会 51203 / 50033。
    if (!isNumericOnly && !trimmed.contains('/') && trimmed.length >= 16) {
      return _signInWithTicket(trimmed);
    }
    // 2026-12 新格式动态二维码：
    //   https://<host>/api/v3/lesson/check-in/dynamic-qr-code?c=<code>&t=<ts>&s=<sig>&v=2
    // 把这条链接交给 /api/v3/app/scan 会返回 51203
    // 「请升级到最新版本后或前往微信扫码签到」——服务端不认这条路。
    // 正确做法是用 URL 里的 c 作 ticket 走 checkin。
    if (trimmed.contains('/dynamic-qr-code')) {
      return _signInDynamicQrUrl(trimmed);
    }

    final url = '/api/v3/app/scan';
    final jsonData = {'url': trimmed};
    final response = await ApiService.sendRequest(url, method: 'POST', body: jsonData, userId: user?.requestKey);
    if (response == null) return null;
    
    final data = response.data;
    final int code = data['code'];
    if (code == 0) {
      final lessonId = data['data']['value'];
      final response = await checkIn(lessonId);
      return response;
    } else {
      return code;
    }
  }

  /// 用动态二维码链接签到。
  ///
  /// 链接本身是二维码格式 v2：`c`（码值）、`t`（签发时间）、`s`（签名）、`v=2`。
  /// 链接里没有 lessonId，需要从「当前正在上的课」取。
  Future<int?> _signInDynamicQrUrl(String qrUrl) async {
    final c = Uri.tryParse(qrUrl)?.queryParameters['c'] ?? '';

    // 1) 直接请求这条动态码链接：服务端识别 c+t+s 后可能直接完成签到
    try {
      final direct = await ApiService.sendRequest(
        qrUrl,
        headers: {..._webHeaders, ...?_authHeaders},
        overrideBaseHeaders: true,
        userId: user?.requestKey,
      );
      final body = direct?.data;
      if (body is Map && body['code'] is int) {
        final code = body['code'] as int;
        lastCheckInCode = code;
        lastCheckInMsg = (body['msg'] ?? '').toString();
        if (code == 0) {
          logger.i('动态码直连签到成功: ${body['msg'] ?? ''}');
          return 0;
        }
        logger.w('动态码直连返回 $code: ${body['msg'] ?? ''}');
      }
    } catch (e) {
      logger.w('动态码直连异常: $e');
    }

    if (c.isEmpty) return null;
    return _signInWithTicket(c, fallbackTicket: qrUrl);
  }

  /// 用 ticket（动态码 c）找正在上的课提交 checkin。
  ///
  /// 不扫码自动签时，码从签到详情/课堂信息里捞（fetchDynamicQrPayload），
  /// 这里负责把 c 当 ticket 提交——官方客户端扫码后也是这样带 ticket 的。
  Future<int?> _signInWithTicket(String ticket, {String? fallbackTicket}) async {
    String? lessonId;
    try {
      final onLesson = await getOnLesson(userId: user?.requestKey);
      if (onLesson != null) {
        for (final e in onLesson) {
          if (e is Map && e['lessonId'] != null) {
            lessonId = e['lessonId'].toString();
            break;
          }
        }
      }
    } catch (e) {
      logger.w('动态码取 on-lesson 失败: $e');
    }
    if (lessonId == null || lessonId.isEmpty) return null;

    for (final source in const [1, 46, 21]) {
      final code = await checkIn(lessonId, source: source, ticket: ticket);
      logger.i('动态码 ticket 签到 source=$source 返回 $code');
      if (code == 0) return 0;
    }
    // 退一步：把整条 URL 当 ticket 再试一次
    if (fallbackTicket != null && fallbackTicket.isNotEmpty) {
      final code = await checkIn(lessonId, source: 1, ticket: fallbackTicket);
      logger.i('动态码整条URL作ticket 返回 $code');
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
    // Bearer 永远为空，取码永远被跳过。实测这几条是网页端接口：
    // 用 cookie + Referer（web 头）就能读，不需要 Bearer。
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