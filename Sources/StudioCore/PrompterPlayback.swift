import Foundation

/// Choices are numbered from one in display order. Zero always means hold.
/// Identity also distinguishes repeated readings of exactly the same text.
public struct PrompterMatchRequest: Equatable, Sendable {
    public let transcript: String
    public let candidates: [String]
    /// A positive vote from the immediately preceding snapshot, when usable.
    public fileprivate(set) var confirmation: Int?
    fileprivate let id = UUID()

    public init(transcript: String, candidates: [String]) {
        self.transcript = transcript
        self.candidates = candidates
    }
}

/// A reading position belongs to a passage, independent of line wrapping and recording.
public struct PrompterPlayback: Sendable {
    private let passages: [Passage]
    private var finished = false
    private var voice = SpeechCursor()
    private var hybrid = HybridCursor()
    private var resumedAt: ContinuousClock.Instant?

    public private(set) var paused = true
    public private(set) var section = 0
    public private(set) var index = 0
    public let speechHints: [String]
    public var sectionCount: Int { passages.count }
    public var kind: String { finished ? "end" : current.kind.rawValue }
    public var words: [String] { finished ? [] : current.words }
    /// Only the display looks ahead. Navigation and markers use the confirmed position.
    public var guideIndex: Int {
        guard voice.pace.duration != nil, current.offsets.indices.contains(voice.expected),
              current.offsets[voice.expected] == index + 1 else { return index }
        return index + 1
    }
    public var scrollDuration: Double? { voice.pace.duration }
    public var nextText: String {
        guard !finished, current.kind != .script, let following else { return "" }
        return following.preview
    }

    private var current: Passage { passages[section] }
    private var following: Passage? { section + 1 < passages.count ? passages[section + 1] : nil }

    public init(text: String) throws {
        passages = try Passage.parse(text)
        speechHints = Passage.hints(in: passages)
    }

    /// Director dialogue is one passage. Only pasted scripts use the marker language.
    public init?(shotLine: String) {
        var passage = Passage(kind: .script)
        passage.append(shotLine)
        guard !passage.words.isEmpty else { return nil }
        passages = [passage]
        speechHints = Passage.hints(in: passages)
    }

    public mutating func play() {
        guard paused, !finished else { return }
        paused = false
        if current.kind == .pause { move(to: section + 1) }
    }

    public mutating func pause() {
        paused = true
        resetHybrid()
        voice.reset(at: voice.expected)
        resumedAt = nil
    }

    public mutating func restart() {
        paused = true
        move(to: 0)
    }

    public mutating func previous() {
        guard finished || section > 0 || index > 0 else { return }
        move(to: finished ? section : max(0, section - 1))
    }

    public mutating func next() { next(at: .now) }

    mutating func next(at time: ContinuousClock.Instant) {
        guard !finished, current.kind != .pause else { return }
        // A key press already on its way when speech resumed refers to the same cue.
        if let resumedAt, time - resumedAt < .milliseconds(450) { return }
        move(to: section + 1)
    }

    /// A large forward nudge first lands on the last word so the end remains readable.
    public mutating func step(_ delta: Int) {
        guard !finished, !words.isEmpty, delta != 0, delta > 0 || index > 0 else { return }
        let last = words.count - 1
        if delta > 0, index == last { next(); return }
        resetHybrid()
        index += max(-index, min(last - index, delta))
        voice.reset(at: current.offsets.firstIndex { $0 >= index } ?? current.keys.count)
        resumedAt = nil
    }

    private mutating func move(to destination: Int) {
        resetHybrid()
        finished = destination >= passages.count
        section = min(destination, passages.count - 1)
        index = 0
        voice = SpeechCursor()
        resumedAt = nil
        if finished || current.kind == .pause { paused = true }
    }

    /// Partial hypotheses replace the active utterance. An empty result seals it.
    public mutating func hear(_ transcript: String) { hear(transcript, at: .now) }

    mutating func hear(_ transcript: String, at time: ContinuousClock.Instant) {
        if !hybrid.unmatched.isEmpty { resetHybrid() }
        track(transcript, at: time, assisting: false)
    }

