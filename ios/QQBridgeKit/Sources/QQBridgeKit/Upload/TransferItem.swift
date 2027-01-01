// 一条正在发送的附件给界面看的状态。进度只改这一个对象的属性，观察它的只有那个气泡和会话列表那一行，
// 不写库、不让聊天列表重算。
import Foundation
import Observation

public enum TransferSegment: Sendable, Equatable {
  /// 手机 → 服务端。
  case first
  /// 服务端 → QQ。
  case second
}

/// 没发出去的原因。存库时用 code。
public enum TransferFailure: Sendable, Equatable {
  /// 用户在系统的进度界面点了停止。
  case stopped
  /// App 关掉超过 1 小时才重新打开：不自动发，等用户点「继续」。
  case expired
  /// 超过服务端的上限（1 GB）。
  case tooLarge
  case missingFile
  case unauthorized
  /// 传上去的内容和本机的对不上。
  case checksum
  /// 服务端或 QQ 给的说明。
  case rejected(String)

  var code: String {
    switch self {
    case .stopped: "stopped"
    case .expired: "expired"
    case .tooLarge: "tooLarge"
    case .missingFile: "missingFile"
    case .unauthorized: "unauthorized"
    case .checksum: "checksum"
    case .rejected(let message): "rejected:" + message
    }
  }

  init(code: String) {
    switch code {
    case "stopped": self = .stopped
    case "expired": self = .expired
    case "tooLarge": self = .tooLarge
    case "missingFile": self = .missingFile
    case "unauthorized": self = .unauthorized
    case "checksum": self = .checksum
    default: self = .rejected(code.hasPrefix("rejected:") ? String(code.dropFirst(9)) : code)
    }
  }

  /// 点「继续」也没用：只能删除。
  public var isPermanent: Bool { self == .tooLarge || self == .missingFile }

  public var message: String {
    switch self {
    case .stopped: "你停止了发送"
    case .expired: "App 关闭超过 1 小时，没有自动接着发"
    case .tooLarge: "超过 1 GB，发不了"
    case .missingFile: "原文件找不到了"
    case .unauthorized: "登录已失效，请重新登录"
    case .checksum: "传上去的内容校验不对"
    case .rejected(let message): message.isEmpty ? "发送失败" : message
    }
  }
}

public enum TransferStage: Sendable, Equatable {
  /// 算校验、拷文件。
  case preparing
  /// 等前面的传完。
  case waiting
  case uploading(Double)
  /// 网络断了，恢复后自动接着传。
  case paused(Double)
  /// 交给服务端了，还没开始往 QQ 传（QQ 不在线，或同会话前面还有）。
  case queued
  /// 服务端正在往 QQ 传；nil = 没有收到进度。
  case relaying(Double?)
  /// 全部传给 QQ 了，等 QQ 确认。
  case confirming
  case failed(segment: TransferSegment, reason: TransferFailure, progress: Double)
  /// 已发出，等 QQ 那边的消息同步过来换掉这个气泡。
  case sent

  /// 还靠手机在传（画面压暗）。
  public var isFirstSegment: Bool {
    switch self {
    case .preparing, .waiting, .uploading, .paused, .failed(.first, _, _): true
    default: false
    }
  }
  public var isFailed: Bool { if case .failed = self { true } else { false } }
  /// 走到哪一步了：0 第一段、1 第二段、2 发出、3 / 4 两段各自的失败。
  fileprivate var milestone: Int {
    switch self {
    case .preparing, .waiting, .uploading, .paused: 0
    case .queued, .relaying, .confirming: 1
    case .sent: 2
    case .failed(.first, _, _): 3
    case .failed(.second, _, _): 4
    }
  }
  /// 第一段还在进行（失败的不算）。
  public var isSendingFromPhone: Bool { isFirstSegment && !isFailed }
}

