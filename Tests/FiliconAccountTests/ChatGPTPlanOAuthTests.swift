import CryptoKit
import Foundation
import Security
import Testing
@testable import FiliconAccount

private final class ChatGPTPlanOAuthProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var answer: (@Sendable (URLRequest) throws -> (Int, Data))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let answer = try #require(Self.answer)
            let (status, data) = try answer(request)
            let url = try #require(request.url)
            let response = try #require(HTTPURLResponse(url: url, statusCode: status,
                                                        httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"]))
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Self.self]
        return URLSession(configuration: configuration)
    }
}

private struct PlanSigningFixture {
    let secret: SecKey
    let jwks: Data

    init() throws {
        let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2_048]
        let key = try #require(SecKeyCreateRandomKey(attributes as CFDictionary, nil))
        let publicKey = try #require(SecKeyCopyPublicKey(key))
        let exported = try #require(SecKeyCopyExternalRepresentation(publicKey, nil))
        let encoded = [UInt8](exported as Data)
        var offset = 0
        func read(_ tag: UInt8) throws -> Range<Int> {
            try #require(encoded[offset] == tag)
            offset += 1
            var length = Int(encoded[offset])
            offset += 1
            if length >= 128 {
                let rawLength = length & 0x7f
                length = 0
                for _ in 0..<rawLength { length = (length << 8) | Int(encoded[offset]); offset += 1 }
            }
            return offset..<(offset + length)
        }
        _ = try read(0x30)
        let modulus = try read(0x02)
        offset = modulus.upperBound
        let exponent = try read(0x02)
        secret = key
        jwks = try JSONSerialization.data(withJSONObject: ["keys": [["kid": "fixture-key", "kty": "RSA", "use": "sig",
            "alg": "RS256", "n": Self.encode(Data(encoded[modulus].drop(while: { $0 == 0 }))),
            "e": Self.encode(Data(encoded[exponent]))]]])
    }

    func token(_ claims: [String: Any], algorithm: String = "RS256") throws -> String {
        let header = try JSONEncoder().encode(["alg": algorithm, "kid": "fixture-key"])
        let payload = try JSONSerialization.data(withJSONObject: claims)
        let input = Self.encode(header) + "." + Self.encode(payload)
        let signature = try #require(SecKeyCreateSignature(secret, .rsaSignatureMessagePKCS1v15SHA256, Data(input.utf8) as CFData, nil))
        return input + "." + Self.encode(signature as Data)
    }

    private static func encode(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

private actor ChatGPTPlanTestSecrets: AccountSecretStore {
    private var entries: [String: Data] = [:]
    func read(_ key: String) async throws -> Data? { entries[key] }
    func write(_ value: Data, for key: String) async throws { entries[key] = value }
    func delete(_ key: String) async throws { entries.removeValue(forKey: key) }
    func keys() -> Set<String> { Set(entries.keys) }
}

private final class PlanRefreshCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

@Suite(.serialized)
struct ChatGPTPlanOAuthTests {
    private let instant = Date(timeIntervalSince1970: 1_800_000_000)
    private let redirect = URL(string: "http://127.0.0.1:1455/oauth/callback")!
    private let host = UUID()

    @Test func exchangesTheIssuedClientAndVerifiesIdentityThenRotatesAndRevokes() async throws {
        let fixture = try PlanSigningFixture()
        let now = instant
        let client = ChatGPTPlanOAuthClient(session: ChatGPTPlanOAuthProtocol.session(), now: { now })
        let request = try await client.begin(redirectURI: redirect, hostID: host)
        let fields = query(request.url)
        #expect(request.url.host == "auth.openai.com")
        #expect(fields["client_id"] == "dynamic_agent_client")
        #expect(fields["agent_name_hint"] == "Filicon")
        #expect(fields["ext_agent_host_id"] == "urn:uuid:" + host.uuidString.lowercased())
        #expect(fields["code_verifier"] == nil)
        let challenge = try #require(fields["code_challenge"])
        let nonce = try #require(fields["nonce"])
        let jwt = try fixture.token(claims(nonce: nonce))
        let redirect = redirect
        let keys = fixture.jwks
        ChatGPTPlanOAuthProtocol.answer = { request in
            #expect(request.url?.host == "auth.openai.com")
            switch request.url?.path {
            case "/.well-known/jwks.json":
                #expect(request.httpBody == nil)
                return (200, keys)
            case "/api/accounts/oauth/token":
                let form = try Self.form(request)
                #expect(form["client_id"] == "oaiapp_fixture")
                #expect(form["resource"] == "https://api.openai.com/v1")
                if form["grant_type"] == "authorization_code" {
                    #expect(form["code"] == "code+fixture")
                    #expect(form["redirect_uri"] == redirect.absoluteString)
                    let verifier = try #require(form["code_verifier"])
                    let digest = Data(SHA256.hash(data: Data(verifier.utf8)))
                    let expected = digest.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                        .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
                    #expect(challenge == expected)
                    return (200, try JSONSerialization.data(withJSONObject: ["access_token": "initial-access", "refresh_token": "initial-refresh",
                        "id_token": jwt, "expires_in": 3_600, "token_type": "Bearer", "scope": "openid resource.invoke chatgpt.tokens.use.direct"]))
                }
                #expect(form["grant_type"] == "refresh_token")
                #expect(form["refresh_token"] == "initial-refresh" && form["scope"] == nil)
                return (200, Data(#"{"access_token":"rotated-access","refresh_token":"rotated-refresh","expires_in":3600,"token_type":"Bearer"}"#.utf8))
            case "/api/accounts/oauth/revoke":
                let form = try Self.form(request)
                #expect(form == ["token": "rotated-refresh", "token_type_hint": "refresh_token", "client_id": "oaiapp_fixture"])
                return (200, Data())
            default: throw ChatGPTPlanOAuthError.invalidConfiguration
            }
        }
        let callback = makeCallback(state: request.state)
        let session = try await client.complete(callback: callback)
        #expect(session.registration.clientID == "oaiapp_fixture")
        #expect(session.registration.subject == "synthetic-account")
        #expect(session.registration.email == "qa@example.invalid")
        #expect(session.canUsePlan)
        await #expect(throws: ChatGPTPlanOAuthError.noPendingAuthorization) { _ = try await client.complete(callback: callback) }
        let updated = try await client.refresh(session)
        #expect(updated.accessToken == "rotated-access" && updated.refreshToken == "rotated-refresh")
        #expect(updated.registration == session.registration && updated.scopes == session.scopes)
        try await client.revoke(updated)
        let returning = query(try await client.begin(redirectURI: redirect, hostID: host,
                                                     returning: session.registration, retainedIDToken: session.idToken).url)
        #expect(returning["client_id"] == "oaiapp_fixture" && returning["agent_name_hint"] == nil)
        #expect(returning["id_token_hint"] == jwt)
    }

    @Test func rejectsDuplicateStateAndWrongClientWithoutSendingCredentials() async throws {
        let now = instant
        let client = ChatGPTPlanOAuthClient(session: ChatGPTPlanOAuthProtocol.session(), now: { now })
        let reference = ChatGPTPlanRegistration(clientID: "oaiapp_fixture", subject: "synthetic-account", email: nil, hostID: host)
        let request = try await client.begin(redirectURI: redirect, hostID: host, returning: reference)
        ChatGPTPlanOAuthProtocol.answer = { _ in
            Issue.record("No token request may follow an unverified callback.")
            return (400, Data())
        }
        var duplicate = URLComponents(url: makeCallback(state: request.state), resolvingAgainstBaseURL: false)!
        duplicate.queryItems?.append(.init(name: "state", value: request.state))
        await #expect(throws: ChatGPTPlanOAuthError.invalidCallback) { _ = try await client.complete(callback: duplicate.url!) }
        await #expect(throws: ChatGPTPlanOAuthError.registrationMismatch) {
            _ = try await client.complete(callback: makeCallback(state: request.state, client: "oaiapp_other"))
        }
    }

    @Test func requiresASignedIdentityWithTheExactIssuerAudienceAndNonce() throws {
        let fixture = try PlanSigningFixture()
        let valid = try fixture.token(claims(nonce: "nonce"))
        func verify(_ token: String) throws -> ChatGPTPlanIDTokenVerifier.Identity {
            try ChatGPTPlanIDTokenVerifier.verify(token, keys: fixture.jwks, issuer: "https://auth.openai.com",
                                                 clientID: "oaiapp_fixture", nonce: "nonce", now: instant)
        }
        #expect(try verify(valid).subject == "synthetic-account")
        for claim in ["iss", "aud", "nonce", "exp"] {
            var wrong = claims(nonce: "nonce")
            wrong[claim] = claim == "exp" ? instant.timeIntervalSince1970 - 1 : "wrong"
            #expect(throws: ChatGPTPlanOAuthError.invalidIdentity) { _ = try verify(fixture.token(wrong)) }
        }
        #expect(throws: ChatGPTPlanOAuthError.invalidIdentity) { _ = try verify(fixture.token(claims(nonce: "nonce"), algorithm: "none")) }
        let separator = try #require(valid.lastIndex(of: "."))
        let tampered = valid.prefix(through: separator) + "AAAA"
        #expect(throws: ChatGPTPlanOAuthError.invalidIdentity) { _ = try verify(String(tampered)) }
    }

    @Test func registrationsStaySeparateAndTwoInstancesSerializeTokenRotation() async throws {
        let now = instant, secrets = ChatGPTPlanTestSecrets(), refreshes = PlanRefreshCounter()
        let temporary = FileManager.default.temporaryDirectory.appending(path: "filicon-plan-\(UUID())")
        defer { try? FileManager.default.removeItem(at: temporary) }
        let lock = temporary.appending(path: "auth.lock")
        let keys = try PlanSigningFixture()
        let first = ChatGPTPlanAccounts(secrets: secrets, credentialKey: "fixture-scope", lockURL: lock,
            oauth: ChatGPTPlanOAuthClient(session: ChatGPTPlanOAuthProtocol.session(), now: { now }), now: { now })
        let second = ChatGPTPlanAccounts(secrets: secrets, credentialKey: "fixture-scope", lockURL: lock,
            oauth: ChatGPTPlanOAuthClient(session: ChatGPTPlanOAuthProtocol.session(), now: { now }), now: { now })
        let superseded = try await first.beginSignIn(redirectURI: redirect)
        let alpha = try await first.beginSignIn(redirectURI: redirect)
        await first.cancelSignIn(state: superseded.state)
        let alphaIDToken = try keys.token(claims(nonce: try #require(query(alpha.url)["nonce"])))
        let jwks = keys.jwks
        ChatGPTPlanOAuthProtocol.answer = { request in
            if request.url?.path == "/.well-known/jwks.json" { return (200, jwks) }
            let form = try Self.form(request)
            #expect(form["client_id"] == "oaiapp_fixture")
            if form["grant_type"] == "refresh_token" {
                refreshes.increment()
                #expect(form["refresh_token"] == "alpha-unrotated")
                return (200, Data(#"{"access_token":"alpha-access-rotated","refresh_token":"alpha-rotated","expires_in":3600,"token_type":"Bearer"}"#.utf8))
            }
            return (200, try Self.syntheticExchange(idToken: alphaIDToken, prefix: "alpha", expiresIn: 1))
        }
        let alphaStatus = try await first.completeSignIn(callback: makeCallback(state: alpha.state))
        #expect(alphaStatus.activeClientID == "oaiapp_fixture")
        async let one = first.accessToken(for: "oaiapp_fixture")
        async let two = second.accessToken(for: "oaiapp_fixture")
        let pair = try await (one, two)
        #expect(pair.0 == "alpha-access-rotated" && pair.1 == "alpha-access-rotated")
        #expect(refreshes.value == 1)

        let beta = try await first.beginSignIn(redirectURI: redirect)
        #expect(query(alpha.url)["ext_agent_host_id"] == query(beta.url)["ext_agent_host_id"])
        var betaClaims = claims(nonce: try #require(query(beta.url)["nonce"]))
        betaClaims["aud"] = "oaiapp_other"
        betaClaims["sub"] = "synthetic-other"
        let betaIDToken = try keys.token(betaClaims)
        ChatGPTPlanOAuthProtocol.answer = { request in
            if request.url?.path == "/.well-known/jwks.json" { return (200, jwks) }
            let form = try Self.form(request)
            #expect(form["client_id"] == "oaiapp_other")
            if request.url?.path == "/api/accounts/oauth/revoke" {
                #expect(form["token"] == "beta-unrotated")
                return (200, Data())
            }
            return (200, try Self.syntheticExchange(idToken: betaIDToken, prefix: "beta", expiresIn: 3_600))
        }
        let status = try await first.completeSignIn(callback: makeCallback(state: beta.state, client: "oaiapp_other"))
        #expect(status.accounts.map(\.id) == ["oaiapp_fixture", "oaiapp_other"])
        #expect(status.accounts.allSatisfy { $0.registration.email == "qa@example.invalid" })
        #expect(await secrets.keys() == ["fixture-scope", "fixture-scope/session/oaiapp_fixture", "fixture-scope/session/oaiapp_other"])
        await #expect(throws: ChatGPTPlanAccounts.AccountError.notActive) { _ = try await second.accessToken(for: "oaiapp_fixture") }
        #expect(try await second.accessToken(for: "oaiapp_other") == "beta-access")
        let signedOut = try await second.signOut(clientID: "oaiapp_other")
        #expect(signedOut.revokedRemotely && signedOut.status.activeClientID == nil)
        #expect(signedOut.status.accounts.last?.isSignedIn == false)
        #expect(await secrets.keys() == ["fixture-scope", "fixture-scope/session/oaiapp_fixture"])
        _ = try await first.select(clientID: "oaiapp_fixture")
        #expect(try await first.accessToken(for: "oaiapp_fixture") == "alpha-access-rotated")
    }

    private func claims(nonce: String) -> [String: Any] {
        ["iss": "https://auth.openai.com", "aud": "oaiapp_fixture", "sub": "synthetic-account",
         "iat": instant.timeIntervalSince1970, "exp": instant.timeIntervalSince1970 + 600,
         "nonce": nonce, "email": "qa@example.invalid", "email_verified": true]
    }

    private func query(_ url: URL) -> [String: String] {
        Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).compactMap {
            item in item.value.map { (item.name, $0) }
        })
    }

    private func makeCallback(state: String, client: String = "oaiapp_fixture") -> URL {
        var callback = URLComponents(url: redirect, resolvingAgainstBaseURL: false)!
        callback.queryItems = [.init(name: "state", value: state), .init(name: "code", value: "code+fixture"), .init(name: "client_id", value: client)]
        return callback.url!
    }

    private static func form(_ request: URLRequest) throws -> [String: String] {
        let bytes: Data
        if let body = request.httpBody { bytes = body }
        else {
            let stream = try #require(request.httpBodyStream)
            stream.open()
            defer { stream.close() }
            var collected = Data(), buffer = [UInt8](repeating: 0, count: 1_024)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                collected.append(buffer, count: count)
            }
            bytes = collected
        }
        var components = URLComponents()
        components.percentEncodedQuery = String(decoding: bytes, as: UTF8.self)
        return Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).compactMap { item in item.value.map { (item.name, $0) } })
    }

    private static func syntheticExchange(idToken: String, prefix: String, expiresIn: Int) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["access_token": prefix + "-access", "refresh_token": prefix + "-unrotated",
            "id_token": idToken, "expires_in": expiresIn, "token_type": "Bearer",
            "scope": "openid resource.invoke chatgpt.tokens.use.direct"])
    }
}