    /// Track exact words synchronously even when the model is busy. A final
    /// snapshot seals its text but does not count as another vote for it.
    public mutating func hearHybrid(_ transcript: String, isFinal: Bool) -> PrompterMatchRequest? {
        guard !paused, !finished else { return nil }
        track(transcript, at: .now, assisting: true)
        if isFinal {
            _ = voice.update("")
            hybrid.sealed = true
        }
        guard !paused, kind == "script" else { return nil }
        return hybrid.request(in: current, at: index)
    }

    public mutating func resetHybrid() {
        hybrid = HybridCursor()
    }

    /// Consume the prediction once, only while its spoken evidence and
    /// reading position still apply. A model never completes a section.
    @discardableResult
    public mutating func applyHybrid(_ answer: Int, for request: PrompterMatchRequest) -> Bool {
        guard !paused, kind == "script",
              let target = hybrid.confirm(answer, for: request, in: current, at: index) else { return false }
        let utterance = voice.utterance
        voice.reset(at: target)
        voice.utterance = utterance
        index = current.offsets[target]
        resetHybrid()
        return true
    }

    private mutating func track(_ transcript: String, at time: ContinuousClock.Instant, assisting: Bool) {
        guard !paused, !finished else { return }
        let (updates, revised) = voice.update(transcript)
        if assisting { hybrid.prepare(revised: revised, newWords: !updates.isEmpty) }
        var matched = false
        for word in updates {
            voice.append(word)
            if current.kind == .cue {
                guard let following, following.kind == .script else { continue }
                let count = min(3, following.keys.count)
                guard count > 0, voice.recent.suffix(count).elementsEqual(following.keys.prefix(count)) else { continue }
                section += 1
                resumedAt = time
                voice.enterScript(after: count)
                index = following.offsets[count - 1]
            } else {
                guard voice.match(current, context: assisting ? hybrid.unmatched : []) else {
                    if assisting { hybrid.miss(word) }
                    continue
                }
                index = current.offsets[voice.expected - 1]
            }

            if assisting { resetHybrid() }
            matched = true
            if voice.expected == current.keys.count {
                let utterance = voice.utterance
                let resume = resumedAt
                move(to: section + 1)
                matched = false
                if paused { return }
                // Keep the recognition boundary, but no words from before this section.
                voice.utterance = utterance
                resumedAt = resume
                if current.kind == .cue { return }
            }
        }
        if matched { voice.pace.record(index, at: time) }
    }
}

/// Holds only the recent, unmatched part of one utterance. The current
/// sentence can explain what we heard without authorizing a scroll.
private struct HybridCursor: Sendable {
    private(set) var unmatched: [String] = []
    private var added = 0
    private var pending: UUID?
    private var previous: Int?
    var sealed = false

    mutating func prepare(revised: Int, newWords: Bool) {
        if sealed && newWords {
            self = HybridCursor()
        } else if revised > 0 {
            unmatched.removeLast(min(revised, unmatched.count))
            pending = nil
            previous = nil
            added = 0
        }
    }

    mutating func miss(_ word: String) {
        unmatched.append(word)
        if unmatched.count > 32 { unmatched.removeFirst() }
        added += 1
    }

    mutating func request(in passage: Passage, at index: Int) -> PrompterMatchRequest? {
        guard unmatched.count >= 4, added >= 2 else { return nil }
        let line = passage.line(at: index)
        guard line + 1 < passage.lines.count else { return nil }
        let nearby = passage.nearby(line)
        let candidates = nearby.map { passage.text(of: $0) }
        var request = PrompterMatchRequest(transcript: unmatched.joined(separator: " "), candidates: candidates)
        // A skipped lookup breaks the chain of consecutive votes.
        if pending != nil { previous = nil }
        if let previous, nearby.contains(previous) {
            request.confirmation = previous - nearby.lowerBound + 1
        }
        pending = request.id
        added = 0
        return request
    }

