import CoreKit

public enum UnloadReason: String, Equatable, Sendable {
  case memoryPressure, background, modelSwitch, manual
}

public protocol LocalInferenceBackend: LLMProvider {
  var loadedModelID: String? { get async }
  /// Estimated resident model footprint in MiB. `nil` when the OS manages the memory.
  var estimatedFootprintMB: Int? { get }
  var currentCapability: DeviceCapability? { get }

  /// Use `makeInferenceStream` for asynchronous generation so the registry can drain the producer.
  func stream(_ request: InferenceRequest) -> InferenceStream
  func unload(reason: UnloadReason) async
}

extension LocalInferenceBackend {
  public var tier: InferenceTier { .onDevice }
  public var estimatedFootprintMB: Int? { model?.estimatedMemoryMB }
  public var currentCapability: DeviceCapability? { nil }
  public var isModelResident: Bool {
    get async {
      guard let model else { return false }
      return await loadedModelID == model.id
    }
  }
}
