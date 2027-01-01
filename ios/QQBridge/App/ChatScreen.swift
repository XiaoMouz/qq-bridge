// 聊天页：消息列表（UIKit 集合视图，见 ChatCollectionView）+ 玻璃输入栏。
// 数据流：打开时让同步引擎拉首屏 / 补变化 → 观察本地库 → 列表刷新；滑到顶部时往上翻页；看到底部就标已读。
import PhotosUI
import QuickLook
import UniformTypeIdentifiers
import QQBridgeKit
import QQBridgeProto
import SwiftUI

struct ChatScreen: View {
  let session: Session
  let chatId: Int64
  /// 作为快速回复浮层打开（App 内横幅点进来）：左上角关闭，右上角多一个"打开完整会话"。
  var onExpand: (() -> Void)? = nil
  /// 桌面复用聊天页时，用新的请求返回消息内容，保留输入草稿与已加载的历史。
  var navigationRequest: UUID? = nil
  var suppliedComposer: Composer? = nil
  /// Mac 主窗口重启后恢复上次会话：首屏出来后静默滚到上次看到的这条（nil = 照常停在最新；iOS 不传）。
  var restoredPosition: Int64? = nil
  /// Mac 主窗口：看到的位置变了（屏幕中间那条；nil = 在最底下），由工作区记下来跨启动恢复。iOS 不传。
  var onPositionChange: ((Int64?) -> Void)? = nil
  /// iPhone 从搜索结果推入的聊天页：打开后跳到这条并高亮。不经 model.messageJump：别处（消息标签页、底下的聊天页）
  /// 开着同一个会话时会先收下跳转，还会收起它自己的详情栈。
  var openAt: Int64? = nil
  /// 从「查找聊天记录」的结果推入：底部「回到查找结果」退回上一页（就是结果列表），
  /// 不再推一层结果列表，来回点结果不会越叠越深。
  var opensFromSearchList = false
  @Environment(AppModel.self) private var model
  @Environment(\.dismiss) private var dismiss
  /// 这个聊天页在「正在看的会话」里的登记号（同一个会话可能同时有两页，例如快速回复浮层）。
  @State private var visibleToken = UUID()
  @State private var items: [ChatItem] = []
  @State private var history = ChatHistoryPagination()
  /// 列表已经按哪个 limit 显示过（观察送来了这个 limit 的快照）。放宽窗口后要等新快照到了再放宽下一次：
  /// 滚动事件比重新渲染来得快，不等的话一次滚动会连加好几页，每次还在主线程上数一遍本地条数。
  @State private var deliveredLimit = 0
  @State private var latestRequest = UUID()
  @State private var latestError: String?
  @State private var messageObservation = ChatMessageObservation()
  @State private var dialog: Qqbridge_V1_Dialog?
  @State private var peer: Qqbridge_V1_Peer?
  @State private var selfUin: Int64 = 0
  /// 正在往上找某条消息（跳到 @、回复引用）。
  @State private var messageJump = ChatMessageJump()
  /// 跳到离最新很远的消息时只显示目标前后那一段（见 ChatHistoryWindow）。
  @State private var historyWindow = ChatHistoryWindow()
  private var searchingFor: Int64? { messageJump.target }
  @State private var composer = Composer()
  @State private var members = GroupMembers()
  @State private var avatars = AvatarBook()
  @State private var requester = MediaRequester()
  @State private var selection = MessageSelection()
  /// 要转发的消息和方式（选好会话后发给服务端）。
  @State private var pendingForward: PendingForward?
  /// 撤回别人的消息前先确认。
  @State private var confirmRecall: Qqbridge_V1_Message?
  @State private var voice = VoicePlayer()
  @State private var actions = ChatActions()
  @State private var sendError: String?
  @State private var profileUser: ProfileTarget?
  /// 点开的群相册（群相册卡片）。
  @State private var albumTarget: AlbumRef?
  @State private var unsupportedItem: UnsupportedItem?
  /// 点了消息里的号码：查 QQ 用户 / 拨打 / 复制。
  @State private var tappedNumber: String?
  @State private var mediaTarget: MediaTarget?
  @State private var fileURL: URL?
  @State private var forwardMessage: Qqbridge_V1_Message?
  @State private var showInfo = false
  /// Mac 主窗口：资料在窗口右侧的检查器栏里（分栏控制器的 inspector 栏，由工作区协调器管理）。
  @Environment(\.macToggleChatInfo) private var toggleChatInfo
  @State private var showStickers = false
  /// Mac 输入框上方的 @ 补全。
  @State private var mentionCompletion = MentionCompletion()
  /// AI 语音面板（群聊）。
  @State private var showAiVoice = false
  /// 正在选回应的消息（完整的回应面板）。
  @State private var reactingTo: Qqbridge_V1_Message?
  @State private var recorder = VoiceRecorder()
  @State private var recordingStartTask: Task<Void, Never>?
  @State private var photoItems: [PhotosPickerItem] = []
  @State private var showPhotos = false
  /// 相机（拍照 / 录像）。
  @State private var showCamera = false
  @State private var showFiles = false
  /// 正在上传的附件：名字和进度（0…1）。
  @State private var atBottom = true
  @State private var lastMarked: Int64 = 0
  /// 右下角"有人@我"：未读的 @我 / 回复我 / @全体成员，由近到远（最新的在最前），点一次跳一条。
  @State private var mentions: [MentionTarget] = []
  @State private var scrollRequest: ChatScrollRequest?
  @State private var highlight = MessageHighlight()
  @State private var lookup = ChatLookup()
  @State private var bubbleFrames = BubbleFrames()
  /// 往上翻时顶部显示的日期（停下一会儿后消失）。
  @State private var scrollDay: String?
  /// 屏幕中间那条消息（追平时会话被重置后按它恢复位置）；普通引用，滚动时不触发重绘。
  @State private var visibleAnchor = VisibleAnchor()
  /// 恢复位置要滚到的消息：滚过去但不闪高亮。
  @State private var quietTarget: Int64?
  /// restoredPosition 已经处理过（开始恢复后不再重复；恢复完之前不上报位置，免得首屏的「在最底下」盖掉要恢复的位置）。
  @State private var positionRestoreStarted = false
  @State private var positionRestoreDone = false
  /// 从查找结果跳来后，点底部的位置回到结果列表。
  @State private var showSearchList = false
  /// openAt 已经跳过（.task 每次重新出现都会再跑，从资料页等下一级回来不能再拉回那条）。
  @State private var openAtDone = false
  @State private var showCalendar = false
  /// 日期徽章上那天（日历打开时停在这个月）。
  @State private var scrollDayTime: Int64?
  @State private var scrollDayHide: Task<Void, Never>?
  /// items 每变一次加一（列表只在它变了时才重新提交）。
  @State private var itemsVersion = 0
  /// 已经告诉服务端看过的 @（免得重复发）。
  @State private var seenMentions: Set<Int64> = []
  /// 屏幕中间偏上的一行提示（例如跳转的消息加载不到），过两秒消失。
  @State private var notice: String?
  /// 剪贴板里有图片：输入框获得焦点时显示"粘贴图片"。
  @State private var canPaste = false
  @State private var pasteHintTimer: Task<Void, Never>?
  /// 在这之前获得的焦点是关掉弹窗后系统自动还回来的：不提示粘贴。
  @State private var pasteQuietUntil = Date.distantPast
  /// 外部的文件正拖在聊天上（显示拖入提示）。
  @State private var dropTargeted = false
  /// 最后一次停在底部时看到的最后一条消息：之后来的算"新消息"，显示在回到底部按钮上。
  @State private var bottomMark: Int64 = 0
  /// 列表里见过的最新一条：再来的新消息里有 @ / 回复就加进"有人@我"。
  @State private var newestSeen: Int64 = 0
  @State private var inputFocused = false

  private var isGroup: Bool { dialog?.scene == .group }
  private var callUsesAudio: Bool {
    model.calls.joining || model.calls.joined || model.calls.isDialing || model.calls.isRinging || model.calls.answeredHere
  }

  private var title: String {
    if let p = peer {
      if !p.remark.isEmpty { return p.remark }
      if !p.name.isEmpty { return p.name }
    }
    return dialog.map { String($0.peerID) } ?? ""
  }

  /// Mac 主窗口里资料用检查器；快速回复浮层（有 onExpand）和 iOS 仍推入页面。
  private var usesInspector: Bool { toggleChatInfo != nil && onExpand == nil }

  private func toggleInfo() {
    if usesInspector, let toggleChatInfo { toggleChatInfo() } else { showInfo = true }
  }

  /// 输入框（单独成属性：聊天页 body 很长，见 lessons L5）。
  private var composerField: some View {
    let completion = mentionCompletion
    let composer = composer
    return ComposerField(text: $composer.text, focused: $inputFocused, onSubmit: submitFromKeyboard, onPasteMedia: pasteMedia,
                         completionActive: { completion.isActive },
                         onCompletionKey: { (key: ComposerField.CompletionKey) in
                           switch key {
                           case .up: completion.move(-1)
                           case .down: completion.move(1)
                           case .confirm: completion.confirm(into: composer)
                           case .cancel: completion.dismiss(text: composer.text)
                           }
                         })
  }

  @ViewBuilder private var mentionSuggestions: some View {
    #if targetEnvironment(macCatalyst)
    if mentionCompletion.isActive {
      MentionSuggestionList(completion: mentionCompletion, avatars: avatars, session: session) { candidate in
        mentionCompletion.confirm(candidate, into: composer)
        inputFocused = true
      }
      .padding(.leading, 56)
      .offset(y: -(MentionSuggestionList.height(rows: mentionCompletion.candidates.count) + 6))
      .transition(.opacity)
    }
    #endif
  }

  private var stickerPanel: some View {
    StickerPanel(session: session, onPick: { sticker in
      showStickers = false
      sendSticker(sticker)
    }, onFace: { id, name in composer.insertFace(id: id, name: name) })
  }

  @ViewBuilder private var infoPage: some View {
    if isGroup, let dialog {
      GroupInfoView(session: session, dialog: dialog, members: members, avatars: avatars, onMention: { id in
        if !usesInspector { showInfo = false }
        actions.mention(id)
      })
    } else if let dialog {
      // 私聊资料页也带上当前会话，才有「查找聊天记录」和共享媒体（临时会话和普通私聊不按用户 ID 混查）。
      UserProfileView(session: session, userId: dialog.peerID, groupMember: nil, conversationID: chatId)
    }
  }

