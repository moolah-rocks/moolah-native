import Darwin
import Foundation
import OSLog

private let stagingLogger = Logger(
  subsystem: "com.moolah.app", category: "ImportStagingStore")

/// A CSV file that couldn't auto-route and is waiting for the user to confirm
/// the column mapping / target account. Held on disk; not synced. The source
/// bytes are copied into the staging directory so the user can still retry
/// after the original file has been moved / deleted.
struct PendingSetupFile: Codable, Sendable, Hashable, Identifiable {
  var id: UUID
  var originalFilename: String
  var stagingPath: URL
  var securityScopedBookmark: Data?
  var detectedParserIdentifier: String?
  var detectedHeaders: [String]
  var parsedAt: Date
  /// Bookmark to the source file the user picked. Used when
  /// `deleteAfterImport` is on and the user wants to retire the source after
  /// a successful import.
  var sourceBookmark: Data?
}

/// A CSV file that failed to parse outright. Held on disk for the user to see
/// in the Failed Files panel with the offending row. `offendingRow` is an
/// empty array when no specific row was identified (e.g. a decode or
/// whole-file error); UI should show the error message only in that case.
struct FailedImportFile: Codable, Sendable, Hashable, Identifiable {
  var id: UUID
  var originalFilename: String
  var stagingPath: URL
  var error: String
  var offendingRow: [String]
  var offendingRowIndex: Int?
  var parsedAt: Date

  init(
    id: UUID,
    originalFilename: String,
    stagingPath: URL,
    error: String,
    offendingRow: [String] = [],
    offendingRowIndex: Int? = nil,
    parsedAt: Date
  ) {
    self.id = id
    self.originalFilename = originalFilename
    self.stagingPath = stagingPath
    self.error = error
    self.offendingRow = offendingRow
    self.offendingRowIndex = offendingRowIndex
    self.parsedAt = parsedAt
  }

  /// Some on-disk indexes store `offendingRow` as `[String]?`. Normalise
  /// `nil` to `[]` on read so callers can treat the field as a plain
  /// `[String]`.
  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.id = try container.decode(UUID.self, forKey: .id)
    self.originalFilename = try container.decode(String.self, forKey: .originalFilename)
    self.stagingPath = try container.decode(URL.self, forKey: .stagingPath)
    self.error = try container.decode(String.self, forKey: .error)
    self.offendingRow = try container.decodeIfPresent([String].self, forKey: .offendingRow) ?? []
    self.offendingRowIndex = try container.decodeIfPresent(Int.self, forKey: .offendingRowIndex)
    self.parsedAt = try container.decode(Date.self, forKey: .parsedAt)
  }
}

