import SwiftUI

extension CryptoSettingsView {
  var blockscoutApiKeySection: some View {
    let hasKey = store.hasBlockscoutApiKey
    return Section {
      if hasKey {
        HStack {
          Label("Blockscout API Key", systemImage: "key")
          Spacer()
          Text("Configured")
            .foregroundStyle(.secondary)
          Button("Remove", role: .destructive) {
            store.clearBlockscoutApiKey()
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
        }
      } else {
        HStack {
          SecureField("Blockscout API Key", text: $blockscoutApiKeyInput)
          Button("Save") {
            store.saveBlockscoutApiKey(blockscoutApiKeyInput)
            if store.blockscoutKeyError == nil {
              blockscoutApiKeyInput = ""
            }
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
          .disabled(blockscoutApiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
      }
      Link("Get a Blockscout API key", destination: blockscoutSignupURL)
        .font(.caption)
    } header: {
      HStack {
        Text("Blockscout")
        Spacer()
        if hasKey {
          Label("Configured", systemImage: "checkmark.circle.fill")
            .foregroundStyle(.green)
            .font(.caption)
        } else {
          Label("Not set", systemImage: "circle")
            .foregroundStyle(.secondary)
            .font(.caption)
        }
      }
    } footer: {
      VStack(alignment: .leading, spacing: 6) {
        if let error = store.blockscoutKeyError {
          Text(error)
            .foregroundStyle(.red)
            .textSelection(.enabled)
        }
        Text(
          "Required to sync native ETH activity and gas fees. "
            + "A free key supports Ethereum and OP Mainnet. Base requires a paid Blockscout plan.")
      }
    }
  }

  private var blockscoutSignupURL: URL {
    guard let url = URL(string: "https://dev.blockscout.com/") else {
      preconditionFailure("Malformed Blockscout signup URL")
    }
    return url
  }
}
