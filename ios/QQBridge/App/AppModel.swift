// App 的全局状态：登录与否、同步引擎的连接状态。界面只观察这里和本地库。
import Foundation
import Observation
import QQBridgeKit
import QQBridgeProto
import UIKit

@MainActor
@Observable
final class AppModel {
  /// 只有一个：VoIP 推送可能在界面还没起来时就把 App 拉起（CallKitBridge 要直接用它）。
  static let shared = AppModel()

  enum Phase {
    case launching
    case loggedOut
    case ready(Session)
  }

  private(set) var phase: Phase = .launching
  private(set) var connection: ConnectionState = .connecting
  /// 正在输入：会话 id → 截止时间。
  private(set) var typing: [Int64: Date] = [:]
  /// 正在退出登录（清缓存可能要几秒，设置页按钮显示进度）。
  private(set) var loggingOut = false
  /// 通话界面的状态（来电、接听、挂断）。
  let calls = CallManager()
  /// 「通知手机」开关（各端同步）。
  let phoneNotifications = PhoneNotifications()
  /// 最近搜索（关键词 + 筛选），按 QQ 号隔开。
  let searchHistory = SearchHistory.shared
  /// 点了「手机通知已关闭」推送、界面还没登录好：登录好后再打开。
  @ObservationIgnored private var resumePhoneNotificationsPending = false
  /// QQ 是否实际在线（服务端同时检查插件连接和 QQ 登录状态）：nil = 还不知道（比如服务器本身连不上）。
  private(set) var qqOnline: Bool?
  /// 登录着的 QQ（昵称、号码、在线状态）：每次查状态时更新，并存在本机，设置页打开时直接显示。
  private(set) var qqAccount: Qqbridge_V1_QqStatus? = AppModel.cachedQqAccount()
  /// 自己的头像（图片本身在本地媒体缓存里，这里只记 sha256）。
  private(set) var qqAvatarSha256: String? = UserDefaults.standard.string(forKey: AppModel.qqAvatarKey)

  func setQqAvatar(_ sha256: String) {
    guard sha256 != qqAvatarSha256 else { return }
    qqAvatarSha256 = sha256
    UserDefaults.standard.set(sha256, forKey: Self.qqAvatarKey)
  }
  /// 点了通知、要打开的会话（会话列表接手后清空）。
  var pendingChat: Int64?
  /// 未读角标（图标角标和"消息"标签上的数字）：见 DialogItem.badgeCount。
  var unreadBadge = 0
  /// 再点一次"消息"标签：会话列表跳到下一个有未读的会话。
  var nextUnreadTick = 0
  /// 正在看的会话：前台收到它的推送时不弹横幅。
  /// 屏幕上的聊天页（按出现顺序）：最后一个是正在看的会话。按登记号增删，和页面出现 / 消失的先后无关
  /// （以前直接记一个会话号，从通知进会话时旧页的「消失」晚于新页的「出现」，会把正在看的会话清掉，结果又弹了这个会话的横幅）。
  private(set) var visibleChats: [VisibleChat] = []
  var openChatId: Int64? { visibleChats.last?.chatId }

  func chatAppeared(_ token: UUID, chatId: Int64) {
    visibleChats.removeAll { $0.token == token }
    visibleChats.append(VisibleChat(token: token, chatId: chatId))
    clearNotifications(chatId: chatId)
  }

  func chatDisappeared(_ token: UUID) {
    visibleChats.removeAll { $0.token == token }
  }
  /// 顶部的 App 内横幅（前台收到别的会话的消息）。
  var banner: InAppBanner?
  /// 点了横幅：快速回复的浮层。
  var quickReplyChat: Int64?
  /// 跳到某个会话的某条消息（从查找聊天记录、共享媒体等子页面回到聊天看上下文）。
  var messageJump: MessageJump?

  /// 每个会话里的「查找聊天记录」：关键词、筛选、结果和看到第几条。点结果跳回聊天后再回来还在原处（2026-11-08 用户要求）。
  @ObservationIgnored private var chatSearches: [Int64: ChatSearchSession] = [:]

  func chatSearch(_ chatId: Int64, session: Session) -> ChatSearchSession {
    if let s = chatSearches[chatId] { return s }
    let s = ChatSearchSession(pager: MessageSearchPager(session: session, chatId: chatId))
    chatSearches[chatId] = s
    return s
  }

  func existingChatSearch(_ chatId: Int64) -> ChatSearchSession? { chatSearches[chatId] }

  func openMessage(chatId: Int64, seq: Int64) {
    messageJump = MessageJump(chatId: chatId, seq: seq)
    if openChatId != chatId { pendingChat = chatId }
  }

  /// 底部的一行提示（例如转发成功），带会话的点一下打开那个会话。
  private(set) var toast: AppToast?

  func showToast(_ t: AppToast) {
    toast = t
    Task {
      try? await Task.sleep(for: .seconds(t.chatId == nil ? 3 : 6))
      if toast?.id == t.id { toast = nil }
    }
  }

