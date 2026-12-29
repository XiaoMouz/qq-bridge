import Foundation
@testable import QQBridgeKit
import QQBridgeProto
import Network
import SwiftProtobuf
import Testing
import UIKit
@testable import BetterChat

/// 只会对每个请求回同一条聊天记录的本地服务端。
private final class ForwardServer: @unchecked Sendable {
  private let listener: NWListener
  private let queue = DispatchQueue(label: "forward-server")
  init(body: Data) throws {
    listener = try NWListener(using: .tcp, on: .any)
    listener.newConnectionHandler = { [queue] c in
      c.start(queue: queue)
      Self.serve(c, body: body)
    }
  }
  private static func serve(_ c: NWConnection, body: Data) {
    c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
      guard data != nil else { return }
      let head = "HTTP/1.1 200 OK\r\nContent-Type: application/proto\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
      c.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in c.cancel() })
    }
  }
  func start() async throws -> UInt16 {
    listener.start(queue: queue)
    for _ in 0..<100 {
      if let port = listener.port?.rawValue, port != 0 { return port }
      try await Task.sleep(for: .milliseconds(20))
    }
    throw URLError(.cannotConnectToHost)
  }
  func stop() { listener.cancel() }
}

@Suite(.serialized) @MainActor
struct MacForwardWindowTests {
  private func session(port: UInt16 = 9) throws -> Session {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("forward-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return try Session(config: ServerConfig(baseURL: URL(string: "http://127.0.0.1:\(port)")!), token: "test", container: dir)
  }

  private func scenes() -> [UIWindowScene] {
    UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.filter { $0.delegate is MacForwardSceneDelegate }
  }

  private func waitFor(_ condition: () -> Bool) async {
    let deadline = ContinuousClock.now + .seconds(8)
    while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
  }

  @Test func doubleClickRequestsOneWindowAndFailureCanRetry() throws {
    var activities: [NSUserActivity] = []
    var failures: [@MainActor () -> Void] = []
    var errors = 0
    let windows = MacForwardWindows(activate: { activities.append($0); failures.append($1) }, reportFailure: { errors += 1 })
    let content = MacForwardWindows.Content(session: try session(), chatId: 1, seq: 2, title: "")
    windows.open(content)
    windows.open(content)
    #expect(activities.count == 1)
    failures[0]()
    #expect(errors == 1)
    windows.open(content)
    #expect(activities.count == 2)
    #expect(windows.take([activities[1]])?.seq == 2)
    #expect(windows.take([activities[1]]) == nil)
  }

  @Test func opensOneWindowPerRecordAndClosesOnLogout() async throws {
    var response = Qqbridge_V1_GetForwardResponse()
    for (i, line) in [("小王", "周末去爬山吗？"), ("小李", "可以，几点集合"), ("小王", "八点，地铁口见"), ("小张", "我带水和吃的")].enumerated() {
      var node = Qqbridge_V1_ForwardNode()
      node.senderID = Int64(1001 + i % 3)
      node.senderName = line.0
      node.time = 1_798_500_000 + Int64(i) * 60
      var text = Qqbridge_V1_Segment()
      text.text.text = line.1
      node.segments = [text]
      if i == 3 {
        var nested = Qqbridge_V1_Segment()
        nested.forward.title = "群聊的聊天记录"
        node.segments.append(nested)
      }
      response.nodes.append(node)
    }
    let server = try ForwardServer(body: try response.serializedData())
    defer { server.stop() }
    let session = try session(port: try await server.start())
    let windows = MacForwardWindows.shared
    windows.open(.init(session: session, chatId: 1, seq: 10, title: "群聊的聊天记录"))
    await waitFor { scenes().count == 1 }
    windows.open(.init(session: session, chatId: 1, seq: 10, title: "群聊的聊天记录"))
    windows.open(.init(session: session, chatId: 1, seq: 11, title: ""))
    await waitFor { scenes().count == 2 }
    try await Task.sleep(for: .seconds(2))
    #expect(scenes().count == 2)
    #expect(Set(scenes().map(\.title)) == ["群聊的聊天记录", "聊天记录"])

    let window = try #require((scenes().first { $0.title == "群聊的聊天记录" }?.delegate as? MacForwardSceneDelegate)?.window)
    let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("forward-window.png")
    try image.pngData()?.write(to: url)
    print("快照：\(url.path)")

    windows.closeAll()
    await waitFor { scenes().isEmpty }
    #expect(scenes().isEmpty)
  }
}
