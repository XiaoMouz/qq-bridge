import Foundation
import GRDB
import QQBridgeProto
import Testing

@testable import QQBridgeKit

@MainActor
private final class FakeNetwork: NetworkStatus {
  var isOnline = true { didSet { if oldValue != isOnline { onChange?(isOnline) } } }
  private var onChange: ((Bool) -> Void)?
  func start(_ onChange: @escaping @MainActor (Bool) -> Void) { self.onChange = onChange }
  func stop() { onChange = nil }
}

/// 一部手机：磁盘上的库和上传目录。relaunch() = App 被关掉再打开。
@MainActor
private final class Phone {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent("upload-test-\(UUID().uuidString)")
  let server: FakeUploadServer
  var options = UploadManager.Options()
  var network = FakeNetwork()
  private(set) var store: LocalStore
  private(set) var uploads: UploadManager
  private var transport: UploadTransport
  var stopped: [UploadManager.Stopped] = []

  var uploadsDirectory: URL { root.appendingPathComponent("uploads") }

  init(_ server: FakeUploadServer, chunk: Int64 = 1 << 20, start: Bool = true) async throws {
    self.server = server
    options.chunkSize = chunk
    options.backgroundChunkSize = chunk
    options.backoff = 0.02
    options.maxBackoff = 0.05
    options.revealDelay = 0
    options.progressInterval = 0
    store = try LocalStore.open(at: root.appendingPathComponent("db.sqlite"))
    (uploads, transport) = Self.make(server, store, root, network, options)
    uploads.onStopped = { [weak self] in self?.stopped += $0 }
    if start { await uploads.start() }
  }

  deinit { try? FileManager.default.removeItem(at: root) }

  private static func make(_ server: FakeUploadServer, _ store: LocalStore, _ root: URL, _ network: FakeNetwork,
                           _ options: UploadManager.Options) -> (UploadManager, UploadTransport) {
    let api = APIClient(config: ServerConfig(baseURL: server.baseURL), token: "测试", session: .ephemeral)
    let transport = UploadTransport(configuration: .ephemeral)
    let manager = UploadManager(api: api, store: store, sender: Sender(api: api, store: store), media: nil,
                                directory: root.appendingPathComponent("uploads"), transport: transport, network: network, options: options)
    return (manager, transport)
  }

  /// 旧的管理器直接丢掉：连接断开，不做任何收尾（真机上进程没了也是这样）。
  func relaunch(after seconds: TimeInterval = 0, inBackground: Bool = false) async throws {
    await transport.invalidate()
    options.now = { Date().addingTimeInterval(seconds) }
    network = FakeNetwork()
    store = try LocalStore.open(at: root.appendingPathComponent("db.sqlite"))
    try store.recoverInterruptedOutbox()
    (uploads, transport) = Self.make(server, store, root, network, options)
    uploads.onStopped = { [weak self] in self?.stopped += $0 }
    await uploads.start(inBackground: inBackground)
  }

