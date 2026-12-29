// 大图 / 视频查看、合并转发、表情面板、会话内搜索、共享媒体。
import AVKit
import Photos
import QQBridgeKit
import QQBridgeProto
import SwiftUI

// MARK: - 大图与视频

@Observable @MainActor
final class VideoPreviewModel {
  private(set) var player: AVPlayer?
  #if targetEnvironment(macCatalyst)
  let videoPlayback = VideoPlayback()
  #else
  let videoPlayback = VideoPlayback.shared
  #endif
  private var generation = 0

  func load(_ resolveURL: () async -> URL?) async {
    close()
    let request = generation
    let url = await resolveURL()
    // 关闭动画先于 SwiftUI task 取消；两者都必须阻止迟到的链接启动播放。
    guard request == generation, !Task.isCancelled, let url else { return }
    let player = AVPlayer(url: url)
    self.player = player
    player.play()
  }

  func close() {
    generation += 1
    videoPlayback.previewClosed(player)
    player = nil
  }
}

struct MediaViewer: View {
  let target: MediaTarget
  let session: Session
  let chatId: Int64
  @Environment(\.dismiss) private var dismiss
  @Environment(AppModel.self) private var model
  #if targetEnvironment(macCatalyst)
  @Environment(\.macMediaWindow) private var mediaWindow
  #endif
  @State private var playback = VideoPreviewModel()
  /// 放不了时的说明（过期、下载失败）。
  @State private var videoMessage: String?
  @State private var fetching = false
  /// 原件被清理后重新取回时的 sha256（进度按它对上）。
  @State private var restoringSha: String?
  @State private var visible = false
  @State private var dragProgress: CGFloat = 0
  /// 能保存的视频文件（能播放了才有）；保存中不重复点。
  @State private var savable: String?
  @State private var saving = false
  @State private var toast: String?

  var body: some View {
    if target.kind == .image {
      ImageViewer(target: target, session: session, chatId: chatId, gallery: target.gallery)
    } else {
      videoBody
    }
  }

