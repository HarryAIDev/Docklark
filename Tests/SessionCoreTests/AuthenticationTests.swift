import Foundation
import XCTest
@testable import SessionCore

final class AuthenticationTests: XCTestCase {
    func testLegacyProfilesDecodeWithoutAuthenticationField() throws {
        let json = #"{"id":"00000000-0000-0000-0000-000000000001","name":"旧连接","kind":"jumpServer","host":"host.example","port":22,"username":"tester","identityFile":"","group":"默认","favorite":true}"#
        let old = try JSONDecoder().decode(ConnectionProfile.self, from: Data(json.utf8))
        XCTAssertNil(old.authentication)
        XCTAssertEqual(old.authenticationMethod, .interactive)
        XCTAssertEqual(try old.configuration().authentication, .interactive)
        let withKey = json.replacingOccurrences(of: #""identityFile":"""#, with: #""identityFile":"/tmp/test-key""#)
        XCTAssertEqual(try JSONDecoder().decode(ConnectionProfile.self, from: Data(withKey.utf8)).authenticationMethod, .privateKey)
    }
    func testPasswordProfileRoundTripContainsNoSecretFields() throws {
        let profile = ConnectionProfile(name: "密码连接", host: "host.example", username: "tester", authentication: .password)
        let data = try JSONEncoder().encode(profile)
        XCTAssertEqual(try JSONDecoder().decode(ConnectionProfile.self, from: data), profile)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertTrue(Set(object.keys).isDisjoint(with: ["password", "passphrase", "otp", "secret"]))
        XCTAssertEqual(object["authentication"] as? String, "password")
    }
    func testPasswordModeDisablesKeysButKeepsHostVerification() throws {
        let config = try SSHLaunchConfiguration(host: "host.example", port: "2222", username: "tester", authentication: .password)
        for option in ["PubkeyAuthentication=no", "PasswordAuthentication=yes", "KbdInteractiveAuthentication=yes", "PreferredAuthentications=password,keyboard-interactive", "StrictHostKeyChecking=ask"] {
            XCTAssertTrue(config.arguments.contains(option))
        }
        XCTAssertFalse(config.arguments.contains("-i"))
        XCTAssertEqual(config.arguments.last, "host.example")
        XCTAssertEqual(config.executable, "/usr/bin/ssh")
    }
    func testPrivateKeyAndPasswordCannotBeCombined() {
        XCTAssertThrowsError(try SSHLaunchConfiguration(host: "host.example", port: "22", username: "tester", identityFile: "/tmp/key", authentication: .password))
        XCTAssertThrowsError(try SSHLaunchConfiguration(host: "host.example", port: "22", username: "tester", authentication: .privateKey))
    }
    func testPrivateKeyPathWithSpacesIsStillOneArgument() throws {
        let config = try SSHLaunchConfiguration(host: "host.example", port: "22", username: "tester", identityFile: "/tmp/key with spaces", authentication: .privateKey)
        let index = try XCTUnwrap(config.arguments.firstIndex(of: "-i"))
        XCTAssertEqual(config.arguments[index + 1], "/tmp/key with spaces")
    }
    func testCredentialKeyIsBoundToEveryEndpointComponent() {
        let id = UUID()
        let original = SSHCredentialKey.account(id: id, host: "one.example", port: 22, username: "tester")
        XCTAssertNotEqual(original, SSHCredentialKey.account(id: UUID(), host: "one.example", port: 22, username: "tester"))
        XCTAssertNotEqual(original, SSHCredentialKey.account(id: id, host: "two.example", port: 22, username: "tester"))
        XCTAssertNotEqual(original, SSHCredentialKey.account(id: id, host: "one.example", port: 2222, username: "tester"))
        XCTAssertNotEqual(original, SSHCredentialKey.account(id: id, host: "one.example", port: 22, username: "other"))
    }
    func testPasswordPreservesSpacesSymbolsAndUnicode() throws {
        for value in ["  demo with spaces  ", "p'\"$`\\;汉字", String(repeating: "a", count: 1022)] {
            XCTAssertNoThrow(try SSHPasswordPolicy.validate(value))
        }
    }
    func testPasswordRejectsLineInjectionAndAskpassTruncation() {
        for value in ["", "a\nb", "a\rb", "a\0b", String(repeating: "a", count: 1023), String(repeating: "密", count: 341)] {
            XCTAssertThrowsError(try SSHPasswordPolicy.validate(value))
        }
    }
    func testOnlyRecognisedAuthenticationPromptsCanUseSavedPassword() {
        for prompt in ["tester@host.example's password: ", "Password: ", "password:", "密码："] {
            XCTAssertTrue(SSHPasswordPolicy.isPasswordPrompt(prompt, username: "tester", host: "host.example"))
        }
    }
    func testSavedPasswordIsNotUsedForOTPKeyPassphraseSudoOrOtherHosts() {
        for prompt in ["Verification code:", "One-time password:", "OTP:", "Enter passphrase for key '/tmp/key':", "[sudo] password for tester:", "tester@other.example's password:", "Password:\nVerification code:", "Are you sure you want to continue connecting (yes/no/[fingerprint])?", "echo Password:"] {
            XCTAssertFalse(SSHPasswordPolicy.isPasswordPrompt(prompt, username: "tester", host: "host.example"))
        }
    }
    func testHostConfirmationIsSeparateFromPasswordPrompt() {
        XCTAssertTrue(SSHPasswordPolicy.isHostConfirmation("Are you sure you want to continue connecting (yes/no/[fingerprint])?"))
        XCTAssertFalse(SSHPasswordPolicy.isHostConfirmation("Password:"))
    }
    func testConfigurationLockReportsContentionAndReleasesOnClose() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("catalog.lock")
        var first: CatalogLock? = try CatalogLock(url: path)
        XCTAssertNotNil(first)
        XCTAssertThrowsError(try CatalogLock(url: path)) { XCTAssertEqual($0 as? CatalogLockError, .alreadyInUse) }
        first = nil
        XCTAssertNoThrow(try CatalogLock(url: path))
    }
}
