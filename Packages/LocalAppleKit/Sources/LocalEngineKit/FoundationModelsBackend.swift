import CoreKit

#if canImport(FoundationModels) && (os(iOS) || os(macOS))
  import FoundationModels
#endif

public actor FoundationModelsBackend: LocalInferenceBackend {
  public nonisolated let id = "apple-system"
  public nonisolated let displayName = "Apple System Model"
  public nonisolated let supportedPlatforms: Set<ApplePlatform> = [.iOS, .iPadOS, .macOS]
  public nonisolated let model: ModelDescriptor? = ModelCatalog.appleSystem

  private var generation: Task<Void, Error>?

  public init() {}

  public static var supportsCurrentOS: Bool {
    #if canImport(FoundationModels) && (os(iOS) || os(macOS))
      if #available(iOS 26.0, macOS 26.0, *) { return true }
    #endif
    return false
  }

  public var loadedModelID: String? { generation == nil ? nil : id }

  public func availability(for capability: DeviceCapability) -> ProviderAvailability {
    guard supportedPlatforms.contains(capability.platform), capability.supportsFoundationModels
    else {
      return .unavailable(
        reason: "Apple Foundation Models is unavailable on this device or OS version.")
    }
    return Self.systemAvailability()
  }

  public nonisolated func stream(_ request: InferenceRequest) -> InferenceStream {
    makeInferenceStream { continuation in
      try await self.run(request, into: continuation)
    }
  }

  public func unload(reason: UnloadReason) async {
    generation?.cancel()
    _ = await generation?.result
  }

  private static func systemAvailability() -> ProviderAvailability {
    #if canImport(FoundationModels) && (os(iOS) || os(macOS))
      if #available(iOS 26.0, macOS 26.0, *) {
        switch SystemLanguageModel.default.availability {
        case .available: return .available
        case .unavailable(.deviceNotEligible):
          return .unavailable(reason: "This device does not support Apple Intelligence.")
        case .unavailable(.appleIntelligenceNotEnabled):
          return .unavailable(reason: "Enable Apple Intelligence in Settings.")
        case .unavailable(.modelNotReady):
          return .unavailable(reason: "The Apple system model is not ready.")
        case .unavailable: return .unavailable(reason: "The Apple system model is unavailable.")
        }
      }
    #endif
    return .unavailable(
      reason: "The Apple system model needs iOS, iPadOS, or macOS 26 and the Foundation Models SDK."
    )
  }

  private func run(_ request: InferenceRequest, into continuation: InferenceStream.Continuation)
    async throws
  {
    try request.validate()
    if case .unavailable(let reason) = Self.systemAvailability() {
      throw InferenceError.providerUnavailable(id: id, reason: reason)
    }
    guard generation == nil else {
      throw InferenceError.providerUnavailable(
        id: id, reason: "The Apple system model is already generating.")
    }
    #if canImport(FoundationModels) && (os(iOS) || os(macOS))
      if #available(iOS 26.0, macOS 26.0, *) {
        let task = Task { try await Self.generate(request, into: continuation) }
        generation = task
        defer { generation = nil }
        try await withTaskCancellationHandler {
          try await task.value
        } onCancel: {
          task.cancel()
        }
        return
      }
    #endif
    throw InferenceError.providerUnavailable(
      id: id, reason: "The Foundation Models SDK is unavailable.")
  }

  #if canImport(FoundationModels) && (os(iOS) || os(macOS))
    @available(iOS 26.0, macOS 26.0, *)
    private static func generate(
      _ request: InferenceRequest,
      into continuation: InferenceStream.Continuation
    ) async throws {
      guard let prompt = request.messages.last?.content else {
        throw InferenceError.invalidRequest("Enter a prompt.")
      }
      let instructions = request.messages.filter { $0.role == .system }
      var entries: [Transcript.Entry] = []
      if !instructions.isEmpty {
        let segments = instructions.map { Transcript.Segment.text(.init(content: $0.content)) }
        entries.append(.instructions(.init(segments: segments, toolDefinitions: [])))
      }
      for message in request.messages.dropLast() {
        let segments: [Transcript.Segment] = [.text(.init(content: message.content))]
        switch message.role {
        case .system: break
        case .user: entries.append(.prompt(.init(segments: segments, options: GenerationOptions())))
        case .assistant: entries.append(.response(.init(assetIDs: [], segments: segments)))
        }
      }
      let session = LanguageModelSession(transcript: Transcript(entries: entries))
      var options = GenerationOptions()
      options.maximumResponseTokens = request.maxOutputTokens

      var previous = ""
      for try await snapshot in session.streamResponse(to: Prompt(prompt), options: options) {
        try Task.checkCancellation()
        guard snapshot.content.utf8.starts(with: previous.utf8) else {
          throw InferenceError.invalidResponse(
            "The Apple system model revised text already delivered to the stream.")
        }
        let delta = String(
          decoding: snapshot.content.utf8.dropFirst(previous.utf8.count), as: UTF8.self)
        if !delta.isEmpty { continuation.yield(.token(delta)) }
        previous = snapshot.content
      }
      try Task.checkCancellation()
      continuation.yield(.finished(.stop))
    }
  #endif
}
