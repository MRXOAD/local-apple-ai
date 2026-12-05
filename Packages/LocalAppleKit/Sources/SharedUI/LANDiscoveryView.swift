#if canImport(SwiftUI) && canImport(Network) && canImport(dnssd) && !os(watchOS)
  import CompanionSyncKit
  import SwiftUI

  public struct LANDiscoveryView: View {
    private let workspace: ChatWorkspace
    @SwiftUIState private var discovery = LANEndpointDiscovery()
    @SwiftUIState private var selection: LANEndpointDiscovery.Service?
    @SwiftUIState private var resolvedURL: URL?
    @SwiftUIState private var showEndpoint = false
    @SwiftUIState private var error: String?

    public init(workspace: ChatWorkspace) { self.workspace = workspace }

    public var body: some View {
      List {
        if discovery.services.isEmpty && discovery.issues.isEmpty {
          ProgressView("Looking for Bonjour servers")
        }
        ForEach(discovery.services) { service in
          Button {
            selection = service
          } label: {
            VStack(alignment: .leading) {
              Text(service.name)
              Text(service.type).font(.caption).foregroundStyle(.secondary)
            }
          }
          .disabled(selection != nil)
        }
        ForEach(discovery.issues.keys.sorted(), id: \.self) { type in
          if let issue = discovery.issues[type] {
            Label("\(type): \(issue)", systemImage: "exclamationmark.circle")
            if discovery.canRetry(type: type) {
              Button("Retry \(type)") { discovery.retry(type: type) }
            }
          }
        }
        if let error { Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.red) }
        NavigationLink("Enter a server URL") {
          EndpointSettingsView(workspace: workspace, tier: .lan)
        }
      }
      .navigationTitle("LAN servers")
      .onAppear { discovery.start() }
      .onDisappear {
        selection = nil
        discovery.stop()
      }
      .task(id: selection) {
        guard let selection else { return }
        error = nil
        do {
          let url = try await discovery.resolve(selection)
          guard !Task.isCancelled, self.selection == selection else { return }
          resolvedURL = url
          self.selection = nil
          showEndpoint = true
        } catch {
          guard self.selection == selection else { return }
          self.selection = nil
          if !Task.isCancelled, !(error is CancellationError) {
            self.error = error.localizedDescription
          }
        }
      }
      .navigationDestination(isPresented: $showEndpoint) {
        if let resolvedURL {
          EndpointSettingsView(workspace: workspace, tier: .lan, discoveredURL: resolvedURL)
        }
      }
    }
  }
#endif