  var body: some View {
    chatContent.onChange(of: navigationRequest) { _, _ in
      showInfo = false
      profileUser = nil
      latestRequest = UUID()
      if messageObservation.error != nil { messageObservation.restart() }
    }
    .task(id: latestRequest) { await refreshLatestMessages() }
    // 不在最底下时，正在看的这段告诉同步引擎：追平时服务端说变化太多，也不清掉它（SyncEngine.pin）。
    .onChange(of: PinKey(version: itemsVersion, atBottom: atBottom, window: historyWindow.range), initial: true) { _, key in
      let range: SeqRange?
      if let window = key.window { range = window }
      else if !key.atBottom, let lo = items.firstMessageSeq, let hi = items.lastMessageSeq { range = SeqRange(lo, hi) }
      else { range = nil }
      let sync = session.sync, chatId = chatId
      Task { await sync.pin(chatId, range: range) }
    }
    .onChange(of: model.connection == .online) { _, online in
      // 重连完成后补当前聊天；它可能不在启动时预取的最近 30 个会话中。
      if online {
        latestRequest = UUID()
        if messageObservation.error != nil { messageObservation.restart() }
      }
    }
    .modifier(AttachmentImportAlert(error: attachmentImportError))
    #if targetEnvironment(macCatalyst)
    .modifier(AttachmentOutboxObserver(composer: composer, store: session.store, chatId: chatId))
    #endif
    .onChange(of: callUsesAudio) { _, busy in if busy { voice.stop() } }
    .onChange(of: suppliedComposer.map(ObjectIdentifier.init), initial: true) { _, _ in
      if let suppliedComposer { composer = suppliedComposer }
    }
    .onChange(of: history.isLoading) { _, loading in
      if !loading, atBottom { trimIfStillAtBottom() }
    }
  }

