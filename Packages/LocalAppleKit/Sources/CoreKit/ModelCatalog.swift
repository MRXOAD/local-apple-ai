public enum BackendKind: String, Codable, Sendable {
  case foundationModels, mlx, llamaCpp, openAICompatible, companionRelay

  public var displayName: String {
    switch self {
    case .foundationModels: "Apple Foundation Models"
    case .mlx: "MLX"
    case .llamaCpp: "llama.cpp / GGUF"
    case .openAICompatible: "OpenAI compatible"
    case .companionRelay: "Watch Connectivity"
    }
  }
}

public enum ModelQuantization: Int, Codable, Sendable {
  case systemManaged = 0
  case q2 = 2
  case q4 = 4
  case q8 = 8

  public var label: String {
    self == .systemManaged ? "System managed" : "\(rawValue)-bit"
  }
}

public struct ModelDescriptor: Identifiable, Codable, Equatable, Sendable {
  public let id: String
  public let name: String
  public let parameterBillions: Double?
  public let quantization: ModelQuantization
  /// Estimated model-resident memory in MiB, excluding KV/cache budgets.
  public let estimatedMemoryMB: Int?
  public let recommendedContextLength: Int
  public let backendKind: BackendKind
  public let tier: InferenceTier

  public init(
    id: String,
    name: String,
    parameterBillions: Double?,
    quantization: ModelQuantization,
    estimatedMemoryMB: Int?,
    recommendedContextLength: Int,
    backendKind: BackendKind,
    tier: InferenceTier = .onDevice
  ) {
    self.id = id
    self.name = name
    self.parameterBillions = parameterBillions
    self.quantization = quantization
    self.estimatedMemoryMB = estimatedMemoryMB
    self.recommendedContextLength = recommendedContextLength
    self.backendKind = backendKind
    self.tier = tier
  }
}

public enum ModelCatalog {
  public static let appleSystem = ModelDescriptor(
    id: "apple-system", name: "Apple System Model", parameterBillions: nil,
    quantization: .systemManaged, estimatedMemoryMB: nil, recommendedContextLength: 4_096,
    backendKind: .foundationModels
  )

  public static let starter: [ModelDescriptor] = [
    appleSystem,
    ModelDescriptor(
      id: "qwen2.5-0.5b-q2", name: "Qwen2.5 0.5B Instruct", parameterBillions: 0.5,
      quantization: .q2, estimatedMemoryMB: 256, recommendedContextLength: 2_048,
      backendKind: .llamaCpp
    ),
    ModelDescriptor(
      id: "qwen2.5-1.5b-q4", name: "Qwen2.5 1.5B Instruct", parameterBillions: 1.5,
      quantization: .q4, estimatedMemoryMB: 1_120, recommendedContextLength: 4_096,
      backendKind: .llamaCpp
    ),
    ModelDescriptor(
      id: "llama-3.2-3b-q4", name: "Llama 3.2 3B Instruct", parameterBillions: 3,
      quantization: .q4, estimatedMemoryMB: 2_048, recommendedContextLength: 4_096,
      backendKind: .llamaCpp
    ),
    ModelDescriptor(
      id: "gemma-3-4b-q4", name: "Gemma 3 4B IT", parameterBillions: 4,
      quantization: .q4, estimatedMemoryMB: 3_200, recommendedContextLength: 4_096,
      backendKind: .mlx
    ),
    ModelDescriptor(
      id: "llama-3.1-8b-q4", name: "Llama 3.1 8B Instruct", parameterBillions: 8,
      quantization: .q4, estimatedMemoryMB: 5_300, recommendedContextLength: 8_192,
      backendKind: .mlx
    ),
  ]
}
