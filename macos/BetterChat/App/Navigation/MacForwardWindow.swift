import QQBridgeKit
import SwiftUI
import UIKit

/// 合并转发的「聊天记录」：独立窗口，一条记录一个。
/// 2026-12-29 用户要求：以前是挂在主窗口上的模态表单，盖住聊天；按窗口截图时内容还会往左上偏。
@MainActor
final class MacForwardWindows {
  static let shared = MacForwardWindows()
  static let activityType = "com.xiaomouz.betterchat.mac.forward"
  static let configurationName = "Forward"

  struct Content {
    let session: Session
    let chatId: Int64
    let seq: Int64
    let title: String
  }

  typealias Activate = (NSUserActivity, @escaping @MainActor () -> Void) -> Void
  /// 已请求、还没连上场景的内容（会话对象放不进 NSUserActivity）。
  private var pending: [String: Content] = [:]
  private let activate: Activate
  private let reportFailure: () -> Void

  init(activate: @escaping Activate = { activity, failed in
    var request = UISceneSessionActivationRequest(role: .windowApplication)
    request.userActivity = activity
    UIApplication.shared.activateSceneSession(for: request) { _ in Task { @MainActor in failed() } }
  }, reportFailure: @escaping () -> Void = {
    AppModel.shared.showToast(AppToast(text: "无法打开聊天记录，请重试"))
  }) {
    self.activate = activate
    self.reportFailure = reportFailure
  }

  static func identifier(chatId: Int64, seq: Int64) -> String { "forward:\(chatId):\(seq)" }

  func open(_ content: Content) {
    let id = Self.identifier(chatId: content.chatId, seq: content.seq)
    // 同一条记录已经开着：拉到前面。按场景委托找（代码里新建的场景 configuration.name 是 nil）。
    if let session = UIApplication.shared.openSessions.first(where: { ($0.scene?.delegate as? MacForwardSceneDelegate)?.id == id }) {
      UIApplication.shared.activateSceneSession(for: UISceneSessionActivationRequest(session: session))
      return
    }
    // 连点两下：第一次的窗口还没出来，不再开第二个。
    guard pending.updateValue(content, forKey: id) == nil else { return }
    let activity = NSUserActivity(activityType: Self.activityType)
    activity.userInfo = ["forwardID": id]
    activity.targetContentIdentifier = id
    activate(activity) { [weak self] in
      guard let self, pending.removeValue(forKey: id) != nil else { return }
      reportFailure()
    }
  }

  func take(_ activities: Set<NSUserActivity>) -> Content? {
    guard let id = activities.first(where: { $0.activityType == Self.activityType })?.userInfo?["forwardID"] as? String else { return nil }
    return pending.removeValue(forKey: id)
  }

  /// 退出登录：内容依赖的账号会话失效，全部关掉。
  func closeAll() {
    pending.removeAll()
    for session in UIApplication.shared.openSessions where session.scene?.delegate is MacForwardSceneDelegate {
      UIApplication.shared.requestSceneSessionDestruction(session, options: nil)
    }
  }
}

@MainActor
final class MacForwardSceneDelegate: UIResponder, UIWindowSceneDelegate {
  var window: UIWindow?
  private(set) var id: String?

  func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
    guard let scene = scene as? UIWindowScene else { return }
    MacWindowKind.mark(session, MacForwardWindows.configurationName)
    guard let content = MacForwardWindows.shared.take(options.userActivities) else {
      // 重启后恢复出来的窗口没有内容，关掉；只剩它时补开主窗口。
      UIApplication.shared.requestSceneSessionDestruction(session, options: nil)
      if MacWindowKind.mainSession == nil {
        UIApplication.shared.activateSceneSession(for: UISceneSessionActivationRequest(role: .windowApplication))
      }
      return
    }
    let id = MacForwardWindows.identifier(chatId: content.chatId, seq: content.seq)
    self.id = id
    scene.activationConditions.canActivateForTargetContentIdentifierPredicate = NSPredicate(format: "SELF == %@", id)
    scene.sizeRestrictions?.minimumSize = CGSize(width: 360, height: 320)
    scene.titlebar?.titleVisibility = .visible
    scene.titlebar?.toolbar = nil
    scene.title = content.title.isEmpty ? "聊天记录" : content.title
    let window = UIWindow(windowScene: scene)
    window.tintColor = .systemBlue
    let page = NavigationStack {
      ForwardView(session: content.session, chatId: content.chatId, seq: content.seq, path: [], title: content.title)
    }
    window.rootViewController = UIHostingController(rootView: page.environment(AppModel.shared).environment(\.session, content.session))
    // 发送者的资料卡在鼠标位置弹出（见 MacPopover.swift）。
    if let root = window.rootViewController?.view { MacPointer.install(on: root) }
    self.window = window
    window.makeKeyAndVisible()
    // 开着几个时依次错开，不完全叠在一起。
    let others = UIApplication.shared.connectedScenes.filter { $0 !== scene && $0.delegate is MacForwardSceneDelegate }.count
    let step = CGFloat(others % 8) * 28
    scene.requestGeometryUpdate(.Mac(systemFrame: CGRect(x: 280 + step, y: 140 + step, width: 520, height: 640)))
  }

  func sceneDidDisconnect(_ scene: UIScene) {
    window?.rootViewController = nil
    window = nil
  }
}
