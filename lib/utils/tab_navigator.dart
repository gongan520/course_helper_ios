import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

/// 底部导航当前页签的全局控制器。
///
/// 课程页空状态、设置页等入口通过它切换到对应页签，
/// 而不是再 push 一个独立的重复页面（会导致返回栈里出现两个「账号」/「签到中心」）。
/// 0=课程 1=签到 2=账号 3=设置。
final ValueNotifier<int> mainTabNotifier = ValueNotifier<int>(0);

/// 全局 ScaffoldMessenger。
///
/// 签到结果除了发系统通知，还要在界面里提示一次：
/// 环信 SDK 会注册自己的 UNUserNotificationCenter delegate，
/// 本地通知在 App 前台有可能被它吞掉，界面提示是最后一道保险。
final GlobalKey<ScaffoldMessengerState> rootMessengerKey =
    GlobalKey<ScaffoldMessengerState>();
