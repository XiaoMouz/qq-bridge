// iOS 的群成员加载（Mac 用 MacGroupResource，见 macos/BetterChat/Tests/MacGroupResourceTests.swift）。
#if !targetEnvironment(macCatalyst)
import Foundation
import QQBridgeProto
import Testing
@testable import BetterChat

@Suite @MainActor
struct GroupMembersRetryTests {
  private func member(_ id: Int64) -> Qqbridge_V1_GroupMember {
    var m = Qqbridge_V1_GroupMember()
    m.userID = id
    m.card = "成员\(id)"
    return m
  }

  @Test func failedLoadCanBeRetried() async {
    let members = GroupMembers()
    var calls = 0
    let r1 = await members.load { calls += 1; throw URLError(.timedOut) }
    #expect(!r1)
    #expect(members.list.isEmpty)
    // 失败后不算加载过：下一次普通加载还会再要。
    let r2 = await members.load { calls += 1; return [member(1), member(2)] }
    #expect(r2)
    #expect(calls == 2 && members.list.count == 2 && members.displayName(2) == "成员2")
  }

  @Test func successfulLoadIsCachedUntilRefresh() async {
    let members = GroupMembers()
    var calls = 0
    let r3 = await members.load { calls += 1; return [member(1)] }
    #expect(r3)
    let r4 = await members.load { calls += 1; return [] }
    #expect(!r4)
    #expect(calls == 1 && members.list.count == 1)
    let r5 = await members.load(refresh: true) { calls += 1; return [member(1), member(3)] }
    #expect(r5)
    #expect(calls == 2 && members.list.count == 2)
  }

  @Test func failedRefreshKeepsExistingMembers() async {
    let members = GroupMembers()
    let r6 = await members.load { [member(1)] }
    #expect(r6)
    let r7 = await members.load(refresh: true) { throw URLError(.notConnectedToInternet) }
    #expect(!r7)
    #expect(members.list.count == 1)
  }
}
#endif
