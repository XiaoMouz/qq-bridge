import Foundation
import Observation
import QQBridgeKit
import QQBridgeProto

/// 会话来源只读接口：与会话列表共用同一份观察结果，搜索不再另开一条数据库观察。
@MainActor
protocol MacDialogSource: AnyObject {
  var items: [DialogItem] { get }
}
extension MacDialogsViewModel: MacDialogSource {}

/// 消息分区的侧栏搜索：会话/联系人即时匹配，聊天记录在停止输入约 400 毫秒后查询服务端、回车立即查（和 iOS 同一个 SearchScope.global）。
/// 聊天记录的分页、取消和代次隔离交给共用的 MessageSearchPager（2026-12-23 统一）；打开联系人只接受最新一次选择。
@MainActor
@Observable
final class MacSidebarSearchViewModel {
  enum ResultID: Hashable {
    case dialog(Int64), contact(String), message(String), person(Int64)
  }
  struct Result: Identifiable, Equatable {
    let id: ResultID
    let title: String
    let subtitle: String
    var trailing: String? = nil
    var avatar: MacAvatar? = nil
    var busy = false
    var subtitleLines = 1
    /// 副标题里要高亮的搜索词（聊天记录结果）。
    var highlight: String? = nil
    /// 带图片 / 视频 / 语音 / 表情的聊天记录：行里显示预览（SearchResultMedia），点预览直接看 / 播。
    var media: Qqbridge_V1_Message? = nil
  }
  struct Group: Equatable {
    let title: String
    let results: [Result]
  }

  private(set) var term = ""
  var messages: [Qqbridge_V1_Message] { pager.results }
  var isLoading: Bool { pager.searching }
  /// 聊天记录的筛选（发送者、会话、时间、类型、排序），和 iOS 共用。
  var filter: MessageSearchFilter { pager.filter }
  /// 更早的结果（滚到底继续翻）。
  var next: Qqbridge_V1_SearchCursor? { pager.next }
  var isLoadingMore: Bool { pager.loadingMore }
  /// 翻页失败：以前 try? 吞掉了、也没有重试入口（C-9）；现在保留已有结果，结果末尾给重试。
  var moreError: String? { pager.moreFailed }
  private var searchError: String? { pager.failed }
  private var contactError: String?
  private var failedContact: Qqbridge_V1_Peer?
  private(set) var selected: ResultID?
  /// 选择结果后交给协调器的导航意图。
  @ObservationIgnored var route: ((MacSidebarRoute) -> Void)?
  /// 最近搜索：回车和打开结果时记下关键词和筛选；nil（测试）时不记。
  @ObservationIgnored var history: SearchHistory?

  @ObservationIgnored private let service: any MacSearchService
  @ObservationIgnored private weak var dialogSource: (any MacDialogSource)?
  @ObservationIgnored private let opening = MacChatOpenRequest()
  @ObservationIgnored private let pager: MessageSearchPager
  private var contacts: [Qqbridge_V1_Peer] = []
  /// 服务端找到的群成员等（2026-11-13 用户要求搜索包含群里的人）；失败不报错，只是没有这一组。
  private var people: [Qqbridge_V1_PersonHit] = []
  /// 搜索词变化时记下的会话顺序：结果显示期间有新消息也不重排「会话」组（见 StableOrder）。
  private var dialogOrder: [Int64]?
  @ObservationIgnored private var peopleTask: Task<Void, Never>?
  // 忙碌状态直接读取请求状态机，避免请求取消已结束、行里却仍留着第二份 loading 标记。
  private var openingKey: String? { opening.peerKey }
  let avatars = AvatarBook()

  init(service: any MacSearchService, dialogs: any MacDialogSource) {
    self.service = service
    self.dialogSource = dialogs
    pager = MessageSearchPager(source: MacSidebarMessageSource(service: service), pageSize: 50)
  }
  deinit {
    peopleTask?.cancel()
  }

  // MARK: 意图

  func update(query: String) {
    let next = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard next != term else { return }
    run(next)
  }

  /// 搜索框里按回车：不等防抖，立即查聊天记录。
  func submit() {
    guard isActive else { return }
    recordHistory()
    run(term, force: true)
  }

  /// 点了一条最近搜索：关键词和筛选一起还原，立即搜。界面随后把搜索框改成同一个词，update(query:) 不会再搜一次。
  func restore(_ entry: SearchHistoryEntry) {
    pager.filter = entry.filter
    history?.record(.global, query: entry.query, filter: entry.filter)
    run(entry.query, force: true)
  }

