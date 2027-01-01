// 发附件两段进度的文案规则，以及用假数据把真实的气泡、会话列表行画成图片（人工对照设计稿）。
// 图片路径打印在测试输出里（「快照：」开头）。
import QQBridgeProto
import SwiftUI
import Testing
import UIKit

@testable import BetterChat
@testable import QQBridgeKit

@MainActor
struct TransferStatusTests {
  private func status(_ stage: TransferStage, sent: Int64 = 18_300_000, relayed: Int64? = nil, online: Bool? = true, quiet: Bool = false) -> TransferStatus? {
    .make(stage, size: 48_200_000, sent: sent, relayed: relayed, qqOnline: online, quiet: quiet)
  }

  @Test func firstSegment() {
    #expect(status(.preparing)?.text == "正在准备")
    #expect(status(.waiting) == .init(first: .empty, second: .empty, text: "排队中"))
    #expect(status(.uploading(0.38)) == .init(first: .progress(0.38), second: .empty, text: "18.3 / 48.2 MB"))
    #expect(status(.paused(0.38)) == .init(first: .progress(0.38), second: .empty, text: "等待网络…"))
    #expect(status(.failed(segment: .first, reason: .stopped, progress: 0.38))
      == .init(first: .stopped(0.38), second: .empty, text: "没传完，已传 18.3 MB", isFailed: true, action: .resume))
    #expect(status(.failed(segment: .first, reason: .tooLarge, progress: 0))
      == .init(first: .stopped(0), second: .empty, text: "超过 1 GB，发不了", isFailed: true, action: .delete))
    #expect(status(.failed(segment: .first, reason: .missingFile, progress: 0))?.text == "原文件找不到了")
  }

  @Test func secondSegment() {
    #expect(status(.queued)?.text == "排队发到 QQ")
    // 不知道在不在线时不说「等上线」。
    #expect(status(.queued, online: nil)?.text == "排队发到 QQ")
    #expect(status(.queued, online: false) == .init(first: .full, second: .empty, text: "等 QQ 上线后自动发"))
    #expect(status(.relaying(nil)) == .init(first: .full, second: .sliding, text: "正在发到 QQ"))
    #expect(status(.relaying(0.38), relayed: 18_300_000) == .init(first: .full, second: .progress(0.38), text: "发到 QQ：18.3 / 48.2 MB"))
    #expect(status(.relaying(nil), quiet: true)?.text == "QQ 还在处理，大文件会久一些")
    #expect(status(.confirming) == .init(first: .full, second: .full, text: "等 QQ 确认"))
    #expect(status(.failed(segment: .second, reason: .rejected("x"), progress: 0.4))
      == .init(first: .full, second: .failed, text: "QQ 没发出去", isFailed: true, action: .resend))
    #expect(status(.sent) == nil)
    #expect(TransferStatus.quietLimit(.relaying(nil)) == 60)
    #expect(TransferStatus.quietLimit(.relaying(0.2)) == 30)
    #expect(TransferStatus.quietLimit(.queued) == nil)
  }

  @Test func stoppedNoticeText() {
    let one = UploadStoppedNotice.content([.init(chatId: 1, kind: .video, reason: .stopped)])
    #expect(one == ("视频没传完", "打开 BetterChat 可以接着传"))
    let large = UploadStoppedNotice.content([.init(chatId: 1, kind: .file, reason: .tooLarge)])
    #expect(large == ("文件没传完", "超过 1 GB，发不了"))
    let many = UploadStoppedNotice.content([.init(chatId: 1, kind: .video, reason: .stopped), .init(chatId: 1, kind: .image, reason: .stopped)])
    #expect(many.title == "2 个附件没传完")
  }
}