  func file(_ data: Data, _ name: String = "a.bin") throws -> URL {
    let folder = root.appendingPathComponent("picked-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appendingPathComponent(name)
    try data.write(to: url)
    return url
  }

  func send(_ data: Data, kind: TransferKind = .video) throws -> Int64 {
    let source: UploadDraft.Source = kind == .image ? .data(data) : .file(try file(data))
    return try uploads.enqueue([UploadDraft(kind: kind, source: source, name: "a.bin", mime: "video/mp4")], chatId: 1)[0]
  }

  func stage(_ id: Int64) -> TransferStage? { uploads.item(id)?.stage }

  /// 传完、并且 SendMessage 的回包也到了。
  func delivered(_ id: Int64) -> Bool {
    stage(id) == .queued && ((try? store.outboxEntry(clientRandomId: id))?.pts ?? 0) > 0
  }

  /// 服务端经同步推来的条目。
  func sync(_ id: Int64, _ state: Qqbridge_V1_OutboxState, pts: Int64, seq: Int64 = 0, error: String = "") throws {
    var entry = try #require(try store.outboxEntry(clientRandomId: id))
    entry.state = state
    entry.pts = pts
    entry.seq = seq
    entry.error = error
    try store.apply(outbox: entry, pts: pts)
  }

  func relay(_ id: Int64, _ sent: UInt64, of total: UInt64) {
    var update = Qqbridge_V1_OutboxProgressUpdate()
    update.chatID = 1
    update.clientRandomID = id
    update.sent = .init(sent)
    update.total = .init(total)
    uploads.relayProgress(update)
  }
}

private func bytes(_ count: Int, seed: UInt8 = 1) -> Data {
  var value = UInt32(seed) &* 2_654_435_761
  return Data((0..<count).map { _ in
    value = value &* 1_664_525 &+ 1_013_904_223
    return UInt8(truncatingIfNeeded: value >> 24)
  })
}

private func text(_ value: String) -> UploadDraft {
  var segment = Qqbridge_V1_OutgoingSegment()
  segment.text = value
  return UploadDraft(kind: .text, source: .text([segment]))
}

private func image(_ data: Data) -> UploadDraft { UploadDraft(kind: .image, source: .data(data), name: "photo.jpg", mime: "image/jpeg") }

@MainActor
private func until(_ what: String, timeout: Double = 15, _ condition: () -> Bool, line: Int = #line) async throws {
  let end = Date().addingTimeInterval(timeout)
  while !condition() {
    guard Date() < end else {
      Issue.record("等不到：\(what)（第 \(line) 行）")
      throw CancellationError()
    }
    try await Task.sleep(for: .milliseconds(5))
  }
}

private func isFailed(_ stage: TransferStage?, _ segment: TransferSegment) -> Bool {
  if case .failed(let at, _, _) = stage { at == segment } else { false }
}

@MainActor
@Suite(.serialized)
struct UploadManagerTests {
  @Test func uploadsInChunksThenSubmitsOnce() async throws {
    let server = try await FakeUploadServer()
    let phone = try await Phone(server, chunk: 100_000)
    let data = bytes(250_000)
    let id = try phone.send(data)
    #expect(try phone.store.outboxEntry(clientRandomId: id)?.state == .pending)
    try await until("交给服务端") { phone.delivered(id) }
    #expect(server.patches == [.init(offset: 0, length: 100_000), .init(offset: 100_000, length: 100_000), .init(offset: 200_000, length: 50_000)])
    #expect(server.received(data))
    #expect(server.accepted[0].clientRandomID == id)
    #expect(server.accepted[0].segments[0].video.sha256 == FakeUploadServer.sha(data))
    #expect(phone.uploads.activity == nil)
  }

  @Test func resumesFromWhereTheConnectionDropped() async throws {
    let server = try await FakeUploadServer()
    server.fail(patches: .cut(after: 60_000), .cut(after: 30_000), .dropReply)
    let phone = try await Phone(server, chunk: 100_000)
    let data = bytes(180_000)
    let id = try phone.send(data)
    try await until("传完") { phone.delivered(id) }
    #expect(server.patches.map(\.offset) == [0, 60_000, 90_000] || server.patches.map(\.offset) == [0, 60_000, 90_000, 180_000])
    #expect(server.received(data))
    #expect(server.accepted.count == 1)
    #expect(phone.stopped.isEmpty)
  }

  /// 断点对不上（409）、地址失效（404）都自己处理。
  @Test func recoversFromConflictAndExpiredUpload() async throws {
    let server = try await FakeUploadServer()
    server.fail(patches: .status(409), .status(404), .cut(after: 10), .status(500))
    let phone = try await Phone(server)
    let data = bytes(5_000)
    let id = try phone.send(data)
    try await until("传完") { phone.delivered(id) }
    #expect(server.received(data))
    #expect(server.prepares == 2)
  }

  /// 内容在路上坏了（460）：从头再传；反复坏才算失败。
  @Test func restartsOnChecksumMismatchAndEventuallyFails() async throws {
    let server = try await FakeUploadServer()
    server.fail(patches: .status(460))
    let phone = try await Phone(server)
    let first = try phone.send(bytes(4_000))
    try await until("重传成功") { phone.delivered(first) }
    server.fail(patches: .status(460), .status(460), .status(460))
    let second = try phone.send(bytes(4_000, seed: 2))
    try await until("失败") { isFailed(phone.stage(second), .first) }
    #expect(phone.stopped.count == 1)
  }

  /// 服务端已经有：直接进第二段，一个字节都不传。
  @Test func instantUploadSkipsFirstSegment() async throws {
    let server = try await FakeUploadServer()
    let data = bytes(9_000)
    server.alreadyHas(data)
    let phone = try await Phone(server)
    let id = try phone.send(data)
    try await until("交给服务端") { phone.delivered(id) }
    #expect(server.patches.isEmpty)
    #expect(server.accepted.count == 1)
  }

