import QQBridgeKit
import QQBridgeProto
import SwiftUI

// MARK: - 搜索：会话（本地按名字、备注、号码即时筛选）+ 聊天记录（服务端全文搜索，停止输入约 400ms 后自动搜，回车立即搜）

struct SearchView: View {
  let session: Session
  var focusRequest: UUID? = nil
  #if targetEnvironment(macCatalyst)
  @FocusState private var searchFocused: Bool
  #endif
  @Environment(AppModel.self) private var model
  #if DEBUG
  // 调试：模拟器里系统搜索栏收不到注入的按键，启动时用环境变量 QQB_SEARCH 预填搜索词。
  @State private var query = ProcessInfo.processInfo.environment["QQB_SEARCH"] ?? ""
  #else
  @State private var query = ""
  #endif
  @State private var dialogs: [DialogItem] = []
  /// 搜索词变化时记下的会话顺序：结果显示期间有新消息也不重排「会话」组（见 StableOrder）。
  @State private var dialogOrder: [Int64]?
  /// 本地缓存的全部好友和群（还没聊过的也能搜到备注、昵称）。
  @State private var contacts: [Qqbridge_V1_Peer] = []
  @State private var avatars = AvatarBook()
  /// 服务端找到的群成员等（好友、会话以外的人，名字支持拼音）。2026-11-13 用户要求搜索包含群里的人。
  @State private var members: [Qqbridge_V1_PersonHit] = []
  @State private var path = NavigationPath()
  @State private var pager: MessageSearchPager
  /// 聊天记录结果里的语音共用一个播放器；没有缩略图的媒体攒一起向服务端要。
  @State private var voice = VoicePlayer()
  @State private var requester = MediaRequester()

  init(session: Session, focusRequest: UUID? = nil) {
    self.session = session
    self.focusRequest = focusRequest
    _pager = State(initialValue: MessageSearchPager(session: session, pageSize: SearchScope.global.pageSize))
  }

