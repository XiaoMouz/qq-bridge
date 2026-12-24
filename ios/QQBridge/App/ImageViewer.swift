// 看大图：先显示缩略图，原图到了自动换上；双指缩放、双击放大、拖动、居中；单击隐藏 / 显示工具栏；
// 底部：转发、保存、分享；手机端另有编辑（系统标注）。
#if !targetEnvironment(macCatalyst)
import PencilKit
#endif
import Photos
import QQBridgeKit
import QQBridgeProto
import SwiftUI
import UIKit

struct ImageViewer: View {
  let target: MediaTarget
  let session: Session
  let chatId: Int64
  /// 同一会话里可以左右翻的图片（含 target）；空 = 只看这一张。
  var gallery: [MediaTarget] = []
  @Environment(\.dismiss) private var dismiss
  #if targetEnvironment(macCatalyst)
  @Environment(\.macMediaWindow) private var mediaWindow
  #endif
  @Environment(AppModel.self) private var model
  @State private var current: String = ""
  /// 每张图一个页面对象，建好立刻记下（普通引用、不经 SwiftUI 状态）：
  /// 2026-10-26 用户反馈点开图片加载不出来、切走再切回才显示——原来放在 @State 里、下一轮才存上，
  /// 这之间重建的视图又建了一个新对象，显示的那个开始加载了、存下的那个却没开始。
  @State private var pageCache = ImagePageCache()
  @State private var chrome = true
  /// 下拉关闭的进度（0…1），背景跟着变淡。
  @State private var dragProgress: CGFloat = 0
  @State private var visible = false
  #if !targetEnvironment(macCatalyst)
  @State private var editing: URL?
  @State private var edited: URL?
  #endif
  @State private var forwarding: ForwardPayload?
  @State private var toast: String?

  private var items: [MediaTarget] { gallery.contains(where: { $0.id == target.id }) ? gallery : [target] }
  private var page: ImagePage? { pageCache.pages[current] }
  private var index: Int { items.firstIndex { $0.id == current } ?? 0 }

  var body: some View {
    ZStack {
      // 背景：工具栏显示时是压暗的毛玻璃，单击隐藏后全黑（沉浸）；下拉时变淡。
      Rectangle()
        .fill(chrome ? AnyShapeStyle(.ultraThinMaterial) : AnyShapeStyle(Color.black))
        .environment(\.colorScheme, .dark)
        .overlay(Color.black.opacity(chrome ? 0.6 : 0))
        .opacity(visible ? Double(1 - dragProgress * 0.9) : 0)
        .ignoresSafeArea()

      TabView(selection: $current) {
        ForEach(items) { t in
          // 只建不加载：TabView 只会让当前页和左右相邻页出现，出现时再开始拿原图（见 ImagePageView）。
          // 2026-10-25 实测原来这里一建就开始加载，打开查看器就同时拉整组原图（服务端一次收到约 20 个），
          // 弱网下当前这张要和其他十几张抢带宽。
          ImagePageView(page: page(for: t, start: false), onTap: { withAnimation(.easeInOut(duration: 0.2)) { chrome.toggle() } },
                        onDrag: { dragProgress = $0 }, onDismiss: close)
            .tag(t.id)
            .ignoresSafeArea()
        }
      }
      .tabViewStyle(.page(indexDisplayMode: .never))
      .ignoresSafeArea()
      .scaleEffect(visible ? 1 : 0.92)
      .opacity(visible ? 1 : 0)

      if chrome, dragProgress == 0 { overlay.transition(.opacity) }
      if let toast {
        Text(toast).font(.footnote).padding(.horizontal, 14).padding(.vertical, 8)
          .glassEffect(.regular, in: Capsule())
          .transition(.opacity)
      }
    }
    .statusBarHidden(!chrome)
    #if targetEnvironment(macCatalyst)
    .background(MacMediaKeyboard(close: close, previous: { movePage(-1) }, next: { movePage(1) }))
    #endif
    .onAppear {
      current = target.id
      withAnimation(.spring(duration: 0.3, bounce: 0.15)) { visible = true }
      #if targetEnvironment(macCatalyst)
      // 右键菜单挂在媒体窗口的根视图上（见 MacMediaWindows），这里告诉它当前这张图的菜单。
      mediaWindow?.menu = { imageMenu(for: items[index])?() }
      #endif
    }
    .onChange(of: current, initial: true) { _, id in
      // 翻到哪张加载哪张，顺带预加载左右两张。
      guard let i = items.firstIndex(where: { $0.id == id }) else { return }
      for j in max(0, i - 1)...min(items.count - 1, i + 1) { _ = page(for: items[j]).start() }
    }
    .onDisappear { pageCache.stopAll() }
    #if !targetEnvironment(macCatalyst)
    .platformFullScreenCover(item: Binding(get: { editing.map(IdentifiedURL.init) }, set: { editing = $0?.url })) { item in
      MarkupEditor(url: item.url) { result in
        editing = nil
        edited = result
      }
    }
    .confirmationDialog("编辑好的图片", isPresented: Binding(get: { edited != nil }, set: { if !$0 { edited = nil } }), titleVisibility: .visible) {
      if let url = edited {
        Button("发送到这个聊天") { Task { await sendEdited(url, to: [chatId]) } }
        Button("转发给…") { forwarding = .file(url) }
        Button("保存到相册") { Task { await saveToPhotos(url) } }
      }
    }
    #endif
    .sheet(item: $forwarding) { payload in
      ChatPicker(session: session, onPickMany: { chats in
        forwarding = nil
        Task { await forward(payload, to: chats) }
      }) { chat in
        forwarding = nil
        Task { await forward(payload, to: [chat]) }
      }
    }
  }

  private func page(for t: MediaTarget, start: Bool = true) -> ImagePage {
    // 存储页「全部」里的图片来自不同会话：用图片自己的会话。
    let p = pageCache.pages[t.id] ?? ImagePage(target: t, session: session, chatId: t.chatId > 0 ? t.chatId : chatId)
    pageCache.pages[t.id] = p
    return start ? p.start() : p
  }

  private func close() { close(then: nil) }