/// Actor-isolated JSON-index + file-copy store for pending/failed CSV
/// imports. Device-local; not synced. Lives on disk so the user can quit
/// Moolah and come back to unfinished setup work.
///
/// Layout:
/// ```
/// <directory>/
///   index.json       ← list of PendingSetupFile + FailedImportFile
///   files/
///     <uuid>.csv     ← copy of the original bytes
/// ```
actor ImportStagingStore {

  enum StagingError: Error, Equatable, Sendable {
    case notFound(id: UUID)
    case invalidated
  }

  private let directory: URL
  private let indexURL: URL
  private let filesDirectory: URL
  private let fileManager: FileManager
  private let writeData: @Sendable (Data, URL) throws -> Void
  private let mutationURL: URL
  private let payloadURL: URL
  private var invalidated = false

  init(
    directory: URL,
    fileManager: FileManager = .default,
    writeData: @escaping @Sendable (Data, URL) throws -> Void = { data, url in
      try data.write(to: url, options: .atomic)
    }
  ) throws {
    self.directory = directory
    self.indexURL = directory.appendingPathComponent("index.json")
    self.filesDirectory = directory.appendingPathComponent("files", isDirectory: true)
    self.fileManager = fileManager
    self.writeData = writeData
    self.mutationURL = directory.appendingPathComponent("mutation.json")
    self.payloadURL = directory.appendingPathComponent("mutation-payload")
    // Validate the closest existing ancestor without creating any staging
    // directories. A profile that never stages a file needs no disk entry.
    try Self.validateWritableAncestor(of: filesDirectory, fileManager: fileManager)
  }

  private static func validateWritableAncestor(of url: URL, fileManager: FileManager) throws {
    var candidate = url
    var isDirectory: ObjCBool = false
    while !fileManager.fileExists(atPath: candidate.path, isDirectory: &isDirectory) {
      let parent = candidate.deletingLastPathComponent()
      guard parent != candidate else {
        throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: candidate.path])
      }
      candidate = parent
    }
    guard isDirectory.boolValue, fileManager.isWritableFile(atPath: candidate.path) else {
      throw CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: candidate.path])
    }
  }

  /// Compute the canonical on-disk path for a newly-staged file id. Callers
  /// get this first so the `stagingPath` they store in the index matches the
  /// actual file location.
  func stagingPath(for id: UUID) -> URL {
    filesDirectory.appendingPathComponent("\(id.uuidString).csv")
  }

  // MARK: - Pending

  func stagePending(_ file: PendingSetupFile, data: Data) throws {
    try Task.checkCancellation()
    var index = try load()
    index.pending.removeAll { $0.id == file.id }  // idempotent re-stage
    index.pending.append(file)
    try stagePayload(data, at: file.stagingPath, index: index)
  }

  func pendingFiles() throws -> [PendingSetupFile] {
    try load().pending
  }

  func dismiss(pendingId: UUID) throws {
    var index = try load()
    guard let match = index.pending.first(where: { $0.id == pendingId }) else {
      throw StagingError.notFound(id: pendingId)
    }
    index.pending.removeAll { $0.id == pendingId }
    try dismissPayload(at: match.stagingPath, index: index)
  }

  // MARK: - Failed

  func stageFailed(_ file: FailedImportFile, data: Data) throws {
    try Task.checkCancellation()
    var index = try load()
    index.failed.removeAll { $0.id == file.id }
    index.failed.append(file)
    try stagePayload(data, at: file.stagingPath, index: index)
  }

  func failedFiles() throws -> [FailedImportFile] {
    try load().failed
  }

  /// Reads both staging lists from one index snapshot so callers never
  /// publish a pending list and failed list from different revisions.
  func stagedFiles() throws -> (pending: [PendingSetupFile], failed: [FailedImportFile]) {
    let index = try load()
    return (index.pending, index.failed)
  }

  func dismiss(failedId: UUID) throws {
    var index = try load()
    guard let match = index.failed.first(where: { $0.id == failedId }) else {
      throw StagingError.notFound(id: failedId)
    }
    index.failed.removeAll { $0.id == failedId }
    try dismissPayload(at: match.stagingPath, index: index)
  }

  /// Load the raw bytes of a staged pending file — used when the
  /// user confirms the setup and the pipeline re-runs.
  func data(for pendingId: UUID) throws -> Data {
    let index = try load()
    guard let match = index.pending.first(where: { $0.id == pendingId }) else {
      throw StagingError.notFound(id: pendingId)
    }
    return try Data(contentsOf: match.stagingPath)
  }

  /// Load the raw bytes of a staged failed file — used for the
  /// Retry action in the Failed Files panel.
  func data(forFailedId failedId: UUID) throws -> Data {
    let index = try load()
    guard let match = index.failed.first(where: { $0.id == failedId }) else {
      throw StagingError.notFound(id: failedId)
    }
    return try Data(contentsOf: match.stagingPath)
  }

  // MARK: - File lifecycle

  /// A durable intent makes both payload writes and dismissals recoverable
  /// after an I/O failure or an interrupted app process. The sidecar bytes
  /// survive until the new index and payload changes have both committed.
  private enum MutationKind: String, Codable {
    case stage
    case dismiss
  }

  private struct Mutation: Codable {
    let kind: MutationKind
    let path: URL
    let index: Index
  }

  private func stagePayload(_ data: Data, at path: URL, index: Index) throws {
    try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
    try writeData(data, payloadURL)
    do {
      try writeData(
        JSONEncoder().encode(Mutation(kind: .stage, path: path, index: index)), mutationURL)
    } catch {
      // No intent was committed. A subsequent load can discard the unused
      // sidecar even if removing it now fails.
      do {
        try removeIfPresent(payloadURL)
      } catch {
        stagingLogger.warning(
          "Could not remove uncommitted staging payload: \(error.localizedDescription, privacy: .public)"
        )
      }
      pruneEmptyDirectories()
      throw error
    }
    try recoverMutation()
  }

  private func dismissPayload(at path: URL, index: Index) throws {
    try writeData(
      JSONEncoder().encode(Mutation(kind: .dismiss, path: path, index: index)), mutationURL)
    try recoverMutation()
  }

  /// Finish any committed intent before interpreting the index. A failed
  /// operation retains the intent so opening the store retries it safely.
  private func recoverMutation() throws {
    if fileManager.fileExists(atPath: mutationURL.path) {
      let mutation = try JSONDecoder().decode(Mutation.self, from: Data(contentsOf: mutationURL))
      switch mutation.kind {
      case .stage:
        let data = try Data(contentsOf: payloadURL)
        try fileManager.createDirectory(at: filesDirectory, withIntermediateDirectories: true)
        try writeData(data, mutation.path)
        try save(mutation.index)
      case .dismiss:
        try save(mutation.index)
        if !mutation.index.pending.contains(where: { $0.stagingPath == mutation.path })
          && !mutation.index.failed.contains(where: { $0.stagingPath == mutation.path })
        {
          try removeIfPresent(mutation.path)
        }
      }
      try removeIfPresent(mutationURL)
    }
    try removeIfPresent(payloadURL)
    pruneEmptyDirectories()
  }

  /// Permanent profile removal shares the actor that owns staging writes.
  /// Once this returns, the manager can remove the directory without any
  /// old session being able to recreate it.
  func invalidate() {
    invalidated = true
  }

  private func removeIfPresent(_ path: URL) throws {
    do {
      try fileManager.removeItem(at: path)
    } catch let error as NSError
      where error.domain == NSCocoaErrorDomain && error.code == NSFileNoSuchFileError
    {
      // Already removed.
    }
  }

  private func pruneEmptyDirectories() {
    // rmdir removes only an empty directory, even if another writer made
    // a file between operations. Never recursively remove pending CSVs.
    for url in [filesDirectory, directory] {
      guard Darwin.rmdir(url.path) != 0 else { continue }
      let errorCode = errno
      guard errorCode != ENOENT, errorCode != ENOTEMPTY else { continue }
      stagingLogger.warning(
        "Could not remove empty staging directory: \(errorCode, privacy: .public)")
    }
  }

  // MARK: - Persistence

  private struct Index: Codable {
    var pending: [PendingSetupFile] = []
    var failed: [FailedImportFile] = []
  }

  private func load() throws -> Index {
    guard !invalidated else { throw StagingError.invalidated }
    try recoverMutation()
    guard fileManager.fileExists(atPath: indexURL.path) else { return Index() }
    let data = try Data(contentsOf: indexURL)
    return try JSONDecoder().decode(Index.self, from: data)
  }

  private func save(_ index: Index) throws {
    if index.pending.isEmpty && index.failed.isEmpty {
      try removeIfPresent(indexURL)
      return
    }
    let data = try JSONEncoder().encode(index)
    try writeData(data, indexURL)
  }
}
