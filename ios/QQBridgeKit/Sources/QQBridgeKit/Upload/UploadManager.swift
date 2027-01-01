// 手机发附件的上传管理器：整个 App 一个（跟着登录走），和聊天页面无关。
// - 点发送后任务马上进本地库（uploadTask + outbox），气泡立刻出现；源文件放在 Application Support/uploads/<id>/；
// - 第一段（手机 → 服务端）全局一次传一个，按点发送的先后；断网停在原处，恢复后从断点接着传，不因为次数用完而失败；
// - 传完用同一个 clientRandomId 调 SendMessage，之后的状态看 outbox 条目和 outbox_progress 临时事件；
// - 同一次发送里附件在前、文字在后，文字也是批次里的一项；前面的失败或取消了，后面的照常发。
// 服务端协议见 packages/server/src/api/upload-routes.ts、media/upload.ts（tus 1.0：HEAD 查断点，PATCH 从断点追加）。
import Connect
import Foundation
import GRDB
import Observation
import QQBridgeProto

/// 点发送时的一项。
public struct UploadDraft: Sendable {
  public enum Source: Sendable {
    case data(Data)
    /// 临时文件：会被移动（不是拷贝）到上传目录，不占双倍空间。
    case file(URL)
    /// 服务端已有的图片 / 表情。
    case stored(sha256: String, sticker: Bool)
    case text([Qqbridge_V1_OutgoingSegment])
  }

  public var kind: TransferKind
  public var source: Source
  public var name: String
  public var mime: String
  /// 视频首帧（JPEG）；图片直接用原文件。
  public var thumbnail: Data?
  public var width: Int
  public var height: Int
  public var duration: Double

  public init(kind: TransferKind, source: Source, name: String = "", mime: String = "", thumbnail: Data? = nil,
              width: Int = 0, height: Int = 0, duration: Double = 0) {
    self.kind = kind
    self.source = source
    self.name = name
    self.mime = mime
    self.thumbnail = thumbnail
    self.width = width
    self.height = height
    self.duration = duration
  }
}

@MainActor
@Observable
public final class UploadManager {
  public struct Options: Sendable {
    /// 一片多大。服务端入口经 Cloudflare Tunnel，单个请求体不能超过 100 MB。
    /// 前台 32 MB：断线时重传的少，片与片之间只差一个往返。
    public var chunkSize: Int64 = 32 << 20
    /// 后台 90 MB：App 被停住时每传完一片都要等系统唤醒一次，而且唤醒越频繁系统拖得越久，片越大越好。
    /// 不预先排下一片：服务端要求 offset 正好接上，两片会同时占着上行，前一片没完后一片只能白等或 409。
    public var backgroundChunkSize: Int64 = 90_000_000
    public var maxBytes: Int64 = 1 << 30
    public var backoff: Double = 1
    public var maxBackoff: Double = 30
    public var revealDelay: Double = 0.5
    public var progressInterval: Double = 0.2
    /// 重新打开 App 时，离点发送超过这么久的不自动接着传。
    public var autoResumeWindow: TimeInterval = 3600
    /// 这么久没有新进度就断开重连（弱网下连接假死）。
    public var stallTimeout: TimeInterval = 60
    public var now: @Sendable () -> Date = { Date() }
    public init() {}
  }

  /// 第一段正在进行的全部附件（系统进度界面用）。
  public struct Activity: Equatable, Sendable {
    public var count: Int
    public var sentBytes: Int64
    public var totalBytes: Int64
    /// 只有一个时是它的种类。
    public var kind: TransferKind

    public init(count: Int, sentBytes: Int64, totalBytes: Int64, kind: TransferKind) {
      self.count = count
      self.sentBytes = sentBytes
      self.totalBytes = totalBytes
      self.kind = kind
    }
  }

  /// 没传完停下来的一条（通知用）。
  public struct Stopped: Sendable {
    public let chatId: Int64
    public let kind: TransferKind
    public let reason: TransferFailure

    public init(chatId: Int64, kind: TransferKind, reason: TransferFailure) {
      self.chatId = chatId
      self.kind = kind
      self.reason = reason
    }
  }

  private var items: [Int64: TransferItem] = [:]
  private var chats: [Int64: [TransferItem]] = [:]

  /// 第一段的进度或任务数变了（0.2 秒最多一次）。
  @ObservationIgnored public var onActivityChange: (() -> Void)?
  /// 第一段停住了，不会自己接着传。
  @ObservationIgnored public var onStopped: (([Stopped]) -> Void)?
  /// 一条附件换段、发出、失败（旁白播报用），每次变化只回调一次。
  @ObservationIgnored public var onMilestone: ((TransferItem) -> Void)?

  @ObservationIgnored private let api: APIClient
  @ObservationIgnored private let store: LocalStore
  @ObservationIgnored private let sender: Sender
  @ObservationIgnored private let media: MediaCache?
  @ObservationIgnored private let directory: URL
  @ObservationIgnored private let transport: UploadTransport
  @ObservationIgnored private let network: any NetworkStatus
  @ObservationIgnored private let options: Options
  /// HEAD 查断点用的普通连接（后台 session 只能上传文件）。
  @ObservationIgnored private let probe: URLSession

  @ObservationIgnored private var records: [Int64: UploadTaskRecord] = [:]
  @ObservationIgnored private var running: [Int64: Task<Void, Never>] = [:]
  @ObservationIgnored private var placements: [Int64: Task<Void, Never>] = [:]
  @ObservationIgnored private var adoptions: [Int64: Task<Void, Never>] = [:]
  @ObservationIgnored private var resumed: [Int64: RunningUpload] = [:]
  /// 这一轮上传（从空闲到全部传完）里的附件：id → 大小。
  @ObservationIgnored private var round: [Int64: Int64] = [:]
  @ObservationIgnored private var observation: Task<Void, Never>?
  @ObservationIgnored private var starting = false
  @ObservationIgnored private var started = false
  @ObservationIgnored private var stopped = false
  @ObservationIgnored private var isBackground = false
  @ObservationIgnored private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
  /// 在等系统传完一片、或在等网络：这时 App 被停住也没关系。
  @ObservationIgnored private var parked: Set<Int64> = []
  @ObservationIgnored private var settleWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
  @ObservationIgnored private var lastProgressShown = Date.distantPast
  @ObservationIgnored private var lastProgressSaved = Date.distantPast
  @ObservationIgnored private var lastProgressMade = Date.distantPast
  @ObservationIgnored private var systemEventsDone: [@Sendable () -> Void] = []

