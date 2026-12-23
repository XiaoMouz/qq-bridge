// 各个搜索入口的共用定义：搜什么（sections）、入口给的预设（会话 / 群）、用户能改的筛选、聊天记录什么时候搜。
// 2026-12-23 搜索统一：以前每个入口各写一套，防抖、上限、去重都不一样（docs 见 notes 搜索统一方案 D 节）。
import QQBridgeKit
import QQBridgeProto

enum SearchSection: Hashable, Sendable { case chats, contacts, members, messages }
enum SearchFilterField: Hashable, CaseIterable, Sendable { case sender, chats, date, kind, order }

/// 聊天记录什么时候查服务端。
enum MessageTrigger: Equatable, Sendable {
  /// 按回车才搜（会话内查找）。
  case onSubmit
  /// 停止输入后自动搜，回车立即搜（全局搜索，2026-12-23 用户确认 iOS 和 Mac 都这样）。
  case debounced(Duration)

  var debounce: Duration? {
    if case .debounced(let d) = self { return d }
    return nil
  }
}

struct SearchScope: Equatable, Sendable {
  var sections: Set<SearchSection>
  /// 预设：限定会话。请求一定带上，用户筛选改不掉。
  var chatId: Int64?
  /// 筛选条上显示哪些胶囊。
  var exposed: Set<SearchFilterField>
  var messageTrigger: MessageTrigger
  var pageSize = 100

  /// 全局搜索（iOS 搜索标签页、Mac 侧栏和窄栏搜索页）。Mac 侧栏每页 50 条（行更矮、翻得勤），见 MacSidebarSearchViewModel。
  static let global = SearchScope(sections: [.chats, .contacts, .members, .messages], chatId: nil,
                                  exposed: Set(SearchFilterField.allCases), messageTrigger: .debounced(.milliseconds(400)))

  /// 会话内查找：只搜这个会话的聊天记录，没有「会话」筛选。
  static func chat(_ chatId: Int64) -> SearchScope {
    SearchScope(sections: [.messages], chatId: chatId, exposed: [.sender, .date, .kind, .order], messageTrigger: .onSubmit)
  }

  /// 转发选会话：只按名字 / 号码找会话和没聊过的好友、群（用户确认保留后者），不搜聊天记录和群成员。
  static let forward = SearchScope(sections: [.chats, .contacts], chatId: nil, exposed: [], messageTrigger: .onSubmit)

  var searchesMessages: Bool { sections.contains(.messages) }

  /// 发送者候选从哪里来（会话内是这个会话的人，全局是好友）。
  var filterScope: SearchFilterScope {
    if let chatId { .chat(chatId) } else { .global }
  }

  func request(query: String, filter: MessageSearchFilter, before: Qqbridge_V1_SearchCursor? = nil) -> Qqbridge_V1_SearchMessagesRequest {
    MessageSearchRequest.make(query: query, filter: filter, chatId: chatId ?? 0, before: before, limit: pageSize)
  }
}

/// 「会话 / 联系人 / 群成员」三组结果的去重：iOS 全局搜索和 Mac 侧栏共用。
enum SearchMerge {
  /// 去重键：「1:QQ 号」「2:群号」（和 Qqbridge_V1_Peer.searchKey 一致）。
  static func key(isGroup: Bool, peerID: Int64) -> String { "\(isGroup ? 2 : 1):\(peerID)" }

  /// 联系人结果：去掉已经作为会话列出的。
  static func contacts(dialogs: [DialogItem], contacts: [Qqbridge_V1_Peer], query: String) -> [Qqbridge_V1_Peer] {
    let shown = Set(dialogs.map { key(isGroup: $0.isGroup, peerID: $0.dialog.peerID) })
    return contacts.filter { !shown.contains($0.searchKey) && $0.matchesSearch(query) }
  }

  /// 群成员结果：去掉已经作为会话、联系人列出的人。
  static func people(dialogs: [DialogItem], contacts: [Qqbridge_V1_Peer], hits: [Qqbridge_V1_PersonHit]) -> [Qqbridge_V1_PersonHit] {
    let shown = Set(dialogs.filter { !$0.isGroup }.map(\.dialog.peerID) + contacts.filter { $0.kind == .user }.map(\.peerID))
    var seen = Set<Int64>()
    return hits.filter { !shown.contains($0.userID) && seen.insert($0.userID).inserted }
  }
}

/// 服务端找人（群成员、好友以外的人，名字支持拼音）：全局搜索两端同样的防抖和上限。
enum PeopleSearch {
  static let debounce: Duration = .milliseconds(300)
  static let limit: UInt32 = 30

  static func request(_ query: String, groupId: Int64? = nil) -> Qqbridge_V1_SearchPeopleRequest {
    var req = Qqbridge_V1_SearchPeopleRequest()
    req.query = query
    req.limit = limit
    if let groupId { req.groupIds = [groupId] }
    return req
  }
}
