# LocalEngineKit runtime integration

The base package includes `FoundationModelsBackend` for Apple's system model and two adapter contracts. Register optional drivers through `ChatWorkspace(platform:makeLocalBackends:)` and pass the supplied capability reader to each adapter so runtime settings and process memory are checked when generation starts. `LocalEngineRegistry` lets one backend generate at a time and releases the resident plugin before switching models, on memory pressure, or when the app goes to the background. The Apple system backend releases its request-scoped session. The OS owns Apple's model weights.

## SwiftPM example

This is an opt-in `Package.swift` for a sibling package at `Packages/LocalAppleRuntimes`. Add driver implementations to its `Sources/MLXDriver` or `Sources/GGUFDriver`, then link the products only in the appropriate app targets. You can include just the target and dependencies you need.

```swift
// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "LocalAppleRuntimes",
    platforms: [.iOS(.v17), .macOS(.v14), .tvOS(.v17)],
    products: [
        .library(name: "MLXDriver", targets: ["MLXDriver"]),
        .library(name: "GGUFDriver", targets: ["GGUFDriver"]),
    ],
    dependencies: [
        .package(path: "../LocalAppleKit"),
        .package(url: "https://github.com/ml-explore/mlx-swift-lm", exact: "3.32.3", traits: []),
        .package(url: "https://github.com/ml-explore/mlx-swift", exact: "0.32.3"),
    ],
    targets: [
        .target(name: "MLXDriver", dependencies: [
            .product(name: "CoreKit", package: "LocalAppleKit"),
            .product(name: "LocalEngineKit", package: "LocalAppleKit"),
            .product(name: "MLX", package: "mlx-swift"),
            .product(name: "MLXLLM", package: "mlx-swift-lm"),
            .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
        ]),
        .target(name: "GGUFDriver", dependencies: [
            .product(name: "CoreKit", package: "LocalAppleKit"),
            .product(name: "LocalEngineKit", package: "LocalAppleKit"),
            "llama",
        ]),
        .binaryTarget(
            name: "llama",
            url: "https://github.com/ggml-org/llama.cpp/releases/download/b5046/llama-b5046-xcframework.zip",
            checksum: "c19be78b5f00d8d29a25da41042cb7afa094cbf6280a225abe614b03b20029ab"
        ),
    ]
)
```

The versioned [MLX LM manifest](https://github.com/ml-explore/mlx-swift-lm/blob/3.32.3/Package.swift) declares the products and integration traits. The [llama.cpp XCFramework guide](https://github.com/ggml-org/llama.cpp/blob/master/docs/xcframework.md) documents the release archive and checksum. For a local archive, replace the URL and checksum declaration with `.binaryTarget(name: "llama", path: "Vendor/llama.xcframework")` after checking the archive and unpacking it under the driver package. Use full Xcode for the optional runtimes and verify the platform slices and deployment targets of any replacement archive.

Merge these entries into the corresponding `project.yml` keys and keep the existing dependencies on each target. Add only the products built by your local driver package, then regenerate with `xcodegen generate`.

```yaml
packages:
  LocalAppleRuntimes:
    path: Packages/LocalAppleRuntimes
targets:
  LocalAppleAI-iOS:
    dependencies:
      - package: LocalAppleRuntimes
        product: MLXDriver
      - package: LocalAppleRuntimes
        product: GGUFDriver
  LocalAppleAI-macOS:
    dependencies:
      - package: LocalAppleRuntimes
        product: MLXDriver
      - package: LocalAppleRuntimes
        product: GGUFDriver
  LocalAppleAI-tvOS:
    dependencies:
      - package: LocalAppleRuntimes
        product: GGUFDriver
```

## Driver contract

- **MLX on Mac, iPhone, and iPad.** Use the actual model's `ModelDescriptor`, prepare its weights and tokenizer with `MLXLLM` and `MLXLMCommon`, and pass runtime closures to `MLXBackendAdapter`. In `generate`, set `MLX.Memory.cacheLimit = configuration.cacheLimitBytes` before model allocation. Apply `configuration.contextLength` to the model context and enforce prompt plus output length with the tokenizer. A serialized runtime should own the model container and the process-wide cache setting. Stop generation on task cancellation, release its model/container during `unload`, and clear the MLX cache there. The `loadedModelID` closure should report only a model actually loaded. [MLX Memory APIs](https://github.com/ml-explore/mlx-swift/blob/0.32.3/Source/MLX/Memory.swift)
- **GGUF on Mac, iPhone, iPad, and Apple TV.** Import `llama` in an implementation of `LlamaCppRuntimeDriver`. `kvCacheBytesPerToken` must conservatively include K, V, all model layers, and implementation alignment. Use `policy.contextLength` for `n_ctx` and hold total KV allocation under `policy.kvCacheLimitBytes`. Include padding and parallel-sequence allocations in that calculation. Tokenize and reject prompts that leave insufficient output space. Stop generation before freeing its context and model in `unload`. An experimental Watch driver needs a separate native watchOS build, an explicit `.watchOS` registration, and a model within the watch budget. The example XCFramework cannot be linked on watchOS.
- **Files.** Store a model in `Application Support/LocalAppleAI/Models/<model-id>/`. Verify known hashes from a trusted source before registering a backend. Use `ModelStorageManager` to generate or verify file manifests, read logical byte usage, and delete a model directory after its backend unloads. Catalog entries provide planning estimates and do not download files.
