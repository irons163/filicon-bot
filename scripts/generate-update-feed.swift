#!/usr/bin/env swift

import CryptoKit
import Foundation

struct Artifact: Codable {
    let url: URL
    let format: String
    let sha256: String
    let size: Int64
    let ed25519Signature: String?
}

struct Release: Codable {
    let version: String
    let build: Int
    let publishedAt: Date
    let minimumSystemVersion: String
    let notesURL: URL?
    let artifact: Artifact
}

struct Feed: Codable {
    let schemaVersion: Int
    let channel: String
    let releases: [Release]
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("\(message)\n".utf8))
    exit(2)
}

func readReleaseArchive(_ url: URL) throws -> Data {
    // Keep this limit aligned with ArtifactVerifier.maximumArchiveBytes.
    let maximumBytes = 512 * 1024 * 1024
    let info = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
    guard info.isRegularFile == true, let size = info.fileSize, size > 0, size <= maximumBytes else {
        fail("release archive must be a non-empty regular file of at most 512 MiB")
    }
    let data = try Data(contentsOf: url, options: .mappedIfSafe)
    guard data.count == size else { fail("release archive size changed while reading") }
    return data
}

func safeHTTPSURL(_ value: String) -> URL? {
    guard let url = URL(string: value), url.scheme?.lowercased() == "https", url.host?.isEmpty == false,
          url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else { return nil }
    return url
}

func readBundleInfo(_ plistPath: String) throws -> [String: Any] {
    let bytes = try Data(contentsOf: URL(fileURLWithPath: plistPath))
    guard let plist = try PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any] else {
        fail("invalid app Info.plist")
    }
    return plist
}

func minimumSystemComponents(_ value: String) -> [Int]? {
    let parts = value.split(separator: ".", omittingEmptySubsequences: false)
    guard (2...3).contains(parts.count),
          parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return nil }
    let numbers = parts.compactMap { Int($0) }
    guard numbers.count == parts.count else { return nil }
    return numbers + Array(repeating: 0, count: 3 - numbers.count)
}

func minimumSystemVersion(_ requested: String, for plist: [String: Any]) -> String {
    guard let bundleMinimum = plist["LSMinimumSystemVersion"] as? String,
          let floor = minimumSystemComponents(bundleMinimum) else {
        fail("app Info.plist is missing a valid LSMinimumSystemVersion")
    }
    guard !requested.isEmpty else { return bundleMinimum }
    guard let minimum = minimumSystemComponents(requested) else {
        fail("minimum macOS version must be a dotted numeric version")
    }
    guard !minimum.lexicographicallyPrecedes(floor) else {
        fail("update manifest minimum macOS version is below the app's LSMinimumSystemVersion (\(bundleMinimum))")
    }
    return requested
}

func readUpdateSettings(_ plist: [String: Any]) -> (url: String, key: Data) {
    guard let url = plist["FiliconUpdateFeedURL"] as? String, safeHTTPSURL(url) != nil,
          let encoded = plist["FiliconUpdatePublicKeyBase64"] as? String,
          let key = Data(base64Encoded: encoded), key.count == 32 else {
        fail("packaged update URL or public key is missing or invalid")
    }
    return (url, key)
}

func verify(_ args: [String]) throws {
    guard args.count == 11, let build = Int(args[3]), minimumSystemComponents(args[4]) != nil,
          let artifactBase = safeHTTPSURL(args[5]),
          safeHTTPSURL(args[8]) != nil else {
        fail("usage: generate-update-feed.swift --verify <channel> <version> <build> <minimum-macOS> <artifact-base-https-url> <ZIP> <feed> <feed-https-url> <ZIP Info.plist> <DMG Info.plist>")
    }
    let zip = URL(fileURLWithPath: args[6])
    let feed = URL(fileURLWithPath: args[7])
    let zipInfo = try readBundleInfo(args[9])
    let dmgInfo = try readBundleInfo(args[10])
    _ = minimumSystemVersion(args[4], for: zipInfo)
    _ = minimumSystemVersion(args[4], for: dmgInfo)
    let zipSettings = readUpdateSettings(zipInfo)
    let dmgSettings = readUpdateSettings(dmgInfo)
    guard zipSettings.url == args[8], dmgSettings.url == args[8], zipSettings.key == dmgSettings.key else {
        fail("ZIP and DMG must embed the release's feed URL and the same update public key")
    }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let document = try decoder.decode(Feed.self, from: Data(contentsOf: feed))
    guard document.schemaVersion == 1, document.channel == args[1], document.releases.count == 1,
          let release = document.releases.first, release.version == args[2], release.build == build,
          release.minimumSystemVersion == args[4], release.artifact.format == "app-zip",
          release.artifact.url == artifactBase.appendingPathComponent(zip.lastPathComponent) else {
        fail("update manifest does not describe this release ZIP")
    }
    let bytes = try readReleaseArchive(zip)
    let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    guard Int64(bytes.count) == release.artifact.size, digest == release.artifact.sha256 else {
        fail("update manifest size or SHA-256 does not match the release ZIP")
    }
    let key = try Curve25519.Signing.PublicKey(rawRepresentation: zipSettings.key)
    guard let encoded = release.artifact.ed25519Signature, let signature = Data(base64Encoded: encoded),
          key.isValidSignature(signature, for: bytes) else {
        fail("release ZIP signature does not verify with the packaged public key")
    }
    print("Verified update manifest and release ZIP against both packaged update configurations")
}

