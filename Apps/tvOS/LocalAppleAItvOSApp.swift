import SharedUI
import SwiftUI

@main
struct LocalAppleAItvOSApp: App {
  @SwiftUIState private var workspace = ChatWorkspace(platform: .tvOS)

  var body: some Scene {
    WindowGroup {
      TVRootView(workspace: workspace)
        .managesInferenceLifecycle(workspace)
    }
  }
}
