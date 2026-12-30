import Foundation
import Testing
@testable import StudioCore

struct PrompterTests {
    @Test func voiceGuideLeadsOnlyWithinTheCurrentScript() throws {
        var r = try PrompterPlayback(text: "First second third\n[CUE]\nNotes\n[SCRIPT]\nRead these words now\n[PAUSE]\nEnd here")
        r.play()
        r.hear("unrelated")
        #expect(r.index == 0 && r.guideIndex == 0 && r.scrollDuration == nil)
        r.hear("first")
        #expect(r.index == 0 && r.guideIndex == 1)
        r.hear("first second")
        #expect(r.index == 1 && r.guideIndex == 2 && r.kind == "script")
        r.hear("first second third")
        #expect(r.kind == "cue" && r.guideIndex == 0 && r.scrollDuration == nil)
        r.hear("")
        r.hear("read these")
        #expect(r.kind == "cue" && r.guideIndex == 0)
        r.hear("read these words")
        #expect(r.kind == "script" && r.index == 2 && r.guideIndex == 3 && !r.paused)
        r.hear("read these words now")
        #expect(r.kind == "pause" && r.paused && r.guideIndex == 0 && r.scrollDuration == nil)
        r.play()
        #expect(r.guideIndex == 0 && r.scrollDuration == nil)
        r.hear("end here")
        #expect(r.kind == "end" && r.guideIndex == 0 && r.scrollDuration == nil)
    }

    @Test func guideRespectsCompoundWordsSeeksAndRetakes() throws {
        var r = try PrompterPlayback(text: "Open-air tables outside. Start another line and repeat.")
        r.play()
        r.hear("open")
        #expect(r.index == 0 && r.guideIndex == 0)
        r.hear("open air")
        #expect(r.index == 0 && r.guideIndex == 1)
        r.hear("open air tables outside start another line")
        #expect(r.index == 5 && r.guideIndex == 6)
        r.hear("")
        r.hear("open air tables")
        #expect(r.index == 1 && r.guideIndex == 2)
        r.step(1)
        #expect(r.index == 2 && r.guideIndex == 2 && r.scrollDuration == nil)
        r.hear("outside")
        #expect(r.guideIndex == 3)
        r.pause()
        #expect(r.index == 2 && r.guideIndex == 2 && r.scrollDuration == nil)
        r.restart()
        #expect(r.guideIndex == 0 && r.scrollDuration == nil)
    }

    @Test func paceFollowsMatchedSpeechAndSilenceHoldsTheGuide() throws {
        let now = ContinuousClock.now
        var r = try PrompterPlayback(text: "one two three four five six seven eight nine ten")
        r.play()
        r.hear("one", at: now)
        let initial = try #require(r.scrollDuration)
        r.hear("one two three", at: now + .milliseconds(400))
        let fast = try #require(r.scrollDuration)
        #expect(fast < initial && fast >= 0.075)
        r.hear("one two three four", at: now + .milliseconds(1100))
        let slow = try #require(r.scrollDuration)
        #expect(slow > fast && slow <= 0.18)
        r.hear("", at: now + .seconds(2))
        r.hear("unrelated", at: now + .seconds(3))
        #expect(r.index == 3 && r.guideIndex == 4 && r.scrollDuration == slow)
        r.hear("five", at: now + .seconds(4))
        #expect(r.guideIndex == 5 && r.scrollDuration == initial)
    }

    @Test func vocabularyPrioritizesNamesAndOmitsCueNotesAndMarkers() throws {
        let terms = (0..<120).map { "terminology" + String(repeating: "a", count: $0 / 10) + String(repeating: "b", count: $0 % 10) }
        let text = terms.joined(separator: " ") + "\n[CUE]\nPrivateNote\n[SCRIPT]\nTry Fujifilm, FUJIFILM and X-S20.\n[PAUSE]\nUse Blackmagic."
        let hints = try PrompterPlayback(text: text).speechHints
        #expect(hints.count == 100 && Set(hints.map { $0.lowercased() }).count == 100)
        #expect(hints.contains("Fujifilm") && hints.contains("X-S20") && hints.contains("Blackmagic"))
        #expect(!hints.contains("PrivateNote") && !hints.contains("CUE") && !hints.contains("PAUSE"))
        #expect(try PrompterPlayback(text: "[CUE]\nPrivateNote").speechHints.isEmpty)
    }

