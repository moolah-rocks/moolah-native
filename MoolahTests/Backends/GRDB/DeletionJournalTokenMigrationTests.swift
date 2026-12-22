import Foundation
import GRDB
import Testing

@testable import Moolah

@Suite("Deletion journal mutation-token migration")
struct DeletionJournalTokenMigrationTests {
  @Test("Existing intents survive the local token migration", arguments: [false, true])
  func legacyIntentMigrates(index: Bool) throws {
    let queue = try DatabaseQueue()
    let migrator = index ? ProfileIndexSchema.migrator : ProfileSchema.migrator
    let previous = index ? "v11_default_tax_owner" : "v30_transaction_import_origin_index"
    let zoneName =
      index ? DeletionJournal.profileIndexZoneName : DeletionJournal.profileDataSentinelZone
    let recordType = index ? ProfileRow.recordType : TransactionLegRow.recordType
    let recordName = "\(recordType)|\(UUID())"
    let date = Date(timeIntervalSince1970: 1_700_000_000)
    try migrator.migrate(queue, upTo: previous)
    try queue.write { database in
      try database.execute(
        sql: """
          INSERT INTO deletion_journal (zone_name, record_name, record_type, queued_at)
          VALUES (?, ?, ?, ?)
          """,
        arguments: [zoneName, recordName, recordType, date.timeIntervalSince1970])
    }

    try migrator.migrate(queue)
    let legacy = try queue.read { try DeletionJournal.entries(in: $0, zoneName: zoneName) }
    #expect(legacy.map(\.recordName) == [recordName])
    #expect(legacy.map(\.localMutationToken) == [""])

    try queue.write { database in
      try DeletionJournal.record(
        zoneName: zoneName, recordName: recordName, recordType: recordType, at: date, in: database)
      try DeletionJournal.confirm(legacy, in: database)
    }
    let latest = try queue.read { try DeletionJournal.entries(in: $0, zoneName: zoneName) }
    #expect(latest.map(\.recordName) == [recordName])
    #expect(latest.first?.localMutationToken.isEmpty == false)
  }
}
