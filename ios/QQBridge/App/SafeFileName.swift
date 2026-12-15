// 文件名来自 QQ（发文件的人可以随便起），不能直接拼成本机路径：
// 带「/」会指到不存在的目录，「..」会跑出目标目录（先删后拷时可能删掉 App 自己的数据），重名会互相覆盖。
// iOS 打开文件和 Mac 下载文件共用。
import Foundation

enum SafeFileName {
  /// 去掉路径分隔符和控制字符，只留一个文件名；清理后为空、「.」或「..」时用 fallback。
  static func clean(_ name: String, fallback: String) -> String {
    let clean = name.components(separatedBy: CharacterSet(charactersIn: "/\\:").union(.controlCharacters)).joined(separator: "_")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard !clean.isEmpty, clean != ".", clean != ".." else { return fallback }
    // APFS 单个文件名最长 255 字节；留出重名编号的空间，并保留扩展名。
    var ext = (clean as NSString).pathExtension
    while ext.utf8.count > 40 { ext.removeLast() }
    var stem = ext.isEmpty ? clean : (clean as NSString).deletingPathExtension
    while stem.utf8.count > 200 { stem.removeLast() }
    return ext.isEmpty ? stem : "\(stem).\(ext)"
  }

  /// 把缓存里的文件以原名拷一份给预览用：每次打开放进单独的 tmp/open-<UUID>/，不删也不覆盖别的文件。
  static func temporaryCopy(of cached: URL, name: String) throws -> URL {
    let fm = FileManager.default
    let folder = fm.temporaryDirectory.appendingPathComponent("open-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    let named = folder.appendingPathComponent(clean(name, fallback: cached.lastPathComponent))
    try fm.copyItem(at: cached, to: named)
    return named
  }
}
