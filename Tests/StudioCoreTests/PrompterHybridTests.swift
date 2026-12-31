import Foundation
import Testing
@testable import StudioCore

struct PrompterHybridTests {
    private let script = "Opening remarks. Bring the key light closer for softer shadows. Wrap up here."
    private let first = "Moving your main lamp"
    private let second = "Moving your main lamp nearer reduces harshness"

    private func reader(_ text: String? = nil) throws -> PrompterPlayback {
        var playback = try PrompterPlayback(text: text ?? script)
        playback.play()
        return playback
    }

    private func request(_ p: inout PrompterPlayback, _ words: String, isFinal: Bool = false) throws -> PrompterMatchRequest {
        let result = p.hearHybrid(words, isFinal: isFinal)
        return try #require(result)
    }

    @Test func rejoinAfterTwoFreshPredictions() throws {
        var p = try reader()
        #expect(p.hearHybrid("Moving your main", isFinal: false) == nil)
        let q = try request(&p, first)
        #expect(q.candidates == ["Opening remarks.", "Bring the key light closer for softer shadows.", "Wrap up here."])
        #expect(p.applyHybrid(2, for: q) == false)
        #expect(p.applyHybrid(2, for: q) == false)
        #expect(p.hearHybrid(first + " nearer", isFinal: false) == nil)
        let next = try request(&p, second)
        #expect(p.applyHybrid(2, for: next) == true)
        #expect(p.index == 2 && p.guideIndex == 2 && p.scrollDuration == nil)
        #expect(p.applyHybrid(2, for: next) == false)
        #expect(p.hearHybrid(second, isFinal: false) == nil)
        #expect(p.hearHybrid(second + " bring the key light", isFinal: true) == nil)
        #expect(p.index == 5 && p.guideIndex == 6)
    }

    @Test(arguments: [0, 1, -1, Int.max, 3])
    func holdOrDisagreementBreaksConfirmation(_ choice: Int) throws {
        var p = try reader()
        let a = try request(&p, first)
        #expect(p.applyHybrid(2, for: a) == false)
        let b = try request(&p, second)
        #expect(p.applyHybrid(choice, for: b) == false)
        let c = try request(&p, second + " quite noticeably", isFinal: true)
        #expect(p.applyHybrid(2, for: c) == false)
        #expect(p.index == 0)
    }

    @Test func finalIsNotExtraEvidenceAndLaterSpeechInvalidatesReply() throws {
        var p = try reader()
        let q = try request(&p, first)
        #expect(p.applyHybrid(2, for: q) == false)
        #expect(p.hearHybrid(first, isFinal: true) == nil)
        let next = try request(&p, second)
        #expect(p.applyHybrid(2, for: next) == false)
        let final = try request(&p, second + " quite noticeably", isFinal: true)
        #expect(p.hearHybrid("Hello", isFinal: false) == nil)
        #expect(p.applyHybrid(2, for: final) == false)
        #expect(p.index == 0)
    }

    @Test func revisedOrSupersededSpeechCannotCountTwice() throws {
        var p = try reader()
        let a = try request(&p, first)
        let b = try request(&p, second)
        #expect(p.applyHybrid(2, for: a) == false)
        #expect(p.applyHybrid(2, for: b) == false)
        let corrected = try request(&p, "Moving your main lamp around is fun")
        #expect(p.applyHybrid(2, for: corrected) == false)
        let pending = try request(&p, "Moving your main lamp around is fun sometimes really")
        #expect(p.hearHybrid("Moving your main", isFinal: false) == nil)
        #expect(p.applyHybrid(2, for: pending) == false)
        #expect(p.index == 0)
    }

    @Test func slowInferenceCannotCombineVotesAcrossASkippedUpdate() throws {
        var p = try reader()
        let a = try request(&p, first)
        #expect(p.applyHybrid(2, for: a) == false)
        let delayed = try request(&p, second)
        let current = try request(&p, second + " quite noticeably")
        #expect(p.applyHybrid(0, for: delayed) == false)
        #expect(p.applyHybrid(2, for: current) == false)
        let confirmation = try request(&p, second + " quite noticeably on faces")
        #expect(p.applyHybrid(2, for: confirmation) == true)
    }

    @Test(arguments: ["pause", "step", "restart", "exact", "provider", "section"])
    func pendingAnswerDoesNotOutliveNavigation(_ action: String) throws {
        var p = try reader(script + "\n[CUE]\nPrivate note\n[SCRIPT]\n" + script)
        let a = try request(&p, first)
        #expect(p.applyHybrid(2, for: a) == false)
        let b = try request(&p, second)
        switch action {
        case "pause": p.pause(); p.play()
        case "step": p.step(1); p.step(-1)
        case "restart": p.restart(); p.play()
        case "exact":
            #expect(p.hearHybrid(second + " opening", isFinal: false) == nil)
            #expect(p.index == 0 && p.guideIndex == 1)
        case "provider": p.resetHybrid()
        default: p.next(); p.next()
        }
        #expect(p.applyHybrid(2, for: b) == false)
        #expect(p.index == 0)
    }

