// 聊天记录搜索的筛选：发送者（只看 / 排除）、会话（全局搜索，只搜 / 排除）、时间范围、内容类型、排序。
// 首页搜索、会话里的查找、Mac 侧栏搜索和 Mac 会话检查器里的查找共用这一套（2026-11-08 用户要求）。
// 界面按「不加多余的说明文字，让布局自己说话」：一排胶囊，选了什么胶囊上就写什么。
import QQBridgeKit
import QQBridgeProto
import SwiftUI

struct SearchPerson: Hashable, Identifiable, Sendable, Codable {
  let id: Int64
  let name: String
}

struct SearchChat: Hashable, Identifiable, Sendable, Codable {
  let id: Int64
  let name: String
}

enum SearchKind: String, CaseIterable, Identifiable, Sendable, Codable {
  case photo, sticker, video, file, voice, link, mention
  var id: String { rawValue }
  var title: String {
    switch self {
    case .photo: "图片"
    case .sticker: "表情"
    case .video: "视频"
    case .file: "文件"
    case .voice: "语音"
    case .link: "链接"
    case .mention: "@我"
    }
  }
  var icon: String {
    switch self {
    case .photo: "photo"
    case .sticker: "face.smiling"
    case .video: "video"
    case .file: "doc"
    case .voice: "waveform"
    case .link: "link"
    case .mention: "at"
    }
  }
  /// 服务端的 MessageFlag 位（packages/domain/src/segments.ts）。
  var flags: UInt32 {
    switch self {
    case .photo: 1 << 0
    // 表情图片、商城表情、超级表情和只有小黄脸的消息（服务端 messageFlags，2026-12-22 补了后两种）。
    case .sticker: 1 << 7
    case .video: 1 << 1
    case .voice: 1 << 2
    case .file: 1 << 3
    case .link: 1 << 4
    case .mention: (1 << 5) | (1 << 6) | (1 << 8)
    }
  }
}

/// Codable：搜索记录连筛选一起存（SearchHistory，2026-12-23 用户确认）。
struct MessageSearchFilter: Equatable, Sendable, Codable {
  enum Mode: String, CaseIterable, Sendable, Codable { case only, exclude }
  var peopleMode = Mode.only
  var people: [SearchPerson] = []
  var chatsMode = Mode.only
  var chats: [SearchChat] = []
  /// 当地日期，含首尾两天。
  var since: Date?
  var until: Date?
  var kinds: Set<SearchKind> = []
  var oldestFirst = false

  var isEmpty: Bool { self == MessageSearchFilter() }
  /// 除了排序以外有没有筛选条件（没有关键词时至少要有一个）。
  var narrows: Bool { !people.isEmpty || !chats.isEmpty || since != nil || until != nil || !kinds.isEmpty }

  func apply(to req: inout Qqbridge_V1_SearchMessagesRequest) {
    let peopleIds = people.map(\.id)
    if peopleMode == .only { req.senderIds = peopleIds } else { req.excludeSenderIds = peopleIds }
    let chatIds = chats.map(\.id)
    if chatsMode == .only { req.chatIds = chatIds } else { req.excludeChatIds = chatIds }
    let calendar = Calendar.current
    if let since { req.since = Int64(calendar.startOfDay(for: since).timeIntervalSince1970) }
    if let until, let end = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: until)) {
      req.until = Int64(end.timeIntervalSince1970)
    }
    req.flagsAny = kinds.reduce(0) { $0 | $1.flags }
    req.oldestFirst = oldestFirst
  }

  /// 没有关键词时能不能搜：服务端只在限定了会话（最多 20 个）时允许，否则全表太慢。
  func allowsEmptyQuery(chatId: Int64) -> Bool {
    guard narrows || oldestFirst else { return false }
    return chatId != 0 || (chatsMode == .only && !chats.isEmpty && chats.count <= 20)
  }

  // MARK: 胶囊上的字

  var peopleLabel: String? {
    guard let first = people.first else { return nil }
    let names = people.count == 1 ? first.name : "\(first.name) 等 \(people.count) 人"
    return peopleMode == .exclude ? "排除 \(names)" : names
  }

  var chatsLabel: String? {
    guard let first = chats.first else { return nil }
    let names = chats.count == 1 ? first.name : "\(first.name) 等 \(chats.count) 个"
    return chatsMode == .exclude ? "排除 \(names)" : names
  }

  var dateLabel: String? {
    guard since != nil || until != nil else { return nil }
    let f = Date.FormatStyle(date: .abbreviated, time: .omitted).locale(Locale(identifier: "zh_CN"))
    let year = Calendar.current.component(.year, from: Date())
    func text(_ d: Date) -> String {
      Calendar.current.component(.year, from: d) == year
        ? d.formatted(.dateTime.month().day().locale(Locale(identifier: "zh_CN"))) : d.formatted(f)
    }
    switch (since, until) {
    case let (s?, u?) where Calendar.current.isDate(s, inSameDayAs: u): return text(s)
    case let (s?, u?): return "\(text(s)) – \(text(u))"
    case let (s?, nil): return "\(text(s)) 起"
    case let (nil, u?): return "\(text(u)) 前"
    default: return nil
    }
  }

  var kindsLabel: String? {
    guard !kinds.isEmpty else { return nil }
    return SearchKind.allCases.filter { kinds.contains($0) }.map(\.title).joined(separator: "、")
  }
}

