import CryptoKit
import Darwin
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

  public init(rootURL: URL) {
    self.rootURL = rootURL
  }

  public static func applicationSupport() throws -> ModelStorageManager {
    let support = try FileManager.default.url(
      for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
    )
    let directory =
      support.path.hasPrefix("/var/")
      ? URL(fileURLWithPath: "/private" + support.path, isDirectory: true) : support
    let root = directory.appendingPathComponent("LocalAppleAI/Models", isDirectory: true)
    let storage = ModelStorageManager(rootURL: root)
    try storage.withRoot(create: true) { _ in }
    var excludedRoot = root
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try excludedRoot.setResourceValues(values)
    return storage
  }

  public func modelDirectory(for id: String, create: Bool = false) throws -> URL {
    try withModelDirectory(id, create: create) { _ in }
    return rootURL.appendingPathComponent(id, isDirectory: true)
  }

  public func fileURL(for id: String, relativePath: String) throws -> URL {
    let parts = try pathComponents(relativePath)
    try withModelDirectory(id) { directory in
      if let directory {
        try walkPath(parts[...], at: directory, directory: false, create: false) { _ in }
      }
    }
    return rootURL.appendingPathComponent(id, isDirectory: true).appendingPathComponent(
      relativePath)
  }

  public func diskUsageBytes(for id: String? = nil) throws -> UInt64 {
    if let id { return try withModelDirectory(id, diskUsage) }
    return try withRoot(diskUsage)
  }

  public func manifest(for id: String) throws -> ModelFileManifest {
    try withModelDirectory(id) { directory in
      guard let directory else { throw StorageError.unexpectedFileType(id) }
      var entries: [ModelFileManifest.Entry] = []
      try visitFiles(in: directory) { path, file, byteCount in
        entries.append(try .init(relativePath: path, byteCount: byteCount, sha256: sha256(file)))
      }
      return ModelFileManifest(files: entries.sorted { $0.relativePath < $1.relativePath })
    }
  }

  public func verify(_ expected: ModelFileManifest, for id: String) throws {
    let paths = Set(expected.files.map(\.relativePath))
    let foldedPaths = Set(paths.map { $0.folding(options: .caseInsensitive, locale: nil) })
    guard !paths.isEmpty, foldedPaths.count == expected.files.count else {
      throw StorageError.manifestMismatch(
        "Expected a nonempty manifest with case-insensitively unique paths.")
    }
    let entries = try Dictionary(
      uniqueKeysWithValues: expected.files.map { entry in
        _ = try pathComponents(entry.relativePath)
        return (entry.relativePath, entry)
      })
    try withModelDirectory(id) { directory in
      guard let directory else { throw StorageError.unexpectedFileType(id) }
      var remaining = paths
      var mismatch: String?
      try visitFiles(in: directory) { path, file, byteCount in
        guard let entry = entries[path] else {
          throw StorageError.manifestMismatch(
            "The directory contains files absent from the manifest.")
        }
        remaining.remove(path)
        if try byteCount != entry.byteCount || sha256(file) != entry.sha256.lowercased() {
          mismatch = mismatch ?? path
        }
      }
      guard remaining.isEmpty else {
        throw StorageError.manifestMismatch(
          "The directory contains files absent from the manifest.")
      }
      if let mismatch { throw StorageError.manifestMismatch(mismatch) }
    }
  }

  public func deleteModel(id: String) throws {
    try validateID(id)
    try withRoot { root in
      guard let root else { return }
      try withExactModelEntry(id, at: root) { directory in
        guard let directory else { return }
        try deleteContents(of: directory)
        guard unlinkat(root, id, AT_REMOVEDIR) == 0 else { throw posixError() }
      }
    }
  }

  private func validateID(_ id: String) throws {
    guard !id.isEmpty, id != ".", id != "..", id.utf8.allSatisfy(Self.isIDCharacter) else {
      throw StorageError.invalidPath(id)
    }
  }

  private func pathComponents(_ path: String) throws -> [String] {
    let parts = path.utf8.split(separator: 0x2F, omittingEmptySubsequences: false)
    guard !path.utf8.contains(0), !path.utf8.contains(92),
      parts.allSatisfy({ !$0.isEmpty && !$0.elementsEqual([46]) && !$0.elementsEqual([46, 46]) })
    else { throw StorageError.invalidPath(path) }
    return parts.map { String(decoding: $0, as: UTF8.self) }
  }

  private nonisolated func withRoot<Result>(
    create: Bool = false, _ body: (Int32?) throws -> Result
  ) throws -> Result {
    let path = rootURL.path
    let parts = path.utf8.split(separator: 0x2F).map { String(decoding: $0, as: UTF8.self) }
    guard rootURL.isFileURL, path.utf8.first == 0x2F, !path.utf8.contains(0),
      !parts.contains("."), !parts.contains("..")
    else {
      throw StorageError.invalidPath(rootURL.absoluteString)
    }
    let root = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard root >= 0 else { throw posixError() }
    defer { close(root) }
    return try walkPath(parts[...], at: root, directory: true, create: create, body)
  }

  private func withModelDirectory<Result>(
    _ id: String, create: Bool = false, _ body: (Int32?) throws -> Result
  ) throws -> Result {
    try validateID(id)
    return try withRoot(create: create) { root in
      guard let root else { return try body(nil) }
      return try withExactModelEntry(id, at: root, create: create, body)
    }
  }

  private func withExactModelEntry<Result>(
    _ id: String, at root: Int32, create: Bool = false, _ body: (Int32?) throws -> Result
  ) throws -> Result {
    try withEntry(id, at: root, directory: true, create: create) { descriptor in
      if descriptor != nil,
        !(try directoryEntries(root)).contains(where: { $0.utf8.elementsEqual(id.utf8) })
      {
        throw StorageError.invalidPath(id)
      }
      return try body(descriptor)
    }
  }

  private nonisolated func walkPath<Result>(
    _ parts: ArraySlice<String>, at parent: Int32, directory: Bool, create: Bool,
    _ body: (Int32?) throws -> Result
  ) throws -> Result {
    guard let component = parts.first else { return try body(parent) }
    return try withEntry(
      component, at: parent, directory: parts.count > 1 || directory, create: create
    ) { descriptor in
      guard let descriptor else { return try body(nil) }
      return try walkPath(
        parts.dropFirst(), at: descriptor, directory: directory, create: create, body)
    }
  }

  private nonisolated func withEntry<Result>(
    _ name: String, at parent: Int32, directory: Bool, create: Bool = false,
    _ body: (Int32?) throws -> Result
  ) throws -> Result {
    let flags = O_RDONLY | O_NOFOLLOW | O_CLOEXEC | (directory ? O_DIRECTORY : O_NONBLOCK)
    var descriptor = openat(parent, name, flags)
    if descriptor < 0, errno == ENOENT, create {
      guard mkdirat(parent, name, 0o755) == 0 || errno == EEXIST else { throw posixError() }
      descriptor = openat(parent, name, flags)
    }
    if descriptor < 0 {
      if errno == ENOENT, !create { return try body(nil) }
      if errno == ELOOP || errno == ENOTDIR { throw StorageError.unexpectedFileType(name) }
      throw posixError()
    }
    defer { close(descriptor) }
    let info = try fileInfo(descriptor)
    guard info.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG) else {
      throw StorageError.unexpectedFileType(name)
    }
    return try body(descriptor)
  }

  private func directoryEntries(_ directory: Int32) throws -> [String] {
    let copy = openat(directory, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard copy >= 0 else { throw posixError() }
    guard let cursor = fdopendir(copy) else {
      let error = posixError()
      close(copy)
      throw error
    }
    defer { closedir(cursor) }
    var names: [String] = []
    while true {
      errno = 0
      guard let entry = readdir(cursor) else {
        if errno != 0 { throw posixError() }
        return names
      }
      let length = Int(entry.pointee.d_namlen)
      let name = withUnsafeBytes(of: entry.pointee.d_name) { bytes in
        String(bytes: bytes.prefix(length), encoding: .utf8)
      }
      guard let name else { throw StorageError.invalidPath("Non-UTF-8 directory entry") }
      if name != ".", name != ".." { names.append(name) }
    }
  }

  private func entryType(_ name: String, at directory: Int32) throws -> mode_t {
    var info = stat()
    guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw posixError() }
    return info.st_mode & S_IFMT
  }

  private func visitFiles(
    in directory: Int32, prefix: String = "",
    _ visit: (String, Int32, UInt64) throws -> Void
  ) throws {
    for name in try directoryEntries(directory) {
      let type = try entryType(name, at: directory)
      guard type == S_IFDIR || type == S_IFREG else { throw StorageError.unexpectedFileType(name) }
      try withEntry(name, at: directory, directory: type == S_IFDIR) { descriptor in
        guard let descriptor else { throw StorageError.unexpectedFileType(name) }
        let path = prefix + name
        if type == S_IFDIR {
          try visitFiles(in: descriptor, prefix: path + "/", visit)
        } else {
          try visit(path, descriptor, UInt64(fileInfo(descriptor).st_size))
        }
      }
    }
  }

  private func deleteContents(of directory: Int32) throws {
    for name in try directoryEntries(directory) {
      let isDirectory = try entryType(name, at: directory) == S_IFDIR
      if isDirectory {
        try withEntry(name, at: directory, directory: true) { descriptor in
          guard let descriptor else { throw StorageError.unexpectedFileType(name) }
          try deleteContents(of: descriptor)
        }
      }
      guard unlinkat(directory, name, isDirectory ? AT_REMOVEDIR : 0) == 0 else {
        throw posixError()
      }
    }
  }

  private func diskUsage(_ directory: Int32?) throws -> UInt64 {
    guard let directory else { return 0 }
    var total: UInt64 = 0
    try visitFiles(in: directory) { _, _, bytes in total += bytes }
    return total
  }

  private nonisolated func fileInfo(_ descriptor: Int32) throws -> stat {
    var info = stat()
    guard fstat(descriptor, &info) == 0 else { throw posixError() }
    return info
  }

  private nonisolated func posixError() -> POSIXError {
    POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
  }

  private func sha256(_ descriptor: Int32) throws -> String {
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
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
