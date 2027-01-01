// 推送：申请通知权限、拿 APNs 令牌交给服务端（RegisterPush）；点通知打开对应会话；
// App 在前台时，正在看的会话不弹通知，其他会话照常弹横幅。
import QQBridgeKit
import QQBridgeProto
import UIKit
import UserNotifications
import os

@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
  static var isRunningStateTests: Bool {
    #if DEBUG
    ProcessInfo.processInfo.environment["BETTERCHAT_STATE_TESTS"] == "1"
    #else
    false
    #endif
  }

  /// 由 QQBridgeApp 在启动时接上。
  weak var model: AppModel?

  func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
    if Self.isRunningStateTests { return true }
    UNUserNotificationCenter.current().delegate = self
    // VoIP 推送（来电交给 CallKit）：要在启动时马上注册，被推送拉起时才接得住。
    CallKitBridge.shared.register()
    #if DEBUG
      // 调试：启动参数 -debugCommNotify YES，3 秒后发一条本地的通讯通知（看头像、App 图标的效果；模拟器的推送不走通知扩展）。
      if UserDefaults.standard.bool(forKey: "debugCommNotify") { Self.debugCommunicationNotification() }
      // 调试：-debugReadSync <chatId>:<seq>，3 秒后按已读同步推送的处理收通知（模拟器收不到后台推送：
      // 「Content-available push notifications are only supported on-device」，2026-10-16 实测）。
      if let spec = UserDefaults.standard.string(forKey: "debugReadSync"), case let parts = spec.split(separator: ":"),
        parts.count == 2, let chat = Int64(parts[0]), let seq = Int64(parts[1]) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { Self.clearReadNotifications([chat: seq]) }
      }
    #endif
    return true
  }

  func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
    model?.didReceivePushToken(deviceToken.map { String(format: "%02x", $0) }.joined())
  }

  func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: any Error) {
    // 模拟器、没有推送权限的签名都会走到这里；不影响其他功能。
    print("APNs registration failed: \(error.localizedDescription)")
  }

  #if !targetEnvironment(macCatalyst)
  /// 后台上传有结果，系统把 App 唤醒（或重新拉起来，这时界面不一定会起来）。
  func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                   completionHandler: @escaping () -> Void) {
    nonisolated(unsafe) let done = completionHandler
    AppModel.shared.launch()
    guard identifier == UploadCenter.sessionIdentifier, let center = AppModel.shared.uploadCenter else {
      completionHandler()
      return
    }
    center.systemWoke { DispatchQueue.main.async { done() } }
  }
  #endif

  /// 已读同步：服务端在会话的已读位置推进后发的后台推送（server push/notifier.ts 的 onRead），
  /// 在 Mac、另一台设备上读了，这里收掉这个会话里已读范围内的通知、更新角标——App 没在运行也能收。
  /// 用带完成回调的版本（同 willPresent 的原因）。
  nonisolated func application(
    _ application: UIApplication,
    didReceiveRemoteNotification userInfo: [AnyHashable: Any],
    fetchCompletionHandler completionHandler: @escaping @Sendable (UIBackgroundFetchResult) -> Void
  ) {
    guard let chatId = (userInfo["readChat"] as? NSNumber)?.int64Value,
      let seq = (userInfo["readSeq"] as? NSNumber)?.int64Value
    else {
      completionHandler(.noData)
      return
    }
    Self.pushLog.info("read sync: chat \(chatId) through \(seq)")
    let badge = (userInfo["badge"] as? NSNumber)?.intValue
    Self.clearReadNotifications([chatId: seq]) {
      if let badge { UNUserNotificationCenter.current().setBadgeCount(badge) }
      DispatchQueue.main.async { completionHandler(.newData) }
    }
  }

  /// 收掉已读范围内的系统通知（判断见 NotificationReadPolicy）。
  nonisolated static func clearReadNotifications(_ readThrough: [Int64: Int64], then done: (@Sendable () -> Void)? = nil) {
    // 回调是 @Sendable 的，UNUserNotificationCenter 不是 Sendable：回调里再取一次（同一个单例），不捕获外面的。
    UNUserNotificationCenter.current().getDeliveredNotifications { list in
      let ids = list.compactMap { n -> String? in
        let info = n.request.content.userInfo
        guard NotificationReadPolicy.isRead(
          chatId: (info["chatId"] as? NSNumber)?.int64Value,
          seq: (info["seq"] as? NSNumber)?.int64Value,
          readThrough: readThrough
        ) else { return nil }
        return n.request.identifier
      }
      if !ids.isEmpty { UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids) }
      pushLog.info("cleared \(ids.count) of \(list.count) delivered notifications")
      done?()
    }
  }

  nonisolated static let pushLog = Logger(subsystem: "com.xiaomouz.betterchat", category: "push")

  // 用带完成回调的版本，并在主线程上调用回调：async 版本会在后台线程结束，系统随后在后台线程碰 UIKit，直接崩溃。
  nonisolated func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping @Sendable (UNNotificationPresentationOptions) -> Void
  ) {
    let chatId = Self.chatId(notification.request.content.userInfo)
    let content = notification.request.content
    let title = content.title, body = content.body
    // 发送者头像（服务端放在推送里的 64px 小图）。
    let sender = content.userInfo["sender"] as? [String: Any]
    let avatar = (sender?["avatar"] as? String).flatMap { Data(base64Encoded: $0) }
    // App 在前台：不弹系统通知；不是正在看的会话就显示 App 内横幅（点开可以快速回复）。
    Task { @MainActor in
      #if targetEnvironment(macCatalyst)
      if UIApplication.shared.applicationState != .active {
        completionHandler([.banner, .sound, .badge])
        return
      }
      #endif
      if let model, let chatId, chatId != model.openChatId {
        model.showBanner(InAppBanner(chatId: chatId, title: title, body: body, avatar: avatar))
      }
      completionHandler([])
    }
  }

  nonisolated func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping @Sendable () -> Void
  ) {
    let chatId = Self.chatId(response.notification.request.content.userInfo)
    // 「手机通知已关闭」（服务端 notifyPhoneNotificationsOff）：点开就重新打开，不跳设置页。
    let resumePhone = (response.notification.request.content.userInfo["phoneNotifications"] as? String) == "off"
    Task { @MainActor in
      if resumePhone { (self.model ?? AppModel.shared).resumePhoneNotificationsFromPush() }
      if let chatId {
        // 冷启动时界面还没接上 model：先记下，接上后再打开。
        if let model { model.pendingChat = chatId } else { pendingChat = chatId }
      }
      completionHandler()
    }
  }

  #if DEBUG
    nonisolated private static func debugCommunicationNotification() {
      let content = UNMutableNotificationContent()
      content.title = "Something"
      content.body = "通讯通知测试"
      content.threadIdentifier = "chat-153"
      let face = Bundle.main.url(forResource: "QQFaces/s14", withExtension: "png").flatMap { try? Data(contentsOf: $0) }
      var sender: [String: Any] = ["id": NSNumber(value: 3889683447), "name": "鳅鳝的G7人-测试中"]
      if let face { sender["avatar"] = face.base64EncodedString() }
      content.userInfo = ["chatId": NSNumber(value: 153), "seq": NSNumber(value: 1), "sender": sender, "group": "Something"]
      // 和通知扩展走同一条路（makeAsync）。
      nonisolated(unsafe) let pending = content
      Task {
        let final = await CommunicationContent.makeAsync(pending) ?? pending
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: final, trigger: UNTimeIntervalNotificationTrigger(timeInterval: 3, repeats: false))
        try? await UNUserNotificationCenter.current().add(request)
      }
    }
  #endif

  /// 冷启动时点的通知（model 还没接上）。
  var pendingChat: Int64?

  func attach(_ model: AppModel) {
    self.model = model
    if let chatId = pendingChat {
      pendingChat = nil
      model.pendingChat = chatId
    }
  }

  nonisolated private static func chatId(_ info: [AnyHashable: Any]) -> Int64? {
    (info["chatId"] as? NSNumber)?.int64Value
  }
}

