import Foundation
import QQBridgeProto
import Testing
@testable import BetterChat

/// 假数据源：每个请求挂在 continuation 上，由测试逐个放行。
@MainActor
private final class FakeSource: MessageSearchSource {
  struct Call { let query: String; let filter: MessageSearchFilter; let chatId: Int64; let before: Qqbridge_V1_SearchCursor? }
  struct Failure: LocalizedError { var errorDescription: String? { "测试网络错误" } }
  var calls: [Call] = []
  private var pending: [Int: CheckedContinuation<Qqbridge_V1_SearchMessagesResponse, any Error>] = [:]

  func page(query: String, filter: MessageSearchFilter, chatId: Int64, before: Qqbridge_V1_SearchCursor?, limit: Int) async throws -> Qqbridge_V1_SearchMessagesResponse {
    let index = calls.count
    calls.append(Call(query: query, filter: filter, chatId: chatId, before: before))
    return try await withCheckedThrowingContinuation { pending[index] = $0 }
  }

  func finish(_ index: Int, _ messages: [Qqbridge_V1_Message] = [], next: Qqbridge_V1_SearchCursor? = nil) {
    var page = Qqbridge_V1_SearchMessagesResponse()
    page.messages = messages
    if let next { page.next = next }
    pending.removeValue(forKey: index)?.resume(returning: page)
  }
  func fail(_ index: Int) { pending.removeValue(forKey: index)?.resume(throwing: Failure()) }
}

@Suite(.serialized) @MainActor
struct MessageSearchPagerTests {
  private func until(_ condition: () -> Bool) async {
    for _ in 0..<10_000 {
      if condition() { return }
      await Task.yield()
    }
    Issue.record("状态没有在期限内收尾")
  }
  private func settle() async { for _ in 0..<50 { await Task.yield() } }
  private func message(_ chat: Int64, _ seq: Int64) -> Qqbridge_V1_Message {
    var m = Qqbridge_V1_Message(); m.chatID = chat; m.seq = seq; return m
  }
  private func cursor(_ seq: Int64) -> Qqbridge_V1_SearchCursor {
    var c = Qqbridge_V1_SearchCursor(); c.seq = seq; c.time = seq; return c
  }

  @Test func lateResultOfOlderSearchIsDiscarded() async {
    let source = FakeSource(); let pager = MessageSearchPager(source: source)
    pager.start("旧")
    await until { source.calls.count == 1 }
    pager.start("新")
    await until { source.calls.count == 2 }
    source.finish(1, [message(1, 20)])
    await until { !pager.searching }
    source.finish(0, [message(1, 10)])
    await settle()
    #expect(pager.searched == "新" && pager.results.map(\.seq) == [20])
  }

  @Test func stoppedSearchDoesNotChangeState() async {
    let source = FakeSource(); let pager = MessageSearchPager(source: source)
    pager.start("取消")
    await until { source.calls.count == 1 }
    pager.stop()
    source.fail(0)
    await settle()
    #expect(!pager.searching && pager.failed == nil && pager.searched == nil && pager.results.isEmpty)
  }

  @Test func debouncedStartSkipsSupersededQueries() async {
    let source = FakeSource(); let pager = MessageSearchPager(source: source)
    pager.start("a", debounce: .milliseconds(200))
    pager.start("ab", debounce: .milliseconds(200))
    await until { source.calls.count == 1 }
    await settle()
    #expect(source.calls.map(\.query) == ["ab"])
    source.finish(0)
    await until { !pager.searching }
  }

  @Test func repeatedCursorReportsErrorAndCanRetry() async {
    let source = FakeSource(); let pager = MessageSearchPager(source: source)
    pager.start("翻页")
    await until { source.calls.count == 1 }
    source.finish(0, [message(1, 3)], next: cursor(3))
    await until { !pager.searching }
    pager.startLoadMore()
    await until { source.calls.count == 2 }
    source.finish(1, [message(1, 3)], next: cursor(3))
    await until { !pager.loadingMore }
    #expect(pager.moreFailed != nil && pager.hasMore && pager.results.count == 1)
    pager.startLoadMore()
    await until { source.calls.count == 3 }
    #expect(source.calls[2].before == cursor(3))
    source.finish(2, [message(1, 2)])
    await until { !pager.loadingMore }
    #expect(pager.moreFailed == nil && !pager.hasMore && pager.results.map(\.seq) == [3, 2])
  }

  @Test func firstPageFailureSetsFailed() async {
    let source = FakeSource(); let pager = MessageSearchPager(source: source)
    pager.start("失败")
    await until { source.calls.count == 1 }
    source.fail(0)
    await until { !pager.searching }
    #expect(pager.failed == "测试网络错误" && pager.results.isEmpty && pager.moreFailed == nil)
  }

  @Test func pageFailureKeepsExistingResults() async {
    let source = FakeSource(); let pager = MessageSearchPager(source: source)
    pager.start("保留")
    await until { source.calls.count == 1 }
    source.finish(0, [message(1, 5), message(1, 4)], next: cursor(4))
    await until { !pager.searching }
    pager.startLoadMore()
    await until { source.calls.count == 2 }
    source.fail(1)
    await until { !pager.loadingMore }
    #expect(pager.results.map(\.seq) == [5, 4] && pager.moreFailed != nil && pager.failed == nil && pager.next == cursor(4))
  }

  @Test func presetChatCannotBeOverriddenAndForeignResultsAreDropped() async {
    let source = FakeSource(); let pager = MessageSearchPager(source: source, chatId: 153)
    var filter = MessageSearchFilter()
    filter.chats = [SearchChat(id: 999, name: "别的会话")]
    filter.chatsMode = .exclude
    pager.filter = filter
    pager.start("预设")
    await until { source.calls.count == 1 }
    #expect(source.calls[0].chatId == 153 && source.calls[0].filter.chats.isEmpty)
    source.finish(0, [message(999, 1), message(153, 2)])
    await until { !pager.searching }
    #expect(pager.results.map(\.chatID) == [153])
    let req = MessageSearchRequest.make(query: "x", filter: filter, chatId: 153, before: nil, limit: 100)
    #expect(req.chatID == 153 && req.chatIds.isEmpty && req.excludeChatIds.isEmpty)
  }

  @Test func highlightTermsSkipSearchSyntax() {
    #expect(SearchHighlight.terms("苹果 OR 香蕉 -西瓜") == ["苹果", "香蕉"])
    #expect(SearchHighlight.terms("  单个  ") == ["单个"])
    #expect(SearchHighlight.terms("\"带引号\"") == ["带引号"])
  }
}
