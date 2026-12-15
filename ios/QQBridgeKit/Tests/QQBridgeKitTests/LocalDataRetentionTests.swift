import Foundation
import QQBridgeProto
import Testing

@testable import QQBridgeKit

/// 本地数据该留的留住、该清的清掉：缓存设置、重置时的发件箱和 pin、换账号的设置、无限增长的表。
@Suite struct LocalDataRetentionTests {
  private func outboxEntry(_ id: Int64, chatId: Int64 = 1, state: Qqbridge_V1_OutboxState, pts: Int64 = 0,
                           createdAt: Int64 = Int64(Date().timeIntervalSince1970)) -> Qqbridge_V1_OutboxEntry {
    var e = Qqbridge_V1_OutboxEntry()
    e.clientRandomID = id
    e.chatID = chatId
    e.state = state
    e.pts = pts
    e.createdAt = createdAt
    return e
  }

  // MARK: 缺陷 1：缓存设置

  @Test func sessionUsesTheCacheLimitsItIsGiven() async throws {
    let container = FileManager.default.temporaryDirectory.appendingPathComponent("qqbridge-limits-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: container) }
    let limits = MediaCacheLimits(capGB: 0, days: 0)
    #expect(limits == MediaCacheLimits(capBytes: nil, retentionDays: nil))
    #expect(MediaCacheLimits(capGB: 10, days: 30) == MediaCacheLimits(capBytes: 10 * 1024 * 1024 * 1024, retentionDays: 30))
    // 只组装 Session，不联网。
    let session = try Session(config: ServerConfig(baseURL: URL(string: "https://limits.invalid")!),
                              token: "isolated-test-placeholder", container: container, cacheLimits: limits)
    #expect(await session.media.currentLimits == limits)
  }

  @Test func unlimitedCacheKeepsOldMediaOnFirstInstall() async throws {
    let media = FakeMedia()
    let clock = Clock()
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("qqbridge-cache-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try LocalStore.inMemory()
    let old = media.add(Data(repeating: 1, count: 1000))
    let first = MediaCache(directory: dir, store: store, signer: media, downloader: media,
                           limits: .init(capBytes: nil, retentionDays: nil), now: { clock.now })
    _ = try await first.file(for: old)
    clock.advance(days: 60)
    // 「重启」：新的 MediaCache，第一次入缓存不能按默认的 7 天把旧的清掉。
    let restarted = MediaCache(directory: dir, store: store, signer: media, downloader: media,
                               limits: .init(capBytes: nil, retentionDays: nil), now: { clock.now })
    _ = try await restarted.file(for: media.add(Data(repeating: 2, count: 1000)))
    #expect(try await restarted.cachedFile(old) != nil)
  }

  // MARK: 缺陷 2：预取遇到 too_long 保留 pin

  @Test func prefetchTooLongKeepsPinnedRange() async throws {
    let store = try LocalStore.inMemory()
    let server = FakeServer()
    try store.apply(difference: difference(pts: 3, dialogs: [dialog(5, chatPts: 50, topTime: 3)]))
    try store.applyChat(chatId: 5, messages: [message(5, 10), message(5, 11), message(5, 12)], events: [], newChatPts: 9,
                        contiguous: SeqRange(10, 12))
    try store.applyChat(chatId: 5, messages: [message(5, 1000)], events: [], newChatPts: nil, contiguous: SeqRange(1000, 1000))
    server.chatPages["5:9"] = chatPage(chatPts: 50, [message(5, 2000)], tooLong: true)
    var o = SyncEngine.Options()
    o.prefetchChats = 10
    let engine = SyncEngine(api: server, store: store, options: o)
    await engine.pin(5, range: SeqRange(11, 12))
    await engine.prefetch()
    #expect(server.callLog.first == "chats:5@9")
    #expect(try store.chatState(chatId: 5).loadedRanges == [SeqRange(11, 12), SeqRange(2000, 2000)])
    #expect(try store.message(chatId: 5, seq: 11) != nil && store.message(chatId: 5, seq: 10) == nil)
    #expect(try store.message(chatId: 5, seq: 1000) == nil)
  }

  // MARK: 缺陷 3：全局 too_long 不丢本机未发出的消息

  @Test func globalTooLongKeepsLocalOnlyOutbox() async throws {
    let store = try LocalStore.inMemory()
    let server = FakeServer()
    try store.upsertLocalOutbox(outboxEntry(1, state: .failed))
    try store.upsertLocalOutbox(outboxEntry(2, state: .failed, pts: 7))
    try store.upsertLocalOutbox(outboxEntry(3, state: .sent, pts: 8))
    try store.apply(difference: difference(pts: 9))
    var tooLong = Qqbridge_V1_Difference()
    tooLong.tooLong = true
    server.differencePages[9] = tooLong
    server.differencePages[0] = difference(pts: 12)
    let engine = SyncEngine(api: server, store: store)
    try await engine.catchUp()
    // 服务端知道的（带 pts、已发出）会再同步下来；只存在本机的失败消息留着，还能重发。
    #expect(try store.outbox(chatId: 1).map(\.clientRandomID) == [1])
  }

  // MARK: 缺陷 4：chatEvent、发件箱随裁剪一起清

  @Test func trimAlsoRemovesOldEventsAndSentOutbox() throws {
    let store = try LocalStore.inMemory()
    let now = Date(timeIntervalSince1970: 1_700_000_000 + 400 * 86400)
    func event(_ id: Int64, time: Int64) -> Qqbridge_V1_ChatEvent {
      var e = Qqbridge_V1_ChatEvent()
      e.id = id
      e.chatID = 1
      e.time = time
      e.version = 1
      return e
    }
    // 消息 1…120（time = 1_700_000_000 + seq），裁剪后留 71…120；事件跟着时间走，pin 的 10…12 那段的留着。
    let events = [event(1, time: 1_700_000_005), event(2, time: 1_700_000_011), event(3, time: 1_700_000_080),
                  event(4, time: 1_700_000_200)]
    try store.applyChat(chatId: 1, messages: (1...120).map { message(1, $0) }, events: events, newChatPts: 1,
                        contiguous: SeqRange(1, 120))
    let old = Int64(now.timeIntervalSince1970) - 40 * 86400
    try store.upsertLocalOutbox(outboxEntry(1, state: .sent, pts: 3, createdAt: old))
    try store.upsertLocalOutbox(outboxEntry(2, state: .failed, createdAt: old))
    try store.upsertLocalOutbox(outboxEntry(3, state: .sent, pts: 4, createdAt: Int64(now.timeIntervalSince1970)))
    _ = try store.trimMessages(keepPerChat: 100, keepDays: 30, now: now, keep: [1: SeqRange(10, 12)])
    let left = try store.db.read { db in try Int64.fetchAll(db, sql: "select id from chatEvent order by id") }
    #expect(left == [2, 3, 4])
    #expect(try store.outbox(chatId: 1).map(\.clientRandomID).sorted() == [2, 3])
  }

  @Test func outboxHasChatIndex() throws {
    let store = try LocalStore.inMemory()
    let indexes = try store.db.read { db in try String.fetchAll(db, sql: "select name from sqlite_master where type = 'index' and tbl_name = 'outbox'") }
    #expect(indexes.contains("outbox_chat"))
  }

  // MARK: 缺陷 5：换账号清掉账号设置

  @Test func clearingLocalDataForgetsAccountSettings() async throws {
    let container = FileManager.default.temporaryDirectory.appendingPathComponent("qqbridge-settings-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: container) }
    let session = try Session(config: ServerConfig(baseURL: URL(string: "https://settings.invalid")!),
                              token: "isolated-test-placeholder", container: container)
    var settings = Qqbridge_V1_AccountSettings()
    settings.phoneNotificationsOff = true
    try session.store.apply(settings: settings, pts: 1)
    var account = Qqbridge_V1_QqAccountInfo()
    account.id = 1
    account.uin = 12345
    try session.store.setQqAccounts([account])
    // 同一账号重新同步（reset）不清设置。
    try session.store.reset()
    let kept = try await session.store.db.read { db in try LocalStore.accountSettings(db) }
    #expect(kept.phoneNotificationsOff)
    #expect(try session.store.knownQqAccounts() == [1: 12345])
    await session.clearLocalData()
    let cleared = try await session.store.db.read { db in try LocalStore.accountSettings(db) }
    #expect(!cleared.phoneNotificationsOff)
    // 记着的 QQ 号（self:*）也一起清掉。
    #expect(try session.store.knownQqAccounts().isEmpty)
  }

  // MARK: 缺陷 7：服务端要求重新同步不算掉线

  @Test func resyncRestartsWithoutGoingOffline() async throws {
    let store = try LocalStore.inMemory()
    let server = FakeServer()
    var o = SyncEngine.Options()
    o.prefetchChats = 0
    o.maxBackoff = 60
    let engine = SyncEngine(api: server, store: store, options: o)
    let events = await engine.events()
    await engine.start()
    try await eventually { server.callLog.filter { $0.hasPrefix("subscribe") }.count == 1 }
    server.push(.resync(Qqbridge_V1_Resync()))
    try await eventually { server.callLog.filter { $0.hasPrefix("subscribe") }.count == 2 }
    // 两次连上之间不能有「断线」。
    var offline = false, online = 0
    for await e in events {
      if case .connection(.offline) = e { offline = true }
      if case .connection(.online) = e { online += 1 }
      if online == 2 { break }
    }
    #expect(!offline && online == 2)
    await engine.stop()
  }
}