    mutating func confirm(_ answer: Int, for request: PrompterMatchRequest,
                          in passage: Passage, at index: Int) -> Int? {
        guard pending == request.id else { return nil }
        pending = nil
        let last = previous
        previous = nil
        let line = passage.line(at: index)
        let nearby = passage.nearby(line)
        guard answer > 0, answer <= nearby.count else { return nil }
        let proposed = nearby.lowerBound + (answer - 1)
        guard proposed > line else { return nil }
        let keys = passage.keys[passage.lines[proposed]]
        guard !Self.conflicts(unmatched, with: keys),
              !nearby.contains(where: { $0 != proposed && passage.keys[passage.lines[$0]].elementsEqual(keys) })
        else { return nil }
        previous = proposed
        guard last == proposed else { return nil }
        if proposed > line + 1 {
            // A distant jump also needs a distinctive phrase from the recent
            // speech. Reject phrases shared by any other choice.
            let recent = unmatched.suffix(12)
            let anchored = recent.indices.dropLast(2).contains { offset in
                let phrase = recent[offset...].prefix(3)
                guard Set(phrase).count == 3, phrase.contains(where: { $0.count >= 4 }) else { return false }
                let matches = nearby.filter { choice in
                    let lineKeys = passage.keys[passage.lines[choice]]
                    return lineKeys.indices.dropLast(2).contains { lineKeys[$0...].starts(with: phrase) }
                }
                return matches == [proposed]
            }
            guard anchored else { return nil }
        }
        return passage.lines[proposed].lowerBound
    }

    // A model may match nearly identical sentences with opposite meanings.
    // Prefer a missed recovery to skipping ahead on an explicit contradiction.
    private static let negative: Set<String> = [
        "no", "not", "never", "without", "cannot", "cant", "wont", "dont", "doesnt",
        "didnt", "isnt", "arent", "wasnt", "werent", "shouldnt", "couldnt", "wouldnt"
    ]

    static func conflicts(_ heard: [String], with script: ArraySlice<String>) -> Bool {
        heard.contains(where: negative.contains) != script.contains(where: negative.contains)
            || (heard.contains("only") && !script.contains("only"))
    }
}

/// Measure the pace of matched words, including recognizers that deliver bursts.
/// No timer moves the guide during silence.
private struct VoicePace: Sendable {
    private var sample: (index: Int, time: ContinuousClock.Instant)?
    private var secondsPerWord = 0.4
    var duration: Double? {
        sample == nil ? nil : min(0.18, max(0.075, secondsPerWord * 0.35))
    }

    mutating func record(_ index: Int, at time: ContinuousClock.Instant) {
        if let sample {
            let elapsed = time - sample.time
            let distance = index - sample.index
            if elapsed > .milliseconds(1500) || distance < 0 || distance > 6 {
                secondsPerWord = 0.4
            } else {
                // Count closely spaced updates together at the next sample.
                guard distance > 0, elapsed >= .milliseconds(100) else { return }
                let parts = elapsed.components
                let seconds = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
                let interval = min(0.8, max(0.15, seconds / Double(distance)))
                secondsPerWord += 0.4 * (interval - secondsPerWord)
            }
        }
        sample = (index, time)
    }
}

private struct Passage: Sendable {
    enum Kind: String, Sendable { case script, cue, pause }
    let kind: Kind
    var words: [String] = []
    var keys: [String] = []
    var offsets: [Int] = []
    var starts: Set<Int> = []
    // Ordered spoken-key ranges. Line breaks and sentence ends are natural
    // locations to resume. Also bound the size of unpunctuated paragraphs.
    var lines: [Range<Int>] = []
    var preview = ""

    func line(at word: Int) -> Int {
        var lower = 0, upper = lines.count
        while lower < upper {
            let mid = lower + (upper - lower) / 2
            if offsets[lines[mid].lowerBound] <= word { lower = mid + 1 }
            else { upper = mid }
        }
        return max(0, lower - 1)
    }

    func nearby(_ line: Int) -> Range<Int> {
        let first = max(0, line - 1)
        return first..<min(first + 5, lines.count)
    }

    func text(of line: Int) -> String {
        let range = lines[line]
        let display = words[offsets[range.lowerBound]...offsets[range.upperBound - 1]]
        return String(display.joined(separator: " ").prefix(240))
    }

