import Foundation
import GRDB

extension ProfileSchema {
  /// v18 — the local `deletion_journal` table (issue #1090) holds two marker
  /// classes. Replayable intents are recorded atomically with a local deletion
  /// and cleared on confirmation or recreation. Local-only tombstones protect
  /// against delayed saves after confirmation; retired leg IDs are retained for
  /// the profile lifetime or until explicit local restoration. Bulk profile
  /// teardown clears both classes.
  ///
  /// The `(zone_name, record_name)` primary key makes repeated writes idempotent.
  /// `STRICT` and `WITHOUT ROWID` suit the composite-TEXT key and short rows
  /// (see `guides/DATABASE_SCHEMA_GUIDE.md`). Replay and suppression lookups
  /// constrain the primary key's zone prefix; replay sorts only the matching
  /// pending intents. The `queued_at` index supports chronological diagnostics.
  static func addDeletionJournal(_ database: Database) throws {
    try database.execute(
      sql: """
        CREATE TABLE deletion_journal (
            zone_name    TEXT   NOT NULL,
            record_name  TEXT   NOT NULL,
            record_type  TEXT   NOT NULL,
            queued_at    REAL   NOT NULL,
            PRIMARY KEY (zone_name, record_name)
        ) STRICT, WITHOUT ROWID;

        CREATE INDEX deletion_journal_by_queued_at
            ON deletion_journal(queued_at);
        """)
  }

  /// Legacy intents retain an empty token. Every subsequent journal write
  /// assigns a fresh UUID, independent of the queued-at wall clock.
  static func addDeletionJournalMutationToken(_ database: Database) throws {
    try database.execute(
      sql: """
        ALTER TABLE deletion_journal
        ADD COLUMN local_mutation_token TEXT NOT NULL DEFAULT ''
        """)
  }

}
