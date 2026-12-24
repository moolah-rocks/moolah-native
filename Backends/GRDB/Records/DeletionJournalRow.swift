import Foundation
import GRDB

/// A local deletion marker. Replayable intents are written with the row delete,
/// survive sync-state resets and are cleared on confirmation or local restoration.
/// Local-only tombstones suppress delayed saves and survive confirmation. Leg
/// tombstones are retained for the profile lifetime or until explicit local
/// restoration of that ID, and bulk profile teardown clears both row classes.
/// `(zoneName, recordName)` identifies each marker, so re-deleting is idempotent.
struct DeletionJournalRow: Codable, Sendable, Equatable {
  static let databaseTableName = "deletion_journal"

  /// Real zone name or a sentinel identifying the local marker class.
  var zoneName: String
  /// `CKRecord.ID.recordName` (the prefixed `<RecordType>|<UUID>` form, or a
  /// bare string id for instruments).
  var recordName: String
  /// Record type for replay dispatch and promotion of legacy leg deletions.
  var recordType: String
  /// `Date.timeIntervalSince1970` of when the intent was recorded — for
  /// observability and ordering. A local clock value; never crosses the wire.
  var queuedAt: Double
  /// Fresh local identity for each written intent, even at the same wall-clock
  /// time. Acknowledgements match this generation before retiring the intent.
  var localMutationToken: String

  enum CodingKeys: String, CodingKey {
    case zoneName = "zone_name"
    case recordName = "record_name"
    case recordType = "record_type"
    case queuedAt = "queued_at"
    case localMutationToken = "local_mutation_token"
  }

  enum Columns {
    static let zoneName = Column(CodingKeys.zoneName)
    static let recordName = Column(CodingKeys.recordName)
    static let recordType = Column(CodingKeys.recordType)
    static let queuedAt = Column(CodingKeys.queuedAt)
    static let localMutationToken = Column(CodingKeys.localMutationToken)
  }
}

extension DeletionJournalRow: FetchableRecord {}
extension DeletionJournalRow: PersistableRecord {
  /// Re-recording an existing intent is a no-op overwrite (idempotent delete),
  /// so an `INSERT` that collides on the `(zone_name, record_name)` PK replaces.
  static let persistenceConflictPolicy = PersistenceConflictPolicy(
    insert: .replace, update: .replace)
}

/// Read/write helpers for the deletion journal. Plain strings + a `Database`,
/// so the per-repository delete/create methods can call them inside their own
/// write transaction without importing CloudKit (issue #1090).
enum DeletionJournal {
  /// The `CKRecordZone.ID.zoneName` of the shared profile-index zone — a
  /// frozen CloudKit contract. Profile and shared-instrument records live
  /// here, so the profile-index DB's journal entries carry this zone name.
  static let profileIndexZoneName = "profile-index"

  /// The per-profile data zone name for `profileId`, matching the
  /// `profile-<uuid>` form used by the sync layer. Used by the start-time
  /// replay to resolve the real zone for a per-profile journal entry from the
  /// DB it was read from.
  static func dataZoneName(for profileId: UUID) -> String {
    "profile-\(profileId.uuidString)"
  }

  /// Sentinel `zone_name` stored for per-profile data-zone journal entries
  /// (issue #1090, "Option B"). A per-profile DB only ever holds that one
  /// profile's data-zone deletions, so the real zone (`profile-<id>`) is
  /// implicit in which DB the entry lives in; the repos store this sentinel
  /// and the coordinator resolves the real zone at replay from the DB's
  /// `profileId`. The leading `@` can never collide with a real CloudKit zone
  /// name (`profile-index` / `profile-<uuid>`). The `(zone_name, record_name)`
  /// PK still holds because `record_name` is unique within one profile's DB.
  static let profileDataSentinelZone = "@profile-data"

