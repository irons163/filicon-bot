import Darwin
import Foundation

public protocol PluginArchiveExtractor: Sendable {
    func extract(archive: URL, to destination: URL) async throws -> PluginContentFacts
}

public struct SystemPluginArchiveExtractor: PluginArchiveExtractor {
    private let afterPreflight: @Sendable () async -> Void
    public init() { afterPreflight = {} }
    init(afterPreflight: @escaping @Sendable () async -> Void) { self.afterPreflight = afterPreflight }

    public func extract(archive: URL, to destination: URL) async throws -> PluginContentFacts {
        try await PluginArchiveSnapshot.withSnapshot(source: archive) { snapshot in
            try await self.extractSnapshot(archive: snapshot, to: destination)
        }
    }

    private func extractSnapshot(archive: URL, to destination: URL) async throws -> PluginContentFacts {
        let archiveValues = try archive.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard archiveValues.isRegularFile == true, archiveValues.isSymbolicLink != true else {
            throw PluginError.invalidManifest("archive must be a regular file")
        }
        let fileSize = Int64(archiveValues.fileSize ?? 0)
        guard fileSize <= pluginArchiveMaximumBytes else { throw PluginError.archiveTooLarge }
        let lower = archive.lastPathComponent.lowercased()
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let destinationValues = try destination.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard destinationValues.isDirectory == true, destinationValues.isSymbolicLink != true,
              try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty else {
            throw PluginError.invalidManifest("archive destination must be an empty directory")
        }
        if lower.hasSuffix(".zip") {
            let inspection = try ZipCentralDirectoryInspector.inspect(archive)
            try PluginSecurity.validateContentFacts(inspection.facts)
            await afterPreflight()
            try Task.checkCancellation()
            if inspection.requiresUnzip {
                try await Self.run("/usr/bin/unzip", arguments: ["-n", "-q", archive.path, "-d", destination.path])
            } else {
                try await Self.run("/usr/bin/ditto", arguments: ["-x", "-k", "--noqtn", archive.path, destination.path])
            }
        } else if lower.hasSuffix(".tar.gz") || lower.hasSuffix(".tgz") {
            let entries = try await Self.tarEntries(archive)
            try PluginSecurity.validateContentFacts(.init(fileCount: entries.fileCount,
                expandedBytes: entries.expandedBytes, compressedBytes: fileSize))
            await afterPreflight()
            try Task.checkCancellation()
            try await Self.run("/usr/bin/tar", arguments: ["-xzf", archive.path, "-C", destination.path, "--no-same-owner", "--no-same-permissions"])
        } else {
            throw PluginError.invalidManifest("only .zip, .tar.gz, and .tgz plugin archives are supported")
        }
        var expanded = try PluginSecurity.inspectDirectory(destination)
        expanded.compressedBytes = fileSize
        try PluginSecurity.validateContentFacts(expanded)
        return expanded
    }

    private static func tarEntries(_ archive: URL) async throws -> (fileCount: Int, expandedBytes: Int64) {
        let namesOutput = try await output("/usr/bin/tar", arguments: ["-tzf", archive.path])
        // Numeric IDs keep the size column unambiguous even when archive
        // owner or group names contain whitespace.
        let verboseOutput = try await output("/usr/bin/tar", arguments: ["-tvzf", archive.path, "--numeric-owner"])
        return try inspectTarListing(namesOutput: namesOutput, verboseOutput: verboseOutput)
    }

