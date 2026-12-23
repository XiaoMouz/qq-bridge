// 聊天记录的服务端全文搜索：首页搜索和会话里的「查找聊天记录」共用。
// 服务端每页最多 100 条，按 (time, chat_id, seq) 游标往更早翻；以前只取第一页，再早的搜不到。
import Observation
import QQBridgeKit
import QQBridgeProto
import SwiftUI

/// 聊天记录从哪里查：iOS 直接调 session.api，Mac 的两个页面经各自的 Service，测试里换成假的。
@MainActor
protocol MessageSearchSource {
  func page(query: String, filter: MessageSearchFilter, chatId: Int64, before: Qqbridge_V1_SearchCursor?, limit: Int) async throws -> Qqbridge_V1_SearchMessagesResponse
}

/// 组装 SearchMessages 请求的唯一一份（以前 iOS、Mac 侧栏、Mac 会话内查找各写一遍）。
enum MessageSearchRequest {
  /// 预设的会话（chatId ≠ 0）最后写入，用户筛选里的会话改不掉它。
  static func make(query: String, filter: MessageSearchFilter, chatId: Int64, before: Qqbridge_V1_SearchCursor?, limit: Int) -> Qqbridge_V1_SearchMessagesRequest {
    var req = Qqbridge_V1_SearchMessagesRequest()
    req.query = query
    filter.apply(to: &req)
    if chatId != 0 {
      req.chatID = chatId
      req.chatIds = []
      req.excludeChatIds = []
    }
    req.limit = UInt32(limit)
    if let before { req.before = before }
    return req
  }
}

struct SessionMessageSearchSource: MessageSearchSource {
  let session: Session
  func page(query: String, filter: MessageSearchFilter, chatId: Int64, before: Qqbridge_V1_SearchCursor?, limit: Int) async throws -> Qqbridge_V1_SearchMessagesResponse {
    let req = MessageSearchRequest.make(query: query, filter: filter, chatId: chatId, before: before, limit: limit)
    return try await session.api.messages.searchMessages(request: req, headers: session.api.headers).get()
  }
}

/// 聊天记录搜索的分页：iOS 全局搜索、iOS / Mac 会话内查找、Mac 侧栏共用这一份（2026-12-23 统一）。
/// 当前请求的 Task 存下来，新搜索、取消、重置时取消它；代次再挡一层，服务端不理取消时迟到的结果也不会落下。
@MainActor @Observable
final class MessageSearchPager {
  private(set) var results: [Qqbridge_V1_Message] = []
  /// 上一次真正查过的关键词（还没按搜索时不显示"未找到"）。
  private(set) var searched: String?
  private(set) var searching = false
  private(set) var loadingMore = false
  /// 首页失败（没有结果可显示）。
  private(set) var failed: String?
  /// 翻页失败：已有结果保留，游标不动，可以重试。
  private(set) var moreFailed: String?
  private(set) var next: Qqbridge_V1_SearchCursor?
  var hasMore: Bool { next != nil }

  /// 筛选（发送者、会话、时间、类型、排序）；改了之后由界面重新 search。
  var filter = MessageSearchFilter()
  /// 上一次真正查的筛选（结果对应的那一份）。
  private(set) var searchedFilter = MessageSearchFilter()

  @ObservationIgnored private let source: any MessageSearchSource
  @ObservationIgnored private let session: Session?
  /// 0 = 全部会话；否则是入口给的预设，请求一定带上，返回别的会话的结果丢掉。
  let chatId: Int64
  let pageSize: Int
  @ObservationIgnored private var generation = 0
  @ObservationIgnored private var seen = Set<String>()
  @ObservationIgnored private var task: Task<Void, Never>?
  /// 正在查（含防抖等待中）的关键词和筛选：还原最近搜索时，随后到的 onChange 不再重复发一次。
  @ObservationIgnored private var pending: (query: String, filter: MessageSearchFilter)?

  convenience init(session: Session, chatId: Int64 = 0, pageSize: Int = 100) {
    self.init(source: SessionMessageSearchSource(session: session), session: session, chatId: chatId, pageSize: pageSize)
  }

  init(source: any MessageSearchSource, session: Session? = nil, chatId: Int64 = 0, pageSize: Int = 100) {
    self.source = source
    self.session = session
    self.chatId = chatId
    self.pageSize = pageSize
  }
  deinit { task?.cancel() }

