import Foundation
import XCTest
@testable import SessionCore

final class TerminalPaletteTests: XCTestCase {
    func testBuiltInsMatchBundledTablesAndHaveValidDistinctIDs() throws {
        XCTAssertEqual(TerminalPalette.builtIns.count, 13)
        XCTAssertEqual(Set(TerminalPalette.builtIns.map(\.id)).count, 13)
        try TerminalPalette.builtIns.forEach { try $0.validate() }
        XCTAssertEqual(TerminalPalette.builtIns[0].ansi[1], 0xC23621)
        XCTAssertEqual(TerminalPalette.builtIns[2].ansi[9], 0xFF5555)
        XCTAssertEqual(TerminalPalette.builtIns[4].ansi[2], 0x4E9A06)
        XCTAssertTrue(TerminalPalette.builtIns[6].standard256Colors)
    }
    func testSchemaOneWithoutAppearanceFieldsLoadsAndRoundTrips() throws {
        var catalog = Catalog()
        catalog.connections = [ConnectionProfile(name: "旧连接", host: "example.invalid", username: "u", terminalColorScheme: .light)]
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(catalog)) as? [String: Any])
        object.removeValue(forKey: "terminalPalettes")
        let restored = try JSONDecoder().decode(Catalog.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertTrue(restored.terminalPalettes.isEmpty)
        XCTAssertNil(restored.connections[0].terminalPaletteID)
        XCTAssertNil(restored.connections[0].tabColorRGB)
        XCTAssertEqual(restored.connections[0].terminalColorScheme, .light)
        try restored.validate()
        XCTAssertEqual(try JSONDecoder().decode(Catalog.self, from: JSONEncoder().encode(restored)), restored)
    }
    func testCustomPaletteAndConnectionColorsRoundTripWithoutChangingCredentials() throws {
        var catalog = Catalog(), profile = ConnectionProfile(name: "连接", host: "example.invalid", username: "u", authentication: .password)
        let credential = profile.credentialAccount
        var palette = TerminalPalette.builtIns[4].copied(name: "我的柔和配色")
        palette.ansi[1] = 0x123456; palette.cursor = 0xFEDCBA
        profile.terminalPaletteID = palette.id; profile.tabColorRGB = 0x64B5F6
        catalog.terminalPalettes = [palette]; catalog.connections = [profile]
        try catalog.validate()
        let restored = try JSONDecoder().decode(Catalog.self, from: JSONEncoder().encode(catalog))
        XCTAssertEqual(restored, catalog); XCTAssertEqual(restored.connections[0].credentialAccount, credential)
    }
    func testResolutionUsesIDThenLegacyThenGlobalAndSafeDefault() {
        let custom = TerminalPalette.builtIns[4].copied(name: "自定义")
        XCTAssertEqual(TerminalPalette.resolve(id: custom.id, legacy: .light, custom: [custom]), custom)
        XCTAssertEqual(TerminalPalette.resolve(id: "missing", legacy: .light).id, TerminalPalette.lightID)
        XCTAssertEqual(TerminalPalette.resolve(id: "missing", globalID: custom.id, custom: [custom]), custom)
        XCTAssertEqual(TerminalPalette.resolve(id: nil, globalID: "missing").id, TerminalPalette.darkID)
        XCTAssertEqual(TerminalPalette.resolve(id: TerminalPalette.systemID, darkInterface: false).id, TerminalPalette.lightID)
        XCTAssertEqual(TerminalPalette.resolve(id: TerminalPalette.systemID, darkInterface: true).id, TerminalPalette.darkID)
    }
    func testInvalidColorsAndCustomIDsDoNotValidate() throws {
        var palette = TerminalPalette.builtIns[0].copied(name: "自定义")
        palette.ansi.removeLast(); XCTAssertThrowsError(try palette.validate())
        palette.ansi.append(0x1000000); XCTAssertThrowsError(try palette.validate())
        palette.ansi[15] = 0; palette.name = "\n"; XCTAssertThrowsError(try palette.validate())
        var catalog = Catalog(); catalog.terminalPalettes = [TerminalPalette.builtIns[0]]
        XCTAssertThrowsError(try catalog.validate())
        let valid = TerminalPalette.builtIns[0].copied(name: "自定义")
        catalog.terminalPalettes = [valid, valid]; XCTAssertThrowsError(try catalog.validate())
        var profile = ConnectionProfile(name: "连接", host: "example.invalid", username: "u", tabColorRGB: 0x1000000)
        XCTAssertThrowsError(try profile.validate())
        profile.tabColorRGB = nil; profile.terminalPaletteID = "missing-but-valid"
        XCTAssertNoThrow(try profile.validate())
    }
    func testHexParsingAndReadableTextContrast() {
        XCTAssertEqual(RGBColor.parse(" #a1B2c3 "), 0xA1B2C3)
        XCTAssertEqual(RGBColor.parse("000000"), 0)
        for invalid in ["#123", "#12345678", "#GG0000", "-12345", "１２３４５６"] { XCTAssertNil(RGBColor.parse(invalid)) }
        XCTAssertEqual(RGBColor.hex(0x123), "#000123")
        XCTAssertEqual(RGBColor.contrastingForeground(0xD9D9D9), 0)
        XCTAssertEqual(RGBColor.contrastingForeground(0x101010), 0xFFFFFF)
    }
}
