@testable import QQBridgeKit
import QQBridgeProto
import Testing
@testable import BetterChat

/// 2026-12-23 名字匹配统一：转发选会话、群成员搜索和 @ 选人也支持拼音、首字母，有备注的会话能用原昵称找到。
struct NameSearchTests {
  private func dialog(_ id: Int64, name: String, remark: String = "", group: Bool = false) -> DialogItem {
    var d = Qqbridge_V1_Dialog()
    d.chatID = id
    d.peerID = 10_000 + id
    d.scene = group ? .group : .friend
    var p = Qqbridge_V1_Peer()
    p.name = name
    p.remark = remark
    return DialogItem(dialog: d, peer: p)
  }

  private func peer(_ id: Int64, name: String, remark: String = "", group: Bool = false) -> Qqbridge_V1_Peer {
    var p = Qqbridge_V1_Peer()
    p.kind = group ? .group : .user
    p.peerID = id
    p.name = name
    p.remark = remark
    return p
  }

  @Test func dialogMatchesPinyinInitialsAndNumber() {
    let d = dialog(1, name: "张三")
    #expect(d.matchesSearch("zhangsan"))
    #expect(d.matchesSearch("zs"))
    #expect(d.matchesSearch("张"))
    #expect(d.matchesSearch("10001"))
    #expect(!d.matchesSearch("lisi"))
  }

  @Test func remarkedDialogStillMatchesOriginalName() {
    let d = dialog(2, name: "李四", remark: "老同学")
    #expect(d.title == "老同学")
    #expect(d.matchesSearch("李四"))
    #expect(d.matchesSearch("lisi"))
    #expect(d.matchesSearch("老同学"))
  }

  @Test func pickerContactsMatchByNameAndNumberWithPinyin() {
    let friend = peer(123456, name: "王五", remark: "隔壁")
    #expect(friend.matchesSearch("wangwu"))
    #expect(friend.matchesSearch("gb"))
    #expect(friend.matchesSearch("3456"))
    let group = peer(521409608, name: "测试群", group: true)
    #expect(group.matchesSearch("ceshi"))
    #expect(group.matchesSearch("5214"))
    #expect(!group.matchesSearch(" "))
  }

  @Test func groupMemberMatchesCardNicknameRemarkWithPinyin() {
    func hit(_ q: String) -> Bool {
      NameSearch.matchesMember(card: "赵六", nickname: "小六子", qqName: "Zhao", remark: "六哥", userId: 998877, q)
    }
    #expect(hit("zhaoliu"))
    #expect(hit("zl"))
    #expect(hit("xiaoliuzi"))
    #expect(hit("liuge"))
    #expect(hit("zhao"))
    #expect(hit("8877"))
    #expect(!hit("qianqi"))
  }

  @MainActor @Test func groupMembersMatchesUsesPinyin() {
    let members = GroupMembers()
    var m = Qqbridge_V1_GroupMember()
    m.userID = 42
    m.card = "孙悟空"
    #expect(members.matches(m, "swk"))
    #expect(members.matches(m, "sunwukong"))
    #expect(members.matches(m, "42"))
    #expect(!members.matches(m, "zbj"))
  }
}
