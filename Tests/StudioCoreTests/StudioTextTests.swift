import Foundation
import Testing
import StudioCore

struct StudioTextTests {
    @Test(arguments: [" ", "\t", "\n", "\r\n", "\u{00A0}", "\u{2003}", "\u{2028}", "\u{3000}"])
    func shotTimingUsesTheReadersWhitespaceBoundaries(_ separator: String) throws {
        let expected = ["one", "two", "three", "four", "five", "six", "seven", "eight", "nine"]
        let line = expected.joined(separator: separator)
        let reader = try #require(PrompterPlayback(shotLine: line))
        #expect(StudioText.words(in: line).map(String.init) == expected)
        #expect(reader.words == expected)
        #expect(StudioText.shotDuration(line: line, seconds: 1) == Double(reader.words.count) / 2.3)
        #expect(StudioText.shotDuration(line: line, seconds: 20) == 20)
    }

    @Test func mixedWhitespaceAndSilentLinesStayConsistentWithTheReader() throws {
        let line = "\r\n  Open-air\t café\u{00A0}again\u{2028}  now! \n"
        let reader = try #require(PrompterPlayback(shotLine: line))
        #expect(reader.words == ["Open-air", "café", "again", "now!"])
        #expect(reader.words == StudioText.words(in: line).map(String.init))
        #expect(StudioText.shotDuration(line: line, seconds: 1) == 3)
        let silent = " \t\n\u{00A0}\u{3000}"
        #expect(StudioText.words(in: silent).isEmpty)
        #expect(PrompterPlayback(shotLine: silent)?.words == nil)
        #expect(StudioText.shotDuration(line: silent, seconds: 1) == 3)
    }
}