    struct InvalidScript: LocalizedError {
        let errorDescription: String?
        init(_ description: String) { errorDescription = description }
    }

    /// Apple's contextual vocabulary accepts up to 100 short phrases. Prefer
    /// names and model numbers over long words. Never include cue notes.
    static func hints(in passages: [Self]) -> [String] {
        var names: [String] = []
        var terms: [String] = []
        var seen = Set<String>()
        for passage in passages where passage.kind == .script {
            for raw in passage.words {
                let word = raw.trimmingCharacters(in: .punctuationCharacters)
                guard (2...40).contains(word.count), word.contains(where: \.isLetter),
                      word.allSatisfy({ $0.isLetter || $0.isNumber || "-'’".contains($0) }) else { continue }
                let name = word.contains { $0.isUppercase || $0.isNumber }
                guard name || (word.count >= 9 && terms.count < 100),
                      seen.insert(word.lowercased()).inserted else { continue }
                if name {
                    names.append(word)
                    if names.count == 100 { return names }
                } else {
                    terms.append(word)
                }
            }
        }
        return names + terms.prefix(100 - names.count)
    }

    static func parse(_ text: String) throws -> [Self] {
        var result: [Self] = []
        var part = Self(kind: .script)
        var marker: Int?
        func flush() throws {
            if !part.words.isEmpty { result.append(part) }
            else if let marker {
                throw InvalidScript("Add text after the marker on line \(marker), or remove that marker.")
            }
        }
        let tags = ["[SCRIPT]", "[CUE]", "[PAUSE]"]
        for (offset, raw) in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
            let line = raw.trimmingCharacters(in: .whitespaces.union(["\u{FEFF}"]))
            guard !line.isEmpty else { continue }
            if line.first == "[" {
                let tag = line.uppercased()
                if tags.contains(tag) {
                    try flush()
                    if tag == "[PAUSE]" { result.append(Self(kind: .pause)) }
                    part = Self(kind: tag == "[CUE]" ? .cue : .script)
                    marker = tag == "[PAUSE]" ? nil : offset + 1
                    continue
                }
                if line.last == "]" || !line.contains("]") || tags.contains(where: tag.hasPrefix) {
                    throw InvalidScript("Check line \(offset + 1). Use [SCRIPT], [CUE] or [PAUSE] on a line by itself.")
                }
            }
            part.append(line)
        }
        try flush()
        guard result.contains(where: { !$0.words.isEmpty }) else {
            throw InvalidScript("Paste a script or a talking point to start the prompter.")
        }
        return result
    }

    mutating func append(_ line: String) {
        if words.isEmpty { preview = String(line.prefix(160)) }
        var start = true
        var beginning = keys.count
        var previousEnd = line.startIndex
        for raw in line.split(whereSeparator: \.isWhitespace) {
            if kind == .script {
                let newline = line[previousEnd..<raw.startIndex].contains(where: \.isNewline)
                previousEnd = raw.endIndex
                if beginning < keys.count && (start || newline || keys.count - beginning >= 40) {
                    lines.append(beginning..<keys.count)
                    beginning = keys.count
                }
                for key in Self.spoken(raw) {
                    if start { starts.insert(keys.count); start = false }
                    offsets.append(words.count)
                    keys.append(key)
                }
                if let last = raw.last(where: { !$0.isPunctuation || ".!?…".contains($0) }),
                   ".!?…".contains(last) { start = true }
            }
            words.append(String(raw))
        }
        if beginning < keys.count { lines.append(beginning..<keys.count) }
    }

    /// Keep original typography for display, separate from punctuation-free speech.
    static func spoken(_ raw: Substring) -> [String] {
        raw.split { "-–—/".contains($0) }.compactMap { token in
            let key = token.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en"))
                .filter { $0.isLetter || $0.isNumber }
            return key.isEmpty ? nil : key
        }
    }
}

private struct SpeechCursor: Sendable {
    var pace = VoicePace()
    var expected = 0
    var recent: [String] = []
    var utterance: [String] = []
    // Corrections to previously heard words may help the reader catch up, but
    // only an opening phrase spoken again should take it backwards.
    private var fresh = 0

