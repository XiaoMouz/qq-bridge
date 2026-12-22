import Testing
import UIKit
@testable import BetterChat

/// 2026-12-22 用户反馈：消息里的 @ 徽章只有一小块能点。整张徽章（含内边距）都要认成这个人。
@Suite(.serialized) @MainActor
struct MacMentionBadgeHitTests {
  private func textView() -> (MacMessageTextView, CGRect) {
    let font = UIFont.preferredFont(forTextStyle: .body)
    let base: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: UIColor.label]
    let badge = MentionBadgeRenderer.render(name: "测试成员", avatar: nil, outgoing: false)
    let text = NSMutableAttributedString(string: "你好 ", attributes: base)
    let start = text.length
    text.append(MacMessageText.mentionPiece(userId: 42, image: badge.image, y: badge.baselineOffset, attrs: base))
    text.append(NSAttributedString(string: " 后面还有字", attributes: base))
    let view = MacMessageTextView(frame: CGRect(x: 0, y: 0, width: 600, height: 80))
    view.isEditable = false
    view.isScrollEnabled = false
    view.textContainerInset = .zero
    view.textContainer.lineFragmentPadding = 0
    view.attributedText = text
    view.layoutIfNeeded()
    let from = view.position(from: view.beginningOfDocument, offset: start)!
    let to = view.position(from: from, offset: 1)!
    return (view, view.firstRect(for: view.textRange(from: from, to: to)!))
  }

  @Test func wholeBadgeIsClickable() {
    let (view, rect) = textView()
    #expect(rect.width > 40)
    for fraction in stride(from: 0.05, through: 0.95, by: 0.1) {
      let point = CGPoint(x: rect.minX + rect.width * fraction, y: rect.midY)
      #expect(view.mention(at: point) == 42, "徽章 \(Int(fraction * 100))% 处点不到")
    }
    // 上下边缘（胶囊的内边距）也算。
    #expect(view.mention(at: CGPoint(x: rect.maxX - 3, y: rect.minY + 1)) == 42)
    #expect(view.mention(at: CGPoint(x: rect.maxX - 3, y: rect.maxY - 1)) == 42)
  }

  @Test func plainTextAroundBadgeIsNotMention() {
    let (view, rect) = textView()
    #expect(view.mention(at: CGPoint(x: rect.maxX + 20, y: rect.midY)) == nil)
    #expect(view.mention(at: CGPoint(x: 2, y: rect.midY)) == nil)
    // 文末以外的空白处。
    #expect(view.mention(at: CGPoint(x: 590, y: rect.midY)) == nil)
  }
}
