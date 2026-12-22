import CoreGraphics
import QQBridgeProto
import Testing
@testable import BetterChat

/// 2026-12-22：搜索结果里的媒体预览（SearchResultMedia）挑哪些段、什么时候不再显示「[图片]」、尺寸上限。
@MainActor
struct SearchResultMediaTests {
  private func image(_ w: UInt32, _ h: UInt32, sticker: Bool = false) -> Qqbridge_V1_Segment {
    var i = Qqbridge_V1_ImageSegment()
    i.width = w; i.height = h; i.sticker = sticker
    i.media.sha256 = "img"
    var s = Qqbridge_V1_Segment(); s.kind = .image(i); return s
  }
  private func text(_ t: String) -> Qqbridge_V1_Segment {
    var x = Qqbridge_V1_TextSegment(); x.text = t
    var s = Qqbridge_V1_Segment(); s.kind = .text(x); return s
  }
  private func voice() -> Qqbridge_V1_Segment {
    var r = Qqbridge_V1_RecordSegment(); r.durationSec = 3
    var s = Qqbridge_V1_Segment(); s.kind = .record(r); return s
  }
  private func message(_ segments: [Qqbridge_V1_Segment]) -> Qqbridge_V1_Message {
    var m = Qqbridge_V1_Message(); m.chatID = 7; m.seq = 1; m.segments = segments; return m
  }

  @Test func picksMediaAndCapsTheCount() {
    let m = message((0..<5).map { _ in image(100, 100) })
    #expect(SearchResultMedia.items(m).count == SearchResultMedia.maxVisual)
    #expect(SearchResultMedia.items(message([text("没有媒体")])).isEmpty)
    // 语音单独一条（QQ 的语音消息不和别的混在一起）。
    #expect(SearchResultMedia.items(message([voice()])).count == 1)
    if case .sticker = SearchResultMedia.items(message([image(1, 1, sticker: true)])).first {} else { Issue.record("表情图片应显示为表情") }
  }

  @Test func mediaOnlyHidesThePlaceholderText() {
    #expect(SearchResultMedia.isMediaOnly(message([image(10, 10), text("  ")])))
    #expect(!SearchResultMedia.isMediaOnly(message([text("看这个"), image(10, 10)])))
    #expect(!SearchResultMedia.isMediaOnly(message([text("纯文字")])))
  }

  @Test func fitsInsideTheBoxWithoutStretching() {
    let wide = SearchResultMedia.fit(CGSize(width: 4000, height: 1000), maxSide: 160, video: false)
    #expect(wide == CGSize(width: 160, height: 48))
    let tall = SearchResultMedia.fit(CGSize(width: 1000, height: 2000), maxSide: 160, video: false)
    #expect(tall == CGSize(width: 80, height: 160))
    let small = SearchResultMedia.fit(CGSize(width: 20, height: 20), maxSide: 160, video: false)
    #expect(small == CGSize(width: 160, height: 160))
    #expect(SearchResultMedia.fit(nil, maxSide: 160, video: true) == CGSize(width: 160, height: 90))
  }
}
