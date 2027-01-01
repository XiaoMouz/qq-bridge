// 手机发附件的系统接线（只在 iPhone / iPad；Mac 用原来的附件条）：
// - 持有 UploadManager，用后台 URLSession 传：App 被停住、被系统回收后，系统手里的那一片照样传完；
// - 点发送时申请一个「继续处理任务」（BGContinuedProcessingTask）：锁屏、灵动岛上有系统画的进度，App 在后台也能一直跑；
//   申请不到、被系统收回时退回后台 URLSession，照样能传完，只是没有系统进度，每片之间要等系统唤醒；
// - 第一段真的停住、不会自己接着传时才发本地通知。
#if !targetEnvironment(macCatalyst)
import BackgroundTasks
import QQBridgeKit
import SwiftUI
import UserNotifications

@MainActor
final class UploadCenter {
  static let sessionIdentifier = "com.xiaomouz.betterchat.uploads"

  let manager: UploadManager
  private let systemProgress = UploadSystemProgress()
  private var graceTask = UIBackgroundTaskIdentifier.invalid

  init(session: Session, container: URL) {
    manager = UploadManager(
      api: session.api, store: session.store, sender: session.sender, media: session.media,
      directory: container.appending(path: "Library/Application Support/uploads", directoryHint: .isDirectory),
      transport: .background(identifier: Self.sessionIdentifier), network: PathNetworkStatus())
    manager.onActivityChange = { [weak self] in
      guard let self else { return }
      systemProgress.update(manager.activity)
    }
    manager.onStopped = { stopped in
      // 正在用 App：气泡和会话列表已经显示了。
      guard UIApplication.shared.applicationState != .active else { return }
      UploadStoppedNotice.post(stopped)
    }
    systemProgress.onExpire = { [weak self] in
      guard let self else { return }
      if UploadInterruption.isUserStop(lastProgress: manager.lastProgress, waitingForNetwork: manager.isWaitingForNetwork, now: Date()) {
        manager.stopAll()
      }
    }
  }

  /// 系统为了别的事（来电）在后台把 App 拉起来时先不动，等打开 App，或系统说上传有结果了再开始。
  func startIfForeground() {
    guard UIApplication.shared.applicationState != .background else { return }
    Task { await manager.start() }
  }

  /// 后台上传有结果，系统唤醒了 App。
  func systemWoke(_ done: @escaping @Sendable () -> Void) {
    manager.handleSystemEvents(done)
    Task { await manager.start(inBackground: UIApplication.shared.applicationState == .background) }
  }

  func scenePhaseChanged(_ phase: ScenePhase) {
    switch phase {
    case .active:
      Task { await manager.start() }
      manager.setBackground(false)
      endGrace()
      UploadStoppedNotice.clear()
    case .inactive:
      // 刚点完发送就切出去：系统进度只能在前台申请。
      systemProgress.submitNow()
    case .background:
      manager.setBackground(true)
      beginGrace()
    @unknown default: break
    }
  }

  func shutdown() async {
    await manager.shutdown()
    systemProgress.finish(success: false)
    endGrace()
    UploadStoppedNotice.clear()
  }

  /// 切到后台：要几秒把下一片切好、交给系统。
  private func beginGrace() {
    guard graceTask == .invalid, manager.hasWork else { return }
    graceTask = UIApplication.shared.beginBackgroundTask(withName: "upload") { [weak self] in self?.endGrace() }
    Task {
      // 刚切过去时可能正停在「系统在传上一片」，马上传完还要接着交下一片：留到系统给的时间快用完。
      try? await Task.sleep(for: .seconds(2))
      await manager.waitUntilSettled(timeout: 20)
      endGrace()
    }
  }

  private func endGrace() {
    guard graceTask != .invalid else { return }
    UIApplication.shared.endBackgroundTask(graceTask)
    graceTask = .invalid
  }
}

/// 系统的「继续处理任务」被停掉时，是用户点的停止，还是系统自己收回的。
/// 系统只给同一个回调，不说原因。文档写明没有进度的任务会被优先收回，所以：刚刚还有进度的当作用户点了停止，
/// 卡住、等网络的当作系统收回（后台上传接着传）。
enum UploadInterruption {
  static func isUserStop(lastProgress: Date, waitingForNetwork: Bool, now: Date) -> Bool {
    !waitingForNetwork && now.timeIntervalSince(lastProgress) < 10
  }
}

/// 锁屏、灵动岛上的系统进度。一轮上传（从空闲到全部传完）一个任务。
@MainActor
final class UploadSystemProgress {
  var onExpire: (() -> Void)?

  private var activity: UploadManager.Activity?
  /// 已经申请的标识；每次用新的（同一个标识注册两次 App 会被系统结束）。
  private var identifier: String?
  private var task: BGContinuedProcessingTask?
  private var delayed: Task<Void, Never>?
  /// 这一轮被停掉过，不再申请。
  private var ended = false

  func update(_ new: UploadManager.Activity?) {
    guard new != activity else { return }
    activity = new
    guard let new else {
      finish(success: true)
      return
    }
    if let task { show(new, on: task) } else if identifier == nil, delayed == nil, !ended {
      // 半秒内就传完的不闪一下系统界面。
      delayed = Task { [weak self] in
        try? await Task.sleep(for: .milliseconds(500))
        guard !Task.isCancelled else { return }
        self?.submitNow()
      }
    }
  }