  public init(api: APIClient, store: LocalStore, sender: Sender, media: MediaCache?, directory: URL,
              transport: UploadTransport, network: any NetworkStatus, options: Options = Options()) {
    self.api = api
    self.store = store
    self.sender = sender
    self.media = media
    self.directory = directory
    self.transport = transport
    self.network = network
    self.options = options
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = 20
    probe = URLSession(configuration: configuration)
    transport.setHandlers(
      progress: { [weak self] key, sent in Task { @MainActor in self?.progressed(key, sent) } },
      eventsFinished: { [weak self] in Task { @MainActor in await self?.systemEventsFinished() } }
    )
    load()
  }

  // MARK: 界面读的

  public func item(_ id: Int64) -> TransferItem? { items[id] }

  /// 这个会话在列表里显示什么；没有在传的、没有失败的时为 nil。
  public func summary(chatId: Int64) -> ChatTransferSummary? {
    guard let all = chats[chatId]?.filter(\.kind.isMedia), !all.isEmpty else { return nil }
    let first = all.filter { $0.stage.isSendingFromPhone && $0.showsFirstSegment }
    if let current = first.first(where: { if case .waiting = $0.stage { false } else { true } }) ?? first.first {
      if current.batchCount > 1 { return .many(count: current.batchCount, index: current.batchIndex + 1, current: current) }
      if first.count > 1 { return .many(count: first.count, index: 1, current: current) }
      return .one(current)
    }
    if let failed = all.last(where: { $0.stage.isFailed }) { return .one(failed) }
    return all.last { item in
      switch item.stage {
      case .queued, .relaying, .confirming: true
      default: false
      }
    }.map { .one($0) }
  }

  /// 还没传完的附件有几个（退出登录的确认用，包括停在「没传完」的）。
  public var unfinishedCount: Int { items.values.filter { $0.kind.isMedia && $0.stage.isFirstSegment }.count }

  /// 第一段正在进行的；都传完或都停了时为 nil。
  public var activity: Activity? {
    let active = round.keys.filter { records[$0]?.isUnfinished == true }
    guard !active.isEmpty else { return nil }
    let sent = round.reduce(Int64(0)) { sum, part in
      guard let item = items[part.key], records[part.key]?.isUnfinished == true else { return sum + part.value }
      return sum + min(part.value, item.sentBytes)
    }
    let kind = active.compactMap { records[$0]?.kind }.first ?? .file
    return Activity(count: round.count, sentBytes: sent, totalBytes: round.values.reduce(0, +), kind: kind)
  }

  /// 有没有在等网络（系统收回后台时间时据此判断是不是用户点的停止）。
  public var isWaitingForNetwork: Bool {
    items.values.contains { if case .paused = $0.stage { true } else { false } }
  }
  public var lastProgress: Date { lastProgressMade }
  /// 没有要接着做的事，或者剩下的都交给系统后台上传了。
  public var isSettled: Bool { started && running.keys.allSatisfy { parked.contains($0) } }
  public var hasWork: Bool { records.values.contains(where: \.isUnfinished) }

  // MARK: 启动与结束

  private func load() {
    for snapshot in (try? store.uploadSnapshots()) ?? [] { apply(snapshot, revealed: true) }
  }

  /// 接着上次的传。inBackground：系统为了后台上传把 App 拉起来的，不算「关掉后重新打开」，不看 1 小时。
  public func start(inBackground: Bool = false) async {
    guard !starting, !stopped else { return }
    starting = true
    isBackground = inBackground
    // 没有任务对应的目录（例如上次删到一半）。列目录和取任务表在同一步里做完，不会误删刚点发送的。
    let orphans = ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
      .filter { Int64($0.lastPathComponent).map { records[$0] == nil } ?? true }
    Task.detached(priority: .utility) { for url in orphans { try? FileManager.default.removeItem(at: url) } }

    let loaded = records.values.filter(\.isUnfinished).map(\.clientRandomId)
    let alive = await transport.running()
    guard !stopped else { return }
    for upload in alive {
      if let id = Self.id(ofKey: upload.key), records[id]?.isUnfinished == true { resumed[id] = upload } else { upload.task.cancel() }
    }
    // 用户从多任务里划掉 App 时系统会取消全部后台上传；还有在传的，说明 App 只是被系统回收了，也不看 1 小时。
    if !inBackground, resumed.isEmpty {
      let now = Int64(options.now().timeIntervalSince1970)
      for id in loaded where now - (records[id]?.armedAt ?? now) > Int64(options.autoResumeWindow) {
        // 其实服务端已经收下了（回包丢了，条目从同步到的）：不算没发。
        guard ((try? store.outboxEntry(clientRandomId: id))?.pts ?? 0) == 0 else { continue }
        fail(id, .expired, handsOverReply: false)
      }
    }
    for record in records.values where record.isUnfinished && record.kind.isMedia { round[record.clientRandomId] = record.size }
    network.start { [weak self] online in self?.networkChanged(online) }
    observation = Task { [weak self, store] in
      do {
        for try await snapshots in store.observeUploads() {
          guard !Task.isCancelled else { return }
          self?.reconcile(snapshots)
        }
      } catch {}
    }
    started = true
    schedule()
    settleIfPossible()
  }

