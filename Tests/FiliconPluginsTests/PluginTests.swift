import Foundation
import XCTest
@testable import FiliconPlugins

final class PluginTests: XCTestCase {
    func testArchiveExtractionDoesNotOverwriteExistingDestination() async throws {
        let root = temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "source"), destination = root.appending(path: "destination")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try Data("archive".utf8).write(to: source.appending(path: "item.txt"))
        try Data("preserve".utf8).write(to: destination.appending(path: "item.txt"))
        let archive = root.appending(path: "plugin.zip"), zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip"); zip.currentDirectoryURL = source
        zip.arguments = ["-q", archive.path, "item.txt"]
        try zip.run(); zip.waitUntilExit(); XCTAssertEqual(zip.terminationStatus, 0)
        do { _ = try await SystemPluginArchiveExtractor().extract(archive: archive, to: destination); XCTFail("A nonempty destination must be rejected") }
        catch {}
        XCTAssertEqual(try Data(contentsOf: destination.appending(path: "item.txt")), Data("preserve".utf8))
    }

    func testZipStreamDescriptorExtractsAndCorruptionIsRejectedBeforeExtraction() async throws {
        // Python zipfile writing to a non-seekable stream: raw deflate plus a
        // signed data descriptor, with neither size in the local header.
        let encoded = "UEsDBBQACAAIAA8LZ10AAAAAAAAAAAAAAAAPAAAAZm9sZGVyL2ZpbGUudHh0y8svyk3MUSguKUpNzE1NUYjyDFBIzs8rSc0rAQBQSwcIKVbqbB0AAAAbAAAAUEsBAhQDFAAIAAgADwtnXSlW6mwdAAAAGwAAAA8AAAAAAAAAAAAAAIABAAAAAGZvbGRlci9maWxlLnR4dFBLBQYAAAAAAQABAD0AAABaAAAAAAA="
        let original = try XCTUnwrap(Data(base64Encoded: encoded))
        for scenario in ["valid", "unsigned-descriptor", "payload", "descriptor", "unlisted"] {
            let root = temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let archive = root.appending(path: "plugin.zip"), destination = root.appending(path: "extracted")
            var bytes = original
            if scenario == "unsigned-descriptor" {
                bytes.removeSubrange(74..<78)
                let end = try XCTUnwrap(bytes.range(of: Data([0x50, 0x4b, 0x05, 0x06]))?.lowerBound)
                bytes.replaceSubrange((end + 16)..<(end + 20), with: [86, 0, 0, 0])
            }
            if scenario == "payload" { bytes[48] ^= 0x10 }
            if scenario == "descriptor" { bytes[78] ^= 0x10 }
            if scenario == "unlisted" {
                bytes.insert(0, at: 0)
                let central = try XCTUnwrap(bytes.range(of: Data([0x50, 0x4b, 0x01, 0x02]))?.lowerBound)
                let end = try XCTUnwrap(bytes.range(of: Data([0x50, 0x4b, 0x05, 0x06]))?.lowerBound)
                bytes.replaceSubrange((central + 42)..<(central + 46), with: [1, 0, 0, 0])
                bytes.replaceSubrange((end + 16)..<(end + 20), with: [91, 0, 0, 0])
            }
            try bytes.write(to: archive)
            if scenario == "valid" || scenario == "unsigned-descriptor" {
                _ = try await SystemPluginArchiveExtractor().extract(archive: archive, to: destination)
                XCTAssertEqual(try Data(contentsOf: destination.appending(path: "folder/file.txt")), Data("normal streamed ZIP content".utf8))
            } else {
                do { _ = try await SystemPluginArchiveExtractor().extract(archive: archive, to: destination); XCTFail("The \(scenario) ZIP must be rejected") }
                catch {}
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [])
            }
        }
    }

    func testCommonZipToolsAndStoredFilesRemainUsable() async throws {
        let root = temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "source")
        try FileManager.default.createDirectory(at: source.appending(path: "folder"), withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: source.appending(path: "folder/file.txt"))
        try Data().write(to: source.appending(path: "empty.txt"))
        for tool in ["zip", "ditto"] {
            let archive = root.appending(path: "\(tool).zip"), destination = root.appending(path: "extracted-\(tool)")
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tool == "zip" ? "/usr/bin/zip" : "/usr/bin/ditto")
            process.currentDirectoryURL = source
            process.arguments = tool == "zip" ? ["-0", "-q", "-r", archive.path, "folder", "empty.txt"] : ["-c", "-k", source.path, archive.path]
            try process.run(); process.waitUntilExit(); XCTAssertEqual(process.terminationStatus, 0)
            _ = try await SystemPluginArchiveExtractor().extract(archive: archive, to: destination)
            XCTAssertEqual(try Data(contentsOf: destination.appending(path: "folder/file.txt")), Data("hello".utf8))
            XCTAssertEqual(try Data(contentsOf: destination.appending(path: "empty.txt")), Data())
        }
    }

    func testZipInconsistentHeadersAndForgedExpandedSizeAreRejectedBeforeExtraction() async throws {
        for scenario in ["name", "expanded", "traversal"] {
            let root = temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
            let source = root.appending(path: "source"), destination = root.appending(path: "extracted")
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            let payload = scenario == "expanded" ? Data(repeating: 0, count: 1_024 * 1_024) : Data("ordinary file content".utf8)
            try payload.write(to: source.appending(path: "evil.txt"))
            let archive = root.appending(path: "plugin.zip")
            let zip = Process(); zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
            zip.currentDirectoryURL = source
            zip.arguments = ["-q", archive.path, "evil.txt"]
            try zip.run(); zip.waitUntilExit(); XCTAssertEqual(zip.terminationStatus, 0)
            var bytes = try Data(contentsOf: archive)
            let central = try XCTUnwrap(bytes.range(of: Data([0x50, 0x4b, 0x01, 0x02]))?.lowerBound)
            if scenario == "name" {
                bytes.replaceSubrange((central + 46)..<(central + 54), with: Data("safe.txt".utf8))
            } else if scenario == "expanded" {
                bytes.replaceSubrange((central + 24)..<(central + 28), with: [1, 0, 0, 0])
                bytes.replaceSubrange(22..<26, with: [1, 0, 0, 0])
            } else {
                bytes.replaceSubrange((central + 46)..<(central + 54), with: Data("../x.txt".utf8))
                bytes.replaceSubrange(30..<38, with: Data("../x.txt".utf8))
            }
            try bytes.write(to: archive)
            do {
                _ = try await SystemPluginArchiveExtractor().extract(archive: archive, to: destination)
                XCTFail("The \(scenario) ZIP must be rejected")
            } catch {}
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [], "No bytes should be extracted for \(scenario)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appending(path: "x.txt").path))
        }
    }

    func testZipSymlinkIsRejectedBeforeExtraction() async throws {
        let root = temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "source"), destination = root.appending(path: "destination")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: source.appending(path: "link"), withDestinationURL: root)
        let archive = root.appending(path: "plugin.zip"), zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip"); zip.currentDirectoryURL = source
        zip.arguments = ["-q", "-y", archive.path, "link"]
        try zip.run(); zip.waitUntilExit(); XCTAssertEqual(zip.terminationStatus, 0)
        do { _ = try await SystemPluginArchiveExtractor().extract(archive: archive, to: destination); XCTFail("ZIP symlinks must be rejected") }
        catch let error as PluginError { XCTAssertEqual(error, .symbolicLinkNotAllowed("link")) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [])
    }

    func testUserImportInstallsTheSingleStagedArchive() async throws {
        let root = temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let archive = root.appending(path: "plugin.tgz")
        try Data("original".utf8).write(to: archive)
        let probe = PluginArchiveProbe()
        let installer = PluginInstaller(pluginsRoot: root.appending(path: "plugins"),
            store: PluginStore(fileURL: root.appending(path: "installed.json")),
            setupStore: PluginSetupStore(fileURL: root.appending(path: "setup.json"), secrets: InMemoryPluginSecretStore()),
            extractor: ReplacingSourceExtractor(source: archive, probe: probe))
        let installed = try await installer.importUserPlugin(from: .archive(archive))
        let calls = await probe.calls
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(installed.ownership, .user)
        XCTAssertEqual(installed.policy, .allowed)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: installed.installPath).appending(path: "payload")), Data("original".utf8))
        XCTAssertEqual(try Data(contentsOf: archive), Data("replacement".utf8))
    }

    func testTarCompressionBombIsRejectedBeforeAnyContentsAreExtracted() async throws {
        let root = temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "source"), destination = root.appending(path: "extracted")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data(repeating: 0, count: 1_024 * 1_024).write(to: source.appending(path: "large.bin"))
        let archive = root.appending(path: "plugin.tgz")
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-czf", archive.path, "-C", source.path, "large.bin"]
        try tar.run(); tar.waitUntilExit()
        XCTAssertEqual(tar.terminationStatus, 0)
        do {
            _ = try await SystemPluginArchiveExtractor().extract(archive: archive, to: destination)
            XCTFail("A highly compressed archive must be rejected")
        } catch let error as PluginError {
            XCTAssertEqual(error, .suspiciousCompressionRatio)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [])
    }

    func testValidTarWithSpacesExtractsAfterPreflight() async throws {
        let root = temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "source"), destination = root.appending(path: "extracted")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let bytes = Data("A small plugin resource".utf8)
        try bytes.write(to: source.appending(path: "file with spaces.txt"))
        let archive = root.appending(path: "plugin.tgz")
        let tar = Process(); tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-czf", archive.path, "-C", source.path, "file with spaces.txt"]
        try tar.run(); tar.waitUntilExit(); XCTAssertEqual(tar.terminationStatus, 0)
        let facts = try await SystemPluginArchiveExtractor().extract(archive: archive, to: destination)
        XCTAssertEqual(facts.fileCount, 1)
        XCTAssertEqual(facts.expandedBytes, Int64(bytes.count))
        XCTAssertEqual(try Data(contentsOf: destination.appending(path: "file with spaces.txt")), bytes)
    }

    func testTarPreflightCountsExpandedBytesAcrossEntries() throws {
        let names = "one\ntwo\n"
        let verbose = "-rw-r--r-- 0 0 0 300000000 Jan 1 1970 one\n-rw-r--r-- 0 0 0 300000000 Jan 1 1970 two\n"
        XCTAssertThrowsError(try SystemPluginArchiveExtractor.inspectTarListing(namesOutput: names, verboseOutput: verbose)) { error in
            XCTAssertEqual(error as? PluginError, .extractedContentTooLarge)
        }
        XCTAssertThrowsError(try SystemPluginArchiveExtractor.inspectTarListing(namesOutput: "one\n", verboseOutput: "-rw-r--r-- 0 0 0 -1 Jan 1 1970 one\n"))
    }

    func testTarSymlinkIsRejectedBeforeAnyContentsAreExtracted() async throws {
        let root = temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "source"), destination = root.appending(path: "extracted")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: source.appending(path: "link"), withDestinationURL: URL(fileURLWithPath: "/tmp"))
        let archive = root.appending(path: "plugin.tgz")
        let tar = Process(); tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-czf", archive.path, "-C", source.path, "link"]
        try tar.run(); tar.waitUntilExit(); XCTAssertEqual(tar.terminationStatus, 0)
        do { _ = try await SystemPluginArchiveExtractor().extract(archive: archive, to: destination); XCTFail("Symlink must be rejected") }
        catch let error as PluginError { XCTAssertEqual(error, .symbolicLinkNotAllowed("link")) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [])
    }

    func testArchiveCannotBeReplacedBetweenPreflightAndExtraction() async throws {
        let root = temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let originalDir = root.appending(path: "original"), replacementDir = root.appending(path: "replacement")
        try FileManager.default.createDirectory(at: originalDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: replacementDir, withIntermediateDirectories: true)
        let original = Data("reviewed archive".utf8), replacement = Data("replacement archive".utf8)
        try original.write(to: originalDir.appending(path: "item.txt"))
        try replacement.write(to: replacementDir.appending(path: "item.txt"))
        for kind in ["tgz", "zip"] {
            let archive = root.appending(path: "plugin.\(kind)"), other = root.appending(path: "other.\(kind)")
            for (directory, output) in [(originalDir, archive), (replacementDir, other)] {
                let tool = Process()
                tool.executableURL = URL(fileURLWithPath: kind == "zip" ? "/usr/bin/zip" : "/usr/bin/tar")
                tool.arguments = kind == "zip"
                    ? ["-j", "-q", output.path, directory.appending(path: "item.txt").path]
                    : ["-czf", output.path, "-C", directory.path, "item.txt"]
                try tool.run(); tool.waitUntilExit(); XCTAssertEqual(tool.terminationStatus, 0)
            }
            let gate = PluginArchiveGate(), destination = root.appending(path: "extracted-\(kind)")
            let extractor = SystemPluginArchiveExtractor(afterPreflight: { await gate.pause() })
            let task = Task { try await extractor.extract(archive: archive, to: destination) }
            for _ in 0..<500 where !(await gate.entered) { try await Task.sleep(for: .milliseconds(10)) }
            guard await gate.entered else { await gate.release(); return XCTFail("Preflight did not reach its checkpoint") }
            try Data(contentsOf: other).write(to: archive, options: .atomic)
            await gate.release()
            _ = try await task.value
            XCTAssertEqual(try Data(contentsOf: destination.appending(path: "item.txt")), original)
        }
    }

    func testOversizedArchiveIsRejectedBeforeCallingAnExtractor() async throws {
        let root = temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let archive = root.appending(path: "oversized.tgz")
        _ = FileManager.default.createFile(atPath: archive.path, contents: nil)
        let file = try FileHandle(forWritingTo: archive)
        try file.truncate(atOffset: UInt64(pluginArchiveMaximumBytes + 1)); try file.close()
        let probe = PluginArchiveProbe(), extractor = CountingArchiveExtractor(probe: probe)
        let installer = PluginInstaller(pluginsRoot: root.appending(path: "plugins"),
            store: PluginStore(fileURL: root.appending(path: "installed.json")),
            setupStore: PluginSetupStore(fileURL: root.appending(path: "setup.json"), secrets: InMemoryPluginSecretStore()),
            extractor: extractor)
        do { _ = try await installer.inspect(.archive(archive)); XCTFail("Oversized archive must be rejected") }
        catch let error as PluginError { XCTAssertEqual(error, .archiveTooLarge) }
        let entry = PluginCatalogEntry(manifest: .init(id: "sample", name: "Sample", version: "1"))
        do { _ = try await installer.install(entry: entry, from: .archive(archive)); XCTFail("Oversized archive must be rejected") }
        catch let error as PluginError { XCTAssertEqual(error, .archiveTooLarge) }
        let library = PrivateSkillLibrary(root: root.appending(path: "skills"), extractor: extractor)
        do { _ = try await library.importSkill(id: "sample", from: .archive(archive)); XCTFail("Oversized archive must be rejected") }
        catch let error as PluginError { XCTAssertEqual(error, .archiveTooLarge) }
        let calls = await probe.calls
        XCTAssertEqual(calls, 0)
    }

    func testArchiveSnapshotRejectsSymbolicLink() async throws {
        let root = temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let original = root.appending(path: "original.tgz"), link = root.appending(path: "link.tgz")
        try Data("not an archive".utf8).write(to: original)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: original)
        do {
            _ = try await SystemPluginArchiveExtractor().extract(archive: link, to: root.appending(path: "extracted"))
            XCTFail("A symlink archive must be rejected")
        } catch let error as PluginError {
            XCTAssertEqual(error, .invalidManifest("archive must be a regular file"))
        }
        XCTAssertEqual(try Data(contentsOf: original), Data("not an archive".utf8))
    }

    func testCancellingAfterArchivePreflightDoesNotExtract() async throws {
        let root = temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "source"), destination = root.appending(path: "extracted")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data("reviewed".utf8).write(to: source.appending(path: "item.txt"))
        let archive = root.appending(path: "plugin.tgz")
        let tar = Process(); tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-czf", archive.path, "-C", source.path, "item.txt"]
        try tar.run(); tar.waitUntilExit(); XCTAssertEqual(tar.terminationStatus, 0)
        let gate = PluginArchiveGate(), extractor = SystemPluginArchiveExtractor(afterPreflight: { await gate.pause() })
        let task = Task { try await extractor.extract(archive: archive, to: destination) }
        for _ in 0..<500 where !(await gate.entered) { try await Task.sleep(for: .milliseconds(10)) }
        guard await gate.entered else { await gate.release(); return XCTFail("Preflight did not reach its checkpoint") }
        task.cancel()
        await gate.release()
        do { _ = try await task.value; XCTFail("Cancelled extraction must stop") }
        catch is CancellationError {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [])
    }

    func testArchiveCommandDrainsStderrAndBoundsStdout() async throws {
        let output = try await PluginArchiveCommand.output(executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "/usr/bin/head -c 131072 /dev/zero >&2; printf done"], timeout: 5)
        XCTAssertEqual(output, "done")
        do {
            _ = try await PluginArchiveCommand.output(executable: URL(fileURLWithPath: "/usr/bin/yes"),
                arguments: [], maximumOutputBytes: 1_024, timeout: 5)
            XCTFail("Unbounded output must be rejected")
        } catch let error as PluginError { XCTAssertEqual(error, .tooManyFiles) }
    }

    func testArchiveCommandStopsOnCancellationAndTimeout() async throws {
        let start = ContinuousClock.now
        let operation = Task {
            try await PluginArchiveCommand.output(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["30"], timeout: 10)
        }
        try await Task.sleep(for: .milliseconds(100))
        operation.cancel()
        do { _ = try await operation.value; XCTFail("Cancelled archive tool must stop") }
        catch is CancellationError {}
        XCTAssertLessThan(start.duration(to: .now), .seconds(3))
        do {
            _ = try await PluginArchiveCommand.output(executable: URL(fileURLWithPath: "/bin/sleep"),
                arguments: ["30"], timeout: 0.3)
            XCTFail("Archive tool must respect the deadline")
        } catch let error as PluginError { XCTAssertEqual(error, .invalidManifest("archive tool timed out")) }
    }

    func testCatalogMetadataIsBackwardCompatibleAndTeamOwnershipIsExplicit() throws {
        let legacy = """
        {"id":"legacy","manifest":{"schemaVersion":1,"id":"legacy","name":"Legacy","displayName":"Legacy","version":"1","description":"","connectors":[],"skills":[],"variables":[]},"ownership":"publicMarketplace","policy":"allowed"}
        """
        let decoded = try JSONDecoder().decode(PluginCatalogEntry.self, from: Data(legacy.utf8))
        XCTAssertEqual(decoded.popularity, 0)
        XCTAssertEqual(decoded.authorizationState, .notRequired)
        XCTAssertFalse(decoded.publishedByCurrentUser)

        let team = PluginCatalogEntry(
            manifest: .init(id: "team-plugin", name: "Team", version: "1"),
            ownership: .team,
            policy: .required,
            marketplaceID: "market-1",
            teamID: "team-1",
            popularity: 900,
            authorizationState: .required
        )
        XCTAssertTrue(team.isManagedReadOnly)
        XCTAssertTrue(team.requiresAuthentication)
    }

    func testSparseLegacyManifestAndInstalledArrayRemainReadable() async throws {
        let manifestJSON = #"{"id":"legacy","name":"Legacy","version":"1"}"#
        let manifest = try JSONDecoder().decode(PluginManifest.self, from: Data(manifestJSON.utf8))
        XCTAssertEqual(manifest.schemaVersion, 1)
        XCTAssertEqual(manifest.displayName, "Legacy")
        XCTAssertEqual(manifest.connectors, [])

        let root = temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let installedJSON = #"[{"manifest":{"id":"legacy","name":"Legacy","version":"1"},"installPath":"/tmp/legacy","installedAt":1000}]"#
        let file = root.appending(path: "installed.json")
        try Data(installedJSON.utf8).write(to: file)
        let plugins = try await PluginStore(fileURL: file).list()
        XCTAssertEqual(plugins[0].ownership, .user)
        XCTAssertEqual(plugins[0].installedAt, Date(timeIntervalSince1970: 1000))
    }

    func testHiddenSymlinkAndAuthenticationRequiredInstallFailClosed() async throws {
        let root = temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: source.appending(path: ".hidden-link"), withDestinationURL: URL(fileURLWithPath: "/tmp"))
        XCTAssertThrowsError(try PluginSecurity.inspectDirectory(source))

        let manifest = PluginManifest(id: "auth-plugin", name: "Auth", version: "1")
        let installer = PluginInstaller(
            pluginsRoot: root.appending(path: "plugins"),
            store: PluginStore(fileURL: root.appending(path: "installed.json")),
            setupStore: PluginSetupStore(fileURL: root.appending(path: "setup.json"), secrets: InMemoryPluginSecretStore())
        )
        do {
            _ = try await installer.install(entry: .init(manifest: manifest, authorizationState: .required), from: .directory(source))
            XCTFail("Expected authentication requirement")
        } catch let error as PluginError {
            XCTAssertEqual(error, .authenticationRequired)
        }
    }

    func testManagedPolicyNeedsExplicitClientAndFailsClosed() async throws {
        let withoutClient = PluginManagedPolicyService()
        let emptyRules = try await withoutClient.rules()
        XCTAssertEqual(emptyRules, [])
        let client = TestPolicyClient(rules: [.init(pluginID: "required-plugin", teamID: "team-1", policy: .required)])
        let service = PluginManagedPolicyService(authorizedClient: client)
        let required = try await service.effectivePolicy(pluginID: "required-plugin", catalogPolicy: .allowed)
        let allowed = try await service.effectivePolicy(pluginID: "other", catalogPolicy: .allowed)
        XCTAssertEqual(required, .required)
        XCTAssertEqual(allowed, .allowed)
    }

    func testManifestAndPathsRejectTraversalAndDuplicateSkills() throws {
        XCTAssertThrowsError(try PluginSecurity.safeRelativePath("../secret"))
        XCTAssertThrowsError(try PluginSecurity.safeRelativePath("/absolute"))
        let duplicate = PluginManifest(
            id: "demo-plugin",
            name: "Demo",
            version: "1",
            skills: [
                .init(id: "review", name: "Review", relativePath: "skills/review/SKILL.md"),
                .init(id: "review", name: "Review 2", relativePath: "skills/review2/SKILL.md"),
            ]
        )
        XCTAssertThrowsError(try PluginSecurity.validate(duplicate))
    }

    func testContentLimitsEnforceAllSourceBounds() throws {
        XCTAssertThrowsError(try PluginSecurity.validateContentFacts(.init(fileCount: 50_001, expandedBytes: 1)))
        XCTAssertThrowsError(try PluginSecurity.validateContentFacts(.init(fileCount: 1, expandedBytes: 500 * 1_024 * 1_024 + 1)))
        XCTAssertThrowsError(try PluginSecurity.validateContentFacts(.init(fileCount: 1, expandedBytes: 101, compressedBytes: 1)))
        XCTAssertNoThrow(try PluginSecurity.validateContentFacts(.init(fileCount: 50_000, expandedBytes: 500 * 1_024 * 1_024, compressedBytes: 100 * 1_024 * 1_024)))
    }

    func testCatalogFilterAndThirtySecondCache() async throws {
        let clock = TestNow()
        let connector = PluginCatalogEntry(manifest: .init(id: "calendar", name: "Calendar", version: "1", connectors: [.init(name: "calendar")]))
        let skill = PluginCatalogEntry(manifest: .init(id: "review", name: "Review", version: "1", skills: [.init(id: "review", name: "Review", relativePath: "SKILL.md")]), ownership: .team)
        let client = TestCatalogClient(entries: [connector, skill])
        let cache = PluginCatalogCache(client: client, now: { clock.value })
        let first = try await cache.snapshot()
        XCTAssertEqual(first.entries.count, 2)
        _ = try await cache.snapshot()
        var calls = await client.count()
        XCTAssertEqual(calls, 1)
        clock.value = clock.value.addingTimeInterval(31)
        _ = try await cache.snapshot()
        calls = await client.count()
        XCTAssertEqual(calls, 2)
        let filtered = try await cache.filter(.init(type: .skills, ownership: .team, query: "review"), installedIDs: [])
        XCTAssertEqual(filtered.map(\.id), ["review"])
    }

    func testAtomicDirectoryInstallToolToggleAndRecoverableRemoval() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "source")
        try FileManager.default.createDirectory(at: source.appending(path: "skills/review"), withIntermediateDirectories: true)
        let manifest = PluginManifest(
            id: "demo-plugin",
            name: "Demo",
            version: "1",
            connectors: [.init(name: "demo", configurationPath: "mcp.json")],
            skills: [.init(id: "review", name: "Review", relativePath: "skills/review/SKILL.md")]
        )
        try JSONEncoder().encode(manifest).write(to: source.appending(path: "plugin.json"))
        try Data("skill".utf8).write(to: source.appending(path: "skills/review/SKILL.md"))
        try Data("{}".utf8).write(to: source.appending(path: "mcp.json"))
        let store = PluginStore(fileURL: root.appending(path: "installed.json"))
        let setup = PluginSetupStore(fileURL: root.appending(path: "setup.json"), secrets: InMemoryPluginSecretStore())
        let installer = PluginInstaller(pluginsRoot: root.appending(path: "plugins"), store: store, setupStore: setup)
        let installed = try await installer.install(entry: .init(manifest: manifest), from: .directory(source))
        XCTAssertEqual(installed.id, "demo-plugin")
        _ = try await store.setToolDisabled(pluginID: installed.id, toolName: "delete", disabled: true)
        let stored = try await store.plugin(id: installed.id)
        XCTAssertEqual(stored?.disabledToolNames, Set(["delete"]))
        let configurations = try await installer.connectorConfigurations()
        XCTAssertEqual(configurations.first?.data, Data("{}".utf8))
        let recovery = try await installer.uninstall(pluginID: installed.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: recovery.path))
        let removed = try await store.plugin(id: installed.id)
        XCTAssertNil(removed)
    }

    func testRequiredAndUnknownTeamPoliciesCannotBeRemoved() async throws {
        let root = temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let store = PluginStore(fileURL: root.appending(path: "installed.json"))
        for policy in [PluginInstallPolicy.required, .unknown] {
            let manifest = PluginManifest(id: "policy-\(policy.rawValue)", name: "Policy", version: "1")
            _ = try await store.upsert(.init(manifest: manifest, installPath: root.appending(path: manifest.id).path, ownership: .team, policy: policy))
        }
        let installer = PluginInstaller(
            pluginsRoot: root,
            store: store,
            setupStore: PluginSetupStore(fileURL: root.appending(path: "setup.json"), secrets: InMemoryPluginSecretStore())
        )
        for id in ["policy-required", "policy-unknown"] {
            do { _ = try await installer.uninstall(pluginID: id); XCTFail("Expected policy denial") }
            catch let error as PluginError { XCTAssertEqual(error, .removalDenied) }
        }
    }

    func testSetupSecretsStayOutOfPlaintextStoreAndRequiredFieldsFailClosed() async throws {
        let root = temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let secrets = InMemoryPluginSecretStore()
        let setup = PluginSetupStore(fileURL: root.appending(path: "setup.json"), secrets: secrets)
        let manifest = PluginManifest(
            id: "auth-plugin", name: "Auth", version: "1",
            variables: [.init(name: "region", required: true), .init(name: "token", kind: .secret, required: true)]
        )
        do { try await setup.save(values: ["region": "us"], for: manifest); XCTFail("Expected missing token") }
        catch let error as PluginError { XCTAssertEqual(error, .missingRequiredVariable("token")) }
        try await setup.save(values: ["region": "us", "token": "very-secret"], for: manifest)
        let disk = String(data: try Data(contentsOf: root.appending(path: "setup.json")), encoding: .utf8)!
        XCTAssertFalse(disk.contains("very-secret"))
        let resolved = try await setup.resolvedValues(for: manifest)
        XCTAssertEqual(resolved, ["region": "us", "token": "very-secret"])
    }

    private func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "FiliconPluginsTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    }
}

