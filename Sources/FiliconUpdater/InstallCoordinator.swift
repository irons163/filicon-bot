import Darwin
import Foundation
import Security

public struct PreparedUpdateInstall: Codable, Equatable, Sendable {
    public var preparedApplication: URL
    public var targetApplication: URL
    public var expectedBundleIdentifier: String
    public var expectedVersion: String
    public var expectedBuild: Int
    public var sourceProcessIdentifier: Int32
    public var relaunchAfterInstall: Bool

    public init(
        preparedApplication: URL,
        targetApplication: URL,
        expectedBundleIdentifier: String,
        expectedVersion: String,
        expectedBuild: Int,
        sourceProcessIdentifier: Int32,
        relaunchAfterInstall: Bool = true
    ) throws {
        guard preparedApplication.isFileURL,
              targetApplication.isFileURL,
              preparedApplication.pathExtension == "app",
              targetApplication.pathExtension == "app",
              !expectedBundleIdentifier.isEmpty,
              !expectedVersion.isEmpty,
              expectedBuild > 0,
              sourceProcessIdentifier >= 0 else {
            throw UpdateError.invalidArtifactName
        }
        self.preparedApplication = preparedApplication.standardizedFileURL
        self.targetApplication = targetApplication.standardizedFileURL
        self.expectedBundleIdentifier = expectedBundleIdentifier
        self.expectedVersion = expectedVersion
        self.expectedBuild = expectedBuild
        self.sourceProcessIdentifier = sourceProcessIdentifier
        self.relaunchAfterInstall = relaunchAfterInstall
    }
}

public enum ApplicationBundleVerifier {
    // The running helper can be inside the application being replaced.
    // Capture its signing team before the first check moves either bundle.
    private static let updaterSigningTeam = Result { try currentSigningTeam() }

    public static func verify(
        _ application: URL,
        bundleIdentifier: String,
        version: String? = nil,
        build: Int? = nil
    ) throws {
        try verify(application, bundleIdentifier: bundleIdentifier, version: version, build: build,
                   requiringSigningTeam: updaterSigningTeam.get())
    }

    static func verify(
        _ application: URL,
        bundleIdentifier: String,
        version: String? = nil,
        build: Int? = nil,
        requiringSigningTeam team: String?
    ) throws {
        let info = try verifiedInfo(application, bundleIdentifier: bundleIdentifier, requiringSigningTeam: team)
        if let version, info["CFBundleShortVersionString"] as? String != version {
            throw UpdateError.invalidApplicationBundle("version mismatch")
        }
        if let build {
            let raw = info["CFBundleVersion"] as? String
            guard raw.flatMap(Int.init) == build else {
                throw UpdateError.invalidApplicationBundle("build mismatch")
            }
        }
        if let minimum = info["LSMinimumSystemVersion"] {
            guard let value = minimum as? String, let version = try? ReleaseVersion(value) else {
                throw UpdateError.invalidApplicationBundle("invalid minimum macOS version")
            }
            let system = ProcessInfo.processInfo.operatingSystemVersion
            let current = try ReleaseVersion("\(system.majorVersion).\(system.minorVersion).\(system.patchVersion)")
            guard version <= current else { throw UpdateError.incompatibleSystem(minimumVersion: value) }
        }
    }

    static func installedVersion(_ application: URL, bundleIdentifier: String) throws -> InstalledVersion {
        let info = try verifiedInfo(application, bundleIdentifier: bundleIdentifier, requiringSigningTeam: updaterSigningTeam.get())
        guard let version = info["CFBundleShortVersionString"] as? String,
              let rawBuild = info["CFBundleVersion"] as? String,
              let build = Int(rawBuild), build > 0 else {
            throw UpdateError.invalidApplicationBundle("installed version or build is unavailable")
        }
        return InstalledVersion(version: version, build: build)
    }

    private static func verifiedInfo(
        _ application: URL, bundleIdentifier: String, requiringSigningTeam team: String?
    ) throws -> [String: Any] {
        guard application.isFileURL, application.pathExtension == "app" else {
            throw UpdateError.invalidApplicationBundle("expected a macOS app bundle")
        }
        var staticCode: SecStaticCode?
        let createStatus = SecStaticCodeCreateWithPath(application as CFURL, [], &staticCode)
        guard createStatus == errSecSuccess, let staticCode else {
            throw UpdateError.codeSignatureInvalid(createStatus)
        }
        let requirement = try team.map(teamRequirement)
        let validationFlags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode | kSecCSCheckAllArchitectures)
        let status = SecStaticCodeCheckValidity(staticCode, validationFlags, requirement)
        guard status == errSecSuccess else { throw UpdateError.codeSignatureInvalid(status) }