  /// 关掉查看器；then 在真正关掉之后再做（跳去聊天要等全屏的查看器退场，不然切标签页时它还盖着）。
  private func close(then: (() -> Void)?) {
    #if targetEnvironment(macCatalyst)
    if let mediaWindow { mediaWindow.close(); then?(); return }
    #endif
    withAnimation(.easeIn(duration: 0.18)) { visible = false } completion: {
      var t = Transaction()
      t.disablesAnimations = true
      withTransaction(t) { dismiss() }
      then?()
    }
  }

  private var currentTarget: MediaTarget { items.indices.contains(index) ? items[index] : target }

  /// 顶部：页码 + 关闭；底部：原图拿不到的提示 + 工具栏。单击图片隐藏 / 显示。
  private var overlay: some View {
    VStack(spacing: 10) {
      HStack {
        if items.count > 1 {
          #if targetEnvironment(macCatalyst)
          Button("上一张", systemImage: "chevron.left") { movePage(-1) }
            .labelStyle(.iconOnly)
            .disabled(index == 0)
            .help("上一张（←）")
          #endif
          Text("\(index + 1) / \(items.count)")
            .font(.subheadline.monospacedDigit().weight(.medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(Capsule().fill(.black.opacity(0.45)))
          #if targetEnvironment(macCatalyst)
          Button("下一张", systemImage: "chevron.right") { movePage(1) }
            .labelStyle(.iconOnly)
            .disabled(index == items.count - 1)
            .help("下一张（→）")
          #endif
        }
        Spacer()
        if currentTarget.canShowInChat {
          let t = currentTarget
          ShowInChatButton { close { model.openMessage(chatId: t.chatId, seq: t.seq) } }
        }
        if showsCloseButton { Button(action: close) {
          Image(systemName: "xmark")
            .font(.system(size: 16, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 40, height: 40)
            .background(Circle().fill(.black.opacity(0.55)))
            .shadow(color: .black.opacity(0.4), radius: 6)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("关闭")
        #if targetEnvironment(macCatalyst)
        .help("关闭（Esc）")
        #endif
        }
      }
      .padding(.horizontal, 16)
      Spacer()
      if page?.originalFailed == true {
        Text("原图已过期，QQ 上也拿不到了，显示的是缩略图").font(.footnote).foregroundStyle(.white)
          .padding(.horizontal, 14).padding(.vertical, 8)
          .background(Capsule().fill(.black.opacity(0.55)))
      }
      let original = page?.original
      HStack(spacing: 0) {
        toolButton("转发", "arrowshape.turn.up.right") {
          if let original { forwarding = .sha(original.sha256) }
        }
        #if !targetEnvironment(macCatalyst)
        toolButton("编辑", "pencil.tip.crop.circle") {
          if let original { editing = editableCopy(original.file) }
        }
        #endif
        toolButton("保存", "square.and.arrow.down") {
          if let original { Task { await save(original.file) } }
        }
        #if targetEnvironment(macCatalyst)
        .contextMenu {
          Button("保存到相册") {
            if let original { Task { await saveToPhotos(original.file) } }
          }
        }
        .help("保存到设置中的下载目录；右键可保存到相册")
        #endif
        if let original {
          #if targetEnvironment(macCatalyst)
          // 缓存文件没有扩展名，Mac 分享 / 拷贝会被当成普通文件；系统真正要文件时才拷带扩展名的副本。
          ShareLink(item: MacShareImage(sha256: original.sha256, source: original.file), preview: SharePreview("图片")) {
            toolLabel("分享", "square.and.arrow.up")
          }
          .frame(maxWidth: .infinity)
          #else
          ShareLink(item: original.file) { toolLabel("分享", "square.and.arrow.up") }
            .frame(maxWidth: .infinity)
          #endif
        } else {
          toolLabel("分享", "square.and.arrow.up").frame(maxWidth: .infinity).opacity(0.4)
        }
      }
      .padding(.vertical, 8)
      .glassEffect(.regular.tint(.black.opacity(0.35)), in: .rect(cornerRadius: 24))
      .padding(.horizontal)
      .disabled(original == nil)
      .opacity(original == nil ? 0.5 : 1)
    }
    .tint(.white)
  }

  private func toolButton(_ title: String, _ icon: String, action: @escaping () -> Void) -> some View {
    Button(action: action) { toolLabel(title, icon) }.frame(maxWidth: .infinity)
  }

  private func toolLabel(_ title: String, _ icon: String) -> some View {
    VStack(spacing: 4) {
      Image(systemName: icon).font(.title3)
      Text(title).font(.caption2)
    }
    .foregroundStyle(.white)
    .frame(maxWidth: .infinity, minHeight: 44)
  }

  // MARK: 动作

  /// Mac 右键菜单：复制图片、保存、保存到相册、转发（分享在工具栏）；原图还没到时只有一条提示。iOS 没有。
  private func imageMenu(for t: MediaTarget) -> (() -> UIMenu?)? {
    #if targetEnvironment(macCatalyst)
    let page = page(for: t)
    return {
      guard let original = page.original else {
        return UIMenu(children: [UIAction(title: "原图还在加载", attributes: .disabled) { _ in }])
      }
      return UIMenu(children: [
        UIAction(title: "复制图片", image: UIImage(systemName: "doc.on.doc")) { _ in copyImage(original) },
        UIAction(title: "保存", image: UIImage(systemName: "square.and.arrow.down")) { _ in Task { await save(original.file) } },
        UIAction(title: "保存到相册", image: UIImage(systemName: "photo.on.rectangle")) { _ in Task { await saveToPhotos(original.file) } },
        UIAction(title: "转发…", image: UIImage(systemName: "arrowshape.turn.up.right")) { _ in forwarding = .sha(original.sha256) },
      ])
    }
    #else
    return nil
    #endif
  }

  #if targetEnvironment(macCatalyst)

  private func copyImage(_ original: (sha256: String, file: URL)) {
    guard let data = try? Data(contentsOf: original.file) else { show("复制失败：读不到图片"); return }
    MediaPasteboard.copy(data, sha256: original.sha256, sticker: false)
    show("已复制")
  }
  #endif

  private var showsCloseButton: Bool {
    #if targetEnvironment(macCatalyst)
    mediaWindow == nil
    #else
    true
    #endif
  }

  #if targetEnvironment(macCatalyst)
  private func movePage(_ offset: Int) {
    let next = index + offset
    guard items.indices.contains(next) else { return }
    withAnimation(.easeInOut(duration: 0.2)) { current = items[next].id }
  }
  #endif

  private func save(_ file: URL) async {
    #if targetEnvironment(macCatalyst)
    do {
      let name = "\(file.deletingPathExtension().lastPathComponent).\(ImageFile.ext(of: file))"
      let saved = try await MacDownloads.shared.export(file, name: name)
      show("已保存到 \(saved.deletingLastPathComponent().path)")
    } catch {
      show("保存失败：\(error.localizedDescription)")
    }
    #else
    await saveToPhotos(file)
    #endif
  }

  private func saveToPhotos(_ file: URL) async {
    let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
    guard status == .authorized || status == .limited else {
      show("没有相册权限：请在系统设置里允许 BetterChat 添加照片")
      return
    }
    let named = editableCopy(file)
    do {
      try await PhotoSaver.add(named)
      show("已保存到相册")
    } catch {
      show("保存失败：\(error.localizedDescription)")
    }
  }

  private func forward(_ payload: ForwardPayload, to chats: [Int64]) async {
    switch payload {
    case .sha(let sha):
      await send(sha: sha, to: chats, edited: false)
    case .file(let url):
      await sendEdited(url, to: chats)
    }
  }

  /// 编辑好的图片：只上传一次，同一个 sha256 发到每个会话。
  private func sendEdited(_ url: URL, to chats: [Int64]) async {
    let sha: String
    do {
      let data = try Data(contentsOf: url)
      sha = try await session.api.upload(data, mime: ImageFile.mime(of: url), name: url.lastPathComponent).sha256
    } catch {
      show("发送失败：\(error.localizedDescription)")
      return
    }
    await send(sha: sha, to: chats, edited: true)
  }

  /// 把服务端已有的图片发到这些会话；有失败的照样发完其余的，最后汇总提示。
  /// edited：编辑好的图片发回当前会话时提示「已发送」（转发原图一律提示「已转发到」）。
  private func send(sha: String, to chats: [Int64], edited: Bool) async {
    let failure = edited ? "发送失败" : "转发失败"
    var seg = Qqbridge_V1_OutgoingSegment()
    seg.image.sha256 = sha
    var sent: [Int64] = []
    var lastError: (any Error)?
    for chat in chats {
      do {
        try await session.sender.send(chatId: chat, segments: [seg])
        sent.append(chat)
      } catch {
        lastError = error
      }
    }
    if let lastError {
      let prefix = chats.count > 1 ? "\(chats.count - sent.count) 个会话\(failure)" : failure
      show("\(prefix)：\(lastError.localizedDescription)")
      // 部分成功：查看器里留着失败提示，App 底部提示成功了几个。
      if !sent.isEmpty { model.showToast(AppToast(text: "已转发到 \(sent.count) 个会话")) }
      return
    }
    if sent.count > 1 {
      show("已转发到 \(sent.count) 个会话")
      model.showToast(AppToast(text: "已转发到 \(sent.count) 个会话"))
    } else if let chat = sent.first {
      if edited, chat == chatId { show("已发送") } else { forwarded(to: chat) }
    }
  }

  /// 缓存里的文件没有扩展名：拷一份带扩展名的（相册、标注编辑都靠扩展名认类型）。
  private func editableCopy(_ file: URL) -> URL {
    let ext = ImageFile.ext(of: file)
    let dest = FileManager.default.temporaryDirectory.appendingPathComponent("qqbridge-\(file.lastPathComponent).\(ext)")
    if !FileManager.default.fileExists(atPath: dest.path) { try? FileManager.default.copyItem(at: file, to: dest) }
    return dest
  }

  /// 转发成功：这里提示一句，App 底部也留一条可以点开目标会话的提示（关掉查看器后还在）。
  private func forwarded(to chat: Int64) {
    let name = (try? session.store.dialogItems(limit: 5000))?.first { $0.id == chat }?.title ?? "会话"
    show("已转发到「\(name)」")
    model.showToast(AppToast(text: "已转发到「\(name)」", chatId: chat))
  }

  private func show(_ text: String) {
    withAnimation { toast = text }
    Task {
      try? await Task.sleep(for: .seconds(2))
      withAnimation { if toast == text { toast = nil } }
    }
  }
}

enum ForwardPayload: Identifiable {
  case sha(String)
  case file(URL)
  var id: String {
    switch self {
    case .sha(let s): s
    case .file(let u): u.path
    }
  }
}

/// 查看器顶栏的「在聊天中查看」（存储页点开的图片、视频）：和关闭按钮同一种深色胶囊。
struct ShowInChatButton: View {
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      Label("在聊天中查看", systemImage: "text.bubble")
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(.white)
        .padding(.horizontal, 14)
        .frame(height: 40)
        .background(Capsule().fill(.black.opacity(0.55)))
        .shadow(color: .black.opacity(0.4), radius: 6)
    }
    .buttonStyle(.plain)
    #if targetEnvironment(macCatalyst)
    .help("回到这条消息所在的聊天")
    #endif
  }
}

struct IdentifiedURL: Identifiable {
  let url: URL
  var id: String { url.path }
}

/// 按文件头认图片类型。
enum ImageFile {
  static func ext(of url: URL) -> String {
    guard let h = try? FileHandle(forReadingFrom: url), let d = try? h.read(upToCount: 12) else { return "jpg" }
    let b = [UInt8](d)
    if b.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "png" }
    if b.starts(with: [0x47, 0x49, 0x46]) { return "gif" }
    if b.count >= 12, b[8...11] == [0x57, 0x45, 0x42, 0x50] { return "webp" }
    if b.count >= 12, String(bytes: b[4...7], encoding: .ascii) == "ftyp" { return "heic" }
    return url.pathExtension.isEmpty ? "jpg" : url.pathExtension
  }

  static func mime(of url: URL) -> String {
    switch ext(of: url) {
    case "png": "image/png"
    case "gif": "image/gif"
    case "webp": "image/webp"
    case "heic": "image/heic"
    default: "image/jpeg"
    }
  }
}

// MARK: - 缩放

/// UIScrollView 做的缩放：双指缩放（最多 5 倍）、双击放大到点击处 / 还原、放大后拖动，图片始终居中。
struct ZoomableImage: UIViewRepresentable {
  let image: UIImage
  var onTap: () -> Void = {}
  /// 没放大时往下拖：进度 0…1（背景跟着变淡）。
  var onDrag: (CGFloat) -> Void = { _ in }
  /// 拖够了松手：关闭。
  var onDismiss: (() -> Void)? = nil

