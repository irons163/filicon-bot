#!/usr/bin/env swift

import CryptoKit
import Darwin
import Foundation
import Security

let environment = ProcessInfo.processInfo.environment
let service = environment["FILICON_UPDATE_KEYCHAIN_SERVICE"] ?? "com.filicon.app.update-feed-signing-key"
let account = environment["FILICON_UPDATE_KEYCHAIN_ACCOUNT"] ?? "production"

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("\(message)\n".utf8))
    exit(2)
}

let arguments = Array(CommandLine.arguments.dropFirst())
let expectedPublicKey: Data?
if arguments.isEmpty {
    expectedPublicKey = nil
} else {
    guard arguments.count == 2, arguments[0] == "--restore-from-stdin" else {
        fail("usage: generate-update-feed-key.swift [--restore-from-stdin <expected-public-key-base64>]")
    }
    guard let decoded = Data(base64Encoded: arguments[1]), decoded.count == 32 else {
        fail("invalid expected Ed25519 public key")
    }
    expectedPublicKey = decoded
}

func readRecoveryKey(matching expectedPublicKey: Data) -> Curve25519.Signing.PrivateKey {
    let input = FileHandle.standardInput
    guard isatty(input.fileDescriptor) == 0 else {
        fail("supply the backup from a protected file or secret manager on standard input")
    }
    var bytes = Data()
    do {
        while let part = try input.read(upToCount: 129 - bytes.count), !part.isEmpty {
            bytes.append(part)
            guard bytes.count <= 128 else { fail("invalid Ed25519 private key backup") }
        }
    } catch {
        fail("could not read Ed25519 private key backup")
    }
    guard let encoded = String(data: bytes, encoding: .utf8),
          let raw = Data(base64Encoded: encoded.trimmingCharacters(in: .whitespacesAndNewlines)),
          let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: raw) else {
        fail("invalid Ed25519 private key backup")
    }
    guard key.publicKey.rawRepresentation == expectedPublicKey else {
        fail("the backup does not match the expected Ed25519 public key")
    }
    return key
}

let lookup: [String: Any] = [
    kSecClass as String: kSecClassGenericPassword,
    kSecAttrService as String: service,
    kSecAttrAccount as String: account,
    kSecMatchLimit as String: kSecMatchLimitOne
]

var existing: CFTypeRef?
let lookupStatus = SecItemCopyMatching(lookup as CFDictionary, &existing)
guard lookupStatus == errSecItemNotFound else {
    if lookupStatus == errSecSuccess {
        fail("Keychain item already exists for service \(service) / account \(account); refusing to overwrite")
    }
    fail("could not inspect Keychain item (OSStatus \(lookupStatus))")
}

let privateKey = if let expectedPublicKey {
    readRecoveryKey(matching: expectedPublicKey)
} else {
    Curve25519.Signing.PrivateKey()
}
let addQuery: [String: Any] = [
    kSecClass as String: kSecClassGenericPassword,
    kSecAttrService as String: service,
    kSecAttrAccount as String: account,
    kSecAttrLabel as String: "Filicon update-feed Ed25519 signing key",
    kSecValueData as String: privateKey.rawRepresentation
]

let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
if addStatus == errSecDuplicateItem {
    fail("Keychain item already exists for service \(service) / account \(account); refusing to overwrite")
}
guard addStatus == errSecSuccess else {
    fail("could not store update-feed signing key in Keychain (OSStatus \(addStatus))")
}

if expectedPublicKey != nil {
    print("Restored the matching Ed25519 update-feed signing key in macOS Keychain.")
} else {
    print("Stored a new Ed25519 update-feed signing key in macOS Keychain.")
}
print("service=\(service)")
print("account=\(account)")
print("publicKeyBase64=\(privateKey.publicKey.rawRepresentation.base64EncodedString())")
print("privateKeyBase64=<stored in Keychain; not printed>")
