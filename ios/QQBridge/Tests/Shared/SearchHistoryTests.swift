import Foundation
import Testing
@testable import BetterChat

/// 2026-12-23 最近搜索：关键词和筛选一起记，同一关键词 + 同一组筛选去重，按入口分开，换号清空。
@Suite(.serialized) @MainActor
struct SearchHistoryTests {
  private func fresh() -> (SearchHistory, UserDefaults, String) {
    let name = "SearchHistoryTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: name)!
    return (SearchHistory(defaults: defaults, storageKey: "searchHistory.test"), defaults, name)
  }
  private func done(_ defaults: UserDefaults, _ name: String) { defaults.removePersistentDomain(forName: name) }

  @Test func dedupesOnQueryAndFilterAndMovesToFront() {
    let (h, d, n) = fresh(); defer { done(d, n) }
    var photos = MessageSearchFilter(); photos.kinds = [.photo]
    h.record(.global, query: "猫", filter: MessageSearchFilter())
    h.record(.global, query: "猫", filter: photos)
    h.record(.global, query: "狗")
    h.record(.global, query: " 猫 ", filter: MessageSearchFilter())
    #expect(h.entries(.global).map(\.query) == ["猫", "狗", "猫"])
    #expect(h.entries(.global).map(\.filter) == [MessageSearchFilter(), MessageSearchFilter(), photos])
    h.record(.global, query: "Cat")
    h.record(.global, query: "cat")
    #expect(h.entries(.global).first?.query == "cat" && h.entries(.global).filter { $0.query.lowercased() == "cat" }.count == 1)
  }

  @Test func emptyQueryNotRecordedAndLimitApplies() {
    let (h, d, n) = fresh(); defer { done(d, n) }
    var onlyFilter = MessageSearchFilter(); onlyFilter.kinds = [.file]
    h.record(.global, query: "  ", filter: onlyFilter)
    #expect(h.entries(.global).isEmpty)
    for i in 0..<30 { h.record(.global, query: "词\(i)") }
    #expect(h.entries(.global).count == 20 && h.entries(.global).first?.query == "词29")
    for i in 0..<15 { h.record(.forward, query: "人\(i)") }
    #expect(h.entries(.forward).count == 10)
  }

  @Test func scopesAreSeparateAndPresetsNotStored() {
    let (h, d, n) = fresh(); defer { done(d, n) }
    var filter = MessageSearchFilter()
    filter.chats = [SearchChat(id: 5, name: "群")]
    filter.people = [SearchPerson(id: 9, name: "张三")]
    h.record(.chat(153), query: "会话内", filter: filter)
    h.record(.forward, query: "转发", filter: filter)
    h.record(.global, query: "全局", filter: filter)
    #expect(h.entries(.chat(153)).first?.filter.chats.isEmpty == true)
    #expect(h.entries(.chat(153)).first?.filter.people == [SearchPerson(id: 9, name: "张三")])
    #expect(h.entries(.forward).first?.filter == MessageSearchFilter())
    #expect(h.entries(.global).first?.filter.chats.count == 1)
    #expect(h.entries(.chat(154)).isEmpty)
  }

  @Test func ownerChangeClearsAndReloadKeepsEntries() {
    let (h, d, n) = fresh(); defer { done(d, n) }
    h.setOwner(1001)
    h.record(.global, query: "保留")
    let again = SearchHistory(defaults: d, storageKey: "searchHistory.test")
    again.setOwner(1001)
    #expect(again.entries(.global).map(\.query) == ["保留"])
    again.setOwner(nil)
    #expect(again.entries(.global).count == 1)
    again.setOwner(2002)
    #expect(again.entries(.global).isEmpty)
  }

  @Test func removeOneAndClearAll() {
    let (h, d, n) = fresh(); defer { done(d, n) }
    h.record(.global, query: "一")
    h.record(.global, query: "二")
    h.record(.chat(1), query: "三")
    h.remove(.global, h.entries(.global)[0])
    #expect(h.entries(.global).map(\.query) == ["一"])
    h.clear(.global)
    #expect(h.entries(.global).isEmpty && !h.entries(.chat(1)).isEmpty)
    h.clearAll()
    #expect(h.isEmpty)
  }

  @Test func chatListsEvictLeastRecent() {
    let (h, d, n) = fresh(); defer { done(d, n) }
    let start = Date(timeIntervalSince1970: 1_000_000)
    for i in 0..<(SearchHistory.chatListLimit + 2) {
      h.record(.chat(Int64(i)), query: "q", now: start.addingTimeInterval(Double(i)))
    }
    #expect(h.entries(.chat(0)).isEmpty && h.entries(.chat(1)).isEmpty)
    #expect(!h.entries(.chat(2)).isEmpty && !h.entries(.chat(Int64(SearchHistory.chatListLimit + 1))).isEmpty)
  }

  @Test func summaryDescribesFilters() {
    let now = Calendar.current.startOfDay(for: Date()).addingTimeInterval(12 * 3600)
    var f = MessageSearchFilter()
    f.people = [SearchPerson(id: 1, name: "张三")]
    f.kinds = [.photo]
    f.since = Calendar.current.date(byAdding: .day, value: -6, to: now)
    f.until = now
    let entry = SearchHistoryEntry(query: "x", filter: f, usedAt: now)
    #expect(entry.summary(now: now) == "发送者：张三 · 图片 · 近 7 天")
    f.peopleMode = .exclude
    f.chats = [SearchChat(id: 2, name: "工作群"), SearchChat(id: 3, name: "家")]
    f.chatsMode = .exclude
    f.since = nil; f.until = nil; f.kinds = []
    f.oldestFirst = true
    #expect(SearchHistoryEntry(query: "x", filter: f, usedAt: now).summary(now: now) == "排除发送者：张三 · 排除会话：工作群 等 2 个 · 最早在前")
    #expect(SearchHistoryEntry(query: "x", filter: MessageSearchFilter(), usedAt: now).summary(now: now) == nil)
  }

  @Test func filterRoundTripsThroughJSON() throws {
    var f = MessageSearchFilter()
    f.people = [SearchPerson(id: 1, name: "张三")]
    f.chatsMode = .exclude
    f.chats = [SearchChat(id: 2, name: "群")]
    f.since = Date(timeIntervalSince1970: 1_700_000_000)
    f.kinds = [.video, .sticker]
    f.oldestFirst = true
    let data = try JSONEncoder().encode(f)
    #expect(try JSONDecoder().decode(MessageSearchFilter.self, from: data) == f)
  }
}