    mutating func reset(at offset: Int) {
        self = SpeechCursor(expected: offset)
    }

    mutating func enterScript(after count: Int) {
        expected = count
        recent = Array(recent.suffix(count))
        fresh = 0
    }

    mutating func append(_ word: String) {
        recent.append(word)
        if recent.count > 12 { recent.removeFirst() }
        fresh = min(fresh + 1, recent.count)
    }

    mutating func update(_ transcript: String) -> (ArraySlice<String>, revised: Int) {
        let incoming = transcript.split(whereSeparator: \.isWhitespace).suffix(64).flatMap(Passage.spoken)
        defer { utterance = incoming }
        guard !incoming.isEmpty else {
            fresh = max(0, fresh)
            return ([], 0)
        }
        var shared = zip(utterance, incoming).prefix(while: ==).count
        var revised = utterance.count - shared
        // Dictation may both slide the 64-word window and revise its last
        // few words. Don't replay the stable part as a new spoken passage.
        if utterance.count >= 64, incoming.count >= 64, shared < 32 {
            let maxLength = min(utterance.count, incoming.count)
            for count in stride(from: maxLength, through: max(2, shared + 1), by: -1) {
                if count <= shared { break }
                let overlap = zip(utterance.suffix(count), incoming).prefix(while: ==).count
                if overlap == count { return (incoming.dropFirst(count), 0) }
                if overlap >= 8 && overlap > shared {
                    shared = overlap
                    revised = count - overlap
                }
            }
        }
        if revised > 0 {
            recent.removeLast(min(recent.count, revised))
            // The replacement words first fill the retracted part of the hypothesis.
            fresh = min(0, fresh) - revised
        }
        return (incoming.dropFirst(shared), revised)
    }

    mutating func match(_ passage: Passage, context: [String]) -> Bool {
        let keys = passage.keys
        guard expected < keys.count, let word = recent.last else { return false }
        let matchesNext = word == keys[expected]
        // A clear retake outweighs one matching word, but a phrase that also
        // fits the current line should keep advancing through repeated text.
        if fresh >= 3, !matchesNext || !keys[...expected].suffix(3).elementsEqual(recent.suffix(3)) {
            let nearby = (max(0, expected - 80)..<min(keys.count, expected + 12)).filter(passage.starts.contains)
            for count in (3...fresh).reversed() {
                let phrase = recent.suffix(count)
                let candidates = nearby.filter { keys[$0...].starts(with: phrase) }
                guard let first = candidates.first else { continue }
                if candidates.dropFirst().first != nil { return false }
                if first + count < expected {
                    expected = first + count
                    return true
                }
                break
            }
        }
        if matchesNext {
            expected += 1
            return true
        }
        // Require two consecutive words to recover after a missed or altered word.
        guard recent.count >= 2, recent.dropLast().last != word else { return false }
        let limit = min(keys.count, expected + 12)
        let pair = recent.suffix(2)
        let anchors = (expected..<limit).filter { keys[$0...].starts(with: pair) }
        guard anchors.count == 1, let anchor = anchors.first else { return false }
        if !context.isEmpty {
            let line = passage.line(at: passage.offsets[anchor])
            if HybridCursor.conflicts(context, with: keys[passage.lines[line]]) { return false }
            // A shared pair such as “the hotel” can occur on a tangent.
            // After a gap, require a longer phrase to skip into another
            // sentence. Literal reading and recovery within a sentence
            // keep their usual timing.
            if anchor > expected, anchor + 1 >= passage.lines[passage.line(at: passage.offsets[expected])].upperBound {
                guard recent.count >= 3, keys[(anchor - 1)...].starts(with: recent.suffix(3)) else { return false }
            }
        }
        // A later phrase can share the first two words of a retake. Wait for
        // the distinguishing word before jumping forward to that phrase.
        for start in max(0, expected - 80)..<expected where passage.starts.contains(start) {
            if keys[start...].starts(with: pair) { return false }
        }
        expected = anchor + 2
        return true
    }
}
