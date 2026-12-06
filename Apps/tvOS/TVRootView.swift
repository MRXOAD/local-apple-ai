import SharedUI
import SwiftUI

struct TVRootView: View {
  let workspace: ChatWorkspace

  var body: some View {
    NavigationStack {
      HStack(alignment: .top, spacing: 48) {
        ScrollView {
          ChatTranscriptView(chat: workspace.chat, compact: true)
            .padding(24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.regularMaterial, in: .rect(cornerRadius: 28))
        .focusSection()

        ScrollView {
          VStack(alignment: .leading, spacing: 22) {
            if let route = workspace.chat.routeDecision {
              RouteBadgeView(decision: route, showsDetails: true)
            }
            if let usage = workspace.chat.tokenUsage { TokenUsageView(usage: usage) }
            ChatComposerView(chat: workspace.chat)
            RoutingPolicyPicker(chat: workspace.chat, platform: .tvOS)
            #if canImport(Network) && canImport(dnssd)
              NavigationLink("Discover LAN servers") { LANDiscoveryView(workspace: workspace) }
            #endif
            NavigationLink("Providers") { ProviderSettingsView(workspace: workspace) }
            Button("New chat", action: workspace.chat.newConversation).disabled(
              workspace.chat.isGenerating)
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(24)
        }
        .frame(width: 520, alignment: .leading)
        .background(.regularMaterial, in: .rect(cornerRadius: 28))
        .focusSection()
      }
      .padding(.horizontal, 44)
      .padding(.bottom, 24)
      .navigationTitle("LocalAppleAI")
    }
  }
}