    @Test func plainTextAndMarkers() throws {
        let text = "\u{FEFF} One [CUE] word.\r\n  [CUE]\r\nCheck framing\n [SCRIPT] \nRead the next line.\nMore words."
        var reader = try PrompterPlayback(text: text)
        #expect(reader.sectionCount == 3 && reader.section == 0 && reader.index == 0)
        #expect(reader.words == ["One", "[CUE]", "word."] && reader.paused)
        reader.next()
        #expect(reader.kind == "cue" && reader.words == ["Check", "framing"])
        #expect(reader.nextText == "Read the next line.")
        reader.next()
        #expect(reader.kind == "script" && reader.nextText.isEmpty && reader.words.last == "words.")
    }

    @Test(arguments: ["", " \n ", "[PAUSE]", "[CUE]", "[SCRIPT]\n[CUE]\na", "a\n[CUE]\n[PAUSE]\nb",
                      "[PAUSE 3s]\nb", "[SCRPIT]\na", "[CUE] inline", "[CUE\nb"])
    func invalidInput(_ text: String) {
        #expect(throws: (any Error).self) { try PrompterPlayback(text: text) }
    }

    @Test func helpfulLineNumber() {
        do {
            _ = try PrompterPlayback(text: "First line\n\n[CUEE]\nDemo")
            Issue.record("A misspelled marker was accepted")
        } catch {
            #expect(error.localizedDescription.contains("line 3"))
        }
    }

    @Test func manualNavigationWorksOnScriptsAndCards() throws {
        var r = try PrompterPlayback(text: "one two three\n[CUE]\nfirst second third\n[CUE]\nlast")
        r.step(1)
        #expect(r.index == 1 && r.paused)
        r.step(.min)
        #expect(r.index == 0)
        r.step(.max)
        #expect(r.section == 0 && r.index == 2)
        r.step(2)
        #expect(r.section == 1 && r.index == 0 && r.kind == "cue")
        r.step(4)
        #expect(r.index == 2)
        r.step(-1)
        #expect(r.index == 1)
        r.next()
        r.step(1)
        r.next()
        r.play()
        #expect(r.kind == "end" && r.words.isEmpty && r.paused && r.index == 0)
        r.previous()
        #expect(r.words == ["last"])
        r.previous()
        #expect(r.section == 1 && r.index == 0)
        r.play()
        r.restart()
        #expect(r.section == 0 && r.index == 0 && r.paused)
    }

    @Test func pausesRequireResumeAndDiscardSpeech() throws {
        var r = try PrompterPlayback(text: "One two three.\n[PAUSE]\nFour five six.")
        r.hear("one two three")
        #expect(r.paused && r.index == 0)
        r.play()
        r.hear("one two")
        r.pause()
        r.hear("three")
        #expect(r.kind == "script" && r.index == 1)
        r.play()
        r.hear("three four five six")
        #expect(r.kind == "pause" && r.paused && r.nextText == "Four five six.")
        r.next()
        r.step(1)
        r.hear("four five six")
        #expect(r.kind == "pause" && r.paused)
        r.play()
        #expect(r.kind == "script" && r.index == 0 && !r.paused)
        r.hear("four five")
        r.hear("")
        #expect(r.index == 1)
        r.hear("six")
        #expect(r.kind == "end" && r.paused)
    }

    @Test(arguments: [false, true])
    func navigatingBackAtTheStartKeepsTheFirstSpokenWord(bySection: Bool) throws {
        var r = try PrompterPlayback(text: "One two three.")
        r.play()
        r.hear("one")
        r.hear("")
        if bySection { r.previous() } else { r.step(-1) }
        r.hear("two")
        #expect(r.index == 1)
    }

