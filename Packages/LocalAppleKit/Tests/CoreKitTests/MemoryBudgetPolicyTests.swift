import CoreKit
import Testing

struct MemoryBudgetPolicyTests {
  private let policy = MemoryBudgetPolicy()

  @Test(arguments: [
    BudgetCase(platform: .iOS, gib: 6, model: 2_048, context: 2_048, kv: 384, mlx: 192),
    BudgetCase(platform: .iPadOS, gib: 16, model: 5_461, context: 8_192, kv: 768, mlx: 256),
    BudgetCase(platform: .macOS, gib: 16, model: 8_192, context: 16_384, kv: 2_048, mlx: 1_024),
    BudgetCase(platform: .tvOS, gib: 4, model: 1_228, context: 2_048, kv: 128, mlx: 0),
    BudgetCase(platform: .watchOS, gib: 2, model: 0, context: 0, kv: 0, mlx: 0),
  ])
  fileprivate func limitsMatchPlatformPolicy(_ example: BudgetCase) {
    let budget = policy.budget(for: example.device)
    #expect(budget.maxModelRAMMB == example.model)
    #expect(budget.maxContextLength == example.context)
    #expect(budget.kvCacheLimitMB == example.kv)
    #expect(budget.mlxCacheLimitBytes == example.mlx * 1_048_576)
  }

  @Test func watchOptInStillHasIndependentLimits() {
    let watch = DeviceCapability(
      platform: .watchOS, physicalMemoryBytes: 2_147_483_648, allowExperimentalWatchLocal: true)
    let budget = policy.budget(for: watch)
    #expect(budget.maxModelRAMMB == 320)
    #expect(budget.maxParameterBillions < 1)
    #expect(budget.recommendedQuantization == .q2)
    #expect(budget.maxContextLength == 512)
    #expect(budget.kvCacheLimitMB == 32)
    #expect(budget.mlxCacheLimitBytes == 0)
  }

  @Test func smallModelsStillNeedCompatibleBackendAndQuantization() throws {
    let watch = DeviceCapability(
      platform: .watchOS, physicalMemoryBytes: 2_147_483_648, allowExperimentalWatchLocal: true)
    let badQuantization = ModelDescriptor(
      id: "tiny", name: "Tiny", parameterBillions: 0.3, quantization: .q8, estimatedMemoryMB: 200,
      recommendedContextLength: 512, backendKind: .llamaCpp
    )
    let request = InferenceRequest(messages: [.init(role: .user, content: "Hello")])
    #expect(
      policy.rejectionReason(for: badQuantization, on: watch, request: request)?.contains(
        "quantization") == true)

    let mlx = try #require(ModelCatalog.starter.first { $0.backendKind == .mlx })
    let mac = DeviceCapability(platform: .macOS, physicalMemoryBytes: 17_179_869_184)
    #expect(policy.rejectionReason(for: mlx, on: mac, request: request)?.contains("Metal") == true)
  }

  @Test func processHeadroomAccountsForNewWeightsAndRetainsSafetyMargin() throws {
    let model = try #require(ModelCatalog.starter.first { $0.estimatedMemoryMB == 256 })
    let request = InferenceRequest(messages: [.init(role: .user, content: "Hello")])
    let limited = DeviceCapability(
      platform: .iOS, physicalMemoryBytes: 8 * 1_073_741_824,
      availableProcessMemoryBytes: 256 * 1_048_576)
    #expect(
      policy.rejectionReason(for: model, on: limited, request: request)?.contains("headroom")
        == true)
    #expect(
      policy.rejectionReason(for: model, on: limited, request: request, modelIsResident: true)
        == nil)
    #expect(
      policy.rejectionReason(
        for: model, on: limited, request: request, modelIsResident: true,
        additionalMemoryBytes: 200 * 1_048_576)?.contains("headroom") == true)
  }
}

private struct BudgetCase: Sendable {
  let platform: ApplePlatform
  let gib: UInt64
  let model: Int
  let context: Int
  let kv: Int
  let mlx: Int

  var device: DeviceCapability {
    DeviceCapability(platform: platform, physicalMemoryBytes: gib * 1_073_741_824)
  }
}