  private func recordHistory() { history?.record(.global, query: term, filter: filter) }

  func update(filter: MessageSearchFilter) {
    guard filter != self.filter else { return }
    pager.filter = filter
    run(term, force: true)
  }

  /// 搜索栏是不是在用（有关键词或筛选）：侧栏据此显示搜索结果而不是会话列表。
  var isActive: Bool { !term.isEmpty || !filter.isEmpty }

  /// 最后一条聊天记录出现时翻下一页。
  func loadMore() {
    guard moreError == nil else { return }
    pager.startLoadMore()
  }

  /// 翻页失败后点「重试加载更多」。
  func retryMore() { pager.startLoadMore() }

  func retry() {
    guard openingKey == nil else { return }
    if let failedContact { open(failedContact) }
    else if searchError != nil { run(term) }
  }

  func cancel() { run("") }

  /// 只放弃正在等待的“打开联系人”请求，保留查询词、已有结果与选中项。
  /// 离开消息分区、或由别处（会话列表、通知、联系人）打开会话时调用：
  /// MacChatOpenRequest 换代后，早先请求即使稍后返回也不会再发出路由，离开后再回来同样如此。
  func cancelPendingOpen() { cancelOpening() }

  func select(_ id: ResultID?) {
    selected = id
    guard let id else { return }
    recordHistory()
    switch id {
    case .dialog(let chat):
      guard matchedDialogs.contains(where: { $0.id == chat }) else { return }
      cancelOpening()
      route?(.chat(chat))
    case .contact(let key):
      guard let peer = matchedPeople.first(where: { MacPeerPresentation.key($0) == key }) else { return }
      open(peer)
    case .message(let key):
      guard let message = messages.first(where: { MacMessagePresentation.key($0) == key }) else { return }
      cancelOpening()
      route?(.message(chatId: message.chatID, seq: message.seq))
    case .person(let user):
      guard otherPeople.contains(where: { $0.userID == user }) else { return }
      cancelOpening()
      route?(.profile(userId: user))
    }
  }

  func rowAppeared(_ id: ResultID) {
    if case .message(let key) = id, key == messages.last.map(MacMessagePresentation.key) { loadMore() }
    wantAvatar(for: id)
  }

  func wantAvatar(for id: ResultID) {
    if case .person(let user) = id, let hit = people.first(where: { $0.userID == user }), hit.avatarSha256.isEmpty {
      var peer = Qqbridge_V1_Peer(); peer.kind = .user; peer.peerID = user
      service.requestAvatar(for: peer, in: avatars)
      return
    }
    guard case .contact(let key) = id, let peer = contacts.first(where: { MacPeerPresentation.key($0) == key }),
          peer.avatarSha256.isEmpty else { return }
    service.requestAvatar(for: peer, in: avatars)
  }

  // MARK: 输出

  var hasResults: Bool { !groups.isEmpty }
  // 本地联系人可以在历史搜索仍挂起时打开。两种失败分别保留，重试不串到另一个请求。
  var error: String? { contactError ?? searchError }
  var retryTitle: String { failedContact == nil ? "重试搜索" : "重新打开会话" }
  var canRetry: Bool { error != nil && openingKey == nil }
  var showsEmptyState: Bool { isActive && !isLoading && error == nil && groups.isEmpty && (!term.isEmpty || filter.allowsEmptyQuery(chatId: 0)) }
  /// 只有筛选、没有关键词时的空结果文案和其他入口一致（C-11）。
  var emptyStateIsFilterOnly: Bool { term.isEmpty }

