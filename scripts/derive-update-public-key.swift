#!/usr/bin/env swift
import CryptoKit
import Foundation

guard CommandLine.arguments.count == 1 else {
    FileHandle.standardError.write(Data("provide the Ed25519 private key on standard input\n".utf8))
    exit(2)
}
var input = Data()
do {
    while let part = try FileHandle.standardInput.read(upToCount: 129), !part.isEmpty {
        input.append(part)
        guard input.count <= 128 else {
            FileHandle.standardError.write(Data("invalid Ed25519 private key\n".utf8))
            exit(2)
        }
    }
} catch {
    FileHandle.standardError.write(Data("could not read Ed25519 private key\n".utf8))
    exit(2)
}
guard let encoded = String(data: input, encoding: .utf8),
      let privateKeyData = Data(base64Encoded: encoded.trimmingCharacters(in: .whitespacesAndNewlines)),
      let privateKey = try? Curve25519.Signing.PrivateKey(rawRepresentation: privateKeyData) else {
    FileHandle.standardError.write(Data("invalid Ed25519 private key\n".utf8))
    exit(2)
}
print(privateKey.publicKey.rawRepresentation.base64EncodedString())
