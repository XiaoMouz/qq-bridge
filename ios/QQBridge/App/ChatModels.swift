// 聊天页的状态与动作：输入框（文字、@ 的人、回复的消息）、群成员（群名片、@ 选人用）、成员头像、语音播放。
import AVFoundation
import Observation
import QQBridgeKit
import QQBridgeProto
import SwiftUI
import UniformTypeIdentifiers

/// 输入框：文字里插入的 "@名字 " 和 "[表情名]" 按插入顺序记下来，发送时拆成 @ 段、表情段。
@MainActor
@Observable
final class Composer {
  var text = ""
  /// 插入过的 @ 和表情：显示用的文字 + 发送用的消息段。
  private var tokens: [(text: String, segment: Qqbridge_V1_OutgoingSegment)] = []
  var replyTo: Qqbridge_V1_Message?
  /// 刚输入了 "@"：弹出选人。
  var pickingMention = false
  /// 待发送的附件（输入框上方）。
  private(set) var attachmentQueue = AttachmentQueue<Attachment>()
  var attachments: [Attachment] {
    get { attachmentQueue.items }
    set { attachmentQueue.items = newValue }
  }

  /// 快速回复独立编辑，避免同一份状态同时触发两个页面的输入与提及弹窗。
  func copyDraft() -> Composer {
    let copy = Composer()
    copy.text = text
    copy.tokens = tokens
    copy.replyTo = replyTo
    // 附件队列共用，进行中的上传、失败重试和移除都会传到接手页面。
    copy.attachmentQueue = attachmentQueue
    return copy
  }

  func insertMention(userId: Int64, name: String, replacingTrailingAt: Bool = false) {
    if replacingTrailingAt, text.hasSuffix("@") { text.removeLast() }
    if !text.isEmpty, !text.hasSuffix(" ") { text += " " }
    var seg = Qqbridge_V1_OutgoingSegment()
    seg.mentionUserID = userId
    append("@\(name)", seg, trailingSpace: true)
  }

  func mentionAll() {
    if text.hasSuffix("@") { text.removeLast() }
    var seg = Qqbridge_V1_OutgoingSegment()
    seg.mentionAll = true
    append("@全体成员", seg, trailingSpace: true)
  }

  /// QQ 小黄脸：输入框里显示成 "[微笑]"。
  func insertFace(id: Int, name: String) {
    var seg = Qqbridge_V1_OutgoingSegment()
    seg.faceID = String(id)
    append("[\(name)]", seg, trailingSpace: false)
  }

  private func append(_ token: String, _ seg: Qqbridge_V1_OutgoingSegment, trailingSpace: Bool) {
    text += token + (trailingSpace ? " " : "")
    tokens.append((token, seg))
  }

  /// 输入框内容变了：退格删到某个 @ 里时，把整个 @（连同后面的空格）一起删掉。只对选出来的 @ 这样做，手打的不管。
  func textChanged(from old: String, to new: String) {
    guard new.count < old.count, !tokens.isEmpty else { return }
    // 删掉的那一段 = 新旧共同前缀之后、共同后缀之前。
    let o = Array(old), n = Array(new)
    var prefix = 0
    while prefix < n.count, o[prefix] == n[prefix] { prefix += 1 }
    var suffix = 0
    while suffix < n.count - prefix, o[o.count - 1 - suffix] == n[n.count - 1 - suffix] { suffix += 1 }
    let deleted = prefix..<(o.count - suffix)
    for (i, token) in tokens.enumerated() where token.text.hasPrefix("@") {
      var searchFrom = old.startIndex
      while let r = old.range(of: token.text, range: searchFrom..<old.endIndex) {
        let start = old.distance(from: old.startIndex, to: r.lowerBound)
        let end = start + token.text.count
        searchFrom = r.upperBound
        // 只删了 @ 的一部分：整个去掉。
        guard deleted.overlaps(start..<end), !(deleted.lowerBound <= start && deleted.upperBound >= end) else { continue }
        var chars = o
        let tail = end < chars.count && chars[end] == " " ? end + 1 : end
        chars.removeSubrange(start..<max(tail, deleted.upperBound))
        // 删除范围里在 @ 前面的部分也照删。
        if deleted.lowerBound < start { chars.removeSubrange(deleted.lowerBound..<start) }
        tokens.remove(at: i)
        text = String(chars)
        return
      }
    }
  }