        // Bundle caches metadata by URL. The install helper checks the same
        // path before and after replacing it, so use the verified code's plist.
        let signedInfo = try signingInformation(for: staticCode)
        guard let info = signedInfo[kSecCodeInfoPList as String] as? [String: Any],
              info["CFBundleIdentifier"] as? String == bundleIdentifier else {
            throw UpdateError.invalidApplicationBundle("bundle identifier mismatch")
        }

        return info
    }

    private static func currentSigningTeam() throws -> String? {
        var code: SecCode?
        let status = SecCodeCopySelf([], &code)
        guard status == errSecSuccess, let code else { throw UpdateError.codeSignatureInvalid(status) }
        var staticCode: SecStaticCode?
        let staticStatus = SecCodeCopyStaticCode(code, [], &staticCode)
        guard staticStatus == errSecSuccess, let staticCode else { throw UpdateError.codeSignatureInvalid(staticStatus) }
        let signedInfo = try signingInformation(for: staticCode)
        if let team = signedInfo[kSecCodeInfoTeamIdentifier as String] as? String { return team }
        // An ad hoc development build has no Team ID. A distributed updater
        // takes the required identity from its own signature.
        guard let flags = signedInfo[kSecCodeInfoFlags as String] as? NSNumber,
              SecCodeSignatureFlags(rawValue: flags.uint32Value).contains(.adhoc) else {
            throw UpdateError.invalidApplicationBundle("updater signing team is unavailable")
        }
        return nil
    }

    private static func signingInformation(for code: SecStaticCode) throws -> [String: Any] {
        var information: CFDictionary?
        let status = SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information)
        guard status == errSecSuccess else { throw UpdateError.codeSignatureInvalid(status) }
        guard let signedInfo = information as? [String: Any] else {
            throw UpdateError.invalidApplicationBundle("code signing information is unavailable")
        }
        return signedInfo
    }

    private static func teamRequirement(_ team: String) throws -> SecRequirement {
        guard !team.isEmpty, team.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) }) else {
            throw UpdateError.invalidApplicationBundle("invalid signing team")
        }
        let expression = "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
        var requirement: SecRequirement?
        let status = SecRequirementCreateWithString(expression as CFString, [], &requirement)
        guard status == errSecSuccess, let requirement else { throw UpdateError.codeSignatureInvalid(status) }
        return requirement
    }
}