var args = Array(CommandLine.arguments.dropFirst())
if args.first == "--resolve-minimum-system" {
    guard args.count == 3 else { fail("usage: generate-update-feed.swift --resolve-minimum-system <Info.plist> <requested-version-or-empty>") }
    do { print(minimumSystemVersion(args[2], for: try readBundleInfo(args[1]))) }
    catch { fail("could not read the app Info.plist") }
    exit(0)
}
if args.first == "--verify" {
    do { try verify(args) }
    catch { fail("could not read or decode the release ZIP, manifest, or packaged update settings") }
    exit(0)
}
let signFromStandardInput = args.first == "--sign-from-stdin"
if signFromStandardInput { args.removeFirst() }
guard args.count == 7 else {
    fail("usage: generate-update-feed.swift [--sign-from-stdin] <channel> <version> <build> <minimum-macOS> <base-https-url> <artifact> <output>")
}
let channel = args[0]
guard ["stable", "nightly", "dogfood"].contains(channel),
      let build = Int(args[2]), build > 0,
      args[1].range(of: #"^[0-9]+\.[0-9]+\.[0-9]+([-.][0-9A-Za-z.-]+)?$"#, options: .regularExpression) != nil,
      minimumSystemComponents(args[3]) != nil,
      let baseURL = safeHTTPSURL(args[4]) else {
    fail("invalid channel, build, or HTTPS base URL")
}
let artifactURL = URL(fileURLWithPath: args[5])
let outputURL = URL(fileURLWithPath: args[6])
guard FileManager.default.fileExists(atPath: artifactURL.path) else { fail("artifact does not exist") }
let data = try readReleaseArchive(artifactURL)
let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
let signature: String?
let suppliedKey: String?
if signFromStandardInput {
    var input = Data()
    do {
        while let part = try FileHandle.standardInput.read(upToCount: 129), !part.isEmpty {
            input.append(part)
            guard input.count <= 128 else { fail("invalid Ed25519 update signing key") }
        }
    } catch {
        fail("could not read Ed25519 update signing key")
    }
    guard let encoded = String(data: input, encoding: .utf8) else { fail("invalid Ed25519 update signing key") }
    suppliedKey = encoded
} else {
    suppliedKey = ProcessInfo.processInfo.environment["FILICON_UPDATE_PRIVATE_KEY_BASE64"]
}
if let encodedKey = suppliedKey {
    guard let rawKey = Data(base64Encoded: encodedKey.trimmingCharacters(in: .whitespacesAndNewlines)),
          let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: rawKey) else {
        fail("invalid Ed25519 update signing key")
    }
    signature = try key.signature(for: data).base64EncodedString()
} else {
    signature = nil
}
let remoteArtifact = baseURL.appendingPathComponent(artifactURL.lastPathComponent)
let notesURL: URL?
if let rawNotes = ProcessInfo.processInfo.environment["RELEASE_NOTES_URL"], !rawNotes.isEmpty {
    guard let value = URL(string: rawNotes), value.scheme?.lowercased() == "https",
          value.host?.isEmpty == false, value.user == nil, value.password == nil else {
        fail("RELEASE_NOTES_URL must be a credential-free HTTPS URL")
    }
    notesURL = value
} else {
    notesURL = nil
}
let release = Release(
    version: args[1],
    build: build,
    publishedAt: Date(),
    minimumSystemVersion: args[3],
    notesURL: notesURL,
    artifact: Artifact(
        url: remoteArtifact,
        format: artifactURL.pathExtension.lowercased() == "dmg" ? "dmg" : "app-zip",
        sha256: digest,
        size: Int64(data.count),
        ed25519Signature: signature
    )
)
let encoder = JSONEncoder()
encoder.dateEncodingStrategy = .iso8601
encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
try FileManager.default.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
try encoder.encode(Feed(schemaVersion: 1, channel: channel, releases: [release])).write(to: outputURL, options: .atomic)
print("Created \(outputURL.path)")
