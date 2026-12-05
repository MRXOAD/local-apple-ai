import SharedUI
import SwiftUI

struct WatchRootView: View {
  let workspace: ChatWorkspace

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(alignment: .leading, spacing: 8) {
          ChatComposerView(chat: workspace.chat)
          RoutingPolicyPicker(chat: workspace.chat, platform: .watchOS)
          if let route = workspace.chat.routeDecision { RouteBadgeView(decision: route) }
          ChatTranscriptView(chat: workspace.chat, compact: true)
          if let usage = workspace.chat.tokenUsage { TokenUsageView(usage: usage) }
          NavigationLink("Providers") { ProviderSettingsView(workspace: workspace) }
          if !workspace.chat.messages.isEmpty {
            Button("New chat", action: workspace.chat.newConversation)
              .disabled(workspace.chat.isGenerating)
          }
        }
        .padding(.horizontal, 4)
      }
      .navigationTitle("LocalAppleAI")
    }
  }
}
