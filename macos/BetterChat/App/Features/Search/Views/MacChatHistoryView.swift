import QQBridgeKit
import QQBridgeProto
import SwiftUI

/// 当前会话的搜索是右栏子页面；搜索框属于内容区，不依赖被隐藏的 iPad 导航栏。
struct MacChatHistoryView: View {
  let session: Session
  @Environment(AppModel.self) private var model
  @State private var viewModel: MacChatHistoryViewModel
  @State private var focusRequest = UUID()
  /// 结果里的语音共用一个播放器，离开页面时停掉；没有缩略图的媒体攒一起向服务端要。
  @State private var voice = VoicePlayer()
  @State private var requester = MediaRequester()

  init(session: Session, chatId: Int64) {
    self.session = session
    let viewModel = MacChatHistoryViewModel(chatID: chatId, service: MacSessionChatHistoryService(session: session))
    viewModel.history = SearchHistory.shared
    _viewModel = State(initialValue: viewModel)
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 10) {
        MacSidebarSearchField(text: Binding(get: { viewModel.query }, set: { viewModel.updateQuery($0) }),
                              prompt: "搜索这个会话的聊天记录", focusRequest: focusRequest, hasResults: false,
                              identifier: "mac.chat.history.search", submit: { viewModel.search() }, focusResults: { false })
          .frame(height: MacMetrics.searchFieldHeight)
        Button("搜索") { viewModel.search() }
          .disabled(!viewModel.canSearch || viewModel.isSearching)
      }
      .padding([.horizontal, .top], 12)
      // 筛选条自带上下 6：搜索框下只留 4，上下看起来一样宽（2026-11-08 用户反馈筛选离搜索框太远）。
      .padding(.bottom, 4)
      SearchFilterBar(filter: Binding(get: { viewModel.filter }, set: { viewModel.updateFilter($0) }),
                      scope: .chat(viewModel.chatID), session: session)
        .padding(.horizontal, -4)
        .padding(.bottom, 4)
      Divider()
      List {
        if showsRecent {
          RecentSearchesSection(history: SearchHistory.shared, key: .chat(viewModel.chatID)) { viewModel.restore($0) }
        }
        ForEach(viewModel.results, id: \.searchKey) { message in
          // 点媒体在独立窗口看 / 播语音，点其他地方跳到消息（2026-12-22 用户要求）；
          // 所以不再整行一个 Button，媒体自己是按钮（MessageBlockAction），行用点按手势。
          VStack(alignment: .leading, spacing: 4) {
            HStack {
              Text(senderName(message)).font(.caption.bold())
              Spacer()
              Text(Format.chatTime(message.time)).font(.caption2).foregroundStyle(.secondary)
            }
            if !SearchResultMedia.isMediaOnly(message) {
              Text(highlighted(Format.preview(message))).font(.subheadline).lineLimit(4)
            }
            if !SearchResultMedia.items(message).isEmpty {
              SearchResultMedia(message: message, session: session, voice: voice, requester: requester)
            }
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.vertical, 4)
          .modifier(SearchResultTap(label: "跳到这条消息") { model.openMessage(chatId: viewModel.chatID, seq: message.seq) })
          .help("跳到这条消息")
        }
        if viewModel.next != nil {
          VStack(alignment: .leading, spacing: 8) {
            if let error = viewModel.moreError { Text(error).foregroundStyle(.secondary) }
            if viewModel.isLoadingMore {
              ProgressView("正在加载更多…")
            } else {
              Button(viewModel.moreError == nil ? "加载更多" : "重试加载更多") { viewModel.loadMore() }
            }
          }
          .padding(.vertical, 8)
        }
      }
      .listStyle(.plain)
      .overlay { status }
    }
    .navigationTitle("查找聊天记录")
    .navigationBarTitleDisplayMode(.inline)
    .onAppear { focusRequest = UUID() }
    .onDisappear { viewModel.cancel(); voice.stop() }
  }

  @ViewBuilder private var status: some View {
    if viewModel.isSearching {
      ProgressView("正在查找…")
    } else if let error = viewModel.error {
      ContentUnavailableView {
        Label("查找失败", systemImage: "exclamationmark.triangle")
      } description: { Text(error) } actions: {
        Button("重试") { viewModel.search() }
      }
    } else if let term = viewModel.searched, viewModel.results.isEmpty {
      if term.isEmpty { ContentUnavailableView("没有符合筛选的消息", systemImage: "line.3.horizontal.decrease.circle") }
      else { ContentUnavailableView.search(text: term) }
    } else if viewModel.searched == nil, !showsRecent || SearchHistory.shared.entries(.chat(viewModel.chatID)).isEmpty {
      ContentUnavailableView("查找这个会话的消息", systemImage: "magnifyingglass")
    }
  }

  /// 还没搜、搜索框是空的：列出这个会话的最近搜索。
  private var showsRecent: Bool {
    viewModel.query.isEmpty && viewModel.filter.isEmpty && viewModel.searched == nil && !viewModel.isSearching
  }

  /// 和 iOS 同一套发送人规则（灰条显示「提示」，C-12）。
  private func senderName(_ message: Qqbridge_V1_Message) -> String {
    MessageSearchPager.senderName(message, session: session)
  }

  private func highlighted(_ text: String) -> AttributedString {
    SearchHighlight.apply(text, query: viewModel.searched, font: .subheadline.bold())
  }
}
