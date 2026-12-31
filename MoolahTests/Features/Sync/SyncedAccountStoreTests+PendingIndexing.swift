// MoolahTests/Features/Sync/SyncedAccountStoreTests+PendingIndexing.swift
import Foundation
import Testing

@testable import Moolah

extension SyncedAccountStoreTests {
  @Test
  func partialBlockscoutSyncPreservesRetryEligibilityAndClearsPendingOnCatchup() async throws {
    let blockExplorer = RecordingBlockExplorerClientStub()
    blockExplorer.setPendingInternalBlock(100)
    let fixture = try makeStore(blockExplorer: blockExplorer)
    fixture.alchemy.setSafeHead(150)
    let account = seedCryptoAccount(in: fixture.database)
    let previousSync = Self.pinnedNow.addingTimeInterval(-7_200)
    try await fixture.backend.walletSyncState.save(
      WalletSyncState(
        id: account.id, lastSyncedBlockNumber: 50,
        lastSyncedAt: previousSync, lastError: nil))
    await fixture.store.loadInitialState()
    await fixture.store.syncAccount(account)

    let partial = try await fixture.backend.walletSyncState.load(accountId: account.id)
    #expect(partial?.lastSyncedBlockNumber == 99)
    #expect(partial?.lastError?.isBlockscoutIndexingPending == true)
    #expect(partial?.lastSyncedAt == previousSync)

    blockExplorer.setPendingInternalBlock(nil)
    await fixture.store.syncStaleAccounts()
    let caughtUp = try await fixture.backend.walletSyncState.load(accountId: account.id)
    #expect(caughtUp?.lastSyncedBlockNumber == 150)
    #expect(caughtUp?.lastSyncedAt == Self.pinnedNow)
    #expect(caughtUp?.lastError == nil)
    #expect(fixture.alchemy.recordedCalls.last?.fromBlock == 67)
  }

  @Test
  func pendingIndexingUsesShorterStaleThreshold() async throws {
    let fixture = try makeStore()
    let waiting = seedCryptoAccount(in: fixture.database)
    let current = seedCryptoAccount(in: fixture.database)
    let twoHoursAgo = Self.pinnedNow.addingTimeInterval(-7_200)
    try await fixture.backend.walletSyncState.save(
      WalletSyncState(
        id: waiting.id, lastSyncedBlockNumber: 99, lastSyncedAt: twoHoursAgo,
        lastError: .blockscoutIndexingPending))
    try await fixture.backend.walletSyncState.save(
      WalletSyncState(
        id: current.id, lastSyncedBlockNumber: 99, lastSyncedAt: twoHoursAgo, lastError: nil))
    await fixture.store.loadInitialState()
    let stale = await fixture.store.accountsToSync(includeNonStale: false)
    #expect(stale.map(\.id) == [waiting.id])
  }

}
