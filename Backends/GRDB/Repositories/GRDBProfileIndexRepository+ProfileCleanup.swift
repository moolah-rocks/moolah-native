import Foundation
import GRDB

extension GRDBProfileIndexRepository {
  struct LifecycleSnapshot: Sendable {
    let profiles: [Profile]
    let pendingCleanupIDs: [UUID]
  }

  func lifecycleSnapshot() async throws -> LifecycleSnapshot {
    try await database.read { database in
      let profiles = try ProfileRow.order(ProfileRow.Columns.createdAt.asc).fetchAll(database)
      let cleanup = try DeletionJournal.entries(
        in: database, zoneName: DeletionJournal.profileStorageCleanupZone)
      return LifecycleSnapshot(
        profiles: profiles.map { $0.toDomain() },
        pendingCleanupIDs: cleanup.compactMap { UUID(uuidString: $0.recordName) })
    }
  }

  func wipeProfileRowsForAccountReset(in database: Database) throws {
    let profileIDs = try ProfileRow.select(ProfileRow.Columns.id, as: UUID.self).fetchAll(
      database)
    let pendingCleanup = try DeletionJournal.entries(
      in: database, zoneName: DeletionJournal.profileStorageCleanupZone)
    _ = try ProfileRow.deleteAll(database)
    // Never replay prior-account CloudKit deletion intents. Local storage
    // cleanup survives interruption and cannot issue a remote deletion.
    try DeletionJournal.clearAll(in: database)
    for id in profileIDs { try recordProfileCleanup(id: id, in: database) }
    for intent in pendingCleanup { try intent.insert(database) }
  }

  /// Removal markers made during a full account/index reset belong to
  /// the old account. Clear them after all files and old sync state are
  /// removed, before admitting any records from the new account.
  func clearResetRemovalMarkers() async throws {
    try await database.write { database in
      _ =
        try DeletionJournalRow
        .filter(DeletionJournalRow.Columns.zoneName == DeletionJournal.profileRemovedZone)
        .deleteAll(database)
    }
  }

  func recordProfileCleanup(id: UUID, in database: Database) throws {
    guard try !isProfileRemoved(id: id, in: database) else { return }
    try DeletionJournal.record(
      zoneName: DeletionJournal.profileStorageCleanupZone,
      recordName: id.uuidString,
      recordType: ProfileRow.recordType,
      at: Date(),
      in: database)
  }

  func clearProfileCleanup(id: UUID, in database: Database) throws {
    for zone in [DeletionJournal.profileStorageCleanupZone, DeletionJournal.profileRemovedZone] {
      try DeletionJournal.clear(zoneName: zone, recordName: id.uuidString, in: database)
    }
  }

  /// Fresh profiles have new UUIDs. A remote save of a locally deleted
  /// profile is a stale echo, even after the CloudKit delete is acknowledged.
  func isLocallyDeletedProfile(id: UUID, in database: Database) throws -> Bool {
    let localZones = [
      DeletionJournal.profileLocalTombstoneZone, DeletionJournal.profileRemovedZone,
    ]
    let localTombstone =
      localZones.contains(DeletionJournalRow.Columns.zoneName)
      && DeletionJournalRow.Columns.recordName == id.uuidString
    let pendingDelete =
      DeletionJournalRow.Columns.zoneName == DeletionJournal.profileIndexZoneName
      && DeletionJournalRow.Columns.recordName == ProfileRow.recordName(for: id)
    return try DeletionJournalRow.filter(localTombstone || pendingDelete).fetchCount(database) > 0
  }

  /// The caller has already authorized deletion. Record an intent even
  /// when the index row disappeared before the caller's delete ran.
  func beginProfileCleanup(id: UUID) async throws -> Bool {
    try await database.write { database in
      guard try ProfileRow.fetchOne(database, key: id) == nil else { return false }
      if try hasPendingCleanup(id: id, in: database) { return true }
      guard try !isProfileRemoved(id: id, in: database) else { return false }
      try recordProfileCleanup(id: id, in: database)
      return true
    }
  }

  /// Commit the irreversible removal boundary before touching files. A
  /// failure or crash after this boundary cannot let a delayed remote save
  /// resurrect a profile whose files may already have been removed.
  func commitProfileCleanup(id: UUID) async throws -> Bool {
    try await database.write { database in
      guard try ProfileRow.fetchOne(database, key: id) == nil,
        try hasPendingCleanup(id: id, in: database)
      else { return false }
      try DeletionJournal.record(
        zoneName: DeletionJournal.profileRemovedZone,
        recordName: id.uuidString,
        recordType: ProfileRow.recordType,
        at: Date(),
        in: database)
      return true
    }
  }

  private func hasPendingCleanup(id: UUID, in database: Database) throws -> Bool {
    try DeletionJournalRow
      .filter(DeletionJournalRow.Columns.zoneName == DeletionJournal.profileStorageCleanupZone)
      .filter(DeletionJournalRow.Columns.recordName == id.uuidString)
      .fetchCount(database) > 0
  }

  private func isProfileRemoved(id: UUID, in database: Database) throws -> Bool {
    try DeletionJournalRow
      .filter(DeletionJournalRow.Columns.zoneName == DeletionJournal.profileRemovedZone)
      .filter(DeletionJournalRow.Columns.recordName == id.uuidString)
      .fetchCount(database) > 0
  }

  /// Serialize local file removal with index writes. The cleanup marker is
  /// retired only when every path was removed; a reinsert preserves its data.
  func completeProfileCleanup(id: UUID, action: @Sendable () throws -> Void) async throws -> Bool {
    try await database.write { database in
      guard try ProfileRow.fetchOne(database, key: id) == nil,
        try hasPendingCleanup(id: id, in: database),
        try isProfileRemoved(id: id, in: database)
      else { return false }
      try action()
      try DeletionJournal.clear(
        zoneName: DeletionJournal.profileStorageCleanupZone,
        recordName: id.uuidString,
        in: database)
      return true
    }
  }

  func isProfileStorageUnavailableSync(id: UUID) throws -> Bool {
    try database.read { database in
      let zones = [DeletionJournal.profileStorageCleanupZone, DeletionJournal.profileRemovedZone]
      return try DeletionJournalRow
        .filter(zones.contains(DeletionJournalRow.Columns.zoneName))
        .filter(DeletionJournalRow.Columns.recordName == id.uuidString)
        .fetchCount(database) > 0
    }
  }

  func zoneDeletionIntentIfAbsent(id: UUID) async throws -> DeletionJournalRow? {
    try await database.read { database in
      guard try ProfileRow.fetchOne(database, key: id) == nil,
        try !hasPendingCleanup(id: id, in: database)
      else { return nil }
      return
        try DeletionJournalRow
        .filter(DeletionJournalRow.Columns.zoneName == DeletionJournal.profileZoneDeletionZone)
        .filter(DeletionJournalRow.Columns.recordName == id.uuidString)
        .fetchOne(database)
    }
  }

  func pendingProfileZoneDeletions() async throws -> [DeletionJournalRow] {
    try await database.read { database in
      try DeletionJournal.entries(in: database, zoneName: DeletionJournal.profileZoneDeletionZone)
    }
  }

  func confirmProfileZoneDeletion(_ intent: DeletionJournalRow) async throws {
    try await database.write { database in
      try DeletionJournal.confirm([intent], in: database)
    }
  }
}
