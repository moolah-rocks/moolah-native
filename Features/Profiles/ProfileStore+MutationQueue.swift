import Foundation

extension ProfileStore {
  /// Serialize local index writes in the same order as the optimistic UI
  /// edits. No cloud snapshot may apply until all writes and rollbacks finish.
  func scheduleIndexMutation<Result: Sendable>(
    _ operation: @escaping @MainActor () async throws -> Result
  ) -> Task<Result, Error> {
    indexMutationCount += 1
    cloudLoadGeneration &+= 1
    needsCloudReload = true
    let previous = indexMutationTail
    let task = Task { @MainActor [weak self] in
      await previous?.value
      defer {
        self?.indexMutationCount -= 1
        self?.resumeDeferredCloudLoad()
      }
      return try await operation()
    }
    let tail = Task { @MainActor in
      await withTaskCancellationHandler {
        _ = await task.result
      } onCancel: {
        task.cancel()
      }
    }
    indexMutationTail = tail
    trackMutation(tail)
    return task
  }

  func drainIndexMutationsForAccountReset() async {
    cloudLoadGeneration &+= 1
    await indexMutationTail?.value
    cloudLoadGeneration &+= 1
  }

  func resumeDeferredCloudLoad() {
    guard indexMutationCount == 0, !isApplyingCloudLoad, needsCloudReload else { return }
    indexMutationTail = nil
    needsCloudReload = false
    loadCloudProfiles()
  }

  @discardableResult
  func finishProfileDeletion(_ id: UUID) async -> Bool {
    guard let containerManager else { return true }
    let removed = await containerManager.deleteStore(for: id)
    await containerManager.replayCloudKitZoneDeletions()
    return removed
  }
}
