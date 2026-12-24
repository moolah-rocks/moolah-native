// MoolahTests/Backends/GRDB/ProfileIndexRollbackTests.swift

import Foundation
import GRDB
import Testing

@testable import Moolah

/// Rollback contract tests for the multi-statement writes on
/// `GRDBProfileIndexRepository`. Mirrors `CSVImportRollbackTests` —
/// every multi-statement write must roll back atomically when any
/// statement throws, so prior on-disk state survives byte-equal.
///
/// The repo's `applyRemoteChangesSync` and `upsert` both touch more
/// than one row in their `database.write` closures (a saved-row
/// upsert paired with deletes; an existing-row lookup paired with the
/// upsert). Each test installs a `BEFORE INSERT` trigger that aborts
/// when a sentinel `label` value lands, drives the production code
/// path through the failure, and asserts the prior row is unchanged.
@Suite("Profile-index GRDB rollback contracts")
struct ProfileIndexRollbackTests {

  // MARK: - applyRemoteChangesSync

  @Test
  func applyRemoteChangesRollsBackOnFailure() async throws {
    let database = try ProfileIndexDatabase.openInMemory()
    let repo = GRDBProfileIndexRepository(database: database)
    let priorId = UUID()
    let prior = makeRow(id: priorId, label: "prior-label")
    try await database.write { database in
      try prior.insert(database)
    }

    // Trigger that aborts any insert whose `label` matches the
    // sentinel. The first row in the batch upserts successfully (it
    // already exists, so SQLite resolves the conflict via UPDATE);
    // the second row's INSERT trips the trigger inside
    // `applyRemoteChangesSync`'s single transaction so all statements
    // (including the upsert that already touched the prior row) must
    // roll back.
    try await database.write { database in
      try database.execute(
        sql: """
          CREATE TRIGGER fail_profile_upsert
          BEFORE INSERT ON profile
          WHEN NEW.label = '___FAIL___'
          BEGIN
              SELECT RAISE(ABORT, 'forced failure for rollback test');
          END;
          """)
    }

    let mutating = makeRow(id: priorId, label: "mutated-prior")
    let failing = makeRow(id: UUID(), label: "___FAIL___")
    do {
      try repo.applyRemoteChangesSync(saved: [mutating, failing], deleted: [])
      Issue.record("applyRemoteChangesSync should have thrown but did not")
    } catch {
      // Expected — trigger raises ABORT.
    }

    // The prior row's label survives byte-equal — the mutated value
    // from the failed batch did NOT land on disk.
    let surviving = try #require(try repo.fetchRowSync(id: priorId))
    #expect(surviving.label == "prior-label")
    // And no new rows were created either.
    #expect(try repo.allRowIdsSync() == [priorId])
  }

  // MARK: - upsert

  @Test
  func upsertRollsBackOnFailure() async throws {
    let database = try ProfileIndexDatabase.openInMemory()
    let repo = GRDBProfileIndexRepository(database: database)
    let priorId = UUID()
    let prior = makeRow(id: priorId, label: "prior-label")
    try await database.write { database in
      try prior.insert(database)
    }

    // Trigger that aborts an INSERT whose `label` matches the
    // sentinel. `upsert` first reads the existing row, then issues an
    // upsert; SQLite's upsert resolves a PK conflict via UPDATE, but
    // the trigger fires on the INSERT side of the upsert path. We
    // assert that even when the write fails, prior state is intact.
    try await database.write { database in
      try database.execute(
        sql: """
          CREATE TRIGGER fail_profile_domain_upsert
          BEFORE INSERT ON profile
          WHEN NEW.label = '___FAIL___'
          BEGIN
              SELECT RAISE(ABORT, 'forced failure for rollback test');
          END;
          """)
    }

    let domain = Profile(
      id: priorId,
      label: "___FAIL___",
      currencyCode: "AUD",
      financialYearStartMonth: 7,
      createdAt: Date(timeIntervalSince1970: 1_700_000_000))
    do {
      try await repo.upsert(domain)
      Issue.record("upsert should have thrown but did not")
    } catch {
      // Expected — trigger raises ABORT.
    }

    let surviving = try #require(try repo.fetchRowSync(id: priorId))
    #expect(surviving.label == "prior-label")
    #expect(try repo.allRowIdsSync() == [priorId])
  }

  // MARK: - mergeDataFormatVersionSync