  /// 前后台切换。
  public func setBackground(_ background: Bool) {
    guard background != isBackground else { return }
    isBackground = background
    if background {
      for (id, item) in items where records[id]?.stage == .uploading { try? store.saveUploadOffset(id, item.sentBytes) }
    }
    wakeAll()
  }

  /// 退出登录：停掉全部，清掉任务和文件。等系统放开后台 session 才返回，之后可以再登录。
  public func shutdown() async {
    stopped = true
    observation?.cancel()
    network.stop()
    for task in running.values { task.cancel() }
    let unfinished = records.values.filter { $0.stage != .submitted }.map(\.clientRandomId)
    let done = records.values.filter { $0.stage == .submitted }.map(\.clientRandomId)
    try? store.deleteUploads(unfinished, withOutbox: true)
    try? store.deleteUploads(done, withOutbox: false)
    records = [:]
    round = [:]
    items = [:]
    chats = [:]
    wakeAll()
    onActivityChange?()
    await transport.invalidate()
    probe.invalidateAndCancel()
    let directory = directory
    let placing = Array(placements.values)
    await Task.detached {
      for task in placing { await task.value }
      try? FileManager.default.removeItem(at: directory)
    }.value
    settleIfPossible()
  }

  // MARK: 系统后台上传的回调

  /// UIApplicationDelegate 的 handleEventsForBackgroundURLSession：接下来的事（下一片、SendMessage）安排好了再告诉系统。
  public func handleSystemEvents(_ completion: @escaping @Sendable () -> Void) { systemEventsDone.append(completion) }

  private func systemEventsFinished() async {
    // 刚传完的那一片的结果和这个回调一起到：先让等它的任务接着跑。
    try? await Task.sleep(for: .milliseconds(300))
    await waitUntilSettled(timeout: 20)
    let done = systemEventsDone
    systemEventsDone = []
    for completion in done { completion() }
  }

  /// 等到能放心被停住（最多 timeout 秒）。
  public func waitUntilSettled(timeout: Double) async {
    guard !isSettled, !stopped else { return }
    let token = UUID()
    let timer = Task { [weak self] in
      try? await Task.sleep(for: .seconds(timeout))
      self?.settleWaiters.removeValue(forKey: token)?.resume()
    }
    await withCheckedContinuation { settleWaiters[token] = $0 }
    timer.cancel()
  }

  private func settleIfPossible() {
    guard isSettled || stopped else { return }
    let waiting = settleWaiters
    settleWaiters = [:]
    for continuation in waiting.values { continuation.resume() }
  }

  // MARK: 发送、取消、重试

  /// 点发送：全部项目马上进库、显示出来，返回各自的 clientRandomId。文件在后台移进上传目录。
  /// 引用回复：第一张图片带；视频、文件不带；没有图片时由最后的文字带。
  @discardableResult
  public func enqueue(_ drafts: [UploadDraft], chatId: Int64, replyTo: Int64? = nil) throws -> [Int64] {
    guard !stopped, !drafts.isEmpty else { return [] }
    let batch = UUID().uuidString
    let mediaCount = drafts.filter(\.kind.isMedia).count
    let now = Int64(options.now().timeIntervalSince1970)
    var reply = replyTo ?? 0
    var mediaIndex = 0
    var new: [UploadTaskRecord] = []
    for draft in drafts {
      let id = Sender.newClientRandomId()
      var request = Qqbridge_V1_SendMessageRequest()
      request.chatID = chatId
      request.clientRandomID = id
      if Self.takesReply(draft.kind) {
        request.replyToSeq = reply
        reply = 0
      }
      var size: Int64 = 0
      var path: String?
      switch draft.source {
      case .data(let data):
        size = Int64(data.count)
        path = "\(id)/source" + Self.fileExtension(draft.name)
      case .file(let url):
        size = Self.fileSize(url)
        path = "\(id)/source" + Self.fileExtension(url.lastPathComponent)
      case .stored, .text: break
      }
      request.segments = Self.segments(draft, sha256: "")
      var record = UploadTaskRecord(
        clientRandomId: id, chatId: chatId, batchId: batch, batchIndex: draft.kind.isMedia ? mediaIndex : 0, batchCount: mediaCount,
        kind: draft.kind, name: draft.name, mime: draft.mime, size: size, sha256: "", width: draft.width, height: draft.height,
        duration: draft.duration, request: request, createdAt: now)
      record.filePath = path
      if path != nil, draft.thumbnail != nil { record.thumbPath = "\(id)/thumb.jpg" }
      if draft.kind.isMedia { mediaIndex += 1 }
      new.append(record)
    }
    let saved = try store.insertUploads(new)
    for (record, draft) in zip(saved, drafts) {
      let id = record.clientRandomId
      apply(UploadSnapshot(task: record, entry: record.outboxEntry(.pending), messageArrived: false), revealed: false)
      if record.kind.isMedia { round[id] = record.size }
      guard let path = record.filePath else { continue }
      let root = directory
      placements[id] = Task.detached(priority: .userInitiated) { [weak self] in
        Self.place(draft, path: path, thumbPath: record.thumbPath, root: root)
        await self?.placed(id)
      }
    }
    if mediaCount > 0 {
      let ids = saved.map(\.clientRandomId)
      Task { [weak self, options] in
        try? await Task.sleep(for: .seconds(options.revealDelay))
        for id in ids { self?.items[id]?.showsFirstSegment = true }
      }
    }
    schedule()
    onActivityChange?()
    return saved.map(\.clientRandomId)
  }

  /// 取消第一段 / 删除失败的。已经开始提交 SendMessage 的取消不了，返回 false。
  @discardableResult
  public func remove(_ id: Int64) -> Bool {
    guard let record = records[id] else { return false }
    switch record.stage {
    case .submitting: return false
    case .submitted:
      guard case .failed = items[id]?.stage else { return false }
    case .waiting, .uploading, .failed: break
    }
    try? store.deleteUploads([id], withOutbox: true)
    if record.isUnfinished { handOverReply(of: record) }
    forget(id)
    schedule()
    onActivityChange?()
    return true
  }

