import Foundation
import Testing

@testable import Moolah

@Suite("ImportStagingStore")
struct ImportStagingStoreTests {

  private func tempDirectory() -> URL {
    TemporaryTestStorage.directory
      .appendingPathComponent("staging-\(UUID().uuidString)", isDirectory: true)
  }

  private func cleanup(_ url: URL) {
    try? FileManager.default.removeItem(at: url)
  }

  @Test("empty directory returns empty pending and failed lists")
  func emptyDirectoryReturnsEmptyLists() async throws {
    let dir = tempDirectory()
    defer { cleanup(dir) }
    let store = try ImportStagingStore(directory: dir)
    let pending = try await store.pendingFiles()
    let failed = try await store.failedFiles()
    #expect(pending.isEmpty)
    #expect(failed.isEmpty)
  }

  @Test
  func openingStoreDoesNotCreateStagingDirectory() async throws {
    let dir = tempDirectory()
    defer { cleanup(dir) }
    let store = try ImportStagingStore(directory: dir)
    _ = try await store.stagedFiles()
    #expect(!FileManager.default.fileExists(atPath: dir.path))
  }

  @Test
  func corruptedIndexDoesNotLeaveNewUntrackedPayload() async throws {
    let dir = tempDirectory()
    defer { cleanup(dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try Data("invalid index".utf8).write(to: dir.appending(path: "index.json"))
    let store = try ImportStagingStore(directory: dir)
    let id = UUID()
    let path = await store.stagingPath(for: id)
    let file = FailedImportFile(
      id: id, originalFilename: "bad.csv", stagingPath: path,
      error: "test", parsedAt: Date())
    await #expect(throws: DecodingError.self) {
      try await store.stageFailed(file, data: Data("test".utf8))
    }
    #expect(!FileManager.default.fileExists(atPath: path.path))
  }

  @Test
  func dismissingLastFileRemovesEmptyStagingDirectory() async throws {
    let dir = tempDirectory()
    defer { cleanup(dir) }
    let store = try ImportStagingStore(directory: dir)
    let id = UUID()
    let path = await store.stagingPath(for: id)
    let file = FailedImportFile(
      id: id, originalFilename: "bad.csv", stagingPath: path,
      error: "test", parsedAt: Date())
    try await store.stageFailed(file, data: Data("test".utf8))
    try await store.dismiss(failedId: id)
    #expect(!FileManager.default.fileExists(atPath: dir.path))
  }

  @Test
  func dismissingOneFilePreservesOtherPendingData() async throws {
    let dir = tempDirectory()
    defer { cleanup(dir) }
    let store = try ImportStagingStore(directory: dir)
    let firstId = UUID()
    let secondId = UUID()
    let first = FailedImportFile(
      id: firstId, originalFilename: "first.csv",
      stagingPath: await store.stagingPath(for: firstId),
      error: "test", parsedAt: Date())
    let second = FailedImportFile(
      id: secondId, originalFilename: "second.csv",
      stagingPath: await store.stagingPath(for: secondId),
      error: "test", parsedAt: Date())
    let remaining = Data("remaining".utf8)
    try await store.stageFailed(first, data: Data("first".utf8))
    try await store.stageFailed(second, data: remaining)
    try await store.dismiss(failedId: firstId)
    #expect(try await store.data(forFailedId: secondId) == remaining)
  }

  @Test("stagePending persists the file and its entry survives re-opening the store")
  func stagePendingRoundTrip() async throws {
    let dir = tempDirectory()
    defer { cleanup(dir) }
    let firstStore = try ImportStagingStore(directory: dir)
    let id = UUID()
    let stagingPath = await firstStore.stagingPath(for: id)
    let file = PendingSetupFile(
      id: id,
      originalFilename: "cba.csv",
      stagingPath: stagingPath,
      securityScopedBookmark: nil,
      detectedParserIdentifier: "generic-bank",
      detectedHeaders: ["date", "amount", "description", "balance"],
      parsedAt: Date(timeIntervalSince1970: 1_700_000_000),
      sourceBookmark: nil)
    let bytes = Data("Date,Description,Amount,Balance\n02/04/2024,COFFEE,-5.50,994.50\n".utf8)
    try await firstStore.stagePending(file, data: bytes)
    // Same bytes on disk
    let read = try Data(contentsOf: stagingPath)
    #expect(read == bytes)
    // New store instance reads the index back
    let secondStore = try ImportStagingStore(directory: dir)
    let pending = try await secondStore.pendingFiles()
    #expect(pending.count == 1)
    #expect(pending[0].id == id)
    #expect(pending[0].detectedHeaders == ["date", "amount", "description", "balance"])
  }

  @Test("stageFailed persists the failed-file record with offending row")
  func stageFailedRoundTrip() async throws {
    let dir = tempDirectory()
    defer { cleanup(dir) }
    let store = try ImportStagingStore(directory: dir)
    let id = UUID()
    let path = await store.stagingPath(for: id)
    let file = FailedImportFile(
      id: id,
      originalFilename: "bad.csv",
      stagingPath: path,
      error: "invalid date: foo",
      offendingRow: ["foo", "bar"],
      offendingRowIndex: 3,
      parsedAt: Date())
    try await store.stageFailed(file, data: Data("hi".utf8))
    let failed = try await store.failedFiles()
    #expect(failed.count == 1)
    #expect(failed[0].offendingRow == ["foo", "bar"])
    #expect(failed[0].offendingRowIndex == 3)
  }

  @Test("dismiss removes the record and deletes the file on disk")
  func dismissPendingRemovesFromIndexAndDisk() async throws {
    let dir = tempDirectory()
    defer { cleanup(dir) }
    let store = try ImportStagingStore(directory: dir)
    let id = UUID()
    let path = await store.stagingPath(for: id)
    let file = PendingSetupFile(
      id: id, originalFilename: "x", stagingPath: path,
      securityScopedBookmark: nil, detectedParserIdentifier: nil,
      detectedHeaders: [], parsedAt: Date(), sourceBookmark: nil)
    try await store.stagePending(file, data: Data("hi".utf8))
    try await store.dismiss(pendingId: id)
    let pending = try await store.pendingFiles()
    #expect(pending.isEmpty)
    #expect(FileManager.default.fileExists(atPath: path.path) == false)
  }

  @Test("dismiss of an unknown id throws notFound")
  func dismissUnknownIdThrows() async throws {
    let dir = tempDirectory()
    defer { cleanup(dir) }
    let store = try ImportStagingStore(directory: dir)
    let id = UUID()
    await #expect(throws: ImportStagingStore.StagingError.notFound(id: id)) {
      try await store.dismiss(pendingId: id)
    }
  }