  var body: some View {
    NavigationStack(path: $path) {
      List {
        let matches = matchedDialogs
        let people = matchedContacts
        if query.isEmpty, pager.filter.isEmpty {
          RecentSearchesSection(history: model.searchHistory, key: .global, pick: restore)
        }
        if !matches.isEmpty {
          Section("会话") {
            ForEach(matches.prefix(20)) { item in
              SearchChatLink(chatId: item.id) {
                HStack(spacing: 12) {
                  AvatarView(sha256: item.peer?.avatarSha256, title: item.title, seed: item.dialog.peerID, size: 40)
                  VStack(alignment: .leading, spacing: 2) {
                    Text(item.title).lineLimit(1)
                    Text(item.isGroup ? "群 \(String(item.dialog.peerID))" : "QQ \(String(item.dialog.peerID))")
                      .font(.caption).foregroundStyle(.secondary)
                  }
                }
              }
            }
          }
        }
        if !people.isEmpty {
          Section("联系人") {
            ForEach(people.prefix(20), id: \.searchKey) { p in
              Button { Task { await open(p) } } label: {
                HStack(spacing: 12) {
                  // 本地资料里常没有头像（只有聊过的人才有）：显示到时向服务端要。
                  AvatarView(sha256: !p.avatarSha256.isEmpty ? p.avatarSha256 : (p.kind == .group ? avatars.groupSha256[p.peerID] : avatars.sha256[p.peerID]),
                             title: Self.name(p), seed: p.peerID, size: 40)
                    .onAppear {
                      guard p.avatarSha256.isEmpty else { return }
                      if p.kind == .group { avatars.wantGroup(p.peerID, session: session) } else { avatars.want(p.peerID, session: session) }
                    }
                  VStack(alignment: .leading, spacing: 2) {
                    Text(Self.name(p)).lineLimit(1).foregroundStyle(.primary)
                    Text(p.kind == .group ? "群 \(String(p.peerID))" : (!p.remark.isEmpty && !p.name.isEmpty ? "\(p.name) · QQ \(String(p.peerID))" : "QQ \(String(p.peerID))"))
                      .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                  }
                }
              }
            }
          }
        }
        let others = otherPeople
        if !others.isEmpty {
          Section("群成员") {
            ForEach(others.prefix(20), id: \.userID) { p in
              NavigationLink(value: SearchProfileRoute(userId: p.userID, groupId: p.groupID)) {
                HStack(spacing: 12) {
                  AvatarView(sha256: !p.avatarSha256.isEmpty ? p.avatarSha256 : avatars.sha256[p.userID], title: p.name, seed: p.userID, size: 40)
                    .onAppear { if p.avatarSha256.isEmpty { avatars.want(p.userID, session: session) } }
                  VStack(alignment: .leading, spacing: 2) {
                    Text(p.name).lineLimit(1).foregroundStyle(.primary)
                    Text(p.detail.isEmpty ? "QQ \(String(p.userID))" : p.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                  }
                }
              }
            }
          }
        }
        if !pager.results.isEmpty {
          Section("聊天记录") {
            ForEach(pager.results, id: \.searchKey) { m in
              // 不用 SearchChatLink 包住整行：点媒体看 / 播，点其他地方才跳到消息（2026-12-22 用户要求）。
              VStack(alignment: .leading, spacing: 4) {
                HStack {
                  Text(chatTitle(m.chatID)).font(.subheadline.bold()).lineLimit(1)
                  Spacer()
                  Text(Format.listTime(m.time)).font(.caption).foregroundStyle(.secondary)
                }
                Text(resultLine(m)).font(.subheadline).lineLimit(3)
                if !SearchResultMedia.items(m).isEmpty {
                  SearchResultMedia(message: m, session: session, voice: voice, requester: requester)
                }
              }
              .frame(maxWidth: .infinity, alignment: .leading)
              .modifier(SearchResultTap(label: "跳到这条消息") { openResult(m) })
              .onAppear { if m.searchKey == pager.results.last?.searchKey { Task { await pager.loadMore() } } }
            }
            if pager.hasMore || pager.loadingMore {
              SearchMoreRow(loading: pager.loadingMore, failed: pager.moreFailed) { Task { await pager.loadMore() } }
            }
          }
        } else if pager.searching, !matches.isEmpty || !people.isEmpty {
          // 名字结果已经在上面了，聊天记录还在查：只在这一组里转圈，不盖住整个列表。
          Section("聊天记录") { HStack { Spacer(); ProgressView(); Spacer() } }
        } else if let failed = pager.failed, pager.canSearch(query) {
          Section("聊天记录") {
            Button { Task { await search() } } label: {
              Label("搜索失败：\(failed)，点此重试", systemImage: "exclamationmark.triangle")
            }
          }
        }
      }
      .listStyle(.insetGrouped)
      // 筛选条贴着搜索框放在列表外：放在列表里时上下是分组间距，随下面有没有「会话」等组头变大变小
      // （2026-11-08 用户截图：离搜索框太远、各情况间距不一）。
      .safeAreaInset(edge: .top, spacing: 0) {
        if !query.isEmpty || !pager.filter.isEmpty {
          SearchFilterBar(filter: Bindable(pager).filter, scope: .global, session: session)
            // 导航栏搜索框下面本来就留了空，筛选条自己的上边距收掉一些，上下看起来一样。
            .padding(.top, -8)
        }
      }
      .contentMargins(.top, 8, for: .scrollContent)
      .navigationTitle("搜索")
      .navigationDestination(for: Int64.self) { ChatScreen(session: session, chatId: $0) }
      .navigationDestination(for: MessageJump.self) { ChatScreen(session: session, chatId: $0.chatId, openAt: $0.seq) }
      .navigationDestination(for: SearchProfileRoute.self) {
        UserProfileView(session: session, userId: $0.userId, groupMember: nil, viaGroupId: $0.groupId)
      }
      .task(id: query) { await searchMembers() }
      .searchable(text: $query, prompt: "搜索会话和聊天记录")
      #if targetEnvironment(macCatalyst)
      .searchFocused($searchFocused)
      .onAppear { searchFocused = true }
      .onChange(of: focusRequest) { _, _ in searchFocused = true }
      .onDisappear { searchFocused = false }
      #endif
      .onSubmit(of: .search) {
        recordHistory()
        Task { await search() }
      }
      .onChange(of: query) { _, q in
        dialogOrder = dialogs.map(\.id)
        // 打字停顿后自动搜聊天记录（2026-12-23 用户确认，和 Mac 同一个 SearchScope.global.messageTrigger）。
        // 刚从最近搜索还原的已经在查，不再等防抖重来一次。
        guard !pager.isCurrentOrPending(q) else { return }
        pager.start(q, debounce: SearchScope.global.messageTrigger.debounce)
      }
      .onChange(of: pager.filter) { _, _ in
        // 改筛选立即重搜（不能搜时 start 自己清空）。
        guard !pager.isCurrentOrPending(query) else { return }
        pager.start(query)
      }
      // 点开了结果（会话、聊天记录、群成员都推入这个导航栈）：记一次搜索。打字停顿自动搜到的不记，免得记下半个词。
      .onChange(of: path.count) { old, new in if new > old { recordHistory() } }
      .overlay {
        SearchStatusOverlay(pager: pager, query: query, hasNames: hasNames, retry: { Task { await search() } })
      }
      .task {
        contacts = ((try? session.store.peers(kind: .user, friendsOnly: true)) ?? []) + ((try? session.store.peers(kind: .group)) ?? [])
        do {
          for try await list in session.store.observeDialogs(limit: 5000) {
            dialogs = list
            // 搜索词先于会话列表到（预填搜索词）时，第一次拿到会话再记顺序。
            if dialogOrder?.isEmpty == true { dialogOrder = list.map(\.id) }
          }
        } catch {}
      }
    }
  }

  private var matchedDialogs: [DialogItem] {
    let q = query.trimmingCharacters(in: .whitespaces)
    guard !q.isEmpty else { return [] }
    let hits = dialogs.filter { $0.matchesSearch(q) }
    return StableOrder.merge(order: dialogOrder, latest: hits).items
  }

  /// 已经在"会话"里出现的就不重复列出。
  private var matchedContacts: [Qqbridge_V1_Peer] {
    let q = query.trimmingCharacters(in: .whitespaces)
    guard !q.isEmpty else { return [] }
    return SearchMerge.contacts(dialogs: matchedDialogs, contacts: contacts, query: q)
  }

  /// 群成员结果：去掉已经作为会话、联系人列出来的人。
  private var otherPeople: [Qqbridge_V1_PersonHit] {
    guard !query.trimmingCharacters(in: .whitespaces).isEmpty else { return [] }
    return SearchMerge.people(dialogs: matchedDialogs, contacts: matchedContacts, hits: members)
  }

  private var hasNames: Bool { !matchedDialogs.isEmpty || !matchedContacts.isEmpty || !otherPeople.isEmpty }

  private func searchMembers() async {
    let q = query.trimmingCharacters(in: .whitespaces)
    guard !q.isEmpty else { members = []; return }
    try? await Task.sleep(for: PeopleSearch.debounce)
    guard !Task.isCancelled else { return }
    guard let hits = try? await session.api.contacts.searchPeople(request: PeopleSearch.request(q), headers: session.api.headers).get().people,
          !Task.isCancelled else { return }
    members = hits
  }

  static func name(_ p: Qqbridge_V1_Peer) -> String {
    !p.remark.isEmpty ? p.remark : (!p.name.isEmpty ? p.name : String(p.peerID))
  }

  private func open(_ p: Qqbridge_V1_Peer) async {
    recordHistory()
    guard let id = try? await DialogActions.openChat(session, scene: p.kind == .group ? .group : .friend, peerId: p.peerID) else { return }
    #if targetEnvironment(macCatalyst)
    model.pendingChat = id
    #else
    path.append(id)
    #endif
  }

  private func chatTitle(_ chatId: Int64) -> String {
    dialogs.first { $0.id == chatId }?.title ?? "会话 \(chatId)"
  }

  private func search() async { await pager.search(query) }

  private func recordHistory() {
    model.searchHistory.record(.global, query: query, filter: pager.filter)
  }

  /// 点了一条最近搜索：关键词和筛选一起还原，立即搜。
  private func restore(_ entry: SearchHistoryEntry) {
    pager.filter = entry.filter
    query = entry.query
    model.searchHistory.record(.global, query: entry.query, filter: entry.filter)
    pager.start(entry.query)
  }

  /// 「发送人：正文」，正文里的关键词高亮（以前全局搜索没有高亮，另外三处有，C-6）。
  private func resultLine(_ m: Qqbridge_V1_Message) -> AttributedString {
    var sender = AttributedString(pager.senderName(m) + "：")
    sender.foregroundColor = .primary
    let body = SearchHighlight.apply(SearchResultMedia.isMediaOnly(m) ? "" : Format.preview(m), query: pager.searched,
                                     font: .subheadline.bold(), base: .secondary)
    return sender + body
  }

  /// 打开聊天记录结果所在的那条消息（和 SearchChatLink 带 seq 时一样）。
  private func openResult(_ m: Qqbridge_V1_Message) {
    voice.stop()
    recordHistory()
    #if targetEnvironment(macCatalyst)
    model.openMessage(chatId: m.chatID, seq: m.seq)
    model.pendingChat = m.chatID
    #else
    // 不用 openMessage：它会切到消息标签页；这里在搜索自己的导航栈里打开，返回回到结果。
    // 要跳的消息随路由带给聊天页，不发 model.messageJump：消息标签页里开着同一个会话时会被那边先收下。
    path.append(MessageJump(chatId: m.chatID, seq: m.seq))
    #endif
  }
}

/// 全局搜索的加载、失败、无结果状态（单独一个 View，SearchView 的 body 已经很长，L5）。
private struct SearchStatusOverlay: View {
  let pager: MessageSearchPager
  let query: String
  /// 会话、联系人、群成员里有没有结果（有就不盖住列表）。
  let hasNames: Bool
  let retry: () -> Void