  func submitNow() {
    guard identifier == nil, !ended, let activity, UIApplication.shared.applicationState != .background else { return }
    delayed?.cancel()
    let id = "com.xiaomouz.betterchat.upload." + UUID().uuidString
    identifier = id
    let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: .main) { [weak self] task in
      nonisolated(unsafe) let task = task
      MainActor.assumeIsolated {
        guard let task = task as? BGContinuedProcessingTask, let self, self.identifier == id, self.activity != nil else {
          task.setTaskCompleted(success: true)
          return
        }
        self.begin(task)
      }
    }
    guard registered else { return }
    let title = UploadProgressText.title(activity), subtitle = UploadProgressText.subtitle(activity)
    Task.detached(priority: .userInitiated) {
      let request = BGContinuedProcessingTaskRequest(identifier: id, title: title, subtitle: subtitle)
      // 申请不到（系统忙、模拟器）就没有系统进度，上传本身不受影响。
      try? BGTaskScheduler.shared.submit(request)
    }
  }

  private func begin(_ task: BGContinuedProcessingTask) {
    self.task = task
    task.expirationHandler = { [weak self] in
      DispatchQueue.main.async { MainActor.assumeIsolated { self?.expired() } }
    }
    if let activity { show(activity, on: task) }
  }

  private func expired() {
    guard let task else { return }
    self.task = nil
    ended = true
    onExpire?()
    task.setTaskCompleted(success: false)
  }

  private func show(_ activity: UploadManager.Activity, on task: BGContinuedProcessingTask) {
    task.progress.totalUnitCount = max(1, activity.totalBytes)
    task.progress.completedUnitCount = activity.sentBytes
    task.updateTitle(UploadProgressText.title(activity), subtitle: UploadProgressText.subtitle(activity))
  }

  func finish(success: Bool) {
    delayed?.cancel()
    delayed = nil
    if let task {
      if success { task.progress.completedUnitCount = task.progress.totalUnitCount }
      task.setTaskCompleted(success: success)
    } else if let identifier {
      BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
    }
    task = nil
    identifier = nil
    ended = false
  }
}

enum UploadProgressText {
  static func title(_ activity: UploadManager.Activity) -> String {
    activity.count > 1 ? "正在发送 \(activity.count) 个附件" : "正在发送\(activity.kind.label)"
  }
  static func subtitle(_ activity: UploadManager.Activity) -> String { ByteText.progress(activity.sentBytes, activity.totalBytes) }
}

extension TransferKind {
  var label: String {
    switch self {
    case .image, .stored: "图片"
    case .video: "视频"
    case .file: "文件"
    case .text: "文字"
    }
  }
}

/// 「18.3 / 48.2 MB」：两个数用同一个单位，只写一次。
enum ByteText {
  static func progress(_ sent: Int64, _ total: Int64) -> String {
    let unit = unit(total)
    return "\(number(min(sent, total), unit)) / \(number(total, unit)) \(unit.name)"
  }
  static func size(_ bytes: Int64) -> String {
    let unit = unit(bytes)
    return "\(number(bytes, unit)) \(unit.name)"
  }

  private typealias Unit = (name: String, size: Double, digits: Int)
  /// 和文件气泡上的大小（ByteCountFormatter）一样按 1000 进位。
  private static func unit(_ bytes: Int64) -> Unit {
    switch bytes {
    case 999_950_000...: ("GB", 1e9, 2)
    case 999_500...: ("MB", 1e6, 1)
    default: ("KB", 1e3, 0)
    }
  }
  private static func number(_ bytes: Int64, _ unit: Unit) -> String {
    String(format: "%.\(unit.digits)f", Double(bytes) / unit.size)
  }
}

/// 没传完停下来了：一个会话一条通知，点了进那个会话。
enum UploadStoppedNotice {
  private static let prefix = "upload-stopped-"

  static func content(_ stopped: [UploadManager.Stopped]) -> (title: String, body: String) {
    let title = stopped.count == 1 ? "\(stopped[0].kind.label)没传完" : "\(stopped.count) 个附件没传完"
    // 点「继续」也没用的，说清原因。
    let resumable = stopped.first { !$0.reason.isPermanent }
    return (title, resumable == nil ? stopped[0].reason.message : "打开 BetterChat 可以接着传")
  }

  static func post(_ stopped: [UploadManager.Stopped]) {
    for (chatId, list) in Dictionary(grouping: stopped, by: \.chatId) {
      let text = content(list)
      let content = UNMutableNotificationContent()
      content.title = text.title
      content.body = text.body
      content.sound = .default
      content.userInfo = ["chatId": NSNumber(value: chatId)]
      UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: prefix + String(chatId), content: content, trigger: nil))
    }
  }

  /// 打开了 App：列表里看得到，通知不用留着。
  static func clear() {
    UNUserNotificationCenter.current().getDeliveredNotifications { list in
      let ids = list.map(\.request.identifier).filter { $0.hasPrefix(prefix) }
      if !ids.isEmpty { UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids) }
    }
  }
}
#endif
