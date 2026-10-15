import AppKit
import XCTest
@testable import XShellMac

@MainActor
final class ApplicationRelaunchTests: XCTestCase {
    func testSetupRequestOwnsFailurePresentationAndNormalRequestsKeepDefaultReporter() {
        var normalErrors = 0, setupErrors = 0
        let relaunch = ApplicationRelaunch(terminate: {}, schedule: { throw NSError(domain: "test", code: 1) },
            reportError: { _ in normalErrors += 1 })
        relaunch.request(onFailure: { _ in setupErrors += 1 })
        XCTAssertFalse(relaunch.prepareForTermination())
        XCTAssertEqual(setupErrors, 1); XCTAssertEqual(normalErrors, 0); XCTAssertFalse(relaunch.isRequested)
        relaunch.request(); XCTAssertFalse(relaunch.prepareForTermination())
        XCTAssertEqual(setupErrors, 1); XCTAssertEqual(normalErrors, 1)
    }
    func testRelaunchRequiresAnApplicationThatSurvivesProcessExit() {
        XCTAssertTrue(ApplicationRelaunch.canRelaunch(URL(fileURLWithPath: "/Applications/Docklark.app")))
        XCTAssertTrue(ApplicationRelaunch.canRelaunch(URL(fileURLWithPath: "/tmp/repo with spaces/build/preview.noindex/Docklark Preview.app")))
        XCTAssertFalse(ApplicationRelaunch.canRelaunch(URL(fileURLWithPath: "/tmp/repo/.build/packaging.noindex/stage.ABCDEF/Docklark.app")))
        XCTAssertFalse(ApplicationRelaunch.canRelaunch(URL(fileURLWithPath: "/tmp/repo/.build/debug/XShellMac")))
    }
    func testManualQuitNeverSchedulesRelaunch() {
        var scheduled = 0
        let relaunch = ApplicationRelaunch(terminate: {}, schedule: { scheduled += 1; return {} }, reportError: { _ in XCTFail() })
        XCTAssertTrue(relaunch.prepareForTermination()); XCTAssertEqual(scheduled, 0)
    }

    func testRelaunchIsArmedOnceOnlyAfterQuitApproval() {
        var terminations = 0, scheduled = 0, cancelled = 0
        let relaunch = ApplicationRelaunch(terminate: { terminations += 1 }, schedule: {
            scheduled += 1; return { cancelled += 1 }
        }, reportError: { _ in XCTFail() })
        relaunch.request(); relaunch.request()
        XCTAssertEqual(terminations, 1); XCTAssertEqual(scheduled, 0)
        XCTAssertTrue(relaunch.prepareForTermination()); XCTAssertTrue(relaunch.prepareForTermination())
        XCTAssertEqual(scheduled, 1)
        relaunch.cancel(); XCTAssertEqual(cancelled, 1); XCTAssertFalse(relaunch.isRequested)
    }

    func testCancelledQuitDoesNotLeaveARelaunchForALaterManualQuit() {
        var scheduled = 0
        let relaunch = ApplicationRelaunch(terminate: {}, schedule: { scheduled += 1; return {} }, reportError: { _ in XCTFail() })
        relaunch.request(); relaunch.cancel()
        XCTAssertTrue(relaunch.prepareForTermination()); XCTAssertEqual(scheduled, 0)
        relaunch.request(); XCTAssertTrue(relaunch.prepareForTermination()); XCTAssertEqual(scheduled, 1)
        relaunch.cancel()
    }

    func testFailedHelperPreparationCancelsQuitAndReportsError() {
        var errors = 0
        let relaunch = ApplicationRelaunch(terminate: {}, schedule: { throw CocoaError(.fileNoSuchFile) }, reportError: { _ in errors += 1 })
        relaunch.request()
        XCTAssertFalse(relaunch.prepareForTermination()); XCTAssertFalse(relaunch.isRequested)
        XCTAssertEqual(errors, 1)
        XCTAssertTrue(relaunch.prepareForTermination()); XCTAssertEqual(errors, 1)
    }

    func testHelperWaitsForOldProcessAndPreservesLiteralApplicationPath() async throws {
        let parent = Process(); parent.executableURL = URL(fileURLWithPath: "/bin/sleep"); parent.arguments = ["10"]
        try parent.run()
        defer { if parent.isRunning { parent.terminate(); parent.waitUntilExit() } }
        let output = Pipe(), helper = Process()
        let application = "/tmp/Docklark with spaces ' quotes \" $(not-a-command);.app"
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        helper.arguments = ["-c", ApplicationRelaunch.waitAndOpenScript.replacingOccurrences(of: "/usr/bin/open", with: "/bin/echo"),
                            "test", String(parent.processIdentifier), application]
        helper.standardOutput = output
        try helper.run()
        defer { if helper.isRunning { helper.terminate(); helper.waitUntilExit() } }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(helper.isRunning)
        parent.terminate(); parent.waitUntilExit()
        helper.waitUntilExit()
        XCTAssertEqual(helper.terminationStatus, 0)
        XCTAssertEqual(String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self), "-a " + application)
    }
}
