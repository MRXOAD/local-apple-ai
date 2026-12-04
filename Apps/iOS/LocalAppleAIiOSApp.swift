import SharedUI
import SwiftUI
import UIKit

@main
struct LocalAppleAIiOSApp: App {
  @SwiftUIState private var workspace = ChatWorkspace(
    platform: UIDevice.current.userInterfaceIdiom == .pad ? .iPadOS : .iOS)

  var body: some Scene {
    WindowGroup {
      AdaptiveRootView(workspace: workspace)
        .managesInferenceLifecycle(workspace)
    }
  }
}
