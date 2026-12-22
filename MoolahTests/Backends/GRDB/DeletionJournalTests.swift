import Foundation
import GRDB
import SQLite3
import Testing

@testable import Moolah

/// Tests for the `deletion_journal` table + `DeletionJournal` helper (issue
/// #1090) — record / clear / list / idempotent re-record — against a migrated
/// in-memory profile database.
@Suite("DeletionJournal storage")
struct DeletionJournalTests {
  private static let zone = "profile-AAAA"
  private static let date = Date(timeIntervalSince1970: 1_700_000_000)

  private func makeDatabase() throws -> DatabaseQueue {
    try ProfileDatabase.openInMemory()
  }

  @Test("a recorded intent is listed")
  func recordThenList() async throws {
    let database = try makeDatabase()
    try await database.write { database in
      try DeletionJournal.record(
        zoneName: Self.zone, recordName: "AccountRecord|1", recordType: "AccountRecord",
        at: Self.date, in: database)
    }
    let entries = try await database.read { try DeletionJournal.allEntries(in: $0) }
    #expect(entries.count == 1)
    #expect(entries.first?.zoneName == Self.zone)
    #expect(entries.first?.recordName == "AccountRecord|1")
    #expect(entries.first?.recordType == "AccountRecord")
  }

  @Test("clear removes only the matching (zone, recordName)")
  func clearRemovesMatch() async throws {
    let database = try makeDatabase()
    try await database.write { database in
      try DeletionJournal.record(
        zoneName: Self.zone, recordName: "A|1", recordType: "AccountRecord",
        at: Self.date, in: database)
      try DeletionJournal.record(
        zoneName: Self.zone, recordName: "A|2", recordType: "AccountRecord",
        at: Self.date, in: database)
      try DeletionJournal.clear(zoneName: Self.zone, recordName: "A|1", in: database)
    }
    let entries = try await database.read { try DeletionJournal.allEntries(in: $0) }
    #expect(entries.map(\.recordName) == ["A|2"])
  }

  @Test("re-recording the same key is idempotent (one row, replaced)")
  func reRecordIsIdempotent() async throws {
    let database = try makeDatabase()
    try await database.write { database in
      try DeletionJournal.record(
        zoneName: Self.zone, recordName: "A|1", recordType: "AccountRecord",
        at: Self.date, in: database)
      // Same PK, later timestamp — must replace, not throw or duplicate.
      try DeletionJournal.record(
        zoneName: Self.zone, recordName: "A|1", recordType: "AccountRecord",
        at: Self.date.addingTimeInterval(60), in: database)
    }
    let entries = try await database.read { try DeletionJournal.allEntries(in: $0) }
    #expect(entries.count == 1)
    #expect(entries.first?.queuedAt == Self.date.addingTimeInterval(60).timeIntervalSince1970)
  }

  @Test("the same recordName in different zones are distinct entries")
  func zoneIsPartOfKey() async throws {
    let database = try makeDatabase()
    try await database.write { database in
      try DeletionJournal.record(
        zoneName: "profile-A", recordName: "A|1", recordType: "AccountRecord",
        at: Self.date, in: database)
      try DeletionJournal.record(
        zoneName: "profile-B", recordName: "A|1", recordType: "AccountRecord",
        at: Self.date, in: database)
    }
    let entries = try await database.read { try DeletionJournal.allEntries(in: $0) }
    #expect(entries.count == 2)
  }

  @Test("recordDataDeletion stores the sentinel zone; clearDataDeletion removes it")
  func dataDeletionHelpersUseSentinelZone() async throws {
    let database = try makeDatabase()
    try await database.write { database in
      try DeletionJournal.recordDataDeletion(
        recordName: "AccountRecord|1", recordType: "AccountRecord",
        at: Self.date, in: database)
    }
    let entry = try await database.read { try DeletionJournal.allEntries(in: $0).first }
    #expect(entry?.zoneName == DeletionJournal.profileDataSentinelZone)
    #expect(entry?.recordName == "AccountRecord|1")

    try await database.write { database in
      try DeletionJournal.clearDataDeletion(recordName: "AccountRecord|1", in: database)
    }
    let remaining = try await database.read { try DeletionJournal.allEntries(in: $0) }
    #expect(remaining.isEmpty)
  }