  @Test
  func mergeDataFormatVersionSyncRollsBackOnUpdateFailure() async throws {
    let database = try ProfileIndexDatabase.openInMemory()
    let repo = GRDBProfileIndexRepository(database: database)
    let id = UUID()
    try await repo.upsert(
      Profile(
        id: id,
        label: "stable",
        currencyCode: "AUD",
        financialYearStartMonth: 7,
        createdAt: Date(timeIntervalSince1970: 1_700_000_000),
        dataFormatVersion: 0))

    // `mergeDataFormatVersionSync` runs fetchOne + conditional updateAll
    // inside a single `database.write`. A `BEFORE UPDATE OF
    // data_format_version` trigger that aborts forces the update half to
    // throw — the surrounding write closure must roll back so the
    // pre-existing `data_format_version = 0` survives byte-equal.
    try await database.write { database in
      try database.execute(
        sql: """
          CREATE TRIGGER fail_version_update
          BEFORE UPDATE OF data_format_version ON profile
          BEGIN
              SELECT RAISE(ABORT, 'forced failure for rollback test');
          END;
          """)
    }

    do {
      try repo.mergeDataFormatVersionSync(id: id, remoteValue: 99)
      Issue.record("mergeDataFormatVersionSync should have thrown but did not")
    } catch {
      // Expected — trigger raises ABORT.
    }

    let surviving = try await repo.profile(forID: id)
    #expect(surviving?.dataFormatVersion == 0)
  }

  @Test
  func explicitDeleteRollsBackRowAndPartialJournalOnIntentFailure() async throws {
    let database = try ProfileIndexDatabase.openInMemory()
    let repository = GRDBProfileIndexRepository(database: database)
    let profile = Profile(label: "Keep")
    try await repository.upsert(profile)
    try await database.write { connection in
      try connection.execute(
        sql: """
          CREATE TRIGGER fail_zone_intent BEFORE INSERT ON deletion_journal
          WHEN NEW.zone_name = '@profile-zone-deletion'
          BEGIN SELECT RAISE(ABORT, 'forced intent failure'); END;
          """)
    }
    await #expect(throws: DatabaseError.self) {
      try await repository.deleteKnownProfile(id: profile.id)
    }
    #expect(try await repository.fetchAll().map(\.id) == [profile.id])
    #expect(try await database.read { try DeletionJournal.allEntries(in: $0) }.isEmpty)
  }

  @Test
  func resetRestoresRowsAndPriorJournalWhenCleanupInsertFails() async throws {
    let database = try ProfileIndexDatabase.openInMemory()
    let repository = GRDBProfileIndexRepository(database: database)
    let live = Profile(label: "Keep")
    let deleted = Profile(label: "Deleted")
    try await repository.upsert(live)
    try await repository.upsert(deleted)
    _ = try await repository.delete(id: deleted.id)
    let prior = try await database.read { try DeletionJournal.allEntries(in: $0) }
    try await database.write { connection in
      try connection.execute(
        sql: """
          CREATE TRIGGER fail_cleanup_intent BEFORE INSERT ON deletion_journal
          WHEN NEW.zone_name = '@profile-storage-cleanup'
          BEGIN SELECT RAISE(ABORT, 'forced cleanup failure'); END;
          """)
    }
    #expect(throws: DatabaseError.self) { try repository.deleteAllProfileIndexDataSync() }
    #expect(try await repository.fetchAll().map(\.id) == [live.id])
    #expect(try await database.read { try DeletionJournal.allEntries(in: $0) } == prior)
  }

  @Test
  func restorationRollsBackRowAndJournalWhenIntentClearFails() async throws {
    let database = try ProfileIndexDatabase.openInMemory()
    let repository = GRDBProfileIndexRepository(database: database)
    let profile = Profile(label: "Deleted")
    try await repository.upsert(profile)
    _ = try await repository.delete(id: profile.id)
    let prior = try await database.read { try DeletionJournal.allEntries(in: $0) }
    try await database.write { connection in
      try connection.execute(
        sql: """
          CREATE TRIGGER fail_intent_clear BEFORE DELETE ON deletion_journal
          WHEN OLD.zone_name = '@profile-zone-deletion'
          BEGIN SELECT RAISE(ABORT, 'forced clear failure'); END;
          """)
    }
    await #expect(throws: DatabaseError.self) { try await repository.upsert(profile) }
    #expect(try await repository.fetchAll().isEmpty)
    #expect(try await database.read { try DeletionJournal.allEntries(in: $0) } == prior)
  }

  // MARK: - Helpers

  private func makeRow(id: UUID, label: String) -> ProfileRow {
    ProfileRow(
      id: id,
      recordName: ProfileRow.recordName(for: id),
      label: label,
      currencyCode: "AUD",
      financialYearStartMonth: 7,
      createdAt: Date(timeIntervalSince1970: 1_700_000_000),
      encodedSystemFields: nil)
  }
}