  @Test func cancelStopsUploadAndRemovesEverything() async throws {
    let server = try await FakeUploadServer()
    server.fail(patches: .hold(after: 20_000))
    let phone = try await Phone(server)
    let data = bytes(50_000)
    let id = try phone.send(data)
    try await until("传到一半") { server.storedBytes(data) == 20_000 }
    #expect(phone.uploads.unfinishedCount == 1)
    #expect(phone.uploads.remove(id))
    #expect(phone.uploads.item(id) == nil)
    #expect(try phone.store.outboxEntry(clientRandomId: id) == nil)
    #expect(phone.uploads.unfinishedCount == 0)
    let folder = phone.uploadsDirectory.appendingPathComponent(String(id))
    try await until("文件删掉") { !FileManager.default.fileExists(atPath: folder.path) }
    // 下一个照常传。
    let next = try phone.send(bytes(3_000, seed: 3))
    try await until("下一个传完") { phone.delivered(next) }
    #expect(server.accepted.map(\.clientRandomID) == [next])
  }

  /// App 被关掉再打开：从服务端的断点接着传，还是同一条消息。
  @Test func relaunchContinuesFromServerOffset() async throws {
    let server = try await FakeUploadServer()
    server.fail(patches: .hold(after: 20_000))
    let phone = try await Phone(server)
    let data = bytes(50_000)
    let id = try phone.send(data)
    try await until("传到一半") { server.storedBytes(data) == 20_000 }
    try await phone.relaunch()
    #expect(try phone.store.outboxEntry(clientRandomId: id)?.state == .pending)
    try await until("传完") { phone.delivered(id) }
    #expect(server.patches.last == .init(offset: 20_000, length: 30_000))
    #expect(server.received(data))
    #expect(server.accepted.map(\.clientRandomID) == [id])
  }

  /// 上次没传完的服务端已经清掉：从头来。
  @Test func relaunchAfterServerForgotStartsOver() async throws {
    let server = try await FakeUploadServer()
    server.fail(patches: .hold(after: 20_000))
    let phone = try await Phone(server)
    let data = bytes(50_000)
    let id = try phone.send(data)
    try await until("传到一半") { server.storedBytes(data) == 20_000 }
    server.forgetUploads()
    try await phone.relaunch()
    try await until("传完") { phone.delivered(id) }
    #expect(server.patches.last == .init(offset: 0, length: 50_000))
  }

  /// 关掉超过 1 小时：不自动发，点「继续」才传。系统为后台上传拉起来的不受限制。
  @Test func relaunchAfterAnHourWaitsForTheUser() async throws {
    let server = try await FakeUploadServer()
    server.fail(patches: .hold(after: 20_000))
    let phone = try await Phone(server)
    let data = bytes(50_000)
    let id = try phone.send(data)
    try await until("传到一半") { server.storedBytes(data) == 20_000 }
    try await phone.relaunch(after: 3700)
    #expect(isFailed(phone.stage(id), .first))
    #expect(phone.stopped.isEmpty)
    try await Task.sleep(for: .milliseconds(100))
    #expect(server.accepted.isEmpty)
    phone.uploads.retry(id)
    try await until("传完") { phone.delivered(id) }
    #expect(server.patches.last == .init(offset: 20_000, length: 30_000))
  }

  @Test func systemWakeIgnoresTheHour() async throws {
    let server = try await FakeUploadServer()
    server.fail(patches: .hold(after: 20_000))
    let phone = try await Phone(server)
    let data = bytes(50_000)
    let id = try phone.send(data)
    try await until("传到一半") { server.storedBytes(data) == 20_000 }
    try await phone.relaunch(after: 3700, inBackground: true)
    try await until("传完") { phone.delivered(id) }
    #expect(server.accepted.count == 1)
  }

  /// SendMessage 的回包丢了：用同一个 ID 重交，服务端只有一条。
  @Test func lostSendReplyDoesNotDuplicate() async throws {
    let server = try await FakeUploadServer()
    server.dropSendReplies(2)
    let phone = try await Phone(server)
    let id = try phone.send(bytes(2_000))
    // URLSession 对断掉的旧连接可能自己重发一次，所以只看结果：调了不止一次，收下的只有一条。
    try await until("记下服务端的条目") { ((try? phone.store.outboxEntry(clientRandomId: id))?.pts ?? 0) > 0 }
    #expect(server.sendCalls.count >= 2)
    #expect(Set(server.sendCalls.map(\.clientRandomID)) == [id])
    #expect(server.accepted.count == 1)
    #expect(server.patches.count == 1)
  }

