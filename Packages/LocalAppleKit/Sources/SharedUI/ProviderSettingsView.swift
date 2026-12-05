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
      .task { await workspace.prepare() }
    }
  }

  public struct EndpointSettingsView: View {
    private let workspace: ChatWorkspace
    private let tier: InferenceTier
    private let discoveredURL: URL?
    @SwiftUIState private var settings: EndpointSettings
    @SwiftUIState private var key = ""
    @SwiftUIState private var updateTask: Task<Void, Never>?
    @SwiftUIState private var error: String?
    @SwiftUIState private var saved = false

    public init(workspace: ChatWorkspace, tier: InferenceTier, discoveredURL: URL? = nil) {
      self.workspace = workspace
      self.tier = tier
      self.discoveredURL = discoveredURL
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
          if settings.sendsKeyOverHTTP(tier: tier) {
            Label(
              "Plain HTTP sends your API key unencrypted. Use HTTPS to protect it.",
              systemImage: "exclamationmark.triangle"
            )
            .foregroundStyle(.orange)
          }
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
      #if os(macOS)
        .formStyle(.grouped)
      #endif
      .disabled(updateTask != nil)
      .navigationTitle(tier.displayName)
      .onChange(of: workspace.endpointSettings[tier]) { old, new in
        if updateTask == nil { syncSettings(from: old, to: new) }
      }
      .onDisappear { updateTask?.cancel() }
    }

    private func save() {
      let input = settings
      let credential = key
      update {
        try await workspace.saveEndpoint(input, key: credential, tier: tier)
        saved = true
      }
    }

    private func remove() {
      update {
        try await workspace.removeEndpoint(tier)
        settings = EndpointSettings(tier: tier)
      }
    }

    private func update(_ operation: @escaping @MainActor () async throws -> Void) {
      guard updateTask == nil else { return }
      let baseline = workspace.endpointSettings[tier]
      error = nil
      saved = false
      updateTask = Task {
        defer {
          let latest = workspace.endpointSettings[tier]
          if baseline != latest, !saved { syncSettings(from: baseline, to: latest) }
          updateTask = nil
        }
        do {
          try await operation()
          key = ""
        } catch is CancellationError {
          return
        } catch {
          self.error = error.localizedDescription
        }
      }
    }

    private func syncSettings(from old: EndpointSettings?, to new: EndpointSettings?) {
      let defaults = EndpointSettings(tier: tier)
      let prior = old ?? defaults
      let latest = new ?? defaults
      if discoveredURL == nil, settings.baseURL == prior.baseURL {
        if settings.baseURL != latest.baseURL { key = "" }
        settings.baseURL = latest.baseURL
      }
      if settings.modelID == prior.modelID { settings.modelID = latest.modelID }
      if settings.style == prior.style { settings.style = latest.style }
      if settings.requiresAPIKey == prior.requiresAPIKey {
        settings.requiresAPIKey = latest.requiresAPIKey
        if !latest.requiresAPIKey { key = "" }
      }
    }
  }
#endif
