import SharedUI
import SwiftUI

@main
struct LocalAppleAIwatchOSApp: App {
  @SwiftUIState private var workspace = ChatWorkspace(platform: .watchOS)

  var body: some Scene {
    WindowGroup {
      WatchRootView(workspace: workspace)
        .managesInferenceLifecycle(workspace)
    }
  }
}
