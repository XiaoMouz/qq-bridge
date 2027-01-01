import QQBridgeKit
import Testing
import UIKit

@testable import BetterChat

@MainActor
struct UploadCenterTests {
  @Test func byteTextUsesOneUnit() {
    #expect(ByteText.progress(18_300_000, 48_200_000) == "18.3 / 48.2 MB")
    #expect(ByteText.progress(300_000, 48_200_000) == "0.3 / 48.2 MB")
    #expect(ByteText.progress(120_000, 640_000) == "120 / 640 KB")
    #expect(ByteText.progress(512_000_000, 1_020_000_000) == "0.51 / 1.02 GB")
    #expect(ByteText.size(18_300_000) == "18.3 MB")
  }

  @Test func systemProgressText() {
    let one = UploadManager.Activity(count: 1, sentBytes: 18_300_000, totalBytes: 48_200_000, kind: .video)
    #expect(UploadProgressText.title(one) == "正在发送视频")
    #expect(UploadProgressText.subtitle(one) == "18.3 / 48.2 MB")
    let three = UploadManager.Activity(count: 3, sentBytes: 1, totalBytes: 48_200_000, kind: .image)
    #expect(UploadProgressText.title(three) == "正在发送 3 个附件")
  }

  /// 刚有进度时被停 = 用户点的；卡住、等网络时 = 系统收回，后台接着传。
  @Test func tellsUserStopFromSystemReclaim() {
    let now = Date()
    #expect(UploadInterruption.isUserStop(lastProgress: now.addingTimeInterval(-1), waitingForNetwork: false, now: now))
    #expect(!UploadInterruption.isUserStop(lastProgress: now.addingTimeInterval(-60), waitingForNetwork: false, now: now))
    #expect(!UploadInterruption.isUserStop(lastProgress: now, waitingForNetwork: true, now: now))
  }

  @Test func backgroundTaskIdentifierIsPermitted() throws {
    let permitted = try #require(Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String])
    #expect(permitted == ["com.xiaomouz.betterchat.upload.*"])
  }

  @Test func attachmentsBecomeDrafts() throws {
    let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 20), format: .init(for: .init(displayScale: 1))).image { _ in }
    let jpeg = try #require(image.jpegData(compressionQuality: 0.8))
    let photo = Attachment(payload: .image(jpeg), preview: nil).uploadDraft
    #expect(photo.mime == "image/jpeg")
    #expect((photo.width, photo.height) == (40, 20))
    let gif = Attachment(payload: .image(Data("GIF89a".utf8)), preview: nil).uploadDraft
    #expect((gif.mime, gif.name) == ("image/gif", "image.gif"))

    var movie = Attachment(payload: .video(URL(fileURLWithPath: "/tmp/a.mov")), preview: image)
    movie.duration = 12
    #expect(movie.uploadDraft.kind == .video)
    #expect(movie.uploadDraft.duration == 12)
    #expect(movie.uploadDraft.thumbnail != nil)
    let file = Attachment(payload: .file(URL(fileURLWithPath: "/tmp/x.pdf"), name: "说明.pdf"), preview: nil).uploadDraft
    #expect((file.mime, file.name) == ("application/pdf", "说明.pdf"))
  }
}