  // 将桌面导航请求隔在独立表达式，避免继续扩大聊天内容的类型推断范围。
  private var chatContent: some View {
    ChatCollectionView(
      items: items,
      version: itemsVersion,
      context: MessageContext(
        selfUin: selfUin,
        isGroup: isGroup,
        chatId: chatId,
        store: session.store,
        members: members,
        avatars: avatars,
        requester: requester,
        selection: selection,
        voice: voice,
        actions: actions,
        session: session,
        highlight: highlight,
        lookup: lookup,
        bubbleFrames: bubbleFrames
      ),
      onReachTop: loadOlder,
      onBottomChange: { bottom in
        atBottom = bottom
        if bottom { reportPosition() }
        if bottom, !historyWindow.isActive, let last = items.lastMessageSeq { bottomMark = max(bottomMark, last) }
        markReadIfNeeded()
        if bottom { trimIfStillAtBottom() }
      },
      onReachBottom: reachBottomAction,
      keepsPositionAtBottom: historyWindow.isActive,
      onVisibleSeqs: { visible in
        mentionsSeen(visible)
        let sorted = visible.sorted()
        if !sorted.isEmpty { visibleAnchor.seq = sorted[sorted.count / 2] }
        reportPosition()
      },
      onScrollDate: { time in showScrollDay(time) },
      scrollRequest: scrollRequest,
      onFileDrop: { providers in
        #if targetEnvironment(macCatalyst)
        // Mac：进附件条预览，点发送才发。
        DroppedProviders.enqueue(providers, into: composer.attachmentQueue)
        #else
        // iPhone：松手就发。
        let queue = composer.attachmentQueue
        DroppedProviders.enqueue(providers, into: queue) { succeeded in
          // 草稿已移交或页面已离开时保留预览，不让迟到的拖放结果发出另一份草稿。
          if succeeded, queue.pendingImports == 0, queue.importError == nil, composer.attachmentQueue === queue,
             model.visibleChats.last?.token == visibleToken { sendAll() }
        }
        #endif
      },
      onDropTargeted: { dropTargeted = $0 }
    )
    // 往上翻时顶部的日期（今天 / 昨天 / 日期），透明玻璃徽章；在向服务端要更早的消息时显示加载中。
    .overlay(alignment: .top) {
      if history.isLoading || searchingFor != nil || historyWindow.isLoading, notice == nil {
        HStack(spacing: 6) {
          ProgressView().controlSize(.small)
          Text(loadingText).font(.footnote)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .glassEffect(.regular, in: Capsule())
        .padding(.top, 6)
        .transition(.opacity)
        .allowsHitTesting(false)
      } else if let scrollDay, notice == nil, history.error == nil, messageJump.failure == nil {
        // 点日期徽章：弹出日历，跳到某天、某个小时（和 Telegram 一样）。
        Button { showCalendar = true } label: {
          Text(scrollDay)
            .font(.footnote.weight(.medium))
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .glassEffect(.clear.interactive(), in: Capsule())
        }
        .buttonStyle(.plain)
        .padding(.top, 6)
        .transition(.opacity)
      }
    }
    // 失败提示浮在消息上方，不把整个聊天列表推下去。
    .overlay(alignment: .top) { historyFailure }
    .animation(.easeOut(duration: 0.2), value: scrollDay)
    .overlay(alignment: .top) {
      if let notice {
        Text(notice)
          .font(.footnote)
          .padding(.horizontal, 14)
          .padding(.vertical, 8)
          .glassEffect(.regular, in: Capsule())
          .padding(.top, 8)
          .transition(.move(edge: .top).combined(with: .opacity))
      }
    }
    .animation(.snappy, value: notice)
    .sheet(isPresented: $showCalendar) { calendarSheet }
    #if !targetEnvironment(macCatalyst)
    .overlay(alignment: .bottom) { searchNavigator }
    .navigationDestination(isPresented: $showSearchList) { ChatSearchView(session: session, chatId: chatId) }
    #endif
    .modifier(GroupVoiceBar(calls: model.calls, groupId: isGroup ? (dialog?.peerID ?? 0) : 0))
    // 快速回复浮层盖住了 App 底部的提示：在浮层里自己显示一份。
    .overlay(alignment: .bottom) {
      if onExpand != nil, let toast = model.toast {
        AppToastView(toast: toast) {
          model.dismissToast()
          model.quickReplyChat = nil
          Task {
            try? await Task.sleep(for: .milliseconds(400))
            model.pendingChat = toast.chatId
          }
        }
        .padding(.bottom, 8)
        .transition(.move(edge: .bottom).combined(with: .opacity))
      }
    }
    .animation(.spring(duration: 0.35), value: model.toast)
    // 两个按钮的位置是固定的：回到底部按钮不显示时也留着它的位置，"有人@我"不会因为它出现而被顶上去。
    .overlay(alignment: .bottomTrailing) {
      VStack(spacing: 12) {
        if let top = mentions.first {
          FloatingChatButton(systemImage: Self.icon(top.kind), count: mentions.count, action: jumpToNextMention) {
            Button("全部标为已看（\(mentions.count) 条）", systemImage: "checkmark.circle") {
              let all = Set(mentions.map(\.seq))
              mentions = []
              mentionsSeen(all, force: true)
            }
          }
          .transition(.scale.combined(with: .opacity))
        }
        ZStack {
          if !atBottom || historyWindow.isActive {
            // 历史窗口里底部不是最新消息：这个按钮回到最新（见 returnToLatest）。
            FloatingChatButton(systemImage: "chevron.down", count: bottomButtonCount, action: bottomButtonTapped)
            .transition(.scale.combined(with: .opacity))
          }
        }
        .frame(width: 46, height: 46)
      }
      .padding(.trailing, 14)
      .padding(.bottom, 10)
      .animation(.snappy, value: atBottom)
      .animation(.snappy, value: mentions.count)
    }
    // 拖入提示：外部的文件、媒体拖在聊天上时才亮（App 内拖动文字不算），放下、拖出、1.5 秒没更新都会收掉。
    // 2026-10-26 查清：以前「@、加图片后盖住聊天的毛玻璃」不是这个提示，是系统的读取进度蒙层和底栏边缘模糊
    // （见 ChatFileDropReceiver、ChatCollectionView），10-21 / 10-23 删错了，按用户要求拿回来。
    .overlay { if dropTargeted { DropHint().transition(.opacity) } }
    .animation(.easeOut(duration: 0.15), value: dropTargeted)
    .onReceive(NotificationCenter.default.publisher(for: UIPasteboard.changedNotification)) { _ in checkPasteboard() }
    .onChange(of: inputFocused) { _, focused in
      // 弹窗、资料卡、下一级页面关掉回来时，系统会把焦点自动还给输入框：这种不算"要输入了"，不提示粘贴。
      if focused, Date() > pasteQuietUntil { checkPasteboard() } else if !focused { retirePasteHint() }
    }
    .onChange(of: profileUser?.userId) { _, id in quietPasteHint(opening: id != nil) }
    .onChange(of: showStickers) { _, on in quietPasteHint(opening: on) }
    .onChange(of: showInfo) { _, on in quietPasteHint(opening: on) }
    .onChange(of: composer.pickingMention) { _, on in quietPasteHint(opening: on) }
    .onChange(of: sendError) { _, e in quietPasteHint(opening: e != nil) }
    .safeAreaBar(edge: .bottom) {
      if selection.active {
        selectionBar
      } else if (peer?.selfMutedUntil ?? 0) > 0 {
        // 自己被禁言：每秒刷新剩余时间，到期自动换回输入框。
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
          if let block = muteBlock(at: ctx.date) { mutedBar(block, now: ctx.date) } else { inputArea }
        }
      } else if let block = muteBlock(at: .now) {
        mutedBar(block, now: .now)
      } else {
        inputArea
      }
    }
    #if targetEnvironment(macCatalyst)
    // Mac：在右键的消息 / 点的按钮旁边弹出，点别处收起（以前是窗口中间的模态表单）。
    // 高度多留出多选时的底栏。
    .macPointerPopover(item: $pendingForward, size: CGSize(width: 360, height: 540),
                       anchorRect: { pending in pending.seqs.count == 1 ? bubbleFrames.windowFrame(pending.seqs[0]) : nil }) { pending in
      ChatPicker(session: session, showsCancel: false, onPickMany: { targets in
        pendingForward = nil
        Task { await forward(pending, to: targets) }
      }) { target in
        pendingForward = nil
        Task { await forward(pending, to: [target]) }
      }
    }
    #else
    .sheet(item: $pendingForward) { pending in
      ChatPicker(session: session, onPickMany: { targets in
        pendingForward = nil
        Task { await forward(pending, to: targets) }
      }) { target in
        pendingForward = nil
        Task { await forward(pending, to: [target]) }
      }
    }
    #endif
    #if !targetEnvironment(macCatalyst)
    .toolbar(.hidden, for: .tabBar)
    #endif
    .navigationBarTitleDisplayMode(.inline)
    #if targetEnvironment(macCatalyst)
    .modifier(MacChatTitle(title: title, memberCount: isGroup ? peer?.memberCount : nil, typingUntil: model.typing[chatId]))
    #endif
    .toolbar {
      #if !targetEnvironment(macCatalyst)
      // Mac 的快速回复是独立窗口，用窗口自己的关闭按钮。
      if onExpand != nil {
        ToolbarItem(placement: .topBarLeading) {
          Button("关闭", systemImage: "xmark") { dismiss() }
        }
      }
      #endif
      #if !targetEnvironment(macCatalyst)
      ToolbarItem(placement: .principal) {
        Button { showInfo = true } label: {
          VStack(spacing: 0) {
            Text(title).font(.headline).lineLimit(1)
            if let subtitle { Text(subtitle).font(.caption2).foregroundStyle(.secondary) }
          }
        }
        .buttonStyle(.plain)
      }
      #endif
      ToolbarItem(placement: .topBarTrailing) {
        if selection.active {
          Button("取消") { selection.end() }
        } else {
          #if targetEnvironment(macCatalyst)
          Button(isGroup ? "群资料" : "资料", systemImage: "info.circle") { toggleInfo() }
            .disabled(dialog == nil)
          #else
          if let d = dialog {
            // 右上角显示对方 / 群的头像，点开是资料页 / 群资料。
            let known = peer.flatMap { $0.avatarSha256.isEmpty ? nil : $0.avatarSha256 }
            Button { showInfo = true } label: {
              AvatarView(sha256: known ?? (isGroup ? avatars.groupSha256[d.peerID] : avatars.sha256[d.peerID]), title: title, seed: d.peerID, size: 32)
                .onAppear {
                  guard known == nil else { return }
                  if isGroup { avatars.wantGroup(d.peerID, session: session) } else { avatars.want(d.peerID, session: session) }
                }
            }
            .accessibilityLabel(isGroup ? "群资料" : "资料")
          }
          #endif
        }
      }
      if let onExpand, !selection.active {
        ToolbarItem(placement: .topBarTrailing) {
          Button("打开完整会话", systemImage: "arrow.up.left.and.arrow.down.right", action: onExpand)
        }
      }
    }
    .navigationDestination(isPresented: $showInfo) { infoPage }
    .profileCard(item: $profileUser) { target in
      NavigationStack {
        UserProfileView(session: session, userId: target.userId, groupMember: members.byId[target.userId], onMention: isGroup ? {
          profileUser = nil
          actions.mention(target.userId)
        } : nil, viaGroupId: isGroup ? (dialog?.peerID ?? 0) : 0, asCard: true, onClose: { profileUser = nil })
      }
      #if targetEnvironment(macCatalyst)
      .presentationSizing(.form)
      #else
      .presentationDetents([.medium, .large])
      #endif
    }
    .mediaViewer(item: $mediaTarget, session: session, chatId: chatId)
    .quickLookPreview($fileURL)
    #if !targetEnvironment(macCatalyst)
    .sheet(item: $forwardMessage) { m in
      NavigationStack { ForwardView(session: session, chatId: chatId, seq: m.seq, path: []) }
    }
    #endif
    .sheet(isPresented: $composer.pickingMention) {
      MentionPicker(members: members, avatars: avatars, session: session) { picked in
        composer.pickingMention = false
        if let picked {
          if picked.userId == 0 { composer.mentionAll() } else { composer.insertMention(userId: picked.userId, name: picked.name, replacingTrailingAt: true) }
        }
        inputFocused = true
      }
      .presentationDetents([.medium, .large])
    }
    .modifier(ReactionSheet(message: $reactingTo, bubbleFrames: bubbleFrames, react: actions.react))
    .platformFullScreenCover(isPresented: $showCamera) {
      CameraPicker { result in
        composer.attachmentQueue.enqueueImport {
          if let attachment = await AttachmentLoader.load(camera: result) { return .init(attachments: [attachment]) }
          return .init(failures: ["无法读取拍摄结果，请重新拍摄"])
        }
      }
      .ignoresSafeArea()
    }
    .sheet(isPresented: $showAiVoice) {
      AiVoiceSheet(session: session, chatId: chatId, initialText: composer.text, calls: model.calls) { sent in
        if composer.text.trimmingCharacters(in: .whitespacesAndNewlines) == sent { composer.text = "" }
      }
      .presentationDetents([.medium, .large])
    }
    #if !targetEnvironment(macCatalyst)
    .sheet(isPresented: $showStickers) {
      stickerPanel.presentationDetents([.medium, .large])
    }
    #endif
    .task { await open() }
    .task {
      guard let seq = openAt, !openAtDone else { return }
      openAtDone = true
      // 和经 MessageJumpHandler 新开的聊天页一样，等首屏出来再定位。
      _ = await jump(to: seq, delay: .milliseconds(items.isEmpty ? 1200 : 500))
    }
    .onAppear {
      if searchingFor == nil { history.resume(using: SessionChatHistoryPagingService(session: session, chatId: chatId)) }
      // 从下一级页面（群资料、个人资料）返回：焦点是系统还回来的。
      pasteQuietUntil = Date().addingTimeInterval(1.2)
      model.chatAppeared(visibleToken, chatId: chatId)
    }
    #if DEBUG
    // 调试：启动参数 -debugJump <chatId>:<seq>，打开这个会话后跳到那条消息。
    .task {
      // 只跳一次：聊天页每次重新出现 .task 都会再跑（从详情页回来时会覆盖掉别的跳转）。
      guard !DebugJumpOnce.done, let spec = UserDefaults.standard.string(forKey: "debugJump"), case let parts = spec.split(separator: ":"), parts.count == 2,
        Int64(parts[0]) == chatId, let seq = Int64(parts[1]) else { return }
      DebugJumpOnce.done = true
      try? await Task.sleep(for: .seconds(2))
      _ = await jump(to: seq)
    }
    .task { if VoiceRecorder.holdFakeRecording { try? await recorder.start() } }
    #endif
    .task(id: ChatMessageObservation.Request(limit: history.limit, retry: messageObservation.retry, anchor: historyWindow.anchor)) {
      if selfUin == 0, let d = try? session.store.dialog(chatId: chatId) {
        selfUin = (try? session.store.selfUin(qqAccountId: d.qqAccountID)) ?? 0
      }
      if let anchor = historyWindow.anchor { await observeHistoryWindow(anchor: anchor); return }
      let observedLimit = history.limit
      await messageObservation.observe(limit: observedLimit,
        using: SessionChatMessageObservationService(session: session, chatId: chatId)) { list in
          guard observedLimit == history.limit else { return }
          deliveredLimit = observedLimit
          // 群名片变化不显示（旧数据里存过的也藏掉）。
          items = list.filter { if case .event(let e) = $0 { e.kind != "card_change" } else { true } }
          lookup.update(items)
          itemsVersion += 1
          messageJump.updateRendered(Set(items.compactMap { if case .message(let m) = $0 { m.seq } else { nil } }), limit: observedLimit)
          noteNewMessages()
          markReadIfNeeded()
          restorePositionIfNeeded()
        }
    }
    .task {
      guard let d = try? session.store.dialog(chatId: chatId) else { return }
      do {
        for try await p in session.store.observePeer(for: d) { peer = p }
      } catch {}
    }
    #if targetEnvironment(macCatalyst)
    .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
      markReadIfNeeded()
    }
    #endif
    .onChange(of: ComposerText(composer)) { old, new in
      // 完整草稿移交不是删字，不能据旧页面的文字删除新草稿中的 @。
      guard old.identity == new.identity else { return }
      composer.textChanged(from: old.text, to: new.text)
      #if targetEnvironment(macCatalyst)
      // Mac：输入框上方的补全列表跟着筛选（见 MentionCompletion）。
      if isGroup { mentionCompletion.update(text: new.text, members: members, canMentionAll: true) }
      #else
      // 群里输入 "@"：弹出选人。
      if isGroup, new.text.hasSuffix("@"), new.text.count == old.text.count + 1 { composer.pickingMention = true }
      #endif
      // 删掉了的 "@名字" / "[表情]"：发送时找不到就当没有（见 Composer.segments）。
    }
    // 一次最多选 20 张 / 个，按选择的顺序逐条发出。
    .photosPicker(isPresented: $showPhotos, selection: $photoItems, maxSelectionCount: 20, selectionBehavior: .ordered, matching: .any(of: [.images, .videos]))
    .fileImporter(isPresented: $showFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
      let queue = composer.attachmentQueue
      switch result {
      case .success(let urls): queue.enqueueImport { await AttachmentLoader.load(files: urls) }
      case .failure(let error):
        if (error as? CocoaError)?.code != .userCancelled { queue.importError = error.localizedDescription }
      }
    }
    .onChange(of: photoItems) { _, items in
      guard !items.isEmpty else { return }
      photoItems = []
      // 选好的先放进输入框上方，点发送才发。
      composer.attachmentQueue.enqueueImport { await AttachmentLoader.load(photos: items) }
    }
    .onDisappear {
      messageObservation.cancel()
      messageJump.cancel()
      // 不关历史窗口：iPhone 上看大图是全屏覆盖，聊天页也会收到 onDisappear；关了的话看完图回来就被拉回最新
      // （2026-11-08 用户反馈）。窗口跟着页面状态一起释放，观察任务回来时按原锚点重新开始。
      history.cancel()
      retirePasteHint()
      model.chatDisappeared(visibleToken)
      voice.stop()
      recordingStartTask?.cancel()
      recordingStartTask = nil
      recorder.cancel()
      let previous = model.openChatId
      Task { await setActive(false, restoring: previous) }
    }
    .confirmationDialog(
      "以群管理身份撤回这条消息？群里所有人都会看到它被撤回。",
      isPresented: Binding(get: { confirmRecall != nil }, set: { if !$0 { confirmRecall = nil } }),
      titleVisibility: .visible,
      presenting: confirmRecall
    ) { m in
      Button("撤回", role: .destructive) { recall(m) }
    }
    .modifier(NumberActions(number: $tappedNumber, onProfile: { profileUser = ProfileTarget(userId: $0) }, onCopied: { show("已复制") }))
    .modifier(MessageJumpHandler(chatId: chatId) { seq in
      // 从详情页的查找、共享媒体跳回来：先收起详情页，再定位。
      // Mac 的资料在检查器里，聊天一直可见：不收起，方便接着看下一条结果。
      if !usesInspector { showInfo = false }
      showSearchList = false
      profileUser = nil
      Task {
        _ = await jump(to: seq, delay: .milliseconds(items.isEmpty ? 1200 : 500))
      }
    })
    .sheet(item: $albumTarget) { a in
      NavigationStack {
        AlbumMediaView(session: session, groupId: a.groupId, albumId: a.albumId, title: a.title)
          .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { albumTarget = nil } } }
      }
    }
    .modifier(UnsupportedSheet(item: $unsupportedItem))
    .alert("发送失败", isPresented: .constant(sendFailure != nil), presenting: sendFailure) { _ in
      Button("好") { sendError = nil; composer.attachmentQueue.error = nil }
    } message: { Text($0) }
  }

  private var attachmentImportError: Binding<String?> {
    Binding(get: {
      model.visibleChats.last?.token == visibleToken ? composer.attachmentQueue.importError : nil
    }, set: { error in
      if model.visibleChats.last?.token == visibleToken { composer.attachmentQueue.importError = error }
    })
  }

  private var sendFailure: String? {
    guard model.visibleChats.last?.token == visibleToken else { return nil }
    return sendError ?? composer.attachmentQueue.error
  }

  private var subtitle: String? {
    if model.isTyping(chatId) { return "正在输入…" }
    if isGroup, let count = peer?.memberCount, count > 0 { return "\(count) 人" }
    return nil
  }

  // MARK: 多选

  private var selectionBar: some View {
    HStack(spacing: 10) {
      Text("已选 \(selection.seqs.count) 条").font(.subheadline).foregroundStyle(.secondary)
      Spacer()
      Button("逐条转发", systemImage: "arrowshape.turn.up.right") {
        pendingForward = PendingForward(seqs: selection.seqs.sorted(), bundle: false)
      }
      .buttonStyle(.glass)
      Button("合并转发", systemImage: "tray.full") {
        pendingForward = PendingForward(seqs: selection.seqs.sorted(), bundle: true)
      }
      .buttonStyle(.glassProminent)
    }
    .disabled(selection.seqs.isEmpty)
    .padding(.horizontal, 14)
    .padding(.vertical, 10)
  }

  /// 多个目标也只发一个请求（服务端一次最多 20 个会话）。
  private func forward(_ pending: PendingForward, to targets: [Int64]) async {
    guard let first = targets.first else { return }
    var req = Qqbridge_V1_ForwardMessagesRequest()
    req.fromChatID = chatId
    req.seqs = pending.seqs
    req.toChatIds = targets
    req.bundle = pending.bundle
    do {
      let res = try await session.api.messages.forwardMessages(request: req, headers: session.api.headers).get()
      for entry in res.entries { try? session.store.upsertLocalOutbox(entry) }
      selection.end()
      let what = pending.bundle ? "合并转发" : pending.seqs.count > 1 ? "\(pending.seqs.count) 条消息" : "消息"
      if targets.count > 1 {
        model.showToast(AppToast(text: "已把\(what)转发到 \(targets.count) 个会话", chatId: nil))
      } else {
        let name = (try? session.store.dialogItems(limit: 5000))?.first { $0.id == first }?.title ?? "会话"
        model.showToast(AppToast(text: "已把\(what)转发到「\(name)」", chatId: first == chatId ? nil : first))
      }
    } catch {
      sendError = "转发失败：\(error)"
    }
  }

  // MARK: 禁言

  private enum MuteBlock {
    case me(until: Int64)
    case all
  }

  /// 发不了言的原因：自己被禁言；全员禁言且自己不是群主、管理员。
  private func muteBlock(at date: Date) -> MuteBlock? {
    guard isGroup, let p = peer else { return nil }
    if p.selfMutedUntil > Int64(date.timeIntervalSince1970) { return .me(until: p.selfMutedUntil) }
    if p.muteAll, p.selfRole != "owner", p.selfRole != "admin" { return .all }
    return nil
  }

  private func mutedBar(_ block: MuteBlock, now: Date) -> some View {
    HStack(spacing: 8) {
      Image(systemName: "speaker.slash.fill")
      switch block {
      case .me(let until):
        Text("你已被禁言，还剩 \(Format.remaining(Double(until) - now.timeIntervalSince1970))").monospacedDigit()
      case .all:
        Text("全员禁言中，只有群主和管理员可以发言")
      }
    }
    .font(.subheadline)
    .foregroundStyle(.secondary)
    .frame(maxWidth: .infinity)
    .padding(.vertical, 12)
    .glassEffect(.regular, in: Capsule())
    .padding(.horizontal, 12)
    .padding(.vertical, 8)
  }

  // MARK: 输入区

  private var inputArea: some View {
    VStack(spacing: 6) {
      // 全员禁言中、自己是群主 / 管理员：照常能发，提示一下。
      if isGroup, let p = peer, p.muteAll, p.selfRole == "owner" || p.selfRole == "admin" {
        Label("全员禁言中，你是\(p.selfRole == "owner" ? "群主" : "管理员")，仍可发言", systemImage: "speaker.slash")
          .font(.caption)
          .foregroundStyle(.secondary)
          .padding(.horizontal, 10).padding(.vertical, 4)
          .glassEffect(.regular, in: Capsule())
      }
      if composer.attachmentQueue.pendingImports > 0 {
        ProgressView("正在添加附件…").font(.caption).controlSize(.small)
          .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16)
      }
      if !composer.attachments.isEmpty {
        AttachmentTray(composer: composer)
      }
      if canPaste, inputFocused, composer.attachments.isEmpty {
        Button {
          if let a = AttachmentLoader.fromPasteboard() { composer.attachments.append(a) }
          PasteHint.offered = UIPasteboard.general.changeCount
          canPaste = false
        } label: {
          Label("粘贴图片", systemImage: "doc.on.clipboard").font(.footnote)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .glassEffect(.regular.interactive(), in: Capsule())
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
      }
      if let reply = composer.replyTo {
        HStack(spacing: 8) {
          Rectangle().fill(.tint).frame(width: 3)
          VStack(alignment: .leading, spacing: 1) {
            Text("回复 \(name(of: reply.senderID))").font(.caption.bold())
            Text(Format.preview(reply)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
          }
          Spacer()
          Button { composer.replyTo = nil } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
            #if targetEnvironment(macCatalyst)
            .accessibilityLabel("取消回复")
            .help("取消回复")
            #endif
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 16)
      }
      HStack(alignment: .bottom, spacing: 6) {
        if recorder.recording {
          RecordingBar(recorder: recorder)
        } else {
          #if targetEnvironment(macCatalyst)
          MacComposerMenu(menu: macAttachmentMenu).frame(width: 36, height: 40)
          #else
          // 左：附件（和 Telegram 一样是图标，不占大圆按钮）。
          Menu {
            // PhotosPicker 直接放进 Menu 不会弹出，改由按钮打开。
            if CameraPicker.isAvailable {
              Button("拍摄", systemImage: "camera") { showCamera = true }
            }
            Button("照片或视频", systemImage: "photo.on.rectangle") { showPhotos = true }
            Button("文件", systemImage: "doc") { showFiles = true }
            if isGroup { Button("AI 语音", systemImage: "waveform") { showAiVoice = true } }
            if let d = dialog, d.scene == .friend {
              Button("语音通话", systemImage: "phone") { Task { await model.calls.startCall(peerUin: d.peerID) } }
            }
            if isGroup { Button("@某人", systemImage: "at") { composer.text += "@" } }
          } label: {
            Image(systemName: "plus").font(.title3.weight(.medium)).frame(width: 36, height: 40)
          }
          .tint(.secondary)
          #endif
          // 中：输入框占满，右侧嵌着表情按钮。
          HStack(alignment: .bottom, spacing: 4) {
            // 实体键盘（iPhone 镜像等）回车发送；粘贴图片、文件变成附件。见 ComposerField。
            composerField
            Button { showStickers = true } label: {
              #if targetEnvironment(macCatalyst)
              Image(systemName: "face.smiling").font(.system(size: 17, weight: .medium)).foregroundStyle(.secondary).frame(width: 36, height: 40)
              #else
              Image(systemName: "face.smiling").font(.title3).foregroundStyle(.secondary).frame(width: 30, height: 40)
              #endif
            }
            #if targetEnvironment(macCatalyst)
            .buttonStyle(.plain).accessibilityLabel("表情与贴纸").help("表情与贴纸")
            // Mac：贴着表情按钮弹出，点别处收起（以前是窗口中间的模态表单）。
            .popover(isPresented: $showStickers, arrowEdge: .bottom) {
              stickerPanel.frame(width: 420, height: 460)
            }
            #endif
          }
          .padding(.leading, 14)
          .padding(.trailing, 6)
          #if targetEnvironment(macCatalyst)
          .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 18))
          .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(.quaternary, lineWidth: 1).allowsHitTesting(false) }
          #else
          .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 20))
          #endif
        }
        // 右：有字时发送，没字时按住录语音。
        if hasText, !recorder.recording {
          Button(action: sendAll) {
            Image(systemName: "arrow.up").font(.body.weight(.bold)).foregroundStyle(.white)
              .frame(width: 34, height: 34)
              .background(Circle().fill(Color.accentColor))
          }
          .buttonStyle(.plain)
          .frame(width: 36, height: 40)
          .disabled(composer.attachmentQueue.isSending || composer.attachmentQueue.pendingImports > 0)
          .accessibilityLabel("发送消息")
          #if targetEnvironment(macCatalyst)
          .help("发送消息（Return）")
          #endif
        } else {
          MicButton(recorder: recorder, onStart: startRecording, onFinish: finishRecording)
        }
      }
      .padding(.horizontal, 12)
      .overlay(alignment: .topLeading) { mentionSuggestions }
      .animation(.easeOut(duration: 0.12), value: mentionCompletion.isActive)
    }
    .padding(.vertical, 8)
  }

  // MARK: 打开与已读

  #if targetEnvironment(macCatalyst)
  private var macAttachmentMenu: UIMenu {
    var items: [UIMenuElement] = []
    if CameraPicker.isAvailable {
      items.append(UIAction(title: "拍摄", image: UIImage(systemName: "camera")) { _ in showCamera = true })
    }
    items.append(UIAction(title: "照片或视频", image: UIImage(systemName: "photo.on.rectangle")) { _ in showPhotos = true })
    items.append(UIAction(title: "文件", image: UIImage(systemName: "doc")) { _ in showFiles = true })
    if isGroup {
      items.append(UIAction(title: "AI 语音", image: UIImage(systemName: "waveform")) { _ in showAiVoice = true })
      items.append(UIAction(title: "@某人", image: UIImage(systemName: "at")) { _ in composer.text += "@" })
    }
    if let d = dialog, d.scene == .friend {
      items.append(UIAction(title: "语音通话", image: UIImage(systemName: "phone")) { _ in Task { await model.calls.startCall(peerUin: d.peerID) } })
    }
    return UIMenu(children: items)
  }
  #endif

  private func open() async {
    dialog = try? session.store.dialog(chatId: chatId)
    if let d = dialog {
      selfUin = (try? session.store.selfUin(qqAccountId: d.qqAccountID)) ?? 0
      lookup.attach(session.store, qqAccountId: d.qqAccountID)
    }
    wireActions()
    // 已读位置要在标已读之前记下来：之后的 @我 / 回复我 / @全体成员 就是要提示的。
    if let d = dialog {
      let pending = d.unreadMentions + d.unreadReplies + (d.mentionAllNotify ? d.unreadMentionAll : 0)
      if pending > 0 { Task { await loadMentions(after: d.readInboxMaxSeq, includeAll: d.mentionAllNotify) } }
    }
    async let active: Void = setActive(true)
    if let d = dialog, d.scene == .group { await members.load(session: session, groupId: d.peerID) }
    await active
    markReadIfNeeded()
  }

  private func refreshLatestMessages() async {
    latestError = nil
    do {
      try await session.sync.openChat(chatId)
      guard !Task.isCancelled else { return }
      await restoreAfterReset()
      markReadIfNeeded()
    } catch {
      // 离开页面或重连触发的新任务会取消旧任务，旧错误不能覆盖当前请求。
      guard !Task.isCancelled else { return }
      latestError = LoadState.describe(error)
    }
  }

  private var calendarSheet: some View {
    let initial = Date(timeIntervalSince1970: TimeInterval(scrollDayTime ?? Int64(Date().timeIntervalSince1970)))
    return ChatCalendarSheet(session: session, chatId: chatId, initial: initial) { unix in
      Task { await jump(toTime: unix) }
    }
  }

  /// 跳到某个时刻起的第一条消息（日历）。
  private func jump(toTime unix: Int64) async {
    var req = Qqbridge_V1_FindMessageByTimeRequest()
    req.chatID = chatId
    req.time = unix
    do {
      let res = try await session.api.messages.findMessageByTime(request: req, headers: session.api.headers).get()
      guard res.seq != 0 else { show("这段时间没有消息"); return }
      _ = await jump(to: res.seq, delay: .milliseconds(300))
    } catch {
      show(LoadState.describe(error))
    }
  }

  /// 查找结果的上一条 / 下一条（iPhone；Mac 的结果列表一直在检查器里）。
  @ViewBuilder private var searchNavigator: some View {
    if let state = model.existingChatSearch(chatId), state.navigating, !selection.active {
      ChatSearchNavigator(state: state, onJump: { seq in Task { _ = await jump(to: seq) } }, onList: {
        if opensFromSearchList { dismiss() } else { showSearchList = true }
      })
        .padding(.bottom, 12)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }
  }

  /// 上报正在看的位置（Mac 跨启动恢复用）。在最底下报 nil；历史窗口里也报屏幕中间那条，恢复时会重新打开那一段。
  private func reportPosition() {
    guard let onPositionChange, restoredPosition == nil || positionRestoreDone else { return }
    onPositionChange(atBottom && !historyWindow.isActive ? nil : visibleAnchor.seq)
  }

  /// 首屏出来后滚到 restoredPosition：近的在最新那段里往上接，远的开历史窗口；都不闪高亮。只做一次。
  private func restorePositionIfNeeded() {
    guard let seq = restoredPosition, !positionRestoreStarted, !items.isEmpty else { return }
    positionRestoreStarted = true
    Task {
      // 那条已经没了（撤回清理、被裁剪）就停在最新，不弹「无法定位消息」。
      if !(await jump(to: seq, quiet: true)), messageJump.failure?.seq == seq { messageJump.dismissFailure() }
      positionRestoreDone = true
    }
  }

  /// 追平时会话被重置（服务端说变化太多）：正在看的那段留在本机但不再和最新相连，改成历史窗口显示它，滚回原来那条。
  private func restoreAfterReset() async {
    guard !atBottom, !historyWindow.isActive, let seq = visibleAnchor.seq,
      let local = try? session.store.loadedRange(chatId: chatId, containing: seq), !local.isNewest else { return }
    quietTarget = seq
    if await historyWindow.open(at: seq, using: windowService) != .opened { quietTarget = nil }
  }

  // MARK: 有人@我、回到底部

  private var newMessageCount: Int {
    items.reduce(0) { n, item in
      if case .message(let m) = item, m.seq > bottomMark, m.senderID != selfUin { return n + 1 }
      return n
    }
  }

  static func icon(_ kind: MentionTarget.Kind) -> String {
    switch kind {
    case .reply: "arrowshape.turn.up.left.fill"
    case .me: "at"
    case .all: "megaphone.fill"
    }
  }

  private func loadMentions(after seq: Int64, includeAll: Bool) async {
    var req = Qqbridge_V1_ListUnreadMentionsRequest()
    req.chatID = chatId
    req.afterSeq = seq
    guard let res = try? await session.api.messages.listUnreadMentions(request: req, headers: session.api.headers).get() else { return }
    let found = res.mentions.compactMap { MentionTarget(seq: $0.seq, flags: $0.flags, includeAll: includeAll) }
    // 和打开后新来的合在一起，最新的在最前。
    mentions = MentionTarget.merge(mentions, found)
  }

  /// 新到的消息：不在底部时，里面的 @我 / 回复我 / @全体成员 加进"有人@我"（最新的在最前）。
  private func noteNewMessages() {
    guard !historyWindow.isActive, let last = items.lastMessageSeq else { return }
    if newestSeen == 0 {
      newestSeen = last
      if bottomMark == 0 { bottomMark = last }
      return
    }
    guard last > newestSeen else { return }
    let includeAll = dialog?.mentionAllNotify ?? true
    if !atBottom {
      let fresh = items.compactMap { item -> MentionTarget? in
        guard case .message(let m) = item, m.seq > newestSeen, m.senderID != selfUin, m.state != .recalled else { return nil }
        return MentionTarget(seq: m.seq, flags: m.flags, includeAll: includeAll)
      }
      mentions = MentionTarget.merge(mentions, fresh)
    } else {
      bottomMark = last
    }
    // 定位尚未滚动时可能仍在底部，也要保住正在等待显示的目标。
    if !atBottom || searchingFor != nil {
      let arrived = items.reduce(0) { n, item in if case .message(let m) = item, m.seq > newestSeen { n + 1 } else { n } }
      if arrived > 0 { history.includeNewMessages(arrived) }
    }
    newestSeen = last
  }

  private func jumpToNextMention() {
    guard let target = mentions.first, searchingFor == nil else { return }
    Task {
      // 跳到了才从按钮里移掉、标为已看；找不到（出错）就留着，下次再点接着找。
      if await jump(to: target.seq) {
        mentions.removeAll { $0.seq == target.seq }
        mentionsSeen([target.seq], force: true)
      }
    }
  }

  /// 看到了的 @：从"有人@我"里移掉，并告诉服务端（不再算未读 @，已读位置不动）。
  /// force：不管在不在屏幕上（点按钮跳过去、全部标为已看）。
  private func mentionsSeen(_ seqs: Set<Int64>, force: Bool = false) {
    #if targetEnvironment(macCatalyst)
    guard force || (UIApplication.shared.applicationState == .active && model.openChatId == chatId) else { return }
    #endif
    let hits = force ? seqs : Set(mentions.map(\.seq)).intersection(seqs)
    if !force { mentions.removeAll { hits.contains($0.seq) } }
    let fresh = hits.subtracting(seenMentions)
    guard !fresh.isEmpty else { return }
    seenMentions.formUnion(fresh)
    var req = Qqbridge_V1_MarkMentionsSeenRequest()
    req.chatID = chatId
    req.seqs = Array(fresh)
    Task { _ = await session.api.messages.markMentionsSeen(request: req, headers: session.api.headers) }
  }

  /// 只看剪贴板里有没有图片（不读内容，不会弹出"允许粘贴"）。同一份剪贴板内容只提示一次，6 秒后自己收起。
  private func checkPasteboard() {
    let pb = UIPasteboard.general
    guard pb.changeCount != PasteHint.offered else {
      canPaste = false
      return
    }
    canPaste = (!PasteboardMedia.hasFileURLs && pb.hasImages) || pb.contains(pasteboardTypes: [MediaPasteboard.type])
    guard canPaste else { return }
    pasteHintTimer?.cancel()
    pasteHintTimer = Task {
      try? await Task.sleep(for: .seconds(6))
      if !Task.isCancelled { retirePasteHint() }
    }
  }

  /// 打开弹窗 / 资料卡时收起提示；关掉时接下来一小会儿里自动还回来的焦点不提示。
  private func quietPasteHint(opening: Bool) {
    if opening { retirePasteHint() } else { pasteQuietUntil = Date().addingTimeInterval(1.2) }
  }

  /// 这份剪贴板内容不再提示。
  private func retirePasteHint() {
    guard canPaste else { return }
    PasteHint.offered = UIPasteboard.general.changeCount
    canPaste = false
  }

  private func galleryImages() -> [MediaTarget] {
    items.flatMap { item -> [MediaTarget] in
      guard case .message(let m) = item, m.state != .recalled else { return [] }
      return m.segments.compactMap { seg in
        guard case .image(let i) = seg.kind, !i.sticker else { return nil }
        return MediaTarget(kind: .image, media: i.media, chatId: chatId, seq: m.seq)
      }
    }
  }

  private func showScrollDay(_ time: Int64?) {
    scrollDayHide?.cancel()
    if let time {
      let day = Format.dayBadge(time)
      if day != scrollDay { scrollDay = day }
      scrollDayTime = time
    } else {
      // 停下后多留一会儿，方便点它打开日历。
      scrollDayHide = Task {
        try? await Task.sleep(for: .seconds(2.5))
        if !Task.isCancelled { scrollDay = nil }
      }
    }
  }

  private func copyMedia(_ media: Qqbridge_V1_MediaInfo, sticker: Bool) async {
    let sha = media.state == .stored && !media.sha256.isEmpty ? media.sha256 : (media.thumbSha256.isEmpty ? nil : media.thumbSha256)
    guard let sha, let file = try? await session.media.file(for: sha, chatId: chatId), let data = try? Data(contentsOf: file) else {
      show("图片还没下载好")
      return
    }
    MediaPasteboard.copy(data, sha256: sha, sticker: sticker)
    show("已复制")
  }

  /// 加到"我的表情"：原图还没下载就先让服务端从 QQ 拉。
  private func addSticker(_ media: Qqbridge_V1_MediaInfo, seq: Int64) async {
    var sha = media.state == .stored ? media.sha256 : ""
    if sha.isEmpty {
      var ref = Qqbridge_V1_MediaRef()
      ref.chatID = chatId
      ref.seq = seq
      ref.ord = media.ord
      var req = Qqbridge_V1_RequestMediaRequest()
      req.refs = [ref]
      req.original = true
      let res = try? await session.api.media.requestMedia(request: req, headers: session.api.headers).get()
      sha = res?.media.first.flatMap { $0.state == .stored ? $0.sha256 : nil } ?? ""
    }
    guard !sha.isEmpty else {
      show("这张图已经拿不到了")
      return
    }
    var req = Qqbridge_V1_AddStickerRequest()
    req.sha256 = sha
    do {
      _ = try await session.api.media.addSticker(request: req, headers: session.api.headers).get()
      show("已添加到我的表情")
    } catch {
      show("添加失败：\(LoadState.describe(error))")
    }
  }

  @ViewBuilder private var historyFailure: some View {
    if let error = messageObservation.error {
      ChatHistoryFailure(title: "消息列表更新中断", message: error, retry: messageObservation.restart, retryLabel: "重新订阅消息列表")
        .padding(.bottom, 6)
    } else if let error = latestError {
      ChatHistoryFailure(title: "最新消息同步失败", message: error, retry: { latestRequest = UUID() }, retryLabel: "重新同步最新消息")
        .padding(.bottom, 6)
    } else if let error = historyWindow.error, !historyWindow.isLoading, notice == nil {
      ChatHistoryFailure(message: error, retry: retryHistoryWindow, dismiss: historyWindow.dismissError)
        .padding(.bottom, 6)
    } else if let failure = messageJump.failure, notice == nil {
      ChatHistoryFailure(title: "无法定位消息", message: failure.message, retry: { Task { await jump(to: failure.seq) } }, dismiss: messageJump.dismissFailure, retryLabel: "重新定位消息")
        .padding(.bottom, 6)
    } else if let error = history.error, !history.isLoading, searchingFor == nil, notice == nil {
      ChatHistoryFailure(message: error, retry: retryHistory)
        .padding(.bottom, 6)
    }
  }

  /// 打开文件失败的一句话：不是发送失败，不弹「发送失败」，也不露 MediaCacheError 错误 0 这种内部名字。
  /// 2026-10-25 弱网实测：刚发出、QQ 还没确认的文件点开时服务端不给签名，原来弹「发送失败 · …MediaCacheError 错误 0」。
  static func fileOpenFailure(_ error: Error) -> String {
    switch error {
    case MediaCacheError.notAvailable: "文件暂时拿不到"
    case is URLError: "网络不好，文件没下下来"
    default: "文件打不开"
    }
  }

  private func show(_ text: String) {
    notice = text
    Task {
      try? await Task.sleep(for: .seconds(2))
      if notice == text { notice = nil }
    }
  }

  /// 回到底部、停了一会儿：把翻页时加载的大量旧消息收回到最近一屏，免得列表越翻越重。
  private func trimIfStillAtBottom() {
    guard history.limit > 120, !historyWindow.isActive else { return }
    Task {
      try? await Task.sleep(for: .seconds(1.5))
      guard atBottom, searchingFor == nil, !history.isLoading else { return }
      history.trim()
    }
  }

  /// quiet：恢复位置用，只滚过去，不闪高亮、失败不提示。
  @discardableResult
  private func jump(to seq: Int64, delay: Duration = .zero, quiet: Bool = false) async -> Bool {
    if historyWindow.isActive {
      if historyWindow.contains(seq) {
        scrollToMessage(seq)
        return true
      }
      returnToLatest(scroll: false)
    }
    guard await needsHistoryWindow(seq) else { return await jumpInLatest(to: seq, delay: delay, quiet: quiet) }
    if delay > .zero { try? await Task.sleep(for: delay) }
    messageJump.cancel()
    if quiet { quietTarget = seq }
    switch await historyWindow.open(at: seq, using: windowService) {
    case .opened:
      // 列表观察到这条消息时再滚过去（observeHistoryWindow）。
      return true
    case .inNewest:
      if quiet { quietTarget = nil }
      return await jumpInLatest(to: seq, quiet: quiet)
    case .failed(let message):
      if quiet { quietTarget = nil }
      if !message.isEmpty, !quiet { show("无法定位消息：\(message)") }
      return false
    }
  }

  /// 目标离最新那段远（不在最新那段、并且差一千多条或是备份导入的负 seq）：打开历史窗口，不从最新一页页往上接。
  /// 首屏还没建立时先追平一次，免得把「本地还空着」当成「很远」。
  private func needsHistoryWindow(_ seq: Int64) async -> Bool {
    guard seq != 0 else { return false }
    if (try? session.store.chatState(chatId: chatId).loadedRanges.isEmpty) ?? true {
      try? await session.sync.catchUpChat(chatId)
    }
    guard let newest = try? session.store.chatState(chatId: chatId).loadedRanges.last else { return false }
    if seq >= newest.lo { return false }
    return seq < 0 || newest.lo - seq > 1000
  }

  /// 历史窗口里滚到底部附近：往下接一页（单独成属性，见 lessons L5）。
  private var reachBottomAction: (() -> Void)? {
    guard historyWindow.isActive else { return nil }
    return { loadNewerInWindow() }
  }

  private var bottomButtonCount: Int { historyWindow.isActive ? 0 : newMessageCount }

  private func bottomButtonTapped() {
    messageJump.cancel()
    if historyWindow.isActive { returnToLatest(); return }
    bottomMark = items.lastMessageSeq ?? bottomMark
    scrollRequest = ChatScrollRequest(target: .bottom)
  }

  private var windowService: SessionChatHistoryWindowService { SessionChatHistoryWindowService(session: session, chatId: chatId) }

  private var loadingText: String {
    if historyWindow.opening || searchingFor != nil { return "正在查找消息…" }
    if historyWindow.loadingNewer { return "正在加载更新的消息" }
    return "正在加载更早的消息"
  }

  private func scrollToMessage(_ seq: Int64) {
    scrollRequest = ChatScrollRequest(target: .item("m\(seq)"))
    highlight.flash(seq)
  }

  /// 历史窗口的一次快照：显示这一段；等着的目标出现了就滚过去；往下接到了最新那段就回到正常显示，位置不动。
  private func observeHistoryWindow(anchor: Int64) async {
    await messageObservation.observeWindow(anchor: anchor,
      using: SessionChatMessageObservationService(session: session, chatId: chatId)) { snapshot in
        guard historyWindow.anchor == anchor else { return }
        guard snapshot.range != nil else {
          // 本地这一段没了（被裁剪、会话重置）：回到最新。
          returnToLatest()
          show("那段历史已从本机清掉，回到最新")
          return
        }
        items = snapshot.items.filter { if case .event(let e) = $0 { e.kind != "card_change" } else { true } }
        lookup.update(items)
        itemsVersion += 1
        historyWindow.update(range: snapshot.range)
        if let target = historyWindow.pendingTarget, items.contains(where: { if case .message(let m) = $0 { m.seq == target } else { false } }) {
          historyWindow.pendingTarget = nil
          if quietTarget == target {
            quietTarget = nil
            scrollRequest = ChatScrollRequest(target: .item("m\(target)"))
          } else {
            scrollToMessage(target)
          }
        }
        if snapshot.joinsNewest, historyWindow.pendingTarget == nil { leaveWindowKeepingPosition() }
      }
  }

  /// 往下翻到和最新那段接上了：改回正常显示（显示的条数覆盖到这一段的开头，列表内容不变、位置不跳）。
  private func leaveWindowKeepingPosition() {
    let count = items.reduce(0) { n, item in if case .message = item { n + 1 } else { n } }
    history.reveal(through: count + 20)
    historyWindow.close()
    newestSeen = 0
  }

  /// 点了「回到最新」：关掉历史窗口，滚到最底下。
  private func returnToLatest(scroll: Bool = true) {
    historyWindow.close()
    newestSeen = 0
    if scroll { scrollRequest = ChatScrollRequest(target: .bottom) }
  }

  private func loadNewerInWindow() {
    Task { await historyWindow.loadNewer(using: windowService) }
  }

  private func retryHistoryWindow() {
    historyWindow.dismissError()
    Task {
      await historyWindow.loadOlder(using: windowService)
      await historyWindow.loadNewer(using: windowService)
    }
  }

  /// 在最新那段里定位（目标不远：从最新一页页往上接）。
  @discardableResult
  private func jumpInLatest(to seq: Int64, delay: Duration = .zero, quiet: Bool = false) async -> Bool {
    await messageJump.jump(to: seq, delay: delay,
      using: SessionChatMessageJumpService(session: session, chatId: chatId), history: history) { target in
      scrollRequest = ChatScrollRequest(target: .item("m\(target)"))
      if !quiet { highlight.flash(target) }
    }
  }

  /// 看到最底部了：标已读到最后一条消息（同一位置只标一次）。
  private func markReadIfNeeded() {
    #if targetEnvironment(macCatalyst)
    // Mac keeps syncing while another app is active; arrival is not evidence of reading.
    guard UIApplication.shared.applicationState == .active, model.openChatId == chatId else { return }
    #endif
    // 历史窗口的底部不是最新消息：看到了也不算读到最新。
    guard atBottom, !historyWindow.isActive, let last = items.lastMessageSeq, last > lastMarked else { return }
    guard (dialog?.unreadCount ?? 1) > 0 || last > (dialog?.readInboxMaxSeq ?? 0) else { return }
    lastMarked = last
    Task { _ = try? await session.api.markRead(chatId: chatId, maxSeq: last) }
  }

  private func wireActions() {
    actions.reply = { m in
      composer.replyTo = m
      inputFocused = true
    }
    actions.mention = { userId in
      composer.insertMention(userId: userId, name: name(of: userId))
      inputFocused = true
    }
    actions.showProfile = { profileUser = ProfileTarget(userId: $0) }
    actions.openNumber = { tappedNumber = $0 }
    actions.openAlbum = { albumTarget = $0 }
    actions.openUnsupported = { unsupportedItem = $0 }
    actions.openContact = { card in
      switch card.kind {
      case .user: profileUser = ProfileTarget(userId: card.uin)
      case .group:
        // 还没有「按群号看别人的群」的资料页：先复制群号。
        UIPasteboard.general.string = String(card.uin)
        show("已复制群号 \(card.uin)")
      }
    }
    actions.botButton = { button, botId in pressBotButton(button, botId: botId) }
    actions.react = { m, emoji in
      Task {
        var req = Qqbridge_V1_ReactRequest()
        req.chatID = chatId
        req.seq = m.seq
        req.emojiID = emoji
        req.add = !m.reactions.contains { $0.emojiID == emoji && $0.me }
        if let res = try? await session.api.messages.react(request: req, headers: session.api.headers).get() {
          try? session.store.applyChat(chatId: chatId, messages: [res.message], events: [], newChatPts: nil)
        }
      }
    }
    actions.pickReaction = { m in reactingTo = m }
    actions.recall = { m in
      // 普通撤回直接撤；用群主 / 管理员权限撤回的（别人的，或自己超过 2 分钟的）先确认。
      if Date().timeIntervalSince1970 - Double(m.time) < 120, m.senderID == selfUin { recall(m) } else { confirmRecall = m }
    }
    actions.openMedia = { t in
      var t = t
      // 图片：把列表里已加载的照片（不含表情）按时间排好，查看器里可以左右翻。
      if t.kind == .image { t.gallery = galleryImages() }
      mediaTarget = t
    }
    actions.jumpTo = { seq in await jump(to: seq) }
    actions.copyMedia = { media, sticker in Task { await copyMedia(media, sticker: sticker) } }
    actions.addSticker = { media, seq in Task { await addSticker(media, seq: seq) } }
    actions.forward = { m in pendingForward = PendingForward(seqs: [m.seq], bundle: false) }
    actions.openFile = { file in
      Task {
        // 原件可能已清理（按需会话），下载接口会当场从 QQ 拉回；拿不到就提示。
        do {
          #if targetEnvironment(macCatalyst)
          fileURL = try await MacDownloads.shared.file(sha: file.media.sha256, name: file.name, session: session)
          #else
          let cached = try await session.media.file(for: file.media.sha256, chatId: chatId)
          fileURL = try SafeFileName.temporaryCopy(of: cached, name: file.name)
          #endif
        } catch {
          show(Self.fileOpenFailure(error))
        }
      }
    }
    #if targetEnvironment(macCatalyst)
    actions.revealFile = { file in
      Task {
        do { MacDownloads.reveal(try await MacDownloads.shared.file(sha: file.media.sha256, name: file.name, session: session)) }
        catch { show(Self.fileOpenFailure(error)) }
      }
    }
    #endif
    actions.playVoice = { record, id in
      guard !callUsesAudio else { show("通话期间暂停语音播放"); return }
      guard !VoiceRecorder.isBusy, recordingStartTask == nil else { show("录音期间暂停语音播放"); return }
      voice.toggle(record, id: id, session: session)
    }
    #if targetEnvironment(macCatalyst)
    // Mac：独立窗口，可以边看边聊（见 MacForwardWindow.swift）。
    actions.openForward = { [session, chatId] m in
      let title = m.segments.lazy.compactMap { if case .forward(let f) = $0.kind { f.title } else { nil } }.first ?? ""
      MacForwardWindows.shared.open(.init(session: session, chatId: chatId, seq: m.seq, title: title))
    }
    #else
    actions.openForward = { forwardMessage = $0 }
    #endif
  }

  /// 机器人按钮：链接用浏览器打开；指令按钮在群里要 @ 机器人（官方机器人只收 @ 它的消息），enter 的直接发，否则填进输入框；回调按钮只能在 QQ 里点。
  private func pressBotButton(_ b: BotButton, botId: Int64) {
    switch b.type {
    case 0:
      if let url = URL(string: b.data), url.scheme?.hasPrefix("http") == true { UIApplication.shared.open(url) } else { show("这个链接打不开") }
    case 2:
      if b.enter {
        var segs: [Qqbridge_V1_OutgoingSegment] = []
        if isGroup {
          var at = Qqbridge_V1_OutgoingSegment()
          at.mentionUserID = botId
          segs.append(at)
        }
        var text = Qqbridge_V1_OutgoingSegment()
        text.text = (isGroup ? " " : "") + b.data
        segs.append(text)
        scrollToBottomAfterSend()
        Task {
          do { try await session.sender.send(chatId: chatId, segments: segs) } catch { sendError = "\(error)" }
        }
      } else {
        if isGroup { composer.insertMention(userId: botId, name: name(of: botId)) }
        composer.text += b.data
        inputFocused = true
      }
    default:
      show("这个按钮只能在 QQ 里使用")
    }
  }

  /// 自己发了消息：回到最底下看到它（往上翻着看历史时也一样）。
  private func scrollToBottomAfterSend() {
    messageJump.cancel()
    bottomMark = items.lastMessageSeq ?? bottomMark
    scrollRequest = ChatScrollRequest(target: .bottom)
  }

  private func name(of userId: Int64) -> String {
    if userId == selfUin { return "我" }
    return members.displayName(userId) ?? (try? session.store.userName(qqAccountId: dialog?.qqAccountID ?? 0, userId: userId)) ?? String(userId)
  }

  // MARK: 发送

  private var hasText: Bool { !composer.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !composer.attachments.isEmpty }

  private func startRecording() {
    guard recordingStartTask == nil, !recorder.recording else { return }
    guard !callUsesAudio else { show("通话期间无法录制语音"); return }
    guard !VoiceRecorder.isBusy else { show("已有语音正在录制"); return }
    VoicePlayer.stopCurrent()
    recorder.onAutoFinish = { finishRecording(cancelled: false) }
    recordingStartTask = Task {
      // 失败弹窗可能中断按住手势；启动结束即释放入口，旧取消任务不能清掉下一次任务。
      defer { if !Task.isCancelled { recordingStartTask = nil } }
      do {
        try await recorder.start()
      } catch {
        guard !Task.isCancelled else { return }
        sendError = (error as? VoiceRecorder.StartError) == .denied ? "没有麦克风权限：请在系统设置里允许 BetterChat 使用麦克风" : "录不了音：没有找到可用的麦克风"
      }
    }
  }

  private func finishRecording(cancelled: Bool) {
    recordingStartTask?.cancel()
    recordingStartTask = nil
    if cancelled || recorder.willCancel {
      recorder.cancel()
      return
    }
    guard let (url, duration) = recorder.finish() else { return }
    scrollToBottomAfterSend()
    Task {
      defer { try? FileManager.default.removeItem(at: url) }
      do {
        let data = try Data(contentsOf: url)
        let uploaded = try await session.api.upload(data, mime: "audio/mp4", name: "voice.m4a")
        var seg = Qqbridge_V1_OutgoingSegment()
        seg.record.sha256 = uploaded.sha256
        seg.record.durationSec = UInt32(duration.rounded())
        try await session.sender.send(chatId: chatId, segments: [seg])
      } catch {
        sendError = "语音发送失败：\(error)"
      }
    }
  }

  /// 点发送：先把附件逐个上传、发出（每个一条；第一条带回复），再发文字。
  /// 实体键盘的回车：有字或有附件就发出去。
  private func submitFromKeyboard() {
    guard hasText || !composer.attachments.isEmpty, !recorder.recording else { return }
    sendAll()
  }

  /// 粘贴（⌘V / 长按菜单）：图片直接放进附件；文件读出来后放进附件。返回 false 时照常粘贴文字。
  private func pasteMedia() -> Bool {
    if let a = AttachmentLoader.fromPasteboard() {
      composer.attachmentQueue.enqueueImport { .init(attachments: [a]) }
      retirePasteHint()
      return true
    }
    let pb = UIPasteboard.general
    guard PasteboardMedia.hasFileURLs || (!pb.hasStrings && !pb.itemProviders.isEmpty) else { return false }
    retirePasteHint()
    let source = AttachmentLoader.capturePasteboardFiles()
    composer.attachmentQueue.enqueueImport {
      var result = await AttachmentLoader.load(pasteboard: source)
      if result.attachments.isEmpty && result.failures.isEmpty { result.failures = ["剪贴板里的内容没法发送"] }
      return result
    }
    return true
  }

  private func sendAll() {
    #if targetEnvironment(macCatalyst)
    let source = composer
    let queue = source.attachmentQueue
    guard !queue.isSending, queue.pendingImports == 0 else { return }
    let pending = source.attachments.filter { if case .uploading = $0.state { false } else { true } }
    guard !pending.isEmpty else {
      sendText()
      return
    }
    var reply = source.replyTo?.seq
    let segments = source.segments()
    let sentText = source.text
    scrollToBottomAfterSend()
    guard queue.start({
      for a in pending {
        if await send(a, replyTo: reply, composer: source) { reply = nil }
      }
      if !segments.isEmpty {
        do { try await session.sender.send(chatId: chatId, segments: segments, replyToSeq: reply) }
        catch { queue.error = LoadState.describe(error) }
      }
    }) else { return }
    // 同步占住整批附件，第二次点击与快捷键都不能重复排队。
    for a in pending { source.update(a.id, .uploading(0)) }
    source.reset()
    clearCommittedText(sentText, in: source)
    #else
    let source = composer
    guard source.attachmentQueue.pendingImports == 0 else { return }
    guard !source.attachments.isEmpty, let uploads = model.uploads else {
      sendText()
      return
    }
    let segments = source.segments()
    let sentText = source.text
    var drafts = source.attachments.map(\.uploadDraft)
    if !segments.isEmpty { drafts.append(UploadDraft(kind: .text, source: .text(segments))) }
    do {
      // 之后的上传、失败、重试都在气泡上，和这个页面无关。
      try uploads.enqueue(drafts, chatId: chatId, replyTo: source.replyTo?.seq)
    } catch {
      sendError = "没能开始发送：\(LoadState.describe(error))"
      return
    }
    scrollToBottomAfterSend()
    source.attachments = []
    source.reset()
    clearCommittedText(sentText, in: source)
    #endif
  }

  #if targetEnvironment(macCatalyst)
  /// 上传并发出一个附件；成功后从预览条移除。
  private func send(_ a: Attachment, replyTo: Int64?, composer: Composer) async -> Bool {
    await AttachmentSending.send(a, chatId: chatId, replyTo: replyTo, composer: composer,
      service: SessionAttachmentSendingService(session: session))
  }
  #endif

  private func sendText() {
    let composer = composer
    let segments = composer.segments()
    guard !segments.isEmpty else { return }
    scrollToBottomAfterSend()
    let reply = composer.replyTo?.seq
    let sentText = composer.text
    composer.reset()
    clearCommittedText(sentText, in: composer)
    // 失败显示在消息上（红色 ! 和原因，点了重发），不再另外弹窗。
    Task { try? await session.sender.send(chatId: chatId, segments: segments, replyToSeq: reply) }
  }

  private func clearCommittedText(_ sentText: String, in composer: Composer) {
    // 中文输入法还有没上屏的候选字时，清空后输入法会把字再提交回来：内容还是刚发出去的那段就再清一次。
    Task {
      for delay in [50, 200] {
        try? await Task.sleep(for: .milliseconds(delay))
        if !sentText.isEmpty, composer.text == sentText || sentText.hasPrefix(composer.text) && !composer.text.isEmpty { composer.text = "" }
      }
    }
  }

  private func recall(_ m: Qqbridge_V1_Message) {
    Task {
      var req = Qqbridge_V1_RecallMessageRequest()
      req.chatID = chatId
      req.seq = m.seq
      do {
        _ = try await session.api.messages.recallMessage(request: req, headers: session.api.headers).get()
      } catch {
        sendError = "撤回失败：\(LoadState.describe(error))"
      }
    }
  }

  private func sendSticker(_ sticker: Qqbridge_V1_Sticker) {
    guard !sticker.sha256.isEmpty else { return }
    var seg = Qqbridge_V1_OutgoingSegment()
    seg.image.sha256 = sticker.sha256
    seg.image.sticker = true
    seg.image.summary = sticker.desc.isEmpty ? "[动画表情]" : sticker.desc
    scrollToBottomAfterSend()
    Task {
      try? await session.sender.send(chatId: chatId, segments: [seg])
    }
  }

  nonisolated static func jpeg(_ image: UIImage) -> Data? {
    let maxSide: CGFloat = 2560
    let scale = min(1, maxSide / max(image.size.width, image.size.height))
    let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
    let renderer = UIGraphicsImageRenderer(size: size)
    return renderer.jpegData(withCompressionQuality: 0.85) { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
  }

  // MARK: 翻页

  /// 往上翻页：本地还有更早的就先放宽窗口，没有了再向服务端要（服务端没有的会现场向 QQ 拉）。
  private func loadOlder() {
    guard searchingFor == nil else { return }
    if historyWindow.isActive {
      Task { await historyWindow.loadOlder(using: windowService) }
      return
    }
    guard deliveredLimit == history.limit else { return }
    history.load(using: SessionChatHistoryPagingService(session: session, chatId: chatId))
  }

  private func retryHistory() {
    history.load(using: SessionChatHistoryPagingService(session: session, chatId: chatId), retry: true)
  }

  /// 告诉服务端正在看哪个会话：它的媒体优先下载，头像按需刷新。
  private func setActive(_ active: Bool, restoring previous: Int64? = nil) async {
    var req = Qqbridge_V1_SetActiveChatRequest()
    req.chatID = active ? chatId : (previous ?? 0)
    _ = await session.api.dialogs.setActiveChat(request: req, headers: session.api.headers)
  }
}

