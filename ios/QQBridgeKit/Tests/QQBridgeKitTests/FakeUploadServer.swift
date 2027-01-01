// 进程内的服务端替身：真的开一个本机 HTTP 端口，实现 PrepareUpload、tus 的 HEAD / PATCH 和 SendMessage，
// 行为照 packages/server/src/media/upload.ts、outbox/service.ts。可以让某一次请求断线、回错误码或卡住。
import CryptoKit
import Foundation
import Network
import QQBridgeProto
import Synchronization

@testable import QQBridgeKit

final class FakeUploadServer: Sendable {
  enum PatchFault: Sendable {
    /// 收下这么多字节后断线。
    case cut(after: Int)
    /// 全部收下，但不回包。
    case dropReply
    case status(Int)
    /// 收下这么多字节后卡住，直到 release()。
    case hold(after: Int)
  }
  struct Patch: Sendable, Equatable { var offset: Int; var length: Int }

  private struct Upload { var id: String; var sha: String; var size: Int; var data = Data() }
  private struct State {
    var uploads: [String: Upload] = [:]
    var stored: Set<String> = []
    var contents: [String: Data] = [:]
    var patchFaults: [PatchFault] = []
    var prepareError: (status: Int, code: String, message: String)?
    var sendErrors: [(status: Int, code: String, message: String)] = []
    var dropSendReplies = 0
    var released = false
    var patches: [Patch] = []
    var prepares = 0
    var heads = 0
    var sendCalls: [Qqbridge_V1_SendMessageRequest] = []
    var accepted: [Qqbridge_V1_SendMessageRequest] = []
    var entries: [Int64: Qqbridge_V1_OutboxEntry] = [:]
    var nextPts: Int64 = 100
    var active = 0
    var maxActive = 0
  }
  private let state = Mutex(State())
  private let listener: NWListener
  let baseURL: URL