/// 发送者候选从哪里来：会话里的查找（这个会话的成员）或全局搜索（好友）。由 SearchScope.filterScope 给出，存储页也直接用。
enum SearchFilterScope: Equatable {
  case chat(Int64)
  case global
}

/// 一排筛选胶囊（横向滚动），显示哪些按入口的 SearchScope.exposed。
struct SearchFilterBar: View {
  @Binding var filter: MessageSearchFilter
  let scope: SearchScope
  let session: Session
  @State private var picking: Sheet?

  enum Sheet: String, Identifiable {
    case people, chats, date
    var id: String { rawValue }
  }

  var body: some View {
    ScrollView(.horizontal, showsIndicators: false) {
      HStack(spacing: 8) {
        if scope.exposed.contains(.sender) {
          chip(filter.peopleLabel ?? "发送者", icon: "person", on: !filter.people.isEmpty) { picking = .people }
        }
        if scope.exposed.contains(.chats) {
          chip(filter.chatsLabel ?? "会话", icon: "bubble.left.and.bubble.right", on: !filter.chats.isEmpty) { picking = .chats }
        }
        if scope.exposed.contains(.date) {
          chip(filter.dateLabel ?? "时间", icon: "calendar", on: filter.since != nil || filter.until != nil) { picking = .date }
        }
        if scope.exposed.contains(.kind) { kindMenu }
        if scope.exposed.contains(.order) { orderMenu }
        if !filter.isEmpty {
          Button("清除筛选", systemImage: "xmark.circle.fill") { filter = MessageSearchFilter() }
            .labelStyle(.iconOnly)
            .foregroundStyle(.secondary)
            .buttonStyle(.plain)
        }
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 6)
    }
    #if targetEnvironment(macCatalyst)
    // 2026-12-22 用户反馈：Mac 上选了发送者 / 时间点「完成」筛选生效了但弹窗不关。Catalyst 里 .sheet 内的
    // 环境 dismiss 关不掉（和群文件、存储引用页同一个问题，lessons L7），改用窗口级呈现，由这里清掉 picking 收起。
    .background { MacFormPresenter(item: $picking) { which in sheet(which) } }
    #else
    .sheet(item: $picking) { which in sheet(which) }
    #endif
  }

  @ViewBuilder private func sheet(_ which: Sheet) -> some View {
    // 完成 / 取消都由所有者收起（清 picking），不只靠弹窗里的环境 dismiss。
    let close = { picking = nil }
    switch which {
    case .people:
      SearchPeoplePicker(session: session, scope: scope.filterScope, mode: filter.peopleMode, selected: filter.people, onCancel: close) { mode, people in
        filter.peopleMode = mode
        filter.people = people
        close()
      }
    case .chats:
      SearchChatsPicker(session: session, mode: filter.chatsMode, selected: filter.chats, onCancel: close) { mode, chats in
        filter.chatsMode = mode
        filter.chats = chats
        close()
      }
    case .date:
      SearchDatePicker(since: filter.since, until: filter.until, onCancel: close) { since, until in
        filter.since = since
        filter.until = until
        close()
      }
    }
  }

  private var kindMenu: some View {
    Menu {
      ForEach(SearchKind.allCases) { kind in
        Toggle(isOn: Binding(get: { filter.kinds.contains(kind) }, set: { on in
          if on { filter.kinds.insert(kind) } else { filter.kinds.remove(kind) }
        })) { Label(kind.title, systemImage: kind.icon) }
      }
    } label: {
      SearchChipLabel(text: filter.kindsLabel ?? "类型", icon: "square.grid.2x2", on: !filter.kinds.isEmpty, menu: true)
    }
    .menuActionDismissBehavior(.disabled)
  }