  /// 拆成发送用的消息段：普通文字、@某人、@全体成员、表情（按出现顺序；被删掉的 @ / 表情就当普通文字）。
  func segments() -> [Qqbridge_V1_OutgoingSegment] {
    var out: [Qqbridge_V1_OutgoingSegment] = []
    var rest = Substring(text.trimmingCharacters(in: .whitespacesAndNewlines))
    func addText(_ s: Substring) {
      guard !s.isEmpty else { return }
      var seg = Qqbridge_V1_OutgoingSegment()
      seg.text = String(s)
      out.append(seg)
    }
    for t in tokens {
      guard let range = rest.range(of: t.text) else { continue }
      addText(rest[..<range.lowerBound])
      out.append(t.segment)
      rest = rest[range.upperBound...]
      if t.text.hasPrefix("@"), rest.hasPrefix(" ") { rest = rest.dropFirst() }
    }
    addText(rest)
    return out
  }

  func reset() {
    text = ""
    tokens = []
    replyTo = nil
  }

  func update(_ id: UUID, _ state: Attachment.State) {
    if let i = attachments.firstIndex(where: { $0.id == id }) { attachments[i].state = state }
  }
  func updateProgress(_ id: UUID, _ progress: Double) {
    guard let index = attachments.firstIndex(where: { $0.id == id }),
          case .uploading = attachments[index].state else { return }
    attachments[index].state = .uploading(progress)
  }
}

struct ComposerText: Equatable {
  let identity: ObjectIdentifier
  let text: String
  @MainActor init(_ composer: Composer) {
    identity = ObjectIdentifier(composer)
    text = composer.text
  }
}

/// 聊天页里各处要用的动作，由 ChatScreen 实现。
@MainActor
final class ChatActions {
  var reply: (Qqbridge_V1_Message) -> Void = { _ in }
  var mention: (Int64) -> Void = { _ in }
  var showProfile: (Int64) -> Void = { _ in }
  var react: (Qqbridge_V1_Message, String) -> Void = { _, _ in }
  /// 打开完整的回应面板。
  var pickReaction: (Qqbridge_V1_Message) -> Void = { _ in }
  var recall: (Qqbridge_V1_Message) -> Void = { _ in }
  var openMedia: (MediaTarget) -> Void = { _ in }
  var openFile: (Qqbridge_V1_FileSegment) -> Void = { _ in }
  /// Mac：下到下载目录并在访达里选中。
  var revealFile: (Qqbridge_V1_FileSegment) -> Void = { _ in }
  /// 转发这一条（选会话）。
  var forward: (Qqbridge_V1_Message) -> Void = { _ in }
  var playVoice: (Qqbridge_V1_RecordSegment, VoicePlaybackID) -> Void = { _, _ in }
  var openForward: (Qqbridge_V1_Message) -> Void = { _ in }
  /// 复制图片 / 表情到剪贴板。
  var copyMedia: (Qqbridge_V1_MediaInfo, Bool) -> Void = { _, _ in }
  /// 点了机器人消息下面的按钮（按钮、机器人的号码）。
  var botButton: (BotButton, Int64) -> Void = { _, _ in }
  /// 点了群相册卡片。
  var openAlbum: (AlbumRef) -> Void = { _ in }
  /// 点了不支持的消息卡片（看原始数据）。
  var openUnsupported: (UnsupportedItem) -> Void = { _ in }
  /// 点了推荐联系人 / 群名片。
  var openContact: (ContactCard) -> Void = { _ in }
  /// 点了消息里的号码（5 位以上）。
  var openNumber: (String) -> Void = { _ in }
  /// 跳到这条消息（点回复引用）；返回是否跳到了。
  var jumpTo: (Int64) async -> Bool = { _ in false }
  /// 把这张图片 / 表情加到"我的表情"（seq：所在消息，原图没下载时要用）。
  var addSticker: (Qqbridge_V1_MediaInfo, Int64) -> Void = { _, _ in }
}

