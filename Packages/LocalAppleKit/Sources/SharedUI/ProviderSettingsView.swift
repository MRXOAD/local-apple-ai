#if canImport(SwiftUI) && canImport(Security)
  import CloudProviderKit
  import CoreKit
  import SwiftUI

  public struct ProviderSettingsView: View {
    private let workspace: ChatWorkspace

    public init(workspace: ChatWorkspace) { self.workspace = workspace }

    public var body: some View {
      List {
        if let error = workspace.startupError {
          Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.red)
        }
        #if !os(watchOS)
          NavigationLink("Local network endpoint") {
            EndpointSettingsView(workspace: workspace, tier: .lan)
          }
          #if canImport(Network) && canImport(dnssd)
            NavigationLink("Discover LAN servers") { LANDiscoveryView(workspace: workspace) }
          #endif
        #endif
        NavigationLink("Cloud endpoint") {
          EndpointSettingsView(workspace: workspace, tier: .cloud)
        }
        #if os(watchOS)
          Section {
            Toggle(
              "Experimental watch-local",
              isOn: Binding(
                get: { workspace.capability.allowExperimentalWatchLocal },
                set: { value in workspace.setExperimentalWatchLocal(value) }
              ))
          } footer: {
            Text("Requires an installed watchOS backend.")
          }
        #endif
      }
      .navigationTitle("Providers")
    }
  }

  public struct EndpointSettingsView: View {
    private let workspace: ChatWorkspace
    private let tier: InferenceTier
    @SwiftUIState private var settings: EndpointSettings
    @SwiftUIState private var key = ""
    @SwiftUIState private var busy = false
    @SwiftUIState private var error: String?
    @SwiftUIState private var saved = false

    public init(workspace: ChatWorkspace, tier: InferenceTier, discoveredURL: URL? = nil) {
      self.workspace = workspace
      self.tier = tier
      var settings = workspace.endpointSettings[tier] ?? EndpointSettings(tier: tier)
      if let discoveredURL { settings.baseURL = discoveredURL.absoluteString }
      _settings = State(initialValue: settings)
    }

    public var body: some View {
      Form {
        Section {
          TextField("Base URL", text: $settings.baseURL)
            #if os(iOS) || os(tvOS) || os(watchOS)
              .textInputAutocapitalization(.never)
            #endif
            .autocorrectionDisabled()
          TextField("Model ID", text: $settings.modelID)
            #if os(iOS) || os(tvOS) || os(watchOS)
              .textInputAutocapitalization(.never)
            #endif
            .autocorrectionDisabled()
          Picker("API", selection: $settings.style) {
            ForEach(OpenAIAPIStyle.allCases) { style in Text(style.displayName).tag(style) }
          }
          Toggle("Require API key", isOn: $settings.requiresAPIKey)
          if settings.requiresAPIKey { SecureField("API key", text: $key) }
        }
        Button("Save endpoint", action: save)
        if workspace.endpointSettings[tier] != nil {
          Button("Remove endpoint", role: .destructive, action: remove)
        }
        if let error {
          Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.red)
        } else if saved {
          Label("Endpoint saved", systemImage: "checkmark.circle")
        }
      }
      .disabled(busy)
      .navigationTitle(tier.displayName)
    }

    private func save() {
      busy = true
      error = nil
      saved = false
      Task {
        defer { busy = false }
        do {
          try await workspace.saveEndpoint(settings, key: key, tier: tier)
          key = ""
          saved = true
        } catch {
          self.error = error.localizedDescription
        }
      }
    }

    private func remove() {
      busy = true
      error = nil
      saved = false
      Task {
        defer { busy = false }
        do {
          try await workspace.removeEndpoint(tier)
          settings = EndpointSettings(tier: tier)
          key = ""
        } catch {
          self.error = error.localizedDescription
        }
      }
    }
  }
#endif