    static func inspectTarListing(namesOutput: String, verboseOutput: String) throws -> (fileCount: Int, expandedBytes: Int64) {
        let names = namesOutput.split(whereSeparator: \.isNewline).map(String.init)
        let verbose = verboseOutput.split(whereSeparator: \.isNewline).map(String.init)
        guard names.count == verbose.count else { throw PluginError.invalidManifest("archive index is inconsistent") }
        var fileCount = 0, expandedBytes: Int64 = 0, seen = Set<String>()
        for (name, facts) in zip(names, verbose) {
            let path = name.hasSuffix("/") ? String(name.dropLast()) : name
            if !path.isEmpty {
                let safe = try PluginSecurity.safeRelativePath(path)
                guard seen.insert(safe.lowercased()).inserted else { throw PluginError.invalidManifest("duplicate archive path") }
            }
            guard let type = facts.first else { throw PluginError.invalidManifest("archive index is malformed") }
            if type == "l" || type == "h" { throw PluginError.symbolicLinkNotAllowed(name) }
            guard type == "-" || type == "d" else { throw PluginError.invalidManifest("special archive entries are not allowed") }
            let fields = facts.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard fields.count >= 5, fields[1].allSatisfy(\.isNumber),
                  fields[2].allSatisfy(\.isNumber), fields[3].allSatisfy(\.isNumber),
                  let size = Int64(fields[4]), size >= 0 else {
                throw PluginError.invalidManifest("archive size is malformed")
            }
            let (total, overflow) = expandedBytes.addingReportingOverflow(size)
            guard !overflow, total <= pluginExpandedMaximumBytes else { throw PluginError.extractedContentTooLarge }
            expandedBytes = total
            if type == "-" { fileCount += 1 }
            if fileCount > pluginExpandedMaximumFileCount { throw PluginError.tooManyFiles }
        }
        return (fileCount, expandedBytes)
    }

    private static func run(_ executable: String, arguments: [String]) async throws {
        _ = try await output(executable, arguments: arguments)
    }

    private static func output(_ executable: String, arguments: [String]) async throws -> String {
        try await PluginArchiveCommand.output(executable: URL(fileURLWithPath: executable), arguments: arguments)
    }
}


public enum PluginInstallSource: Sendable {
    case directory(URL)
    case archive(URL)
}

public struct PluginConnectorConfiguration: Sendable, Equatable {
    public var pluginID: String
    public var connector: PluginConnector
    public var data: Data
}