  func dismissToast() { toast = nil }

  /// 点了「手机通知已关闭」推送：直接打开（不进设置页），底部提示一下。
  func resumePhoneNotificationsFromPush() {
    guard session != nil else {
      resumePhoneNotificationsPending = true
      return
    }
    Task {
      let ok = await phoneNotifications.turnOn()
      showToast(AppToast(text: ok ? "手机通知已打开" : "没能打开手机通知，请稍后在设置里重试"))
    }
  }
  private var statusTask: Task<Void, Never>?

  /// 本地数据放这里（以后有 App Group 时换成共享容器，通知扩展也能读）。
  private let container: URL = {
    #if targetEnvironment(macCatalyst)
    return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appending(path: "BetterChatMac", directoryHint: .isDirectory)
    #else
    if let group = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.com.xiaomouz.betterchat") {
      return group
    }
    return FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0].deletingLastPathComponent()
    #endif
  }()

  #if targetEnvironment(macCatalyst)
  private let tokens: any TokenStore = KeychainTokenStore(service: "com.xiaomouz.betterchat.mac.device")
  private let platform = "macos"
  #else
  private let tokens: any TokenStore = KeychainTokenStore()
  private let platform = "ios"
  #endif
  private var eventsTask: Task<Void, Never>?

  /// 附件的上传管理器（见 UploadCenter.swift）；Mac 用原来的附件条，这里一直是 nil。
  private(set) var uploads: UploadManager?
  #if !targetEnvironment(macCatalyst)
  @ObservationIgnored private(set) var uploadCenter: UploadCenter?
  #endif

  var session: Session? {
    if case .ready(let s) = phase { return s }
    return nil
  }

  /// 存储页设的缓存上限、保留天数（键和默认值同 SettingsViews 的 @AppStorage）。
  /// 建 Session 时就要带上：以前只在改设置时才 setLimits，启动后第一次入缓存按默认的 2 GB / 7 天清掉了用户想留的媒体。
  static var cacheLimits: MediaCacheLimits {
    let defaults = UserDefaults.standard
    let cap = defaults.object(forKey: "cacheCapGB") as? Int ?? 2
    let days = defaults.object(forKey: "cacheDays") as? Int ?? 7
    return MediaCacheLimits(capGB: cap, days: days)
  }

  /// 启动：钥匙串里有令牌就直接进去，没有就去登录页。
  func launch() {
    guard case .launching = phase else { return }
    let loaded: (config: ServerConfig, token: String)?
    do { loaded = try tokens.load() } catch {
      #if !targetEnvironment(macCatalyst)
      // 手机重启后还没解锁过，后台上传传完就把 App 拉起来了：钥匙串读不了不等于没登录，等打开 App 时再读。
      if !UIApplication.shared.isProtectedDataAvailable { return }
      #endif
      loaded = nil
    }
    if var saved = loaded {
      #if DEBUG
      // 调试：启动参数 -debugServerURL http://127.0.0.1:<端口> 只在这次运行里换服务端地址（不写回钥匙串），
      // 用来经本机弱网代理实测整个 App。
      if let override = UserDefaults.standard.string(forKey: "debugServerURL"), let url = URL(string: override) {
        saved.config.baseURL = url
      }
      #endif
      guard let session = try? Session(config: saved.config, token: saved.token, container: container,
                                       cacheLimits: Self.cacheLimits, recoverInterruptedSends: true) else {
        phase = .loggedOut
        return
      }
      enter(session)
    } else {
      phase = .loggedOut
    }
  }

  func login(server: String, username: String, password: String) async throws {
    guard let url = Self.normalize(server) else { throw LoginError.badServer }
    let session = try await Session.login(
      config: ServerConfig(baseURL: url),
      username: username,
      password: password,
      deviceName: deviceName(),
      platform: platform,
      recoverInterruptedSends: true,
      cacheLimits: Self.cacheLimits,
      tokens: tokens,
      container: container
    )
    await session.discardCacheOfOtherAccounts()
    enter(session)
  }

  /// clearCache = false：保留本机的会话、消息和媒体缓存，下次登录同一个 QQ 号直接用。
  func logout(clearCache: Bool = true) async {
    guard let session, !loggingOut else { return }
    loggingOut = true
    defer { loggingOut = false }
    qqAccount = nil
    qqAvatarSha256 = nil
    UserDefaults.standard.removeObject(forKey: Self.qqAccountKey)
    UserDefaults.standard.removeObject(forKey: Self.qqAvatarKey)
    eventsTask?.cancel()
    statusTask?.cancel()
    // 各会话的「查找聊天记录」拿着旧 Session（令牌已吊销）：不清的话再登录后搜索都失败，还显示旧账号的结果。
    chatSearches.removeAll()
    // 不保留缓存就连搜索记录一起清；保留时留着，下次登录如果换了 QQ 号由 setOwner 丢掉。
    if clearCache { searchHistory.clearAll() }
    await phoneNotifications.detach()
    #if !targetEnvironment(macCatalyst)
    await uploadCenter?.shutdown()
    uploadCenter = nil
    uploads = nil
    #endif
    await session.logout(tokens: tokens, clearCache: clearCache)
    phase = .loggedOut
  }

  /// 前后台切换的上一个任务：新的等它做完再做。
  /// 快速地失去焦点又回来（控制中心、系统弹窗）时两个任务在 SyncEngine 上谁先谁后不确定，stop 落在 start 后面就一直收不到新消息。
  @ObservationIgnored private var lifecycleTask: Task<Void, Never>?

  /// 回到前台 / 进入后台。
  func setActive(_ active: Bool) {
    guard let session else { return }
    let previous = lifecycleTask
    lifecycleTask = Task {
      await previous?.value
      if active {
        await session.sync.start()
        await self.calls.refresh()
        await self.refreshQqStatus()
      } else {
        await session.sync.stop()
        _ = try? session.store.trimMessages(keep: await session.sync.pinnedRanges())
      }
    }
  }

  func isTyping(_ chatId: Int64) -> Bool {
    (typing[chatId] ?? .distantPast) > Date()
  }

  /// 问一次服务端 QQ 在不在线。
  func refreshQqStatus() async {
    guard let session else { return }
    do {
      let status = try await session.api.admin.getStatus(request: .init(), headers: session.api.headers).get()
      qqOnline = !status.qq.isEmpty && status.qq.allSatisfy(\.connected)
      qqAccount = status.qq.first
      searchHistory.setOwner(status.qq.first?.uin)
      UserDefaults.standard.set(try? status.qq.first?.serializedData(), forKey: Self.qqAccountKey)
    } catch {
      qqOnline = nil
    }
  }

  private static let qqAccountKey = "qqAccountCache"
  private static let qqAvatarKey = "qqAvatarCache"

  private static func cachedQqAccount() -> Qqbridge_V1_QqStatus? {
    guard let data = UserDefaults.standard.data(forKey: qqAccountKey) else { return nil }
    return try? Qqbridge_V1_QqStatus(serializedBytes: data)
  }

  private func enter(_ session: Session) {
    #if !targetEnvironment(macCatalyst)
    let center = UploadCenter(session: session, container: container)
    uploadCenter = center
    uploads = center.manager
    center.startIfForeground()
    #endif
    phase = .ready(session)
    searchHistory.setOwner(qqAccount?.uin)
    calls.session = session
    phoneNotifications.attach(session)
    if resumePhoneNotificationsPending {
      resumePhoneNotificationsPending = false
      resumePhoneNotificationsFromPush()
    }
    Task { await calls.refresh() }
    registerForPush()
    Task.detached(priority: .utility) { await session.store.backfillMediaIndex() }
    statusTask?.cancel()
    statusTask = Task { [weak self] in
      while !Task.isCancelled {
        await self?.refreshQqStatus()
        try? await Task.sleep(for: .seconds(60))
      }
    }
    eventsTask?.cancel()
    eventsTask = Task { [weak self] in
      let events = await session.sync.events()
      await session.sync.start()
      for await event in events {
        guard let self else { return }
        switch event {
        case .connection(let state):
          self.connection = state
          if state == .unauthenticated {
            await self.logout()
          }
        case .typing(let t):
          self.typing[t.chatID] = Date().addingTimeInterval(6)
        case .call(let call):
          self.calls.update(call)
        case .mediaReady(let m):
          MediaReady.shared.publish(m)
          MediaProgress.shared.finished(m)
        case .mediaProgress(let m):
          MediaProgress.shared.update(m)
        case .outboxProgress(let p):
          self.uploads?.relayProgress(p)
        }
      }
    }
  }

  private func deviceName() -> String {
    #if targetEnvironment(simulator)
      "iOS 模拟器"
    #else
      ProcessInfo.processInfo.hostName
    #endif
  }

  /// 补全服务器地址：没写协议时，本机和局域网地址用 http，其他用 https；去掉多余的空白和结尾的斜杠。
  nonisolated static func normalize(_ input: String) -> URL? {
    var s = input.trimmingCharacters(in: .whitespacesAndNewlines)
    while s.hasSuffix("/") { s.removeLast() }
    guard !s.isEmpty else { return nil }
    if !s.contains("://") {
      let host = s.split(separator: ":").first.map(String.init) ?? s
      let local = host == "localhost" || host.hasPrefix("127.") || host.hasPrefix("192.168.") || host.hasPrefix("10.") || host.hasSuffix(".local")
      s = (local ? "http://" : "https://") + s
    }
    guard let url = URL(string: s), let scheme = url.scheme, ["http", "https"].contains(scheme), url.host() != nil else { return nil }
    return url
  }

  enum LoginError: LocalizedError {
    case badServer
    var errorDescription: String? { "服务器地址不对" }
  }
}

/// 给同时引入 LiveKit 的文件用（LiveKit 也有 Session，名字会冲突）。
typealias BridgeSession = Session