  @Test("clear batch removes all listed keys, leaves others")
  func clearBatch() async throws {
    let database = try makeDatabase()
    try await database.write { database in
      for index in 0..<3 {
        try DeletionJournal.record(
          zoneName: Self.zone, recordName: "A|\(index)", recordType: "AccountRecord",
          at: Self.date, in: database)
      }
      try DeletionJournal.clear(
        [(zoneName: Self.zone, recordName: "A|0"), (zoneName: Self.zone, recordName: "A|2")],
        in: database)
    }
    let entries = try await database.read { try DeletionJournal.allEntries(in: $0) }
    #expect(entries.map(\.recordName) == ["A|1"])
  }

  @Test("Confirming a legacy pending leg deletion preserves a local tombstone")
  func confirmLegacyLegDeletionPreservesTombstone() async throws {
    let database = try ProfileDatabase.openInMemory()
    let row = ProfileDataSyncHandlerTestSupport.transactionLegRow(
      id: UUID(), transactionId: UUID(), accountId: nil, quantity: 100)
    let recordName = row.recordName
    try await database.write { database in
      try DeletionJournal.recordDataDeletion(
        recordName: recordName, recordType: TransactionLegRow.recordType,
        at: Self.date, in: database)
      try DeletionJournal.confirm(
        DeletionJournal.entries(in: database, zoneName: DeletionJournal.profileDataSentinelZone),
        in: database)
    }
    let entries = try await database.read { try DeletionJournal.allEntries(in: $0) }
    #expect(entries.map(\.zoneName) == [DeletionJournal.profileDataLocalTombstoneZone])
    let repo = GRDBTransactionLegRepository(database: database)
    try repo.applyRemoteChangesSync(saved: [row], deleted: [])
    let resurrected = try await database.read { try TransactionLegRow.fetchOne($0, key: row.id) }
    #expect(resurrected == nil)
  }

  @Test(
    "An old confirmation leaves a newer deletion replayable",
    arguments: [DeletionJournal.profileDataSentinelZone, DeletionJournal.profileIndexZoneName])
  func oldConfirmationPreservesNewerIntent(zoneName: String) async throws {
    let isDataZone = zoneName == DeletionJournal.profileDataSentinelZone
    let database = try isDataZone ? makeDatabase() : ProfileIndexDatabase.openInMemory()
    let recordType = isDataZone ? TransactionLegRow.recordType : ProfileRow.recordType
    let recordName = "\(recordType)|\(UUID())"
    let newer = try await database.write { database in
      try DeletionJournal.record(
        zoneName: zoneName, recordName: recordName, recordType: recordType,
        at: Self.date, in: database)
      let replayed = try DeletionJournal.entries(in: database, zoneName: zoneName)
      // Restoration clears the first intent; a subsequent delete creates a
      // distinct intent before the first replay's acknowledgement arrives.
      try DeletionJournal.clear(zoneName: zoneName, recordName: recordName, in: database)
      try DeletionJournal.record(
        zoneName: zoneName, recordName: recordName, recordType: recordType,
        at: Self.date, in: database)
      let latest = try DeletionJournal.entries(in: database, zoneName: zoneName)
      #expect(latest.map(\.localMutationToken) != replayed.map(\.localMutationToken))
      try DeletionJournal.confirm(replayed, in: database)
      return try DeletionJournal.allEntries(in: database)
    }
    #expect(newer.map(\.queuedAt) == [Self.date.timeIntervalSince1970])
    #expect(newer.map(\.zoneName) == [zoneName])
  }