  /// Local-only per-profile tombstone sentinel. Unlike
  /// `profileDataSentinelZone`, entries with this zone are never replayed as
  /// CloudKit deletes; they only preserve local suppression state for records
  /// whose absence is meaningful even after the synced delete is confirmed.
  /// Leg tombstones live for the lifetime of the profile (or until explicit
  /// local restoration of the same ID), because delayed saves can arrive
  /// after confirmation and a genuine new leg always receives a new UUID.
  static let profileDataLocalTombstoneZone = "@profile-data-local-tombstone"

  /// Profile-index journal entries for local directory removal and an
  /// explicit user's whole-zone deletion. Neither is sent as a record delete.
  static let profileStorageCleanupZone = "@profile-storage-cleanup"
  static let profileZoneDeletionZone = "@profile-zone-deletion"
  /// The durable irreversible cleanup boundary blocks late data handlers
  /// and stale index saves from reopening a deleted profile. Explicit local deletes also suppress stale index saves.
  static let profileRemovedZone = "@profile-removed"
  static let profileLocalTombstoneZone = "@profile-local-tombstone"

  /// Records a deletion intent inside the caller's active write transaction.
  /// MUST be called in the SAME `database.write` that deletes the local row,
  /// so a crash can never land the row-delete without the intent.
  static func record(
    zoneName: String,
    recordName: String,
    recordType: String,
    at date: Date,
    in database: Database
  ) throws {
    try DeletionJournalRow(
      zoneName: zoneName,
      recordName: recordName,
      recordType: recordType,
      queuedAt: date.timeIntervalSince1970,
      localMutationToken: UUID().uuidString
    ).insert(database)
  }

  /// Clears the intent for `(zoneName, recordName)` inside the caller's write
  /// transaction. MUST be called in the SAME `database.write` that (re-)creates
  /// the row, so a re-created record drops its own stale deletion intent before
  /// any replay can fire (D1-b). Idempotent — clearing an absent entry is a
  /// no-op.
  static func clear(
    zoneName: String, recordName: String, in database: Database
  ) throws {
    _ =
      try DeletionJournalRow
      .filter(
        DeletionJournalRow.Columns.zoneName == zoneName
          && DeletionJournalRow.Columns.recordName == recordName
      )
      .deleteAll(database)
  }

  /// Records a per-profile DATA-zone deletion intent under the sentinel zone
  /// (Option B), in the caller's active write transaction. The owning DB holds
  /// exactly one profile's data, so the coordinator resolves the real
  /// `profile-<id>` zone at replay; the repos never need their profileId here.
  static func recordDataDeletion(
    recordName: String, recordType: String, at date: Date, in database: Database
  ) throws {
    try record(
      zoneName: profileDataSentinelZone,
      recordName: recordName,
      recordType: recordType,
      at: date,
      in: database)
  }

  /// Clears a per-profile DATA-zone deletion intent (sentinel zone) in the
  /// caller's write transaction — the D1-b drop a (re-)created data row makes
  /// so a start-time replay can't delete the live record. Idempotent.
  static func clearDataDeletion(
    recordName: String, in database: Database
  ) throws {
    try clear(
      zoneName: profileDataSentinelZone, recordName: recordName, in: database)
  }

  /// Records a per-profile local-only tombstone. These rows share the journal
  /// table's durable `(zone_name, record_name)` key and data-wipe lifecycle, but
  /// the sync coordinator intentionally ignores this sentinel during replay.
  static func recordDataTombstone(
    recordName: String, recordType: String, at date: Date, in database: Database
  ) throws {
    try record(
      zoneName: profileDataLocalTombstoneZone,
      recordName: recordName,
      recordType: recordType,
      at: date,
      in: database)
  }

  /// Clears a per-profile local-only tombstone when the record is explicitly
  /// restored. Each record type defines which restoration paths are valid.
  static func clearDataTombstone(
    recordName: String, in database: Database
  ) throws {
    try clear(
      zoneName: profileDataLocalTombstoneZone, recordName: recordName, in: database)
  }