    @Test func cuesAndPausesUseExistingRules() throws {
        var p = try reader("First line. Second line.\n[CUE]\nSecret\n[SCRIPT]\nCome back soon now.\n[PAUSE]\nMore words.")
        let q = try request(&p, first, isFinal: true)
        #expect(q.candidates == ["First line.", "Second line."])
        #expect(p.hearHybrid("First line second line", isFinal: true) == nil)
        #expect(p.kind == "cue" && !p.paused)
        #expect(p.hearHybrid(second, isFinal: true) == nil)
        #expect(p.kind == "cue")
        #expect(p.hearHybrid("Come back soon now", isFinal: true) == nil)
        #expect(p.kind == "pause" && p.paused)
        #expect(p.hearHybrid("More words", isFinal: true) == nil)
        #expect(p.kind == "pause")
    }

    @Test func adjacentIdeasAndLongShotsPreserveWording() throws {
        var p = try #require(PrompterPlayback(shotLine: "One thought\n[CUE] real dialogue. Open-air café!\nNext. Last. Extra."))
        p.play()
        let q = try request(&p, first, isFinal: true)
        #expect(q.candidates == ["One thought", "[CUE] real dialogue.", "Open-air café!", "Next.", "Last."])
        #expect(p.hearHybrid("One thought cue real dialogue open air", isFinal: true) == nil)
        let q2 = try request(&p, second, isFinal: true)
        #expect(q2.candidates == ["[CUE] real dialogue.", "Open-air café!", "Next.", "Last.", "Extra."])
        #expect(p.words[p.index] == "Open-air")
    }

    @Test func rollingTranscriptsAddOnlyNewSpeech() throws {
        var p = try reader()
        let words = (0..<66).map { "unknown\($0)" }
        let a = try request(&p, words.prefix(64).joined(separator: " "))
        #expect(a.transcript.split(separator: " ").count == 32)
        #expect(p.applyHybrid(2, for: a) == false)
        #expect(p.hearHybrid(words[1...64].joined(separator: " "), isFinal: false) == nil)
        let b = try request(&p, words[2...65].joined(separator: " "), isFinal: true)
        #expect(b.transcript.hasSuffix("unknown64 unknown65"))
        #expect(p.applyHybrid(2, for: b) == true)
    }

    @Test func largeMovesRequireUniqueRecentPhrase() throws {
        let intro = "This long introduction keeps the destination beyond the ordinary two word matching distance of the cursor."
        for (text, expected) in [("great day outside", false), ("walnut folding tables", true)] {
            var p = try reader(intro + " A different point. See our walnut folding tables on display.")
            let a = try request(&p, first)
            #expect(p.applyHybrid(3, for: a) == false)
            let b = try request(&p, first + " " + text, isFinal: true)
            #expect(p.applyHybrid(3, for: b) == expected)
            #expect(p.words[p.index] == (expected ? "See" : "This"))
        }
    }

    @Test func sharedPairOnAnAsideDoesNotSkipToAnotherSentence() throws {
        let text = "Opening remarks. Leave the hotel early to catch the bus."
        var p = try reader(text)
        let aside = try request(&p, "There is a bakery near the hotel", isFinal: true)
        #expect(p.applyHybrid(0, for: aside) == false)
        #expect(p.index == 0)
        #expect(p.hearHybrid("leave the", isFinal: false) == nil)
        #expect(p.index == 0)
        #expect(p.hearHybrid("leave the hotel", isFinal: false) == nil)
        #expect(p.index == 4)
        #expect(p.hearHybrid("leave the hotel now catch the bus", isFinal: true) == nil)
        #expect(p.kind == "end")

        var ordinary = try reader(text)
        ordinary.hear("leave the")
        #expect(ordinary.index == 3)
    }

    @Test func longUnpunctuatedTextUsesBoundedChoices() throws {
        var p = try reader((0..<210).map { "word\($0)" }.joined(separator: " "))
        let q = try request(&p, first)
        #expect(q.candidates.count == 5)
        #expect(q.candidates[0].hasPrefix("word0 "))
        #expect(q.candidates[1].hasPrefix("word40 "))
        #expect(q.candidates.allSatisfy { $0.count <= 240 })
    }

    @Test func contradictionsAndAmbiguousChoicesHold() throws {
        let examples = [
            ("The forwards pressed high to force the goalkeeper into a rushed pass.",
             "The four did not press high", "to force the goalkeeper into a rush pass"),
            ("Keep your ticket because it covers the return journey.",
             "That ticket only works one way", "so you will need another one to come back"),
            ("Repeated idea. Repeated idea.", first, "nearer reduces harshness")
        ]
        for (line, fragment, more) in examples {
            var p = try reader("Opening remarks. " + line)
            let q = try request(&p, fragment)
            #expect(p.applyHybrid(2, for: q) == false)
            let q2 = try request(&p, fragment + " " + more, isFinal: true)
            #expect(p.applyHybrid(2, for: q2) == false)
            #expect(!p.paused && p.index == 0)
        }
    }
}