  func makeCoordinator() -> Coordinator { Coordinator(onTap: onTap) }

  func makeUIView(context: Context) -> CenteringScrollView {
    let scroll = CenteringScrollView()
    scroll.delegate = context.coordinator
    scroll.maximumZoomScale = 5
    scroll.minimumZoomScale = 1
    scroll.showsVerticalScrollIndicator = false
    scroll.showsHorizontalScrollIndicator = false
    scroll.contentInsetAdjustmentBehavior = .never
    scroll.backgroundColor = .clear
    scroll.imageView.contentMode = .scaleAspectFit
    scroll.addSubview(scroll.imageView)
    let double = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.doubleTap(_:)))
    double.numberOfTapsRequired = 2
    let single = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.singleTap))
    single.require(toFail: double)
    scroll.addGestureRecognizer(double)
    scroll.addGestureRecognizer(single)
    let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.pan(_:)))
    pan.delegate = context.coordinator
    scroll.addGestureRecognizer(pan)
    return scroll
  }

  func updateUIView(_ scroll: CenteringScrollView, context: Context) {
    context.coordinator.onTap = onTap
    context.coordinator.onDrag = onDrag
    context.coordinator.onDismiss = onDismiss
    if scroll.imageView.image !== image {
      let keepZoom = scroll.zoomScale > 1 && scroll.imageView.image.map { abs($0.size.width / $0.size.height - image.size.width / image.size.height) < 0.01 } == true
      scroll.imageView.image = image
      scroll.imageView.startAnimating()
      if !keepZoom { scroll.zoomScale = 1 }
      scroll.setNeedsLayout()
    }
  }

  @MainActor final class Coordinator: NSObject, @MainActor UIScrollViewDelegate, @MainActor UIGestureRecognizerDelegate {
    var onTap: () -> Void
    var onDrag: (CGFloat) -> Void = { _ in }
    var onDismiss: (() -> Void)?
    init(onTap: @escaping () -> Void) { self.onTap = onTap }

    /// 下拉关闭只在没放大、明显往下拖时接手（其余交给滚动和左右翻页）。
    func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
      guard let pan = g as? UIPanGestureRecognizer, let scroll = pan.view as? UIScrollView else { return true }
      guard onDismiss != nil, let centering = scroll as? CenteringScrollView, centering.atTop,
        scroll.zoomScale <= max(1, scroll.minimumZoomScale) + 0.01
      else { return false }
      let v = pan.velocity(in: scroll)
      return v.y > 0 && abs(v.y) > abs(v.x) * 1.3
    }

    @objc func pan(_ g: UIPanGestureRecognizer) {
      guard let scroll = g.view as? CenteringScrollView else { return }
      let t = g.translation(in: scroll)
      let progress = min(1, max(0, t.y / 300))
      switch g.state {
      case .changed:
        let scale = 1 - progress * 0.25
        scroll.imageView.transform = CGAffineTransform(translationX: t.x, y: t.y).scaledBy(x: scale, y: scale)
        onDrag(progress)
      case .ended where t.y > 120 || g.velocity(in: scroll).y > 900:
        onDismiss?()
      default:
        UIView.animate(withDuration: 0.3, delay: 0, usingSpringWithDamping: 0.85, initialSpringVelocity: 0) {
          scroll.imageView.transform = .identity
        }
        onDrag(0)
      }
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { (scrollView as? CenteringScrollView)?.imageView }

    func scrollViewDidZoom(_ scrollView: UIScrollView) { (scrollView as? CenteringScrollView)?.center() }

    @objc func singleTap() { onTap() }

    @objc func doubleTap(_ g: UITapGestureRecognizer) {
      guard let scroll = g.view as? CenteringScrollView else { return }
      if abs(scroll.zoomScale - 1) > 0.01 {
        scroll.setZoomScale(1, animated: true)
      } else {
        let p = g.location(in: scroll.imageView)
        let scale: CGFloat = 2.5
        let size = CGSize(width: scroll.bounds.width / scale, height: scroll.bounds.height / scale)
        scroll.zoom(to: CGRect(x: p.x - size.width / 2, y: p.y - size.height / 2, width: size.width, height: size.height), animated: true)
      }
    }
  }
}