public actor UpdateInstallCoordinator {
    private let fileManager: FileManager
    private var preparations: [URL: URL] = [:]

    public init(fileManager: FileManager = .default) {
        self.fileManager = fileManager
    }

    /// Check the running installation before expanding a download or asking
    /// the app to quit. Keep the helper's commit-time filesystem checks.
    public func checkInstallLocation(_ application: URL) throws {
        func issue(for status: Int32) -> UpdateInstallBlock {
            switch status {
            case EROFS: .readOnlyVolume
            case EACCES, EPERM: .permissionDenied
            case ENOSPC, EDQUOT: .insufficientSpace
            default: .locationUnavailable
            }
        }

        try Task.checkCancellation()
        guard application.isFileURL, application.pathExtension == "app" else {
            throw UpdateInstallBlock.locationUnavailable
        }
        let target = application.standardizedFileURL
        let parent = target.deletingLastPathComponent()
        guard parent.path != "/" else { throw UpdateInstallBlock.locationUnavailable }
        var bundleInfo = stat()
        guard lstat(target.path, &bundleInfo) == 0 else { throw issue(for: errno) }
        guard (bundleInfo.st_mode & S_IFMT) == S_IFDIR else { throw UpdateInstallBlock.locationUnavailable }

        var fileSystem = statfs()
        guard statfs(parent.path, &fileSystem) == 0 else { throw issue(for: errno) }
        guard (fileSystem.f_flags & UInt32(MNT_RDONLY)) == 0 else { throw UpdateInstallBlock.readOnlyVolume }

        // The helper must be able to reserve private space beside the app.
        // Creation catches ACLs and volume restrictions that mode bits miss.
        let probe = parent.appending(path: ".filicon-update-check-\(UUID().uuidString)", directoryHint: .isDirectory)
        guard mkdir(probe.path, 0o700) == 0 else { throw issue(for: errno) }
        guard rmdir(probe.path) == 0 else { throw issue(for: errno) }
    }

    public func prepare(
        staged: StagedUpdate,
        stagingDirectory: URL,
        targetApplication: URL,
        expectedBundleIdentifier: String,
        signaturePolicy: SignaturePolicy = .disabled,
        sourceProcessIdentifier: Int32 = ProcessInfo.processInfo.processIdentifier
    ) throws -> PreparedUpdateInstall {
        let root = stagingDirectory.standardizedFileURL
        let artifact = root.appending(path: staged.artifactPath).standardizedFileURL
        guard artifact.path.hasPrefix(root.path + "/"), fileManager.fileExists(atPath: artifact.path) else {
            throw UpdateError.invalidArtifactName
        }
        // A retry can atomically replace the staging directory. Keep the
        // private preparation beside it so that a retry cannot remove it.
        let stagingRoot = root.deletingLastPathComponent()
        let preparationRoot = stagingRoot.appending(
            path: ".prepared-\(UUID().uuidString)", directoryHint: .isDirectory
        )
        try fileManager.createDirectory(at: preparationRoot, withIntermediateDirectories: false,
                                        attributes: [.posixPermissions: 0o700])
        var committed = false
        defer { if !committed { try? fileManager.removeItem(at: preparationRoot) } }

        // A retry can replace the staged directory while an install is being
        // prepared. Extract only a private copy that matches the admitted bytes.
        let containerName = staged.release.artifact.format == .appZip ? "artifact.zip" : "artifact.dmg"
        let container = preparationRoot.appending(path: containerName)
        let payload = preparationRoot.appending(path: "payload", directoryHint: .isDirectory)
        let canonical = try? UpdateService.stagingDirectory(for: staged.release, in: stagingRoot)
        if root.lastPathComponent == canonical?.lastPathComponent {
            try PendingUpdateDownload.withRootLock(in: stagingRoot) { _ in
                try fileManager.copyItem(at: artifact, to: container)
            }
        } else {
            try fileManager.copyItem(at: artifact, to: container)
        }
        defer { try? fileManager.removeItem(at: container) }
        let values = try container.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink == false else {
            throw UpdateError.invalidArtifactName
        }
        try ArtifactVerifier.verify(file: container, artifact: staged.release.artifact, signaturePolicy: signaturePolicy)
        try fileManager.createDirectory(at: payload, withIntermediateDirectories: false)

        let extracted: URL
        switch staged.release.artifact.format {
        case .appZip:
            try run("/usr/bin/ditto", ["-x", "-k", container.path, payload.path])
            extracted = try uniqueApplication(in: payload)
        case .dmg:
            extracted = try extractDMG(container, into: payload)
        }
        try ApplicationBundleVerifier.verify(
            extracted,
            bundleIdentifier: expectedBundleIdentifier,
            version: staged.release.version,
            build: staged.release.build
        )
        try Task.checkCancellation()
        let plan = try PreparedUpdateInstall(
            preparedApplication: extracted,
            targetApplication: targetApplication,
            expectedBundleIdentifier: expectedBundleIdentifier,
            expectedVersion: staged.release.version,
            expectedBuild: staged.release.build,
            sourceProcessIdentifier: sourceProcessIdentifier
        )
        // ZIPs may contain a single application inside another directory.
        // The helper locates the plan beside that application, regardless of
        // the archive's directory layout.
        let planURL = extracted.deletingLastPathComponent().appending(path: "install-plan.json")
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(plan).write(to: planURL, options: .atomic)
        preparations[plan.preparedApplication] = preparationRoot
        committed = true
        return plan
    }

    public nonisolated func launchHelper(for plan: PreparedUpdateInstall, helperURL: URL) throws {
        guard helperURL.isFileURL, FileManager.default.isExecutableFile(atPath: helperURL.path) else {
            throw UpdateError.helperUnavailable
        }
        let planURL = plan.preparedApplication.deletingLastPathComponent().appending(path: "install-plan.json")
        let process = Process()
        process.executableURL = helperURL
        process.arguments = [planURL.path]
        try process.run()
    }

    public func discardPreparation(for plan: PreparedUpdateInstall) {
        guard let root = preparations.removeValue(forKey: plan.preparedApplication) else { return }
        try? fileManager.removeItem(at: root)
    }

    private func extractDMG(_ artifact: URL, into destination: URL) throws -> URL {
        let output = try runCapturing("/usr/bin/hdiutil", ["attach", "-plist", "-nobrowse", "-readonly", artifact.path])
        guard let plist = try PropertyListSerialization.propertyList(from: output, options: [], format: nil) as? [String: Any],
              let entities = plist["system-entities"] as? [[String: Any]],
              let mountPath = entities.compactMap({ $0["mount-point"] as? String }).first else {
            throw UpdateError.extractionFailed("disk image did not provide a mount point")
        }
        defer { _ = try? run("/usr/bin/hdiutil", ["detach", mountPath]) }
        let mountedApp = try uniqueApplication(in: URL(fileURLWithPath: mountPath, isDirectory: true))
        let copied = destination.appending(path: mountedApp.lastPathComponent, directoryHint: .isDirectory)
        try fileManager.copyItem(at: mountedApp, to: copied)
        return copied
    }

    private func uniqueApplication(in root: URL) throws -> URL {
        guard let enumerator = fileManager.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else { throw UpdateError.extractionFailed("cannot enumerate extracted artifact") }
        var applications: [URL] = []
        for case let url as URL in enumerator where url.pathExtension == "app" {
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else {
                throw UpdateError.invalidApplicationBundle("application is not a regular directory")
            }
            applications.append(url)
            enumerator.skipDescendants()
        }
        guard applications.count == 1 else {
            throw UpdateError.extractionFailed("expected exactly one application bundle")
        }
        return applications[0]
    }

    @discardableResult
    private func run(_ executable: String, _ arguments: [String]) throws -> Data {
        try runCapturing(executable, arguments)
    }

    private func runCapturing(_ executable: String, _ arguments: [String]) throws -> Data {
        let process = Process()
        let output = Pipe()
        let errors = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        process.waitUntilExit()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let errorData = errors.fileHandleForReading.readDataToEndOfFile()
        guard process.terminationStatus == 0 else {
            let message = String(decoding: errorData.prefix(1_000), as: UTF8.self)
            throw UpdateError.extractionFailed(message)
        }
        return data
    }
}

