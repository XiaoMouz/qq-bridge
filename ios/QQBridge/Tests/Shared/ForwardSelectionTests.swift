import Testing
@testable import BetterChat

/// 2026-12-24 转发多选：勾选、上限 20、发送前把好友 / 群换成会话 id。
@MainActor
struct ForwardSelectionTests {
  @Test func toggleAddsAndRemovesInOrder() {
    var s = ForwardSelection()
    s.toggle(.chat(1))
    s.toggle(.friend(2))
    s.toggle(.group(3))
    #expect(s.targets == [.chat(1), .friend(2), .group(3)])
    s.toggle(.friend(2))
    #expect(s.targets == [.chat(1), .group(3)])
    #expect(!s.contains(.friend(2)))
    // 好友和群的号码相同也是不同的目标。
    s.toggle(.friend(3))
    #expect(s.count == 3)
  }

  @Test func stopsAtLimitButStillAllowsDeselect() {
    var s = ForwardSelection()
    for i in 1...ForwardSelection.limit {
      let added = s.toggle(.chat(Int64(i)))
      #expect(added)
    }
    #expect(s.isFull)
    let overflow = s.toggle(.chat(99))
    #expect(!overflow)
    #expect(s.count == ForwardSelection.limit)
    let removed = s.toggle(.chat(1))
    #expect(removed)
    #expect(!s.isFull)
    let readded = s.toggle(.chat(99))
    #expect(readded)
  }

  @Test func resolveOpensContactsAndDedupes() async throws {
    var opened: [ForwardTarget] = []
    let ids = try await ForwardSelection.resolve([.chat(10), .friend(5), .group(7), .chat(50)]) { target in
      opened.append(target)
      if case .friend = target { return 50 }  // 好友的会话和已选的会话是同一个
      return 70
    }
    #expect(opened == [.friend(5), .group(7)])
    #expect(ids == [10, 50, 70])
  }

  @Test func resolveStopsWhenCancelled() async {
    let task = Task { @MainActor in
      try await ForwardSelection.resolve([.friend(1), .friend(2)]) { _ in
        withUnsafeCurrentTask { $0?.cancel() }
        return 1
      }
    }
    let result = await task.result
    #expect(throws: CancellationError.self) { try result.get() }
  }
}
