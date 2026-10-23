import XCTest

@testable import SessionCore

final class SSHForwardRuntimeStateTests: XCTestCase {
    func testEditingConnectionFieldsRetainsSavedMetadata() {
        var rule = SSHPortForward(kind: .local, listenPort: 8080, destinationHost: "old", destinationPort: 80)
        rule.id = UUID()
        rule.name = "database"
        rule.startWithSession = false
        let changed = rule.updating(kind: .remote, listenPort: 9090, destinationHost: "new", destinationPort: 90)
        XCTAssertEqual(changed.id, rule.id)
        XCTAssertEqual(changed.name, rule.name)
        XCTAssertFalse(changed.startsAutomatically)
        XCTAssertEqual(changed.destinationHost, "new")
    }
    func testSavedEditsCannotHideOriginalRunningListener() {
        let original = SSHPortForward(kind: .local, listenPort: 8080, destinationHost: "old", destinationPort: 80)
        let changed = original.updating(kind: .local, listenPort: 8080, destinationHost: "new", destinationPort: 80)
        var ledger = SSHForwardRuntimeState()
        let rows = ledger.rules(configured: [changed], launched: [original], connected: true)
        XCTAssertEqual(rows.count, 2)
        XCTAssertTrue(ledger.isRunning(original, launched: [original], connected: true))
        XCTAssertFalse(ledger.isRunning(changed, launched: [original], connected: true))
        ledger.record(original, running: false)
        XCTAssertEqual(ledger.rules(configured: [changed], launched: [original], connected: true), [changed])
    }
    func testManuallyStartedRuleRemainsManageableAfterSavedRuleDeletion() {
        let rule = SSHPortForward(kind: .dynamic, listenPort: 8080)
        var ledger = SSHForwardRuntimeState()
        ledger.record(rule, running: true)
        XCTAssertEqual(ledger.rules(configured: [], launched: [], connected: true), [rule])
        ledger.record(rule, running: false)
        XCTAssertTrue(ledger.rules(configured: [], launched: [], connected: true).isEmpty)
    }
    func testMetadataChangesDeduplicateByEffectiveForwardSpecification() {
        var original = SSHPortForward(kind: .dynamic, listenPort: 8080)
        original.id = UUID()
        var renamed = original
        renamed.id = UUID()
        renamed.name = "renamed"
        renamed.startWithSession = false
        let ledger = SSHForwardRuntimeState()
        let rows = ledger.rules(configured: [renamed], launched: [original], connected: true)
        XCTAssertEqual(rows, [renamed])
        XCTAssertTrue(ledger.isRunning(renamed, launched: [original], connected: true))
        XCTAssertFalse(ledger.isRunning(renamed, launched: [original], connected: false))
    }
}