  /// 正在提交时 App 被关掉：重开后重交，不重新上传。提交开始后不能取消。
  @Test func relaunchWhileSubmittingResubmitsSameId() async throws {
    let server = try await FakeUploadServer()
    server.failSend(status: 503, code: "unavailable", message: "", times: 10_000)
    let phone = try await Phone(server)
    let id = try phone.send(bytes(2_000))
    try await until("在提交") { server.sendCalls.count >= 2 }
    #expect(!phone.uploads.remove(id))
    try await phone.relaunch()
    let calls = server.sendCalls.count
    try await until("重开后又提交") { server.sendCalls.count > calls }
    #expect(server.patches.count == 1)
    #expect(Set(server.sendCalls.map(\.clientRandomID)) == [id])
  }

  /// 附件在前、文字在后；一次只传一个；引用给第一张图。
  @Test func batchKeepsOrderAndGivesReplyToFirstImage() async throws {
    let server = try await FakeUploadServer()
    let phone = try await Phone(server, chunk: 10_000)
    let movie = UploadDraft(kind: .video, source: .file(try phone.file(bytes(30_000))), name: "v.mp4", mime: "video/mp4")
    let ids = try phone.uploads.enqueue([movie, image(bytes(20_000, seed: 2)), image(bytes(20_000, seed: 3)), text("好")], chatId: 1, replyTo: 77)
    try await until("全部交出去") { server.accepted.count == 4 }
    #expect(server.accepted.map(\.clientRandomID) == ids)
    #expect(server.accepted.map(\.replyToSeq) == [0, 77, 0, 0])
    #expect(server.accepted[3].segments[0].text == "好")
    #expect(server.maxActivePatches == 1)
  }

  @Test func replyGoesToTextWhenThereIsNoImage() async throws {
    let server = try await FakeUploadServer()
    let phone = try await Phone(server)
    let file = UploadDraft(kind: .file, source: .file(try phone.file(bytes(3_000))), name: "说明.pdf", mime: "application/pdf")
    _ = try phone.uploads.enqueue([file, text("看这个")], chatId: 1, replyTo: 77)
    try await until("全部交出去") { server.accepted.count == 2 }
    #expect(server.accepted.map(\.replyToSeq) == [0, 77])
    #expect(server.accepted[0].segments[0].file.name == "说明.pdf")
  }

  /// 中间一个失败：后面的照常发；带引用的图没发出去，引用交给下一个。
  @Test func failureInBatchDoesNotBlockTheRest() async throws {
    let server = try await FakeUploadServer()
    server.fail(patches: .status(413))
    let phone = try await Phone(server)
    let ids = try phone.uploads.enqueue([image(bytes(2_000)), image(bytes(2_000, seed: 2)), text("后面")], chatId: 1, replyTo: 77)
    try await until("后面的发了") { server.accepted.count == 2 }
    #expect(server.accepted.map(\.clientRandomID) == Array(ids.dropFirst()))
    #expect(server.accepted.map(\.replyToSeq) == [77, 0])
    guard case .failed(.first, .tooLarge, _) = phone.stage(ids[0]) else { Issue.record("应该是超过上限"); return }
    #expect(phone.stopped.map(\.reason) == [.tooLarge])
  }

  @Test func cancellingFirstLetsTheRestGo() async throws {
    let server = try await FakeUploadServer()
    server.fail(patches: .hold(after: 1_000))
    let phone = try await Phone(server)
    let first = bytes(5_000)
    let ids = try phone.uploads.enqueue([image(first), image(bytes(2_000, seed: 2)), text("后面")], chatId: 1, replyTo: 77)
    try await until("第一个传到一半") { server.storedBytes(first) == 1_000 }
    guard case .many(let count, let index, _) = phone.uploads.summary(chatId: 1) else { Issue.record("应该显示多个"); return }
    #expect((count, index) == (2, 1))
    #expect(phone.uploads.remove(ids[0]))
    try await until("后面的发了") { server.accepted.count == 2 }
    #expect(server.accepted.map(\.replyToSeq) == [77, 0])
  }