  /// 第一段失败：从断点接着传；第二段失败：只重发 SendMessage，不重新上传。
  public func retry(_ id: Int64) {
    guard var record = records[id], let item = items[id], case .failed(let segment, let reason, _) = item.stage, !reason.isPermanent else { return }
    if segment == .second {
      guard let entry = try? store.outboxEntry(clientRandomId: id) else { return }
      Task { [sender] in _ = try? await sender.resend(entry) }
      return
    }
    record.stage = .waiting
    record.error = nil
    record.armedAt = Int64(options.now().timeIntervalSince1970)
    guard (try? store.updateUpload(record, entry: record.outboxEntry(.pending))) == true else { return }
    records[id] = record
    item.stage = .waiting
    item.showsFirstSegment = true
    if record.kind.isMedia { round[id] = record.size }
    schedule()
    onActivityChange?()
  }

  /// 用户在系统的进度界面点了停止：第一段全部停下。
  public func stopAll() {
    let ids = records.values.filter { $0.stage == .waiting || $0.stage == .uploading }.sorted { $0.ordinal < $1.ordinal }.map(\.clientRandomId)
    var stopped: [Stopped] = []
    for id in ids {
      guard let record = records[id] else { continue }
      if record.kind.isMedia { stopped.append(Stopped(chatId: record.chatId, kind: record.kind, reason: .stopped)) }
      fail(id, .stopped, handsOverReply: false, reports: false)
    }
    if !stopped.isEmpty { onStopped?(stopped) }
  }

  /// 服务端往 QQ 传的进度（SyncEvent.outboxProgress）。
  public func relayProgress(_ update: Qqbridge_V1_OutboxProgressUpdate) {
    guard let item = items[update.clientRandomID] else { return }
    switch item.stage {
    case .queued, .relaying, .confirming: break
    default: return
    }
    let total = update.total > 0 ? Double(update.total) : Double(item.size)
    guard total > 0 else { return }
    let fraction = min(1, Double(update.sent) / total)
    let bytes = Int64(fraction * Double(item.size))
    // 只进不退；服务端从头重试时条目会先回到 pending，在 show(entry:) 里归零。
    guard bytes > (item.relayedBytes ?? -1) else { return }
    item.relayedBytes = bytes
    item.relayChangedAt = options.now()
    item.stage = fraction >= 1 ? .confirming : .relaying(fraction)
  }

  // MARK: 内存与库对上

  private func apply(_ snapshot: UploadSnapshot, revealed: Bool) {
    let record = snapshot.task
    records[record.clientRandomId] = record
    let item: TransferItem
    if let existing = items[record.clientRandomId] { item = existing } else {
      item = TransferItem(record, directory: directory, stage: .waiting, revealed: revealed)
      item.onMilestone = { [weak self] in self?.onMilestone?($0) }
      items[record.clientRandomId] = item
      chats[record.chatId, default: []].append(item)
    }
    show(item, snapshot)
  }

  private func show(_ item: TransferItem, _ snapshot: UploadSnapshot) {
    let record = snapshot.task
    // 服务端有了这一条（可能比回包先从同步到）：以它为准。
    if record.stage == .submitted || (snapshot.entry?.pts ?? 0) > 0 {
      show(item, entry: snapshot.entry)
      return
    }
    switch record.stage {
    case .failed: item.stage = .failed(segment: .first, reason: TransferFailure(code: record.error ?? ""), progress: item.fraction)
    case .submitting: item.stage = .queued
    // 正在做的那条的细节（准备、进度、暂停）由执行它的任务更新。
    case .waiting, .uploading: if running[item.id] == nil { item.stage = .waiting }
    case .submitted: break
    }
  }

  private func show(_ item: TransferItem, entry: Qqbridge_V1_OutboxEntry?) {
    item.sentBytes = item.size
    func setStage(_ stage: TransferStage) { if item.stage != stage { item.stage = stage } }
    switch entry?.state {
    case .sending:
      switch item.stage {
      case .relaying, .confirming: break
      default:
        item.relayChangedAt = options.now()
        setStage(.relaying(nil))
      }
    case .sent: setStage(.sent)
    case .failed:
      let progress = item.size > 0 ? Double(item.relayedBytes ?? 0) / Double(item.size) : 0
      setStage(.failed(segment: .second, reason: .rejected(entry?.error ?? ""), progress: progress))
      item.relayedBytes = nil
    default:
      // 等待中，或重新同步期间条目暂时不在。
      item.relayedBytes = nil
      item.relayChangedAt = nil
      setStage(.queued)
    }
  }

  private func reconcile(_ snapshots: [UploadSnapshot]) {
    guard !stopped else { return }
    let now = Int64(options.now().timeIntervalSince1970)
    let present = Set(snapshots.map(\.task.clientRandomId))
    var finished: [Int64] = []
    for snapshot in snapshots {
      let id = snapshot.task.clientRandomId
      guard var record = records[id] else { continue }  // 刚在本机删掉，库里的旧快照
      let entry = snapshot.entry
      if (entry?.pts ?? 0) > 0, record.stage != .submitted {
        // 同步比 SendMessage 的回包先到：已经是第二段了。
        record.stage = .submitted
        records[id] = record
        _ = try? store.updateUpload(record)
        running[id]?.cancel()
      }
      guard record.stage == .submitted, let item = items[id] else { continue }
      show(item, entry: entry)
      if entry?.state == .sent {
        removeSource(record)
        // 真消息到了就不再需要首帧；一小时还没到的（这个会话没加载过）也收掉。
        if snapshot.messageArrived || now - record.createdAt > 3600 { finished.append(id) }
      } else if entry == nil, now - record.createdAt > 24 * 3600 {
        finished.append(id)
      }
    }
    // 会话被删等：库里没了的，停下并清掉。
    for id in records.keys where !present.contains(id) && (try? store.hasUpload(id)) == false { forget(id) }
    if !finished.isEmpty {
      try? store.deleteUploads(finished, withOutbox: false)
      for id in finished { forget(id) }
    }
    schedule()
  }

