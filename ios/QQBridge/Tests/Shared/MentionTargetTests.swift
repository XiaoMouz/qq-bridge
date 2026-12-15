import Testing
@testable import BetterChat

@Suite
struct MentionTargetTests {
  private func target(_ seq: Int64, flags: UInt32 = 1 << 5) -> MentionTarget {
    MentionTarget(seq: seq, flags: flags, includeAll: true)!
  }

  @Test func mergeSkipsMessagesAlreadyCounted() {
    // 服务端查到的 seq 5 和本地新到的 seq 5 是同一条：只算一次。
    let merged = MentionTarget.merge([target(5), target(3)], [target(7), target(5), target(7)])
    #expect(merged.map(\.seq) == [7, 5, 3])
  }

  @Test func mergeKeepsExistingKind() {
    let merged = MentionTarget.merge([target(5, flags: 1 << 8)], [target(5, flags: 1 << 5)])
    #expect(merged.count == 1 && merged[0].kind == .reply)
  }
}