  /// 断网停在原处，不失败；网络回来从断点接着传。
  @Test func pausesOfflineAndResumesWhenBack() async throws {
    let server = try await FakeUploadServer()
    server.fail(patches: .hold(after: 20_000))
    let phone = try await Phone(server)
    let data = bytes(50_000)
    let id = try phone.send(data)
    try await until("传到一半") { server.storedBytes(data) == 20_000 }
    phone.network.isOnline = false
    try await until("显示等待网络") { if case .paused = phone.stage(id) { true } else { false } }
    #expect(phone.uploads.isWaitingForNetwork)
    try await Task.sleep(for: .milliseconds(200))
    #expect(server.patches.count == 1)
    phone.network.isOnline = true
    try await until("传完") { phone.delivered(id) }
    #expect(server.patches.last == .init(offset: 20_000, length: 30_000))
    #expect(phone.stopped.isEmpty)
  }

  /// 系统进度界面点停止：全停，各自能从断点继续。
  @Test func stopAllThenContinue() async throws {
    let server = try await FakeUploadServer()
    server.fail(patches: .hold(after: 1_000))
    let phone = try await Phone(server)
    let first = bytes(5_000)
    let ids = try phone.uploads.enqueue([image(first), image(bytes(2_000, seed: 2)), text("后面")], chatId: 1)
    try await until("第一个传到一半") { server.storedBytes(first) == 1_000 }
    phone.uploads.stopAll()
    #expect(phone.uploads.activity == nil)
    #expect(phone.stopped.count == 2)
    #expect(ids.allSatisfy { isFailed(phone.stage($0), .first) })
    try await Task.sleep(for: .milliseconds(100))
    #expect(server.accepted.isEmpty)
    for id in ids { phone.uploads.retry(id) }
    try await until("都发了") { server.accepted.count == 3 }
    #expect(server.patches[1] == .init(offset: 1_000, length: 4_000))
    #expect(server.accepted.map(\.clientRandomID) == ids)
  }

  /// QQ 没发出去：「重发」只重新提交，不重新上传。
  @Test func secondSegmentFailureOnlyResubmits() async throws {
    let server = try await FakeUploadServer()
    let phone = try await Phone(server)
    let id = try phone.send(bytes(2_000))
    try await until("交给服务端") { phone.delivered(id) }
    try phone.sync(id, .failed, pts: 500, error: "QQ 拒绝了")
    try await until("显示失败") { isFailed(phone.stage(id), .second) }
    guard case .failed(_, let reason, _) = phone.stage(id) else { return }
    #expect(reason.message == "QQ 拒绝了")
    phone.uploads.retry(id)
    try await until("又提交一次") { server.sendCalls.count == 2 }
    #expect(server.patches.count == 1)
    #expect(Set(server.sendCalls.map(\.clientRandomID)) == [id])
  }

  /// 第二段进度只进不退，服务端从头重试才归零。
  @Test func relayProgressOnlyMovesForward() async throws {
    let server = try await FakeUploadServer()
    let phone = try await Phone(server)
    let id = try phone.send(bytes(1_000))
    try await until("交给服务端") { phone.delivered(id) }
    try phone.sync(id, .sending, pts: 500)
    try await until("正在发到 QQ") { phone.stage(id) == .relaying(nil) }
    phone.relay(id, 600, of: 1_000)
    #expect(phone.stage(id) == .relaying(0.6))
    phone.relay(id, 300, of: 1_000)
    #expect(phone.stage(id) == .relaying(0.6))
    phone.relay(id, 1_000, of: 1_000)
    #expect(phone.stage(id) == .confirming)
    try phone.sync(id, .pending, pts: 501)
    try await until("归零") { phone.stage(id) == .queued }
    #expect(phone.uploads.item(id)?.relayedBytes == nil)
    try phone.sync(id, .sending, pts: 502)
    try await until("重新开始") { phone.stage(id) == .relaying(nil) }
    try phone.sync(id, .sent, pts: 503, seq: 9)
    try await until("已发出") { phone.stage(id) == .sent }
  }

  /// 同一个视频选两次就是两条，第二条秒传。
  @Test func samePickedTwiceSendsTwice() async throws {
    let server = try await FakeUploadServer()
    let phone = try await Phone(server)
    let data = bytes(4_000)
    let first = try phone.send(data)
    let second = try phone.send(data)
    try await until("两条都交了") { server.accepted.count == 2 }
    #expect(server.accepted.map(\.clientRandomID) == [first, second])
    #expect(server.patches.count == 1)
  }

