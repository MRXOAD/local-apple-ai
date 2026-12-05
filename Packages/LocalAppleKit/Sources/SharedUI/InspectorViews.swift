#if canImport(SwiftUI)
  import CoreKit
  import LocalEngineKit
  import SwiftUI

  public struct TokenUsageView: View {
    public let usage: TokenUsage

    public init(usage: TokenUsage) { self.usage = usage }

    public var body: some View {
      Text(
        "\(usage.inputTokens.formatted()) input · \(usage.outputTokens.formatted()) output tokens"
      )
      .font(.caption)
      .foregroundStyle(.secondary)
    }
  }

  public struct ModelCatalogView: View {
    public let models: [ModelDescriptor]

    public init(models: [ModelDescriptor] = ModelCatalog.starter) { self.models = models }

    public var body: some View {
      VStack(alignment: .leading, spacing: 12) {
        ForEach(models) { model in
          VStack(alignment: .leading, spacing: 3) {
            Text(model.name).font(.subheadline.weight(.semibold))
            Text("\(model.backendKind.displayName) · \(model.quantization.label)")
              .font(.caption).foregroundStyle(.secondary)
            if let estimate = model.estimatedMemoryMB {
              Text(
                "\(estimate.formatted()) MiB estimated · \(model.recommendedContextLength.formatted()) tokens"
              )
              .font(.caption).foregroundStyle(.secondary)
            }
          }
          .frame(maxWidth: .infinity, alignment: .leading)
        }
      }
    }
  }

  public struct MemoryBudgetView: View {
    public let budget: MemoryBudget
    public let loadedModel: LocalEngineRegistry.LoadedModel?

    public init(budget: MemoryBudget, loadedModel: LocalEngineRegistry.LoadedModel? = nil) {
      self.budget = budget
      self.loadedModel = loadedModel
    }

    public var body: some View {
      VStack(alignment: .leading, spacing: 7) {
        LabeledContent("Model RAM", value: "\(budget.maxModelRAMMB.formatted()) MiB")
        LabeledContent("Maximum context", value: "\(budget.maxContextLength.formatted()) tokens")
        LabeledContent("KV cache", value: "\(budget.kvCacheLimitMB.formatted()) MiB")
        LabeledContent(
          "MLX cache", value: "\((budget.mlxCacheLimitBytes / 1_048_576).formatted()) MiB")
        LabeledContent("Loaded model", value: loadedModel?.backendName ?? "None")
        if let footprint = loadedModel?.estimatedFootprintMB {
          LabeledContent("Estimated footprint", value: "\(footprint.formatted()) MiB")
        }
      }
      .font(.callout)
    }
  }
#endif