struct ProfileTarget: Identifiable {
  let userId: Int64
  var id: Int64 { userId }
}

extension Qqbridge_V1_Message: @retroactive Identifiable {
  public var id: String { "\(chatID):\(seq)" }
}

extension [ChatItem] {
  var lastMessageSeq: Int64? {
    for item in reversed() { if case .message(let m) = item { return m.seq } }
    return nil
  }

  var firstMessageSeq: Int64? {
    for item in self { if case .message(let m) = item { return m.seq } }
    return nil
  }
}

struct PendingForward: Identifiable {
  let seqs: [Int64]
  let bundle: Bool
  var id: String { "\(bundle):\(seqs)" }
}

/// 聊天页右下角的圆形玻璃按钮，右上角带个蓝色数字。
/// 聊天页右下角的圆形浮动按钮（回到底部、有人@我）。带 menu 时长按弹出贴着按钮的小菜单
/// （Menu 的 primaryAction：点一下照常执行；不用 contextMenu——那会把按钮拎出来、整屏变暗，菜单离按钮很远）。
struct FloatingChatButton<MenuContent: View>: View {
  let systemImage: String
  let count: Int
  let action: () -> Void
  @ViewBuilder var menu: () -> MenuContent

  var body: some View {
    Group {
      if MenuContent.self == EmptyView.self {
        Button(action: action) { icon }
          .buttonStyle(.plain)
      } else {
        Menu { menu() } label: { icon } primaryAction: { action() }
          .menuStyle(.button)
          .buttonStyle(.plain)
      }
    }
    .foregroundStyle(.tint)
    .glassEffect(.regular.interactive(), in: Circle())
    .overlay(alignment: .topTrailing) {
      if count > 0 {
        Text(count > 99 ? "99+" : "\(count)")
          .font(.caption2.bold().monospacedDigit())
          .foregroundStyle(.white)
          .padding(.horizontal, 5)
          .frame(minWidth: 18, minHeight: 18)
          .background(Color.accentColor, in: Capsule())
          .offset(x: 6, y: -6)
          .allowsHitTesting(false)
      }
    }
  }

