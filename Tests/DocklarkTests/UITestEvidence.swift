import Foundation

enum UITestEvidence {
    /// Accept the old automation variable while all new tooling uses the product name.
    static var directory: String? {
        ProcessInfo.processInfo.environment["DOCKLARK_UI_EVIDENCE"]
            ?? ProcessInfo.processInfo.environment["XSHELL_UI_EVIDENCE"]
    }
    static var commandTargets: String? {
        ProcessInfo.processInfo.environment["DOCKLARK_COMMAND_TARGET_EVIDENCE"]
            ?? ProcessInfo.processInfo.environment["XSHELL_COMMAND_TARGET_EVIDENCE"]
    }
}