  /// Returns whether a per-profile local-only tombstone exists.
  static func hasDataTombstone(recordName: String, in database: Database) throws -> Bool {
    try DeletionJournalRow
      .filter(
        DeletionJournalRow.Columns.zoneName == profileDataLocalTombstoneZone
          && DeletionJournalRow.Columns.recordName == recordName
      )
      .fetchCount(database) > 0
  }

  /// Incoming data-zone records with either a pending deletion or a local
  /// tombstone. The composite primary key bounds the lookup to the batch.
  static func deletedDataRecordNames(
    _ recordNames: [String], in database: Database
  ) throws -> Set<String> {
    guard !recordNames.isEmpty else { return [] }
    let zones = [profileDataSentinelZone, profileDataLocalTombstoneZone]
    let batchSize = max(1, database.maximumStatementArgumentCount - zones.count)
    var deletedNames: Set<String> = []
    for offset in stride(from: 0, to: recordNames.count, by: batchSize) {
      let batch = recordNames[offset..<min(offset + batchSize, recordNames.count)]
      let names =
        try DeletionJournalRow
        .filter(zones.contains(DeletionJournalRow.Columns.zoneName))
        .filter(batch.contains(DeletionJournalRow.Columns.recordName))
        .select(DeletionJournalRow.Columns.recordName, as: String.self)
        .fetchAll(database)
      deletedNames.formUnion(names)
    }
    return deletedNames
  }

  /// Deletes every intent in this database. Called by the local bulk-teardown
  /// paths (sign-out / account-switch / zone purge) so a local data wipe also
  /// clears its pending deletions — otherwise stale intents would replay on the
  /// next sign-in (possibly against a different account). MUST run in the SAME
  /// write that wipes the data tables.
  static func clearAll(in database: Database) throws {
    _ = try DeletionJournalRow.deleteAll(database)
  }

  /// All journal entries for diagnostics, oldest first, including local-only
  /// tombstones. The `deletion_journal_by_queued_at` index backs the ordering.
  static func allEntries(in database: Database) throws -> [DeletionJournalRow] {
    try DeletionJournalRow
      .order(DeletionJournalRow.Columns.queuedAt)
      .fetchAll(database)
  }

  /// Read a single journal marker class, including replayable intents and
  /// local-only lifecycle markers.
  static func entries(in database: Database, zoneName: String) throws -> [DeletionJournalRow] {
    try DeletionJournalRow
      .filter(DeletionJournalRow.Columns.zoneName == zoneName)
      .order(DeletionJournalRow.Columns.queuedAt)
      .fetchAll(database)
  }

  /// Confirms sent deletions. Legacy pending leg deletions may predate local
  /// tombstones, so preserve their identity before dropping the replay intent.
  static func confirm(_ replayed: [DeletionJournalRow], in database: Database) throws {
    // The replay queue can exceed SQLite's argument limit. Confirm each
    // composite key in the same write as retiring its replay intent, and
    // compare the replayed row so an old ack cannot clear a later deletion.
    for entry in replayed {
      let current =
        try DeletionJournalRow
        .filter(DeletionJournalRow.Columns.zoneName == entry.zoneName)
        .filter(DeletionJournalRow.Columns.recordName == entry.recordName)
        .fetchOne(database)
      guard current == entry else { continue }
      if entry.zoneName == profileDataSentinelZone,
        entry.recordType == TransactionLegRow.recordType
      {
        try recordDataTombstone(
          recordName: entry.recordName,
          recordType: entry.recordType,
          at: Date(timeIntervalSince1970: entry.queuedAt),
          in: database)
      }
      try clear(zoneName: entry.zoneName, recordName: entry.recordName, in: database)
    }
  }

  /// Clears the intents for the given `(zoneName, recordName)` pairs (e.g. after
  /// their `.deleteRecord` was confirmed sent). Idempotent.
  static func clear(
    _ keys: [(zoneName: String, recordName: String)], in database: Database
  ) throws {
    for key in keys {
      try clear(zoneName: key.zoneName, recordName: key.recordName, in: database)
    }
  }
}
