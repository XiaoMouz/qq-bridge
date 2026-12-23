// 最近搜索：关键词和用户选的筛选（发送者、会话只搜 / 排除、时间、类型、排序）一起记，点一条时一起还原；
// 同一关键词 + 同一组筛选算同一条（2026-12-23 用户确认）。入口给的预设（会话内查找的会话）不存，按入口分开记。
// 存 UserDefaults（GRDB 的 kv 表 value 是整数列，存不了 JSON）；带上 QQ 号，换号后读到的旧记录丢掉。
import Foundation
import Observation
import SwiftUI

enum SearchHistoryKey: Hashable, Sendable {
  case global, forward
  case chat(Int64)

  var storageKey: String {
    switch self {
    case .global: "global"
    case .forward: "forward"
    case .chat(let id): "chat:\(id)"
    }
  }

  var limit: Int {
    switch self {
    case .global: 20
    case .forward, .chat: 10
    }
  }
}

struct SearchHistoryEntry: Codable, Equatable, Identifiable, Sendable {
  var query: String
  var filter: MessageSearchFilter
  var usedAt: Date

  var id: String { "\(query)|\(filter.historySignature)" }

  /// 去重用：关键词不分大小写、去首尾空白，加上整组筛选。
  func sameSearch(as other: SearchHistoryEntry) -> Bool {
    query.lowercased() == other.query.lowercased() && filter == other.filter
  }

  /// 行里第二行：筛选的简短说明（「发送者：张三 · 图片 · 近 7 天」）；没有筛选时为 nil。
  func summary(now: Date = Date()) -> String? {
    var parts: [String] = []
    if let first = filter.people.first {
      let names = filter.people.count == 1 ? first.name : "\(first.name) 等 \(filter.people.count) 人"
      parts.append(filter.peopleMode == .exclude ? "排除发送者：\(names)" : "发送者：\(names)")
    }
    if let first = filter.chats.first {
      let names = filter.chats.count == 1 ? first.name : "\(first.name) 等 \(filter.chats.count) 个"
      parts.append(filter.chatsMode == .exclude ? "排除会话：\(names)" : "会话：\(names)")
    }
    if let kinds = filter.kindsLabel { parts.append(kinds) }
    if let date = Self.dateSummary(since: filter.since, until: filter.until, now: now) ?? filter.dateLabel { parts.append(date) }
    if filter.oldestFirst { parts.append("最早在前") }
    return parts.isEmpty ? nil : parts.joined(separator: " · ")
  }

  /// 截止到今天、从 N 天前开始的范围写成「近 N 天」（时间筛选默认就是近 7 天）。
  static func dateSummary(since: Date?, until: Date?, now: Date) -> String? {
    let calendar = Calendar.current
    guard let since, let until, calendar.isDate(until, inSameDayAs: now) else { return nil }
    let days = (calendar.dateComponents([.day], from: calendar.startOfDay(for: since), to: calendar.startOfDay(for: now)).day ?? -1) + 1
    return days >= 2 ? "近 \(days) 天" : nil
  }
}

extension MessageSearchFilter {
  /// 记录的 id 用：固定顺序拼出来（Set 编码成 JSON 时顺序不固定，不能直接用）。
  var historySignature: String {
    let kinds = SearchKind.allCases.filter { self.kinds.contains($0) }.map(\.rawValue).joined(separator: ",")
    let people = self.people.map { String($0.id) }.joined(separator: ",")
    let chats = self.chats.map { String($0.id) }.joined(separator: ",")
    let since = self.since.map { String(Int64($0.timeIntervalSince1970)) } ?? ""
    let until = self.until.map { String(Int64($0.timeIntervalSince1970)) } ?? ""
    return [peopleMode.rawValue, people, chatsMode.rawValue, chats, since, until, kinds, oldestFirst ? "1" : "0"].joined(separator: ";")
  }
}

@MainActor @Observable
final class SearchHistory {
  /// App 内只有一份：选会话、筛选等页面在 Mac 上由窗口级呈现（MacFormPresenter），不靠环境传进去。
  static let shared = SearchHistory()

  /// 最多保留多少个会话的「查找聊天记录」记录（按最近使用淘汰）。
  static let chatListLimit = 30

  private struct Stored: Codable {
    var owner: Int64?
    var lists: [String: [SearchHistoryEntry]] = [:]
  }

  private var stored: Stored
  @ObservationIgnored private let defaults: UserDefaults
  @ObservationIgnored private let storageKey: String

