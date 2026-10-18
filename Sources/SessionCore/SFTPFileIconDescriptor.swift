import Foundation

/// Icon selection is presentation-only. A remote entry never becomes a local file URL;
/// no remote files are downloaded and symbolic links are never followed for their icon.
public enum SFTPFileIconDescriptor: Equatable, Sendable {
    case localFile(String), folder, symbolicLink, filenameExtension(String), executable, generic

    public init(entry: SFTPEntry, localDirectory: URL? = nil) {
        guard (try? entry.rawName.validate()) != nil else { self = .generic; return }
        switch entry.attributes.kind {
        case .symbolicLink: self = .symbolicLink; return
        case .other: self = .generic; return
        case .file, .directory: break
        }
        if let directory = localDirectory, directory.isFileURL, directory.path.hasPrefix("/") {
            guard let name = entry.rawName.utf8 else { self = .generic; return }
            self = .localFile(directory.appendingPathComponent(name).path); return
        }
        if entry.attributes.kind == .directory { self = .folder; return }
        if let dot = entry.name.lastIndex(of: "."), dot != entry.name.startIndex {
            let suffix = entry.name[entry.name.index(after: dot)...]
            if !suffix.isEmpty, suffix.utf8.count <= 32, suffix.utf8.allSatisfy({
                ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122)
            }) {
                self = .filenameExtension(suffix.lowercased()); return
            }
        }
        self = (entry.attributes.permissions ?? 0) & 0o111 != 0 ? .executable : .generic
    }
}
