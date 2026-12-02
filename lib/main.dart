import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:dynamic_color/dynamic_color.dart';
import 'package:flutter_baidu_mapapi_base/flutter_baidu_mapapi_base.dart';
import 'package:flutter_bmflocation/flutter_bmflocation.dart';

import './pages/accounts.dart';
import './pages/settings_page.dart';
import './pages/courses/list.dart';
import './pages/login.dart';
import './pages/sign_center.dart';
import './api/api_service.dart';
import './session/cookie.dart';
import './session/account.dart';
import './platform.dart';
import './utils/storage.dart';
import './utils/logger.dart';
import 'push/easemob.dart';
import 'push/notification.dart';
import 'push/update.dart';
import './service/auto_sign.dart';
import './service/auto_answer.dart';
import './service/background_keepalive.dart';
import './service/live_activity.dart';
import './utils/tab_navigator.dart';

const _baiduMapIosAk = 'ctB8LatQK24AeNLvBo2upeKtmTsYthdQ';

// 全局Navigator Key,用于在无context时显示dialog
final GlobalKey<NavigatorState> navigatorKey = GlobalKey<NavigatorState>();

/// 三个常驻页签的 key：IndexedStack 里的页面不会因切页签而重建，
/// 切过去时必须主动调它们的 refresh()，否则看到的永远是上次打开时的数据。
final GlobalKey signCenterPageKey = GlobalKey();
final GlobalKey accountsPageKey = GlobalKey();
final GlobalKey settingsPageKey = GlobalKey();

Future<void> _initBaiduMapForIOS() async {
  if (!Platform.isIOS) return;

  BMFMapSDK.setAgreePrivacy(true);
  BMFMapSDK.setApiKeyAndCoordType(_baiduMapIosAk, BMF_COORD_TYPE.BD09LL);

  // 定位 SDK 为独立鉴权
  final locationPlugin = LocationFlutterPlugin();
  await locationPlugin.setAgreePrivacy(true);
  await locationPlugin.authAK(_baiduMapIosAk);
}

void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  await initLogger();

  FlutterError.onError = (details) {
    logger.e('FlutterError', error: details.exception, stackTrace: details.stack);
  };

  await _initBaiduMapForIOS();

  await StorageManager.initialize();

  await ApiService.initialize();

  await PlatformManager().initialize();

  await AccountManager.initialize();

  await CookieManager.initialize();

  // 顺序很关键：环信 SDK 在 init 时会注册自己的通知代理，
  // 如果放在通知插件之后初始化，本地通知的代理会被它覆盖，
  // 导致 App 在前台时签到通知弹不出来。所以环信先，通知插件后。
  await EasemobIM().initialize();

  await NotificationService().initialize();

  // 灵动岛开关状态与原生回调必须在 AutoSignService 之前就绪：
  // AutoSignService.initialize() 内部会立刻尝试显示灵动岛，
  // 如果此时开关还没从本地加载，会被误判为「已关闭」而完全不创建活动。
  await LiveActivity().initialize();
  await LiveActivity().loadEnabled();

  await AutoSignService().initialize();

  // 启动后台多课堂自动答题（每个账号各自跟自己的课，不依赖打开课堂页）
  AutoAnswerEngine().start();

  // 启动后台定位保活（仅 iOS 生效，保证签到轮询与 WebSocket 后台不冻结）
  await BackgroundKeepAlive().start();

  // App 回到前台时重新确认灵动岛存在（可能被系统回收或被用户划掉）
  WidgetsBinding.instance.addObserver(_LiveActivityLifecycleObserver());

  runApp(const MyApp());
}

