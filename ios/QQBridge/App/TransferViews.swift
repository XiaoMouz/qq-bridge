// iPhone / iPad 发附件的两段进度（设计：第一段 手机 → 服务端，第二段 服务端 → QQ），都画在聊天里的气泡上：
// - 画面压暗 = 还靠手机在传；变亮 = 手机的事做完了，可以离开；
// - 气泡下面一行：两格短条 + 一句话 + 失败时的动作；会话列表那一行也显示同样的内容。
// 状态来自 QQBridgeKit 的 UploadManager / TransferItem，这里只管显示。Mac 用原来的附件条，不会有 TransferItem。
import QQBridgeKit
import QQBridgeProto
import SwiftUI

/// 气泡从哪里拿上传状态、动作交给谁（测试里换成假数据）。
struct TransferSource {
  var item: @MainActor (Int64) -> TransferItem? = { AppModel.shared.uploads?.item($0) }
  var qqOnline: @MainActor () -> Bool? = { AppModel.shared.qqOnline }
  var retry: @MainActor (TransferItem) -> Void = { AppModel.shared.uploads?.retry($0.id) }
  var remove: @MainActor (TransferItem) -> Void = { AppModel.shared.uploads?.remove($0.id) }
}

// MARK: 文案

/// 某个阶段显示什么：两格短条、一句话、动作。气泡和会话列表共用。
struct TransferStatus: Equatable {
  enum Bar: Equatable {
    case empty
    case progress(Double)
    case full
    /// 红色停在原处。
    case stopped(Double)
    case failed
    /// 没有进度：来回滑动。
    case sliding
  }
  enum Action: Equatable {
    case resume, resend, delete
    var title: String {
      switch self {
      case .resume: "继续"
      case .resend: "重发"
      case .delete: "删除"
      }
    }
  }

  var first: Bar
  var second: Bar
  var text: String
  var isFailed = false
  var action: Action?

  /// 第二段没有进度时 60 秒、有进度时 30 秒没动静，就说明「QQ 还在处理」。
  static func quietLimit(_ stage: TransferStage) -> TimeInterval? {
    switch stage {
    case .relaying(nil): 60
    case .relaying: 30
    default: nil
    }
  }

  /// quiet：超过了 quietLimit。
  static func make(_ stage: TransferStage, size: Int64, sent: Int64, relayed: Int64?, qqOnline: Bool?, quiet: Bool) -> TransferStatus? {
    let slow = "QQ 还在处理，大文件会久一些"
    switch stage {
    case .preparing: return .init(first: .empty, second: .empty, text: "正在准备")
    case .waiting: return .init(first: .empty, second: .empty, text: "排队中")
    case .uploading(let p): return .init(first: .progress(p), second: .empty, text: ByteText.progress(sent, size))
    case .paused(let p): return .init(first: .progress(p), second: .empty, text: "等待网络…")
    case .queued:
      return .init(first: .full, second: .empty, text: qqOnline == false ? "等 QQ 上线后自动发" : "排队发到 QQ")
    case .relaying(nil):
      return .init(first: .full, second: .sliding, text: quiet ? slow : "正在发到 QQ")
    case .relaying(let p?):
      return .init(first: .full, second: .progress(p), text: quiet ? slow : "发到 QQ：" + ByteText.progress(relayed ?? 0, size))
    case .confirming: return .init(first: .full, second: .full, text: "等 QQ 确认")
    case .failed(.first, let reason, let p):
      if reason.isPermanent { return .init(first: .stopped(p), second: .empty, text: reason.message, isFailed: true, action: .delete) }
      return .init(first: .stopped(p), second: .empty, text: sent > 0 ? "没传完，已传 \(ByteText.size(sent))" : "没传完",
                   isFailed: true, action: .resume)
    case .failed(.second, _, _): return .init(first: .full, second: .failed, text: "QQ 没发出去", isFailed: true, action: .resend)
    case .sent: return nil
    }
  }

  @MainActor static func make(_ item: TransferItem, qqOnline: Bool?, quiet: Bool) -> TransferStatus? {
    make(item.stage, size: item.size, sent: item.sentBytes, relayed: item.relayedBytes, qqOnline: qqOnline, quiet: quiet)
  }
}

