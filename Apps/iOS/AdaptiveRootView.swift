import SharedUI
import SwiftUI

struct AdaptiveRootView: View {
  @Environment(\.horizontalSizeClass) private var sizeClass
  let workspace: ChatWorkspace
  @SwiftUIState private var showSettings = false
  @SwiftUIState private var showChats = false

  var body: some View {
    Group {
      if sizeClass == .regular {
        NavigationSplitView {
          ConversationListView(chat: workspace.chat)
            .toolbar { newChat }
        } detail: {
          chat
        }
      } else {
        NavigationStack {
          chat
            .toolbar {
              ToolbarItem(placement: .topBarLeading) {
                Button("Chats", systemImage: "sidebar.left") { showChats = true }
              }
              newChat
            }
        }
      }
    }
    .sheet(isPresented: $showSettings) {
      NavigationStack {
        ProviderSettingsView(workspace: workspace)
          .toolbar { Button("Done") { showSettings = false } }
      }
    }
    .sheet(isPresented: $showChats) {
      NavigationStack {
        List(workspace.chat.conversations) { conversation in
          Button(conversation.title) {
            workspace.chat.selectConversation(conversation.id)
            showChats = false
          }
        }
        .disabled(workspace.chat.isGenerating)
        .navigationTitle("Chats")
        .toolbar { Button("Done") { showChats = false } }
      }
    }
  }

  private var chat: some View {
    ChatPanelView(chat: workspace.chat)
      .navigationTitle("LocalAppleAI")
      .toolbar {
        ToolbarItem(placement: .principal) {
          RoutingPolicyPicker(chat: workspace.chat, platform: workspace.platform).pickerStyle(.menu)
        }
        ToolbarItem(placement: .topBarTrailing) {
          Button("Providers", systemImage: "gearshape") { showSettings = true }
        }
      }
  }

  private var newChat: some ToolbarContent {
    ToolbarItem(placement: .topBarTrailing) {
      Button("New chat", systemImage: "square.and.pencil", action: workspace.chat.newConversation)
        .disabled(workspace.chat.isGenerating)
    }
  }
}