  init() async throws {
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    let listener = try NWListener(using: parameters)
    self.listener = listener
    let handler = HandlerBox()
    listener.newConnectionHandler = { handler.call($0) }
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
      let once = Mutex(false)
      listener.stateUpdateHandler = { update in
        let result: Result<Void, any Error>? = switch update {
        case .ready: .success(())
        case .failed(let error): .failure(error)
        default: nil
        }
        guard let result, !once.withLock({ done in defer { done = true }; return done }) else { return }
        continuation.resume(with: result)
      }
      listener.start(queue: .global())
    }
    baseURL = URL(string: "http://127.0.0.1:\(listener.port!.rawValue)")!
    handler.set { [weak self] connection in
      connection.start(queue: .global())
      Task { await self?.serve(connection) }
    }
  }

  deinit { listener.cancel() }

  // MARK: 测试里用的

  func fail(patches: PatchFault...) { state.withLock { $0.patchFaults += patches } }
  func failPrepare(status: Int, code: String, message: String) { state.withLock { $0.prepareError = (status, code, message) } }
  func failSend(status: Int, code: String, message: String, times: Int = 1) {
    state.withLock { $0.sendErrors += Array(repeating: (status, code, message), count: times) }
  }
  func dropSendReplies(_ count: Int) { state.withLock { $0.dropSendReplies = count } }
  func release() { state.withLock { $0.released = true } }
  /// 服务端已经有这份内容。
  func alreadyHas(_ data: Data) { state.withLock { _ = $0.stored.insert(Self.sha(data)) } }
  /// 没传完的全部清掉（服务端过一天会清）。
  func forgetUploads() { state.withLock { $0.uploads = [:] } }

  var patches: [Patch] { state.withLock { $0.patches } }
  var prepares: Int { state.withLock { $0.prepares } }
  var heads: Int { state.withLock { $0.heads } }
  var sendCalls: [Qqbridge_V1_SendMessageRequest] { state.withLock { $0.sendCalls } }
  /// 真正收下的消息（同一个 clientRandomId 只算一次），按收下的先后。
  var accepted: [Qqbridge_V1_SendMessageRequest] { state.withLock { $0.accepted } }
  var maxActivePatches: Int { state.withLock { $0.maxActive } }
  func received(_ data: Data) -> Bool { state.withLock { $0.contents[Self.sha(data)] == data } }
  func storedBytes(_ data: Data) -> Int { state.withLock { $0.uploads[Self.sha(data)]?.data.count ?? 0 } }

  static func sha(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

  // MARK: HTTP

  private func serve(_ connection: NWConnection) async {
    defer { connection.cancel() }
    var buffer = Data()
    while true {
      var head: Range<Data.Index>?
      while head == nil {
        head = buffer.range(of: Data("\r\n\r\n".utf8))
        if head == nil {
          guard let more = await connection.read() else { return }
          buffer.append(more)
        }
      }
      let lines = String(decoding: buffer[..<head!.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
      buffer = Data(buffer[head!.upperBound...])
      let parts = lines[0].split(separator: " ")
      var headers: [String: String] = [:]
      for line in lines.dropFirst() {
        guard let colon = line.firstIndex(of: ":") else { continue }
        headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
      }
      let (method, path) = (String(parts[0]), String(parts[1]))
      let length = Int(headers["content-length"] ?? "0") ?? 0

      if method == "PATCH" {
        guard await patch(connection, path: path, headers: headers, length: length, buffer: &buffer) else { return }
        continue
      }
      while buffer.count < length {
        guard let more = await connection.read() else { return }
        buffer.append(more)
      }
      let body = Data(buffer.prefix(length))
      buffer = Data(buffer.dropFirst(length))
      if method == "HEAD" {
        let sha = (path as NSString).lastPathComponent
        let offset = state.withLock { s -> Int? in s.heads += 1; return s.uploads[sha]?.data.count }
        if let offset { await connection.reply(200, ["upload-offset": "\(offset)"]) } else { await connection.reply(404) }
      } else if path.hasSuffix("/PrepareUpload") {
        await prepare(connection, body)
      } else if path.hasSuffix("/SendMessage") {
        guard await send(connection, body) else { return }
      } else {
        await connection.reply(404)
      }
    }
  }

  private func prepare(_ connection: NWConnection, _ body: Data) async {
    let request = try! Qqbridge_V1_PrepareUploadRequest(serializedBytes: body)
    let (error, response) = state.withLock { s -> ((Int, String, String)?, Qqbridge_V1_PrepareUploadResponse) in
      s.prepares += 1
      var response = Qqbridge_V1_PrepareUploadResponse()
      if s.stored.contains(request.sha256) {
        response.exists = true
      } else {
        let upload = s.uploads[request.sha256] ?? Upload(id: request.sha256, sha: request.sha256, size: Int(request.size))
        s.uploads[request.sha256] = upload
        response.uploadURL = "/upload/\(upload.id)"
        response.offset = UInt64(upload.data.count)
      }
      return (s.prepareError, response)
    }
    if let error { await connection.replyError(error) } else { await connection.replyProto(try! response.serializedData()) }
  }

  /// 返回 false = 断线。
  private func patch(_ connection: NWConnection, path: String, headers: [String: String], length: Int, buffer: inout Data) async -> Bool {
    let sha = (path as NSString).lastPathComponent
    let start = Int(headers["upload-offset"] ?? "") ?? -1
    let (fault, existing) = state.withLock { s -> (PatchFault?, Int?) in
      s.patches.append(Patch(offset: start, length: length))
      s.active += 1
      s.maxActive = max(s.maxActive, s.active)
      return (s.patchFaults.isEmpty ? nil : s.patchFaults.removeFirst(), s.uploads[sha]?.data.count)
    }
    defer { state.withLock { $0.active -= 1 } }

    var status: Int? = if existing == nil { 404 } else if existing != start { 409 } else { nil }
    if case .status(let code) = fault { status = code }
    if code(status, is: 460) { state.withLock { $0.uploads[sha]?.data = Data() } }
    var limit = length
    if case .cut(let after) = fault { limit = after }
    if case .hold(let after) = fault { limit = after }

    var taken = 0
    func take(_ data: Data) {
      guard status == nil else { return }
      let part = data.prefix(max(0, limit - taken))
      taken += part.count
      state.withLock { $0.uploads[sha]?.data.append(part) }
    }
    var left = length
    var late = Data()
    while left > 0 {
      if buffer.isEmpty {
        guard let more = await connection.read() else { return false }
        buffer = more
      }
      let part = Data(buffer.prefix(left))
      buffer = Data(buffer.dropFirst(left))
      left -= part.count
      if taken + part.count > limit { late.append(part.dropFirst(limit - taken)) }
      take(part)
      if case .cut(let after) = fault, taken >= after { return false }
    }
    if case .hold = fault {
      while !state.withLock({ $0.released }) {
        if connection.state == .cancelled { return false }
        try? await Task.sleep(for: .milliseconds(10))
      }
      guard connection.isAlive else { return false }
      state.withLock { $0.uploads[sha]?.data.append(late) }
    }
    if let status { await connection.reply(status); return true }
    let offset = state.withLock { s -> Int in
      guard let upload = s.uploads[sha] else { return 0 }
      if upload.data.count >= upload.size {
        s.contents[sha] = upload.data
        s.stored.insert(sha)
        s.uploads[sha] = nil
      }
      return upload.data.count
    }
    if case .dropReply = fault { return false }
    await connection.reply(204, ["upload-offset": "\(offset)"])
    return true
  }

  private func code(_ status: Int?, is value: Int) -> Bool { status == value }

  private func send(_ connection: NWConnection, _ body: Data) async -> Bool {
    let request = try! Qqbridge_V1_SendMessageRequest(serializedBytes: body)
    let (error, drop, response) = state.withLock { s -> ((Int, String, String)?, Bool, Qqbridge_V1_SendMessageResponse) in
      s.sendCalls.append(request)
      if !s.sendErrors.isEmpty { return (s.sendErrors.removeFirst(), false, .init()) }
      let entry: Qqbridge_V1_OutboxEntry
      if let old = s.entries[request.clientRandomID] { entry = old } else {
        s.nextPts += 1
        var new = Qqbridge_V1_OutboxEntry()
        new.clientRandomID = request.clientRandomID
        new.chatID = request.chatID
        new.segments = request.segments
        new.replyToSeq = request.replyToSeq
        new.state = .pending
        new.pts = s.nextPts
        new.createdAt = Int64(Date().timeIntervalSince1970)
        s.entries[request.clientRandomID] = new
        s.accepted.append(request)
        entry = new
      }
      var response = Qqbridge_V1_SendMessageResponse()
      response.entry = entry
      if s.dropSendReplies > 0 { s.dropSendReplies -= 1; return (nil, true, response) }
      return (nil, false, response)
    }
    if let error { await connection.replyError(error); return true }
    if drop { return false }
    await connection.replyProto(try! response.serializedData())
    return true
  }
}

private final class HandlerBox: Sendable {
  private let state = Mutex<(handler: (@Sendable (NWConnection) -> Void)?, early: [NWConnection])>((nil, []))
  func call(_ connection: NWConnection) {
    let handler = state.withLock { s in
      if s.handler == nil { s.early.append(connection) }
      return s.handler
    }
    handler?(connection)
  }
  func set(_ handler: @escaping @Sendable (NWConnection) -> Void) {
    let early = state.withLock { s in
      s.handler = handler
      defer { s.early = [] }
      return s.early
    }
    early.forEach(handler)
  }
}

extension NWConnection {
  fileprivate var isAlive: Bool { if case .ready = state { true } else { false } }

  fileprivate func read() async -> Data? {
    await withCheckedContinuation { continuation in
      receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, _, error in
        continuation.resume(returning: error == nil && data?.isEmpty == false ? data : nil)
      }
    }
  }

  fileprivate func reply(_ status: Int, _ headers: [String: String] = [:], body: Data = Data()) async {
    var text = "HTTP/1.1 \(status) X\r\n"
    for (name, value) in headers { text += "\(name): \(value)\r\n" }
    if status != 204 { text += "content-length: \(body.count)\r\n" }
    let data = Data((text + "\r\n").utf8) + body
    await withCheckedContinuation { continuation in send(content: data, completion: .contentProcessed { _ in continuation.resume() }) }
  }

  fileprivate func replyProto(_ body: Data) async { await reply(200, ["content-type": "application/proto"], body: body) }

  fileprivate func replyError(_ error: (Int, String, String)) async {
    await reply(error.0, ["content-type": "application/json"], body: Data("{\"code\":\"\(error.1)\",\"message\":\"\(error.2)\"}".utf8))
  }
}