    @Test func pausingACueDiscardsAnIncompleteResumePhrase() throws {
        var r = try PrompterPlayback(text: "[CUE]\nDemonstration\n[SCRIPT]\nBack to the topic.")
        r.play()
        r.hear("back to")
        r.pause()
        r.play()
        r.hear("the topic")
        #expect(r.kind == "cue")
        r.hear("")
        r.hear("back to the")
        #expect(r.kind == "script" && r.index == 2)
    }

    @Test func cueCannotSkipACardOrPause() throws {
        var r = try PrompterPlayback(text: "[CUE]\nFirst\n[CUE]\nSecond\n[PAUSE]\nHere we go.")
        r.play()
        r.hear("here we go")
        #expect(r.section == 0)
        r.next()
        r.hear("here we go")
        #expect(r.section == 1)
        r.next()
        #expect(r.kind == "pause" && r.paused)
        r.play()
        #expect(r.section == 3 && !r.paused)
    }

    @Test func automaticResumeAndNextAdvanceJustOnce() throws {
        let now = ContinuousClock.now
        var r = try PrompterPlayback(text: "Opening words.\n[CUE]\nDemo\n[SCRIPT]\nBack to the main topic.\n[CUE]\nQuestions")
        r.play()
        r.hear("opening words")
        #expect(r.kind == "cue" && !r.paused)
        r.hear("")
        r.hear("any thoughts on the main topic")
        r.hear("any thoughts on the main topic back to")
        #expect(r.kind == "cue")
        r.hear("")
        r.hear("the main", at: now)
        #expect(r.kind == "script" && r.index == 3)
        r.next(at: now + .milliseconds(30))
        #expect(r.section == 2 && r.index == 3)
        r.next(at: now + .seconds(1))
        #expect(r.section == 3)
        r.previous()
        r.previous()
        r.next()
        r.hear("back to the")
        #expect(r.section == 2 && r.index == 2)
    }

    @Test func oneHypothesisCanResumeAndContinueUntilThePause() throws {
        var r = try PrompterPlayback(text: "[CUE]\nReminder\n[SCRIPT]\nHere is the next part.\n[PAUSE]\nThe final word.")
        r.play()
        r.hear("some additional thoughts here is the next part the final word")
        #expect(r.kind == "pause" && r.paused && r.section == 2)
        r.hear("")
        r.play()
        #expect(r.index == 0 && r.kind == "script" && r.section == 3)
        r.hear("here is the next part")
        #expect(r.section == 3 && r.index == 0)
    }

    @Test func correctionsAndRetractionsDontRestartEarlierLines() throws {
        var r = try PrompterPlayback(text: "Try this simple test first. Check the dial again. Then finish the rest.")
        r.play()
        let phrase = "try this simple test first check the dial again then"
        r.hear(phrase)
        r.hear("try")
        r.hear("try this simple test")
        #expect(r.index == 9)
        r.hear(phrase)
        r.hear("try this simple test first check the dial again then then")
        #expect(r.index == 9)
        r.hear("")
        r.hear("try this simple")
        #expect(r.index == 2)
    }

    @Test func aRepeatedWordDoesNotJumpToALaterPair() throws {
        var r = try PrompterPlayback(text: "Try this here. Is this this year's edition?")
        r.play()
        r.hear("try this this")
        #expect(r.index == 1)
        r.hear("try this this here")
        #expect(r.index == 2)
    }

    @Test func partialResultsSilenceAndSpokenTypography() throws {
        var r = try PrompterPlayback(text: "We’re at a café — open-air tables for two.")
        r.play()
        r.hear("we're at")
        r.hear("we're at")
        #expect(r.index == 1)
        r.hear("we're at a caffeine")
        #expect(r.index == 2)
        r.hear("we're at a cafe")
        r.hear("")
        r.hear("  ")
        #expect(r.index == 3 && r.words[r.index] == "café")
        r.hear("OPEN AIR tables")
        #expect(r.words[r.index] == "tables")
        r.hear("open air tables for two")
        #expect(r.kind == "end")
    }