  private var videoBody: some View {
    ZStack {
      // 和看大图一样：压暗的毛玻璃背景，下拉时变淡。
      Rectangle()
        .fill(.ultraThinMaterial)
        .environment(\.colorScheme, .dark)
        .overlay(Color.black.opacity(0.6))
        .opacity(visible ? Double(1 - dragProgress * 0.9) : 0)
        .ignoresSafeArea()
      VStack(spacing: 8) {
        // 关闭按钮单独一行，不压在播放器自带的按钮（全屏、静音）上。
        HStack {
          Spacer()
          if target.canShowInChat {
            ShowInChatButton { close { model.openMessage(chatId: target.chatId, seq: target.seq) } }
          }
          saveButton
          if showsCloseButton { Button(action: close) {
            Image(systemName: "xmark")
              .font(.system(size: 16, weight: .bold))
              .foregroundStyle(.white)
              .frame(width: 40, height: 40)
              .background(Circle().fill(.black.opacity(0.55)))
          }
          .buttonStyle(.plain)
          .accessibilityLabel("关闭")
          #if targetEnvironment(macCatalyst)
          .help("关闭（Esc）")
          #endif
          }
        }
        .padding(.horizontal, 16)
        .opacity(dragProgress == 0 ? 1 : 0)
        ZStack {
          if let player = playback.player {
            // 系统播放器：自带全屏、画中画、隔空播放、静音、进度。
            // 2026-10-19 实机：Catalyst 里内嵌播放器悬停时已有全屏、画中画、进度条，
            // 以前补的「打开播放器」按钮和自带的全屏重复，还压着进度条右端，去掉。
            InlineVideoPlayer(player: player, onDrag: { dragProgress = $0 }, onDismiss: close, playback: playback.videoPlayback)
          } else if let videoMessage {
            Text(videoMessage).foregroundStyle(.white).multilineTextAlignment(.center).padding()
          } else {
            VideoFetchProgress(fetching: fetching, value: serverProgress)
          }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
      .scaleEffect(visible ? 1 : 0.92)
      .opacity(visible ? 1 : 0)
      if let toast {
        Text(toast).font(.footnote).padding(.horizontal, 14).padding(.vertical, 8)
          .glassEffect(.regular, in: Capsule())
          .transition(.opacity)
      }
    }
    .onAppear { withAnimation(.spring(duration: 0.3, bounce: 0.15)) { visible = true } }
    .task { await playback.load { await videoURL() } }
    .onDisappear { playback.close() }
    #if targetEnvironment(macCatalyst)
    .background(MacMediaKeyboard(close: close))
    .onAppear {
      mediaWindow?.registerCleanup("video", action: playback.close)
      // 媒体窗口的右键菜单（播放器自己的控件区域以外）：和顶栏的保存按钮一样。
      mediaWindow?.menu = {
        guard savable != nil else { return UIMenu(children: [UIAction(title: "视频还在加载", attributes: .disabled) { _ in }]) }
        return UIMenu(children: [
          UIAction(title: "保存", image: UIImage(systemName: "square.and.arrow.down")) { _ in Task { await saveVideo(toPhotos: false) } },
          UIAction(title: "保存到相册", image: UIImage(systemName: "photo.on.rectangle")) { _ in Task { await saveVideo(toPhotos: true) } },
        ])
      }
    }
    #endif
  }

  /// 顶栏的「保存」：手机存相册；Mac 存到设置里的下载目录，右键可存相册（和看大图一样）。
  private var saveButton: some View {
    Button {
      #if targetEnvironment(macCatalyst)
      Task { await saveVideo(toPhotos: false) }
      #else
      Task { await saveVideo(toPhotos: true) }
      #endif
    } label: {
      HStack(spacing: 6) {
        if saving { ProgressView().controlSize(.small).tint(.white) } else { Image(systemName: "square.and.arrow.down") }
        Text("保存")
      }
      .font(.subheadline.weight(.semibold))
      .foregroundStyle(.white)
      .padding(.horizontal, 14)
      .frame(height: 40)
      .background(Capsule().fill(.black.opacity(0.55)))
    }
    .buttonStyle(.plain)
    .disabled(savable == nil || saving)
    .opacity(savable == nil ? 0.5 : 1)
    .accessibilityLabel("保存视频")
    #if targetEnvironment(macCatalyst)
    .contextMenu {
      Button("保存到相册", systemImage: "photo.on.rectangle") { Task { await saveVideo(toPhotos: true) } }
    }
    .help("保存到设置中的下载目录；右键可保存到相册")
    #endif
  }

  /// 2026-11-04 用户反馈视频没有保存到本地的入口。整段视频先下到本机（大视频要等一会儿，按钮转圈）。
  private func saveVideo(toPhotos: Bool) async {
    guard let sha = savable, !saving else { return }
    saving = true
    defer { saving = false }
    #if targetEnvironment(macCatalyst)
    if !toPhotos {
      do {
        // 和群文件、存储页文件同一条下载路径：校验哈希、同名自动编号、已保存过的直接复用。
        let saved = try await MacDownloads.shared.file(sha: sha, name: "\(sha).mp4", session: session)
        show("已保存到 \(saved.deletingLastPathComponent().path)")
      } catch {
        show("保存失败：\(error.localizedDescription)")
      }
      return
    }
    #endif
    let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
    guard status == .authorized || status == .limited else {
      show("没有相册权限：请在系统设置里允许 BetterChat 添加照片")
      return
    }
    do {
      // 缓存文件没有扩展名，相册认不出是视频：拷一份带 .mp4 的。
      let file = try await session.media.file(for: sha, chatId: chatId)
      let named = FileManager.default.temporaryDirectory.appendingPathComponent("qqbridge-\(sha).mp4")
      if !FileManager.default.fileExists(atPath: named.path) { try FileManager.default.copyItem(at: file, to: named) }
      try await PhotoSaver.add(named, video: true)
      show("已保存到相册")
    } catch {
      show("保存失败：\(error.localizedDescription)")
    }
  }

  private func show(_ text: String) {
    withAnimation { toast = text }
    Task {
      try? await Task.sleep(for: .seconds(2))
      withAnimation { if toast == text { toast = nil } }
    }
  }

  private func close() { close(then: nil) }

  /// 关掉播放器；then 在真正关掉之后再做（跳去聊天要等全屏的查看器退场）。
  private func close(then: (() -> Void)?) {
    playback.close()
    #if targetEnvironment(macCatalyst)
    if let mediaWindow { mediaWindow.close(); then?(); return }
    #endif
    withAnimation(.easeIn(duration: 0.18)) { visible = false } completion: {
      var t = Transaction()
      t.disablesAnimations = true
      withTransaction(t) { dismiss() }
      then?()
    }
  }

  private var showsCloseButton: Bool {
    #if targetEnvironment(macCatalyst)
    mediaWindow == nil
    #else
    true
    #endif
  }

  /// 服务端从 QQ 下载这个视频的进度（Subscribe 推来的；没在下载时为 nil）。
  private var serverProgress: MediaProgress.Value? {
    let forward = target.forward.map { (path: $0.path.map(String.init).joined(separator: "."), node: Int32($0.node)) }
    return MediaProgress.shared.value(chatId: target.chatId, seq: target.forward?.seq ?? target.seq, ord: target.media.ord,
                                      forward: forward, sha256: restoringSha ?? "")
  }

  /// 能放的地址：服务端下完给正式链接；服务端还在从 QQ 下载时，进度推送里一出现边下边播的链接就先用它
  /// （2026-11-08 用户反馈大视频要等服务端整个下完才开始播放）。正式那条照样跑完，「保存」等它下完。
  private func videoURL() async -> URL? {
    final class Box { var done = false }
    let box = Box()
    let resolving = Task { () -> URL? in
      let url = await resolvedVideoURL()
      box.done = true
      return url
    }
    return await withTaskCancellationHandler {
      // 只看本地收到的推送（不问服务端），每 0.2 秒看一眼。
      while !Task.isCancelled {
        if box.done { return await resolving.value }
        if let live = serverProgress?.liveURL, !live.isEmpty,
           let url = URL(string: live, relativeTo: session.api.config.baseURL)?.absoluteURL {
          return url
        }
        try? await Task.sleep(for: .milliseconds(200))
      }
      return nil
    } onCancel: {
      resolving.cancel()
    }
  }

  /// 已经在服务端的直接放；按需的、以前失败或过期的先让服务端当场从 QQ 下载（大视频要等一会儿）。
  private func resolvedVideoURL() async -> URL? {
    var media = target.media
    if media.state != .stored && media.state != .purged, let f = target.forward {
      // 聊天记录里的视频：等待服务端的 mediaReady 推送，再取最新状态。
      fetching = true
      defer { fetching = false }
      guard let ready = await waitForwardMedia(f, ord: media.ord) else {
        videoMessage = "视频下载失败，QQ 上可能已经过期了"
        return nil
      }
      media = ready
    } else if media.state != .stored && media.state != .purged {
      guard target.seq > 0 else {
        videoMessage = "视频还没下载好"
        return nil
      }
      fetching = true
      var ref = Qqbridge_V1_MediaRef()
      ref.chatID = target.chatId
      ref.seq = target.seq
      ref.ord = media.ord
      var req = Qqbridge_V1_RequestMediaRequest()
      req.refs = [ref]
      req.original = true
      // 服务端还在下载就等它推「下好了」（先登记再请求）；没等到（断线、超时）再问一次。只有过期、失败才提示拿不到。
      let watch = MediaReady.shared.watch(chatId: target.chatId, seq: target.seq, ord: media.ord, thumb: false)
      var got: Qqbridge_V1_MediaInfo?
      for _ in 0..<6 {
        if Task.isCancelled { return nil }
        if let m = try? await session.api.media.requestMedia(request: req, headers: session.api.headers).get().media.first {
          if m.state == .stored, !m.sha256.isEmpty {
            got = m
            break
          }
          if m.state == .expired || m.state == .failed || m.state == .skipped { break }
        }
        if let e = await watch.next(timeout: .seconds(300)), e.state != "stored" { break }
      }
      fetching = false
      guard let got else {
        videoMessage = "视频已过期，QQ 上也拿不到了"
        return nil
      }
      media = got
    }
    let sha = media.playableSha256.isEmpty ? media.sha256 : media.playableSha256
    if media.state == .purged, (try? await session.media.cachedFile(sha)) == nil {
      // 原件已清理：先让服务端从 QQ 取回再边下边播。原来这里把整个视频下到本机才开始放，大视频要等很久
      // （2026-11-08 用户反馈）。现在只发一个 1 字节的 Range 请求：服务端取回期间推进度，取回后播放器直接流式播放。
      fetching = true
      restoringSha = sha
      defer { fetching = false; restoringSha = nil }
      guard let url = try? await session.media.streamURL(for: sha), await Self.warm(url) else {
        videoMessage = "视频已过期，QQ 上也拿不到了"
        return nil
      }
    }
    if let url = try? await session.media.streamURL(for: sha) {
      savable = sha
      return url
    } else {
      videoMessage = "视频打不开"
      return nil
    }
  }

  /// 让服务端准备好（被清理的原件当场从 QQ 取回）：只要第 1 个字节，取回要多久就等多久。
  nonisolated private static func warm(_ url: URL) async -> Bool {
    var request = URLRequest(url: url, timeoutInterval: 600)
    request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
    guard let (_, response) = try? await URLSession.shared.data(for: request), let http = response as? HTTPURLResponse else { return false }
    return http.statusCode == 206 || http.statusCode == 200
  }

  /// 聊天记录里某个节点的媒体下好了没有：下好了返回它，失败或等太久返回 nil。
  private func waitForwardMedia(_ f: ForwardRef, ord: UInt32) async -> Qqbridge_V1_MediaInfo? {
    var req = Qqbridge_V1_GetForwardRequest()
    req.chatID = target.chatId
    req.seq = f.seq
    req.path = f.path
    // 先登记，再看现在的状态；还在下载就等服务端推「下好了」，再取一次最新的媒体信息。
    let watch = MediaReady.shared.watchForward(chatId: target.chatId, seq: f.seq, path: f.path, node: f.node, ord: ord)
    for _ in 0..<6 {
      if Task.isCancelled { return nil }
      if let res = try? await session.api.messages.getForward(request: req, headers: session.api.headers).get(), f.node < res.nodes.count {
        for seg in res.nodes[f.node].segments {
          guard case .video(let v) = seg.kind, v.media.ord == ord else { continue }
          switch v.media.state {
          case .stored, .purged: return v.media
          case .failed, .expired: return nil
          default: break
          }
        }
      }
      _ = await watch.next(timeout: .seconds(300))
    }
    return nil
  }

  private var videoAspect: CGSize? {
    let m = target.media
    return m.width > 0 && m.height > 0 ? CGSize(width: Int(m.width), height: Int(m.height)) : CGSize(width: 16, height: 9)
  }
}

/// 视频还没能播放时：服务端在从 QQ 下载就显示进度环和已下大小，否则只转圈。
struct VideoFetchProgress: View {
  let fetching: Bool
  let value: MediaProgress.Value?

  var body: some View {
    VStack(spacing: 10) {
      if fetching, let value, let fraction = value.fraction, fraction < 0.999 {
        ZStack {
          Circle().stroke(.white.opacity(0.25), lineWidth: 4)
          Circle().trim(from: 0, to: fraction).stroke(.white, style: StrokeStyle(lineWidth: 4, lineCap: .round)).rotationEffect(.degrees(-90))
          Text("\(Int(fraction * 100))%").font(.caption.monospacedDigit().weight(.semibold)).foregroundStyle(.white)
        }
        .frame(width: 56, height: 56)
        .animation(.linear(duration: 0.3), value: fraction)
        Text("\(Bytes.text(value.received)) / \(Bytes.text(value.total))")
          .font(.footnote.monospacedDigit()).foregroundStyle(.white.opacity(0.8))
      } else {
        ProgressView().tint(.white)
        if fetching, let value { Text(Bytes.text(value.received)).font(.footnote.monospacedDigit()).foregroundStyle(.white.opacity(0.8)) }
      }
    }
  }
}

// MARK: - 合并转发

struct ForwardView: View {
  let session: Session
  let chatId: Int64
  let seq: Int64
  let path: [Int32]
  /// 标题（Mac 的独立窗口写这条记录自己的标题，几个窗口分得清）；空就写「聊天记录」。
  var title = ""
  @Environment(\.dismiss) private var dismiss
  @State private var nodes: [Qqbridge_V1_ForwardNode] = []
  @State private var unavailable = false
  @State private var loading = true
  @State private var profile: ProfileTarget?
  /// QQ 缩略图拿不到的图片（"节点:ord"）：不再转圈等，显示下载图标，点开看大图时才下原图。
  @State private var thumbMissing: Set<String> = []
  /// 这一层里的语音共用一个播放器（同时只放一条），离开时停掉。
  @State private var voice = VoicePlayer()
  @State private var avatars = AvatarBook()

  /// QQ 隐藏了发送者的节点：号码一律是 1094950020、名字「QQ用户」（2026-11-10 服务端库里实测），不是真人，不能点开资料。
  static let anonymousSender: Int64 = 1094950020

  /// 能点开资料的发送者：服务端说查不到的（隐藏号码、要资料也没要到）不行；旧服务端没有这个字段时按隐藏号码判断。
  static func canOpenProfile(_ node: Qqbridge_V1_ForwardNode) -> Bool {
    node.senderID != 0 && node.senderID != anonymousSender && !node.senderUnknown
  }

  /// 发送者头像：查得到的人显示头像（按需向服务端要），点开资料；查不到的显示默认头像、不能点。
  @ViewBuilder private func senderAvatar(_ node: Qqbridge_V1_ForwardNode) -> some View {
    if Self.canOpenProfile(node) {
      let name = node.senderName.isEmpty ? String(node.senderID) : node.senderName
      Button { profile = ProfileTarget(userId: node.senderID) } label: {
        AvatarView(sha256: avatars.sha256[node.senderID], title: name, seed: node.senderID, size: 32)
      }
      .buttonStyle(.plain)
      .accessibilityLabel("查看\(name)的资料")
      .onAppear { avatars.want(node.senderID, session: session) }
    } else {
      Image(systemName: "person.crop.circle.fill")
        .resizable()
        .foregroundStyle(.gray.opacity(0.5))
        .frame(width: 32, height: 32)
        .accessibilityHidden(true)
    }
  }

  /// 还在等服务端下载的：照片等 QQ 缩略图（原图按需，点开才下），其余等原件。
  static func downloading(_ node: Qqbridge_V1_ForwardNode, index: Int, thumbMissing: Set<String>) -> Bool {
    node.segments.contains { seg in
      switch seg.kind {
      case .image(let i) where !i.sticker:
        i.media.thumbSha256.isEmpty && (i.media.state == .pending || i.media.state == .onDemand) && !thumbMissing.contains("\(index):\(i.media.ord)")
      case .image(let i): i.media.state == .pending
      case .video(let v): v.media.state == .pending
      case .marketFace(let f): f.media.state == .pending
      default: false
      }
    }
  }

  var body: some View {
    List {
      ForEach(Array(nodes.enumerated()), id: \.offset) { index, node in
        HStack(alignment: .top, spacing: 10) {
          senderAvatar(node)
          VStack(alignment: .leading, spacing: 4) {
            HStack {
              if Self.canOpenProfile(node) {
                Button { profile = ProfileTarget(userId: node.senderID) } label: {
                  Text(node.senderName.isEmpty ? String(node.senderID) : node.senderName).font(.caption.bold())
                }
                .buttonStyle(.plain)
                .accessibilityHint("查看资料")
              } else {
                Text(node.senderName.isEmpty ? "QQ用户" : node.senderName).font(.caption.bold())
              }
              Spacer()
              Text(Format.chatTime(node.time)).font(.caption2).foregroundStyle(.secondary)
            }
            ForEach(Array(node.segments.enumerated()), id: \.offset) { _, seg in
              ForwardSegmentView(segment: seg, session: session, chatId: chatId, seq: seq, path: path + [Int32(index)], thumbMissing: thumbMissing, voice: voice)
            }
          }
        }
        .padding(.vertical, 2)
      }
    }
    .listStyle(.plain)
    .onDisappear { voice.stop() }
    .profileCard(item: $profile) { target in
      NavigationStack {
        UserProfileView(session: session, userId: target.userId, groupMember: nil, asCard: true, onClose: { profile = nil })
      }
    }
    .navigationTitle(title.isEmpty ? "聊天记录" : title)
    .navigationBarTitleDisplayMode(.inline)
    #if !targetEnvironment(macCatalyst)
    // Mac 上是独立窗口，用窗口自己的关闭按钮。
    .toolbar {
      if path.isEmpty { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
    }
    #endif
    .overlay {
      if loading { ProgressView() } else if unavailable { ContentUnavailableView("聊天记录已无法查看", systemImage: "clock.badge.xmark") }
    }
    .task {
      var req = Qqbridge_V1_GetForwardRequest()
      req.chatID = chatId
      req.seq = seq
      req.path = path
      // 里面的图片 / 表情 / 视频还在下载：等服务端推「这一层有媒体下好了」再重新拉一次，下好就显示。
      let watch = MediaReady.shared.watchForward(chatId: chatId, seq: seq, path: path)
      var failures = 0
      for _ in 0..<200 {
        if Task.isCancelled { return }
        if let res = try? await session.api.messages.getForward(request: req, headers: session.api.headers).get() {
          nodes = res.nodes
          unavailable = res.unavailable
        } else if nodes.isEmpty {
          // 请求失败（网络抖动、服务端忙）不等于「拿不到了」：隔一会儿再试，连续三次都失败才这么显示。
          // 2026-11-14 模拟器在宿主机负载很高时实测：第一次请求失败就一直显示「已无法查看」，服务端其实是好的。
          failures += 1
          if failures < 3 {
            try? await Task.sleep(for: .seconds(failures))
            continue
          }
          unavailable = true
        }
        loading = false
        guard nodes.enumerated().contains(where: { Self.downloading($1, index: $0, thumbMissing: thumbMissing) }) else { break }
        // 一批里常常几张一起下好：等到一个后再稍等一下，合并成一次刷新。
        guard let event = await watch.next() else { continue }
        if event.thumb, event.state != "stored" { thumbMissing.insert("\(event.node):\(event.ord)") }
        try? await Task.sleep(for: .milliseconds(300))
      }
    }
  }
}

struct ForwardSegmentView: View {
  let segment: Qqbridge_V1_Segment
  let session: Session
  let chatId: Int64
  let seq: Int64
  let path: [Int32]
  var thumbMissing: Set<String> = []
  var voice: VoicePlayer? = nil
  @State private var media: MediaTarget?
  @State private var unsupported: UnsupportedItem?
  @State private var profile: ProfileTarget?
  @State private var copied = false

  var body: some View {
    content
      .sheet(item: $unsupported) { UnsupportedDetailView(item: $0) }
      .profileCard(item: $profile) { target in
        NavigationStack {
          UserProfileView(session: session, userId: target.userId, groupMember: nil, asCard: true, onClose: { profile = nil })
        }
      }
  }

  @ViewBuilder private var content: some View {
    switch segment.kind {
    case .text(let t): Text(t.text).bubbleTextSelection()
    case .mention(let m) where m.userID != 0:
      Button { profile = ProfileTarget(userId: m.userID) } label: { Text("@\(m.name.isEmpty ? String(m.userID) : m.name)").bold() }
        .buttonStyle(.plain)
    case .mention(let m): Text("@\(m.name)").bold()
    case .face(let f): QQFace.inline(f.faceID, name: f.name)
    case .image(let i) where i.sticker:
      // 表情：和聊天里一样，原图、会动、不加底。
      CachedImage(sha256: i.media.state == .stored ? i.media.sha256 : (i.media.thumbSha256.isEmpty ? nil : i.media.thumbSha256), chatId: chatId, maxPixel: 420, animated: true) {
        Text(i.summary.isEmpty ? "[表情]" : i.summary).font(.caption).foregroundStyle(.secondary)
      }
      .aspectRatio(contentMode: .fit)
      .frame(maxWidth: 140, maxHeight: 140)
    case .image(let i):
      let node = Int(path.last ?? 0)
      MediaThumb(media: i.media, width: i.width, height: i.height, chatId: chatId,
                 idleIcon: thumbMissing.contains("\(node):\(i.media.ord)") ? "arrow.down.circle" : nil)
        .modifier(MessageBlockAction(title: "打开图片") {
          // 原图按需：查看器按位置向服务端要（点开才下）。
          media = MediaTarget(kind: .image, media: i.media, chatId: chatId, forward: ForwardRef(seq: seq, path: Array(path.dropLast()), node: node))
        })
        .mediaViewer(item: $media, session: session, chatId: chatId)
    case .video(let v):
      // 视频：没有封面时不拿视频原件当图片显示（解不出来，一片空白）。
      MediaThumb(media: v.media, width: v.width, height: v.height, chatId: chatId, isVideo: true)
        .overlay {
          if v.media.state == .pending || v.media.state == .onDemand {
            // 服务端还在下载：转圈 + 大小，点开会等下好再播。
            VStack(spacing: 6) {
              ProgressView().tint(.white)
              Text(v.media.size > 0 ? "下载中 · \(Bytes.text(Int64(v.media.size)))" : "下载中").font(.caption2).foregroundStyle(.white)
            }
            .padding(10)
            .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
          } else if v.media.state == .failed || v.media.state == .expired {
            Label("视频已过期", systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.white)
              .padding(8).background(.black.opacity(0.45), in: Capsule())
          } else {
            Image(systemName: "play.circle.fill").font(.largeTitle).foregroundStyle(.white)
          }
        }
        .modifier(MessageBlockAction(title: "播放视频", value: v.durationSec > 0 ? Format.duration(Int(v.durationSec)) : "") {
          let node = Int(path.last ?? 0)
          media = MediaTarget(kind: .video, media: v.media, chatId: chatId, forward: ForwardRef(seq: seq, path: Array(path.dropLast()), node: node))
        })
        .mediaViewer(item: $media, session: session, chatId: chatId)
    case .forward(let f):
      NavigationLink { ForwardView(session: session, chatId: chatId, seq: seq, path: path) } label: {
        Label(f.title.isEmpty ? "聊天记录" : f.title, systemImage: "text.bubble")
      }
    case .file(let f):
      ForwardFileView(file: f, session: session, chatId: chatId,
                      forward: ForwardRef(seq: seq, path: Array(path.dropLast()), node: Int(path.last ?? 0)))
    case .record(let r):
      if let voice {
        // 和会话里的语音一样：波形、时长，点了播放（服务端展开时已把语音下好、转成能播的格式）。
        let id = VoicePlaybackID(chatId: chatId, seq: seq, block: path.reduce(0) { $0 &* 1000 &+ Int($1) &+ 1 } &* 100 &+ Int(r.media.ord))
        VoiceMessagePlaybackControl(record: r, voice: voice, outgoing: false, id: id) { voice.toggle(r, id: id, session: session) }
          .padding(.vertical, 6).padding(.horizontal, 10)
          .background(Color(.secondarySystemBackground), in: Capsule())
        if let error = voice.error(for: r, id: id) { Text(error).font(.caption).foregroundStyle(.secondary) }
      } else {
        Label("语音", systemImage: "waveform")
      }
    case .marketFace(let f): Text(f.summary.isEmpty ? "[表情]" : f.summary)
    case .reply(let r):
      // 引用的是原会话里的消息，聊天记录里拿不到原消息：显示 QQ 回复元素自带的被回复人和内容摘要（服务端补了名字）。
      HStack(spacing: 6) {
        Rectangle().frame(width: 3).opacity(0.5)
        VStack(alignment: .leading, spacing: 1) {
          if r.senderID != 0 {
            let name = r.senderName.isEmpty ? String(r.senderID) : r.senderName
            Button { profile = ProfileTarget(userId: r.senderID) } label: { Text(name).font(.caption.bold()).lineLimit(1) }
              .buttonStyle(.plain)
              .accessibilityHint("查看资料")
          }
          Text(r.text.isEmpty ? "回复了一条消息" : r.text).font(.caption).lineLimit(2)
        }
      }
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
    case .lightApp(let a):
      if let card = ContactCard.parse(json: a.json, app: a.appName) {
        ContactCardView(card: card) { card in
          switch card.kind {
          case .user: profile = ProfileTarget(userId: card.uin)
          case .group:
            UIPasteboard.general.string = String(card.uin)
            copied = true
          }
        }
        .padding(10)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(alignment: .topTrailing) {
          if copied { Text("已复制群号").font(.caption2).padding(6).task { try? await Task.sleep(for: .seconds(1.5)); copied = false } }
        }
      } else if let card = AppCard.parse(json: a.json, app: a.appName) {
        AppCardView(card: card, outgoing: false)
          .padding(10)
          .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
      } else {
        Label(CardText.from(json: a.json, app: a.appName), systemImage: "rectangle.on.rectangle").font(.subheadline)
      }
    case .xml: Label("[卡片消息]", systemImage: "rectangle.on.rectangle").font(.subheadline)
    case .markdown(let m): MarkdownBlock(content: m.content, outgoing: false)
    case .mentionAll: Text("@全体成员").bold()
    case .unknown(let u):
      switch u.original {
      case "keyboard": EmptyView()
      case "dice": Text("[骰子]")
      case "rps": Text("[猜拳]")
      default: UnsupportedCard(item: UnsupportedItem(u)) { unsupported = $0 }
      }
    case .none: EmptyView()
    }
  }
}

/// 聊天记录里的文件：点了下载（服务端按位置从 QQ 拉原件，显示进度），下好用 QuickLook 打开（mp4 能直接播放）。
struct ForwardFileView: View {
  let file: Qqbridge_V1_FileSegment
  let session: Session
  let chatId: Int64
  let forward: ForwardRef
  @State private var opening = false
  @State private var fileURL: URL?
  @State private var error: String?
  /// 这次点了以后服务端回的状态（聊天记录的缓存不会自己刷新）。
  @State private var latest: Qqbridge_V1_MediaInfo?

  private var media: Qqbridge_V1_MediaInfo { latest ?? file.media }

  /// 服务端从 QQ 拉这个文件的进度（Subscribe 推来的；没在下载时为 nil）。
  private var serverProgress: MediaProgress.Value? {
    MediaProgress.shared.value(chatId: chatId, seq: forward.seq, ord: media.ord,
                               forward: (path: forward.path.map(String.init).joined(separator: "."), node: Int32(forward.node)))
  }

  var body: some View {
    Button { Task { await open() } } label: {
      HStack(spacing: 10) {
        Group {
          if opening || media.state == .pending {
            TransferRing(progress: serverProgress?.fraction)
          } else {
            Image(systemName: media.state == .expired ? "doc.badge.ellipsis" : FileIcon.symbol(file.name))
              .font(.title2).foregroundStyle(FileIcon.color(file.name))
          }
        }
        .frame(width: 28, height: 28)
        VStack(alignment: .leading, spacing: 2) {
          Text(file.name).lineLimit(2)
          Text(status).font(.caption).foregroundStyle(.secondary)
        }
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .disabled(opening || media.state == .expired)
    .accessibilityLabel("文件：\(file.name)")
    .accessibilityValue(status)
    .quickLookPreview($fileURL)
    .alert("打不开", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } }), presenting: error) { _ in
      Button("好") { error = nil }
    } message: { Text($0) }
  }

  private var status: String {
    let size = file.size > 0 ? Bytes.text(Int64(file.size)) : "文件"
    switch media.state {
    case .expired: return "\(size) · 已失效，QQ 上也拿不到了"
    case .failed: return "\(size) · 下载失败，点一下重试"
    case .stored, .purged: return size
    default:
      if let p = serverProgress { return "\(Bytes.text(p.received)) / \(size)" }
      return opening || media.state == .pending ? "\(size) · 下载中" : "\(size) · 点一下下载"
    }
  }

  private func open() async {
    opening = true
    defer { opening = false }
    var sha = media.state == .stored ? media.sha256 : ""
    if sha.isEmpty {
      // 原件还没下（太大没自动下、以前失败的）：按位置让服务端从 QQ 拉；还在下载就等它推「下好了」。
      var ref = Qqbridge_V1_MediaRef()
      ref.chatID = chatId
      ref.seq = forward.seq
      ref.ord = media.ord
      ref.forward.path = forward.path
      ref.forward.node = Int32(forward.node)
      var req = Qqbridge_V1_RequestMediaRequest()
      req.refs = [ref]
      req.original = true
      let key = forward.path.map(String.init).joined(separator: ".")
      let (chatId, seq, node, ord) = (chatId, forward.seq, forward.node, media.ord)
      let watch = MediaReady.shared.watch { e in
        !e.thumb && e.chatID == chatId && e.seq == seq && e.forwardPath == key && Int(e.node) == node && e.ord == ord
      }
      for _ in 0..<6 {
        if Task.isCancelled { return }
        if let m = try? await session.api.media.requestMedia(request: req, headers: session.api.headers).get().media.first {
          latest = m
          if m.state == .stored, !m.sha256.isEmpty { sha = m.sha256; break }
          if m.state == .expired || m.state == .failed || m.state == .skipped { break }
        }
        guard let e = await watch.next(timeout: .seconds(300)) else { continue }
        if e.state == "stored", !e.sha256.isEmpty { sha = e.sha256 }
        break
      }
    }
    guard !sha.isEmpty else {
      error = media.state == .skipped ? "文件太大，服务端没有下载" : "文件已经失效，QQ 上也拿不到了"
      return
    }
    #if targetEnvironment(macCatalyst)
    do { fileURL = try await MacDownloads.shared.file(sha: sha, name: file.name, session: session) }
    catch { self.error = error.localizedDescription }
    #else
    guard let cached = try? await session.media.file(for: sha, chatId: chatId) else {
      error = "文件没能下到本机，稍后再试"
      return
    }
    do { fileURL = try SafeFileName.temporaryCopy(of: cached, name: file.name) }
    catch { self.error = error.localizedDescription }
    #endif
  }
}

// MARK: - 表情面板（我在 QQ 收藏的表情）

struct StickerPanel: View {
  /// Mac 的弹出框比手机屏幕宽、鼠标点得准：一行 6 个。
  #if targetEnvironment(macCatalyst)
  static let stickerColumns = 6
  #else
  static let stickerColumns = 4
  #endif
  let session: Session
  let onPick: (Qqbridge_V1_Sticker) -> Void
  /// 点了 QQ 小黄脸（插进输入框）；nil 时不显示小黄脸页。
  var onFace: ((Int, String) -> Void)? = nil
  /// 上次停在哪一页（QQ 表情 / 我的表情）。
  @AppStorage("stickerPanelTab") private var tab = 0
  @State private var stickers: [Qqbridge_V1_Sticker] = []
  @State private var prepared: [String: Qqbridge_V1_Sticker] = [:]
  @State private var requested: Set<String> = []
  @State private var error: String?
  /// "我的表情"上次看到的位置（最上面那个表情的 md5），下次打开接着看。
  @AppStorage("stickerPanelTop") private var savedTop = ""
  @State private var top: String?

  var body: some View {
    NavigationStack {
      ScrollView {
        if tab == 0, let onFace {
          LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 8), spacing: 10) {
            ForEach(QQFace.pickable, id: \.id) { face in
              Button { onFace(face.id, face.name) } label: {
                QQFace.view(String(face.id), size: 32).frame(maxWidth: .infinity)
              }
              .buttonStyle(.plain)
              .accessibilityLabel(face.name)
            }
          }
          .padding()
        } else {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: Self.stickerColumns), spacing: 8) {
          ForEach(stickers, id: \.md5) { s in
            let ready = prepared[s.md5] ?? (s.sha256.isEmpty ? nil : s)
            Button {
              if let ready { onPick(ready) }
            } label: {
              // 方格里按原比例缩放放下，不拉伸。
              Color.clear
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                  CachedImage(sha256: ready.map { $0.thumbSha256.isEmpty ? $0.sha256 : $0.thumbSha256 }, maxPixel: 240) {
                    RoundedRectangle(cornerRadius: 8).fill(.quaternary)
                  }
                  .aspectRatio(contentMode: .fit)
                }
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onAppear { prepare(s) }
          }
        }
        .scrollTargetLayout()
        .padding()
        }
      }
      .scrollPosition(id: $top, anchor: .top)
      .onChange(of: top) { _, id in if let id, tab == 1 || onFace == nil { savedTop = id } }
      .onChange(of: tab) { _, t in
        // 切回"我的表情"：接着上次的位置。
        if t == 1, !savedTop.isEmpty { Task { try? await Task.sleep(for: .milliseconds(50)); top = savedTop } }
      }
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        if onFace != nil {
          ToolbarItem(placement: .principal) {
            Picker("表情", selection: $tab) {
              Text("QQ 表情").tag(0)
              Text("我的表情 \(stickers.count)").tag(1)
            }
            .pickerStyle(.segmented)
            .frame(width: 240)
          }
        }
      }
      .navigationTitle(onFace == nil ? "我的表情 \(stickers.count)" : "")
      .overlay {
        if tab == 1 || onFace == nil {
          if let error { ContentUnavailableView("表情加载失败", systemImage: "face.dashed", description: Text(error)) } else if stickers.isEmpty { ProgressView() }
        }
      }
      .platformRefreshable { await load(refresh: true) }
      .task { await load(refresh: false) }
    }
  }

  private func load(refresh: Bool) async {
    var req = Qqbridge_V1_ListStickersRequest()
    req.refresh = refresh
    do {
      stickers = try await session.api.media.listStickers(request: req, headers: session.api.headers).get().stickers
      error = nil
      // 回到上次看到的位置（表情还在的话）。
      if top == nil, !savedTop.isEmpty, stickers.contains(where: { $0.md5 == savedTop }) {
        try? await Task.sleep(for: .milliseconds(50))
        top = savedTop
      }
    } catch {
      self.error = "\(error)"
    }
  }

  /// 滚动到哪准备到哪：攒一小批再请求。
  private func prepare(_ s: Qqbridge_V1_Sticker) {
    guard s.sha256.isEmpty, prepared[s.md5] == nil, !requested.contains(s.md5) else { return }
    requested.insert(s.md5)
    let batch = stickers.filter { $0.sha256.isEmpty && prepared[$0.md5] == nil }.map(\.md5)
      .drop { $0 != s.md5 }.prefix(24)
    for m in batch { requested.insert(m) }
    Task {
      var req = Qqbridge_V1_PrepareStickersRequest()
      req.md5 = Array(batch)
      if let res = try? await session.api.media.prepareStickers(request: req, headers: session.api.headers).get() {
        for p in res.stickers { prepared[p.md5] = p }
      }
      // 没准备好的（下载失败、超时）：允许下次显示到时再要。
      for m in batch where prepared[m] == nil { requested.remove(m) }
    }
  }
}

extension Qqbridge_V1_SharedMedia {
  var key: String { "\(seq):\(segment.hashValue)" }
}