/// 聊天记录里的一个节点：会话里那条消息、展开到第几层（path）、这一层的第几个节点。
struct ForwardRef: Hashable {
  let seq: Int64
  let path: [Int32]
  let node: Int
}

/// 点开的大图或视频。
struct MediaTarget: Identifiable, Hashable {
  enum Kind: Hashable { case image, video }
  let kind: Kind
  let media: Qqbridge_V1_MediaInfo
  /// 所在消息（看大图时向服务端要原图用；合并转发里的没有）。
  var chatId: Int64 = 0
  var seq: Int64 = 0
  /// 看大图时能左右翻的同会话图片（含自己）。
  var gallery: [MediaTarget] = []
  /// 聊天记录里的媒体：在哪条消息的哪一层、第几个节点（下载中时按它去看下好了没有）。
  var forward: ForwardRef? = nil
  /// 不是从聊天里点开的（存储页）：查看器上给「在聊天中查看」，跳回这条消息看上下文。
  var showInChat = false
  /// 能不能跳到所在消息：seq 0 = 没有消息（群文件）；负数是备份导入的替代 seq，也能定位（ChatMessageJump）。
  var canShowInChat: Bool { showInChat && chatId > 0 && seq != 0 }
  /// 按所在位置区分：同一张图发了两次（sha256 一样）在查看器里也是两页，翻页不会跳。
  /// 末尾带上 sha256 / 缩略图：存储页的条目不知道 ord，同一条消息里的几张图靠它区分。
  var id: String {
    let place = forward.map { "\($0.seq):\($0.path.map(String.init).joined(separator: ".")):\($0.node)" } ?? "\(seq)"
    return "\(chatId):\(place):\(media.ord):\(media.sha256.isEmpty ? media.thumbSha256 : media.sha256)"
  }
}

/// 群成员（群名片、角色、头衔）：打开群聊时加载一次（服务端有缓存，第一次才向 QQ 要整个成员列表）。
@MainActor
@Observable
final class GroupMembers {
  #if targetEnvironment(macCatalyst)
  private struct Snapshot: Sendable {
    let list: [Qqbridge_V1_GroupMember]
    let byId: [Int64: Qqbridge_V1_GroupMember]
    init(_ list: [Qqbridge_V1_GroupMember]) {
      self.list = list
      byId = Dictionary(list.map { ($0.userID, $0) }, uniquingKeysWith: { a, _ in a })
    }
  }
  private let resource = MacGroupResource<Snapshot>()
  private var requestedRefresh = false
  var list: [Qqbridge_V1_GroupMember] { resource.value?.list ?? [] }
  var byId: [Int64: Qqbridge_V1_GroupMember] { resource.value?.byId ?? [:] }
  var hasLoaded: Bool { resource.hasLoaded }
  var error: String? { resource.error }
  var isLoading: Bool { resource.isLoading }

  @discardableResult
  func load(groupId: Int64, refresh: Bool = false,
            fetch: @escaping @MainActor () async throws -> [Qqbridge_V1_GroupMember]) -> Task<Void, Never> {
    if resource.groupID == groupId, resource.hasLoaded, !refresh { return Task {} }
    if resource.groupID != groupId { remarks = [:]; qqNames = [:] }
    // 用户要求从 QQ 刷新时，不能复用仍在读取服务端缓存的普通请求。
    if resource.groupID == groupId, resource.isLoading, refresh, !requestedRefresh { resource.cancel() }
    if resource.groupID != groupId || !resource.isLoading { requestedRefresh = refresh }
    return resource.load(groupID: groupId) { Snapshot(try await fetch()) }
  }
  #else
  private(set) var byId: [Int64: Qqbridge_V1_GroupMember] = [:]
  private(set) var list: [Qqbridge_V1_GroupMember] = []
  private var loaded = false
  private var loading = false
  #endif

