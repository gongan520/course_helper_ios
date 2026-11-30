class User {
  final String name;
  final String avatar;
  final String phone;
  final String uid;
  final String school;
  final String platform;
  Map<String, String>? imAccount;
  Map<String, dynamic>? deviceInfo;
  bool status;
  /// 雨课堂账号所属服务器（yuketang/pro/changjiang/huanghe），学习通为空
  String server;

  User({
    required this.name,
    required this.avatar,
    required this.phone,
    required this.uid,
    required this.school,
    this.platform = 'chaoxing',
    this.imAccount,
    this.deviceInfo,
    this.status = true,
    this.server = '',
  });

  factory User.fromJson(Map<String, dynamic> json) {
    return User(
        name: json['name'] ?? '未知用户',
        avatar: json['avatar'] ?? '',
        phone: json['phone'] ?? '未知手机号',
        uid: json['uid'] ?? '0',
        school: json['school'] ?? '未知学校',
        platform: _normalizePlatform(json['platform']),
        imAccount: json['imAccount'] != null ?
        Map<String, String>.from(json['imAccount']) : null,
        deviceInfo: json['deviceInfo'] != null ?
        Map<String, dynamic>.from(json['deviceInfo']) : null,
        status: json['status'] ?? true,
        server: json['server'] ?? '',
    );
  }

  /// 兼容历史版本写进去的各种平台写法，避免账号在分组里“消失”
  static String _normalizePlatform(dynamic value) {
    final raw = (value ?? '').toString().toLowerCase();
    if (raw.contains('rain') ||
        raw.contains('yuketang') ||
        raw == 'pro' ||
        raw.contains('changjiang') ||
        raw.contains('huanghe')) {
      return 'rainClassroom';
    }
    return 'chaoxing';
  }

  Map<String, dynamic> toJson() {
    return {
      'name': name,
      'avatar': avatar,
      'phone': phone,
      'uid': uid,
      'school': school,
      'platform': platform,
      'imAccount': imAccount,
      'deviceInfo': deviceInfo,
      'status': status,
      'server': server,
    };
  }

  static User get empty => User(
      name: '',
      avatar: '',
      phone: '',
      uid: '',
      school: ''
  );

  void setStatus(bool newStatus) {
    status = newStatus;
  }

  bool get isChaoxing => platform == 'chaoxing';
  bool get isRainClassroom => platform == 'rainClassroom';

  /// 平台内唯一标识。两个平台的 uid 可能重复，内部一律用它做键，
  /// 请求层再拆回真实 uid，保证账号之间不串。
  String get requestKey => '$platform:$uid';
}