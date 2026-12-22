// 聊天记录搜索结果里的媒体预览：图片 / 表情缩略图、视频封面（播放角标 + 时长）、能直接播的语音。
// 2026-12-22 用户反馈搜索结果里媒体只有「[图片]」这样的文字；要能预览、限制大小，点媒体直接看 / 播，
// 点媒体以外的地方才跳到消息。iOS 的会话内查找、首页搜索，Mac 的会话内查找、侧栏搜索共用这一份。
import QQBridgeKit
import QQBridgeProto
import SwiftUI

struct SearchResultMedia: View {
  let message: Qqbridge_V1_Message
  let session: Session
  /// 整个结果列表共用一个（同时只放一条；行滚出屏幕不会把正在放的停掉）。
  let voice: VoicePlayer
  let requester: MediaRequester
  /// 长边上限：行高不能被大图撑开（iOS 列表 160，Mac 侧栏窄一些）。
  var maxSide: CGFloat = 160
  @State private var media: MediaTarget?
  /// 搜索结果是服务端的快照，不会自己刷新：这里记下后来推过来的缩略图（ord → sha256）。
  @State private var fetchedThumbs: [UInt32: String] = [:]

  enum Item {
    case image(Qqbridge_V1_ImageSegment)
    case sticker(Qqbridge_V1_MediaInfo, summary: String, size: CGSize?)
    case video(Qqbridge_V1_VideoSegment)
    case voice(Qqbridge_V1_RecordSegment)
  }

  /// 一行最多放几个图片 / 视频（再多的点进聊天看）。
  static let maxVisual = 3

  static func items(_ m: Qqbridge_V1_Message) -> [Item] {
    var out: [Item] = []
    for seg in m.segments {
      switch seg.kind {
      case .image(let i) where i.sticker: out.append(.sticker(i.media, summary: i.summary, size: Block.size(i.width, i.height, i.media)))
      case .image(let i): out.append(.image(i))
      case .marketFace(let f) where f.hasMedia && !f.media.sha256.isEmpty:
        out.append(.sticker(f.media, summary: f.summary, size: Block.size(0, 0, f.media)))
      case .video(let v): out.append(.video(v))
      case .record(let r): out.append(.voice(r))
      default: continue
      }
    }
    if let voice = out.first(where: { if case .voice = $0 { true } else { false } }) { return [voice] }
    return Array(out.prefix(maxVisual))
  }

  /// 整条只有媒体（加回复、空白）：文字摘要只是「[图片]」，有预览时不再重复显示。
  static func isMediaOnly(_ m: Qqbridge_V1_Message) -> Bool {
    guard !items(m).isEmpty else { return false }
    return m.segments.allSatisfy { seg in
      switch seg.kind {
      case .image, .video, .record, .marketFace, .reply: true
      case .text(let t): t.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      default: false
      }
    }
  }

  /// 按原始比例放进 maxSide × maxSide，不知道尺寸时图片按正方形、视频按 16:9；最小 48 免得细长图点不到。
  static func fit(_ size: CGSize?, maxSide: CGFloat, video: Bool) -> CGSize {
    let fallback = video ? CGSize(width: 16, height: 9) : CGSize(width: 1, height: 1)
    let s = size.flatMap { $0.width > 0 && $0.height > 0 ? $0 : nil } ?? fallback
    let scale = maxSide / max(s.width, s.height)
    return CGSize(width: max(48, (s.width * scale).rounded()), height: max(48, (s.height * scale).rounded()))
  }

  var body: some View {
    let items = Self.items(message)
    HStack(alignment: .top, spacing: 6) {
      ForEach(Array(items.enumerated()), id: \.offset) { index, item in
        view(item, index: index, count: items.count)
      }
    }
    .environment(\.session, session)
    .mediaViewer(item: $media, session: session, chatId: message.chatID)
  }