extension AppModel {
  /// 登录后调用：问通知权限（只问一次，之后系统记住），并向 APNs 要令牌。
  func registerForPush() {
    CallKitBridge.shared.register()
    Task {
      let center = UNUserNotificationCenter.current()
      let granted = (try? await center.requestAuthorization(options: [.alert, .badge, .sound])) ?? false
      guard granted else { return }
      UIApplication.shared.registerForRemoteNotifications()
    }
  }

  /// VoIP 推送的令牌（PushKit）：来电时服务端发 VoIP 推送，App 交给 CallKit。
  func didReceiveVoipToken(_ hex: String) {
    guard let session else { return }
    var req = Qqbridge_V1_RegisterPushRequest()
    req.apnsVoipToken = hex
    #if DEBUG
      req.environment = .sandbox
    #else
      req.environment = .production
    #endif
    Task { _ = await session.api.auth.registerPush(request: req, headers: session.api.headers) }
  }

  func didReceivePushToken(_ hex: String) {
    guard let session else { return }
    var req = Qqbridge_V1_RegisterPushRequest()
    req.apnsToken = hex
    // Debug 包用开发证书签名，令牌属于 sandbox；TestFlight / App Store 的是 production。
    #if DEBUG
      req.environment = .sandbox
    #else
      req.environment = .production
    #endif
    Task { _ = await session.api.auth.registerPush(request: req, headers: session.api.headers) }
  }

