// 小程序 / 分享卡片能不能点开：挑出能用浏览器打开的链接。
import Foundation
import Testing
@testable import BetterChat

@MainActor struct AppCardTests {
  private func card(_ news: String) -> AppCard? {
    AppCard.parse(json: #"{"prompt":"[分享]空间说说","bizsrc":"qzone.shuoshuoshareonlytext","meta":{"news":{"title":"分享了一条说说","desc":"正文","tag":"QQ空间",\#(news)}}}"#, app: "com.tencent.tuwen.lua")
  }

  @Test func qzoneCardFallsBackToWebLink() {
    let web = "https://mobile.qzone.qq.com/l?a=311&i=x&u=1"
    #expect(card(#""jumpUrl":"mqqapi://qzoneschema/?schema=abc","pcJumpUrl":"\#(web)""#)?.url?.absoluteString == web)
    #expect(card(#""jumpUrl":"mqqapi://qzoneschema/?schema=abc","legacyUrl":"\#(web)""#)?.url?.absoluteString == web)
  }

  @Test func nonWebDesktopLinkStaysClosed() {
    #expect(card(#""jumpUrl":"https://m.q.qq.com/a/s/1","pcJumpUrl":"miniapp://open/1036?url=x""#)?.url == nil)
  }

  @Test func ordinaryLinkStillWins() {
    #expect(card(#""jumpUrl":"https://zhihu.com/q","pcJumpUrl":"https://other.com""#)?.url?.absoluteString == "https://zhihu.com/q")
  }
}
