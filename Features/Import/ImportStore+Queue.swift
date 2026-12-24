extension ImportStore {
  /// Serializes every import entry point without rejecting a source that may
  /// not be delivered again (folder events, extension inbox payloads, or a
  /// staged retry). Each caller awaits its own result while the tail keeps the
  /// next operation behind the current one.
  func enqueueImport(
    operation: @escaping @MainActor () async -> ImportSessionResult
  ) async -> ImportSessionResult {
    guard acceptsImports, !Task.isCancelled else { return .cancelled }
    importQueueGeneration &+= 1
    let generation = importQueueGeneration
    let previous = importQueueTail
    let resultTask = Task { @MainActor in
      await previous?.value
      guard !Task.isCancelled else { return ImportSessionResult.cancelled }
      return await operation()
    }
    importTasks[generation] = resultTask
    importQueueTail = Task { @MainActor [weak self] in
      _ = await resultTask.value
      self?.importTasks.removeValue(forKey: generation)
      guard self?.importQueueGeneration == generation else { return }
      self?.importQueueTail = nil
    }
    return await withTaskCancellationHandler {
      await resultTask.value
    } onCancel: {
      resultTask.cancel()
    }
  }
  /// Close admission before cancelling queued or in-flight work. Admitted
  /// operations that are completing an atomic import may finish before the
  /// profile's storage is destroyed.
  func stopAcceptingImports() {
    acceptsImports = false
    for task in importTasks.values { task.cancel() }
  }

  func drainImports() async {
    await importQueueTail?.value
  }
}
