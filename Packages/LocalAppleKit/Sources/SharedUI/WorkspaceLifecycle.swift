#if canImport(SwiftUI) && canImport(Security)
  import SwiftUI

  #if os(iOS) || os(tvOS)
    import UIKit
  #endif

  extension View {
    public func managesInferenceLifecycle(_ workspace: ChatWorkspace) -> some View {
      modifier(WorkspaceLifecycle(workspace: workspace))
    }
  }

  private struct WorkspaceLifecycle: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase
    let workspace: ChatWorkspace

    func body(content: Content) -> some View {
      content
        .task { await workspace.prepare() }
        .onChange(of: scenePhase) { _, phase in
          if phase == .background {
            Task { await workspace.releaseLocalModel(reason: .background) }
          } else if phase == .active {
            Task { await workspace.prepare() }
          }
        }
        #if os(iOS) || os(tvOS)
          .onReceive(
            NotificationCenter.default.publisher(
              for: UIApplication.didReceiveMemoryWarningNotification)
          ) { _ in
            Task { await workspace.releaseLocalModel(reason: .memoryPressure) }
          }
        #endif
    }
  }
#endif
