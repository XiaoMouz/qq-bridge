// 一次 PATCH 的收发。iOS 上用后台 URLSession：App 被停住、甚至被系统回收后，系统仍把已经交给它的这一片传完，
// 传完再唤醒 App。后台 session 只接受「从文件上传」，所以每一片先切成文件。
import Foundation
import Synchronization

public enum UploadOutcome: Sendable, Equatable {
  case response(status: Int, offset: Int64?)
  /// 没有拿到响应：断网、超时、被取消。
  case interrupted
}

public struct RunningUpload: Sendable {
  let key: String
  let task: URLSessionUploadTask
}

public final class UploadTransport: NSObject, URLSessionDataDelegate, Sendable {
  private struct State {
    var waiters: [Int: CheckedContinuation<UploadOutcome, Never>] = [:]
    /// 结果先到、还没人等（重启后接手上次的任务）。
    var finished: [Int: UploadOutcome] = [:]
    var lastReport: [Int: ContinuousClock.Instant] = [:]
    var invalidated: [CheckedContinuation<Void, Never>] = []
    var isInvalid = false
    var onProgress: (@Sendable (String, Int64) -> Void)?
    var onEventsFinished: (@Sendable () -> Void)?
  }
  private let state = Mutex(State())
  nonisolated(unsafe) private var session: URLSession!  // 只在 init 里写一次

  public init(configuration: URLSessionConfiguration) {
    super.init()
    session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
  }

  /// 系统后台上传。identifier 在一个进程里只能有一个 session：退出登录时要先 invalidate 再建新的。
  public static func background(identifier: String) -> UploadTransport {
    let configuration = URLSessionConfiguration.background(withIdentifier: identifier)
    configuration.isDiscretionary = false
    configuration.sessionSendsLaunchEvents = true
    configuration.timeoutIntervalForRequest = 60
    // 一片最多让系统试一天，和服务端断点保留的时间一致。
    configuration.timeoutIntervalForResource = 24 * 3600
    configuration.urlCache = nil
    return UploadTransport(configuration: configuration)
  }

  func setHandlers(progress: @escaping @Sendable (String, Int64) -> Void, eventsFinished: @escaping @Sendable () -> Void) {
    state.withLock {
      $0.onProgress = progress
      $0.onEventsFinished = eventsFinished
    }
  }

  /// key 记在 taskDescription 里，App 重新启动后靠它认出是哪条的哪一片。
  func upload(_ request: URLRequest, file: URL, key: String) async -> UploadOutcome {
    guard !state.withLock({ $0.isInvalid }) else { return .interrupted }
    let task = session.uploadTask(with: request, fromFile: file)
    task.taskDescription = key
    task.resume()
    return await outcome(of: task)
  }

  func outcome(of task: URLSessionUploadTask) async -> UploadOutcome {
    await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        let ready = state.withLock { s -> UploadOutcome? in
          if let done = s.finished.removeValue(forKey: task.taskIdentifier) { return done }
          s.waiters[task.taskIdentifier] = continuation
          return nil
        }
        if let ready { continuation.resume(returning: ready) }
      }
    } onCancel: {
      task.cancel()
    }
  }

  func running() async -> [RunningUpload] {
    guard !state.withLock({ $0.isInvalid }) else { return [] }
    return await session.allTasks.compactMap { task in
      guard let task = task as? URLSessionUploadTask, task.state == .running || task.state == .suspended,
        let key = task.taskDescription else { return nil }
      return RunningUpload(key: key, task: task)
    }
  }

  func cancel(key: String) async {
    for upload in await running() where upload.key == key { upload.task.cancel() }
  }

  /// 取消全部并等系统放手，之后才能用同一个 identifier 再建。
  func invalidate() async {
    await withCheckedContinuation { continuation in
      let already = state.withLock { s -> Bool in
        if s.isInvalid { return true }
        s.isInvalid = true
        s.invalidated.append(continuation)
        return false
      }
      if already { continuation.resume() } else { session.invalidateAndCancel() }
    }
  }

  // MARK: 系统回调

  public func urlSession(_: URLSession, task: URLSessionTask, didSendBodyData _: Int64, totalBytesSent: Int64, totalBytesExpectedToSend _: Int64) {
    guard let key = task.taskDescription else { return }
    // 一秒可能来几百次：界面 0.2 秒才更新一次，这里先挡掉大部分。
    let now = ContinuousClock.now
    let report = state.withLock { s -> (@Sendable (String, Int64) -> Void)? in
      if let last = s.lastReport[task.taskIdentifier], now - last < .milliseconds(100) { return nil }
      s.lastReport[task.taskIdentifier] = now
      return s.onProgress
    }
    report?(key, totalBytesSent)
  }

  public func urlSession(_: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
    let outcome: UploadOutcome
    if error == nil, let http = task.response as? HTTPURLResponse {
      outcome = .response(status: http.statusCode, offset: http.value(forHTTPHeaderField: "upload-offset").flatMap { Int64($0) })
    } else {
      outcome = .interrupted
    }
    let waiter = state.withLock { s -> CheckedContinuation<UploadOutcome, Never>? in
      s.lastReport[task.taskIdentifier] = nil
      if let waiter = s.waiters.removeValue(forKey: task.taskIdentifier) { return waiter }
      s.finished[task.taskIdentifier] = outcome
      return nil
    }
    waiter?.resume(returning: outcome)
  }

  public func urlSessionDidFinishEvents(forBackgroundURLSession _: URLSession) {
    state.withLock { $0.onEventsFinished }?()
  }

  public func urlSession(_: URLSession, didBecomeInvalidWithError _: (any Error)?) {
    let (waiters, invalidated) = state.withLock { s in
      let out = (Array(s.waiters.values), s.invalidated)
      s.waiters = [:]
      s.invalidated = []
      s.isInvalid = true
      return out
    }
    for waiter in waiters { waiter.resume(returning: .interrupted) }
    for continuation in invalidated { continuation.resume() }
  }
}