extension TransferItem {
  /// 画面压暗、盖圆环。
  var showsDimmed: Bool { stage.isFirstSegment && showsFirstSegment }
  /// 圆环上的进度；nil = 还没开始，只有底圈。
  var ringProgress: Double? {
    switch stage {
    case .uploading(let p), .paused(let p), .failed(.first, _, let p): p
    default: nil
    }
  }
}

extension TransferKind {
  var label: String {
    switch self {
    case .image, .stored: "图片"
    case .video: "视频"
    case .file: "文件"
    case .text: "文字"
    }
  }
}

/// 「18.3 / 48.2 MB」：两个数用同一个单位，只写一次。
enum ByteText {
  static func progress(_ sent: Int64, _ total: Int64) -> String {
    let unit = unit(total)
    return "\(number(min(sent, total), unit)) / \(number(total, unit)) \(unit.name)"
  }
  static func size(_ bytes: Int64) -> String {
    let unit = unit(bytes)
    return "\(number(bytes, unit)) \(unit.name)"
  }

  private typealias Unit = (name: String, size: Double, digits: Int)
  /// 和文件气泡上的大小（ByteCountFormatter）一样按 1000 进位。
  private static func unit(_ bytes: Int64) -> Unit {
    switch bytes {
    case 999_950_000...: ("GB", 1e9, 2)
    case 999_500...: ("MB", 1e6, 1)
    default: ("KB", 1e3, 0)
    }
  }
  private static func number(_ bytes: Int64, _ unit: Unit) -> String {
    String(format: "%.\(unit.digits)f", Double(bytes) / unit.size)
  }
}

/// 换段、发出、失败时各播报一次；只播正在看的会话，数字变化不播。
enum TransferAnnouncement {
  @MainActor static func text(_ item: TransferItem) -> String? {
    switch item.stage {
    case .queued, .relaying, .confirming: "第 2 步，共 2 步，正在发到 QQ"
    case .sent: "\(item.kind.label)已发出"
    case .failed(.first, let reason, _): reason.isPermanent ? "\(item.kind.label)没传完，\(reason.message)" : "\(item.kind.label)没传完"
    case .failed(.second, _, _): "QQ 没发出去"
    default: nil
    }
  }

  @MainActor static func post(_ item: TransferItem) {
    guard UIAccessibility.isVoiceOverRunning, AppModel.shared.openChatId == item.chatId, let text = text(item) else { return }
    AccessibilityNotification.Announcement(text).post()
  }
}

// MARK: 短条、圆环

/// 两格短条：每格 22 × 4。不随字号变，旁白不读。
struct TransferBars: View {
  let first: TransferStatus.Bar
  let second: TransferStatus.Bar

  var body: some View {
    HStack(spacing: 3) {
      bar(first)
      bar(second)
    }
    .accessibilityHidden(true)
  }

  private static let width: CGFloat = 22

  private func bar(_ bar: TransferStatus.Bar) -> some View {
    ZStack(alignment: .leading) {
      Color(.systemFill)
      switch bar {
      case .sliding: SlidingBar()
      default:
        (isRed(bar) ? Color.red : Color.accentColor)
          .frame(width: Self.width * fraction(bar))
          .clipShape(RoundedRectangle(cornerRadius: 2))
          .animation(.linear(duration: 0.15), value: fraction(bar))
      }
    }
    .frame(width: Self.width, height: 4)
    .clipShape(RoundedRectangle(cornerRadius: 2))
  }

  private func isRed(_ bar: TransferStatus.Bar) -> Bool {
    switch bar {
    case .stopped, .failed: true
    default: false
    }
  }

  private func fraction(_ bar: TransferStatus.Bar) -> CGFloat {
    switch bar {
    case .empty, .sliding: 0
    case .full, .failed: 1
    // 刚开始也看得见一点。
    case .progress(let p), .stopped(let p): p > 0 ? max(0.1, min(1, p)) : 0
    }
  }

  /// 10 宽的一截，1.2 秒一个来回。位置按时间算，格子复用、几条同时发时步调一致。
  private struct SlidingBar: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
      if reduceMotion {
        Color.accentColor.opacity(0.5)
      } else {
        TimelineView(.animation(minimumInterval: 1 / 30)) { timeline in
          let phase = timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.2) / 1.2
          RoundedRectangle(cornerRadius: 2).fill(Color.accentColor)
            .frame(width: 10)
            .offset(x: (TransferBars.width - 10) * (1 - cos(phase * 2 * .pi)) / 2)
        }
      }
    }
  }
}