public actor PluginInstaller {
    public let pluginsRoot: URL
    private let store: PluginStore
    private let setupStore: PluginSetupStore
    private let extractor: any PluginArchiveExtractor
    private let fileManager: FileManager
    private let gate = PluginTransactionGate()

    public init(
        pluginsRoot: URL,
        store: PluginStore,
        setupStore: PluginSetupStore,
        extractor: any PluginArchiveExtractor = SystemPluginArchiveExtractor(),
        fileManager: FileManager = .default
    ) {
        self.pluginsRoot = pluginsRoot
        self.store = store
        self.setupStore = setupStore
        self.extractor = extractor
        self.fileManager = fileManager
    }

    public func inspect(_ source: PluginInstallSource) async throws -> PluginManifest {
        switch source {
        case .directory(let url):
            _ = try PluginSecurity.inspectDirectory(url)
            return try PluginSecurity.decodeManifest(at: url.appending(path: "plugin.json"))
        case .archive(let url):
            try fileManager.createDirectory(at: pluginsRoot, withIntermediateDirectories: true)
            let transaction = pluginsRoot.appending(path: ".inspect-\(UUID().uuidString)", directoryHint: .isDirectory)
            guard mkdir(transaction.path, 0o700) == 0 else { throw PluginError.invalidManifest("cannot create plugin inspection directory") }
            defer { try? fileManager.removeItem(at: transaction) }
            let extracted = transaction.appending(path: "extracted", directoryHint: .isDirectory)
            let archiveExtractor = extractor
            _ = try await PluginArchiveSnapshot.withSnapshot(source: url) { snapshot in
                try await archiveExtractor.extract(archive: snapshot, to: extracted)
            }
            let candidate = try pluginRoot(in: extracted)
            return try PluginSecurity.decodeManifest(at: candidate.appending(path: "plugin.json"))
        }
    }

    public func install(
        entry: PluginCatalogEntry,
        from source: PluginInstallSource,
        setupValues: [String: String] = [:]
    ) async throws -> InstalledPlugin {
        #if FILICON_LIMITED_BETA
        throw PluginError.installDenied
        #else
        guard entry.policy.permitsInstall else { throw PluginError.installDenied }
        guard !entry.requiresAuthentication else { throw PluginError.authenticationRequired }
        try PluginSecurity.validate(entry.manifest)
        return try await gate.run { [self] in try await self.installStaged(entry: entry, from: source, setupValues: setupValues) }
        #endif
    }

    public func importUserPlugin(from source: PluginInstallSource, setupValues: [String: String] = [:]) async throws -> InstalledPlugin {
        #if FILICON_LIMITED_BETA
        throw PluginError.installDenied
        #else
        try await gate.run { [self] in try await self.installStaged(entry: nil, from: source, setupValues: setupValues) }
        #endif
    }

    private func installStaged(entry: PluginCatalogEntry?, from source: PluginInstallSource, setupValues: [String: String]) async throws -> InstalledPlugin {
        try fileManager.createDirectory(at: pluginsRoot, withIntermediateDirectories: true)
        let transaction = pluginsRoot.appending(path: ".staging-\(UUID().uuidString)", directoryHint: .isDirectory)
        guard mkdir(transaction.path, 0o700) == 0 else { throw PluginError.invalidManifest("cannot create plugin staging directory") }
        defer { try? fileManager.removeItem(at: transaction) }

        let candidate: URL
        switch source {
        case .directory(let url):
            _ = try PluginSecurity.inspectDirectory(url)
            candidate = transaction.appending(path: "plugin", directoryHint: .isDirectory)
            try fileManager.copyItem(at: url, to: candidate)
        case .archive(let url):
            let extracted = transaction.appending(path: "extracted", directoryHint: .isDirectory)
            let archiveExtractor = extractor
            _ = try await PluginArchiveSnapshot.withSnapshot(source: url) { snapshot in
                try await archiveExtractor.extract(archive: snapshot, to: extracted)
            }
            candidate = try pluginRoot(in: extracted)
        }
        _ = try PluginSecurity.inspectDirectory(candidate)
        let manifest = try PluginSecurity.decodeManifest(at: candidate.appending(path: "plugin.json"))
        if let entry {
            guard manifest.id == entry.id, manifest.id == entry.manifest.id else { throw PluginError.invalidManifest("catalog and artifact identifiers do not match") }
            guard manifest.version == entry.manifest.version else { throw PluginError.invalidManifest("catalog and artifact versions do not match") }
        }
        let destination = pluginsRoot.appending(path: manifest.id, directoryHint: .isDirectory)
        let expected = try await store.plugin(id: manifest.id)
        let ownership = entry?.ownership ?? .user, policy = entry?.policy ?? .allowed
        let teamID = entry?.teamID
        if ownership != .team && teamID != nil { throw PluginError.installDenied }
        if ownership == .team {
            guard let teamID, !teamID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  teamID.count <= 256, !teamID.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
                throw PluginError.installDenied
            }
        }
        if let expected {
            guard URL(fileURLWithPath: expected.installPath).standardizedFileURL == destination.standardizedFileURL,
                  expected.ownership == ownership else { throw PluginError.installDenied }
            if expected.ownership == .team {
                guard let oldTeam = expected.teamID, oldTeam == teamID else { throw PluginError.installDenied }
            }
            guard expected.policy != .denied, expected.policy != .unknown,
                  expected.policy != .required || policy == .required else { throw PluginError.installDenied }
        }
        if try itemExists(destination), expected == nil { throw PluginError.invalidManifest("an unregistered directory already occupies the plugin destination") }
        return try await setupStore.withSavedValues(setupValues, for: manifest) { [self] in
            try await self.commitInstallation(candidate: candidate, destination: destination, manifest: manifest,
                                              expected: expected, ownership: ownership, policy: policy, teamID: teamID)
        }
    }

    private func itemExists(_ url: URL) throws -> Bool {
        var information = stat()
        if lstat(url.path, &information) == 0 {
            guard information.st_mode & S_IFMT == S_IFDIR else { throw PluginError.invalidManifest("plugin destination must be a directory") }
            return true
        }
        if errno == ENOENT { return false }
        throw PluginError.invalidManifest("plugin destination cannot be inspected")
    }

    private func commitInstallation(candidate: URL, destination: URL, manifest: PluginManifest,
                                    expected: InstalledPlugin?, ownership: PluginOwnership,
                                    policy: PluginInstallPolicy, teamID: String?) async throws -> InstalledPlugin {
        let hadPrevious = try itemExists(destination)
        if hadPrevious && expected == nil { throw PluginError.invalidManifest("an unregistered directory already occupies the plugin destination") }
        let recoveryRoot = pluginsRoot.appending(path: ".Replaced", directoryHint: .isDirectory)
        let backup = recoveryRoot.appending(path: "\(manifest.id)-\(UUID().uuidString)", directoryHint: .isDirectory)
        if hadPrevious {
            try fileManager.createDirectory(at: recoveryRoot, withIntermediateDirectories: true)
            guard try itemExists(recoveryRoot) else { throw PluginError.invalidManifest("plugin recovery directory is unavailable") }
            try fileManager.moveItem(at: destination, to: backup)
        }
        var movedCandidate = false
        do {
            try fileManager.moveItem(at: candidate, to: destination)
            movedCandidate = true
            let installed = InstalledPlugin(manifest: manifest, installPath: destination.path, ownership: ownership,
                                            policy: policy, teamID: teamID, disabledToolNames: expected?.disabledToolNames ?? [])
            return try await store.upsert(installed, ifUnchanged: expected)
        } catch {
            let original = error
            var failed = false
            if movedCandidate {
                do { try fileManager.removeItem(at: destination) } catch { failed = true }
            }
            if hadPrevious {
                do { try fileManager.moveItem(at: backup, to: destination) } catch { failed = true }
            }
            if failed {
                if hadPrevious { throw PluginError.installationRecoveryRequired(backup.path) }
                throw PluginError.installationCleanupRequired(destination.path)
            }
            throw original
        }
    }

    @discardableResult
    public func uninstall(pluginID: String) async throws -> URL {
        try await gate.run { [self] in try await self.uninstallStaged(pluginID: pluginID) }
    }

    private func uninstallStaged(pluginID: String) async throws -> URL {
        guard let plugin = try await store.plugin(id: pluginID) else { throw PluginError.pluginNotFound }
        guard plugin.policy.permitsRemoval else { throw PluginError.removalDenied }
        let source = URL(fileURLWithPath: plugin.installPath)
        guard source.standardizedFileURL == pluginsRoot.appending(path: pluginID, directoryHint: .isDirectory).standardizedFileURL else {
            throw PluginError.removalDenied
        }
        return try await setupStore.withRemovedValues(pluginID: pluginID, fields: plugin.manifest.variables) { [self] in
            try await self.commitRemoval(plugin: plugin, source: source)
        }
    }

    private func commitRemoval(plugin: InstalledPlugin, source: URL) async throws -> URL {
        let recoveryRoot = pluginsRoot.appending(path: ".Removed", directoryHint: .isDirectory)
        try fileManager.createDirectory(at: recoveryRoot, withIntermediateDirectories: true)
        guard try itemExists(recoveryRoot) else { throw PluginError.invalidManifest("plugin recovery directory is unavailable") }
        let destination = recoveryRoot.appending(path: "\(plugin.id)-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString)", directoryHint: .isDirectory)
        let hadSource = try itemExists(source)
        if hadSource { try fileManager.moveItem(at: source, to: destination) }
        do {
            _ = try await store.remove(id: plugin.id, ifUnchanged: plugin)
            return destination
        } catch {
            if hadSource {
                do { try fileManager.moveItem(at: destination, to: source) }
                catch { throw PluginError.installationRecoveryRequired(destination.path) }
            }
            throw error
        }
    }

    public func connectorConfigurations() async throws -> [PluginConnectorConfiguration] {
        var values: [PluginConnectorConfiguration] = []
        for plugin in try await store.list() {
            let root = URL(fileURLWithPath: plugin.installPath).resolvingSymlinksInPath().standardizedFileURL
            for connector in plugin.manifest.connectors {
                guard let path = connector.configurationPath else { continue }
                let relative = try PluginSecurity.safeRelativePath(path)
                let url = root.appending(path: relative).resolvingSymlinksInPath().standardizedFileURL
                guard url.path.hasPrefix(root.path + "/") else { throw PluginError.unsafePath(path) }
                let facts = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
                guard facts.isRegularFile == true, facts.isSymbolicLink != true,
                      Int64(facts.fileSize ?? 0) <= pluginManifestMaximumBytes else { throw PluginError.manifestTooLarge }
                values.append(.init(pluginID: plugin.id, connector: connector, data: try Data(contentsOf: url)))
            }
        }
        return values
    }

    private func pluginRoot(in extracted: URL) throws -> URL {
        if fileManager.fileExists(atPath: extracted.appending(path: "plugin.json").path) { return extracted }
        let children = try fileManager.contentsOfDirectory(at: extracted, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
        let candidates = children.filter { fileManager.fileExists(atPath: $0.appending(path: "plugin.json").path) }
        guard candidates.count == 1 else { throw PluginError.invalidManifest("archive must contain exactly one plugin root") }
        return candidates[0]
    }
}