private final class TestNow: @unchecked Sendable {
    var value = Date(timeIntervalSince1970: 1_000)
}

private actor PluginArchiveGate {
    private(set) var entered = false
    private var continuation: CheckedContinuation<Void, Never>?
    func pause() async {
        entered = true
        await withCheckedContinuation { continuation = $0 }
    }
    func release() { continuation?.resume(); continuation = nil }
}

private actor PluginArchiveProbe {
    private(set) var calls = 0
    func record() { calls += 1 }
}

private struct CountingArchiveExtractor: PluginArchiveExtractor {
    let probe: PluginArchiveProbe
    func extract(archive: URL, to destination: URL) async throws -> PluginContentFacts {
        await probe.record()
        throw PluginError.invalidManifest("unexpected extractor call")
    }
}

private struct ReplacingSourceExtractor: PluginArchiveExtractor {
    let source: URL
    let probe: PluginArchiveProbe
    func extract(archive: URL, to destination: URL) async throws -> PluginContentFacts {
        await probe.record()
        try Data("replacement".utf8).write(to: source, options: .atomic)
        let payload = try Data(contentsOf: archive)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try JSONEncoder().encode(PluginManifest(id: "imported", name: "Imported", version: "1")).write(to: destination.appending(path: "plugin.json"))
        try payload.write(to: destination.appending(path: "payload"))
        return .init(fileCount: 2, expandedBytes: Int64(payload.count))
    }
}

private actor TestCatalogClient: PluginCatalogClient {
    let entries: [PluginCatalogEntry]
    private var calls = 0
    init(entries: [PluginCatalogEntry]) { self.entries = entries }
    func fetchCatalog() -> PluginCatalogSnapshot { calls += 1; return .init(entries: entries) }
    func count() -> Int { calls }
}

private struct TestPolicyClient: PluginTeamPolicyClient {
    let rules: [PluginTeamRule]
    func fetchAuthorizedRules() async throws -> [PluginTeamRule] { rules }
}
