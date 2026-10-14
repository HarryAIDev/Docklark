import Foundation

/// Decode only fixed numeric protocol headers. Never log handles, paths, status messages or data.
enum SFTPWireDiagnostics {
    static func fields(_ data: Data) -> [String: String] {
        let header = Array(data.prefix(9))
        var fields = ["packet_bytes": String(data.count)]
        guard let type = header.first else { return fields }
        fields["message_type"] = String(type)
        fields["operation"] = operation(type)
        if header.count >= 5 {
            let value = header[1..<5].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            fields[type == 1 || type == 2 ? "protocol_version" : "request_id"] = String(value)
        }
        if type == 101, header.count >= 9 {
            fields["sftp_status"] = String(header[5..<9].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) })
        }
        return fields
    }
    private static func operation(_ type: UInt8) -> String {
        switch type {
        case 1: "initialize"
        case 2: "version"
        case 3: "open_file"
        case 4: "close_handle"
        case 5: "read_file"
        case 6: "write_file"
        case 7, 8: "stat"
        case 11: "open_directory"
        case 12: "read_directory"
        case 13: "remove_file"
        case 14: "make_directory"
        case 15: "remove_directory"
        case 16: "real_path"
        case 18: "rename"
        case 101: "status"
        case 102: "handle"
        case 103: "file_data"
        case 104: "names"
        case 105: "attributes"
        default: "unknown"
        }
    }
}
