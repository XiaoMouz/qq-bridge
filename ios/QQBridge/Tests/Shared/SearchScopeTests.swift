@testable import QQBridgeKit
import QQBridgeProto
import Testing
@testable import BetterChat

/// 2026-12-23 搜索统一：各入口的预设和可选筛选。
struct SearchScopeTests {
  @Test func forwardDoesNotSearchMessagesOrMembers() {
    let scope = SearchScope.forward
    #expect(!scope.searchesMessages)
    #expect(scope.sections == [.chats, .contacts])
    #expect(scope.exposed.isEmpty)
  }

  @Test func chatScopeHidesChatFilterAndSearchesOnSubmit() {
    let scope = SearchScope.chat(153)
    #expect(!scope.exposed.contains(.chats))
    #expect(scope.exposed == [.sender, .date, .kind, .order])
    #expect(scope.messageTrigger == .onSubmit && scope.messageTrigger.debounce == nil)
    #expect(scope.filterScope == .chat(153))
  }

  @Test func globalAutoSearchesAfterPause() {
    let scope = SearchScope.global
    #expect(scope.messageTrigger.debounce == .milliseconds(400))
    #expect(scope.exposed == Set(SearchFilterField.allCases))
    #expect(scope.filterScope == .global)
  }

  @Test func presetOverridesUserFilter() {
    var filter = MessageSearchFilter()
    filter.chats = [SearchChat(id: 7, name: "别的")]
    filter.people = [SearchPerson(id: 9, name: "张三")]
    let req = SearchScope.chat(153).request(query: "词", filter: filter)
    #expect(req.chatID == 153 && req.chatIds.isEmpty && req.excludeChatIds.isEmpty)
    #expect(req.senderIds == [9] && req.query == "词" && req.limit == 100)
    let global = SearchScope.global.request(query: "词", filter: filter)
    #expect(global.chatID == 0 && global.chatIds == [7])
  }

  private func dialog(_ peer: Int64, group: Bool) -> DialogItem {
    var d = Qqbridge_V1_Dialog(); d.chatID = peer; d.peerID = peer; d.scene = group ? .group : .friend
    var p = Qqbridge_V1_Peer(); p.name = "会话\(peer)"
    return DialogItem(dialog: d, peer: p)
  }
  private func peer(_ id: Int64, group: Bool, name: String) -> Qqbridge_V1_Peer {
    var p = Qqbridge_V1_Peer(); p.peerID = id; p.kind = group ? .group : .user; p.name = name; return p
  }
  private func hit(_ id: Int64) -> Qqbridge_V1_PersonHit {
    var h = Qqbridge_V1_PersonHit(); h.userID = id; h.name = "人\(id)"; return h
  }

  @Test func mergeRemovesPeopleAlreadyShown() {
    let dialogs = [dialog(1, group: false), dialog(2, group: true)]
    let contacts = SearchMerge.contacts(dialogs: dialogs,
                                        contacts: [peer(1, group: false, name: "阿"), peer(2, group: true, name: "阿"), peer(3, group: false, name: "阿"), peer(1, group: true, name: "阿")],
                                        query: "阿")
    // 好友 1 和群 2 已经是会话；群 1 和好友 1 号码相同但不是同一个对象，保留。
    #expect(contacts.map(\.searchKey) == ["1:3", "2:1"])
    let people = SearchMerge.people(dialogs: dialogs, contacts: contacts, hits: [hit(1), hit(3), hit(4), hit(4), hit(2)])
    #expect(people.map(\.userID) == [4, 2])
  }
}
