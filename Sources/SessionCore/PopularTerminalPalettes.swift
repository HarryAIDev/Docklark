import Foundation

// sRGB palette data; upstream files and licenses are recorded in Resources/ThemeSources.json and ThemeLicenses.txt.
extension TerminalPalette {
    public static let popular: [Self] = [
        Self(
            id: "builtin.nord", name: "Nord", foreground: 0xD8DEE9, background: 0x2E3440,
            ansi: [
                0x3B4252, 0xBF616A, 0xA3BE8C, 0xEBCB8B, 0x81A1C1, 0xB48EAD, 0x88C0D0, 0xE5E9F0, 0x4C566A, 0xBF616A,
                0xA3BE8C, 0xEBCB8B, 0x81A1C1, 0xB48EAD, 0x8FBCBB, 0xECEFF4,
            ], cursor: 0xD8DEE9, cursorText: 0x3B4252, selectionForeground: 0xD8DEE9, selectionBackground: 0x4C566A),
        Self(
            id: "builtin.dracula", name: "Dracula", foreground: 0xEBEBEB, background: 0x282A36,
            ansi: [
                0x000000, 0xFF6E67, 0x5AF78E, 0xF4F99D, 0xCAA9FA, 0xFF92D0, 0x9AEDFE, 0xC7C7C7, 0x686868, 0xFF6E67,
                0x5AF78E, 0xF4F99D, 0xCAA9FA, 0xFF92D0, 0x9AEDFE, 0xFFFFFF,
            ], cursor: 0xC7C7C7, cursorText: 0xFFFFFF, selectionForeground: 0xFFFFFF, selectionBackground: 0x565A6D),
        Self(
            id: "builtin.solarized-dark", name: "Solarized Dark", foreground: 0x839496, background: 0x002833,
            ansi: [
                0x003541, 0xDC322F, 0x859901, 0xB58901, 0x268BD2, 0xD33682, 0x2AA198, 0xEEE8D5, 0x002833, 0xCB4B16,
                0x586E75, 0x657B83, 0x839496, 0x6C6EC6, 0x93A1A1, 0xFDF6E3,
            ], cursor: 0x839496, cursorText: 0x003541, selectionForeground: 0x93A1A1, selectionBackground: 0x003541),
        Self(
            id: "builtin.solarized-light", name: "Solarized Light", foreground: 0x657B83, background: 0xFDF6E3,
            ansi: [
                0x003541, 0xDC322F, 0x859901, 0xB58901, 0x268BD2, 0xD33682, 0x2AA198, 0xEEE8D5, 0x002833, 0xCB4B16,
                0x586E75, 0x657B83, 0x839496, 0x6C6EC6, 0x93A1A1, 0xFDF6E3,
            ], cursor: 0x657B83, cursorText: 0xEEE8D5, selectionForeground: 0x586E75, selectionBackground: 0xEEE8D5),
        Self(
            id: "builtin.tokyo-night", name: "Tokyo Night Night", foreground: 0xC0CAF5, background: 0x1A1B26,
            ansi: [
                0x15161E, 0xF7768E, 0x9ECE6A, 0xE0AF68, 0x7AA2F7, 0xBB9AF7, 0x7DCFFF, 0xA9B1D6, 0x414868, 0xF7768E,
                0x9ECE6A, 0xE0AF68, 0x7AA2F7, 0xBB9AF7, 0x7DCFFF, 0xC0CAF5,
            ], cursor: 0xC0CAF5, cursorText: 0x1A1B26, selectionForeground: 0xC0CAF5, selectionBackground: 0x283457),
        Self(
            id: "builtin.tokyo-day", name: "Tokyo Night Day", foreground: 0x3760BF, background: 0xE1E2E7,
            ansi: [
                0xB4B5B9, 0xF52A65, 0x587539, 0x8C6C3E, 0x2E7DE9, 0x9854F1, 0x007197, 0x6172B0, 0xA1A6C5, 0xF52A65,
                0x587539, 0x8C6C3E, 0x2E7DE9, 0x9854F1, 0x007197, 0x3760BF,
            ], cursor: 0x3760BF, cursorText: 0xE1E2E7, selectionForeground: 0x3760BF, selectionBackground: 0xB7C1E3),
    ]
}