/// 第一段的圆环和中间的按钮：× 取消，没传完时 ↑ 继续，传不了的是删除。
struct TransferRingButton: View {
  let item: TransferItem
  let source: TransferSource
  /// 图片、视频上 48，文件图标的位置 28。
  let size: CGFloat

  private var action: TransferStatus.Action? {
    guard case .failed(.first, let reason, _) = item.stage else { return nil }
    return reason.isPermanent ? .delete : .resume
  }

  var body: some View {
    Button {
      if action == .resume { source.retry(item) } else { source.remove(item) }
    } label: {
      ZStack {
        if size > 40 { Circle().fill(.black.opacity(0.45)) }
        TransferRing(progress: item.ringProgress ?? 0, track: .white.opacity(0.3), isEmpty: item.ringProgress == nil)
          .tint(.white)
        Image(systemName: action == .resume ? "arrow.up" : action == .delete ? "trash" : "xmark")
          .font(.system(size: size * (action == .delete ? 0.32 : 0.36), weight: .bold))
          .foregroundStyle(.white)
      }
      .frame(width: size, height: size)
      .contentShape(Rectangle().inset(by: min(0, (size - 44) / 2)))
    }
    .buttonStyle(.plain)
    .accessibilityElement(children: .ignore)
    .accessibilityAddTraits(.isButton)
    .accessibilityLabel(label)
    .accessibilityValue(value)
  }

  private var label: String {
    switch action {
    case .resume: "继续发送\(item.kind.label)"
    case .delete: "删除\(item.kind.label)"
    default: "取消发送\(item.kind.label)"
    }
  }
  private var value: String {
    let step = "第 1 步，共 2 步，"
    switch item.stage {
    case .preparing: return step + "正在准备"
    case .waiting: return step + "排队中"
    case .paused(let p): return step + "等待网络，已传 \(Int(p * 100))%"
    default: return step + "已传 \(Int((item.ringProgress ?? 0) * 100))%"
    }
  }
}

// MARK: 气泡

/// 气泡里的图片、视频、文件：显示本机的原件，从点发送到发完位置和大小不变。
struct TransferBlock: View {
  let item: TransferItem
  /// 发件箱条目里的媒体：传完后有 sha256，能从媒体缓存里打开。
  let media: Qqbridge_V1_MediaInfo
  let context: MessageContext

  var body: some View {
    if item.kind == .file { file } else { picture }
  }

  private var picture: some View {
    let size = MediaThumb.frame(width: CGFloat(item.width), height: CGFloat(item.height))
    return LocalThumb(item: item, sha256: media.sha256)
      .frame(width: size.width, height: size.height)
      .overlay {
        if item.kind == .video, !item.showsDimmed {
          Image(systemName: "play.circle.fill").font(.system(size: 44)).foregroundStyle(.white.opacity(0.9))
        }
      }
      .overlay { Color.black.opacity(item.showsDimmed ? 0.35 : 0) }
      .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
      .overlay {
        if item.showsDimmed { TransferRingButton(item: item, source: context.transfers, size: 48) }
      }
      .overlay(alignment: .topLeading) {
        if item.duration > 0 {
          Text(Format.duration(Int(item.duration.rounded()))).font(.caption2.monospacedDigit()).padding(4)
            .background(.black.opacity(0.5), in: Capsule()).foregroundStyle(.white).padding(6)
        }
      }
      // 换段时短条先填满，再退掉压暗。
      .animation(.easeOut(duration: 0.25).delay(item.showsDimmed ? 0 : 0.15), value: item.showsDimmed)
      .modifier(MessageBlockAction(title: item.kind == .video ? "播放视频" : "打开图片", enabled: canOpen) {
        guard canOpen else { return }
        context.actions.openMedia(MediaTarget(kind: item.kind == .video ? .video : .image, media: media, chatId: context.chatId))
      })
  }

