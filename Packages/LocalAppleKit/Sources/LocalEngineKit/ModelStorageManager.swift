import CryptoKit
import Foundation

public struct ModelFileManifest: Codable, Equatable, Sendable {
  public struct Entry: Codable, Equatable, Sendable {
    public let relativePath: String
    public let byteCount: UInt64
    public let sha256: String

    public init(relativePath: String, byteCount: UInt64, sha256: String) {
      self.relativePath = relativePath
      self.byteCount = byteCount
      self.sha256 = sha256
    }
  }

  public let files: [Entry]

  public init(files: [Entry]) { self.files = files }
}

public actor ModelStorageManager {
  public enum StorageError: LocalizedError, Equatable, Sendable {
    case invalidPath(String)
    case unexpectedFileType(String)
    case manifestMismatch(String)

    public var errorDescription: String? {
      switch self {
      case .invalidPath(let path): "Invalid model storage path: \(path)"
      case .unexpectedFileType(let path):
        "Model storage requires regular files and directories: \(path)"
      case .manifestMismatch(let detail): "Model manifest mismatch: \(detail)"
      }
    }
  }

  public let rootURL: URL
  private let fileManager = FileManager()

  public init(rootURL: URL) {
    self.rootURL = rootURL.standardizedFileURL
  }

  public static func applicationSupport() throws -> ModelStorageManager {
    let support = try FileManager.default.url(
      for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
    )
    let root = support.appendingPathComponent("LocalAppleAI/Models", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    var excludedRoot = root
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try excludedRoot.setResourceValues(values)
    return ModelStorageManager(rootURL: root)
  }

  public func modelDirectory(for id: String, create: Bool = false) throws -> URL {
    guard !id.isEmpty, id != ".", id != "..", id.utf8.allSatisfy(Self.isIDCharacter) else {
      throw StorageError.invalidPath(id)
    }
    guard rootURL.isFileURL else { throw StorageError.invalidPath(rootURL.absoluteString) }
    let directory = rootURL.appendingPathComponent(id, isDirectory: true)
    try checkType(rootURL, expected: .typeDirectory, allowMissing: true)
    try checkType(directory, expected: .typeDirectory, allowMissing: true)
    if create { try fileManager.createDirectory(at: directory, withIntermediateDirectories: true) }
    return directory
  }

  public func fileURL(for id: String, relativePath: String) throws -> URL {
    let parts = relativePath.split(separator: "/", omittingEmptySubsequences: false)
    guard !relativePath.isEmpty, !relativePath.contains("\\"), !relativePath.contains("\0"),
      parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." })
    else { throw StorageError.invalidPath(relativePath) }
    var url = try modelDirectory(for: id)
    for (index, component) in parts.enumerated() {
      let isDirectory = index < parts.count - 1
      url.appendPathComponent(String(component), isDirectory: isDirectory)
      try checkType(url, expected: isDirectory ? .typeDirectory : .typeRegular, allowMissing: true)
    }
    return url
  }

  public func diskUsageBytes(for id: String? = nil) throws -> UInt64 {
    let directory = try id.map { try modelDirectory(for: $0) } ?? rootURL
    guard try fileType(at: directory) != nil else { return 0 }
    return try files(in: directory).reduce(0) { total, file in try total + fileSize(at: file.url) }
  }

  public func manifest(for id: String) throws -> ModelFileManifest {
    let directory = try modelDirectory(for: id)
    let entries = try files(in: directory).map { file in
      try ModelFileManifest.Entry(
        relativePath: file.path, byteCount: fileSize(at: file.url), sha256: sha256(at: file.url)
      )
    }
    return ModelFileManifest(files: entries.sorted { $0.relativePath < $1.relativePath })
  }

  public func verify(_ expected: ModelFileManifest, for id: String) throws {
    let paths = Set(expected.files.map(\.relativePath))
    let foldedPaths = Set(paths.map { $0.lowercased() })
    guard !paths.isEmpty, foldedPaths.count == expected.files.count else {
      throw StorageError.manifestMismatch(
        "Expected a nonempty manifest with case-insensitively unique paths.")
    }
    let directory = try modelDirectory(for: id)
    guard try Set(files(in: directory).map(\.path)) == paths else {
      throw StorageError.manifestMismatch("The directory contains files absent from the manifest.")
    }
    for entry in expected.files {
      let url = try fileURL(for: id, relativePath: entry.relativePath)
      guard try fileType(at: url) == .typeRegular, try fileSize(at: url) == entry.byteCount,
        try sha256(at: url) == entry.sha256.lowercased()
      else { throw StorageError.manifestMismatch(entry.relativePath) }
    }
  }

  public func deleteModel(id: String) throws {
    let directory = try modelDirectory(for: id)
    if try fileType(at: directory) != nil { try fileManager.removeItem(at: directory) }
  }

  private func files(in directory: URL, parentPath: String = "") throws -> [(
    path: String, url: URL
  )] {
    try checkType(directory, expected: .typeDirectory, allowMissing: false)
    return try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
      .flatMap { url in
        let path = parentPath + url.lastPathComponent
        switch try fileType(at: url) {
        case .typeDirectory: return try files(in: url, parentPath: path + "/")
        case .typeRegular: return [(path, url)]
        default: throw StorageError.unexpectedFileType(url.lastPathComponent)
        }
      }
  }

  private func fileType(at url: URL) throws -> FileAttributeType? {
    guard url.isFileURL else { throw StorageError.invalidPath(url.absoluteString) }
    do {
      return try fileManager.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
    } catch let error as CocoaError
      where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile
    {
      return nil
    }
  }

  private func checkType(_ url: URL, expected: FileAttributeType, allowMissing: Bool) throws {
    let actual = try fileType(at: url)
    guard actual == expected || (allowMissing && actual == nil) else {
      throw StorageError.unexpectedFileType(url.lastPathComponent)
    }
  }

  private func fileSize(at url: URL) throws -> UInt64 {
    let attributes = try fileManager.attributesOfItem(atPath: url.path)
    guard let size = attributes[.size] as? NSNumber else {
      throw StorageError.unexpectedFileType(url.lastPathComponent)
    }
    return size.uint64Value
  }

  private func sha256(at url: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    var digest = SHA256()
    while let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty {
      try Task.checkCancellation()
      digest.update(data: chunk)
    }
    return digest.finalize().map { String(format: "%02x", $0) }.joined()
  }

  private static func isIDCharacter(_ byte: UInt8) -> Bool {
    switch byte {
    case 45, 46, 48...57, 65...90, 95, 97...122: true
    default: false
    }
  }
}
