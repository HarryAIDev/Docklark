import AppKit
import Darwin
import Foundation

/// The mounted disk's icon belongs inside the image, not only in the .dmg's xattrs.
/// Finder reads .VolumeIcon.icns when kHasCustomIcon (0x0400) is set on the root.
@MainActor
private enum InstallerIcon {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }
    static let finderInfoName = "com.apple.FinderInfo"

    static func iconData(_ icon: URL) throws -> Data {
        let data = try Data(contentsOf: icon)
        guard data.count >= 8, data.prefix(4) == Data("icns".utf8),
              data.dropFirst(4).prefix(4).reduce(UInt32(0), { ($0 << 8) | UInt32($1) }) == data.count,
              NSImage(contentsOf: icon)?.isValid == true else {
            throw Failure(message: "无效的项目 ICNS 图标：\(icon.lastPathComponent)")
        }
        return data
    }
    static func finderInfo(_ path: String) throws -> [UInt8] {
        let count = getxattr(path, finderInfoName, nil, 0, 0, XATTR_NOFOLLOW)
        if count < 0, errno == ENOATTR { return [UInt8](repeating: 0, count: 32) }
        guard count == 32 else { throw Failure(message: "无法读取 FinderInfo（errno=\(errno)）。") }
        var result = [UInt8](repeating: 0, count: 32)
        let read = result.withUnsafeMutableBytes { getxattr(path, finderInfoName, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW) }
        guard read == 32 else { throw Failure(message: "FinderInfo 读取不完整。") }
        return result
    }
    static func writeFinderInfo(_ data: [UInt8], at path: String) throws {
        guard data.count == 32 else { throw Failure(message: "FinderInfo 必须为 32 字节。") }
        let result = data.withUnsafeBytes { setxattr(path, finderInfoName, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW) }
        guard result == 0 else { throw Failure(message: "无法设置自定义图标标记（errno=\(errno)）。") }
    }
    static func requireDirectory(_ volume: URL) throws {
        let values = try volume.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else {
            throw Failure(message: "卷图标目标必须是真实目录，不能是符号链接。")
        }
    }
    static func installVolume(_ volume: URL, icon: URL) throws {
        try requireDirectory(volume)
        let data = try iconData(icon)
        try data.write(to: volume.appendingPathComponent(".VolumeIcon.icns"), options: .atomic)
        var info = try finderInfo(volume.path)
        // Finder flags are big-endian at bytes 8–9. Preserve all other root metadata.
        info[8] |= 0x04
        try writeFinderInfo(info, at: volume.path)
        try verifyVolume(volume, icon: icon)
    }
    static func verifyVolume(_ volume: URL, icon: URL) throws {
        try requireDirectory(volume)
        let actual = try Data(contentsOf: volume.appendingPathComponent(".VolumeIcon.icns"))
        guard actual == (try iconData(icon)), try finderInfo(volume.path)[8] & 0x04 != 0 else {
            throw Failure(message: "安装镜像未保留项目图标或卷自定义图标标记。")
        }
    }
    static func setFile(_ file: URL, icon: URL) throws {
        _ = try iconData(icon)
        let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let image = NSImage(contentsOf: icon),
              NSWorkspace.shared.setIcon(image, forFile: file.path, options: []),
              try finderInfo(file.path)[8] & 0x04 != 0 else {
            throw Failure(message: "无法为 DMG 文件设置项目图标。")
        }
    }
    static func selfTest(icon: URL) throws {
        _ = try iconData(icon)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("docklark-icon-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        var original = [UInt8](repeating: 0, count: 32)
        original[9] = 0x10; original[31] = 0x5a
        try writeFinderInfo(original, at: directory.path)
        try installVolume(directory, icon: icon)
        try installVolume(directory, icon: icon) // Idempotent; preserve unrelated flags.
        var expected = original; expected[8] |= 0x04
        guard try finderInfo(directory.path) == expected else { throw Failure(message: "卷图标覆盖了无关 FinderInfo 字节。") }
        try FileManager.default.removeItem(at: directory.appendingPathComponent(".VolumeIcon.icns"))
        var rejected = false
        do { try verifyVolume(directory, icon: icon) } catch { rejected = true }
        guard rejected else { throw Failure(message: "缺失卷图标未被检测到。") }
        let invalid = directory.appendingPathComponent("invalid.icns")
        try Data("not an icon".utf8).write(to: invalid)
        rejected = false
        do { _ = try iconData(invalid) } catch { rejected = true }
        guard rejected else { throw Failure(message: "无效 ICNS 未被检测到。") }
        print("卷图标写入、重复写入、标记保留、缺失图标及无效图标检查通过。")
    }
    static func run(_ args: [String]) throws {
        if args.count == 2, args[0] == "self-test" { try selfTest(icon: URL(fileURLWithPath: args[1])); return }
        guard args.count == 3 else { throw Failure(message: "用法：dmg-icon install-volume|verify-volume|set-file TARGET ICON.icns；或 self-test ICON.icns") }
        let target = URL(fileURLWithPath: args[1]), icon = URL(fileURLWithPath: args[2])
        switch args[0] {
        case "install-volume": try installVolume(target, icon: icon)
        case "verify-volume": try verifyVolume(target, icon: icon)
        case "set-file": try setFile(target, icon: icon)
        default: throw Failure(message: "未知图标操作。")
        }
    }
}

@main
private struct Main {
    @MainActor static func main() {
        do { try InstallerIcon.run(Array(CommandLine.arguments.dropFirst())) }
        catch { FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8)); exit(1) }
    }
}