  private var file: some View {
    HStack(spacing: 10) {
      Group {
        if item.showsDimmed {
          TransferRingButton(item: item, source: context.transfers, size: 28)
        } else {
          Image(systemName: "doc.fill").font(.title2)
        }
      }
      .frame(width: 28, height: 28)
      VStack(alignment: .leading) {
        Text(item.name).lineLimit(2)
        Text(ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file)).font(.caption).opacity(0.7)
      }
    }
    .contentShape(Rectangle())
    .animation(.easeOut(duration: 0.25).delay(item.showsDimmed ? 0 : 0.15), value: item.showsDimmed)
    .modifier(MessageBlockAction(title: "打开文件：\(item.name)", enabled: canOpen) {
      guard canOpen else { return }
      var file = Qqbridge_V1_FileSegment()
      file.media = media
      file.name = item.name
      context.actions.openFile(file)
    })
  }

  /// 手机这一段做完，媒体缓存里就有一份了。
  private var canOpen: Bool { !item.stage.isFirstSegment && !media.sha256.isEmpty }
}

/// 本机的图片 / 视频首帧。
private struct LocalThumb: View {
  let item: TransferItem
  let sha256: String
  @State private var image: UIImage?

  var body: some View {
    ZStack {
      Rectangle().fill(.quaternary)
      if let image = image ?? ImageMemoryCache.shared.get(key) {
        if image.images != nil { AnimatedImageView(image: image) } else { Image(uiImage: image).resizable().scaledToFill() }
      }
    }
    .task(id: item.id) { await load() }
    .onChange(of: sha256, initial: true) { _, sha in keep(sha) }
    .accessibilityHidden(true)
  }

  private var key: String { "upload:\(item.id)" }

  private func load() async {
    guard image == nil, let url = item.kind == .image ? item.fileURL : item.thumbURL else { return }
    if let hit = ImageMemoryCache.shared.get(key) { image = hit; return }
    // 刚点发送时文件还在往上传目录里挪，等它一会儿。
    for _ in 0..<50 where !FileManager.default.fileExists(atPath: url.path) {
      try? await Task.sleep(for: .milliseconds(100))
      if Task.isCancelled { return }
    }
    let animated = item.kind == .image
    let decoded = await Task.detached(priority: .userInitiated) {
      (animated ? ImageDecoder.animated(url, maxPixel: 720) : nil) ?? ImageDecoder.downsampled(url, maxPixel: 720)
    }.value
    guard let decoded else { return }
    ImageMemoryCache.shared.set(key, decoded)
    image = decoded
    keep(sha256)
  }

  /// QQ 那边的消息到了会换成普通气泡：先按它用的键（CachedImage）放一份，换的时候不闪。
  private func keep(_ sha: String) {
    guard item.kind == .image, !sha.isEmpty, let image, ImageMemoryCache.shared.get("\(sha)@720") == nil else { return }
    ImageMemoryCache.shared.set("\(sha)@720", image)
  }
}

/// 气泡左边的红色 !：只有第二段失败才有，点开看原因。第一段没传完时中间已经是 ↑ 了。
struct TransferFailureBadge: View {
  let item: TransferItem
  let source: TransferSource

  var body: some View {
    if case .failed(.second, _, _) = item.stage {
      Menu { TransferMenu(item: item, text: "", source: source) } label: {
        // 两层颜色都写明：单色时 ! 是镂空的，深色模式下会变成黑的。
        Image(systemName: "exclamationmark.circle.fill").font(.title3)
          .symbolRenderingMode(.palette).foregroundStyle(.white, .red)
          .contentShape(Rectangle().inset(by: -11))
      }
      .buttonStyle(.plain)
      .accessibilityLabel("QQ 没发出去，查看原因")
    }
  }
}

/// 点 ! 和长按的菜单。第二段没有取消：服务端可能已经发出去了。
struct TransferMenu: View {
  let item: TransferItem
  let text: String
  let source: TransferSource

  var body: some View {
    if !text.isEmpty {
      Button("复制", systemImage: "doc.on.doc") { UIPasteboard.general.string = text }
    }
    if case .failed(let segment, let reason, _) = item.stage {
      Section(reason.message) {
        if !reason.isPermanent {
          Button(segment == .first ? "继续" : "重发", systemImage: "arrow.clockwise") { source.retry(item) }
        }
        Button("删除", systemImage: "trash", role: .destructive) { source.remove(item) }
      }
    } else if item.stage.isFirstSegment {
      Button("取消发送", systemImage: "xmark", role: .destructive) { source.remove(item) }
    }
  }
}

