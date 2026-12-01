import Foundation
import Security

enum ChatGPTPlanIDTokenVerifier {
    struct Identity: Equatable, Sendable {
        let subject: String
        let email: String?
    }

    private struct Header: Decodable {
        let alg: String
        let kid: String
    }

    private struct KeySet: Decodable {
        struct Key: Decodable {
            let kid: String
            let kty: String
            let use: String?
            let alg: String?
            let n: String?
            let e: String?
        }
        let keys: [Key]
    }

    static func verify(_ token: String, keys: Data, issuer: String, clientID: String, nonce: String?, now: Date) throws -> Identity {
        let segments = token.split(separator: ".", omittingEmptySubsequences: false)
        guard token.utf8.count <= 32 * 1_024, segments.count == 3,
              let headerBytes = decode(segments[0]), let payload = decode(segments[1]), let signature = decode(segments[2]),
              let header = try? JSONDecoder().decode(Header.self, from: headerBytes), header.alg == "RS256",
              !header.kid.isEmpty, header.kid.utf8.count <= 256,
              let keySet = try? JSONDecoder().decode(KeySet.self, from: keys), keySet.keys.count <= 64 else {
            throw ChatGPTPlanOAuthError.invalidIdentity
        }
        let matches = keySet.keys.filter { $0.kid == header.kid }
        guard matches.count == 1, let jwk = matches.first, jwk.kty == "RSA",
              jwk.use == nil || jwk.use == "sig", jwk.alg == nil || jwk.alg == "RS256",
              let n = jwk.n, let e = jwk.e, let modulus = decode(n[...]), let exponent = decode(e[...]),
              let publicKey = makePublicKey(modulus: modulus, exponent: exponent),
              SecKeyVerifySignature(publicKey, .rsaSignatureMessagePKCS1v15SHA256,
                  Data((segments[0] + "." + segments[1]).utf8) as CFData, signature as CFData, nil) else {
            throw ChatGPTPlanOAuthError.invalidIdentity
        }
        guard let claims = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any],
              claims["iss"] as? String == issuer,
              let expiration = numericDate(claims["exp"]), expiration > now.timeIntervalSince1970,
              let issued = numericDate(claims["iat"]), issued <= now.timeIntervalSince1970 + 60,
              expiration > issued, let subject = claims["sub"] as? String, validLabel(subject, limit: 512),
              nonce == nil || claims["nonce"] as? String == nonce else {
            throw ChatGPTPlanOAuthError.invalidIdentity
        }
        let audiences = (claims["aud"] as? [String]) ?? (claims["aud"] as? String).map { [$0] } ?? []
        guard audiences.contains(clientID), audiences.count <= 32,
              (audiences.count == 1 && claims["azp"] == nil) || claims["azp"] as? String == clientID else {
            throw ChatGPTPlanOAuthError.invalidIdentity
        }
        if let notBefore = claims["nbf"] {
            guard let value = numericDate(notBefore), value <= now.timeIntervalSince1970 + 60 else {
                throw ChatGPTPlanOAuthError.invalidIdentity
            }
        }
        let email = (claims["email"] as? String).flatMap { value in
            validLabel(value, limit: 512) && claims["email_verified"] as? Bool != false ? value : nil
        }
        return .init(subject: subject, email: email)
    }

    private static func numericDate(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite else { return nil }
        return number.doubleValue
    }

    private static func validLabel(_ value: String, limit: Int) -> Bool {
        (1...limit).contains(value.utf8.count) && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            && value == value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func decode(_ text: Substring) -> Data? {
        guard !text.isEmpty, text.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0)
                                              || (97...122).contains($0) || $0 == 45 || $0 == 95 }) else { return nil }
        let raw = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let padding = (4 - raw.utf8.count % 4) % 4
        return Data(base64Encoded: raw + String(repeating: "=", count: padding))
    }

    private static func makePublicKey(modulus: Data, exponent: Data) -> SecKey? {
        let n = Data(modulus.drop(while: { $0 == 0 }))
        let e = Data(exponent.drop(while: { $0 == 0 }))
        guard (256...1_024).contains(n.count), let high = n.first, n.last.map({ $0 & 1 == 1 }) == true,
              (1...4).contains(e.count), e.reduce(UInt64(0), { ($0 << 8) | UInt64($1) }) >= 3,
              e.last.map({ $0 & 1 == 1 }) == true else { return nil }
        let bits = n.count * 8 - high.leadingZeroBitCount
        guard bits >= 2_048 else { return nil }
        return SecKeyCreateWithData(der(tag: 0x30, integer(n) + integer(e)) as CFData, [
            kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic,
            kSecAttrKeySizeInBits: bits
        ] as CFDictionary, nil)
    }

    private static func integer(_ bytes: Data) -> Data {
        der(tag: 0x02, (bytes.first ?? 0) & 0x80 == 0 ? bytes : Data([0]) + bytes)
    }

    private static func der(tag: UInt8, _ bytes: Data) -> Data {
        let size = bytes.count
        let length: [UInt8]
        if size < 128 { length = [UInt8(size)] }
        else if size <= 255 { length = [0x81, UInt8(size)] }
        else { length = [0x82, UInt8(size >> 8), UInt8(size & 0xff)] }
        return Data([tag] + length) + bytes
    }
}