  /// 从内存里去掉，停掉在传的，删文件。
  private func forget(_ id: Int64) {
    running[id]?.cancel()
    if let record = records.removeValue(forKey: id), let item = items.removeValue(forKey: id) {
      chats[record.chatId]?.removeAll { $0 === item }
      if chats[record.chatId]?.isEmpty == true { chats[record.chatId] = nil }
    }
    round[id] = nil
    finishRoundIfIdle()
    let folder = directory.appendingPathComponent(String(id))
    let pending = [placements[id], adoptions[id]].compactMap { $0 }
    Task.detached(priority: .utility) {
      for task in pending { await task.value }
      try? FileManager.default.removeItem(at: folder)
    }
  }

  private func removeSource(_ record: UploadTaskRecord) {
    guard let path = record.filePath else { return }
    // 图片的气泡直接显示原文件，要留到真消息来；视频、文件大，发出就删（媒体缓存里有一份）。
    guard record.kind != .image else { return }
    let file = directory.appendingPathComponent(path)
    let adoption = adoptions[record.clientRandomId]
    Task.detached(priority: .utility) {
      await adoption?.value
      try? FileManager.default.removeItem(at: file)
    }
  }

  // MARK: 调度

  private func schedule() {
    guard started, !stopped else { return }
    let order = records.values.filter(\.isUnfinished).sorted { $0.ordinal < $1.ordinal }
    let uploading = running.keys.contains { records[$0]?.kind.isMedia ?? true }
    var nextUpload = uploading ? nil : order.first { $0.kind.isMedia }?.clientRandomId
    for record in order where running[record.clientRandomId] == nil {
      // 同一次发送里前面的还没完：等着，保证附件在前、文字在后。
      let blocked = order.contains { $0.batchId == record.batchId && $0.ordinal < record.ordinal }
      guard !blocked else { continue }
      if record.kind.isMedia {
        guard nextUpload == record.clientRandomId else { continue }
        nextUpload = nil
      }
      let id = record.clientRandomId
      running[id] = Task { [weak self] in
        await self?.execute(id)
        guard let self else { return }
        running[id] = nil
        finishRoundIfIdle()
        schedule()
        settleIfPossible()
        onActivityChange?()
      }
    }
  }

  private func finishRoundIfIdle() {
    if !round.keys.contains(where: { records[$0]?.isUnfinished == true }) { round = [:] }
  }

  private enum Stop: Error {
    case failed(TransferFailure)
    /// 服务端明确拒绝了消息：按第二段失败显示。
    case refused(String)
  }

  private func execute(_ id: Int64) async {
    do {
      guard let record = records[id] else { return }
      if record.kind.isMedia, record.stage != .submitting { try await upload(id) }
      try await submit(id)
    } catch is CancellationError {
      // 取消、停止、退出登录：发起的一方已经收尾。
    } catch Stop.failed(let reason) {
      guard !Task.isCancelled else { return }
      fail(id, reason, handsOverReply: true)
    } catch Stop.refused(let message) {
      guard let record = records[id] else { return }
      try? store.finishUploadSubmit(record, entry: record.outboxEntry(.failed, error: message))
      records[id]?.stage = .submitted
      if let item = items[id] { show(item, entry: record.outboxEntry(.failed, error: message)) }
      handOverReply(of: record)
    } catch {
      guard !Task.isCancelled else { return }
      fail(id, .rejected("\(error)"), handsOverReply: true)
    }
  }

  private func fail(_ id: Int64, _ reason: TransferFailure, handsOverReply: Bool, reports: Bool = true) {
    guard var record = records[id], let item = items[id] else { return }
    running[id]?.cancel()
    record.stage = .failed
    record.error = reason.code
    record.offset = item.sentBytes
    records[id] = record
    _ = try? store.updateUpload(record, entry: record.outboxEntry(.failed, error: reason.message))
    item.stage = .failed(segment: .first, reason: reason, progress: item.fraction)
    item.showsFirstSegment = true
    if handsOverReply { handOverReply(of: record) }
    finishRoundIfIdle()
    onActivityChange?()
    if reports, record.kind.isMedia, reason != .expired { onStopped?([Stopped(chatId: record.chatId, kind: record.kind, reason: reason)]) }
  }

  /// 带引用的那条没发出去：引用交给同一次发送里下一个能带的（和以前一样，用掉才算）。
  private func handOverReply(of record: UploadTaskRecord) {
    let reply = record.request.replyToSeq
    guard reply > 0, Self.takesReply(record.kind) else { return }
    guard var next = records.values
      .filter({ $0.batchId == record.batchId && $0.ordinal > record.ordinal && $0.stage == .waiting && Self.takesReply($0.kind) && $0.request.replyToSeq == 0 })
      .min(by: { $0.ordinal < $1.ordinal }) else { return }
    next.request.replyToSeq = reply
    guard (try? store.updateUpload(next, entry: next.outboxEntry(.pending))) == true else { return }
    records[next.clientRandomId] = next
  }

  // MARK: 第一段