  func load(session: Session, groupId: Int64, refresh: Bool = false) async {
    #if targetEnvironment(macCatalyst)
    // 聊天和资料页共用缓存；请求随对象持有，关闭资料页不会取消聊天所需的成员加载。
    await load(groupId: groupId, refresh: refresh) {
      var req = Qqbridge_V1_ListGroupMembersRequest()
      req.groupID = groupId
      req.limit = 2000
      req.refresh = refresh
      return try await session.api.contacts.listGroupMembers(request: req, headers: session.api.headers).get().members
    }.value
    guard resource.groupID == groupId, !Task.isCancelled else { return }
    loadPeerNames(session)
    #else
    let ok = await load(refresh: refresh) {
      var req = Qqbridge_V1_ListGroupMembersRequest()
      req.groupID = groupId
      req.limit = 2000
      req.refresh = refresh
      return try await session.api.contacts.listGroupMembers(request: req, headers: session.api.headers).get().members
    }
    if ok { loadPeerNames(session) }
    #endif
  }

  #if !targetEnvironment(macCatalyst)
  /// 成功拿到成员表才算加载过：失败（断网、超时）后下次打开、刷新还会再要。
  /// 返回这次是否拿到了新的成员表。
  @discardableResult
  func load(refresh: Bool = false, fetch: @MainActor () async throws -> [Qqbridge_V1_GroupMember]) async -> Bool {
    guard !(loaded || loading) || refresh else { return false }
    loading = true
    defer { loading = false }
    guard let members = try? await fetch() else { return false }
    loaded = true
    list = members
    byId = Dictionary(members.map { ($0.userID, $0) }, uniquingKeysWith: { a, _ in a })
    return true
  }
  #endif

  /// 自己给好友起的备注、QQ 资料里的昵称（成员列表里的昵称可能是空的或旧的）：搜索成员时一起比对。
  private(set) var remarks: [Int64: String] = [:]
  private(set) var qqNames: [Int64: String] = [:]

  private func loadPeerNames(_ session: Session) {
    guard let peers = try? session.store.peers(kind: .user) else { return }
    var r: [Int64: String] = [:], n: [Int64: String] = [:]
    for p in peers where byId[p.peerID] != nil {
      if !p.remark.isEmpty { r[p.peerID] = p.remark }
      if !p.name.isEmpty { n[p.peerID] = p.name }
    }
    remarks = r
    qqNames = n
  }

  /// 搜索成员：群名片、QQ 昵称、备注、号码，任一包含就算。
  func matches(_ m: Qqbridge_V1_GroupMember, _ q: String) -> Bool {
    m.card.localizedCaseInsensitiveContains(q)
      || m.nickname.localizedCaseInsensitiveContains(q)
      || (qqNames[m.userID]?.localizedCaseInsensitiveContains(q) ?? false)
      || (remarks[m.userID]?.localizedCaseInsensitiveContains(q) ?? false)
      || String(m.userID).contains(q)
  }

  /// 搜索结果里名字旁边补充显示的（备注 / QQ 昵称，和群名片不同时）。
  func subtitle(_ m: Qqbridge_V1_GroupMember) -> String? {
    let shown = !m.card.isEmpty ? m.card : m.nickname
    if let r = remarks[m.userID], r != shown { return "备注：\(r)" }
    let nick = qqNames[m.userID] ?? m.nickname
    if !nick.isEmpty, nick != shown { return nick }
    return nil
  }

  /// 群里显示的名字：群名片 > 昵称。
  func displayName(_ userId: Int64) -> String? {
    guard let m = byId[userId] else { return nil }
    return !m.card.isEmpty ? m.card : (!m.nickname.isEmpty ? m.nickname : nil)
  }
}

/// 头像：显示到谁就批量要谁的（服务端按天缓存，不经 QQ 协议）。人和群分开记。
@MainActor
@Observable
final class AvatarBook {
  private(set) var sha256: [Int64: String] = [:]
  private(set) var groupSha256: [Int64: String] = [:]
  private var requested: Set<Int64> = []
  private var requestedGroups: Set<Int64> = []
  private var pending: Set<Int64> = []
  private var pendingGroups: Set<Int64> = []
  private var flushTask: Task<Void, Never>?
  /// @ 徽章要用的头像图片：加载进内存后加一（徽章据此重画）。
  private(set) var imageTick = 0
  @ObservationIgnored private var imageWanted: Set<Int64> = []
  @ObservationIgnored private var imageLoading: Set<String> = []

