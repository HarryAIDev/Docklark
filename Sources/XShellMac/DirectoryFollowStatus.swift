import Foundation

enum DirectoryFollowStatus: Equatable {
    case unavailable, needsIntegration, disabled, enabled, synchronizing, waitingForTransfer, waitingForDirectoryChange, hostChanged, failed
    var title: String {
        switch self {
        case .unavailable: toolText("跟随：不可用", "Follow: unavailable")
        case .needsIntegration: toolText("跟随：需集成", "Follow: setup needed")
        case .disabled: toolText("跟随：未启用", "Follow: off")
        case .enabled: toolText("跟随：已启用", "Follow: on")
        case .synchronizing: toolText("跟随：同步中", "Follow: syncing")
        case .waitingForTransfer: toolText("跟随：等待传输", "Follow: waiting")
        case .waitingForDirectoryChange: toolText("跟随：等待目录变化", "Follow: awaiting cd")
        case .hostChanged: toolText("跟随：主机变化", "Follow: host changed")
        case .failed: toolText("跟随：同步失败", "Follow: failed")
        }
    }
}