@MainActor
@Observable
public final class TransferItem: Identifiable {
  /// 就是 clientRandomId。
  public nonisolated let id: Int64
  public nonisolated let chatId: Int64
  public nonisolated let kind: TransferKind
  public nonisolated let name: String
  public nonisolated let size: Int64
  public nonisolated let width: Int
  public nonisolated let height: Int
  public nonisolated let duration: Double
  /// 同一次发送的附件里第几个（从 0 开始）、一共几个。
  public nonisolated let batchIndex: Int
  public nonisolated let batchCount: Int
  /// 本机的原文件、视频首帧。图片直接显示原文件。
  public nonisolated let fileURL: URL?
  public nonisolated let thumbURL: URL?

  public internal(set) var stage: TransferStage {
    didSet {
      guard kind.isMedia, oldValue.milestone != stage.milestone, stage.milestone != 0 else { return }
      onMilestone?(self)
    }
  }
  @ObservationIgnored var onMilestone: ((TransferItem) -> Void)?
  /// 第一段已传的字节。
  public internal(set) var sentBytes: Int64
  /// 第二段已传给 QQ 的字节；nil = 没有收到过进度。只进不退，服务端从头重试时归零。
  public internal(set) var relayedBytes: Int64?
  /// 开始往 QQ 传、或上次有新进度的时间（「QQ 还在处理」据此判断）。
  public internal(set) var relayChangedAt: Date?
  /// 点发送后 0.5 秒内就传完的不显示第一段，免得闪一下。
  public internal(set) var showsFirstSegment: Bool

  init(_ task: UploadTaskRecord, directory: URL, stage: TransferStage, revealed: Bool) {
    id = task.clientRandomId
    chatId = task.chatId
    kind = task.kind
    name = task.name
    size = task.size
    width = task.width
    height = task.height
    duration = task.duration
    batchIndex = task.batchIndex
    batchCount = task.batchCount
    fileURL = task.filePath.map { directory.appendingPathComponent($0) }
    thumbURL = task.thumbPath.map { directory.appendingPathComponent($0) }
    self.stage = stage
    sentBytes = task.offset
    showsFirstSegment = revealed
  }

  var fraction: Double { size > 0 ? min(1, max(0, Double(sentBytes) / Double(size))) : 0 }

  #if DEBUG
  /// 界面测试和预览用假数据直接拼一个。
  public static func preview(id: Int64, chatId: Int64, kind: TransferKind, name: String = "", size: Int64, width: Int = 0, height: Int = 0,
                             duration: Double = 0, batchIndex: Int = 0, batchCount: Int = 1, fileURL: URL? = nil, thumbURL: URL? = nil,
                             stage: TransferStage, sentBytes: Int64 = 0, relayedBytes: Int64? = nil, relayChangedAt: Date? = nil) -> TransferItem {
    TransferItem(id: id, chatId: chatId, kind: kind, name: name, size: size, width: width, height: height, duration: duration,
                 batchIndex: batchIndex, batchCount: batchCount, fileURL: fileURL, thumbURL: thumbURL, stage: stage,
                 sentBytes: sentBytes, relayedBytes: relayedBytes, relayChangedAt: relayChangedAt)
  }

  private init(id: Int64, chatId: Int64, kind: TransferKind, name: String, size: Int64, width: Int, height: Int, duration: Double,
               batchIndex: Int, batchCount: Int, fileURL: URL?, thumbURL: URL?, stage: TransferStage, sentBytes: Int64,
               relayedBytes: Int64?, relayChangedAt: Date?) {
    self.id = id
    self.chatId = chatId
    self.kind = kind
    self.name = name
    self.size = size
    self.width = width
    self.height = height
    self.duration = duration
    self.batchIndex = batchIndex
    self.batchCount = batchCount
    self.fileURL = fileURL
    self.thumbURL = thumbURL
    self.stage = stage
    self.sentBytes = sentBytes
    self.relayedBytes = relayedBytes
    self.relayChangedAt = relayChangedAt
    showsFirstSegment = true
  }
  #endif
}

/// 会话列表那一行显示什么。
public enum ChatTransferSummary {
  case one(TransferItem)
  /// 多个同时在传：一共 count 个，正在传第 index 个（从 1 开始）。
  case many(count: Int, index: Int, current: TransferItem)
}