  /// @ 徽章里要显示这个人的头像：还不知道头像就先要，知道了把图片读进内存。
  func wantImage(_ userId: Int64, knownSha: String?, session: Session) {
    guard userId > 0 else { return }
    if let sha = sha256[userId] ?? knownSha {
      loadImage(sha, session: session)
    } else {
      imageWanted.insert(userId)
      want(userId, session: session)
    }
  }

  private func loadImage(_ sha: String, session: Session) {
    guard !sha.isEmpty, ImageMemoryCache.shared.get(sha) == nil, !imageLoading.contains(sha) else { return }
    imageLoading.insert(sha)
    Task {
      defer { imageLoading.remove(sha) }
      guard let file = try? await session.media.file(for: sha, chatId: nil) else { return }
      let image = await Task.detached { ImageDecoder.downsampled(file, maxPixel: 96) }.value
      guard let image else { return }
      ImageMemoryCache.shared.set(sha, image)
      imageTick += 1
    }
  }

  func want(_ userId: Int64, session: Session) {
    guard userId > 0, !requested.contains(userId) else { return }
    requested.insert(userId)
    pending.insert(userId)
    schedule(session)
  }

  func wantGroup(_ groupId: Int64, session: Session) {
    guard groupId > 0, !requestedGroups.contains(groupId) else { return }
    requestedGroups.insert(groupId)
    pendingGroups.insert(groupId)
    schedule(session)
  }

  private func schedule(_ session: Session) {
    // 攒 150ms 再一起要；不取消已排上的任务（取消会连带取消里面的网络请求，这批头像就丢了）。
    guard flushTask == nil else { return }
    flushTask = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(150))
      await self?.flush(session: session)
    }
  }

  private func flush(session: Session) async {
    while !pending.isEmpty || !pendingGroups.isEmpty {
      let ids = Array(pending.prefix(50))
      let groups = Array(pendingGroups.prefix(50 - ids.count))
      pending.subtract(ids)
      pendingGroups.subtract(groups)
      var req = Qqbridge_V1_GetAvatarsRequest()
      req.userIds = ids
      req.groupIds = groups
      if let res = try? await session.api.contacts.getAvatars(request: req, headers: session.api.headers).get() {
        for a in res.avatars {
          sha256[a.userID] = a.sha256
          if imageWanted.remove(a.userID) != nil { loadImage(a.sha256, session: session) }
        }
        for a in res.groups { groupSha256[a.userID] = a.sha256 }
      } else {
        // 失败的下次再要。
        requested.subtract(ids)
        requestedGroups.subtract(groups)
      }
    }
    flushTask = nil
  }
}

/// 按需媒体（免打扰、群助手里的群）：图片显示到时、视频文件点开时向服务端要。攒 300ms 一起要，同一个只要一次。
@MainActor
@Observable
final class MediaRequester {
  private var requested: Set<String> = []
  private var pending: [Qqbridge_V1_MediaRef] = []
  private var flushTask: Task<Void, Never>?

  func want(chatId: Int64, seq: Int64, ord: UInt32, session: Session) {
    let key = "\(chatId):\(seq):\(ord)"
    guard seq > 0, !requested.contains(key) else { return }
    requested.insert(key)
    var ref = Qqbridge_V1_MediaRef()
    ref.chatID = chatId
    ref.seq = seq
    ref.ord = ord
    pending.append(ref)
    guard flushTask == nil else { return }
    flushTask = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(300))
      await self?.flush(session: session)
    }
  }

  private func flush(session: Session) async {
    while !pending.isEmpty {
      let batch = Array(pending.prefix(100))
      pending.removeFirst(batch.count)
      var req = Qqbridge_V1_RequestMediaRequest()
      req.refs = batch
      if (try? await session.api.media.requestMedia(request: req, headers: session.api.headers).get()) == nil {
        for r in batch { requested.remove("\(r.chatID):\(r.seq):\(r.ord)") }  // 失败的下次再要
      }
    }
    flushTask = nil
  }
}

/// 多选：长按"多选"进入，点消息勾选 / 取消，底部按钮逐条转发或合并转发。
@MainActor
@Observable
final class MessageSelection {
  var active = false
  private(set) var seqs: Set<Int64> = []

  func start(with seq: Int64) {
    active = true
    seqs = [seq]
  }

  func toggle(_ seq: Int64) {
    if seqs.contains(seq) { seqs.remove(seq) } else { seqs.insert(seq) }
  }