  private var icon: some View {
    Image(systemName: systemImage)
      .font(.system(size: 18, weight: .semibold))
      .frame(width: 46, height: 46)
      .contentShape(Circle())
  }
}

extension FloatingChatButton where MenuContent == EmptyView {
  init(systemImage: String, count: Int, action: @escaping () -> Void) {
    self.init(systemImage: systemImage, count: count, action: action, menu: { EmptyView() })
  }
}

/// 已经提示过（或用掉了）的剪贴板内容（UIPasteboard.changeCount）：整个 App 里同一份内容只提示一次，
/// 弹窗、资料页关掉后输入框重新获得焦点、换个会话时都不会再冒出来。
@MainActor enum PasteHint {
  static var offered: Int?
}

/// 点了消息里的号码：查看 QQ 用户、拨打手机号、复制。
struct NumberActions: ViewModifier {
  @Binding var number: String?
  let onProfile: (Int64) -> Void
  let onCopied: () -> Void

  func body(content: Content) -> some View {
    content.confirmationDialog(
      number ?? "",
      isPresented: Binding(get: { number != nil }, set: { if !$0 { number = nil } }),
      titleVisibility: .visible,
      presenting: number
    ) { n in
      if Linkify.isQQ(n), let id = Int64(n) {
        Button("查看 QQ 用户", systemImage: "person.crop.circle") { onProfile(id) }
      }
      if Linkify.isPhone(n), let tel = URL(string: "tel://\(n)") {
        Button("拨打电话", systemImage: "phone") { UIApplication.shared.open(tel) }
      }
      Button("复制", systemImage: "doc.on.doc") {
        UIPasteboard.general.string = n
        onCopied()
      }
    }
  }
}