@Suite(.serialized) @MainActor
struct TransferSnapshotTests {
  private static let dir: URL = {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("betterchat-upload-ui", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }()

  private struct Fixture {
    let session: Session
    let thumb: URL
  }

  private func fixture() throws -> Fixture {
    let container = FileManager.default.temporaryDirectory.appendingPathComponent("snap-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
    let session = try Session(config: ServerConfig(baseURL: URL(string: "http://127.0.0.1:9")!), token: "test", container: container)
    // 画一张和设计稿一样的山坡当首帧。
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    let picture = UIGraphicsImageRenderer(size: CGSize(width: 660, height: 660), format: format).image { context in
      let sky = [UIColor(red: 0.53, green: 0.75, blue: 0.96, alpha: 1).cgColor, UIColor(red: 0.95, green: 0.87, blue: 0.76, alpha: 1).cgColor]
      let gradient = CGGradient(colorsSpace: nil, colors: sky as CFArray, locations: nil)!
      context.cgContext.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: 660), options: [])
      UIColor(red: 0.36, green: 0.62, blue: 0.42, alpha: 1).setFill()
      UIBezierPath(ovalIn: CGRect(x: -180, y: 330, width: 840, height: 700)).fill()
      UIColor(red: 0.24, green: 0.48, blue: 0.35, alpha: 1).setFill()
      UIBezierPath(ovalIn: CGRect(x: 150, y: 390, width: 800, height: 700)).fill()
    }
    let thumb = container.appendingPathComponent("thumb.jpg")
    try picture.jpegData(compressionQuality: 0.9)!.write(to: thumb)
    return Fixture(session: session, thumb: thumb)
  }

  private func item(_ f: Fixture, _ id: Int64, _ stage: TransferStage, kind: TransferKind = .video, sent: Int64 = 18_300_000, relayed: Int64? = nil,
                    batchCount: Int = 1) -> TransferItem {
    .preview(id: id, chatId: 1, kind: kind, name: "设计稿 2027.zip", size: 48_200_000, width: 480, height: 480, duration: kind == .video ? 42 : 0,
             batchCount: batchCount, thumbURL: f.thumb, stage: stage, sentBytes: sent, relayedBytes: relayed, relayChangedAt: Date())
  }

  /// 真实的 MessageRow：发件箱条目 + 假的上传状态。
  private func rows(_ f: Fixture, _ items: [TransferItem], online: Bool? = true) -> some View {
    let members = GroupMembers(), bubbles = BubbleFrames()
    var context = MessageContext(
      selfUin: 1, isGroup: false, chatId: 1, store: f.session.store, members: members, avatars: AvatarBook(), requester: MediaRequester(),
      selection: MessageSelection(), voice: VoicePlayer(), actions: ChatActions(), session: f.session, highlight: MessageHighlight(),
      lookup: ChatLookup(), bubbleFrames: bubbles)
    context.transfers = TransferSource(item: { id in items.first { $0.id == id } }, qqOnline: { online }, retry: { _ in }, remove: { _ in })
    let time = Int64(Date().timeIntervalSince1970)
    return VStack(spacing: 8) {
      ForEach(items) { item in
        MessageRow(item: .outgoing(Self.entry(item, time: time)), context: context, previous: .outgoing(Self.entry(item, time: time)))
      }
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 12)
    .environment(\.session, f.session)
  }

  private static func entry(_ item: TransferItem, time: Int64) -> Qqbridge_V1_OutboxEntry {
    var entry = Qqbridge_V1_OutboxEntry()
    entry.clientRandomID = item.id
    entry.chatID = 1
    entry.createdAt = time
    entry.state = item.stage.isFailed ? .failed : .sending
    if case .failed(_, let reason, _) = item.stage { entry.error = reason.message }
    var segment = Qqbridge_V1_OutgoingSegment()
    switch item.kind {
    case .file:
      segment.file.sha256 = String(repeating: "a", count: 64)
      segment.file.name = item.name
    case .video: segment.video.sha256 = String(repeating: "b", count: 64)
    default: segment.image.sha256 = String(repeating: "c", count: 64)
    }
    entry.segments = [segment]
    return entry
  }