  private var orderMenu: some View {
    Menu {
      Picker("排序", selection: $filter.oldestFirst) {
        Label("最新在前", systemImage: "arrow.down").tag(false)
        Label("最早在前", systemImage: "arrow.up").tag(true)
      }
    } label: {
      SearchChipLabel(text: filter.oldestFirst ? "最早在前" : "最新在前", icon: "arrow.up.arrow.down", on: filter.oldestFirst, menu: true)
    }
  }

  private func chip(_ text: String, icon: String, on: Bool, action: @escaping () -> Void) -> some View {
    Button(action: action) { SearchChipLabel(text: text, icon: icon, on: on, menu: false) }
      .buttonStyle(.plain)
  }
}

struct SearchChipLabel: View {
  let text: String
  let icon: String
  let on: Bool
  let menu: Bool

  var body: some View {
    HStack(spacing: 4) {
      Image(systemName: icon).imageScale(.small)
      Text(text).lineLimit(1)
      if menu { Image(systemName: "chevron.down").imageScale(.small).font(.caption2.weight(.semibold)) }
    }
    .font(.subheadline)
    .padding(.horizontal, 12)
    .padding(.vertical, 6)
    .foregroundStyle(on ? Color.white : Color.primary)
    .background(Capsule().fill(on ? Color.accentColor : Color(uiColor: .secondarySystemFill)))
    .contentShape(Capsule())
  }
}

// MARK: - 选人

/// 发送者：会话里的查找列这个会话的人（群成员；私聊是对方和我），全局搜索列好友和我。可以直接输入号码。
struct SearchPeoplePicker: View {
  let session: Session
  let scope: SearchFilterScope
  @State var mode: MessageSearchFilter.Mode
  @State var selected: [SearchPerson]
  /// 取消：所有者收起（Mac 上环境 dismiss 关不掉窗口级弹窗）；nil 时用环境 dismiss。
  var onCancel: (() -> Void)? = nil
  let onDone: (MessageSearchFilter.Mode, [SearchPerson]) -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var candidates: [SearchPerson] = []
  @State private var query = ""
  @State private var loading = true
  /// 服务端找到的人（群成员、好友以外的人；名字支持拼音），和说明（「群名片」· 群名）。
  @State private var remote: [SearchPerson] = []
  @State private var details: [Int64: String] = [:]
  /// 头像：服务端结果带的直接用，其余显示到谁就要谁的（2026-11-13 用户反馈选人列表没有头像）。
  @State private var avatarShas: [Int64: String] = [:]
  @State private var avatars = AvatarBook()
  /// 只在这个群的成员里找（会话内搜索的群聊）；nil = 不限。
  @State private var groupId: Int64?

  init(session: Session, scope: SearchFilterScope, mode: MessageSearchFilter.Mode, selected: [SearchPerson],
       onCancel: (() -> Void)? = nil, onDone: @escaping (MessageSearchFilter.Mode, [SearchPerson]) -> Void) {
    self.session = session
    self.scope = scope
    _mode = State(initialValue: mode)
    _selected = State(initialValue: selected)
    self.onCancel = onCancel
    self.onDone = onDone
  }

  private var shown: [SearchPerson] {
    let q = query.trimmingCharacters(in: .whitespaces)
    let chosen = Set(selected.map(\.id))
    let rest = candidates.filter { !chosen.contains($0.id) }
    guard !q.isEmpty else { return rest }
    var hits = rest.filter { NameSearch.matches($0.name, q) || String($0.id).contains(q) }
    // 2026-11-13：本地只有好友（全局）或前 2000 个群成员（群聊），其余的人由服务端找，接在后面。
    let local = Set(hits.map(\.id))
    hits += remote.filter { !local.contains($0.id) && !chosen.contains($0.id) }
    if let number = Int64(q), number > 10000, !chosen.contains(number), !hits.contains(where: { $0.id == number }) {
      hits.insert(SearchPerson(id: number, name: String(number)), at: 0)
    }
    return hits
  }