  var groups: [Group] {
    guard isActive else { return [] }
    var groups: [Group] = []
    let dialogs = matchedDialogs.prefix(20).map { item in
      Result(id: .dialog(item.id), title: item.title,
             subtitle: "\(item.isGroup ? "群" : "QQ") \(String(item.dialog.peerID))",
             avatar: MacAvatar(sha256: item.peer?.avatarSha256, title: item.title, seed: item.dialog.peerID))
    }
    if !dialogs.isEmpty { groups.append(Group(title: "会话", results: dialogs)) }
    let people = matchedPeople.prefix(20).map { peer in
      let name = MacPeerPresentation.name(peer)
      let key = MacPeerPresentation.key(peer)
      let sha = peer.avatarSha256.isEmpty
        ? (peer.kind == .group ? avatars.groupSha256[peer.peerID] : avatars.sha256[peer.peerID])
        : peer.avatarSha256
      return Result(id: .contact(key), title: name, subtitle: MacPeerPresentation.searchSubtitle(peer),
                    avatar: MacAvatar(sha256: sha, title: name, seed: peer.peerID), busy: openingKey == key)
    }
    if !people.isEmpty { groups.append(Group(title: "联系人", results: people)) }
    let members = otherPeople.prefix(20).map { hit in
      Result(id: .person(hit.userID), title: hit.name, subtitle: hit.detail.isEmpty ? "QQ \(String(hit.userID))" : hit.detail,
             avatar: MacAvatar(sha256: hit.avatarSha256.isEmpty ? avatars.sha256[hit.userID] : hit.avatarSha256, title: hit.name, seed: hit.userID))
    }
    if !members.isEmpty { groups.append(Group(title: "群成员", results: members)) }
    let chats = Dictionary((dialogSource?.items ?? []).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    // 2026-10-17 实机：以前只有会话名和正文，看不出是谁说的；补上发送人、会话头像和关键词高亮（和 iOS 搜索一致）。
    let found = messages.map { message in
      let chat = chats[message.chatID]
      let title = chat?.title ?? "会话"
      let hasMedia = !SearchResultMedia.items(message).isEmpty
      // 只有媒体的消息有了预览就不再写「[图片]」，只留发送人。
      let preview = hasMedia && SearchResultMedia.isMediaOnly(message) ? "" : Format.preview(message)
      return Result(id: .message(MacMessagePresentation.key(message)), title: title,
                    subtitle: "\(service.senderName(message))：\(preview)",
                    trailing: Format.listTime(message.time),
                    avatar: MacAvatar(sha256: chat?.peer?.avatarSha256, title: title, seed: chat?.dialog.peerID ?? message.chatID),
                    subtitleLines: 3, highlight: (pager.searched ?? "").isEmpty ? nil : pager.searched, media: hasMedia ? message : nil)
    }
    if !found.isEmpty { groups.append(Group(title: "聊天记录", results: found)) }
    return groups
  }

  // MARK: 内部

  private var matchedDialogs: [DialogItem] {
    guard !term.isEmpty else { return [] }
    let hits = (dialogSource?.items ?? []).filter { $0.matchesSearch(term) }
    return StableOrder.merge(order: dialogOrder, latest: hits).items
  }

  private var matchedPeople: [Qqbridge_V1_Peer] {
    guard !term.isEmpty else { return [] }
    return SearchMerge.contacts(dialogs: matchedDialogs, contacts: contacts, query: term)
  }

  /// 群成员结果：去掉已经作为会话、联系人列出来的人。
  private var otherPeople: [Qqbridge_V1_PersonHit] {
    guard !term.isEmpty else { return [] }
    return SearchMerge.people(dialogs: matchedDialogs, contacts: matchedPeople, hits: people)
  }

  private func run(_ next: String, force: Bool = false) {
    if next != term || next.isEmpty {
      dialogOrder = next.isEmpty ? nil : dialogSource?.items.map(\.id)
      peopleTask?.cancel()
      people = []
      if !next.isEmpty {
        peopleTask = Task { [weak self, service] in
          try? await Task.sleep(for: PeopleSearch.debounce)
          guard !Task.isCancelled, let hits = try? await service.searchPeople(next), !Task.isCancelled,
                let self, self.term == next else { return }
          self.people = hits
        }
      }
    }
    cancelOpening()
    term = next
    selected = nil
    contacts = next.isEmpty ? [] : service.localContacts()
    // 不能搜时 start 自己会 reset（清掉旧结果和错误）。
    pager.start(next, debounce: force ? nil : SearchScope.global.messageTrigger.debounce)
  }

  private func open(_ peer: Qqbridge_V1_Peer) {
    contactError = nil
    failedContact = nil
    let key = MacPeerPresentation.key(peer)
    let service = service
    opening.start(peerKey: key) {
      try await service.openChat(with: peer)
    } opened: { [weak self] chat in
      self?.route?(.chat(chat))
    } failed: { [weak self] failure in
      self?.failedContact = peer
      self?.contactError = LoadState.describe(failure)
    }
  }

  private func cancelOpening() {
    opening.cancel()
    contactError = nil
    failedContact = nil
  }
}

/// 把侧栏的 MacSearchService 接到共用分页器上（每页 50 条，保持原来的侧栏行为）。
private struct MacSidebarMessageSource: MessageSearchSource {
  let service: any MacSearchService
  func page(query: String, filter: MessageSearchFilter, chatId: Int64, before: Qqbridge_V1_SearchCursor?, limit: Int) async throws -> Qqbridge_V1_SearchMessagesResponse {
    try await service.searchMessages(query, filter: filter, before: before, limit: limit)
  }
}