  private func snapshot(_ name: String, width: CGFloat = 393, dark: Bool = false, size: DynamicTypeSize = .large, _ content: some View) async throws {
    let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    window.overrideUserInterfaceStyle = dark ? .dark : .light
    let host = UIHostingController(rootView: AnyView(
      content.environment(AppModel.shared).environment(\.dynamicTypeSize, size).background(Color(.systemBackground))))
    host.safeAreaRegions = []
    host.view.backgroundColor = .systemBackground
    window.rootViewController = host
    let height = host.sizeThatFits(in: CGSize(width: width, height: 2000)).height
    window.frame = CGRect(x: 0, y: 0, width: width, height: height.rounded(.up))
    window.isHidden = false
    host.view.layoutIfNeeded()
    // 等图片解码、进度条动画走完。
    try await Task.sleep(for: .milliseconds(900))
    let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
    let url = Self.dir.appendingPathComponent("\(name).png")
    try image.pngData()?.write(to: url)
    print("快照：\(url.path)")
    #expect(height > 40)
    window.isHidden = true
    window.rootViewController = nil
  }

  private func dialog(_ id: Int64, _ name: String) -> DialogItem {
    var d = Qqbridge_V1_Dialog()
    d.chatID = id
    d.peerID = id * 1001
    d.topTime = Int64(Date().timeIntervalSince1970)
    var p = Qqbridge_V1_Peer()
    p.name = name
    return DialogItem(dialog: d, peer: p)
  }

  private func dialogs(_ f: Fixture) -> some View {
    let list: [(DialogItem, ChatTransferSummary)] = [
      (dialog(1, "周末爬山"), .one(item(f, 1, .uploading(0.38)))),
      (dialog(2, "产品群"), .one(item(f, 2, .relaying(nil), kind: .file))),
      (dialog(3, "老王"), .one(item(f, 3, .failed(segment: .first, reason: .stopped, progress: 0.38)))),
      (dialog(4, "小李"), .one(item(f, 4, .failed(segment: .second, reason: .rejected("QQ 拒绝了"), progress: 0)))),
      (dialog(5, "家人"), .one(item(f, 5, .relaying(0.38), relayed: 18_300_000))),
      (dialog(6, "大学同学"), .many(count: 3, index: 1, current: item(f, 6, .uploading(0.6), kind: .image, batchCount: 3))),
    ]
    return VStack(spacing: 0) {
      ForEach(list, id: \.0.id) { row in
        DialogRow(item: row.0, typing: false, transfer: row.1).padding(.horizontal, 16).padding(.vertical, 8)
        Divider().padding(.leading, 76)
      }
    }
    .environment(\.session, f.session)
  }

  @Test func bubbles() async throws {
    let f = try fixture()
    let uploading = item(f, 1, .uploading(0.38))
    let relaying = item(f, 2, .relaying(nil))
    let stopped = item(f, 3, .failed(segment: .first, reason: .stopped, progress: 0.38))
    let refused = item(f, 4, .failed(segment: .second, reason: .rejected("QQ 拒绝了"), progress: 0))
    try await snapshot("1-第一段", rows(f, [uploading]))
    try await snapshot("2-第二段", rows(f, [relaying]))
    try await snapshot("2b-第二段有进度", rows(f, [item(f, 5, .relaying(0.38), relayed: 18_300_000)]))
    try await snapshot("3-发送完成", rows(f, [item(f, 6, .sent)]))
    try await snapshot("4-文件", rows(f, [item(f, 7, .uploading(0.62), kind: .file, sent: 29_900_000), item(f, 8, .relaying(nil), kind: .file)]))
    try await snapshot("5-第一段没传完", rows(f, [stopped]))
    try await snapshot("6-第二段失败", rows(f, [refused]))
    try await snapshot("7-QQ不在线", rows(f, [item(f, 9, .queued)], online: false))
    try await snapshot("8-会话列表", dialogs(f))

    try await snapshot("深色-第一段", dark: true, rows(f, [uploading]))
    try await snapshot("深色-第二段", dark: true, rows(f, [relaying]))
    try await snapshot("深色-第一段没传完", dark: true, rows(f, [stopped]))
    try await snapshot("深色-第二段失败", dark: true, rows(f, [refused]))
    try await snapshot("最大字号-第一段没传完", size: .accessibility5, rows(f, [stopped]))
  }
}