  var body: some View {
    NavigationStack {
      List {
        Section {
          Picker("", selection: $mode) {
            Text("只看").tag(MessageSearchFilter.Mode.only)
            Text("排除").tag(MessageSearchFilter.Mode.exclude)
          }
          .pickerStyle(.segmented)
          .listRowBackground(Color.clear)
          .listRowInsets(EdgeInsets())
        }
        if !selected.isEmpty {
          Section {
            ForEach(selected) { p in row(p, on: true) }
          }
        }
        Section {
          ForEach(shown) { p in row(p, on: false) }
        }
      }
      .overlay { if loading && candidates.isEmpty { ProgressView() } }
      .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "名字、拼音或号码")
      .navigationTitle("发送者")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("取消") { cancel() } }
        ToolbarItem(placement: .confirmationAction) {
          Button("完成") { onDone(mode, selected); if onCancel == nil { dismiss() } }
        }
      }
    }
    .task { await load() }
    .task(id: query) { await searchRemote() }
  }

  private func cancel() {
    if let onCancel { onCancel() } else { dismiss() }
  }

  private func searchRemote() async {
    let q = query.trimmingCharacters(in: .whitespaces)
    guard !q.isEmpty else { remote = []; return }
    try? await Task.sleep(for: .milliseconds(250))
    guard !Task.isCancelled else { return }
    var req = Qqbridge_V1_SearchPeopleRequest()
    req.query = q
    req.limit = 50
    if let groupId { req.groupIds = [groupId] }
    guard let hits = try? await session.api.contacts.searchPeople(request: req, headers: session.api.headers).get().people,
          !Task.isCancelled else { return }
    remote = hits.map { SearchPerson(id: $0.userID, name: $0.name) }
    for h in hits {
      if !h.detail.isEmpty { details[h.userID] = h.detail }
      if !h.avatarSha256.isEmpty { avatarShas[h.userID] = h.avatarSha256 }
    }
  }

  private func row(_ p: SearchPerson, on: Bool) -> some View {
    Button {
      if on { selected.removeAll { $0.id == p.id } } else { selected.append(p) }
    } label: {
      HStack(spacing: 12) {
        AvatarView(sha256: avatarShas[p.id] ?? avatars.sha256[p.id], title: p.name, seed: p.id, size: 32)
          .onAppear { if avatarShas[p.id] == nil { avatars.want(p.id, session: session) } }
        VStack(alignment: .leading, spacing: 1) {
          Text(p.name).lineLimit(1).foregroundStyle(.primary)
          if let detail = details[p.id] { Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
        }
        Spacer()
        if on { Image(systemName: "checkmark").foregroundStyle(Color.accentColor).fontWeight(.semibold) }
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
  }

  private func load() async {
    defer { loading = false }
    switch scope {
    case .chat(let chatId):
      guard let d = try? session.store.dialog(chatId: chatId) else { return }
      let me = (try? session.store.selfUin(qqAccountId: d.qqAccountID)) ?? 0
      var list: [SearchPerson] = me != 0 ? [SearchPerson(id: me, name: "我")] : []
      if d.scene == .group {
        groupId = d.peerID
        var req = Qqbridge_V1_ListGroupMembersRequest()
        req.groupID = d.peerID
        req.limit = 2000
        let members = (try? await session.api.contacts.listGroupMembers(request: req, headers: session.api.headers).get().members) ?? []
        list += members.filter { $0.userID != me }.map { m in
          SearchPerson(id: m.userID, name: !m.card.isEmpty ? m.card : (!m.nickname.isEmpty ? m.nickname : String(m.userID)))
        }
      } else {
        let name = (try? session.store.userName(qqAccountId: d.qqAccountID, userId: d.peerID)) ?? String(d.peerID)
        list.append(SearchPerson(id: d.peerID, name: name))
      }
      candidates = list
    case .global:
      let friends = (try? session.store.peers(kind: .user, friendsOnly: true)) ?? []
      let me = (try? session.store.dialogItems(limit: 1).first).flatMap { item in try? session.store.selfUin(qqAccountId: item.dialog.qqAccountID) } ?? 0
      candidates = (me != 0 ? [SearchPerson(id: me, name: "我")] : [])
        + friends.map { SearchPerson(id: $0.peerID, name: !$0.remark.isEmpty ? $0.remark : (!$0.name.isEmpty ? $0.name : String($0.peerID))) }
    }
  }
}

// MARK: - 选会话

struct SearchChatsPicker: View {
  let session: Session
  @State var mode: MessageSearchFilter.Mode
  @State var selected: [SearchChat]
  var onCancel: (() -> Void)? = nil
  let onDone: (MessageSearchFilter.Mode, [SearchChat]) -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var dialogs: [DialogItem] = []
  @State private var query = ""

  init(session: Session, mode: MessageSearchFilter.Mode, selected: [SearchChat],
       onCancel: (() -> Void)? = nil, onDone: @escaping (MessageSearchFilter.Mode, [SearchChat]) -> Void) {
    self.session = session
    _mode = State(initialValue: mode)
    _selected = State(initialValue: selected)
    self.onCancel = onCancel
    self.onDone = onDone
  }

  private var shown: [DialogItem] {
    let chosen = Set(selected.map(\.id))
    let q = query.trimmingCharacters(in: .whitespaces)
    return dialogs.filter { d in
      !chosen.contains(d.id) && (q.isEmpty || d.matchesSearch(q))
    }
  }

  var body: some View {
    NavigationStack {
      List {
        Section {
          Picker("", selection: $mode) {
            Text("只搜").tag(MessageSearchFilter.Mode.only)
            Text("排除").tag(MessageSearchFilter.Mode.exclude)
          }
          .pickerStyle(.segmented)
          .listRowBackground(Color.clear)
          .listRowInsets(EdgeInsets())
        }
        if !selected.isEmpty {
          Section {
            ForEach(selected) { c in
              row(title: c.name, avatar: dialogs.first { $0.id == c.id }?.peer?.avatarSha256, seed: c.id, on: true) {
                selected.removeAll { $0.id == c.id }
              }
            }
          }
        }
        Section {
          ForEach(shown.prefix(200)) { d in
            row(title: d.title, avatar: d.peer?.avatarSha256, seed: d.dialog.peerID, on: false) {
              selected.append(SearchChat(id: d.id, name: d.title))
            }
          }
        }
      }
      .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "会话名或号码")
      .navigationTitle("会话")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("取消") { if let onCancel { onCancel() } else { dismiss() } } }
        ToolbarItem(placement: .confirmationAction) { Button("完成") { onDone(mode, selected); if onCancel == nil { dismiss() } } }
      }
    }
    .task { dialogs = (try? session.store.dialogItems(limit: 5000)) ?? [] }
  }

  private func row(title: String, avatar: String?, seed: Int64, on: Bool, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      HStack(spacing: 12) {
        AvatarView(sha256: avatar, title: title, seed: seed, size: 32)
        Text(title).lineLimit(1).foregroundStyle(.primary)
        Spacer()
        if on { Image(systemName: "checkmark").foregroundStyle(Color.accentColor).fontWeight(.semibold) }
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
  }
}