  @Test("stagePending is idempotent when called with the same id twice")
  func stagePendingIdempotent() async throws {
    let dir = tempDirectory()
    defer { cleanup(dir) }
    let store = try ImportStagingStore(directory: dir)
    let id = UUID()
    let path = await store.stagingPath(for: id)
    let first = PendingSetupFile(
      id: id, originalFilename: "a.csv", stagingPath: path,
      securityScopedBookmark: nil, detectedParserIdentifier: nil,
      detectedHeaders: ["date"], parsedAt: Date(), sourceBookmark: nil)
    try await store.stagePending(first, data: Data("one".utf8))
    var second = first
    second.detectedHeaders = ["date", "amount"]
    try await store.stagePending(second, data: Data("two".utf8))
    let pending = try await store.pendingFiles()
    #expect(pending.count == 1)
    #expect(pending[0].detectedHeaders == ["date", "amount"])
    #expect(try Data(contentsOf: path) == Data("two".utf8))
  }

  @Test("data(for:) returns the bytes of a previously-staged pending file")
  func dataForReturnsBytes() async throws {
    let dir = tempDirectory()
    defer { cleanup(dir) }
    let store = try ImportStagingStore(directory: dir)
    let id = UUID()
    let path = await store.stagingPath(for: id)
    let bytes = Data("Date,Description,Amount,Balance\n".utf8)
    let file = PendingSetupFile(
      id: id, originalFilename: "a.csv", stagingPath: path,
      securityScopedBookmark: nil, detectedParserIdentifier: nil,
      detectedHeaders: [], parsedAt: Date(), sourceBookmark: nil)
    try await store.stagePending(file, data: bytes)
    let loaded = try await store.data(for: id)
    #expect(loaded == bytes)
  }

  @Test
  func indexWriteFailureIsRecoveredOnReopen() async throws {
    let directory = tempDirectory()
    defer { cleanup(directory) }
    let store = try ImportStagingStore(directory: directory) { data, url in
      if url.lastPathComponent == "index.json" { throw CocoaError(.fileWriteNoPermission) }
      try data.write(to: url, options: .atomic)
    }
    let id = UUID()
    let file = FailedImportFile(
      id: id, originalFilename: "test.csv", stagingPath: await store.stagingPath(for: id),
      error: "test", parsedAt: Date())
    let bytes = Data("bytes".utf8)
    await #expect(throws: CocoaError.self) {
      try await store.stageFailed(file, data: bytes)
    }
    #expect(FileManager.default.fileExists(atPath: directory.appending(path: "mutation.json").path))
    let reopened = try ImportStagingStore(directory: directory)
    #expect(try await reopened.data(forFailedId: id) == bytes)
    #expect(
      !FileManager.default.fileExists(atPath: directory.appending(path: "mutation.json").path))
  }

  @Test
  func payloadDeletionFailureIsRecoverableOnReopen() async throws {
    let directory = tempDirectory()
    defer { cleanup(directory) }
    let manager = FailingPayloadRemovalFileManager()
    let store = try ImportStagingStore(directory: directory, fileManager: manager)
    let id = UUID()
    let file = FailedImportFile(
      id: id, originalFilename: "test.csv", stagingPath: await store.stagingPath(for: id),
      error: "test", parsedAt: Date())
    try await store.stageFailed(file, data: Data("bytes".utf8))
    await #expect(throws: CocoaError.self) { try await store.dismiss(failedId: id) }
    #expect(FileManager.default.fileExists(atPath: file.stagingPath.path))
    #expect(FileManager.default.fileExists(atPath: directory.appending(path: "mutation.json").path))
    let reopened = try ImportStagingStore(directory: directory)
    #expect(try await reopened.failedFiles().isEmpty)
    #expect(!FileManager.default.fileExists(atPath: directory.path))
  }

}

private final class FailingPayloadRemovalFileManager: FileManager {
  override func removeItem(at url: URL) throws {
    if url.pathExtension == "csv" { throw CocoaError(.fileWriteNoPermission) }
    try super.removeItem(at: url)
  }
}

extension FailingPayloadRemovalFileManager: @unchecked Sendable {}
