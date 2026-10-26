import Foundation
import SessionCore

/// Never derive an actionable path from a translated result label or escaped display string.
struct SFTPTransferMenuPaths {
    let localFile: URL?
    let localDirectory: URL
    let localCopy: URL
    let remoteDirectory: SFTPRemotePath
    let remoteCopy: SFTPRemotePath
    let upload: Bool
    init(request: SFTPTransferRequest, completed: Bool, destinationPath: String?) {
        switch request {
        case .upload(let source, let target):
            upload = true; localFile = source; localDirectory = source.deletingLastPathComponent(); localCopy = source
            remoteDirectory = target; remoteCopy = target
        case .download(let source, let target):
            upload = false
            let result = completed ? destinationPath.flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : nil } : nil
            localFile = result; localDirectory = result?.deletingLastPathComponent() ?? target; localCopy = result ?? target
            remoteDirectory = SFTPPath.parent(source); remoteCopy = source
        }
    }
}