  /// 能不能搜：有关键词，或者在限定的会话里有筛选条件（服务端不带关键词时只在指定会话里查）。
  func canSearch(_ query: String) -> Bool {
    !Self.trim(query).isEmpty || filter.allowsEmptyQuery(chatId: chatId)
  }

  /// 结果是不是这次的关键词和筛选查出来的。
  func isCurrent(_ query: String) -> Bool {
    searched == Self.trim(query) && searchedFilter == filter
  }

  /// 结果已经是这次的，或者正在查这次的。
  func isCurrentOrPending(_ query: String) -> Bool {
    if isCurrent(query) { return true }
    guard searching, let pending else { return false }
    return pending.query == Self.trim(query) && pending.filter == filter
  }

  /// 查第一页并等它结束（iOS 界面在 Task 里调用）。
  func search(_ query: String) async {
    await start(query)?.value
  }

  /// 查第一页；debounce 不为空时先等一会儿（打字时自动搜），期间再调用会取消前一次。
  @discardableResult
  func start(_ query: String, debounce: Duration? = nil) -> Task<Void, Never>? {
    let q = Self.trim(query)
    guard canSearch(q) else { reset(); return nil }
    stop()
    let id = generation
    let shown = filter, used = requestFilter
    results = []
    next = nil
    seen = []
    failed = nil
    moreFailed = nil
    searching = true
    pending = (q, shown)
    let task = Task { [weak self] in
      if let debounce { try? await Task.sleep(for: debounce) }
      guard let self, !Task.isCancelled, self.generation == id else { return }
      do {
        let page = try await self.source.page(query: q, filter: used, chatId: self.chatId, before: nil, limit: self.pageSize)
        guard !Task.isCancelled, self.generation == id else { return }
        let fresh = self.accept(page.messages)
        self.results = fresh
        self.next = page.hasNext && !page.messages.isEmpty ? page.next : nil
        self.searched = q
        self.searchedFilter = shown
      } catch {
        guard !Task.isCancelled, self.generation == id else { return }
        self.results = []
        self.failed = LoadState.describe(error)
      }
      self.searching = false
      self.pending = nil
      self.task = nil
    }
    self.task = task
    return task
  }

  /// 列表滚到最后一条时调用。
  func loadMore() async {
    await startLoadMore()?.value
  }

  @discardableResult
  func startLoadMore() -> Task<Void, Never>? {
    guard let q = searched, let cursor = next, !loadingMore, !searching else { return nil }
    let id = generation
    let used = Self.request(searchedFilter, chatId: chatId)
    loadingMore = true
    moreFailed = nil
    let task = Task { [weak self] in
      guard let self else { return }
      do {
        let page = try await self.source.page(query: q, filter: used, chatId: self.chatId, before: cursor, limit: self.pageSize)
        guard !Task.isCancelled, self.generation == id else { return }
        self.results += self.accept(page.messages)
        if page.hasNext, page.next == cursor {
          // 游标没前进：再翻还是同一页。保留游标，让用户重试，不当作翻完了。
          self.moreFailed = "搜索未能继续，请重试"
        } else {
          self.next = page.hasNext && !page.messages.isEmpty ? page.next : nil
        }
      } catch {
        guard !Task.isCancelled, self.generation == id else { return }
        // 翻页失败不清空已有结果；保留游标，可以重试。
        self.moreFailed = LoadState.describe(error)
      }
      self.loadingMore = false
      self.task = nil
    }
    self.task = task
    return task
  }

  /// 停掉正在进行的请求，已有结果保留（离开页面时）。
  func stop() {
    generation += 1
    task?.cancel()
    task = nil
    pending = nil
    searching = false
    loadingMore = false
  }

  func reset() {
    stop()
    results = []
    searched = nil
    failed = nil
    moreFailed = nil
    next = nil
    seen = []
    searchedFilter = MessageSearchFilter()
  }

  private static func trim(_ q: String) -> String { q.trimmingCharacters(in: .whitespacesAndNewlines) }

  private var requestFilter: MessageSearchFilter { Self.request(filter, chatId: chatId) }

