import 'package:flutter/foundation.dart';

/// 底部导航当前页签的全局控制器。
///
/// 课程页空状态、设置页等入口通过它切换到对应页签，
/// 而不是再 push 一个独立的重复页面（会导致返回栈里出现两个「账号」/「签到中心」）。
/// 0=课程 1=签到 2=账号 3=设置。
final ValueNotifier<int> mainTabNotifier = ValueNotifier<int>(0);