final class CenteringScrollView: UIScrollView {
  let imageView = UIImageView()
  private var laidOutSize: CGSize = .zero

  override func layoutSubviews() {
    super.layoutSubviews()
    // 尺寸变了（首次布局、转屏、换成原图）：图片按比例铺满可见区域。
    let key = CGSize(width: bounds.width, height: bounds.height * 1000 + (imageView.image?.size.width ?? 0))
    if zoomScale == 1, key != laidOutSize, let img = imageView.image, img.size.width > 0, img.size.height > 0 {
      laidOutSize = key
      // 整块屏幕都能缩放、拖动；没放大时图片放在安全区内（不被刘海、底部横条挡住）。
      let area = bounds.inset(by: safeAreaInsets)
      let fitAll = min(area.width / img.size.width, area.height / img.size.height)
      let fitWidth = area.width / img.size.width
      // 长图（比屏幕细长得多）：按宽度铺满、上下滚动看；双指捏合可以缩小看全貌。
      #if targetEnvironment(macCatalyst)
      // 2026-10-15 实测：Mac 窗口可以很矮（440×480 时可见区接近正方形），只和窗口比例比较会把
      // 360×640 这类普通竖照判成长图、按宽铺满裁掉上下。桌面上再要求图片本身足够细长（高宽比 > 2.5），
      // 普通竖照始终完整显示（可双击放大），真正的长截图仍按宽度上下滚动。
      let isLong = img.size.height / img.size.width > 2.5
        && img.size.height / img.size.width > (area.height / area.width) * 1.6
      #else
      let isLong = img.size.height / img.size.width > (area.height / area.width) * 1.6
      #endif
      let fit = isLong ? fitWidth : fitAll
      let size = CGSize(width: img.size.width * fit, height: img.size.height * fit)
      // 缩略图换成原图（同一张图、同样大小）时保持看到的位置；第一次打开长图从顶部开始。
      let ratio = contentSize.height > 0 ? (contentOffset.y + contentInset.top) / contentSize.height : 0
      imageView.frame = CGRect(origin: .zero, size: size)
      contentSize = size
      minimumZoomScale = isLong ? fitAll / fitWidth : 1
      maximumZoomScale = isLong ? 4 : 5
      center()
      if isLong { contentOffset = CGPoint(x: -contentInset.left, y: -contentInset.top + ratio * size.height) }
    }
    center()
  }

