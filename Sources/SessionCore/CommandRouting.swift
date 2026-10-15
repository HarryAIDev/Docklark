import Foundation

public enum CommandSendScope: Int, CaseIterable, Sendable {
    // Keep the original raw values stable.
    case activeSession, currentWindow, allWindows, selectedSessions, currentPane, visibleSessions
    public var title: String {
        switch self {
        case .activeSession: L10n.text("command_routing.active_session")
        case .currentWindow: L10n.text("command_routing.all_ssh_sessions_in_this_window")
        case .allWindows: L10n.text("command_routing.all_ssh_sessions_in_all_windows")
        case .selectedSessions: L10n.text("command_routing.selected_windows_sessions")
        case .currentPane: L10n.text("workspace.current_group_ssh")
        case .visibleSessions: L10n.text("workspace.visible_ssh")
        }
    }
}

public struct CommandRecipient: Equatable, Sendable {
    public let sessionID: UUID
    public let windowID: UUID
    public let generation: UUID
    public let isRemote: Bool
    public let canSend: Bool
    public let paneID: UUID?
    public let isVisible: Bool
    public init(sessionID: UUID, windowID: UUID, generation: UUID, isRemote: Bool, canSend: Bool,
                paneID: UUID? = nil, isVisible: Bool = false) {
        self.sessionID = sessionID; self.windowID = windowID; self.generation = generation
        self.isRemote = isRemote; self.canSend = canSend
        self.paneID = paneID; self.isVisible = isVisible
    }
}

/// Snapshot all intended recipients, including temporarily busy ones: never silently send
/// to only the healthy half of a broadcast. A late connection or reconnect invalidates it.
public struct CommandDeliveryPlan: Equatable, Sendable {
    public let scope: CommandSendScope
    public let recipients: [CommandRecipient]
    public let hasMissingSelection: Bool
    public var canSend: Bool { !hasMissingSelection && !recipients.isEmpty && recipients.allSatisfy(\.canSend) }
    /// The scope is explicitly selected beside the input. Broadcasting alone does not
    /// require a second confirmation; dangerous quick commands are confirmed by the UI.
    public var requiresConfirmation: Bool { false }

    public init(scope: CommandSendScope, windowID: UUID, activeSession: UUID?, selected: Set<UUID>,
                candidates: [CommandRecipient], activePane: UUID? = nil) {
        self.scope = scope
        var seen = Set<UUID>()
        recipients = candidates.filter { candidate in
            guard seen.insert(candidate.sessionID).inserted else { return false }
            switch scope {
            case .activeSession: return candidate.windowID == windowID && candidate.sessionID == activeSession
            case .currentWindow: return candidate.windowID == windowID && candidate.isRemote
            case .allWindows: return candidate.isRemote
            case .selectedSessions: return selected.contains(candidate.sessionID)
            case .currentPane: return activePane != nil && candidate.windowID == windowID && candidate.paneID == activePane && candidate.isRemote
            case .visibleSessions: return candidate.windowID == windowID && candidate.isVisible && candidate.isRemote
            }
        }.sorted { $0.sessionID.uuidString < $1.sessionID.uuidString }
        hasMissingSelection = scope == .selectedSessions && Set(recipients.map(\.sessionID)) != selected
    }

    /// Readiness changes do not erase a draft; identity/generation/membership changes do.
    public func hasSameTargets(as other: Self) -> Bool {
        scope == other.scope && hasMissingSelection == other.hasMissingSelection && recipients.count == other.recipients.count &&
        zip(recipients, other.recipients).allSatisfy {
            $0.sessionID == $1.sessionID && $0.generation == $1.generation
        }
    }
    public func canDeliver(comparedWith current: Self) -> Bool {
        canSend && current.canSend && hasSameTargets(as: current)
    }
}

public enum WorkspaceSplitSizing {
    // A pane owns only tabs, the terminal, a monitor strip and its status line.
    public static let minimumWidth = 260.0
    public static let minimumHeight = 200.0
    public static func position(proposed: Double, available: Double, firstMinimum: Double, secondMinimum: Double) -> Double {
        guard available.isFinite, available > 0 else { return 0 }
        let first = firstMinimum.isFinite ? max(0, firstMinimum) : 0
        let second = secondMinimum.isFinite ? max(0, secondMinimum) : 0
        // Defensive only: the window's recursive minimum normally prevents this case.
        if available < first + second { return first + second > 0 ? available * first / (first + second) : available / 2 }
        return min(available - second, max(first, proposed.isFinite ? proposed : available / 2))
    }
}