  var body: some View {
    if pager.searching, !hasNames {
      ProgressView()
    } else if pager.searching {
      EmptyView()
    } else if let failed = pager.failed, !hasNames {
      // 首页失败以前什么都不显示，只剩「在聊天记录里搜索」按钮（C-8）。
      ContentUnavailableView {
        Label("搜索失败", systemImage: "exclamationmark.triangle")
      } description: { Text(failed) } actions: {
        Button("重试", action: retry)
      }
    } else if pager.searched != nil, pager.results.isEmpty, !hasNames {
      if query.isEmpty { ContentUnavailableView("没有符合筛选的消息", systemImage: "line.3.horizontal.decrease.circle") }
      else { ContentUnavailableView.search(text: query) }
    }
  }
}

extension Qqbridge_V1_Message {
  var searchKey: String { "\(chatID):\(seq)" }
}

/// 搜索结果里的人：打开资料（从群里找到的带上群，发起私聊时走群临时会话）。
struct SearchProfileRoute: Hashable {
  let userId: Int64
  let groupId: Int64
}

extension Qqbridge_V1_Peer {
  var searchKey: String { "\(kind == .group ? 2 : 1):\(peerID)" }
}

/// Search results open in the Mac workspace's detail column, preserving the iOS stack.
private struct SearchChatLink<Label: View>: View {
  let chatId: Int64
  var seq: Int64? = nil
  var path: Binding<NavigationPath>? = nil
  @ViewBuilder var label: () -> Label
  @Environment(AppModel.self) private var model
  var body: some View {
    #if targetEnvironment(macCatalyst)
    Button {
      if let seq { model.openMessage(chatId: chatId, seq: seq) }
      model.pendingChat = chatId
    } label: { label() }
    .buttonStyle(.plain)
    #else
    if let seq, let path {
      // 以前 iPhone 上只推入会话页、没带 seq，聊天记录结果点进去停在最新处。
      // 不用 openMessage：它会切到消息标签页；这里在搜索自己的导航栈里打开，要跳的消息随路由带给聊天页。
      Button {
        path.wrappedValue.append(MessageJump(chatId: chatId, seq: seq))
      } label: { label() }
      .tint(.primary)
    } else {
      NavigationLink(value: chatId, label: label)
    }
    #endif
  }
}
