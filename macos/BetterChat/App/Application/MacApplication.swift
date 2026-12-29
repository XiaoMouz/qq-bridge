import UIKit
import SwiftUI
import UserNotifications

@main
@MainActor
final class MacAppDelegate: UIResponder, UIApplicationDelegate {
  /// 测试宿主只加载真实类型，不恢复账号、不注册推送，也不访问用户数据库。
  static var runsStateTests: Bool {
    #if DEBUG
    ProcessInfo.processInfo.environment["BETTERCHAT_STATE_TESTS"] == "1"
    #else
    false
    #endif
  }
  private let notifications = AppDelegate()
  /// 应用唯一的命令路由；菜单、快捷键与根视图都经它找到当前工作区。
  let router = MacCommandRouter()
  /// 已登录的工作区（关掉主窗口后保留，重开的窗口接回它）。
  let workspaces = MacWorkspaceKeeper<MacWorkspaceCoordinator>()

  func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
    if Self.runsStateTests { return true }
    notifications.attach(AppModel.shared)
    PlatformQqLogin.open = { MacQqLoginWindow.open() }
    router.workspaceChanged = { UIMenuSystem.main.setNeedsRebuild() }
    observeLogout()
    MacUpdater.start()
    return notifications.application(application, didFinishLaunchingWithOptions: options)
  }
  /// 退出登录（或换了 Session）时拆掉保留的工作区、关掉媒体窗口。放在应用级：主窗口 ⌘W 关掉后还能从设置窗口退出登录，
  /// 以前挂在主窗口的根视图上，这时不会执行，旧账号的工作区、设置页和媒体窗口都留着。
  /// 按 Session 对象比：旧的不是 nil、并且换成了别的（nil 或新登录的）就拆，不只看是否变成 nil。
  private func observeLogout() {
    let current = withObservationTracking { AppModel.shared.session.map(ObjectIdentifier.init) } onChange: { [weak self] in
      Task { @MainActor [weak self] in self?.observeLogout() }
    }
    defer { observedSession = current }
    guard let previous = observedSession, previous != current else { return }
    MacMediaWindows.shared.closeAll()
    MacForwardWindows.shared.closeAll()
    workspaces.discard()
  }
  private var observedSession: ObjectIdentifier?

  func application(_ application: UIApplication, configurationForConnecting session: UISceneSession,
                   options: UIScene.ConnectionOptions) -> UISceneConfiguration {
    // 先看打开它的请求（新开的窗口带着对应的活动），再看会话里记下的窗口类型（重启恢复的窗口没有活动）。
    // 2026-10-19 实机：代码里新建的场景 configuration.name 读回来是 nil，以前恢复出来的媒体窗口被当成主窗口，开出两个主窗口。
    let activityTypes = Set(options.userActivities.map(\.activityType))
    let recorded = session.userInfo?[MacWindowKind.key] as? String
    let kinds: [(String, String, AnyClass)] = [
      (MacSettingsWindow.activityType, MacSettingsWindow.configurationName, MacSettingsSceneDelegate.self),
      (MacQqLoginWindow.activityType, MacQqLoginWindow.configurationName, MacQqLoginSceneDelegate.self),
      (MacQuickReplyWindow.activityType, MacQuickReplyWindow.configurationName, MacQuickReplySceneDelegate.self),
      (MacMediaWindows.activityType, MacMediaWindows.configurationName, MacMediaSceneDelegate.self),
      (MacForwardWindows.activityType, MacForwardWindows.configurationName, MacForwardSceneDelegate.self),
    ]
    for kind in kinds
    where activityTypes.contains(kind.0) || recorded == kind.1 || session.configuration.name == kind.1 {
      let configuration = UISceneConfiguration(name: kind.1, sessionRole: session.role)
      configuration.delegateClass = kind.2
      return configuration
    }
    let configuration = UISceneConfiguration(name: "Main", sessionRole: session.role)
    configuration.delegateClass = MacSceneDelegate.self
    return configuration
  }
  func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken token: Data) {
    notifications.application(application, didRegisterForRemoteNotificationsWithDeviceToken: token)
  }
  func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: any Error) {
    notifications.application(application, didFailToRegisterForRemoteNotificationsWithError: error)
  }
  /// 已读同步的后台推送：交给共用的 AppDelegate 收掉已读的通知。
  nonisolated func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any],
                               fetchCompletionHandler completionHandler: @escaping @Sendable (UIBackgroundFetchResult) -> Void) {
    guard let chatId = (userInfo["readChat"] as? NSNumber)?.int64Value,
      let seq = (userInfo["readSeq"] as? NSNumber)?.int64Value
    else {
      completionHandler(.noData)
      return
    }
    let badge = (userInfo["badge"] as? NSNumber)?.intValue
    AppDelegate.clearReadNotifications([chatId: seq]) {
      if let badge { UNUserNotificationCenter.current().setBadgeCount(badge) }
      DispatchQueue.main.async { completionHandler(.newData) }
    }
  }
  /// 「设置…」菜单项（⌘,），见 MacMenuBuilder。
  @objc func openSettings(_ sender: UICommand) { MacSettingsWindow.open() }
  override func buildMenu(with builder: any UIMenuBuilder) {
    super.buildMenu(with: builder)
    guard builder.system == .main else { return }
    MacMenuBuilder(router: router).build(with: builder)
  }
}

