import Foundation
import Testing
@testable import TBDApp

/// Pins what reaches disk and UserDefaults, so the colour and cursor types behind them can change
/// without changing a user's files or preferences.
@Suite("Terminal theme wire format")
struct TerminalThemeWireFormatTests {
    private static let ansi = [
        "#000000", "#111111", "#222222", "#333333", "#444444", "#555555", "#666666", "#777777",
        "#888888", "#999999", "#aaaaaa", "#bbbbbb", "#cccccc", "#dddddd", "#eeeeee", "#ffffff",
    ]

    @Test("a theme encodes to the exact bytes ThemeStore writes")
    func encodesToLiteralJSON() throws {
        let theme = UserTerminalTheme(
            schemaVersion: 1, id: "acme-night", displayName: "Acme Night",
            ansi: Self.ansi, foreground: "#c0caf5", background: "#1a1b26",
            cursor: "#c0caf5", selection: "#33467c")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let text = try #require(String(bytes: encoder.encode(theme), encoding: .utf8))
        let expected = """
{
  "ansi" : [
    "#000000",
    "#111111",
    "#222222",
    "#333333",
    "#444444",
    "#555555",
    "#666666",
    "#777777",
    "#888888",
    "#999999",
    "#aaaaaa",
    "#bbbbbb",
    "#cccccc",
    "#dddddd",
    "#eeeeee",
    "#ffffff"
  ],
  "background" : "#1a1b26",
  "cursor" : "#c0caf5",
  "displayName" : "Acme Night",
  "foreground" : "#c0caf5",
  "id" : "acme-night",
  "schemaVersion" : 1,
  "selection" : "#33467c"
}
"""
        #expect(text == expected)
    }

    @Test("any-case hex reads, and writes back lowercase")
    func hexCaseRoundTrip() throws {
        let color = try #require(UserTerminalTheme.color(fromHex: "#AbCdEf"))
        #expect(color == TerminalRGB(red: 0xab * 257, green: 0xcd * 257, blue: 0xef * 257))
        #expect(UserTerminalTheme.hex(from: color) == "#abcdef")
    }

    @Test("every cursor style keeps its stored string and reads back")
    func cursorStyleRawStrings() {
        let expected: [TerminalCursorStyle: String] = [
            .blinkBlock: "blink-block", .steadyBlock: "steady-block",
            .blinkUnderline: "blink-underline", .steadyUnderline: "steady-underline",
            .blinkBar: "blink-bar", .steadyBar: "steady-bar",
        ]
        #expect(Set(TerminalCursorStyle.allCases) == Set(expected.keys))
        for style in TerminalCursorStyle.allCases {
            #expect(style.rawString == expected[style])
            #expect(TerminalCursorStyle.from(rawString: style.rawString) == style)
        }
        #expect(TerminalCursorStyle.from(rawString: "nonsense") == nil)
    }
}
