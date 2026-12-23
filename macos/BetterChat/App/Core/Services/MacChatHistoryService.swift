import QQBridgeKit
import QQBridgeProto

@MainActor
protocol MacChatHistoryService {
  func search(chatID: Int64, query: String, filter: MessageSearchFilter, before: Qqbridge_V1_SearchCursor?) async throws -> Qqbridge_V1_SearchMessagesResponse
}

struct MacSessionChatHistoryService: MacChatHistoryService {
  let session: Session

  func search(chatID: Int64, query: String, filter: MessageSearchFilter, before: Qqbridge_V1_SearchCursor?) async throws -> Qqbridge_V1_SearchMessagesResponse {
    let request = MessageSearchRequest.make(query: query, filter: filter, chatId: chatID, before: before, limit: 100)
    return try await session.api.messages.searchMessages(request: request, headers: session.api.headers).get()
  }
}