  @Test("Deleted-record lookup spans batches smaller than SQLite's argument limit")
  func deletedRecordLookupBatchesArguments() async throws {
    let database = try makeDatabase()
    let names = (0..<25).map { "TransactionLegRecord|\($0)" }
    let first = try #require(names.first)
    let last = try #require(names.last)
    let found = try await database.write { database in
      let limit = sqlite3_limit(database.sqliteConnection, SQLITE_LIMIT_VARIABLE_NUMBER, 12)
      defer { _ = sqlite3_limit(database.sqliteConnection, SQLITE_LIMIT_VARIABLE_NUMBER, limit) }
      try DeletionJournal.recordDataDeletion(
        recordName: first, recordType: TransactionLegRow.recordType, at: Self.date, in: database)
      try DeletionJournal.recordDataTombstone(
        recordName: last, recordType: TransactionLegRow.recordType, at: Self.date, in: database)
      return try DeletionJournal.deletedDataRecordNames(names, in: database)
    }
    #expect(found == [first, last])
  }

  @Test("A large replay confirmation retires every legacy leg intent")
  func largeConfirmationPromotesLegacyIntents() async throws {
    let database = try makeDatabase()
    let names = (0..<25).map { "TransactionLegRecord|\($0)" }
    try await database.write { database in
      let limit = sqlite3_limit(database.sqliteConnection, SQLITE_LIMIT_VARIABLE_NUMBER, 12)
      defer { _ = sqlite3_limit(database.sqliteConnection, SQLITE_LIMIT_VARIABLE_NUMBER, limit) }
      for recordName in names {
        try DeletionJournal.recordDataDeletion(
          recordName: recordName, recordType: TransactionLegRow.recordType, at: Self.date,
          in: database)
      }
      try DeletionJournal.confirm(
        DeletionJournal.entries(in: database, zoneName: DeletionJournal.profileDataSentinelZone),
        in: database)
    }
    let entries = try await database.read { try DeletionJournal.allEntries(in: $0) }
    #expect(Set(entries.map(\.recordName)) == Set(names))
    #expect(Set(entries.map(\.zoneName)) == [DeletionJournal.profileDataLocalTombstoneZone])
  }

  @Test("The replay lookup searches one zone without scanning local tombstones")
  func replayLookupUsesPrimaryKey() async throws {
    let database = try ProfileDatabase.openInMemory()
    let plan = try await database.read { database in
      try Row.fetchAll(
        database,
        sql: """
          EXPLAIN QUERY PLAN SELECT * FROM deletion_journal
          WHERE zone_name = ? ORDER BY queued_at
          """,
        arguments: [DeletionJournal.profileDataSentinelZone]
      ).map { $0[3] as String }
    }
    // Only the pending replay rows are sorted; the much larger local tombstone
    // zone is excluded by its primary-key prefix before sorting.
    #expect(plan.contains { $0.contains("SEARCH deletion_journal USING PRIMARY KEY") })
    #expect(!plan.contains { $0.contains("SCAN deletion_journal") })
  }

  @Test("The removed-leg lookup uses the composite deletion-journal primary key")
  func deletedLegLookupUsesPrimaryKey() async throws {
    let database = try ProfileDatabase.openInMemory()
    let plan = try await database.read { database in
      try Row.fetchAll(
        database,
        sql: """
          EXPLAIN QUERY PLAN SELECT record_name FROM deletion_journal
          WHERE zone_name IN (?, ?) AND record_name IN (?, ?)
          """,
        arguments: [
          DeletionJournal.profileDataSentinelZone, DeletionJournal.profileDataLocalTombstoneZone,
          "TransactionLegRecord|1", "TransactionLegRecord|2",
        ]
      ).map { $0[3] as String }
    }
    #expect(plan.contains { $0.contains("SEARCH deletion_journal USING PRIMARY KEY") })
    #expect(!plan.contains { $0.contains("SCAN deletion_journal") })
  }

}
