import CryptoKit
import Foundation

/// Verify against the public key embedded in the app, including when a CI key file is used.
let arguments = CommandLine.arguments
do {
  guard
    arguments.count == 4,
    let keyData = Data(base64Encoded: arguments[1]),
    let signature = Data(base64Encoded: arguments[3])
  else {
    throw NSError(domain: "UpdateSignature", code: 1, userInfo: [
      NSLocalizedDescriptionKey: "Usage: verify-update.swift PUBLIC_KEY ARCHIVE SIGNATURE"
    ])
  }
  let key = try Curve25519.Signing.PublicKey(rawRepresentation: keyData)
  let archive = try Data(contentsOf: URL(fileURLWithPath: arguments[2]), options: .mappedIfSafe)
  guard key.isValidSignature(signature, for: archive) else {
    throw NSError(domain: "UpdateSignature", code: 2, userInfo: [
      NSLocalizedDescriptionKey: "The update archive signature does not match the app's public key."
    ])
  }
  print("PASS: update archive matches SUPublicEDKey")
} catch {
  FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
  exit(1)
}
