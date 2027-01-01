// 上传任务在本地库里的样子（迁移 v5-uploadTask）。和对应的 outbox 条目在同一个事务里写，不会只有一半。
import Foundation
import GRDB
import QQBridgeProto

/// 附件的种类。stored = 服务端已有的图片 / 表情，text = 同一次发送里排在附件后面的文字，这两种没有第一段。
public enum TransferKind: String, Sendable {
  case image, video, file, stored, text
  public var isMedia: Bool { self == .image || self == .video || self == .file }
}

/// 存进库里的阶段。「正在准备」「等待网络」「进度」只在内存里，不写库。
enum UploadTaskStage: String, Sendable {
  case waiting
  case uploading
  /// 已经开始调 SendMessage，不知道服务端收到没有：不能再取消，只能用同一个 ID 重交。
  case submitting
  /// 服务端收下了，之后看 outbox 条目。
  case submitted
  case failed
}

struct UploadTaskRecord: Sendable, Equatable {
  var clientRandomId: Int64
  var ordinal: Int64 = 0
  var chatId: Int64
  var batchId: String
  /// 在同一次发送的附件里排第几（从 0 开始）、一共几个；文字不算。
  var batchIndex: Int
  var batchCount: Int
  var kind: TransferKind
  var stage: UploadTaskStage
  var name: String
  var mime: String
  var size: Int64
  var sha256: String
  var width: Int
  var height: Int
  var duration: Double
  var filePath: String?
  var thumbPath: String?
  var request: Qqbridge_V1_SendMessageRequest
  var uploadURL: String?
  var offset: Int64 = 0
  var error: String?
  var createdAt: Int64
  var armedAt: Int64

  var isUnfinished: Bool { stage == .waiting || stage == .uploading || stage == .submitting }

  init(clientRandomId: Int64, chatId: Int64, batchId: String, batchIndex: Int, batchCount: Int, kind: TransferKind,
       name: String, mime: String, size: Int64, sha256: String, width: Int, height: Int, duration: Double,
       request: Qqbridge_V1_SendMessageRequest, createdAt: Int64) {
    self.clientRandomId = clientRandomId
    self.chatId = chatId
    self.batchId = batchId
    self.batchIndex = batchIndex
    self.batchCount = batchCount
    self.kind = kind
    stage = .waiting
    self.name = name
    self.mime = mime
    self.size = size
    self.sha256 = sha256
    self.width = width
    self.height = height
    self.duration = duration
    self.request = request
    self.createdAt = createdAt
    armedAt = createdAt
  }

  init(row: Row) throws {
    clientRandomId = row["clientRandomId"]
    ordinal = row["ordinal"]
    chatId = row["chatId"]
    batchId = row["batchId"]
    batchIndex = row["batchIndex"]
    batchCount = row["batchCount"]
    kind = TransferKind(rawValue: row["kind"]) ?? .file
    stage = UploadTaskStage(rawValue: row["stage"]) ?? .failed
    name = row["name"]
    mime = row["mime"]
    size = row["size"]
    sha256 = row["sha256"]
    width = row["width"]
    height = row["height"]
    duration = row["duration"]
    filePath = row["filePath"]
    thumbPath = row["thumbPath"]
    request = try Qqbridge_V1_SendMessageRequest(serializedBytes: row["request"] as Data)
    uploadURL = row["uploadURL"]
    offset = row["offset"]
    error = row["error"]
    createdAt = row["createdAt"]
    armedAt = row["armedAt"]
  }

  fileprivate func save(_ db: Database) throws {
    let columns: [(String, (any DatabaseValueConvertible)?)] = [
      ("clientRandomId", clientRandomId), ("ordinal", ordinal), ("chatId", chatId), ("batchId", batchId),
      ("batchIndex", batchIndex), ("batchCount", batchCount), ("kind", kind.rawValue), ("stage", stage.rawValue),
      ("name", name), ("mime", mime), ("size", size), ("sha256", sha256), ("width", width), ("height", height),
      ("duration", duration), ("filePath", filePath), ("thumbPath", thumbPath), ("request", try request.serializedData()),
      ("uploadURL", uploadURL), ("offset", offset), ("error", error), ("createdAt", createdAt), ("armedAt", armedAt),
    ]
    try db.execute(
      sql: "insert or replace into uploadTask (\(columns.map(\.0).joined(separator: ", "))) values (\(columns.map { _ in "?" }.joined(separator: ", ")))",
      arguments: StatementArguments(columns.map(\.1))
    )
  }

