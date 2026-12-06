#if canImport(SwiftUI)
  import CoreKit
  import SwiftUI

  /// Selects the SwiftUI property wrapper when Command Line Tools lacks the `@State` macro plugin.
  public typealias SwiftUIState<Value> = SwiftUI.State<Value>

  public struct RouteBadgeView: View {
    public let decision: RoutingDecision
    public var showsDetails: Bool

    public init(decision: RoutingDecision, showsDetails: Bool = false) {
      self.decision = decision
      self.showsDetails = showsDetails
    }

    public var body: some View {
      VStack(alignment: .leading, spacing: 6) {
        Label(decision.provider.tier.displayName, systemImage: tierImage)
          .font(.caption.weight(.semibold))
          .padding(.horizontal, 10)
          .padding(.vertical, 5)
          .background(.tint.opacity(0.14), in: Capsule())
          .accessibilityHint(decision.provider.displayName)
        if showsDetails {
          Text(decision.provider.displayName).font(.subheadline)
          Text(decision.reason).font(.caption).foregroundStyle(.secondary)
          ForEach(Array(decision.fallbackTrace.enumerated()), id: \.offset) { entry in
            Text("\(entry.element.providerID) · \(entry.element.reason)")
              .font(.caption)
              .foregroundStyle(.secondary)
          }
        }
      }
    }

    private var tierImage: String {
      switch decision.provider.tier {
      case .onDevice: "cpu"
      case .companion: "iphone"
      case .lan: "network"
      case .cloud: "cloud"
      }
    }
  }

  public struct MessageBubbleView: View {
    public let message: ChatMessage
    #if os(tvOS)
      @FocusState private var focused: Bool
    #endif

    public init(message: ChatMessage) { self.message = message }

    public var body: some View {
      VStack(alignment: .leading, spacing: 6) {
        Text(message.role == .user ? "You" : "Assistant")
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)
        #if !os(watchOS) && !os(tvOS)
          if let reasoning = message.reasoning, !reasoning.isEmpty {
            DisclosureGroup("Reasoning") {
              Text(verbatim: reasoning).font(.callout).textSelection(.enabled)
            }
          }
          Text(verbatim: message.content).textSelection(.enabled)
        #else
          Text(verbatim: message.content)
        #endif
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding()
      .background(
        message.role == .user ? Color.accentColor.opacity(0.12) : Color.secondary.opacity(0.1),
        in: .rect(cornerRadius: 16)
      )
      #if os(tvOS)
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .overlay {
          RoundedRectangle(cornerRadius: 16)
          .strokeBorder(Color.accentColor.opacity(focused ? 0.65 : 0), lineWidth: 2)
        }
      #endif
    }
  }

  public struct ChatComposerView: View {
    @Bindable private var chat: ChatViewModel

    public init(chat: ChatViewModel) { self.chat = chat }

    public var body: some View {
      #if os(watchOS) || os(tvOS)
        VStack(alignment: .leading, spacing: 8) {
          field
          actions
        }
      #else
        HStack(alignment: .bottom, spacing: 8) {
          field
          actions
        }
      #endif
    }

    private var field: some View {
      #if os(watchOS) || os(tvOS)
        TextField("Dictate or type a message", text: $chat.draft)
          .submitLabel(.send)
          .onSubmit { chat.send() }
          .disabled(chat.isGenerating)
      #else
        TextField("Message", text: $chat.draft, axis: .vertical)
          .lineLimit(1...5)
          .textFieldStyle(.roundedBorder)
          .onSubmit { chat.send() }
          .disabled(chat.isGenerating)
      #endif
    }

    private var actions: some View {
      Group {
        if chat.isGenerating {
          Button("Stop", systemImage: "stop.circle", action: chat.cancel)
        } else {
          Button("Send", systemImage: "arrow.up.circle", action: chat.send)
            .disabled(!chat.canSend)
            #if os(macOS)
              .keyboardShortcut(.return, modifiers: .command)
            #endif
        }
      }
      .buttonStyle(.borderedProminent)
    }
  }

  public struct RoutingPolicyPicker: View {
    @Bindable private var chat: ChatViewModel
    private let platform: ApplePlatform

    public init(chat: ChatViewModel, platform: ApplePlatform) {
      self.chat = chat
      self.platform = platform
    }

    public var body: some View {
      Picker("Routing", selection: $chat.policy) {
        Text(platform == .watchOS ? "iPhone first" : "Prefer local").tag(RoutingPolicy.preferLocal)
        Text("Local only").tag(RoutingPolicy.localOnly)
        if platform != .watchOS { Text("Prefer LAN").tag(RoutingPolicy.preferLAN) }
        Text("Cloud only").tag(RoutingPolicy.cloudOnly)
        ForEach(chat.providerChoices) { provider in
          Text(provider.name).tag(RoutingPolicy.explicit(provider.id))
        }
      }
      .disabled(chat.isGenerating)
    }
  }

  public struct ChatTranscriptView: View {
    public let chat: ChatViewModel
    public var compact: Bool

    public init(chat: ChatViewModel, compact: Bool = false) {
      self.chat = chat
      self.compact = compact
    }

    public var body: some View {
      let messages = compact ? Array(chat.messages.suffix(2)) : chat.messages
      VStack(alignment: .leading, spacing: 10) {
        if messages.isEmpty {
          Text(compact ? "Ask a question" : "Start a conversation")
            .foregroundStyle(.secondary)
        }
        ForEach(messages) { message in
          bubble(for: message)
        }
        if let error = chat.errorMessage {
          Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.red).font(.callout)
        } else if chat.finishReason == .length {
          Text("Output limit reached").foregroundStyle(.secondary).font(.caption)
        } else if chat.finishReason == .contentFilter {
          Text("The provider stopped for content filtering").foregroundStyle(.secondary).font(
            .caption)
        } else if chat.finishReason == .toolCalls {
          Text("The provider requested a tool call. This app supports text replies.")
            .foregroundStyle(.secondary).font(.caption)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func bubble(for message: ChatMessage) -> some View {
      let pending = chat.isGenerating && message.id == chat.messages.last?.id
      #if os(tvOS) || os(watchOS)
        if message.content.isEmpty {
          if pending {
            ProgressView().accessibilityLabel("Waiting for a reply")
          } else {
            Text("No text reply").font(.caption).foregroundStyle(.secondary)
          }
        } else {
          MessageBubbleView(message: message)
        }
      #else
        if pending && message.content.isEmpty && message.reasoning?.isEmpty != false {
          ProgressView().accessibilityLabel("Waiting for a reply")
        } else {
          MessageBubbleView(message: message)
        }
      #endif
    }
  }

  #if os(macOS) || os(iOS)
    public struct ChatPanelView: View {
      public let chat: ChatViewModel

      public init(chat: ChatViewModel) { self.chat = chat }

      public var body: some View {
        ScrollViewReader { proxy in
          ScrollView {
            ChatTranscriptView(chat: chat)
              .padding()
            Color.clear.frame(height: 0).id("chat-end")
          }
          #if os(iOS)
            .scrollDismissesKeyboard(.interactively)
          #endif
          .onChange(of: chat.messages.last?.content) { _, _ in
            proxy.scrollTo("chat-end", anchor: .bottom)
          }
        }
        .safeAreaInset(edge: .bottom) {
          VStack(alignment: .leading, spacing: 8) {
            if let decision = chat.routeDecision { RouteBadgeView(decision: decision) }
            #if os(iOS)
              if let usage = chat.tokenUsage { TokenUsageView(usage: usage) }
            #endif
            ChatComposerView(chat: chat)
          }
          .padding()
          .background(.regularMaterial)
        }
      }
    }

    public struct ConversationListView: View {
      public let chat: ChatViewModel

      public init(chat: ChatViewModel) { self.chat = chat }

      public var body: some View {
        List(
          selection: Binding<UUID?>(
            get: { chat.selectedConversationID },
            set: { if let id = $0 { chat.selectConversation(id) } }
          )
        ) {
          ForEach(chat.conversations) { conversation in
            Text(verbatim: conversation.title).lineLimit(1).tag(conversation.id)
          }
        }
        .disabled(chat.isGenerating)
        .navigationTitle("Chats")
      }
    }
  #endif
#endif
