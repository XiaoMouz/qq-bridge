import Foundation
import Observation
import QQBridgeProto

/// 会话 ID 在页面生命周期内固定；分页、取消和代次隔离都交给共用的 MessageSearchPager（2026-12-23 统一），
/// 这里只保留页面自己的关键词和对外接口。
@MainActor
@Observable
final class MacChatHistoryViewModel {
  let chatID: Int64
  private(set) var query = ""
  var results: [Qqbridge_V1_Message] { pager.results }
  var searched: String? { pager.searched }
  var isSearching: Bool { pager.searching }
  var error: String? { pager.failed }
  var isLoadingMore: Bool { pager.loadingMore }
  var moreError: String? { pager.moreFailed }
  var next: Qqbridge_V1_SearchCursor? { pager.next }
  /// 筛选（发送者、时间、类型、排序），和 iOS 共用 MessageSearchFilter。
  var filter: MessageSearchFilter { pager.filter }
  @ObservationIgnored private let pager: MessageSearchPager
  /// 最近搜索（按会话分开）；nil（测试）时不记。
  @ObservationIgnored var history: SearchHistory?

  init(chatID: Int64, service: any MacChatHistoryService) {
    self.chatID = chatID
    pager = MessageSearchPager(source: MacChatHistorySource(service: service), chatId: chatID)
  }

  var canSearch: Bool { chatID > 0 && pager.canSearch(query) }

  /// 改了筛选：搜过或者条件本身就能搜时立即重搜。
  func updateFilter(_ filter: MessageSearchFilter) {
    guard pager.filter != filter else { return }
    pager.filter = filter
    if canSearch { search() } else { pager.reset() }
  }

  func updateQuery(_ query: String) {
    guard self.query != query else { return }
    self.query = query
    pager.reset()
  }

  func search() {
    // chatID 无效时不能退化成全局搜索。
    guard canSearch else { return }
    history?.record(.chat(chatID), query: query, filter: filter)
    pager.start(query)
  }

  /// 点了一条最近搜索：关键词和筛选一起还原，立即搜。
  func restore(_ entry: SearchHistoryEntry) {
    query = entry.query
    pager.filter = entry.filter
    search()
  }

  func loadMore() { pager.startLoadMore() }

  func cancel() { pager.stop() }
}

/// 把 Mac 会话内查找的 Service 接到共用分页器上。
private struct MacChatHistorySource: MessageSearchSource {
  let service: any MacChatHistoryService
  func page(query: String, filter: MessageSearchFilter, chatId: Int64, before: Qqbridge_V1_SearchCursor?, limit: Int) async throws -> Qqbridge_V1_SearchMessagesResponse {
    try await service.search(chatID: chatId, query: query, filter: filter, before: before)
  }
}