/// 气泡下面那一行。
struct TransferStatusRow: View {
  let item: TransferItem
  let source: TransferSource
  @Environment(\.dynamicTypeSize) private var typeSize

  /// 半秒内就传完的不显示第一段。
  private var isShown: Bool { item.stage != .sent && (item.showsFirstSegment || !item.stage.isFirstSegment) }

  var body: some View {
    Group {
      if isShown {
        QuietTimeline(item: item) { quiet in
          if let status = TransferStatus.make(item, qqOnline: source.qqOnline(), quiet: quiet) { row(status) }
        }
        .padding(.top, 3)
        .transition(.opacity)
      }
    }
    .animation(.easeOut(duration: 0.25), value: isShown)
  }

  private func row(_ status: TransferStatus) -> some View {
    // 特大字号时动作另起一行，不和文字抢宽度。
    let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .trailing, spacing: 6)) : AnyLayout(HStackLayout(spacing: 6))
    return layout {
      HStack(spacing: 6) {
        TransferBars(first: status.first, second: status.second)
        Text(status.text)
          .font(.caption2).monospacedDigit()
          .foregroundStyle(status.isFailed ? Color.red : Color.secondary)
          .multilineTextAlignment(.trailing)
          .fixedSize(horizontal: false, vertical: true)
      }
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(status.isFailed ? status.text : "第 \(item.stage.isFirstSegment ? 1 : 2) 步，共 2 步，\(status.text)")
      // 第一段的进度在圆环按钮上读，不重复。
      .accessibilityHidden(item.stage.isSendingFromPhone)
      if let action = status.action {
        Button {
          if action == .delete { source.remove(item) } else { source.retry(item) }
        } label: {
          Text(action.title).font(.caption2.weight(.semibold)).foregroundStyle(Color.accentColor)
            .fixedSize()
            .contentShape(Rectangle().inset(by: -14))
        }
        .buttonStyle(.plain)
        .padding(.leading, 4)
      }
    }
    .frame(minHeight: 18)
  }
}

/// 第二段多久没动静了：到点自己重画一次，不用定时器。
private struct QuietTimeline<Content: View>: View {
  let item: TransferItem
  @ViewBuilder let content: (Bool) -> Content

  var body: some View {
    if let limit = TransferStatus.quietLimit(item.stage), let since = item.relayChangedAt {
      let deadline = since.addingTimeInterval(limit)
      TimelineView(.explicit([since, deadline])) { timeline in content(timeline.date >= deadline) }
    } else {
      content(false)
    }
  }
}

// MARK: 会话列表

/// 会话列表那一行的预览。
struct TransferPreview: View {
  let summary: ChatTransferSummary
  let qqOnline: Bool?

  var body: some View {
    switch summary {
    case .many(let count, let index, let current):
      HStack(spacing: 5) {
        ring(current)
        Text("[\(count) 个附件] 正在传第 \(index) 个")
      }
    case .one(let item):
      QuietTimeline(item: item) { quiet in
        if let status = TransferStatus.make(item, qqOnline: qqOnline, quiet: quiet) { one(item, status) }
      }
    }
  }

  @ViewBuilder private func one(_ item: TransferItem, _ status: TransferStatus) -> some View {
    let kind = "[\(item.kind.label)] "
    if status.isFailed {
      HStack(spacing: 5) {
        Image(systemName: "exclamationmark.circle.fill").font(.system(size: 14))
          .symbolRenderingMode(.palette).foregroundStyle(.white, .red).accessibilityHidden(true)
        Text(kind + (item.stage.isFirstSegment ? "没传完" : "没发出去"))
      }
      .foregroundStyle(.red)
    } else {
      HStack(spacing: 5) {
        if item.stage.isFirstSegment { ring(item) } else { TransferBars(first: status.first, second: status.second) }
        Text(kind + status.text).monospacedDigit()
      }
    }
  }

  private func ring(_ item: TransferItem) -> some View {
    TransferRing(progress: item.ringProgress ?? 0, lineWidth: 2, isEmpty: item.ringProgress == nil)
      .tint(Color.accentColor)
      .frame(width: 14, height: 14)
      .accessibilityHidden(true)
  }
}