  @ViewBuilder private func view(_ item: Item, index: Int, count: Int) -> some View {
    // 几张并排时每张小一些，整排宽度不超过一张大图太多。
    let side = count > 1 ? max(64, maxSide * 0.6) : maxSide
    switch item {
    case .image(let i):
      let size = Self.fit(Block.size(i.width, i.height, i.media), maxSide: side, video: false)
      thumb(i.media, isVideo: false)
        .frame(width: size.width, height: size.height)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .modifier(MessageBlockAction(title: "打开图片") { media = target(.image, i.media) })
    case .sticker(let info, let summary, let size):
      let frame = Self.fit(size, maxSide: min(side, 120), video: false)
      // 表情和聊天里一样用原图（会动，几十 KB），不加底。
      StickerImage(sha256: info.state == .stored && !info.sha256.isEmpty ? info.sha256 : (info.thumbSha256.isEmpty ? nil : info.thumbSha256),
                   chatId: message.chatID, summary: summary)
        .frame(width: frame.width, height: frame.height)
        .onAppear { if info.state == .onDemand { requester.want(chatId: message.chatID, seq: message.seq, ord: info.ord, session: session) } }
        .modifier(MessageBlockAction(title: "查看表情", enabled: !info.sha256.isEmpty || !info.thumbSha256.isEmpty) {
          media = target(.image, info)
        })
    case .video(let v):
      let size = Self.fit(Block.size(v.width, v.height, v.media), maxSide: side, video: true)
      thumb(v.media, isVideo: true)
        .frame(width: size.width, height: size.height)
        .overlay {
          Image(systemName: "play.circle.fill").font(.system(size: min(36, size.height * 0.4))).foregroundStyle(.white.opacity(0.9))
            .shadow(color: .black.opacity(0.3), radius: 2)
        }
        .overlay(alignment: .bottomTrailing) {
          if v.durationSec > 0 {
            Text(Format.duration(Int(v.durationSec))).font(.caption2.monospacedDigit()).padding(.horizontal, 4).padding(.vertical, 1)
              .background(.black.opacity(0.5), in: Capsule()).foregroundStyle(.white).padding(4)
          }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .modifier(MessageBlockAction(title: "播放视频", value: v.durationSec > 0 ? Format.duration(Int(v.durationSec)) : "") {
          // 按需 / 过期的视频也直接打开播放器，由查看器当场向 QQ 要。
          media = target(.video, v.media)
        })
    case .voice(let r):
      let id = VoicePlaybackID(chatId: message.chatID, seq: message.seq, block: Int(r.media.ord))
      VStack(alignment: .leading, spacing: 2) {
        VoiceMessagePlaybackControl(record: r, voice: voice, outgoing: false, id: id) { voice.toggle(r, id: id, session: session) }
          .padding(.vertical, 6).padding(.horizontal, 10)
          .background(Color(.secondarySystemBackground), in: Capsule())
        if let error = voice.error(for: r, id: id) { Text(error).font(.caption).foregroundStyle(.secondary) }
      }
    }
  }

  /// 缩略图 / 封面：只用小图（QQ 缩略图或服务端的封面），没有封面的视频不拿视频原件当图；
  /// 没有缩略图的照片已存好时退到原图，按 maxPixel 缩小解码（和聊天里的 MediaThumb 一样）。
  @ViewBuilder private func thumb(_ info: Qqbridge_V1_MediaInfo, isVideo: Bool) -> some View {
    let sha: String? = {
      if !info.thumbSha256.isEmpty { return info.thumbSha256 }
      if let fetched = fetchedThumbs[info.ord] { return fetched }
      if !isVideo, info.state == .stored, !info.sha256.isEmpty { return info.sha256 }
      return nil
    }()
    CachedImage(sha256: sha, chatId: message.chatID, maxPixel: maxSide * 2.5) {
      ZStack {
        Rectangle().fill(.quaternary)
        if info.state == .expired || info.state == .failed {
          Image(systemName: isVideo ? "video.slash" : "photo.badge.exclamationmark").foregroundStyle(.secondary)
        } else if sha == nil {
          Image(systemName: isVideo ? "video" : "photo").foregroundStyle(.secondary)
        }
      }
    }
    .aspectRatio(contentMode: .fill)
    .task(id: "\(message.searchKey):\(info.ord):\(sha ?? "")") {
      guard sha == nil, info.state != .expired, info.state != .failed else { return }
      await fetchThumb(info, isVideo: isVideo)
    }
  }

  /// 向服务端要 QQ 缩略图 / 封面（不下原件），等 Subscribe 推「下好了」。先登记再请求（MediaReady 的约定）。
  /// 视频只认缩略图事件（原件是视频文件，不能当图片解）；照片的原件下好了也能用（按 maxPixel 缩小解码）。
  private func fetchThumb(_ info: Qqbridge_V1_MediaInfo, isVideo: Bool) async {
    let watch = MediaReady.shared.watch(chatId: message.chatID, seq: message.seq, ord: info.ord, thumb: isVideo ? true : nil)
    defer { watch.cancel() }
    requester.want(chatId: message.chatID, seq: message.seq, ord: info.ord, session: session)
    guard let e = await watch.next(timeout: .seconds(120)), e.state == "stored", !e.sha256.isEmpty else { return }
    fetchedThumbs[info.ord] = e.sha256
  }

  private func target(_ kind: MediaTarget.Kind, _ info: Qqbridge_V1_MediaInfo) -> MediaTarget {
    var t = MediaTarget(kind: kind, media: info, chatId: message.chatID, seq: message.seq)
    // 查看器上给「在聊天中查看」：搜索结果点媒体不跳消息，想看上下文从这里回去。
    t.showInChat = true
    if kind == .image {
      // 同一条消息里的几张图能左右翻。
      let images: [MediaTarget] = Self.items(message).compactMap {
        guard case .image(let i) = $0 else { return nil }
        var g = MediaTarget(kind: .image, media: i.media, chatId: message.chatID, seq: message.seq)
        g.showInChat = true
        return g
      }
      if images.count > 1 { t.gallery = images }
    }
    return t
  }
}

/// 结果行：点媒体以外的地方跳到消息。媒体自己的按钮 / 点按手势优先（子视图的手势先于父视图的 onTapGesture），
/// 所以不能用整行的 Button 包住媒体（行按钮会把点媒体也当成跳转）。
struct SearchResultTap: ViewModifier {
  let label: String
  let action: () -> Void

  func body(content: Content) -> some View {
    content
      .contentShape(Rectangle())
      .onTapGesture(perform: action)
      .accessibilityElement(children: .contain)
      .accessibilityAction(named: Text(label), action)
  }
}