    @Test func missesRecoverLocally() throws {
        var r = try PrompterPlayback(text: "Alpha bravo charlie delta echo foxtrot golf hotel.")
        r.play()
        r.hear("Alpha random charlie")
        #expect(r.index == 0)
        r.hear("Alpha random charlie delta")
        #expect(r.index == 3)
        r.hear("Alpha random charlie delta delta")
        #expect(r.index == 3)
        r.hear("Alpha random charlie delta delta echo")
        #expect(r.index == 4)
    }

    @Test func nearbySentenceRetakeAndRepeatedWord() throws {
        var r = try PrompterPlayback(text: "See the blue bird. Hear the quiet wind. Then go inside.")
        r.play()
        r.hear("see the blue bird hear the quiet wind then")
        r.hear("")
        r.hear("then")
        #expect(r.index == 8)
        r.hear("then hear the")
        #expect(r.index == 8)
        r.hear("then hear the quiet")
        #expect(r.index == 6)
        r.hear("then hear the quiet wind")
        #expect(r.index == 7)
    }

    @Test func identicalStartsWaitUntilDistinct() throws {
        var r = try PrompterPlayback(text: "Start with the red one. Start with the blue one. Next look away.")
        r.play()
        r.hear("start with the red one start with the blue one next")
        r.hear("")
        r.hear("start with the")
        #expect(r.index == 10)
        r.hear("start with the red")
        #expect(r.index == 3)
    }

    @Test func clearRetakeOutweighsOneMatchingFinalWord() throws {
        var r = try PrompterPlayback(text: "Blue birds flew home. Watch how they flew.")
        r.play()
        r.hear("blue birds flew home watch how they")
        r.hear("")
        r.hear("blue birds flew")
        #expect(r.kind == "script" && r.index == 2 && !r.paused)
        r.hear("blue birds flew home")
        #expect(r.index == 3)
    }

    @Test func repeatedPhrasesInTheCurrentLineKeepAdvancing() throws {
        var r = try PrompterPlayback(text: "Blue birds flew home. Blue birds flew north. Then blue birds flew home.")
        r.play()
        r.hear("blue birds flew home")
        r.pause()
        r.play()
        r.hear("blue birds flew")
        #expect(r.index == 6)
        r.hear("blue birds flew north then blue birds flew home")
        #expect(r.kind == "end")
    }

    @Test func ambiguousRetakeCannotLeapToALaterSentence() throws {
        var r = try PrompterPlayback(text: "Blue birds flew home. Look over there. Blue birds left again.")
        r.play()
        r.hear("blue birds flew home look")
        r.hear("")
        r.hear("blue birds")
        #expect(r.index == 4)
        r.hear("blue birds flew")
        #expect(r.index == 2)
    }

    @Test func rollingCorrectionDoesNotReplayARepeatedPassage() throws {
        let first = (0..<63).map { "word\($0)" }
        let repeatLine = Array(first.dropFirst())
        var r = try PrompterPlayback(text: (first + repeatLine).joined(separator: " ") + "\n[PAUSE]")
        r.play()
        r.hear((first + ["mistake"]).joined(separator: " "))
        #expect(r.index == 62)
        r.hear((repeatLine + ["word1", "word2"]).joined(separator: " "))
        #expect(r.index == 64 && r.guideIndex == 65 && !r.paused)
    }

    @Test func longRollingHypothesesAndBoundedSearch() throws {
        let words = (0..<1_000).map { "word\($0)" }
        var r = try PrompterPlayback(text: words.joined(separator: " "))
        r.play()
        for i in stride(from: 0, through: 50, by: 5) {
            r.hear(words[i..<(i + 64)].joined(separator: " "))
            #expect(r.index == i + 63)
        }
        r.hear("")
        r.hear(words[800...803].joined(separator: " "))
        #expect(r.index == 113)
        r.hear(words[0...3].joined(separator: " "))
        #expect(r.index == 113)
    }
}