  /// 图片比屏幕小时放在正中间；比屏幕高（长图、放大后）上下留出刘海和底部横条的位置。
  func center() {
    let safe = safeAreaInsets
    let w = max((bounds.width - imageView.frame.width) / 2, 0)
    let fitsVertically = imageView.frame.height <= bounds.height - safe.top - safe.bottom
    let h = max((bounds.height - imageView.frame.height) / 2, 0)
    contentInset = fitsVertically
      ? UIEdgeInsets(top: h, left: w, bottom: h, right: w)
      : UIEdgeInsets(top: safe.top, left: w, bottom: safe.bottom, right: w)
  }

  /// 在最顶上（长图滚到头、或者没放大）：这时往下拖才是关闭。
  var atTop: Bool { contentOffset.y <= -contentInset.top + 1 }

  override func safeAreaInsetsDidChange() {
    super.safeAreaInsetsDidChange()
    laidOutSize = .zero
    setNeedsLayout()
  }
}

// MARK: - 编辑

#if !targetEnvironment(macCatalyst)
/// 在图上画（PencilKit 的画笔、马克笔、橡皮擦、撤销），完成后把图和笔迹合成一张 PNG 交回。
struct MarkupEditor: View {
  let url: URL
  let onDone: (URL?) -> Void
  @State private var image: UIImage?
  /// 笔迹固定在原图比例的逻辑坐标里（见 MarkupCanvas.swift），窗口宽窄变化不会让笔迹和图片错位。
  @State private var canvas = MarkupCanvasView()

  var body: some View {
    NavigationStack {
      GeometryReader { geo in
        if let image {
          let fit = Self.fit(image.size, in: geo.size)
          ZStack {
            Image(uiImage: image).resizable().frame(width: fit.width, height: fit.height)
            CanvasView(canvas: canvas, imageSize: image.size, onCancel: { onDone(nil) }).frame(width: fit.width, height: fit.height)
          }
          .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
          ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
      }
      .background(Color.black)
      .navigationTitle("编辑")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("取消") { onDone(nil) } }
        ToolbarItem(placement: .confirmationAction) { Button("完成") { onDone(render()) } }
        ToolbarItemGroup(placement: .bottomBar) {
          Button("撤销", systemImage: "arrow.uturn.backward") { canvas.undoManager?.undo() }
          Button("重做", systemImage: "arrow.uturn.forward") { canvas.undoManager?.redo() }
        }
      }
    }
    .task { image = UIImage(contentsOfFile: url.path) }
  }

  private static func fit(_ size: CGSize, in box: CGSize) -> CGSize {
    guard size.width > 0, size.height > 0 else { return box }
    let scale = min(box.width / size.width, box.height / size.height)
    return CGSize(width: size.width * scale, height: size.height * scale)
  }

  /// 原图尺寸合成：按画布固定的逻辑矩形渲染笔迹，与导出时的窗口大小无关。
  private func render() -> URL? {
    guard let image, let out = canvas.renderedImage(over: image) else { return nil }
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("edited-\(UUID().uuidString).png")
    guard let data = out.pngData(), (try? data.write(to: file)) != nil else { return nil }
    return file
  }
}

private struct CanvasView: UIViewRepresentable {
  let canvas: MarkupCanvasView
  let imageSize: CGSize
  var onCancel: (() -> Void)?

  func makeUIView(context: Context) -> MarkupCanvasView {
    canvas.backgroundColor = .clear
    canvas.isOpaque = false
    canvas.drawingPolicy = .anyInput
    canvas.imageSize = imageSize
    canvas.tool = PKInkingTool(.pen, color: .systemRed, width: 6)
    context.coordinator.picker.setVisible(true, forFirstResponder: canvas)
    context.coordinator.picker.addObserver(canvas)
    DispatchQueue.main.async { canvas.becomeFirstResponder() }
    return canvas
  }

  func updateUIView(_ view: MarkupCanvasView, context: Context) {
    // 只改 UIKit 属性：尺寸相同不会重设；缩放在画布自己的 layoutSubviews 里按实际 bounds 计算。
    view.imageSize = imageSize
  }

  func makeCoordinator() -> Coordinator { Coordinator() }

  @MainActor final class Coordinator {
    let picker = PKToolPicker()
  }
}
#endif

// MARK: - 选会话

