import Foundation

public struct ReleaseVersion: Comparable, Equatable, Sendable {
    private let core: [Int]
    private let prerelease: [Identifier]

    private enum Identifier: Equatable, Sendable {
        case number(Int)
        case text(String)
    }

    public init(_ value: String) throws {
        // This value also becomes part of an on-disk staging directory name.
        // Validate the entire version, including build metadata, before it can
        // be used as a path; metadata does not affect version ordering.
        guard !value.isEmpty, value.utf8.count <= 200,
              value.utf8.allSatisfy({ byte in
                  (48...57).contains(byte) || (65...90).contains(byte) ||
                  (97...122).contains(byte) || byte == 45 || byte == 46 || byte == 43
              }) else { throw UpdateError.invalidVersion(value) }
        let sections = value.split(separator: "+", omittingEmptySubsequences: false)
        guard sections.count <= 2 else { throw UpdateError.invalidVersion(value) }
        if sections.count == 2 {
            let identifiers = sections[1].split(separator: ".", omittingEmptySubsequences: false)
            guard identifiers.allSatisfy({ !$0.isEmpty }) else { throw UpdateError.invalidVersion(value) }
        }
        let withoutBuild = sections[0]
        let pieces = withoutBuild.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let coreParts = pieces[0].split(separator: ".", omittingEmptySubsequences: false)
        guard !coreParts.isEmpty, coreParts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }) else {
            throw UpdateError.invalidVersion(value)
        }
        var components = try coreParts.map {
            guard let number = Int($0) else { throw UpdateError.invalidVersion(value) }
            return number
        }
        while components.last == 0 { components.removeLast() }
        core = components
        if pieces.count == 2 {
            guard !pieces[1].isEmpty else { throw UpdateError.invalidVersion(value) }
            prerelease = try pieces[1].split(separator: ".", omittingEmptySubsequences: false).map { part in
                guard !part.isEmpty, part.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else {
                    throw UpdateError.invalidVersion(value)
                }
                if part.allSatisfy(\.isNumber), let number = Int(part) { return .number(number) }
                return .text(String(part).lowercased())
            }
        } else {
            prerelease = []
        }
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        let count = max(lhs.core.count, rhs.core.count)
        for index in 0..<count {
            let left = index < lhs.core.count ? lhs.core[index] : 0
            let right = index < rhs.core.count ? rhs.core[index] : 0
            if left != right { return left < right }
        }
        if lhs.prerelease.isEmpty != rhs.prerelease.isEmpty { return !lhs.prerelease.isEmpty }
        for (left, right) in zip(lhs.prerelease, rhs.prerelease) {
            if left == right { continue }
            switch (left, right) {
            case let (.number(a), .number(b)): return a < b
            case (.number, .text): return true
            case (.text, .number): return false
            case let (.text(a), .text(b)): return a < b
            }
        }
        return lhs.prerelease.count < rhs.prerelease.count
    }
}

public enum UpdateSelector {
    public static func newestUpdate(
        in feed: UpdateFeed,
        channel: UpdateChannel,
        installed: InstalledVersion,
        systemVersion: String
    ) throws -> UpdateRelease? {
        try selection(in: feed, channel: channel, installed: installed, systemVersion: systemVersion).release
    }

    static func selection(
        in feed: UpdateFeed,
        channel: UpdateChannel,
        installed: InstalledVersion,
        systemVersion: String,
        minimumRequiredVersion: String? = nil
    ) throws -> (release: UpdateRelease?, requiredSystemVersion: String?) {
        guard feed.schemaVersion == 1 else { throw UpdateError.invalidFeedSchema(feed.schemaVersion) }
        guard feed.channel == channel else { throw UpdateError.channelMismatch }
        let current = (try ReleaseVersion(installed.version), installed.build)
        let osVersion = try ReleaseVersion(systemVersion)
        var newest: (release: UpdateRelease, order: (ReleaseVersion, Int))?
        var lowestIncompatible: (label: String, version: ReleaseVersion)?

        for release in feed.releases {
            let minimum = try ReleaseVersion(release.minimumSystemVersion)
            let candidate = (try ReleaseVersion(release.version), release.build)
            guard candidate > current, UpdateRequirementEvaluator.permitsCandidate(
                version: release.version, minimumRequiredVersion: minimumRequiredVersion
            ) else { continue }
            if minimum > osVersion {
                if lowestIncompatible.map({ minimum < $0.version }) ?? true {
                    lowestIncompatible = (release.minimumSystemVersion, minimum)
                }
            } else if newest.map({ candidate > $0.order }) ?? true {
                newest = (release, candidate)
            }
        }
        return (newest?.release, lowestIncompatible?.label)
    }
}
