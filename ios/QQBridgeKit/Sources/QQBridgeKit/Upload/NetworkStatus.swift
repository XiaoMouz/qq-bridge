import Foundation
import Network

/// 有没有网。测试里换成手动开关的。
@MainActor
public protocol NetworkStatus: AnyObject {
  var isOnline: Bool { get }
  func start(_ onChange: @escaping @MainActor (Bool) -> Void)
  func stop()
}

@MainActor
public final class PathNetworkStatus: NetworkStatus {
  public private(set) var isOnline = true
  private let monitor = NWPathMonitor()
  public init() {}

  public func start(_ onChange: @escaping @MainActor (Bool) -> Void) {
    monitor.pathUpdateHandler = { [weak self] path in
      let online = path.status != .unsatisfied
      Task { @MainActor in
        guard let self, self.isOnline != online else { return }
        self.isOnline = online
        onChange(online)
      }
    }
    monitor.start(queue: DispatchQueue(label: "qqbridge.upload.path"))
  }

  public func stop() { monitor.cancel() }
}