  /// 角标（图标和"消息"标签）：与服务端推送里的角标一致，见 DialogItem.badgeCount。
  /// 顺带收掉已经读完的会话的系统通知（在这里看了、在 QQ 或别的设备上读了都算）。
  func updateBadge(_ dialogs: [DialogItem]) {
    let count = dialogs.reduce(0) { $0 + $1.badgeCount }
    if count != unreadBadge { unreadBadge = count }
    UNUserNotificationCenter.current().setBadgeCount(count)
    let readThrough = Dictionary(dialogs.map { ($0.id, $0.dialog.readInboxMaxSeq) }, uniquingKeysWith: max)
    clearNotifications(readThrough: readThrough)
  }

  /// 打开会话时也只清除已读范围内的通知，稍后同步推进游标时会继续清理。
  func clearNotifications(chatId: Int64) {
    guard let dialog = try? session?.store.dialog(chatId: chatId) else { return }
    clearNotifications(readThrough: [chatId: dialog.readInboxMaxSeq])
  }

  nonisolated private func clearNotifications(readThrough: [Int64: Int64]) {
    AppDelegate.clearReadNotifications(readThrough)
  }
}

extension DialogItem {
  /// 算进角标的未读：会提醒的会话算全部未读；免打扰、群助手、只提醒 @我 的会话只算 @我 和回复我。@全体成员 不单独算。
  var badgeCount: Int {
    if isMuted || dialog.notifyPolicy == "mentions" { return Int(dialog.unreadMentions + dialog.unreadReplies) }
    return Int(dialog.unreadCount)
  }
}

/// App 内横幅：前台收到别的会话的消息时显示在顶部。
struct InAppBanner: Identifiable, Equatable {
  let id = UUID()
  let chatId: Int64
  let title: String
  let body: String
  /// 发送者头像（推送里带的小图）；没有时用会话的头像。
  var avatar: Data? = nil
}

extension AppModel {
  func showBanner(_ banner: InAppBanner) {
    self.banner = banner
    Task {
      try? await Task.sleep(for: .seconds(4))
      if self.banner?.id == banner.id { self.banner = nil }
    }
  }
}

/// 屏幕上的一个聊天页。
struct VisibleChat: Equatable {
  let token: UUID
  let chatId: Int64
}