@MainActor
final class MacSceneDelegate: UIResponder, UIWindowSceneDelegate {
  var window: UIWindow?
  func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
    guard let scene = scene as? UIWindowScene,
          let app = UIApplication.shared.delegate as? MacAppDelegate else { return }
    let router = app.router
    // 2026-10-19 实机：重启恢复的媒体 / 设置 / 快速回复窗口不经过 configurationForConnecting，系统按默认配置当成主窗口，
    // 开出两个主窗口。是别的窗口类型、或已经有一个主窗口时，这个就不要了（媒体等内容本来就不随重启恢复）。
    let recorded = session.userInfo?[MacWindowKind.key] as? String
    let otherMain = UIApplication.shared.openSessions.contains {
      $0 != session && $0.scene?.delegate is MacSceneDelegate && $0.scene?.activationState != .unattached
    }
    if (recorded != nil && recorded != "Main") || otherMain {
      UIApplication.shared.requestSceneSessionDestruction(session, options: nil)
      return
    }
    MacWindowKind.mark(session, "Main")
    if MacAppDelegate.runsStateTests {
      let window = UIWindow(windowScene: scene)
      window.rootViewController = UIViewController()
      self.window = window
      window.makeKeyAndVisible()
      return
    }
    // 由 UINavigationBar 的 Mac 行为统一承载两栏工具，窗口标题不再另占一行。
    scene.titlebar?.titleVisibility = .visible
    scene.titlebar?.toolbarStyle = .unified
    scene.activationConditions.canActivateForTargetContentIdentifierPredicate = NSPredicate(format: "SELF == nil OR NOT (SELF BEGINSWITH 'media:' OR SELF BEGINSWITH 'quickreply:' OR SELF BEGINSWITH 'forward:' OR SELF == 'settings' OR SELF == 'qqlogin')")
    scene.sizeRestrictions?.minimumSize = MacMetrics.minimumWindow
    // 先恢复登录：根视图第一帧就是工作区，不先画一帧「正在打开」（已登录时 launch 是空操作）。
    AppModel.shared.launch()
    let window = MacWindow(windowScene: scene, router: router)
    window.tintColor = .systemBlue
    window.rootViewController = UIHostingController(rootView: MacRootView(router: router, keeper: app.workspaces).environment(AppModel.shared))
    // 回应面板、资料卡、转发在鼠标位置弹出（见 MacPopover.swift）。
    if let root = window.rootViewController?.view { MacPointer.install(on: root) }
    self.window = window
    scene.title = "BetterChat"
    window.makeKeyAndVisible()
  }
  // 切换到其他 Mac 应用时，仍保持消息与通话同步。
  func sceneDidBecomeActive(_ scene: UIScene) {
    if MacAppDelegate.runsStateTests { return }
    AppModel.shared.setActive(true)
    // 2026-10-14 实测：在系统设置开启通知后，回到 App 需重新登记普通推送。
    // 这里只读取已有授权，不在每次切回窗口时弹出权限请求。
    Task {
      let settings = await UNUserNotificationCenter.current().notificationSettings()
      guard AppModel.shared.session != nil,
            [.authorized, .provisional, .ephemeral].contains(settings.authorizationStatus) else { return }
      UIApplication.shared.registerForRemoteNotifications()
    }
  }
}

/// 在场景会话里记下窗口类型：会话的 userInfo 跟着窗口恢复，重启后据此找回对应的场景委托。
/// UISceneSession 只能在主线程用，调用方都是场景、应用委托。
@MainActor
enum MacWindowKind {
  static let key = "betterchat.window"
  static func mark(_ session: UISceneSession, _ name: String) {
    var info = session.userInfo ?? [:]
    info[key] = name
    session.userInfo = info
  }

  /// 主窗口的场景会话。代码里新建的场景 configuration.name 读回来可能是 nil（2026-10-18 实机），按委托和记下的类型找。
  static var mainSession: UISceneSession? {
    UIApplication.shared.openSessions.first {
      $0.scene?.delegate is MacSceneDelegate || ($0.userInfo?[key] as? String) == "Main"
    }
  }

  /// 把主窗口拿到前面；⌘W 关掉了就新开一个（重开的窗口接回保留的工作区）。
  static func activateMain() {
    let request = mainSession.map { UISceneSessionActivationRequest(session: $0) }
      ?? UISceneSessionActivationRequest(role: .windowApplication)
    UIApplication.shared.activateSceneSession(for: request)
  }
}
