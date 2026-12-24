import Foundation

/// 转发选会话时选中的一项：已有的会话，或还没有会话的好友 / 群（发送前再建会话）。
enum ForwardTarget: Hashable, Sendable {
  case chat(Int64)
  case friend(Int64)
  case group(Int64)
}

/// 转发多选：按选中的先后记下，最多 20 个（服务端一次最多转发到 20 个会话，见 packages/server/src/messages/forwarding.ts）。
/// 和搜索词无关：换了搜索词，之前选的还在。
struct ForwardSelection: Equatable {
  static let limit = 20

  private(set) var targets: [ForwardTarget] = []

  var count: Int { targets.count }
  var isEmpty: Bool { targets.isEmpty }
  var isFull: Bool { targets.count >= Self.limit }

  func contains(_ target: ForwardTarget) -> Bool { targets.contains(target) }

  /// 选中 / 取消选中；满了再点没选的不加，返回 false。
  @discardableResult
  mutating func toggle(_ target: ForwardTarget) -> Bool {
    if let i = targets.firstIndex(of: target) {
      targets.remove(at: i)
      return true
    }
    guard !isFull else { return false }
    targets.append(target)
    return true
  }

  mutating func removeAll() { targets = [] }

  /// 把选中的换成会话 id（好友 / 群由 open 建会话），按选中顺序、去掉重复（好友选中后又出现了会话等情况）。
  /// 调用方被取消时不再继续建会话，抛出 CancellationError。
  @MainActor
  static func resolve(_ targets: [ForwardTarget], open: @MainActor (ForwardTarget) async throws -> Int64) async throws -> [Int64] {
    var ids: [Int64] = []
    for target in targets {
      let id: Int64
      if case .chat(let chat) = target {
        id = chat
      } else {
        try Task.checkCancellation()
        id = try await open(target)
      }
      if !ids.contains(id) { ids.append(id) }
    }
    try Task.checkCancellation()
    return ids
  }
}
