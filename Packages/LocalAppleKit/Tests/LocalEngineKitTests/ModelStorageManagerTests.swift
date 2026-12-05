import Foundation
import LocalEngineKit
import Testing

struct ModelStorageManagerTests {
  @Test func managesPathsAndChecksSHA256IncludingSameLengthTampering() async throws {
    let root = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let storage = ModelStorageManager(rootURL: root.appendingPathComponent("Models"))
    let directory = try await storage.modelDirectory(for: "tiny-q2", create: true)
    try FileManager.default.createDirectory(
      at: directory.appendingPathComponent("weights"), withIntermediateDirectories: false)
    let file = try await storage.fileURL(for: "tiny-q2", relativePath: "weights/sample.bin")
    try Data("abc".utf8).write(to: file)
    try Data("{}".utf8).write(to: directory.appendingPathComponent("config.json"))

    #expect(try await storage.diskUsageBytes(for: "tiny-q2") == 5)
    #expect(try await storage.diskUsageBytes() == 5)
    let manifest = try await storage.manifest(for: "tiny-q2")
    #expect(manifest.files.map(\.relativePath) == ["config.json", "weights/sample.bin"])
    #expect(
      manifest.files.last?.sha256
        == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    try await storage.verify(manifest, for: "tiny-q2")

    try Data("abd".utf8).write(to: file)
    await #expect(throws: ModelStorageManager.StorageError.manifestMismatch("weights/sample.bin")) {
      try await storage.verify(manifest, for: "tiny-q2")
    }
    try await storage.deleteModel(id: "tiny-q2")
    #expect(!FileManager.default.fileExists(atPath: directory.path))
    #expect(try await storage.diskUsageBytes() == 0)
  }

  @Test func traversalAndSymlinksCannotEscapeStorage() async throws {
    let root = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let outside = root.appendingPathComponent("keep.txt")
    try Data("keep".utf8).write(to: outside)
    let modelRoot = root.appendingPathComponent("Models")
    let storage = ModelStorageManager(rootURL: modelRoot)
    let model = try await storage.modelDirectory(for: "sample", create: true)

    await #expect(throws: ModelStorageManager.StorageError.invalidPath("../keep.txt")) {
      try await storage.deleteModel(id: "../keep.txt")
    }
    await #expect(throws: ModelStorageManager.StorageError.invalidPath("../keep.txt")) {
      try await storage.fileURL(for: "sample", relativePath: "../keep.txt")
    }
    try FileManager.default.createSymbolicLink(
      at: model.appendingPathComponent("outside.txt"), withDestinationURL: outside)
    await #expect(throws: ModelStorageManager.StorageError.unexpectedFileType("outside.txt")) {
      try await storage.fileURL(for: "sample", relativePath: "outside.txt")
    }
    let link = modelRoot.appendingPathComponent("linked-model")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root)
    await #expect(throws: ModelStorageManager.StorageError.unexpectedFileType("linked-model")) {
      try await storage.deleteModel(id: "linked-model")
    }
    try await storage.deleteModel(id: "sample")
    #expect(try Data(contentsOf: outside) == Data("keep".utf8))
  }

  @Test func manifestCannotOmitFiles() async throws {
    let root = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let storage = ModelStorageManager(rootURL: root)
    let directory = try await storage.modelDirectory(for: "sample", create: true)
    try Data([1]).write(to: directory.appendingPathComponent("one.bin"))
    let manifest = try await storage.manifest(for: "sample")
    try Data([2]).write(to: directory.appendingPathComponent("two.bin"))
    await #expect(
      throws: ModelStorageManager.StorageError.manifestMismatch(
        "The directory contains files absent from the manifest.")
    ) {
      try await storage.verify(manifest, for: "sample")
    }
  }

  @Test func manifestRejectsCaseFoldedDuplicates() async throws {
    let root = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let storage = ModelStorageManager(rootURL: root)
    let directory = try await storage.modelDirectory(for: "sample", create: true)
    try Data([1]).write(to: directory.appendingPathComponent("one.bin"))
    let manifest = try await storage.manifest(for: "sample")
    let entry = try #require(manifest.files.first)
    let duplicate = ModelFileManifest.Entry(
      relativePath: "ONE.BIN", byteCount: entry.byteCount, sha256: entry.sha256)
    await #expect(
      throws: ModelStorageManager.StorageError.manifestMismatch(
        "Expected a nonempty manifest with case-insensitively unique paths.")
    ) {
      try await storage.verify(.init(files: [entry, duplicate]), for: "sample")
    }
    await #expect(
      throws: ModelStorageManager.StorageError.manifestMismatch(
        "The directory contains files absent from the manifest.")
    ) {
      try await storage.verify(.init(files: [duplicate]), for: "sample")
    }
  }

  private func makeTempDirectory() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    return root
  }
}
