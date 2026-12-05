import SharedUI
import SwiftUI

struct MacRootView: View {
  let workspace: ChatWorkspace

  var body: some View {
    NavigationSplitView {
      ConversationListView(chat: workspace.chat)
        .navigationSplitViewColumnWidth(min: 150, ideal: 190, max: 260)
        .toolbar {
          Button(
            "New chat", systemImage: "square.and.pencil", action: workspace.chat.newConversation
          )
          .disabled(workspace.chat.isGenerating)
        }
    } content: {
      ChatPanelView(chat: workspace.chat)
        .navigationTitle("LocalAppleAI")
        .navigationSplitViewColumnWidth(min: 340, ideal: 520)
        .toolbar {
          RoutingPolicyPicker(chat: workspace.chat, platform: .macOS).pickerStyle(.menu)
          SettingsLink { Label("Providers", systemImage: "gearshape") }
        }
    } detail: {
      ScrollView {
        VStack(alignment: .leading, spacing: 18) {
          if let route = workspace.chat.routeDecision {
            GroupBox("Selected route") { RouteBadgeView(decision: route, showsDetails: true) }
          }
          if let usage = workspace.chat.tokenUsage {
            GroupBox("Token usage") { TokenUsageView(usage: usage) }
          }
          GroupBox("Local memory") {
            VStack(alignment: .leading, spacing: 10) {
              MemoryBudgetView(budget: workspace.memoryBudget, loadedModel: workspace.loadedModel)
              Button("Release local model") {
                Task { await workspace.releaseLocalModel(reason: .manual) }
              }
            }
          }
          GroupBox("Model catalog") { ModelCatalogView() }
        }
        .padding()
      }
      .navigationTitle("Inspector")
      .navigationSplitViewColumnWidth(min: 260, ideal: 315, max: 410)
      .task(id: workspace.chat.isGenerating) { await workspace.refreshLoadedModel() }
    }
  }
}