  /// 任务在发件箱里的样子（pts = 0：服务端还不知道）。
  func outboxEntry(_ state: Qqbridge_V1_OutboxState, error: String = "") -> Qqbridge_V1_OutboxEntry {
    var entry = Qqbridge_V1_OutboxEntry()
    entry.clientRandomID = clientRandomId
    entry.chatID = chatId
    entry.state = state
    entry.error = error
    entry.segments = request.segments
    entry.replyToSeq = request.replyToSeq
    entry.createdAt = createdAt
    return entry
  }
}

/// 一个任务现在的全貌：任务、发件箱条目、QQ 那边的消息到了没有。
struct UploadSnapshot: Sendable, Equatable {
  var task: UploadTaskRecord
  var entry: Qqbridge_V1_OutboxEntry?
  var messageArrived: Bool
}

extension LocalStore {
  /// 一次点发送的全部项目：排好先后，连同发件箱条目一起写。
  func insertUploads(_ records: [UploadTaskRecord]) throws -> [UploadTaskRecord] {
    try db.write { db in
      var next = (try Int64.fetchOne(db, sql: "select max(ordinal) from uploadTask") ?? 0) + 1
      return try records.map { record in
        var record = record
        record.ordinal = next
        next += 1
        try record.save(db)
        try Self.upsert(outbox: record.outboxEntry(.pending), db)
        return record
      }
    }
  }

  /// 改任务；entry 不为 nil 时同时改发件箱条目（服务端已经有更新的就不覆盖）。
  /// 任务已经被删掉（取消、会话被删）时什么都不写，返回 false。
  @discardableResult
  func updateUpload(_ record: UploadTaskRecord, entry: Qqbridge_V1_OutboxEntry? = nil) throws -> Bool {
    try db.write { db in
      guard try Bool.fetchOne(db, sql: "select exists(select 1 from uploadTask where clientRandomId = ?)", arguments: [record.clientRandomId]) == true
      else { return false }
      try record.save(db)
      if let entry { try Self.writeUnlessNewer(entry, db) }
      return true
    }
  }

  /// 只记断点：聊天列表的观察不读这一列，不会因此重算。
  func saveUploadOffset(_ id: Int64, _ offset: Int64) throws {
    try db.write { db in
      try db.execute(sql: "update uploadTask set offset = ? where clientRandomId = ?", arguments: [offset, id])
    }
  }

  private static func writeUnlessNewer(_ entry: Qqbridge_V1_OutboxEntry, _ db: Database) throws {
    if let data = try Data.fetchOne(db, sql: "select data from outbox where clientRandomId = ?", arguments: [entry.clientRandomID]),
      try Qqbridge_V1_OutboxEntry(serializedBytes: data).pts > entry.pts { return }
    try upsert(outbox: entry, db)
  }

  /// 服务端收下了：回包和任务阶段一起写。
  func finishUploadSubmit(_ record: UploadTaskRecord, entry: Qqbridge_V1_OutboxEntry) throws {
    try db.write { db in
      try db.execute(sql: "update uploadTask set stage = ? where clientRandomId = ?",
                     arguments: [UploadTaskStage.submitted.rawValue, record.clientRandomId])
      try Self.writeUnlessNewer(entry, db)
    }
  }

  /// 删掉任务；withOutbox 时气泡一起消失（取消、删除），否则只是任务收尾。
  func deleteUploads(_ ids: [Int64], withOutbox: Bool) throws {
    try db.write { db in
      for id in ids {
        try db.execute(sql: "delete from uploadTask where clientRandomId = ?", arguments: [id])
        if withOutbox { try db.execute(sql: "delete from outbox where clientRandomId = ?", arguments: [id]) }
      }
    }
  }

  func uploadSnapshots() throws -> [UploadSnapshot] { try db.read { db in try Self.uploadSnapshots(db) } }

  func observeUploads() -> AsyncValueObservation<[UploadSnapshot]> {
    ValueObservation.tracking { db in try Self.uploadSnapshots(db) }.removeDuplicates().values(in: db)
  }

  private static func uploadSnapshots(_ db: Database) throws -> [UploadSnapshot] {
    let rows = try Row.fetchAll(db, sql: """
      select t.*, o.data as outboxData from uploadTask t left join outbox o on o.clientRandomId = t.clientRandomId order by t.ordinal
      """)
    return try rows.map { row in
      let task = try UploadTaskRecord(row: row)
      let entry = try (row["outboxData"] as Data?).map { try Qqbridge_V1_OutboxEntry(serializedBytes: $0) }
      var arrived = false
      if let entry, entry.state == .sent, entry.seq > 0 {
        arrived = try Bool.fetchOne(db, sql: "select exists(select 1 from message where chatId = ? and seq = ?)",
                                    arguments: [entry.chatID, entry.seq]) ?? false
      }
      return UploadSnapshot(task: task, entry: entry, messageArrived: arrived)
    }
  }
}