  private func upload(_ id: Int64) async throws {
    guard let item = items[id] else { throw CancellationError() }
    if let placement = placements[id] {
      item.stage = .preparing
      await placement.value
      try Task.checkCancellation()
    }
    guard var record = records[id] else { throw CancellationError() }
    guard let path = record.filePath else { throw Stop.failed(.missingFile) }
    let file = directory.appendingPathComponent(path)
    guard FileManager.default.fileExists(atPath: file.path) else { throw Stop.failed(.missingFile) }
    if record.size > options.maxBytes { throw Stop.failed(.tooLarge) }
    if record.size == 0 { throw Stop.failed(.rejected("文件是空的，发不了")) }
    if record.sha256.isEmpty {
      item.stage = .preparing
      let sha = try await Task.detached(priority: .userInitiated) { try MediaCache.sha256(of: file) }.value
      try Task.checkCancellation()
      guard let latest = records[id] else { throw CancellationError() }
      record = latest
      record.sha256 = sha
      record.request.segments = Self.segments(record.request.segments, sha256: sha)
    }
    record.stage = .uploading
    try save(record, entry: record.outboxEntry(.pending))
    item.stage = .uploading(item.fraction)

    let size = record.size
    var url = record.uploadURL.flatMap { URL(string: $0) }
    /// 服务端确认过的断点；nil = 要重新问。
    var offset: Int64?
    /// 服务端确认过的最后一个断点：后台断网时没法问，先拿它交给系统，对不上会回 409。
    var known = record.offset
    var failures = 0
    var mismatches = 0
    var refusals = 0

    /// 记下断点；进度可能比估计的少一点。
    func confirm(_ value: Int64) {
      offset = value
      known = value
      guard records[id] != nil else { return }
      records[id]?.offset = value
      try? store.saveUploadOffset(id, value)
      item.sentBytes = value
      item.stage = .uploading(item.fraction)
      onActivityChange?()
    }

    if let alive = resumed.removeValue(forKey: id) {
      // 系统还在传上次交给它的那一片：等它，不重来。
      let base = Self.base(ofKey: alive.key)
      item.sentBytes = base
      let outcome = await park(id) { await transport.outcome(of: alive.task) }
      try Task.checkCancellation()
      if case .response(let status, let value?) = outcome, (200..<300).contains(status) { confirm(value) }
    } else {
      // App 重新打开：服务端的断点可能已经清理、也可能别的设备传完了，重新准备一次最稳。
      url = nil
    }

    while true {
      try Task.checkCancellation()
      if offset == nil {
        do {
          if let current = url {
            switch try await head(current) {
            case .offset(let value): confirm(value)
            case .gone: url = nil
            }
          }
          if url == nil {
            guard let prepared = try await prepare(record) else { break }  // 秒传，或上次其实传完了
            url = prepared.url
            records[id]?.uploadURL = prepared.url.absoluteString
            if let latest = records[id] { try save(latest) }
            confirm(prepared.offset)
          }
        } catch let error where Self.isConnectivity(error) {
          try Task.checkCancellation()
          // 在后台又没网：先按记着的断点交给系统，有网了它自己会传。
          if isBackground, url != nil { offset = known } else {
            failures += 1
            try await pause(id, failures: failures)
            continue
          }
        }
      }
      guard let target = url, let start = offset else { continue }

      let outcome = try await send(id, file: file, size: size, from: start, to: target)
      try Task.checkCancellation()
      switch outcome {
      case .response(let status, let value) where (200..<300).contains(status):
        failures = 0
        refusals = 0
        confirm(min(size, value ?? size))
        // 收齐时服务端校验完才回包，这一条就算传完了。
        if item.sentBytes >= size { item.sentBytes = size; adopt(id, file: file, sha256: record.sha256); return }
      case .response(409, _):
        offset = nil
      case .response(404, _):
        offset = nil
        url = nil
      case .response(460, _):
        // 服务端丢掉了这次上传；内容在路上坏了，从头再来，反复坏就是别的问题。
        mismatches += 1
        if mismatches >= 3 { throw Stop.failed(.checksum) }
        offset = nil
        url = nil
      case .response(413, _): throw Stop.failed(.tooLarge)
      case .response(401, _): throw Stop.failed(.unauthorized)
      case .response(let status, _) where (400..<500).contains(status) && status != 408 && status != 429:
        // 400 是服务端没收全；别的 4xx 连着来就不是网络问题了。
        refusals += 1
        if refusals >= 8 { throw Stop.failed(.rejected("服务端拒收（\(status)）")) }
        offset = nil
        failures += 1
        try await pause(id, failures: failures)
      case .response, .interrupted:
        offset = nil
        failures += 1
        try await pause(id, failures: failures)
      }
    }
    item.sentBytes = size
    try? store.saveUploadOffset(id, size)
    adopt(id, file: file, sha256: record.sha256)
  }