public enum PreparedUpdateApplier {
    public typealias Verifier = @Sendable (URL, String, String?, Int?) throws -> Void
    typealias InstalledVersionReader = @Sendable (URL, String) throws -> InstalledVersion

    public static func apply(
        _ plan: PreparedUpdateInstall,
        fileManager: FileManager = .default
    ) throws {
        try apply(plan, fileManager: fileManager, verifier: ApplicationBundleVerifier.verify, processExitTimeout: 120,
                  installedVersion: ApplicationBundleVerifier.installedVersion)
    }

    public static func apply(
        _ plan: PreparedUpdateInstall,
        fileManager: FileManager = .default,
        verifier: Verifier
    ) throws {
        try apply(plan, fileManager: fileManager, verifier: verifier, processExitTimeout: 120)
    }

    static func apply(
        _ plan: PreparedUpdateInstall,
        fileManager: FileManager,
        verifier: Verifier,
        processExitTimeout: TimeInterval,
        installedVersion: InstalledVersionReader? = nil
    ) throws {
        try validatePlanPaths(plan)
        try waitForProcessExit(plan.sourceProcessIdentifier, timeout: processExitTimeout)
        try install(plan, fileManager: fileManager, verifier: verifier, installedVersion: installedVersion)

        if plan.relaunchAfterInstall {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            process.arguments = ["-n", plan.targetApplication.path]
            let diagnostics = Pipe()
            process.standardError = diagnostics
            do { try process.run() }
            catch { throw UpdateError.relaunchFailed(error.localizedDescription) }
            let errorData = diagnostics.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                let message = String(decoding: errorData.prefix(1_000), as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                throw UpdateError.relaunchFailed(message.isEmpty ? "macOS open exit status \(process.terminationStatus)" : message)
            }
        }
    }

