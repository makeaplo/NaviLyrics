import XCTest
@testable import NaviLyrics

@MainActor
private final class StubPasswordCredentialStore: PasswordCredentialStore {
    var password: String?
    var canSave = true
    var canDelete = true
    func load() -> String? { password }
    func save(_ password: String) -> Bool {
        if canSave { self.password = password }
        return canSave
    }
    func delete() { if canDelete { password = nil } }
}

final class CredentialStorageTests: XCTestCase {
    @MainActor
    func testSecureStorageFailureNeverWritesPasswordToPreferencesOrReusesOldPassword() throws {
        let suite = "Credentials.failure.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let keychain = StubPasswordCredentialStore()
        keychain.password = "old-secret"
        keychain.canSave = false
        keychain.canDelete = false
        let settings = AppSettings(defaults: defaults, credentialStore: keychain)
        settings.updateConnection(serverURL: "https://music.example", username: "alice", password: "new-secret")
        XCTAssertEqual(settings.password, "new-secret")
        XCTAssertNil(defaults.string(forKey: "password"))
        XCTAssertNotNil(settings.credentialStorageWarning)
        let restored = AppSettings(defaults: defaults, credentialStore: keychain)
        XCTAssertEqual(restored.serverURL, "https://music.example")
        XCTAssertEqual(restored.username, "alice")
        XCTAssertEqual(restored.password, "")
        XCTAssertFalse(restored.hasSavedConnection)
    }

    @MainActor
    func testSuccessfulSecureSaveRestoresWithoutPlaintextPreferences() throws {
        let suite = "Credentials.success.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let keychain = StubPasswordCredentialStore()
        let settings = AppSettings(defaults: defaults, credentialStore: keychain)
        settings.updateConnection(serverURL: "https://music.example", username: "alice", password: "secret")
        XCTAssertEqual(keychain.password, "secret")
        XCTAssertNil(defaults.string(forKey: "password"))
        XCTAssertNil(settings.credentialStorageWarning)
        let restored = AppSettings(defaults: defaults, credentialStore: keychain)
        XCTAssertTrue(restored.hasSavedConnection)
        XCTAssertEqual(restored.password, "secret")
        restored.clearConnection()
        XCTAssertNil(keychain.password)
        XCTAssertNil(defaults.string(forKey: "serverURL"))
        XCTAssertFalse(restored.hasSavedConnection)
    }

    @MainActor
    func testLegacyPlaintextIsRemovedOnBothSuccessfulAndFailedMigration() throws {
        for canSave in [false, true] {
            let suite = "Credentials.migration.\(UUID())"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set("https://music.example", forKey: "serverURL")
            defaults.set("alice", forKey: "username")
            defaults.set("legacy-secret", forKey: "password")
            let keychain = StubPasswordCredentialStore()
            keychain.canSave = canSave
            let settings = AppSettings(defaults: defaults, credentialStore: keychain)
            XCTAssertEqual(settings.password, "legacy-secret")
            XCTAssertNil(defaults.string(forKey: "password"))
            XCTAssertEqual(keychain.password, canSave ? "legacy-secret" : nil)
            XCTAssertEqual(settings.credentialStorageWarning == nil, canSave)
        }
    }
}