/// 群相册卡片指向的相册。
struct AlbumRef: Identifiable, Hashable {
  let groupId: Int64
  let albumId: String
  let title: String
  var id: String { "\(groupId):\(albumId)" }
}

/// 回应面板的目标消息（sheet(item:) 要 Identifiable）。
struct ReactTarget: Identifiable {
  let message: Qqbridge_V1_Message
  var id: Int64 { message.seq }
}

/// 完整的回应面板（单独成一个修饰器：聊天页的修饰链太长，编译器推断不过来）。
struct ReactionSheet: ViewModifier {
  @Binding var message: Qqbridge_V1_Message?
  let bubbleFrames: BubbleFrames
  let react: (Qqbridge_V1_Message, String) -> Void

  func body(content: Content) -> some View {
    let target = Binding(get: { message.map(ReactTarget.init) }, set: { message = $0?.message })
    #if targetEnvironment(macCatalyst)
    // Mac：在右键的那条消息旁边弹出，点别处收起。
    content.macPointerPopover(item: target, size: CGSize(width: 360, height: 420),
                              anchorRect: { [bubbleFrames] target in bubbleFrames.windowFrame(target.message.seq) }) { target in
      ReactionPicker { id in
        message = nil
        react(target.message, id)
      }
    }
    #else
    content.sheet(item: target) { target in
      ReactionPicker { id in
        message = nil
        react(target.message, id)
      }
      .presentationDetents([.medium, .large])
    }
    #endif
  }
}