/// 转发：选一个会话（置顶在前，其余按最近）。搜索时除了已有的会话，也搜全部好友和群聊（没有会话的选中时新建）。
/// 给了 onPickMany 时右上角有「多选」：勾选多个（最多 20 个）后一起交出，没有会话的好友 / 群在点「发送」时再建会话。
struct ChatPicker: View {
  let session: Session
  var title = "转发给"
  /// 弹出框里不要「取消」（点别处就收起）。
  var showsCancel = true
  var onCancel: (() -> Void)? = nil
  /// 多选后点「发送」：按选中顺序交出会话 id（已去重）。不给就没有「多选」。
  var onPickMany: (([Int64]) -> Void)? = nil
  let onPick: (Int64) -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var items: [DialogItem] = []
  /// 打开时记下的会话顺序：之后有新消息也不重排，避免行在手指下移动、转发错会话（见 StableOrder）。
  @State private var order: [Int64]?
  @State private var query = ""
  @State private var friends: [Qqbridge_V1_Peer] = []
  @State private var groups: [Qqbridge_V1_Peer] = []
  @State private var contactsLoaded = false
  @State private var avatars = AvatarBook()
  #if targetEnvironment(macCatalyst)
  @State private var openRequest = MacChatOpenRequest()
  #else
  @State private var opening: Int64?
  /// 建会话的请求：页面关掉时取消，不让迟到的结果再触发 onPick。
  @State private var openTask: Task<Void, Never>?
  #endif
  @State private var error: String?
  @State private var multi = false
  @State private var selection = ForwardSelection()
  /// 多选发送前给好友 / 群建会话：页面关掉时取消，迟到的结果不再触发 onPickMany。
  @State private var sendTask: Task<Void, Never>?
  /// Mac 上这一页在窗口级弹窗里，不一定带着 AppModel 环境：直接用共享的那份。
  private var history: SearchHistory { SearchHistory.shared }