  func contains(_ seq: Int64) -> Bool { seqs.contains(seq) }

  func end() {
    active = false
    seqs = []
  }
}

/// 跳到某条消息后短暂高亮它。
@MainActor
@Observable
final class MessageHighlight {
  var seq: Int64?

  func flash(_ seq: Int64) {
    self.seq = seq
    Task { [weak self] in
      try? await Task.sleep(for: .seconds(1.6))
      if self?.seq == seq { self?.seq = nil }
    }
  }
}

/// 聊天页右下角"有人@我"按钮里的一项。
struct MentionTarget: Equatable {
  enum Kind {
    case reply, me, all
  }

  let seq: Int64
  let kind: Kind

  /// 回复我的消息往往也带着 @我（QQ 回复会自动 @ 被回复的人），所以回复优先；@全体成员 只在别的都没有时算。
  init?(seq: Int64, flags: UInt32, includeAll: Bool) {
    self.seq = seq
    if flags & (1 << 8) != 0 {
      kind = .reply
    } else if flags & (1 << 5) != 0 {
      kind = .me
    } else if includeAll, flags & (1 << 6) != 0 {
      kind = .all
    } else {
      return nil
    }
  }

  /// 把新找到的并进已有的：同一条消息只算一次（服务端查到的和本地新到的可能是同一条），最新的在最前。
  static func merge(_ existing: [MentionTarget], _ found: [MentionTarget]) -> [MentionTarget] {
    var known = Set(existing.map(\.seq))
    var out = existing
    for m in found where known.insert(m.seq).inserted { out.append(m) }
    return out.sorted { $0.seq > $1.seq }
  }
}

/// 聊天页的内存缓存：人名、头像、列表里的消息。单元格渲染时用它，不在主线程上查数据库。
@MainActor
final class ChatLookup {
  private var store: LocalStore?
  private var qqAccountId: Int64 = 0
  private var names: [Int64: String?] = [:]
  private var avatars: [Int64: String?] = [:]
  private var messages: [Int64: Qqbridge_V1_Message] = [:]
  /// 这一页里见到的名字：消息的发送者名字（发消息时的群名片 / 昵称）、群事件入库时记下的名字（data.names）。
  /// 退群的人、不是好友的人本地没有资料，灰条和发送者靠它显示名字而不是号码。
  private var seen: [Int64: String] = [:]

  func attach(_ store: LocalStore, qqAccountId id: Int64) {
    guard self.store == nil || id != qqAccountId else { return }
    self.store = store
    qqAccountId = id
    names = [:]
    avatars = [:]
  }

  func update(_ items: [ChatItem]) {
    var map: [Int64: Qqbridge_V1_Message] = [:]
    for item in items {
      switch item {
      case .message(let m):
        map[m.seq] = m
        if !m.senderName.isEmpty, m.senderName != String(m.senderID) { seen[m.senderID] = m.senderName }
      case .event(let e):
        guard e.dataJson.contains("\"names\""),
              let data = try? JSONSerialization.jsonObject(with: Data(e.dataJson.utf8)) as? [String: Any],
              let names = data["names"] as? [String: String] else { continue }
        for (id, name) in names { if let id = Int64(id), !name.isEmpty { seen[id] = name } }
      default: break
      }
    }
    messages = map
  }

  /// 这一页里见到的这个人的名字（见 seen）。
  func seenName(_ userId: Int64) -> String? { seen[userId] }

  func message(_ seq: Int64) -> Qqbridge_V1_Message? { messages[seq] }

  func userName(_ userId: Int64) -> String? {
    if let cached = names[userId] { return cached }
    // 资料里只有号码（名字为空）的当没有，让调用方接着找别的名字。
    let n = (try? store?.userName(qqAccountId: qqAccountId, userId: userId)).flatMap { $0 == String(userId) ? nil : $0 }
    names[userId] = .some(n)
    return n
  }

  func avatar(_ userId: Int64) -> String? {
    if let cached = avatars[userId] { return cached }
    let sha = (try? store?.peer(qqAccountId: qqAccountId, kind: .user, peerId: userId))?.avatarSha256
    let value = sha?.isEmpty == false ? sha : nil
    avatars[userId] = .some(value)
    return value
  }
}

