import Foundation
import XCTest
import FiliconAppServices
import FiliconDomain
import FiliconProviderKit
@testable import Filicon

@MainActor
final class PluginImportAppSafetyTests: XCTestCase {
    func testUnsafeCatalogAddressIsRejectedBeforeSaving() async throws {
        let root = TestScratch.directory.appending(path: "FiliconPluginCatalogApp-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let saved = UserDefaults.standard.string(forKey: "FiliconPluginCatalogURL")
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        let previous = model.pluginCatalogURLString
        for value in ["https://user:password@example.test/catalog", "https://example.test/catalog#fragment"] {
            await model.configurePluginCatalog(value)
            XCTAssertNotNil(model.errorMessage)
            XCTAssertTrue(model.pluginCatalogURLString == previous)
            XCTAssertTrue(UserDefaults.standard.string(forKey: "FiliconPluginCatalogURL") == saved)
        }
    }

    func testKeychainReadOnlyTreatsMissingItemAsAbsent() async throws {
        let missing = try await AppPluginSecretStore.read { throw ProviderError.missingCredential(ProviderID(rawValue: "fixture")) }
        XCTAssertNil(missing)
        let present = try await AppPluginSecretStore.read { "fixture-secret" }
        XCTAssertEqual(present, "fixture-secret")
        do {
            _ = try await AppPluginSecretStore.read { throw CredentialStoreError.osStatus(-25308) }
            XCTFail("An unavailable Keychain must not look like a missing item")
        } catch let error as CredentialStoreError {
            XCTAssertEqual(error, .osStatus(-25308))
        }
    }

    func testImportReportsUnregisteredDestinationWithoutChangingIt() async throws {
        let root = TestScratch.directory.appending(path: "FiliconPluginImportApp-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "fixture"), destination = root.appending(path: "plugins/demo")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try Data(#"{"id":"demo","name":"Demo","version":"1"}"#.utf8).write(to: source.appending(path: "plugin.json"))
        try Data("new".utf8).write(to: source.appending(path: "payload"))
        try Data("keep".utf8).write(to: destination.appending(path: "payload"))
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.importPlugin(from: source)
        XCTAssertTrue(model.errorMessage?.contains("unregistered directory") == true)
        XCTAssertTrue(model.installedPlugins.isEmpty)
        XCTAssertEqual(try Data(contentsOf: destination.appending(path: "payload")), Data("keep".utf8))
    }
}
