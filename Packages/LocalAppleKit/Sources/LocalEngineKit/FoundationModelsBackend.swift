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
      guard let lastMessage = request.messages.last else {
        throw InferenceError.invalidRequest("Enter a prompt.")
      }
      let model = SystemLanguageModel.default
      var systemWindow = ModelCatalog.appleSystem.recommendedContextLength
      #if compiler(>=6.3)
        if #available(iOS 26.4, macOS 26.4, *) { systemWindow = model.contextSize }
      #endif
      let context = min(request.contextLength ?? systemWindow, systemWindow)
      let output = request.maxOutputTokens ?? min(512, max(1, context / 4))
      guard output < context else { throw contextError }
      let inputLimit = context - output

      let instructions = request.messages.filter { $0.role == .system }
      var instructionEntries: [Transcript.Entry] = []
      if !instructions.isEmpty {
        let segments = instructions.map { Transcript.Segment.text(.init(content: $0.content)) }
        instructionEntries.append(.instructions(.init(segments: segments, toolDefinitions: [])))
      }
      let history = request.messages.dropLast().filter { $0.role != .system }
      let userStarts = history.indices.filter { history[$0].role == .user }
      var first = 0
      var end = userStarts.count
      var entries = instructionEntries
      let lastEntry = transcriptEntry(lastMessage)
      guard
        try await fits(
          entries + [lastEntry], model: model, limit: inputLimit,
          messages: instructions + [lastMessage])
      else { throw contextError }
      while first < end {
        try Task.checkCancellation()
        let middle = first + (end - first) / 2
        let suffix = history[userStarts[middle]...]
        let candidate = instructionEntries + suffix.map(transcriptEntry)
        if try await fits(
          candidate + [lastEntry], model: model, limit: inputLimit,
          messages: instructions + suffix + [lastMessage])
        {
          entries = candidate
          end = middle
        } else {
          first = middle + 1
        }
      }
      let session = LanguageModelSession(model: model, transcript: Transcript(entries: entries))
      var options = GenerationOptions()
      options.maximumResponseTokens = output

      var previous = ""
      do {
        for try await snapshot in session.streamResponse(
          to: Prompt(lastMessage.content), options: options)
        {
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
      } catch {
        #if compiler(>=6.4)
          if #available(iOS 27.0, macOS 27.0, *) {
            if case .contextSizeExceeded? = error as? LanguageModelError { throw contextError }
            throw error
          }
        #endif
        if isLegacyContextError(error) { throw contextError }
        throw error
      }
      try Task.checkCancellation()
      continuation.yield(.finished(.stop))
    }

    private static var contextError: InferenceError {
      .invalidRequest(
        "The Apple system model’s context is full. Shorten your message, start a new chat, or lower the output limit."
      )
    }

    @available(iOS 26.0, macOS 26.0, *)
    @available(iOS, obsoleted: 27.0)
    @available(macOS, obsoleted: 27.0)
    private static func isLegacyContextError(_ error: any Error) -> Bool {
      if case .exceededContextWindowSize? = error as? LanguageModelSession.GenerationError {
        return true
      }
      return false
    }

    @available(iOS 26.0, macOS 26.0, *)
    private static func transcriptEntry(_ message: ChatMessage) -> Transcript.Entry {
      let segments: [Transcript.Segment] = [.text(.init(content: message.content))]
      if message.role == .assistant {
        return .response(.init(assetIDs: [], segments: segments))
      }
      return .prompt(.init(segments: segments, options: GenerationOptions()))
    }

    @available(iOS 26.0, macOS 26.0, *)
    private static func fits(
      _ entries: [Transcript.Entry], model: SystemLanguageModel, limit: Int,
      messages: [ChatMessage]
    ) async throws -> Bool {
      #if compiler(>=6.3)
        if #available(iOS 26.4, macOS 26.4, *) {
          return try await model.tokenCount(for: entries) <= limit
        }
      #endif
      var remaining = limit - 32
      for message in messages {
        let bytes = message.content.utf8.count
        guard remaining >= 12, bytes <= remaining - 12 else { return false }
        remaining -= 12 + bytes
      }
      return true
    }
  #endif
}
