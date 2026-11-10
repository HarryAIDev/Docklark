import Foundation
import SessionCore
@testable import Docklark

struct TestPasswordPayload: Equatable {
    var passwords: [String: String] = [:]
}

/// Only disposable test values. Models storage failures without any platform credential API.
@MainActor
final class MemoryPasswordStorage {
    struct State {
        var reads = 0
        var writes = 0
        var failRead = false
        var failWrite = false
    }
    private var state = State()
    private var payload = TestPasswordPayload()
    func configure(_ body: (inout State) -> Void) { body(&state) }
    func snapshot() -> State { state }
    func seed(_ value: TestPasswordPayload) throws { payload = value }
    func persisted() throws -> TestPasswordPayload { payload }
    func read() throws -> TestPasswordPayload {
        state.reads += 1
        if state.failRead { throw PasswordVaultError.verificationFailed }
        return payload
    }
    func write(_ value: TestPasswordPayload) throws {
        if state.failWrite { throw PasswordVaultError.verificationFailed }
        state.writes += 1; payload = value
    }
}

@MainActor
final class TestPasswords: PasswordVault {
    private let backend: MemoryPasswordStorage
    private var cached: TestPasswordPayload?
    init(backend: MemoryPasswordStorage) { self.backend = backend }
    private func load() throws -> TestPasswordPayload {
        if let cached { return cached }
        let value = try backend.read(); cached = value; return value
    }
    private func commit(_ value: TestPasswordPayload) throws { try backend.write(value); cached = value }
    func password(account: String) async throws -> String? { try load().passwords[account] }
    func save(_ password: String, account: String) async throws {
        try SSHPasswordPolicy.validate(password)
        var next = try load(); next.passwords[account] = password; try commit(next)
    }
    func remove(account: String) async throws { var next = try load(); next.passwords.removeValue(forKey: account); try commit(next) }
    func insertPasswords(_ passwords: [String: String]) async throws -> PasswordVaultInsertion {
        var next = try load()
        guard passwords.keys.allSatisfy({ next.passwords[$0] == nil }) else { throw PasswordVaultError.insertionConflict }
        next.passwords.merge(passwords) { _, new in new }; try commit(next)
        return .init(passwords: passwords)
    }
    func rollbackInsertion(_ insertion: PasswordVaultInsertion) async throws {
        var next = try load()
        guard insertion.passwords.allSatisfy({ next.passwords[$0.key] == $0.value }) else { throw PasswordVaultError.verificationFailed }
        insertion.passwords.keys.forEach { next.passwords.removeValue(forKey: $0) }; try commit(next)
    }
}
