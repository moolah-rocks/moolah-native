import Observation

/// Tracks local edits to the app-wide Blockscout Keychain entry across profile windows.
@MainActor
@Observable
final class BlockscoutCredentialRevision {
  static let shared = BlockscoutCredentialRevision()

  private(set) var value = 0

  func advance() {
    value += 1
  }
}