/// @ 徽章里的小圆头像（按头像缓存，不反复画）。
@MainActor
enum MentionAvatar {
  private static var cache: [String: UIImage] = [:]

  static func circle(_ image: UIImage, key: String) -> UIImage {
    if let hit = cache[key] { return hit }
    let size = CGSize(width: 18, height: 18)
    let out = UIGraphicsImageRenderer(size: size).image { _ in
      UIBezierPath(ovalIn: CGRect(origin: .zero, size: size)).addClip()
      let scale = max(size.width / image.size.width, size.height / image.size.height)
      let w = image.size.width * scale, h = image.size.height * scale
      image.draw(in: CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h))
    }
    if cache.count > 300 { cache.removeAll() }
    cache[key] = out
    return out
  }
}

/// 每条消息的气泡在它那一行里的位置（行内坐标）：横向拖动时据此判断按在气泡上（回复）还是空白处（看时间）。
@MainActor
final class BubbleFrames {
  private var frames: [Int64: CGRect] = [:]
  func set(_ seq: Int64, _ rect: CGRect) { frames[seq] = rect }
  func frame(_ seq: Int64) -> CGRect? { frames[seq] }
  /// 聊天列表提供：某条消息的气泡在窗口里的位置（Mac 的回应、转发弹出框对着它弹出）。
  var windowLocator: ((Int64) -> CGRect?)?
  func windowFrame(_ seq: Int64) -> CGRect? { windowLocator?(seq) }
}

/// 订阅移除附件后，仍在等待的发送动作要能辨认成功确认，不能把迟到 RPC 失败当作未发送。
@MainActor
final class AttachmentDelivery {
  nonisolated init() {}
  var confirmed = false
}

/// 输入框上方待发送的附件：选好的照片、视频、文件、粘贴或拖进来的图片。点发送时才上传、发出。
struct Attachment: Identifiable {
  enum Payload {
    /// 照片（已转成 JPEG）。
    case image(Data)
    case video(URL)
    case file(URL, name: String)
    /// 服务端已有的图片 / 表情（从别的消息复制来的）：不用再上传。
    case stored(sha256: String, sticker: Bool)
  }

  enum State: Equatable {
    case ready
    case uploading(Double)
    case failed(String)
    case queued
  }

  let id = UUID()
  /// 附件条与发件箱的重试必须指向同一次发送，回包丢失不能产生第二条 QQ 消息。
  let clientRandomId = Sender.newClientRandomId()
  let delivery = AttachmentDelivery()
  let payload: Payload
  /// 预览图（文件没有，用图标）。
  let preview: UIImage?
  var state: State = .ready
  /// 上传失败后仍保留本次发送的引用，重试不依赖已经清空的输入栏。
  var replyToSeq: Int64?
  /// 上传成功后冻结消息内容与引用；失败重试不重复上传，也不套用输入栏后来选择的引用。
  var preparedMessage: AttachmentMessage?

  var isFile: Bool { if case .file = payload { true } else { false } }
  var fileName: String? { if case .file(_, let name) = payload { name } else { nil } }
}

/// 复制消息里的图片 / 表情时放进剪贴板的自定义类型：粘贴到本 App 时直接用服务端已有的内容。
enum MediaPasteboard {
  static let type = "com.xiaomouz.betterchat.media"

  /// 剪贴板里放图片本身（别的 App 能粘贴；GIF 保持会动）+ 服务端的 sha256（粘到本 App 的会话不用重新上传）。
  /// 聊天里的「复制」和图片查看器的右键「复制图片」共用。
  @MainActor static func copy(_ data: Data, sha256: String, sticker: Bool) {
    var item: [String: Any] = [type: (try? JSONEncoder().encode(Payload(sha256: sha256, sticker: sticker))) ?? Data()]
    if data.starts(with: [0x47, 0x49, 0x46]) {
      item[UTType.gif.identifier] = data
    } else if let image = UIImage(data: data), let png = image.pngData() {
      item[UTType.png.identifier] = png
    }
    UIPasteboard.general.setItems([item])
  }

  struct Payload: Codable {
    let sha256: String
    let sticker: Bool
  }
}