  var body: some View {
    NavigationStack {
      List {
        if !q.isEmpty, filtered.isEmpty, matchedFriends.isEmpty, matchedGroups.isEmpty, contactsLoaded {
          Text("没有找到").foregroundStyle(.secondary)
        }
        if q.isEmpty {
          // 只记关键词（转发没有筛选）；点一条填进搜索框，名字匹配是即时的。
          RecentSearchesSection(history: history, key: .forward, limit: 5) { query = $0.query }
        }
        Section {
          ForEach(filtered) { item in
            Button { tap(.chat(item.id)) } label: {
              row(.chat(item.id), sha: item.peer?.avatarSha256, title: item.title, seed: item.dialog.peerID, pinned: item.dialog.pinned, loading: false)
            }
            .accessibilityAddTraits(isSelected(.chat(item.id)) ? .isSelected : [])
          }
        } header: {
          if !q.isEmpty { Text("会话") }
        }
        if !matchedFriends.isEmpty {
          Section("好友") {
            ForEach(matchedFriends, id: \.peerID) { p in
              Button { tap(.friend(p.peerID)) } label: {
                row(.friend(p.peerID), sha: p.avatarSha256.isEmpty ? avatars.sha256[p.peerID] : p.avatarSha256, title: p.remark.isEmpty ? p.name : "\(p.remark)（\(p.name)）", seed: p.peerID, pinned: false, loading: isOpening(.friend, p.peerID))
              }
              .accessibilityAddTraits(isSelected(.friend(p.peerID)) ? .isSelected : [])
              .onAppear { if p.avatarSha256.isEmpty { avatars.want(p.peerID, session: session) } }
            }
          }
        }
        if !matchedGroups.isEmpty {
          Section("群聊") {
            ForEach(matchedGroups, id: \.peerID) { p in
              Button { tap(.group(p.peerID)) } label: {
                row(.group(p.peerID), sha: p.avatarSha256.isEmpty ? avatars.groupSha256[p.peerID] : p.avatarSha256, title: p.name, seed: p.peerID, pinned: false, loading: isOpening(.group, p.peerID))
              }
              .accessibilityAddTraits(isSelected(.group(p.peerID)) ? .isSelected : [])
              .onAppear { if p.avatarSha256.isEmpty { avatars.wantGroup(p.peerID, session: session) } }
            }
          }
        }
        if !q.isEmpty, !contactsLoaded {
          HStack { Spacer(); ProgressView(); Spacer() }
        }
      }
      .listStyle(.plain)
      .disabled(isOpening || sendTask != nil)
      .safeAreaBar(edge: .bottom) {
        if multi { multiBar }
      }
      .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索会话、好友、群聊")
      .navigationTitle(title)
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        if showsCancel {
          ToolbarItem(placement: .cancellationAction) {
            Button("取消", action: cancel)
              #if targetEnvironment(macCatalyst)
              .keyboardShortcut(.cancelAction)
              #endif
          }
        }
        if onPickMany != nil {
          ToolbarItem(placement: .confirmationAction) { multiToggle }
        }
      }
      .alert("打不开这个会话", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } }), presenting: error) { _ in
        Button("好") { error = nil }
      } message: { Text($0) }
      .task {
        do {
          for try await list in session.store.observeDialogs(limit: 5000) {
            let merged = StableOrder.merge(order: order, latest: list)
            order = merged.order
            items = merged.items
          }
        } catch {}
      }
      // 好友、群聊列表一打开就在后台拉（搜索时直接用）。
      .task { await loadContacts() }
      #if targetEnvironment(macCatalyst)
      .onDisappear { openRequest.cancel(); cancelSend() }
      .onChange(of: query) { _, _ in openRequest.cancel() }
      #else
      .onDisappear { openTask?.cancel(); openTask = nil; cancelSend() }
      #endif
    }
  }

  private func row(_ target: ForwardTarget, sha: String?, title: String, seed: Int64, pinned: Bool, loading: Bool) -> some View {
    let selected = isSelected(target)
    return HStack(spacing: 12) {
      if multi {
        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
          .font(.title3)
          .foregroundStyle(selected ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
          .accessibilityHidden(true)
      }
      AvatarView(sha256: sha, title: title, seed: seed, size: 40)
      Text(title).lineLimit(1).foregroundStyle(.primary)
      Spacer()
      if loading {
        ProgressView()
      } else if pinned {
        Image(systemName: "pin.fill").font(.caption).foregroundStyle(.secondary)
      }
    }
    // 选满 20 个：没选的行变淡，点了也不加（底栏有提示）。
    .opacity(multi && selection.isFull && !selected ? 0.4 : 1)
    .contentShape(Rectangle())
  }

  // MARK: 多选

  private func isSelected(_ target: ForwardTarget) -> Bool { multi && selection.contains(target) }

  private var multiToggle: some View {
    Button(multi ? "单选" : "多选") {
      withAnimation {
        multi.toggle()
        if !multi { selection.removeAll(); cancelSend() }
      }
    }
    .disabled(isOpening)
  }

  private var multiBar: some View {
    let count = selection.count
    let sending = sendTask != nil
    return HStack(spacing: 10) {
      VStack(alignment: .leading, spacing: 2) {
        Text("已选 \(count) 个").font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
        if selection.isFull {
          Text("最多 \(ForwardSelection.limit) 个").font(.caption).foregroundStyle(.secondary)
        }
      }
      Spacer()
      if sending { ProgressView() }
      Button(count > 0 ? "发送 (\(count))" : "发送", systemImage: "paperplane", action: sendMany)
        .buttonStyle(.glassProminent)
        .disabled(count == 0 || sending)
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 10)
  }

  /// 点一行：多选时勾选 / 取消，否则和以前一样直接选这一个。
  private func tap(_ target: ForwardTarget) {
    if multi {
      if !selection.contains(target) { recordQuery() }
      selection.toggle(target)
      return
    }
    switch target {
    case .chat(let id): recordQuery(); onPick(id)
    case .friend(let id): choose(.friend, id)
    case .group(let id): choose(.group, id)
    }
  }

  /// 多选发送：没有会话的好友 / 群先建会话，全部拿到 id 后一起交出。
  private func sendMany() {
    guard let onPickMany, !selection.isEmpty, sendTask == nil else { return }
    let targets = selection.targets
    let session = session
    error = nil
    sendTask = Task {
      do {
        let ids = try await ForwardSelection.resolve(targets) { target in
          switch target {
          case .chat(let id): return id
          case .friend(let id): return try await DialogActions.openChat(session, scene: .friend, peerId: id)
          case .group(let id): return try await DialogActions.openChat(session, scene: .group, peerId: id)
          }
        }
        // 页面已关、退出多选（任务被取消）：结果作废。
        guard !Task.isCancelled else { return }
        sendTask = nil
        onPickMany(ids)
      } catch {
        guard !Task.isCancelled else { return }
        sendTask = nil
        if !(error is CancellationError) { self.error = LoadState.describe(error) }
      }
    }
  }

  private func cancelSend() {
    sendTask?.cancel()
    sendTask = nil
  }

  private var q: String { query.trimmingCharacters(in: .whitespaces) }

  private var filtered: [DialogItem] {
    guard !q.isEmpty else { return items }
    return items.filter { $0.matchesSearch(q) }
  }

  // 没聊过的好友和群也列出来（选中时新建会话），只按名字 / 号码匹配（2026-12-23 用户确认）。
  /// 已经在会话列表里的（搜索结果里不再重复列）。
  private var dialogPeers: Set<String> {
    Set(items.map { "\($0.dialog.scene == .group ? "g" : "u")\($0.dialog.peerID)" })
  }

  private var matchedFriends: [Qqbridge_V1_Peer] {
    guard !q.isEmpty else { return [] }
    let seen = dialogPeers
    return friends.filter { p in
      !seen.contains("u\(p.peerID)") && p.matchesSearch(q)
    }
    .prefix(50).map { $0 }
  }

  private var matchedGroups: [Qqbridge_V1_Peer] {
    guard !q.isEmpty else { return [] }
    let seen = dialogPeers
    return groups.filter { p in
      !seen.contains("g\(p.peerID)") && p.matchesSearch(q)
    }
    .prefix(50).map { $0 }
  }

  private func loadContacts() async {
    let api = session.api
    async let f = try? api.contacts.listFriends(request: .init(), headers: api.headers).get().friends
    async let g = try? api.contacts.listGroups(request: .init(), headers: api.headers).get().groups
    friends = await f ?? []
    groups = await g ?? []
    contactsLoaded = true
  }

  /// 搜着名字选中了结果：记下关键词（打字过程不记）。
  private func recordQuery() { history.record(.forward, query: q) }

  /// 没有会话的好友 / 群：先让服务端建会话，再交出会话 id。
  private func choose(_ scene: Qqbridge_V1_Scene, _ peerId: Int64) {
    recordQuery()
    #if targetEnvironment(macCatalyst)
    // 取消选择不能被迟到的建会话结果反转；图片、消息和群文件共用此入口。
    error = nil
    openRequest.start(peerKey: "\(scene.rawValue):\(peerId)", operation: {
      try await DialogActions.openChat(session, scene: scene, peerId: peerId)
    }, opened: { onPick($0) }, failed: { error = LoadState.describe($0) })
    #else
    openTask?.cancel()
    openTask = Task { await pick(scene, peerId) }
    #endif
  }

  private var isOpening: Bool {
    #if targetEnvironment(macCatalyst)
    openRequest.peerKey != nil
    #else
    opening != nil
    #endif
  }

  private func isOpening(_ scene: Qqbridge_V1_Scene, _ peerId: Int64) -> Bool {
    #if targetEnvironment(macCatalyst)
    openRequest.peerKey == "\(scene.rawValue):\(peerId)"
    #else
    opening == peerId
    #endif
  }

  private func cancel() {
    cancelSend()
    #if targetEnvironment(macCatalyst)
    // 点击取消时立即失效，不等表单关闭动画结束才阻止回调。
    openRequest.cancel()
    if let onCancel {
      onCancel()
      return
    }
    #endif
    dismiss()
  }

  #if !targetEnvironment(macCatalyst)
  private func pick(_ scene: Qqbridge_V1_Scene, _ peerId: Int64) async {
    opening = peerId
    defer { if opening == peerId { opening = nil } }
    do {
      let chat = try await DialogActions.openChat(session, scene: scene, peerId: peerId)
      // 页面已关（任务被取消）：结果作废，不再交出会话。
      guard !Task.isCancelled else { return }
      onPick(chat)
    } catch {
      guard !Task.isCancelled else { return }
      self.error = LoadState.describe(error)
    }
  }
  #endif
}

/// 写相册：performChanges 的闭包在 Photos 的后台队列上跑，不能带主线程隔离（否则 Swift 6 运行时断言崩溃）。
enum PhotoSaver {
  nonisolated static func add(_ file: URL, video: Bool = false) async throws {
    try await PHPhotoLibrary.shared().performChanges { @Sendable in
      PHAssetCreationRequest.forAsset().addResource(with: video ? .video : .photo, fileURL: file, options: nil)
    }
  }
}