  /// 服务端确认了之后才到的本机失败，不能把已发出的改回失败。
  @Test func lateLocalFailureKeepsServerState() async throws {
    let server = try await FakeUploadServer()
    server.failSend(status: 503, code: "unavailable", message: "", times: 3)
    let phone = try await Phone(server)
    let id = try phone.send(bytes(2_000))
    try await until("在提交") { !server.sendCalls.isEmpty }
    try phone.sync(id, .sent, pts: 900, seq: 9)
    try await until("按服务端显示") { phone.stage(id) == .sent }
    phone.uploads.stopAll()
    try await Task.sleep(for: .milliseconds(100))
    #expect(try phone.store.outboxEntry(clientRandomId: id)?.state == .sent)
    #expect(phone.stage(id) == .sent)
  }

  @Test func rejectedMessageShowsAsSecondSegmentFailure() async throws {
    let server = try await FakeUploadServer()
    server.failSend(status: 400, code: "failed_precondition", message: "你已经不在这个群里")
    let phone = try await Phone(server)
    let id = try phone.send(bytes(2_000))
    try await until("失败") { isFailed(phone.stage(id), .second) }
    guard case .failed(_, let reason, _) = phone.stage(id) else { return }
    #expect(reason.message == "你已经不在这个群里")
    #expect(phone.uploads.remove(id))
  }

  @Test func tooLargeAndMissingFileCannotRetry() async throws {
    let server = try await FakeUploadServer()
    server.failPrepare(status: 429, code: "resource_exhausted", message: "too large")
    let phone = try await Phone(server)
    let large = try phone.send(bytes(2_000))
    try await until("失败") { isFailed(phone.stage(large), .first) }
    guard case .failed(_, .tooLarge, _) = phone.stage(large) else { Issue.record("应该是超过上限"); return }
    phone.uploads.retry(large)
    #expect(isFailed(phone.stage(large), .first))

    let gone = UploadDraft(kind: .file, source: .file(phone.root.appendingPathComponent("没有这个文件")), name: "x")
    let missing = try phone.uploads.enqueue([gone], chatId: 1)[0]
    try await until("失败") { isFailed(phone.stage(missing), .first) }
    guard case .failed(_, .missingFile, _) = phone.stage(missing) else { Issue.record("应该是原文件找不到"); return }
  }

  /// 退出登录：停掉、清掉库和文件；服务端已经收下的消息不动。
  @Test func shutdownClearsEverything() async throws {
    let server = try await FakeUploadServer()
    let phone = try await Phone(server)
    let done = try phone.send(bytes(2_000))
    try await until("交给服务端") { phone.delivered(done) }
    server.fail(patches: .hold(after: 1_000))
    let data = bytes(5_000, seed: 4)
    let id = try phone.send(data)
    try await until("传到一半") { server.storedBytes(data) == 1_000 }
    await phone.uploads.shutdown()
    #expect(phone.uploads.unfinishedCount == 0)
    #expect(try phone.store.uploadSnapshots().isEmpty)
    #expect(try phone.store.outboxEntry(clientRandomId: id) == nil)
    #expect(try phone.store.outboxEntry(clientRandomId: done) != nil)
    #expect(!FileManager.default.fileExists(atPath: phone.uploadsDirectory.path))
  }

  /// 没有任务对应的目录开机时清掉。
  @Test func removesOrphanFilesOnStart() async throws {
    let server = try await FakeUploadServer()
    let phone = try await Phone(server, start: false)
    let orphan = phone.uploadsDirectory.appendingPathComponent("12345")
    try FileManager.default.createDirectory(at: orphan, withIntermediateDirectories: true)
    let id = try phone.send(bytes(2_000))
    await phone.uploads.start()
    try await until("清掉") { !FileManager.default.fileExists(atPath: orphan.path) }
    try await until("刚点的照常发") { phone.delivered(id) }
  }

  /// 聊天里的位置按点发送的先后，不会因为服务端晚几分钟才收下就换位置。
  @Test func bubblesKeepTheirPlace() async throws {
    let server = try await FakeUploadServer()
    server.fail(patches: .hold(after: 10))
    let phone = try await Phone(server)
    let ids = try phone.uploads.enqueue([image(bytes(2_000)), image(bytes(2_000, seed: 2)), text("好")], chatId: 1)
    var items = phone.store.observeChat(chatId: 1, limit: 50).makeAsyncIterator()
    let shown = try await items.next()?.compactMap { item -> Int64? in if case .outgoing(let entry) = item { entry.clientRandomID } else { nil } }
    #expect(shown == ids)
    #expect(phone.uploads.activity == .init(count: 2, sentBytes: phone.uploads.item(ids[0])!.sentBytes, totalBytes: 4_000, kind: .image))
    server.release()
    try await until("全部交出去") { server.accepted.count == 3 }
  }
}