  /// 限定了会话时用户筛选里的会话不起作用（预设优先）。
  private static func request(_ filter: MessageSearchFilter, chatId: Int64) -> MessageSearchFilter {
    guard chatId != 0 else { return filter }
    var f = filter
    f.chats = []
    f.chatsMode = .only
    return f
  }

  /// 去重；限定会话时即使服务端返回了别的会话也不显示、不跳转。
  private func accept(_ messages: [Qqbridge_V1_Message]) -> [Qqbridge_V1_Message] {
    messages.filter { (chatId == 0 || $0.chatID == chatId) && seen.insert($0.searchKey).inserted }
  }

  /// 结果里显示的发送人：自己的显示「我」，群里优先群名片（消息里带的），再退到本地资料的名字和号码。
  func senderName(_ m: Qqbridge_V1_Message) -> String {
    guard let session else { return m.senderName.isEmpty ? String(m.senderID) : m.senderName }
    return Self.senderName(m, session: session)
  }

  /// Mac 侧栏搜索也用这一份（同一套「我 / 群名片 / 本地名字 / 号码」顺序）。
  static func senderName(_ m: Qqbridge_V1_Message, session: Session) -> String {
    // 灰色提示没有发送者（号码是 0）。
    if m.kind == .service { return "提示" }
    guard let d = try? session.store.dialog(chatId: m.chatID) else {
      return !m.senderName.isEmpty ? m.senderName : String(m.senderID)
    }
    if m.senderID == (try? session.store.selfUin(qqAccountId: d.qqAccountID)) { return "我" }
    if !m.senderName.isEmpty { return m.senderName }
    return (try? session.store.userName(qqAccountId: d.qqAccountID, userId: m.senderID)) ?? String(m.senderID)
  }
}

/// 搜索结果里高亮关键词：iOS / Mac 的会话内查找、全局搜索、Mac 侧栏共用（以前写了两份）。
enum SearchHighlight {
  /// 要高亮的词：按空格拆开，去掉服务端语法里的 OR 和「-词」（排除的词不会出现在结果里），C-15。
  static func terms(_ query: String) -> [String] {
    query.split(whereSeparator: { $0.isWhitespace }).map(String.init)
      .filter { $0 != "OR" && !$0.hasPrefix("-") }
      .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"()")) }
      .filter { !$0.isEmpty }
  }

  /// 文字里出现的每个关键词换上 font，color 不为 nil 时同时着色；base 是其余文字的颜色。
  static func apply(_ text: String, query: String?, font: Font, color: Color? = .accentColor, base: Color? = nil) -> AttributedString {
    var out = AttributedString(text)
    if let base { out.foregroundColor = base }
    guard let query else { return out }
    for term in terms(query) {
      var from = out.startIndex
      while from < out.endIndex, let r = out[from...].range(of: term, options: .caseInsensitive) {
        out[r].font = font
        if let color { out[r].foregroundColor = color }
        from = r.upperBound
      }
    }
    return out
  }
}

/// 会话里的查找：搜索页和聊天页共用（结果列表、聊天页底部的上一条 / 下一条）。
@MainActor @Observable
final class ChatSearchSession {
  let pager: MessageSearchPager
  var query = ""
  /// 正在聊天里看的那条结果（searchKey）；列表回来时滚到它。
  var current: String?
  /// 聊天页显示「上一条 / 下一条」。
  var navigating = false

  init(pager: MessageSearchPager) { self.pager = pager }

  var currentIndex: Int? { current.flatMap { key in pager.results.firstIndex { $0.searchKey == key } } }

  /// 往更早（older = true）或更新的一条；到了已加载结果的尽头先翻下一页。返回要跳的消息。
  func step(older: Bool) async -> Qqbridge_V1_Message? {
    guard let i = currentIndex else { return nil }
    // 列表默认最新在前：更早 = 往后；选了最早在前则相反。
    let forward = older != pager.searchedFilter.oldestFirst
    let j = forward ? i + 1 : i - 1
    if forward, j >= pager.results.count, pager.hasMore { await pager.loadMore() }
    guard pager.results.indices.contains(j) else { return nil }
    let m = pager.results[j]
    current = m.searchKey
    return m
  }

  func canStep(older: Bool) -> Bool {
    guard let i = currentIndex else { return false }
    let forward = older != pager.searchedFilter.oldestFirst
    return forward ? (i + 1 < pager.results.count || pager.hasMore) : i > 0
  }
}
