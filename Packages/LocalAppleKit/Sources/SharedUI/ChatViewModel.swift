import CoreKit
import Foundation
import Observation

@MainActor
@Observable
public final class ChatViewModel {
  private var providers: [any LLMProvider] = []
  private var capability: DeviceCapability
  @ObservationIgnored private var streamTask: Task<Void, Never>?

  public private(set) var conversations: [Conversation]
  public private(set) var selectedConversationID: UUID
  public private(set) var routeDecision: RoutingDecision?
  public private(set) var errorMessage: String?
  public private(set) var finishReason: FinishReason?
  public private(set) var isGenerating = false

  public var draft = ""
  public var policy: RoutingPolicy

  public init(capability: DeviceCapability, policy: RoutingPolicy = .preferLocal) {
    let initial = Conversation()
    conversations = [initial]
    selectedConversationID = initial.id
    self.capability = capability
    self.policy = policy
  }

  public var messages: [ChatMessage] {
    conversations.first(where: { $0.id == selectedConversationID })?.messages ?? []
  }

  public var canSend: Bool {
    !isGenerating && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  public struct ProviderChoice: Identifiable, Sendable {
    public let id: String
    public let name: String
  }

  public var providerChoices: [ProviderChoice] {
    providers.map { ProviderChoice(id: $0.id, name: $0.displayName) }
  }

  public func configure(providers: [any LLMProvider], capability: DeviceCapability) {
    self.providers = providers
    self.capability = capability
    if case .explicit(let id) = policy, !providers.contains(where: { $0.id == id }) {
      policy = capability.platform == .tvOS ? .preferLAN : .preferLocal
    }
  }

  public func newConversation() {
    guard !isGenerating else { return }
    let conversation = Conversation()
    conversations.insert(conversation, at: 0)
    selectConversation(conversation.id)
  }

  public func selectConversation(_ id: UUID) {
    guard !isGenerating, selectedConversationID != id,
      conversations.contains(where: { $0.id == id })
    else {
      return
    }
    selectedConversationID = id
    draft = ""
    routeDecision = nil
    errorMessage = nil
    finishReason = nil
  }

  public func send() {
    guard canSend,
      let conversation = conversations.firstIndex(where: { $0.id == selectedConversationID })
    else {
      return
    }
    let prompt = draft.trimmingCharacters(in: .whitespacesAndNewlines)
    let userMessage = ChatMessage(role: .user, content: prompt)
    let reply = ChatMessage(role: .assistant, content: "")
    if conversations[conversation].messages.isEmpty {
      conversations[conversation].title = String(prompt.prefix(42))
    }
    conversations[conversation].messages.append(contentsOf: [userMessage, reply])
    let replyIndex = conversations[conversation].messages.count - 1
    let history = conversations[conversation].messages.dropLast().filter { !$0.content.isEmpty }
    let request = InferenceRequest(
      messages: history, maxOutputTokens: capability.platform == .watchOS ? 256 : nil)
    let router = InferenceRouter(providers: providers)
    let policy = policy
    let capability = capability

    draft = ""
    routeDecision = nil
    errorMessage = nil
    finishReason = nil
    isGenerating = true

    streamTask = Task { [weak self] in
      defer { self?.endTurn(conversation: conversation, replyIndex: replyIndex, prompt: prompt) }
      do {
        let decision = try await router.route(request, policy: policy, capability: capability)
        try Task.checkCancellation()
        self?.routeDecision = decision
        for try await event in decision.provider.stream(request) {
          try Task.checkCancellation()
          self?.apply(event, conversation: conversation, replyIndex: replyIndex)
        }
      } catch is CancellationError {
        return
      } catch {
        if !Task.isCancelled { self?.errorMessage = error.localizedDescription }
      }
    }
  }

  public func cancel() { streamTask?.cancel() }

  private func apply(_ event: InferenceStreamEvent, conversation: Int, replyIndex: Int) {
    switch event {
    case .token(let text): conversations[conversation].messages[replyIndex].content += text
    case .reasoning(let text):
      var reasoning = conversations[conversation].messages[replyIndex].reasoning ?? ""
      reasoning += text
      conversations[conversation].messages[replyIndex].reasoning = reasoning
    case .usage: break
    case .finished(let reason): finishReason = reason
    }
  }

  private func endTurn(conversation: Int, replyIndex: Int, prompt: String) {
    if conversations[conversation].messages[replyIndex].content.isEmpty {
      conversations[conversation].messages.removeLast(2)
      draft = prompt
      if conversations[conversation].messages.isEmpty {
        conversations[conversation].title = "New chat"
      }
    }
    isGenerating = false
    streamTask = nil
  }
}