    private static func install(_ plan: PreparedUpdateInstall, fileManager: FileManager, verifier: Verifier,
                                installedVersion: InstalledVersionReader?) throws {
        let target = plan.targetApplication
        let parent = target.deletingLastPathComponent()
        let directory = open(parent.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else {
            throw UpdateError.installFailed("Could not open the application directory")
        }
        defer { close(directory) }
        // Independent helpers share the parent lock until verification or
        // rollback finishes. The lock is released even if a helper exits.
        guard flock(directory, LOCK_EX | LOCK_NB) == 0 else {
            let reason = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO).localizedDescription
            throw UpdateError.installFailed("Could not lock the application directory: \(reason)")
        }

        let hadTarget = fileManager.fileExists(atPath: target.path)
        if hadTarget {
            do {
                if let installedVersion {
                    let installed = try installedVersion(target, plan.expectedBundleIdentifier)
                    let current = try ReleaseVersion(installed.version)
                    let proposed = try ReleaseVersion(plan.expectedVersion)
                    // A helper can start after a different one installed a
                    // newer release. The verified copy at the target can reopen.
                    guard (proposed, plan.expectedBuild) > (current, installed.build) else { return }
                } else {
                    try verifier(target, plan.expectedBundleIdentifier, nil, nil)
                }
            } catch { throw UpdateError.installFailed(error.localizedDescription) }
        }
        try verifier(plan.preparedApplication, plan.expectedBundleIdentifier, plan.expectedVersion, plan.expectedBuild)

        // The prepared ZIP may have been extracted on a different volume.
        // Verify the copy on the destination volume before replacing either bundle.
        let scratch = parent.appending(path: ".\(target.lastPathComponent).backup-\(UUID().uuidString)", directoryHint: .isDirectory)
        do {
            try fileManager.createDirectory(at: scratch, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
        } catch { throw UpdateError.installFailed(error.localizedDescription) }
        let replacement = scratch.appending(path: target.lastPathComponent, directoryHint: .isDirectory)
        var preserveBackup = false
        defer { if !preserveBackup { try? fileManager.removeItem(at: scratch) } }

        do {
            try fileManager.copyItem(at: plan.preparedApplication, to: replacement)
            try verifier(replacement, plan.expectedBundleIdentifier, plan.expectedVersion, plan.expectedBuild)
            try rename(replacement, to: target, flags: hadTarget ? UInt32(RENAME_SWAP) : UInt32(RENAME_EXCL))
        } catch { throw UpdateError.installFailed(error.localizedDescription) }

        do {
            try verifier(target, plan.expectedBundleIdentifier, plan.expectedVersion, plan.expectedBuild)
        } catch {
            let installError = error.localizedDescription
            do {
                if hadTarget { try rename(replacement, to: target, flags: UInt32(RENAME_SWAP)) }
                else { try rename(target, to: replacement, flags: UInt32(RENAME_EXCL)) }
            } catch {
                if hadTarget {
                    preserveBackup = true
                    throw UpdateError.installFailed(
                        "\(installError); restoring the previous application failed: \(error.localizedDescription); backup location: \(replacement.path)"
                    )
                }
                throw UpdateError.installFailed("\(installError); removing the unsuccessful installation failed: \(error.localizedDescription)")
            }
            throw UpdateError.installFailed(installError)
        }
        // Verification commits the new application before cleanup begins.
        try? fileManager.removeItem(at: plan.preparedApplication)
    }

    private static func rename(_ source: URL, to destination: URL, flags: UInt32) throws {
        guard renamex_np(source.path, destination.path, flags) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private static func validatePlanPaths(_ plan: PreparedUpdateInstall) throws {
        let prepared = plan.preparedApplication.standardizedFileURL.resolvingSymlinksInPath()
        let target = plan.targetApplication.standardizedFileURL.resolvingSymlinksInPath()
        guard prepared.isFileURL, target.isFileURL,
              prepared.pathExtension == "app", target.pathExtension == "app",
              prepared.path != target.path,
              !prepared.path.hasPrefix(target.path + "/"), !target.path.hasPrefix(prepared.path + "/"),
              target.deletingLastPathComponent().path != "/" else {
            throw UpdateError.invalidArtifactName
        }
    }

    private static func waitForProcessExit(_ identifier: Int32, timeout: TimeInterval) throws {
        guard identifier > 1 else { return }
        let deadline = ProcessInfo.processInfo.systemUptime + max(0, timeout)
        while true {
            if kill(identifier, 0) != 0 {
                if errno == ESRCH { return }
                throw UpdateError.installFailed("Could not confirm the running application has exited")
            }
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                throw UpdateError.installFailed("The running application did not exit before the installation deadline")
            }
            usleep(200_000)
        }
    }
}
