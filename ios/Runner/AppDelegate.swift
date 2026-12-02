import Flutter
import UIKit
import CoreLocation
import ActivityKit
import UserNotifications

@main
@objc class AppDelegate: FlutterAppDelegate {
  // 后台定位保活：通过持续定位，让 App 在后台保持运行，
  // 从而让签到轮询（Timer）和雨课堂 WebSocket 在后台不被系统冻结。
  private var locationManager: CLLocationManager?
  private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
  private let keepAliveChannel = "com.gongan520.coursehelper/keepalive"
  private let liveActivityChannel = "com.gongan520.coursehelper/liveactivity"
  private let notifyChannel = "com.gongan520.coursehelper/notify"

  /// 持有灵动岛通道引用，供「点击灵动岛打开 App」时回调 Flutter。
  private var liveChannelRef: FlutterMethodChannel?

  /// 独立的通知代理。
  ///
  /// 不用 AppDelegate 自己当代理：FlutterAppDelegate 对通知协议方法的暴露
  /// 在不同 Flutter 版本里不一致，override 有可能编译失败。
  /// 独立对象只做一件事——让 App 在前台时也把通知展示出来。
  private let notificationDelegate = NotificationDelegate()

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    GeneratedPluginRegistrant.register(with: self)

    let result = super.application(application, didFinishLaunchingWithOptions: launchOptions)

    // 通知代理归我们自己：环信 SDK 会在初始化/登录时把
    // UNUserNotificationCenter.delegate 换成自己的实现，
    // 换掉之后 App 在前台就不展示任何本地通知。
    UNUserNotificationCenter.current().delegate = notificationDelegate

    // 注册 MethodChannel，接收 Flutter 侧的保活启动指令
    // 在 super 之后注册，确保 rootViewController 已就绪。
    if let controller = self.window?.rootViewController as? FlutterViewController {
      let channel = FlutterMethodChannel(
        name: keepAliveChannel,
        binaryMessenger: controller.binaryMessenger
      )
      channel.setMethodCallHandler { [weak self] (call, result) in
        if call.method == "startBackgroundLocation" {
          self?.startBackgroundLocationKeepAlive()
          result(nil)
        } else {
          result(FlutterMethodNotImplemented)
        }
      }

      // 本地通知通道：不走任何第三方插件，直接提交给系统。
      // 插件的 iOS 实现依赖 delegate 才能在前台展示，delegate 被抢占后就哑了；
      // 这条路只要系统权限有，就一定能投递。
      let nChannel = FlutterMethodChannel(
        name: notifyChannel,
        binaryMessenger: controller.binaryMessenger
      )
      nChannel.setMethodCallHandler { [weak self] (call, result) in
        if call.method == "show" {
          let args = call.arguments as? [String: Any] ?? [:]
          self?.postLocalNotification(
            title: args["title"] as? String ?? "",
            body: args["body"] as? String ?? ""
          )
          result(nil)
        } else {
          result(FlutterMethodNotImplemented)
        }
      }

      // 灵动岛（Live Activity）控制通道
      let laChannel = FlutterMethodChannel(
        name: liveActivityChannel,
        binaryMessenger: controller.binaryMessenger
      )
      laChannel.setMethodCallHandler { [weak self] (call, result) in
        self?.handleLiveActivity(call, result: result)
      }
      liveChannelRef = laChannel
    }

