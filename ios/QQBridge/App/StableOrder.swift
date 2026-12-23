// 冻结列表顺序：会话观察每来一条新消息就按 topTime 重排，选会话、搜索结果的行会在手指下移动，
// 容易点错（2026-12-23 用户反馈转发列表「实时更新哪个群正在发消息」）。
// 第一次拿到非空结果时记下顺序，之后只按 id 换上最新内容（名字、头像、置顶图标），不再挪动。
import QQBridgeKit

enum StableOrder {
  /// order 为 nil 或空表示还没记过顺序，直接采用 latest 的顺序。
  /// 之后：已有的按记下的顺序、内容换成最新的；新出现的追加到末尾（按 latest 里的先后）；已不在 latest 里的去掉。
  static func merge(order: [Int64]?, latest: [DialogItem]) -> (order: [Int64], items: [DialogItem]) {
    guard let order, !order.isEmpty else { return (latest.map(\.id), latest) }
    let byId = Dictionary(latest.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    let known = Set(order)
    var items = order.compactMap { byId[$0] }
    var added = Set<Int64>()
    for item in latest where !known.contains(item.id) && added.insert(item.id).inserted {
      items.append(item)
    }
    return (items.map(\.id), items)
  }
}
