import Foundation
import XCTest
@testable import FiliconPlugins

final class PluginInstallationSafetyTests: XCTestCase {
    private func root() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "FiliconPluginSafety-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func source(_ root: URL, manifest: PluginManifest, payload: String) throws -> URL {
        let url = root.appending(path: "source")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try JSONEncoder().encode(manifest).write(to: url.appending(path: "plugin.json"))
        try Data(payload.utf8).write(to: url.appending(path: "payload"))
        return url
    }

    func testUpdateRetainsPreviousFilesAndDisabledTools() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        var manifest = PluginManifest(id: "demo", name: "Demo", version: "1")
        let source = try source(root, manifest: manifest, payload: "old")
        let store = PluginStore(fileURL: root.appending(path: "store.json"))
        let installer = PluginInstaller(pluginsRoot: root.appending(path: "plugins"), store: store,
            setupStore: PluginSetupStore(fileURL: root.appending(path: "setup.json"), secrets: InMemoryPluginSecretStore()))
        _ = try await installer.importUserPlugin(from: .directory(source))
        _ = try await store.setToolDisabled(pluginID: "demo", toolName: "delete", disabled: true)
        manifest.version = "2"
        _ = try self.source(root, manifest: manifest, payload: "new")
        let updated = try await installer.importUserPlugin(from: .directory(source))
        XCTAssertEqual(updated.manifest.version, "2"); XCTAssertEqual(updated.disabledToolNames, ["delete"])
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: updated.installPath).appending(path: "payload")), Data("new".utf8))
        let backups = try FileManager.default.contentsOfDirectory(at: root.appending(path: "plugins/.Replaced"), includingPropertiesForKeys: nil)
        XCTAssertEqual(backups.count, 1)
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(backups.first).appending(path: "payload")), Data("old".utf8))
    }

    func testManagedUpdateRequiresMatchingTeamAndCannotRelaxRequiredPolicy() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        var manifest = PluginManifest(id: "managed", name: "Managed", version: "1")
        let source = try source(root, manifest: manifest, payload: "old")
        let storeURL = root.appending(path: "store.json"), store = PluginStore(fileURL: storeURL)
        let installer = PluginInstaller(pluginsRoot: root.appending(path: "plugins"), store: store,
            setupStore: PluginSetupStore(fileURL: root.appending(path: "setup.json"), secrets: InMemoryPluginSecretStore()))
        _ = try await installer.install(entry: .init(manifest: manifest, ownership: .team, policy: .required, teamID: "team-a"), from: .directory(source))
        let reopened = try await PluginStore(fileURL: storeURL).plugin(id: "managed")
        XCTAssertEqual(reopened?.teamID, "team-a")
        manifest.version = "2"
        _ = try self.source(root, manifest: manifest, payload: "new")
        for entry in [PluginCatalogEntry(manifest: manifest, ownership: .team, policy: .required, teamID: "team-b"),
                      PluginCatalogEntry(manifest: manifest, ownership: .team, policy: .allowed, teamID: "team-a")] {
            do { _ = try await installer.install(entry: entry, from: .directory(source)); XCTFail("Team or required policy mismatch must fail") }
            catch let error as PluginError { XCTAssertEqual(error, .installDenied) }
        }
        let old = try await store.plugin(id: "managed")
        XCTAssertEqual(old?.manifest.version, "1"); XCTAssertEqual(old?.policy, .required)
        _ = try await installer.install(entry: .init(manifest: manifest, ownership: .team, policy: .required, teamID: "team-a"), from: .directory(source))
        let updated = try await store.plugin(id: "managed")
        XCTAssertEqual(updated?.manifest.version, "2"); XCTAssertEqual(updated?.teamID, "team-a")
    }

    func testConcurrentMetadataChangeRollsBackInstallationAndCredentials() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        var manifest = PluginManifest(id: "demo", name: "Demo", version: "1", variables: [.init(name: "token", kind: .secret)])
        let source = try source(root, manifest: manifest, payload: "old")
        let secrets = GatedPluginSecrets(), store = PluginStore(fileURL: root.appending(path: "store.json"))
        let setup = PluginSetupStore(fileURL: root.appending(path: "setup.json"), secrets: secrets)
        let installer = PluginInstaller(pluginsRoot: root.appending(path: "plugins"), store: store, setupStore: setup)
        _ = try await installer.importUserPlugin(from: .directory(source), setupValues: ["token": "old"])
        manifest.version = "2"
        _ = try self.source(root, manifest: manifest, payload: "new")
        let updating = Task { try await installer.importUserPlugin(from: .directory(source), setupValues: ["token": "new"]) }
        for _ in 0..<500 where !(await secrets.isWaiting) { try await Task.sleep(for: .milliseconds(10)) }
        guard await secrets.isWaiting else { await secrets.release(); updating.cancel(); return XCTFail("Setup did not pause") }
        _ = try await store.setToolDisabled(pluginID: "demo", toolName: "delete", disabled: true)
        await secrets.release()
        do { _ = try await updating.value; XCTFail("Concurrent metadata change must reject the update") }
        catch {}
        let plugin = try await store.plugin(id: "demo"), token = await secrets.current()
        XCTAssertEqual(plugin?.manifest.version, "1"); XCTAssertEqual(plugin?.disabledToolNames, ["delete"])
        XCTAssertEqual(token, "old")
        XCTAssertEqual(try Data(contentsOf: root.appending(path: "plugins/demo/payload")), Data("old".utf8))
    }

    func testCancellingWaitingRemovalDoesNotDisturbActiveUpdate() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        var manifest = PluginManifest(id: "demo", name: "Demo", version: "1", variables: [.init(name: "token", kind: .secret)])
        let source = try source(root, manifest: manifest, payload: "old")
        let secrets = GatedPluginSecrets(), store = PluginStore(fileURL: root.appending(path: "store.json"))
        let installer = PluginInstaller(pluginsRoot: root.appending(path: "plugins"), store: store,
            setupStore: PluginSetupStore(fileURL: root.appending(path: "setup.json"), secrets: secrets))
        _ = try await installer.importUserPlugin(from: .directory(source), setupValues: ["token": "old"])
        manifest.version = "2"; _ = try self.source(root, manifest: manifest, payload: "new")
        let updating = Task { try await installer.importUserPlugin(from: .directory(source), setupValues: ["token": "new"]) }
        for _ in 0..<500 where !(await secrets.isWaiting) { try await Task.sleep(for: .milliseconds(10)) }
        guard await secrets.isWaiting else { await secrets.release(); updating.cancel(); return XCTFail("Update did not pause") }
        let probe = PluginCompletionProbe()
        let removing = Task {
            do { _ = try await installer.uninstall(pluginID: "demo"); await probe.finish(cancelled: false) }
            catch is CancellationError { await probe.finish(cancelled: true) }
            catch { await probe.finish(cancelled: false) }
        }
        try await Task.sleep(for: .milliseconds(50)); removing.cancel()
        for _ in 0..<100 where !(await probe.finished) { try await Task.sleep(for: .milliseconds(10)) }
        let finishedBeforeRelease = await probe.finished, wasCancelled = await probe.cancelled
        await secrets.release()
        _ = try await updating.value
        await removing.value
        XCTAssertTrue(finishedBeforeRelease); XCTAssertTrue(wasCancelled)
        let plugin = try await store.plugin(id: "demo")
        XCTAssertEqual(plugin?.manifest.version, "2")
        XCTAssertEqual(try Data(contentsOf: root.appending(path: "plugins/demo/payload")), Data("new".utf8))
    }

    func testCancellationDuringCredentialWriteRestoresPreviousState() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        var manifest = PluginManifest(id: "demo", name: "Demo", version: "1", variables: [.init(name: "token", kind: .secret)])
        let source = try source(root, manifest: manifest, payload: "old")
        let secrets = GatedPluginSecrets(), store = PluginStore(fileURL: root.appending(path: "store.json"))
        let installer = PluginInstaller(pluginsRoot: root.appending(path: "plugins"), store: store,
            setupStore: PluginSetupStore(fileURL: root.appending(path: "setup.json"), secrets: secrets))
        _ = try await installer.importUserPlugin(from: .directory(source), setupValues: ["token": "old"])
        manifest.version = "2"; _ = try self.source(root, manifest: manifest, payload: "new")
        let updating = Task { try await installer.importUserPlugin(from: .directory(source), setupValues: ["token": "new"]) }
        for _ in 0..<500 where !(await secrets.isWaiting) { try await Task.sleep(for: .milliseconds(10)) }
        guard await secrets.isWaiting else { await secrets.release(); updating.cancel(); return XCTFail("Credential write did not pause") }
        updating.cancel(); await secrets.release()
        do { _ = try await updating.value; XCTFail("Cancelled update must fail") }
        catch is CancellationError {}
        let plugin = try await store.plugin(id: "demo"), token = await secrets.current()
        XCTAssertEqual(plugin?.manifest.version, "1"); XCTAssertEqual(token, "old")
        XCTAssertEqual(try Data(contentsOf: root.appending(path: "plugins/demo/payload")), Data("old".utf8))
    }

    func testSecretWriteFailureRestoresEveryPreviousValue() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let secrets = FailingPluginSecrets(), setup = PluginSetupStore(fileURL: root.appending(path: "setup.json"), secrets: secrets)
        let manifest = PluginManifest(id: "demo", name: "Demo", version: "1", variables: [
            .init(name: "first", kind: .secret), .init(name: "second", kind: .secret), .init(name: "region")
        ])
        try await setup.save(values: ["first": "one", "second": "two", "region": "us"], for: manifest)
        do { try await setup.save(values: ["first": "new", "second": "fail-after-write", "region": "eu"], for: manifest); XCTFail("Injected write failure must fail") }
        catch {}
        let values = try await setup.resolvedValues(for: manifest)
        XCTAssertEqual(values, ["first": "one", "second": "two", "region": "us"])
    }

    func testFailedCredentialRemovalLeavesInstalledPluginIntact() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let manifest = PluginManifest(id: "demo", name: "Demo", version: "1", variables: [.init(name: "token", kind: .secret)])
        let source = try source(root, manifest: manifest, payload: "existing")
        let secrets = FailingPluginSecrets(), store = PluginStore(fileURL: root.appending(path: "store.json"))
        let setup = PluginSetupStore(fileURL: root.appending(path: "setup.json"), secrets: secrets)
        let installer = PluginInstaller(pluginsRoot: root.appending(path: "plugins"), store: store, setupStore: setup)
        _ = try await installer.importUserPlugin(from: .directory(source), setupValues: ["token": "original"])
        await secrets.failNextRemoval()
        do { _ = try await installer.uninstall(pluginID: "demo"); XCTFail("Injected secret removal failure must fail") }
        catch {}
        let plugin = try await store.plugin(id: "demo"), values = try await setup.resolvedValues(for: manifest)
        XCTAssertEqual(plugin?.id, "demo"); XCTAssertEqual(values["token"], "original")
        XCTAssertEqual(try Data(contentsOf: root.appending(path: "plugins/demo/payload")), Data("existing".utf8))
    }

    func testFailedRemovalStoreWriteRestoresPluginAndCredentials() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let manifest = PluginManifest(id: "demo", name: "Demo", version: "1", variables: [.init(name: "token", kind: .secret)])
        let source = try source(root, manifest: manifest, payload: "existing")
        let storeDirectory = root.appending(path: "store")
        try FileManager.default.createDirectory(at: storeDirectory, withIntermediateDirectories: true)
        let secrets = InMemoryPluginSecretStore(), store = PluginStore(fileURL: storeDirectory.appending(path: "plugins.json"))
        let setup = PluginSetupStore(fileURL: root.appending(path: "setup.json"), secrets: secrets)
        let installer = PluginInstaller(pluginsRoot: root.appending(path: "plugins"), store: store, setupStore: setup)
        _ = try await installer.importUserPlugin(from: .directory(source), setupValues: ["token": "original"])
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: storeDirectory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: storeDirectory.path) }
        do { _ = try await installer.uninstall(pluginID: "demo"); XCTFail("Store persistence must fail") }
        catch {}
        let plugin = try await store.plugin(id: "demo"), values = try await setup.resolvedValues(for: manifest)
        XCTAssertEqual(plugin?.id, "demo"); XCTAssertEqual(values["token"], "original")
        XCTAssertEqual(try Data(contentsOf: root.appending(path: "plugins/demo/payload")), Data("existing".utf8))
    }

    func testSetupRollbackFailureIsReported() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let secrets = UnrestorablePluginSecrets(), setup = PluginSetupStore(fileURL: root.appending(path: "setup.json"), secrets: secrets)
        let manifest = PluginManifest(id: "demo", name: "Demo", version: "1", variables: [.init(name: "token", kind: .secret)])
        do { try await setup.save(values: ["token": "new"], for: manifest); XCTFail("Both write and restoration must fail") }
        catch let error as PluginError { XCTAssertEqual(error, .setupRollbackFailed) }
        let current = try await secrets.value(pluginID: "demo", name: "token")
        XCTAssertEqual(current, "new")
    }

    func testUnreadableExistingCredentialAbortsBeforeAnyWrite() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let secrets = UnreadablePluginSecrets(), setupURL = root.appending(path: "setup.json")
        let setup = PluginSetupStore(fileURL: setupURL, secrets: secrets)
        let manifest = PluginManifest(id: "demo", name: "Demo", version: "1", variables: [.init(name: "token", kind: .secret)])
        do { try await setup.save(values: ["token": "new"], for: manifest); XCTFail("Unreadable credential must fail closed") }
        catch {}
        let writes = await secrets.writes
        XCTAssertEqual(writes, 0); XCTAssertFalse(FileManager.default.fileExists(atPath: setupURL.path))
    }

    func testLegacyManagedPluginWithoutTeamProvenanceIsNotReplaced() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let manifest = PluginManifest(id: "managed", name: "Managed", version: "1")
        let source = try source(root, manifest: manifest, payload: "new"), destination = root.appending(path: "plugins/managed")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: destination.appending(path: "payload"))
        let store = PluginStore(fileURL: root.appending(path: "store.json"))
        _ = try await store.upsert(.init(manifest: manifest, installPath: destination.path, ownership: .team, policy: .required))
        let installer = PluginInstaller(pluginsRoot: root.appending(path: "plugins"), store: store,
            setupStore: PluginSetupStore(fileURL: root.appending(path: "setup.json"), secrets: InMemoryPluginSecretStore()))
        do {
            _ = try await installer.install(entry: .init(manifest: manifest, ownership: .team, policy: .required, teamID: "team-a"), from: .directory(source))
            XCTFail("Legacy managed plugin has no provable team identity")
        } catch let error as PluginError { XCTAssertEqual(error, .installDenied) }
        XCTAssertEqual(try Data(contentsOf: destination.appending(path: "payload")), Data("old".utf8))
    }

    func testUnregisteredDirectoryIsNeverReplaced() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let manifest = PluginManifest(id: "demo", name: "Demo", version: "1")
        let source = try source(root, manifest: manifest, payload: "new")
        let destination = root.appending(path: "plugins/demo")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try Data("existing".utf8).write(to: destination.appending(path: "payload"))
        let store = PluginStore(fileURL: root.appending(path: "store.json"))
        let setup = PluginSetupStore(fileURL: root.appending(path: "setup.json"), secrets: InMemoryPluginSecretStore())
        let installer = PluginInstaller(pluginsRoot: root.appending(path: "plugins"), store: store, setupStore: setup)
        do { _ = try await installer.importUserPlugin(from: .directory(source)); XCTFail("Unregistered directory must be preserved") }
        catch {}
        XCTAssertEqual(try Data(contentsOf: destination.appending(path: "payload")), Data("existing".utf8))
        let installed = try await store.plugin(id: "demo")
        XCTAssertNil(installed)
    }

    func testLocalImportCannotReplaceRequiredManagedPluginOrItsSecrets() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let manifest = PluginManifest(id: "demo", name: "Demo", version: "1", variables: [.init(name: "token", kind: .secret)])
        let source = try source(root, manifest: manifest, payload: "new")
        let destination = root.appending(path: "plugins/demo")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try Data("existing".utf8).write(to: destination.appending(path: "payload"))
        let secrets = InMemoryPluginSecretStore(), store = PluginStore(fileURL: root.appending(path: "store.json"))
        let setup = PluginSetupStore(fileURL: root.appending(path: "setup.json"), secrets: secrets)
        try await setup.save(values: ["token": "original"], for: manifest)
        _ = try await store.upsert(.init(manifest: manifest, installPath: destination.path, ownership: .team, policy: .required))
        let installer = PluginInstaller(pluginsRoot: root.appending(path: "plugins"), store: store, setupStore: setup)
        do { _ = try await installer.importUserPlugin(from: .directory(source), setupValues: ["token": "replacement"]); XCTFail("Managed plugin must be preserved") }
        catch {}
        XCTAssertEqual(try Data(contentsOf: destination.appending(path: "payload")), Data("existing".utf8))
        let plugin = try await store.plugin(id: "demo"), token = await secrets.value(pluginID: "demo", name: "token")
        XCTAssertEqual(plugin?.policy, .required); XCTAssertEqual(plugin?.ownership, .team)
        XCTAssertEqual(token, "original")
    }

    func testMissingRequiredFieldDoesNotChangeExistingSecret() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let secrets = InMemoryPluginSecretStore(), setup = PluginSetupStore(fileURL: root.appending(path: "setup.json"), secrets: secrets)
        let manifest = PluginManifest(id: "demo", name: "Demo", version: "1", variables: [
            .init(name: "token", kind: .secret), .init(name: "region", required: true)
        ])
        try await setup.save(values: ["token": "original", "region": "us"], for: manifest)
        do { try await setup.save(values: ["token": "replacement"], for: manifest); XCTFail("Missing required field must fail") }
        catch let error as PluginError { XCTAssertEqual(error, .missingRequiredVariable("region")) }
        let token = await secrets.value(pluginID: "demo", name: "token")
        let values = try await setup.resolvedValues(for: manifest)
        XCTAssertEqual(token, "original"); XCTAssertEqual(values["region"], "us")
    }

    func testFailedInstallRestoresExistingSetup() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let manifest = PluginManifest(id: "demo", name: "Demo", version: "1", variables: [
            .init(name: "token", kind: .secret), .init(name: "region")
        ])
        let source = try source(root, manifest: manifest, payload: "new")
        let secrets = InMemoryPluginSecretStore(), setup = PluginSetupStore(fileURL: root.appending(path: "setup.json"), secrets: secrets)
        try await setup.save(values: ["token": "original", "region": "us"], for: manifest)
        let blocked = root.appending(path: "read-only")
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: blocked.appending(path: "sentinel"))
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: blocked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: blocked.path) }
        let store = PluginStore(fileURL: blocked.appending(path: "store.json"))
        let installer = PluginInstaller(pluginsRoot: root.appending(path: "plugins"), store: store, setupStore: setup)
        do { _ = try await installer.importUserPlugin(from: .directory(source), setupValues: ["token": "new", "region": "eu"]); XCTFail("Store write must fail") }
        catch {}
        let values = try await setup.resolvedValues(for: manifest)
        XCTAssertEqual(values, ["token": "original", "region": "us"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appending(path: "plugins/demo").path))
        XCTAssertEqual(try Data(contentsOf: blocked.appending(path: "sentinel")), Data("keep".utf8))
    }

    func testFailedUpdateRestoresPreviousDirectoryAndCredentials() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        var manifest = PluginManifest(id: "demo", name: "Demo", version: "1", variables: [.init(name: "token", kind: .secret)])
        let source = try source(root, manifest: manifest, payload: "old"), storeDirectory = root.appending(path: "store")
        try FileManager.default.createDirectory(at: storeDirectory, withIntermediateDirectories: true)
        let secrets = InMemoryPluginSecretStore(), store = PluginStore(fileURL: storeDirectory.appending(path: "plugins.json"))
        let setup = PluginSetupStore(fileURL: root.appending(path: "setup.json"), secrets: secrets)
        let installer = PluginInstaller(pluginsRoot: root.appending(path: "plugins"), store: store, setupStore: setup)
        _ = try await installer.importUserPlugin(from: .directory(source), setupValues: ["token": "old"])
        manifest.version = "2"; _ = try self.source(root, manifest: manifest, payload: "new")
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: storeDirectory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: storeDirectory.path) }
        do { _ = try await installer.importUserPlugin(from: .directory(source), setupValues: ["token": "new"]); XCTFail("Store persistence must fail") }
        catch {}
        let plugin = try await store.plugin(id: "demo"), token = await secrets.value(pluginID: "demo", name: "token")
        XCTAssertEqual(plugin?.manifest.version, "1"); XCTAssertEqual(token, "old")
        XCTAssertEqual(try Data(contentsOf: root.appending(path: "plugins/demo/payload")), Data("old".utf8))
    }
}