    return result
  }

  /// 直接向系统提交一条本地通知。
  /// 不经过 delegate，只要用户给了通知权限就会被投递。
  private func postLocalNotification(title: String, body: String) {
    // 每次发之前都抢回代理：谁最后设置谁生效，
    // 不能假设启动时设过就一直有效（插件初始化和环信登录都会改它）。
    UNUserNotificationCenter.current().delegate = notificationDelegate

    let content = UNMutableNotificationContent()
    content.title = title
    content.body = body
    content.sound = .default

    let request = UNNotificationRequest(
      identifier: UUID().uuidString,
      content: content,
      trigger: nil
    )
    UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
  }

  /// 点击灵动岛（widgetURL = coursehelper://live）时进入这里。
  override func application(
    _ app: UIApplication,
    open url: URL,
    options: [UIApplication.OpenURLOptionsKey: Any] = [:]
  ) -> Bool {
    if url.scheme == "coursehelper" {
      // 通知 Flutter 侧（UI 已在启动流程中，这里只做事件告知，不做路由跳转，
      // 避免 Flutter 尚未构建完成时导航导致白屏）。
      liveChannelRef?.invokeMethod("openedFromLiveActivity", arguments: [
        "url": url.absoluteString
      ])
      return true
    }
    return super.application(app, open: url, options: options)
  }

  /// 处理灵动岛控制指令。
  private func handleLiveActivity(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard #available(iOS 16.1, *) else {
      result(FlutterError(code: "unsupported", message: "需要 iOS 16.1+", details: nil))
      return
    }

    switch call.method {
    case "start":
      let args = call.arguments as? [String: Any] ?? [:]
      let payload = LiveActivityManager.shared.start(
        statusText: args["statusText"] as? String ?? "蜡笔小新正在守护你的课堂",
        signedAccounts: args["signedAccounts"] as? String ?? "",
        autoCount: args["autoCount"] as? Int ?? 0,
        scheduledCount: args["scheduledCount"] as? Int ?? 0,
        manualCount: args["manualCount"] as? Int ?? 0,
        aiCount: args["aiCount"] as? Int ?? 0,
        mood: args["mood"] as? String ?? "idle",
        signedCount: args["signedCount"] as? Int ?? 0
      )
      result(payload)
    case "update":
      let args = call.arguments as? [String: Any] ?? [:]
      let payload = LiveActivityManager.shared.update(
        statusText: args["statusText"] as? String ?? "蜡笔小新正在守护你的课堂",
        signedAccounts: args["signedAccounts"] as? String ?? "",
        autoCount: args["autoCount"] as? Int ?? 0,
        scheduledCount: args["scheduledCount"] as? Int ?? 0,
        manualCount: args["manualCount"] as? Int ?? 0,
        aiCount: args["aiCount"] as? Int ?? 0,
        mood: args["mood"] as? String ?? "idle",
        signedCount: args["signedCount"] as? Int ?? 0
      )
      result(payload)
    case "stop":
      LiveActivityManager.shared.stop()
      result(nil)
    case "status":
      result(LiveActivityManager.shared.statusPayload())
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  /// 启动后台定位保活（由 Flutter 侧通过 MethodChannel 调用）。
  private func startBackgroundLocationKeepAlive() {
    if locationManager == nil {
      locationManager = CLLocationManager()
      locationManager?.delegate = self
      // 后台定位更新：这是 iOS 允许 App 在后台持续运行的关键开关。
      locationManager?.allowsBackgroundLocationUpdates = true
      locationManager?.pausesLocationUpdatesAutomatically = false
      locationManager?.desiredAccuracy = kCLLocationAccuracyHundredMeters
      locationManager?.distanceFilter = kCLDistanceFilterNone
    }
    // 请求"始终允许"定位权限（后台定位必须）。
    locationManager?.requestAlwaysAuthorization()
    locationManager?.startUpdatingLocation()
  }

  override func applicationDidEnterBackground(_ application: UIApplication) {
    // 进入后台时，开启一个后台任务，给签到轮询争取额外执行时间，
    // 并确保后台定位持续运行。
    backgroundTask = application.beginBackgroundTask(withName: "KeepAlive") { [weak self] in
      self?.endBackgroundTask()
    }
    locationManager?.startUpdatingLocation()
  }

  override func applicationWillEnterForeground(_ application: UIApplication) {
    endBackgroundTask()
  }

  private func endBackgroundTask() {
    if backgroundTask != .invalid {
      UIApplication.shared.endBackgroundTask(backgroundTask)
      backgroundTask = .invalid
    }
  }
}

extension AppDelegate: CLLocationManagerDelegate {
  func locationManager(_ manager: CLLocationManager,
                       didChangeAuthorization status: CLAuthorizationStatus) {
    // 权限变为"始终允许"后，确保开始后台定位。
    if status == .authorizedAlways || status == .authorizedWhenInUse {
      manager.allowsBackgroundLocationUpdates = true
      manager.startUpdatingLocation()
    }
  }

  func locationManager(_ manager: CLLocationManager,
                       didUpdateLocations locations: [CLLocation]) {
    // 持续定位回调，保持后台存活（无需处理坐标）。
  }

  func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
    // 定位失败不影响签到主流程。
  }
}

/// 只负责「App 在前台时也把通知展示出来」。
///
/// 默认情况下 iOS 对前台收到的本地通知不展示，需要 delegate 的
/// willPresent 明确返回展示选项。这个 delegate 一旦被别的 SDK
/// 换掉（环信就这么干），前台通知就变成静默的。
class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
  func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    if #available(iOS 14.0, *) {
      completionHandler([.banner, .list, .sound])
    } else {
      completionHandler([.alert, .sound])
    }
  }

  func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    completionHandler()
  }
}