// MARK: - 时间范围

struct SearchDatePicker: View {
  var onCancel: (() -> Void)? = nil
  let onDone: (Date?, Date?) -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var since: Date
  @State private var until: Date
  @State private var hasSince: Bool
  @State private var hasUntil: Bool

  init(since: Date?, until: Date?, onCancel: (() -> Void)? = nil, onDone: @escaping (Date?, Date?) -> Void) {
    self.onCancel = onCancel
    self.onDone = onDone
    let today = Calendar.current.startOfDay(for: Date())
    _since = State(initialValue: since ?? Calendar.current.date(byAdding: .day, value: -6, to: today)!)
    _until = State(initialValue: until ?? today)
    _hasSince = State(initialValue: since != nil)
    _hasUntil = State(initialValue: until != nil)
  }

  private enum Preset: String, CaseIterable, Identifiable {
    case today = "今天", week = "最近 7 天", month = "最近 30 天", year = "今年"
    var id: String { rawValue }
  }

  var body: some View {
    NavigationStack {
      Form {
        Section {
          ForEach(Preset.allCases) { p in
            Button(p.rawValue) { apply(p) }
          }
        }
        Section {
          Toggle("开始", isOn: $hasSince.animation())
          if hasSince { DatePicker("开始", selection: $since, in: ...until, displayedComponents: .date).datePickerStyle(.graphical) }
          Toggle("结束", isOn: $hasUntil.animation())
          if hasUntil { DatePicker("结束", selection: $until, in: since..., displayedComponents: .date).datePickerStyle(.graphical) }
        }
        if hasSince || hasUntil {
          Section { Button("不限时间", role: .destructive) { finish(nil, nil) } }
        }
      }
      .navigationTitle("时间")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("取消") { if let onCancel { onCancel() } else { dismiss() } } }
        ToolbarItem(placement: .confirmationAction) {
          Button("完成") { finish(hasSince ? since : nil, hasUntil ? until : nil) }
        }
      }
    }
  }

  /// 交回结果；有所有者收起（onCancel 不为 nil，onDone 里会清掉呈现状态）时不再调环境 dismiss。
  private func finish(_ since: Date?, _ until: Date?) {
    onDone(since, until)
    if onCancel == nil { dismiss() }
  }

  private func apply(_ p: Preset) {
    let calendar = Calendar.current
    let today = calendar.startOfDay(for: Date())
    let start: Date
    switch p {
    case .today: start = today
    case .week: start = calendar.date(byAdding: .day, value: -6, to: today)!
    case .month: start = calendar.date(byAdding: .day, value: -29, to: today)!
    case .year: start = calendar.date(from: calendar.dateComponents([.year], from: today))!
    }
    finish(start, today)
  }
}
