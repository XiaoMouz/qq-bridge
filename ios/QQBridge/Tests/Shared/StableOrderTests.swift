@testable import QQBridgeKit
import QQBridgeProto
import Testing
@testable import BetterChat

private func item(_ id: Int64, _ name: String = "", pinned: Bool = false) -> DialogItem {
  var dialog = Qqbridge_V1_Dialog()
  dialog.chatID = id
  dialog.peerID = id
  dialog.pinned = pinned
  var peer = Qqbridge_V1_Peer()
  peer.name = name.isEmpty ? "会话\(id)" : name
  return DialogItem(dialog: dialog, peer: peer)
}

struct StableOrderTests {
  @Test func firstNonEmptyResultRecordsOrder() {
    let empty = StableOrder.merge(order: nil, latest: [])
    #expect(empty.order.isEmpty)
    let first = StableOrder.merge(order: empty.order, latest: [item(3), item(1), item(2)])
    #expect(first.order == [3, 1, 2])
    #expect(first.items.map(\.id) == [3, 1, 2])
  }

  @Test func reorderedResultKeepsRecordedOrder() {
    // 会话 2 来了新消息，被观察结果顶到最前。
    let merged = StableOrder.merge(order: [3, 1, 2], latest: [item(2), item(3), item(1)])
    #expect(merged.order == [3, 1, 2])
    #expect(merged.items.map(\.id) == [3, 1, 2])
  }

  @Test func newChatsAppendedAtEnd() {
    let merged = StableOrder.merge(order: [3, 1], latest: [item(5), item(3), item(4), item(1)])
    #expect(merged.order == [3, 1, 5, 4])
    #expect(merged.items.map(\.id) == [3, 1, 5, 4])
  }

  @Test func removedChatsDropped() {
    let merged = StableOrder.merge(order: [3, 1, 2], latest: [item(2), item(3)])
    #expect(merged.order == [3, 2])
    #expect(merged.items.map(\.id) == [3, 2])
  }

  @Test func rowContentUpdatedInPlace() {
    let merged = StableOrder.merge(order: [1, 2], latest: [item(2, "新名字", pinned: true), item(1, "旧")])
    #expect(merged.items.map(\.id) == [1, 2])
    #expect(merged.items[1].title == "新名字")
    #expect(merged.items[1].dialog.pinned)
    #expect(merged.items[0].title == "旧")
  }

  @Test func duplicateIdsKeptOnce() {
    let merged = StableOrder.merge(order: [1], latest: [item(2), item(1), item(2)])
    #expect(merged.order == [1, 2])
  }
}