/// 群聊顶部：这个群正在群语音、自己还没进去时显示「加入」（免打扰的群不弹来电，就从这里进）。
struct GroupVoiceBar: ViewModifier {
  let calls: CallManager
  let groupId: Int64

  private var show: Bool {
    guard groupId != 0, let call = calls.call, call.groupID == groupId, call.phase != .ended else { return false }
    return !calls.answeredHere && !calls.joining
  }

  func body(content: Content) -> some View {
    // 浮在消息上方：群语音开始 / 结束时不把聊天列表推上推下。
    content.overlay(alignment: .top) {
      if show {
        Button {
          calls.expanded = true
          Task { await calls.answer() }
        } label: {
          HStack(spacing: 8) {
            Image(systemName: "waveform")
            Text("群语音通话进行中").font(.subheadline.weight(.semibold))
            Spacer()
            Text("加入").font(.subheadline.weight(.semibold))
              .padding(.horizontal, 14).padding(.vertical, 6)
              .background(Capsule().fill(Color.green))
              .foregroundStyle(.white)
          }
          .padding(.horizontal, 14).padding(.vertical, 8)
          .glassEffect(.regular, in: Capsule())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 12)
        .padding(.top, 4)
        .transition(.move(edge: .top).combined(with: .opacity))
      }
    }
    .animation(.snappy, value: show)
  }
}

extension EnvironmentValues {
  /// Mac 主窗口的聊天页：资料按钮打开 / 收起右侧检查器（由工作区协调器实现）。为 nil 时（快速回复浮层、iOS）推入页面。
  @Entry var macToggleChatInfo: (() -> Void)? = nil
}


/// 告诉同步引擎「正在看哪段」的触发条件。
private struct PinKey: Equatable {
  let version: Int
  let atBottom: Bool
  let window: SeqRange?
}

/// 屏幕中间那条消息的 seq（滚动时频繁更新，不放进 SwiftUI 状态）。
@MainActor
final class VisibleAnchor {
  var seq: Int64?
}

#if DEBUG
@MainActor enum DebugJumpOnce { static var done = false }
#endif
