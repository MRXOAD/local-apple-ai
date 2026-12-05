public struct MemoryBudget: Equatable, Sendable {
  /// Model weights and fixed backend overhead, in MiB.
  public let maxModelRAMMB: Int
  public let maxParameterBillions: Double
  public let recommendedQuantization: ModelQuantization
  public let maxContextLength: Int
  public let kvCacheLimitMB: Int
  public let mlxCacheLimitBytes: Int
}

public struct MemoryBudgetPolicy: Sendable {
  public init() {}

  public func budget(for device: DeviceCapability) -> MemoryBudget {
    let ram = Int(clamping: device.physicalMemoryBytes / 1_048_576)
    switch device.platform {
    case .macOS:
      return MemoryBudget(
        maxModelRAMMB: min(ram / 2, 32_768), maxParameterBillions: ram >= 16_384 ? 32 : 8,
        recommendedQuantization: .q4, maxContextLength: ram >= 16_384 ? 16_384 : 8_192,
        kvCacheLimitMB: min(ram / 8, 2_048), mlxCacheLimitBytes: min(ram / 16, 1_024) * 1_048_576
      )
    case .iOS, .iPadOS:
      let roomy = ram >= 7_500
      let largeIPad = device.platform == .iPadOS && ram >= 15_000
      return MemoryBudget(
        maxModelRAMMB: min(ram / 3, largeIPad ? 6_144 : 3_584),
        maxParameterBillions: largeIPad ? 8 : roomy ? 4 : 1.5,
        recommendedQuantization: .q4, maxContextLength: largeIPad ? 8_192 : roomy ? 4_096 : 2_048,
        kvCacheLimitMB: min(ram / 16, largeIPad ? 768 : 384),
        mlxCacheLimitBytes: min(ram / 32, 256) * 1_048_576
      )
    case .tvOS:
      return MemoryBudget(
        maxModelRAMMB: Int(min(UInt64(ram) * 3 / 10, 2_048)), maxParameterBillions: 3,
        recommendedQuantization: .q4, maxContextLength: 2_048,
        kvCacheLimitMB: min(ram / 32, 128), mlxCacheLimitBytes: 0
      )
    case .watchOS:
      return MemoryBudget(
        maxModelRAMMB: device.allowExperimentalWatchLocal ? min(ram / 6, 320) : 0,
        maxParameterBillions: device.allowExperimentalWatchLocal ? 0.75 : 0,
        recommendedQuantization: .q2,
        maxContextLength: device.allowExperimentalWatchLocal ? 512 : 0,
        kvCacheLimitMB: device.allowExperimentalWatchLocal ? min(ram / 64, 32) : 0,
        mlxCacheLimitBytes: 0
      )
    }
  }

  public func rejectionReason(
    for model: ModelDescriptor,
    on device: DeviceCapability,
    request: InferenceRequest,
    modelIsResident: Bool = false,
    additionalMemoryBytes: UInt64 = 0
  ) -> String? {
    let budget = budget(for: device)
    if device.platform == .watchOS && !device.allowExperimentalWatchLocal {
      return "Experimental watch inference is off."
    }
    switch model.backendKind {
    case .foundationModels:
      guard device.supportsFoundationModels, [.iOS, .iPadOS, .macOS].contains(device.platform)
      else {
        return "Apple Foundation Models is unavailable on this platform or OS version."
      }
    case .mlx, .llamaCpp:
      if model.backendKind == .mlx && (!device.supportsMetal || budget.mlxCacheLimitBytes == 0) {
        return "MLX requires Metal and an enabled MLX cache budget."
      }
      guard let ram = model.estimatedMemoryMB, ram > 0, ram <= budget.maxModelRAMMB,
        let parameters = model.parameterBillions, parameters > 0,
        parameters <= budget.maxParameterBillions
      else {
        return "The model exceeds this device's model memory or parameter budget."
      }
      if let headroom = device.availableProcessMemoryBytes {
        let weightBytes = modelIsResident ? 0 : UInt64(ram) * 1_048_576
        let safetyMargin: UInt64 = (device.platform == .watchOS ? 16 : 64) * 1_048_576
        let reserved = weightBytes + safetyMargin
        guard reserved <= headroom, additionalMemoryBytes <= headroom - reserved else {
          return "There is insufficient process memory headroom to run this model safely."
        }
      }
      if device.platform == .tvOS || device.platform == .watchOS {
        guard model.quantization != .systemManaged,
          model.quantization.rawValue <= budget.recommendedQuantization.rawValue
        else {
          return
            "This device requires \(budget.recommendedQuantization.label) quantization or lower."
        }
      }
    case .openAICompatible, .companionRelay:
      return "An on-device route requires a local backend."
    }
    if model.backendKind == .foundationModels { return nil }
    let contextCap = min(budget.maxContextLength, model.recommendedContextLength)
    guard contextCap > 0, (request.contextLength ?? contextCap) <= contextCap,
      (request.maxOutputTokens ?? 0) < contextCap
    else {
      return "The requested generation exceeds this model's \(contextCap)-token context budget."
    }
    return nil
  }
}