private actor GatedPluginSecrets: PluginSecretStore {
    private var value: String?
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var isWaiting = false
    func set(_ value: String, pluginID: String, name: String) async throws {
        if value == "new" {
            isWaiting = true
            await withCheckedContinuation { continuation = $0 }
        }
        self.value = value
    }
    func value(pluginID: String, name: String) async throws -> String? { value }
    func remove(pluginID: String, name: String) async throws { value = nil }
    func release() { continuation?.resume(); continuation = nil }
    func current() -> String? { value }
}

private actor PluginCompletionProbe {
    private(set) var finished = false
    private(set) var cancelled = false
    func finish(cancelled: Bool) { self.cancelled = cancelled; finished = true }
}

private actor FailingPluginSecrets: PluginSecretStore {
    private var values: [String: String] = [:]
    private var shouldFailRemoval = false
    func set(_ value: String, pluginID: String, name: String) async throws {
        values[name] = value
        if value == "fail-after-write" { throw PluginError.invalidManifest("injected secret failure") }
    }
    func value(pluginID: String, name: String) async throws -> String? { values[name] }
    func remove(pluginID: String, name: String) async throws {
        values.removeValue(forKey: name)
        if shouldFailRemoval { shouldFailRemoval = false; throw PluginError.invalidManifest("injected secret removal failure") }
    }
    func failNextRemoval() { shouldFailRemoval = true }
}

private actor UnrestorablePluginSecrets: PluginSecretStore {
    private var stored = "old"
    func set(_ value: String, pluginID: String, name: String) async throws {
        if value == "new" { stored = value }
        throw PluginError.invalidManifest("injected write and restore failure")
    }
    func value(pluginID: String, name: String) async throws -> String? { stored }
    func remove(pluginID: String, name: String) async throws { throw PluginError.invalidManifest("injected removal failure") }
}

private actor UnreadablePluginSecrets: PluginSecretStore {
    private(set) var writes = 0
    func set(_ value: String, pluginID: String, name: String) async throws { writes += 1 }
    func value(pluginID: String, name: String) async throws -> String? { throw PluginError.invalidManifest("injected credential read failure") }
    func remove(pluginID: String, name: String) async throws { writes += 1 }
}
