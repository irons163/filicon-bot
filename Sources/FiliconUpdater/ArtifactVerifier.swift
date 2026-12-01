import CryptoKit
import Foundation

public enum SignaturePolicy: Sendable {
    case disabled
    case ifPresent(publicKey: Data)
    case required(publicKey: Data)
}

public enum ArtifactVerifier {
    static let maximumArchiveBytes: Int64 = 512 * 1024 * 1024

    static func validateSize(_ size: Int64) throws {
        guard size > 0 else { throw UpdateError.invalidArtifactSize }
        guard size <= maximumArchiveBytes else { throw UpdateError.artifactTooLarge }
    }

    @discardableResult
    static func validateMetadata(
        for artifact: UpdateArtifact, signaturePolicy: SignaturePolicy
    ) throws -> (key: Curve25519.Signing.PublicKey, signature: Data)? {
        try validateSize(artifact.size)
        guard artifact.sha256.utf8.count == 64,
              artifact.sha256.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }) else {
            throw UpdateError.invalidDigest
        }
        let publicKey: Data
        switch signaturePolicy {
        case .disabled:
            return nil
        case .ifPresent(let key):
            guard artifact.ed25519Signature != nil else { return nil }
            publicKey = key
        case .required(let key):
            publicKey = key
        }
        guard let encoded = artifact.ed25519Signature else { throw UpdateError.missingSignature }
        guard encoded.utf8.count == 88, let signature = Data(base64Encoded: encoded), signature.count == 64 else {
            throw UpdateError.invalidSignature
        }
        guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey) else {
            throw UpdateError.invalidPublicKey
        }
        return (key, signature)
    }

    public static func verify(file: URL, artifact: UpdateArtifact, signaturePolicy: SignaturePolicy) throws {
        let signature = try validateMetadata(for: artifact, signaturePolicy: signaturePolicy)
        try verifySize(file: file, expected: artifact.size)

        let digest = try sha256(file: file)
        guard digest == artifact.sha256.lowercased() else { throw UpdateError.checksumMismatch }

        if let signature {
            let data = try Data(contentsOf: file, options: .mappedIfSafe)
            guard signature.key.isValidSignature(signature.signature, for: data) else {
                throw UpdateError.invalidSignature
            }
        }
    }

    static func verifySize(file: URL, expected: Int64) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        let actualSize = (attributes[.size] as? NSNumber)?.int64Value ?? -1
        guard actualSize == expected else {
            throw UpdateError.sizeMismatch(expected: expected, actual: actualSize)
        }
    }

    public static func sha256(file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let data = try handle.read(upToCount: 1024 * 1024) ?? Data()
            if data.isEmpty { break }
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