  init(defaults: UserDefaults = .standard, storageKey: String = "searchHistory.v1") {
    self.defaults = defaults
    self.storageKey = storageKey
    if let data = defaults.data(forKey: storageKey), let value = try? JSONDecoder().decode(Stored.self, from: data) {
      stored = value
    } else {
      stored = Stored()
    }
  }

  var isEmpty: Bool { stored.lists.values.allSatisfy(\.isEmpty) }

  /// 当前 QQ 号：和记录里的不一样（换了号）就清空。nil 表示还不知道，不动。
  func setOwner(_ uin: Int64?) {
    guard let uin, uin != 0, stored.owner != uin else { return }
    if stored.owner != nil { stored.lists = [:] }
    stored.owner = uin
    save()
  }

  func entries(_ key: SearchHistoryKey) -> [SearchHistoryEntry] { stored.lists[key.storageKey] ?? [] }

  /// 记一次搜索：空关键词不记；相同的移到最前。会话内查找的「会话」筛选是入口预设，不存。
  func record(_ key: SearchHistoryKey, query: String, filter: MessageSearchFilter = MessageSearchFilter(), now: Date = Date()) {
    let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !q.isEmpty else { return }
    var f = filter
    if case .chat = key { f.chats = []; f.chatsMode = .only }
    if key == .forward { f = MessageSearchFilter() }
    let entry = SearchHistoryEntry(query: q, filter: f, usedAt: now)
    var list = entries(key).filter { !$0.sameSearch(as: entry) }
    list.insert(entry, at: 0)
    stored.lists[key.storageKey] = Array(list.prefix(key.limit))
    if case .chat = key { trimChats() }
    save()
  }

  func remove(_ key: SearchHistoryKey, _ entry: SearchHistoryEntry) {
    var list = entries(key)
    list.removeAll { $0.sameSearch(as: entry) }
    stored.lists[key.storageKey] = list.isEmpty ? nil : list
    save()
  }

  func clear(_ key: SearchHistoryKey) {
    stored.lists[key.storageKey] = nil
    save()
  }

  /// 设置里「清除搜索记录」、退出登录并清缓存时。
  func clearAll() {
    stored.lists = [:]
    save()
  }

  private func trimChats() {
    let chats = stored.lists.filter { $0.key.hasPrefix("chat:") }
    guard chats.count > Self.chatListLimit else { return }
    let byRecent = chats.sorted { ($0.value.first?.usedAt ?? .distantPast) > ($1.value.first?.usedAt ?? .distantPast) }
    for (key, _) in byRecent.dropFirst(Self.chatListLimit) { stored.lists[key] = nil }
  }

  private func save() {
    guard let data = try? JSONEncoder().encode(stored) else { return }
    defaults.set(data, forKey: storageKey)
  }
}

/// 「最近搜索」一节：iOS 全局搜索、会话内查找、转发选会话和 Mac 各处空状态共用。
/// iOS 左滑删除，Mac 行尾 × 和右键菜单删除；组头「清除」清掉这个入口的全部记录。
struct RecentSearchesSection: View {
  let history: SearchHistory
  let key: SearchHistoryKey
  var limit = 10
  let pick: (SearchHistoryEntry) -> Void

  var body: some View {
    let list = Array(history.entries(key).prefix(limit))
    if !list.isEmpty {
      Section {
        ForEach(list) { entry in row(entry) }
      } header: {
        HStack {
          Text("最近搜索")
          Spacer()
          Button("清除") { history.clear(key) }
            .font(.footnote)
            .buttonStyle(.borderless)
        }
      }
    }
  }

  private func row(_ entry: SearchHistoryEntry) -> some View {
    HStack(spacing: 10) {
      Button { pick(entry) } label: {
        HStack(spacing: 10) {
          Image(systemName: "clock.arrow.circlepath").foregroundStyle(.secondary)
          VStack(alignment: .leading, spacing: 2) {
            Text(entry.query).lineLimit(1).foregroundStyle(.primary)
            if let summary = entry.summary() {
              Text(summary).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
          }
          Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      #if targetEnvironment(macCatalyst)
      Button("删除这条记录", systemImage: "xmark") { history.remove(key, entry) }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
        .help("删除这条记录")
      #endif
    }
    .contextMenu { Button("删除", systemImage: "trash", role: .destructive) { history.remove(key, entry) } }
    #if !targetEnvironment(macCatalyst)
    .swipeActions { Button("删除", role: .destructive) { history.remove(key, entry) } }
    #endif
  }
}
