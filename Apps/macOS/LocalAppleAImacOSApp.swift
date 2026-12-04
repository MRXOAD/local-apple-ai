import SharedUI
import SwiftUI

@main
struct LocalAppleAImacOSApp: App {
  @SwiftUIState private var workspace = ChatWorkspace(platform: .macOS)

  var body: some Scene {
    WindowGroup {
      MacRootView(workspace: workspace)
        .managesInferenceLifecycle(workspace)
    }
    .defaultSize(width: 1_080, height: 680)
    .commands {
      CommandGroup(replacing: .newItem) {
        Button("New Chat", action: workspace.chat.newConversation)
          .keyboardShortcut("n", modifiers: .command)
          .disabled(workspace.chat.isGenerating)
      }
    }

    Settings {
      NavigationStack { ProviderSettingsView(workspace: workspace) }
        .frame(minWidth: 440, minHeight: 360)
    }
  }
}