/// 一张图的加载状态：先显示缩略图 / 预览图，原图到了换上。
/// 查看器里已建好的页面（按图片 id）。
@MainActor
final class ImagePageCache {
  var pages: [String: ImagePage] = [:]

  func stopAll() { for page in pages.values { page.stop() } }
}

@MainActor
@Observable
final class ImagePage {
  let target: MediaTarget
  private let session: Session
  private let chatId: Int64
  var image: UIImage?
  var original: (sha256: String, file: URL)?
  var originalFailed = false
  private var started = false
  /// 加载原图的任务：查看器关掉时取消，不再向服务端要图、等「下好了」。
  @ObservationIgnored private var loadTask: Task<Void, Never>?

  init(target: MediaTarget, session: Session, chatId: Int64) {
    self.target = target
    self.session = session
    self.chatId = chatId
  }

  @discardableResult
  func start() -> ImagePage {
    guard !started else { return self }
    started = true
    loadTask = Task { await load() }
    return self
  }

  func stop() {
    loadTask?.cancel()
    loadTask = nil
    // 还没加载完的，下次出现时可以重新开始。
    if original == nil, !originalFailed { started = false }
  }

  private func load() async {
    let media = target.media
    let placeholder = media.previewSha256.isEmpty ? media.thumbSha256 : media.previewSha256
    if !placeholder.isEmpty, let file = try? await session.media.file(for: placeholder, chatId: chatId) {
      image = await Self.decode(file)
    }
    // 原图：服务端还在下载就等它推「下好了」（先登记再请求，不会漏）；没等到（断线）再问一次兜底。
    // 只有确实拿不到（过期、失败）才提示。
    let watch: MediaReady.Watch?
    if let f = target.forward {
      let key = f.path.map(String.init).joined(separator: ".")
      let (chatId, ord) = (target.chatId, media.ord)
      watch = MediaReady.shared.watch { e in
        !e.thumb && e.chatID == chatId && e.seq == f.seq && e.forwardPath == key && Int(e.node) == f.node && e.ord == ord
      }
    } else {
      watch = target.seq > 0 ? MediaReady.shared.watch(chatId: target.chatId, seq: target.seq, ord: media.ord, thumb: false) : nil
    }
    var found: (String, URL)?
    for attempt in 0..<6 {
      if Task.isCancelled { return }
      switch await originalSha() {
      case .ready(let sha):
        if let file = try? await session.media.file(for: sha, chatId: chatId) {
          found = (sha, file)
        } else if attempt >= 2 {
          fail()
          return
        }
      case .gone:
        fail()
        return
      case .waiting:
        if let event = await watch?.next() {
          if event.state != "stored" {
            fail()
            return
          }
          if let file = try? await session.media.file(for: event.sha256, chatId: chatId) { found = (event.sha256, file) }
        }
      }
      if found != nil { break }
    }
    guard let (sha, file) = found else {
      fail()
      return
    }
    if let full = await Self.decode(file), !Task.isCancelled { image = full }
    guard !Task.isCancelled else { return }
    original = (sha, file)
  }

  /// 被 stop() 取消的那一轮不算拿不到：下次出现时重新加载。
  private func fail() {
    if !Task.isCancelled { originalFailed = true }
  }

  enum OriginalState {
    case ready(String)
    /// 服务端还在下载（或这次请求出错了），等会儿再问。
    case waiting
    /// 过期、失败，QQ 上也拿不到了。
    case gone
  }

  /// 原图的 sha256：服务端有（或能从 QQ 拉回）就直接用；从没下过的先让服务端当场从 QQ 拉。
  private func originalSha() async -> OriginalState {
    let media = target.media
    if !media.sha256.isEmpty { return .ready(media.sha256) }
    var ref = Qqbridge_V1_MediaRef()
    ref.chatID = target.chatId
    ref.ord = media.ord
    if let f = target.forward {
      // 合并转发里的照片：原图按需，按层、节点要。
      ref.seq = f.seq
      ref.forward.path = f.path
      ref.forward.node = Int32(f.node)
    } else {
      guard target.seq > 0 else { return .gone }
      ref.seq = target.seq
    }
    var req = Qqbridge_V1_RequestMediaRequest()
    req.refs = [ref]
    req.original = true
    guard let res = try? await session.api.media.requestMedia(request: req, headers: session.api.headers).get(), let got = res.media.first else {
      return .waiting
    }
    if got.state == .stored, !got.sha256.isEmpty { return .ready(got.sha256) }
    switch got.state {
    case .expired, .failed, .skipped: return .gone
    default: return .waiting
    }
  }

  /// 服务端正在从 QQ 下原图的进度（点开才下的原图；没在下时为 nil）。
  var serverProgress: MediaProgress.Value? {
    let forward = target.forward.map { (path: $0.path.map(String.init).joined(separator: "."), node: Int32($0.node)) }
    return MediaProgress.shared.value(chatId: target.chatId, seq: target.forward?.seq ?? target.seq, ord: target.media.ord, forward: forward)
  }

  nonisolated static func decode(_ file: URL) async -> UIImage? {
    await Task.detached(priority: .userInitiated) {
      if let moving = ImageDecoder.animated(file, maxPixel: 2048) { return moving }
      // 超大图缩到 4096 以内再显示，避免占满内存。
      return ImageDecoder.downsampled(file, maxPixel: 4096)
    }.value
  }
}

/// 全屏的一页：整块屏幕都能缩放、拖动；没放大时往下拖关闭。
struct ImagePageView: View {
  let page: ImagePage
  let onTap: () -> Void
  let onDrag: (CGFloat) -> Void
  let onDismiss: () -> Void

  var body: some View {
    ZStack {
      if let image = page.image {
        ZoomableImage(image: image, onTap: onTap, onDrag: onDrag, onDismiss: onDismiss)
      }
      if page.original == nil, !page.originalFailed {
        if let progress = page.serverProgress {
          // 服务端在从 QQ 下原图：进度环和已下大小。
          VideoFetchProgress(fetching: true, value: progress)
            .padding(14)
            .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 16))
        } else {
          ProgressView().tint(.white).controlSize(.large)
        }
      }
    }
    .onAppear { page.start() }
  }
}
