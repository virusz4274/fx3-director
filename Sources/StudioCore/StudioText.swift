/// Shared tokenization and timing for dialogue shown in the reader.
public enum StudioText {
    /// The reader displays whitespace-delimited words. This includes newlines,
    /// tabs, and Unicode whitespace such as nonbreaking spaces.
    public static func words(in text: String) -> [Substring] {
        text.split(whereSeparator: \.isWhitespace)
    }

    /// Allow a relaxed speaking rate, even if the requested duration is shorter.
    public static func shotDuration(line: String, seconds: Int) -> Double {
        max(Double(seconds), Double(words(in: line).count) / 2.3, 3)
    }
}
