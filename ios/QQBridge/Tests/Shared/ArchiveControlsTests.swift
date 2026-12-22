// 关于页存档区：按服务端建议显示哪些按钮，以及错误码转成的提示。
import QQBridgeProto
import Testing
@testable import BetterChat
@testable import QQBridgeKit

@Suite
struct ArchiveControlsTests {
  private func summary(_ advice: Qqbridge_V1_ArchiveAdvice, filling: Bool = false, recheckSince: Int64 = 0, text: String = "") -> Qqbridge_V1_ArchiveSummary {
    var a = Qqbridge_V1_ArchiveSummary()
    a.advice = advice
    a.filling = filling
    a.recheckSince = recheckSince
    a.adviceText = text
    return a
  }

  @Test func oldServerHidesRecheck() {
    // 旧服务端不带 advice，也没有 RecheckArchive：不显示重新核对，footer 也不提。
    let c = ArchiveControls(summary(.unspecified, recheckSince: 100), busy: false)
    #expect(!c.showsRecheckRecent)
    #expect(c.recheckSince == nil)
    #expect(!c.footer.contains("重新核对"))
    #expect(c.fillNowEnabled)
    #expect(!c.showsRelogin)
  }

  @Test func reloginDisablesActions() {
    let c = ArchiveControls(summary(.relogin), busy: false)
    #expect(c.showsRelogin)
    #expect(!c.fillNowEnabled)
    #expect(c.showsRecheckRecent && !c.recheckRecentEnabled)
  }

  @Test func recheckShowsSinceButton() {
    let c = ArchiveControls(summary(.recheck, recheckSince: 1_700_000_000), busy: false)
    #expect(c.recheckSince == 1_700_000_000)
    #expect(c.recheckSinceEnabled && c.recheckRecentEnabled && c.fillNowEnabled)
    #expect(ArchiveControls(summary(.recheck), busy: false).recheckSince == nil)
  }

  @Test func busyOrFillingDisablesEverything() {
    for c in [ArchiveControls(summary(.fillNow), busy: true), ArchiveControls(summary(.recheck, filling: true, recheckSince: 5), busy: false)] {
      #expect(!c.fillNowEnabled && !c.recheckSinceEnabled && !c.recheckRecentEnabled)
    }
  }

  @Test func footerPrefersServerText() {
    #expect(ArchiveControls(summary(.wait, text: "正在补"), busy: false).footer == "正在补")
    #expect(ArchiveControls(summary(.none), busy: false).footer.contains("重新核对"))
  }

  @Test func unimplementedMeansOldServer() {
    #expect(LoadState.describe(APIError(code: .unimplemented, message: "unimplemented")) == "服务端版本太旧，请先更新服务端")
    #expect(LoadState.describe(APIError(code: .internalError, message: "出错了")) == "出错了")
  }
}