  /// 传一片。从头传、又不超过一片的直接用源文件，不另切。
  private func send(_ id: Int64, file: URL, size: Int64, from start: Int64, to url: URL) async throws -> UploadOutcome {
    let length = min(size - start, isBackground ? options.backgroundChunkSize : options.chunkSize)
    var body = file
    if start > 0 || length < size {
      let chunk = directory.appendingPathComponent("\(id)/chunk")
      do {
        try await Task.detached(priority: .userInitiated) { try Self.slice(file, from: start, length: length, to: chunk) }.value
      } catch {
        if !FileManager.default.fileExists(atPath: file.path) { throw Stop.failed(.missingFile) }
        throw Stop.failed(.rejected("手机空间不足，没法准备上传"))
      }
      body = chunk
    }
    try Task.checkCancellation()
    var request = URLRequest(url: url)
    request.httpMethod = "PATCH"
    request.setValue("Bearer \(api.token)", forHTTPHeaderField: "authorization")
    request.setValue("1.0.0", forHTTPHeaderField: "tus-resumable")
    request.setValue("application/offset+octet-stream", forHTTPHeaderField: "content-type")
    request.setValue(String(start), forHTTPHeaderField: "upload-offset")
    let key = "\(id):\(start)"
    lastProgressMade = options.now()
    let watchdog = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(5))
        guard let self, !Task.isCancelled else { return }
        // 全部发出去后服务端还要校验、生成封面，多等一会儿；在后台由系统管重试。
        let sent = items[id]?.sentBytes ?? 0
        let limit = sent >= start + length ? max(180, options.stallTimeout) : options.stallTimeout
        if !isBackground, options.now().timeIntervalSince(lastProgressMade) > limit { await transport.cancel(key: key) }
      }
    }
    defer { watchdog.cancel() }
    return await park(id) { await transport.upload(request, file: body, key: key) }
  }

  private func progressed(_ key: String, _ sent: Int64) {
    guard let id = Self.id(ofKey: key), let item = items[id], let record = records[id], record.stage == .uploading else { return }
    let bytes = min(item.size, Self.base(ofKey: key) + sent)
    let now = options.now()
    lastProgressMade = now
    guard now.timeIntervalSince(lastProgressShown) >= options.progressInterval || bytes == item.size else { return }
    lastProgressShown = now
    // 每 5 秒记一次大概的位置：App 被关掉后重开，先从这里显示，不闪回 0（真正的断点以服务端为准）。
    if now.timeIntervalSince(lastProgressSaved) > 5 {
      lastProgressSaved = now
      try? store.saveUploadOffset(id, bytes)
    }
    item.sentBytes = bytes
    item.stage = .uploading(item.fraction)
    onActivityChange?()
  }

  private enum HeadResult {
    case offset(Int64)
    case gone
  }

  private func head(_ url: URL) async throws -> HeadResult {
    var request = URLRequest(url: url)
    request.httpMethod = "HEAD"
    request.cachePolicy = .reloadIgnoringLocalCacheData
    request.setValue("Bearer \(api.token)", forHTTPHeaderField: "authorization")
    request.setValue("1.0.0", forHTTPHeaderField: "tus-resumable")
    let (_, response) = try await probe.data(for: request)
    guard let http = response as? HTTPURLResponse else { throw UploadError.badResponse }
    switch http.statusCode {
    case 200..<300:
      guard let offset = http.value(forHTTPHeaderField: "upload-offset").flatMap({ Int64($0) }) else { throw UploadError.badResponse }
      return .offset(offset)
    case 404: return .gone
    case 401: throw Stop.failed(.unauthorized)
    default: throw UploadError.server(http.statusCode)
    }
  }

  /// nil = 服务端已经有这份内容。
  private func prepare(_ record: UploadTaskRecord) async throws -> (url: URL, offset: Int64)? {
    var request = Qqbridge_V1_PrepareUploadRequest()
    request.sha256 = record.sha256
    request.size = UInt64(record.size)
    request.mime = record.mime
    request.name = record.name
    do {
      let prepared = try await api.media.prepareUpload(request: request, headers: api.headers).get()
      if prepared.exists { return nil }
      guard let url = URL(string: prepared.uploadURL, relativeTo: api.config.baseURL)?.absoluteURL else { throw UploadError.badResponse }
      return (url, Int64(prepared.offset))
    } catch let error as APIError {
      switch error.code {
      case .unauthenticated: throw Stop.failed(.unauthorized)
      // 服务端用它表示超过大小上限（services.ts prepareUpload）。
      case .resourceExhausted: throw Stop.failed(.tooLarge)
      case .invalidArgument, .permissionDenied: throw Stop.failed(.rejected(error.message))
      default: throw error
      }
    }
  }

  /// 断网、服务端不在：停在原处，有网了或过一会儿再试。
  private func pause(_ id: Int64, failures: Int) async throws {
    if let item = items[id] {
      item.stage = .paused(item.fraction)
      onActivityChange?()
    }
    try await waitToRetry(id, failures: failures)
    if let item = items[id], records[id]?.isUnfinished == true, case .paused = item.stage, network.isOnline {
      item.stage = .uploading(item.fraction)
    }
  }

  private func waitToRetry(_ id: Int64, failures: Int) async throws {
    let delay = min(options.maxBackoff, options.backoff * pow(2, Double(min(failures, 10) - 1)))
    let token = UUID()
    // 没网时只等网络恢复（或切到后台、回到前台）；有网时退避。
    let timer = network.isOnline || isBackground ? Task { [weak self] in
      try? await Task.sleep(for: .seconds(delay))
      self?.waiters.removeValue(forKey: token)?.resume()
    } : nil
    defer { timer?.cancel() }
    await park(id) {
      await withTaskCancellationHandler {
        await withCheckedContinuation { continuation in
          if Task.isCancelled { continuation.resume() } else { waiters[token] = continuation }
        }
      } onCancel: {
        Task { @MainActor [weak self] in self?.waiters.removeValue(forKey: token)?.resume() }
      }
    }
    try Task.checkCancellation()
  }

  private func wakeAll() {
    let waiting = waiters
    waiters = [:]
    for continuation in waiting.values { continuation.resume() }
  }

  private func networkChanged(_ online: Bool) {
    if online { wakeAll(); return }
    // 在前台断网：马上断开，恢复后按服务端收到的接着传；留给系统重试的话它会从这一片的开头重来，再撞上 409。
    // 在后台不能断：App 可能随时被停住，只有系统手里的任务会在有网后自己继续。
    for (id, record) in records where record.stage == .uploading {
      if let item = items[id] { item.stage = .paused(item.fraction) }
      guard !isBackground else { continue }
      Task { [transport] in
        for upload in await transport.running() where Self.id(ofKey: upload.key) == id { upload.task.cancel() }
      }
    }
    onActivityChange?()
  }

  private func park<T: Sendable>(_ id: Int64, _ work: () async -> T) async -> T {
    parked.insert(id)
    settleIfPossible()
    let value = await work()
    parked.remove(id)
    return value
  }

  /// 放一份进媒体缓存：气泡里能直接播放、打开，发出后的消息也不用再下一遍。APFS 上是克隆，不占双倍空间。
  private func adopt(_ id: Int64, file: URL, sha256: String) {
    guard let media, let record = records[id] else { return }
    let chatId = record.chatId
    adoptions[id] = Task { try? await media.adopt(fileAt: file, sha256: sha256, chatId: chatId) }
  }

  // MARK: 交给服务端

  private func submit(_ id: Int64) async throws {
    try Task.checkCancellation()
    guard var record = records[id] else { throw CancellationError() }
    // 从这里起取消不了：请求可能已经到了服务端。先落库再发，App 这时被关掉，重开后用同一个 ID 重交。
    record.stage = .submitting
    try save(record)
    finishRoundIfIdle()
    items[id]?.sentBytes = items[id]?.size ?? 0
    items[id]?.stage = .queued
    onActivityChange?()
    var failures = 0
    while true {
      do {
        let entry = try await api.sendMessage(record.request)
        try store.finishUploadSubmit(record, entry: entry)
        records[id]?.stage = .submitted
        if let item = items[id] { show(item, entry: try store.outboxEntry(clientRandomId: id) ?? entry) }
        return
      } catch let error as APIError {
        try Task.checkCancellation()
        switch error.code {
        case .unauthenticated: throw Stop.failed(.unauthorized)
        case .invalidArgument, .notFound, .failedPrecondition, .permissionDenied, .outOfRange, .unimplemented, .alreadyExists, .resourceExhausted:
          throw Stop.refused(error.message)
        case .internalError where failures >= 8: throw Stop.refused(error.message)
        default: break
        }
      }
      // 回包丢了不等于没收到：一直用同一个 ID 重交，服务端据此去重。
      failures += 1
      try await waitToRetry(id, failures: failures)
    }
  }

  private func save(_ record: UploadTaskRecord, entry: Qqbridge_V1_OutboxEntry? = nil) throws {
    guard try store.updateUpload(record, entry: entry) else { throw CancellationError() }
    records[record.clientRandomId] = record
  }

  private func placed(_ id: Int64) { placements[id] = nil }

  // MARK: 小工具

  private static func takesReply(_ kind: TransferKind) -> Bool { kind != .file && kind != .video }
  private nonisolated static func id(ofKey key: String) -> Int64? { key.split(separator: ":").first.flatMap { Int64($0) } }
  private nonisolated static func base(ofKey key: String) -> Int64 { key.split(separator: ":").last.flatMap { Int64($0) } ?? 0 }

  private static func isConnectivity(_ error: any Error) -> Bool {
    if error is Stop || error is CancellationError { return false }
    return true
  }

  private static func fileSize(_ url: URL) -> Int64 {
    ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? 0
  }

  private static func fileExtension(_ name: String) -> String {
    let ext = (name as NSString).pathExtension.filter { $0.isLetter || $0.isNumber }
    return ext.isEmpty ? "" : "." + ext
  }

  private static func segments(_ draft: UploadDraft, sha256: String) -> [Qqbridge_V1_OutgoingSegment] {
    var segment = Qqbridge_V1_OutgoingSegment()
    switch draft.source {
    case .text(let segments): return segments
    case .stored(let sha, let sticker):
      segment.image.sha256 = sha
      if sticker {
        segment.image.sticker = true
        segment.image.summary = "[动画表情]"
      }
    case .data, .file:
      switch draft.kind {
      case .video: segment.video.sha256 = sha256
      case .file:
        segment.file.sha256 = sha256
        segment.file.name = draft.name
      default: segment.image.sha256 = sha256
      }
    }
    return [segment]
  }

  private static func segments(_ old: [Qqbridge_V1_OutgoingSegment], sha256: String) -> [Qqbridge_V1_OutgoingSegment] {
    old.map { segment in
      var segment = segment
      switch segment.kind {
      case .image: segment.image.sha256 = sha256
      case .video: segment.video.sha256 = sha256
      case .file: segment.file.sha256 = sha256
      default: break
      }
      return segment
    }
  }

  private nonisolated static func place(_ draft: UploadDraft, path: String, thumbPath: String?, root: URL) {
    let fm = FileManager.default
    let file = root.appendingPathComponent(path)
    do {
      try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      var excluded = root
      var values = URLResourceValues()
      values.isExcludedFromBackup = true
      try? excluded.setResourceValues(values)
      if let thumbPath, let thumbnail = draft.thumbnail { try? thumbnail.write(to: root.appendingPathComponent(thumbPath), options: .atomic) }
      switch draft.source {
      case .data(let data): try data.write(to: file, options: .atomic)
      case .file(let url): try fm.moveItem(at: url, to: file)
      case .stored, .text: return
      }
      unprotect(file)
    } catch {
      // 文件没放进来：执行到这一条时按「原文件找不到了」处理。
    }
  }

  /// 移动过来的文件带着原来的保护级别，可能锁屏后就读不了；后台上传要求解锁过一次之后一直能读。
  private nonisolated static func unprotect(_ file: URL) {
    #if os(iOS)
      try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: file.path)
    #endif
  }

  private nonisolated static func slice(_ file: URL, from start: Int64, length: Int64, to chunk: URL) throws {
    let input = try FileHandle(forReadingFrom: file)
    defer { try? input.close() }
    try input.seek(toOffset: UInt64(start))
    try? FileManager.default.removeItem(at: chunk)
    FileManager.default.createFile(atPath: chunk.path, contents: nil)
    unprotect(chunk)
    let output = try FileHandle(forWritingTo: chunk)
    defer { try? output.close() }
    var left = length
    while left > 0 {
      let done = try autoreleasepool { () -> Int in
        guard let data = try input.read(upToCount: Int(min(left, 4 << 20))), !data.isEmpty else { return 0 }
        try output.write(contentsOf: data)
        return data.count
      }
      if done == 0 { throw CocoaError(.fileReadUnknown) }
      left -= Int64(done)
    }
  }
}

extension LocalStore {
  func hasUpload(_ id: Int64) throws -> Bool {
    try db.read { db in try Bool.fetchOne(db, sql: "select exists(select 1 from uploadTask where clientRandomId = ?)", arguments: [id]) ?? false }
  }
}