/// 前台恢复时补建灵动岛：系统只允许前台发起 Live Activity 请求，
/// 因此后台被回收后只能等下次回到前台补上。
class _LiveActivityLifecycleObserver with WidgetsBindingObserver {
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      AutoSignService().resyncLiveActivity();
    }
  }
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  SnackBarThemeData _snackBarTheme(ColorScheme scheme) {
    return SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      backgroundColor: scheme.secondaryContainer,
      elevation: 8,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(8),
      ),
      insetPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
      contentTextStyle: TextStyle(
        color: scheme.onSecondaryContainer,
        fontSize: 14,
        height: 1.4
      ),
      actionTextColor: scheme.primary,
      showCloseIcon: false,
      dismissDirection: DismissDirection.horizontal
    );
  }

  ThemeData _buildTheme(ColorScheme scheme) {
    return ThemeData(
      useMaterial3: true,
      colorScheme: scheme,
      snackBarTheme: _snackBarTheme(scheme)
    );
  }

  @override
  Widget build(BuildContext context) {
    return DynamicColorBuilder(
      builder: (ColorScheme? lightDynamic, ColorScheme? darkDynamic) {
        final lightScheme = lightDynamic ??
            ColorScheme.fromSeed(seedColor: Colors.deepPurple);
        final darkScheme = darkDynamic ??
            ColorScheme.fromSeed(seedColor: Colors.deepPurple, brightness: Brightness.dark,);

        return MaterialApp(
          navigatorKey: navigatorKey,
          scaffoldMessengerKey: rootMessengerKey,
          title: 'JUST DO IT',
          locale: const Locale('zh', 'CN'),
          supportedLocales: const [
            Locale('zh', 'CN'),
            Locale('en', 'US')
          ],
          localizationsDelegates: const [
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate
          ],
          theme: _buildTheme(lightScheme),
          darkTheme: _buildTheme(darkScheme),
          themeMode: ThemeMode.system,
          home: const MyHomePage(),
          routes: {
            '/accounts': (context) => const AccountsPage(),
            '/login': (context) => const LoginPage(),
          },
        );
      }
    );
  }
}

class MyHomePage extends StatefulWidget {
  const MyHomePage({super.key});

  @override
  State<MyHomePage> createState() => _MyHomePageState();
}

class _MyHomePageState extends State<MyHomePage> {
  @override
  Widget build(BuildContext context) {
    return const MainPage();
  }
}

class MainPage extends StatefulWidget {
  const MainPage({super.key});

  @override
  State<MainPage> createState() => _MainPageState();
}

class _MainPageState extends State<MainPage> with WidgetsBindingObserver {
  int _selectedIndex = 0;

  late final List<Widget> _pages = <Widget>[
    CoursesPage(key: coursesPageKey),
    SignCenterPage(key: signCenterPageKey),
    AccountsPage(key: accountsPageKey),
    SettingsPage(key: settingsPageKey),
  ];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // 各页面入口（课程空状态按钮、签到记录入口等）通过全局控制器切页签
    mainTabNotifier.addListener(_onTabChanged);
    _selectedIndex = mainTabNotifier.value;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      (coursesPageKey.currentState as dynamic)?.onVisibilityChanged(true);
      Update.checkUpdate();
      // 没有账号时直接落到「账号」页，避免停在一个空的课程页无从下手
      if (AccountManager.allAccounts.isEmpty && mounted) {
        _selectTab(2);
      }
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    mainTabNotifier.removeListener(_onTabChanged);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 从后台回来：后台期间可能签了一堆课，当前页签立刻刷新一遍
    if (state == AppLifecycleState.resumed) {
      _selectTab(_selectedIndex);
    }
  }

  void _onTabChanged() => _selectTab(mainTabNotifier.value);

  void _selectTab(int index) {
    if (!mounted) return;
    setState(() => _selectedIndex = index);
    (coursesPageKey.currentState as dynamic)?.onVisibilityChanged(index == 0);
    // 常驻页面切过去时主动刷新一次；各页面内部还有 5 秒定时兜底
    switch (index) {
      case 1:
        (signCenterPageKey.currentState as dynamic)?.refresh();
        break;
      case 2:
        (accountsPageKey.currentState as dynamic)?.refresh();
        break;
      case 3:
        (settingsPageKey.currentState as dynamic)?.refresh();
        break;
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: IndexedStack(
        index: _selectedIndex,
        children: _pages,
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _selectedIndex,
        height: 64,
        labelBehavior: NavigationDestinationLabelBehavior.alwaysShow,
        onDestinationSelected: (index) {
          // 统一走 notifier，listener 会触发 _selectTab；
          // 同一页签重复点击时 listener 不触发，这里补一次刷新。
          mainTabNotifier.value = index;
          if (_selectedIndex == index) _selectTab(index);
        },
        destinations: const <NavigationDestination>[
          NavigationDestination(
            icon: Icon(Icons.school_outlined),
            selectedIcon: Icon(Icons.school),
            label: '课程',
          ),
          NavigationDestination(
            icon: Icon(Icons.fact_check_outlined),
            selectedIcon: Icon(Icons.fact_check),
            label: '签到',
          ),
          NavigationDestination(
            icon: Icon(Icons.account_circle_outlined),
            selectedIcon: Icon(Icons.account_circle),
            label: '账号',
          ),
          NavigationDestination(
            icon: Icon(Icons.settings_outlined),
            selectedIcon: Icon(Icons.settings),
            label: '设置',
          ),
        ],
      ),
    );
  }
}