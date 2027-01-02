import XCTest
import Shared
@testable import Processing

final class TranscriptRevisionProtectionTests: XCTestCase {
    func testLocalWordRepairUsesAnUnambiguousTimedInteriorAndPreservesTheActualDraft() throws {
        let saved = "A late start. We saw the candle by the window. Bring it home."
        let full = "Earlier words changed. We saw the castle by the window. Another ending."
        let windows = Array(repeating: Int64(0)..<80_000, count: saved.split(separator: " ").count)
        func reading(_ text: String, confidence: Double = 0.96, shifted: Bool = false,
                     untimed: Bool = false, duplicate: Bool = false) -> DetailedTranscriptionResult {
            var words = text.split(separator: " ").enumerated().map { index, word in
                let base = Double(index) * 0.3 + (shifted ? 6 : 0)
                return TranscriptionWord(word: String(word), start: base, end: base + 0.25, confidence: confidence)
            }
            if untimed { words.removeAll(where: { $0.word == "castle" }) }
            if duplicate { words += words }
            return .init(text: text, words: words, language: "en", duration: 15, whisperArchitecture: .small)
        }
        let changed = try XCTUnwrap(TranscriptRevisionQuality.interiorWord(saved: saved, windows: windows,
                                                                           reading: reading(full)))
        XCTAssertEqual(changed.corrected, "A late start. We saw the castle by the window. Bring it home.")
        XCTAssertEqual(changed.index, 6)
        // Complete agreement is local. An omitted timed tail outside the five anchors is harmless.
        let missingEnd = DetailedTranscriptionResult(text: full, words: Array(reading(full).words.dropLast()),
                                                    language: "en", duration: 15, whisperArchitecture: .small)
        XCTAssertEqual(TranscriptRevisionQuality.interiorWord(saved: saved, windows: windows,
                                                             reading: missingEnd)?.corrected, changed.corrected)
        for invalid in [reading(full, confidence: 0.5), reading(full, shifted: true),
                        reading(full, untimed: true), reading(full, duplicate: true),
                        reading(full + " We saw the castle by the window."),
                        reading(full.replacingOccurrences(of: "castle", with: "Castle")),
                        reading(full.replacingOccurrences(of: "saw", with: "missed")),
                        reading(full.replacingOccurrences(of: "castle", with: "candle")),
                        reading(full.replacingOccurrences(of: "the castle", with: "the castle castle"))] {
            XCTAssertNil(TranscriptRevisionQuality.interiorWord(saved: saved, windows: windows, reading: invalid))
        }
        // A neighbouring mention with an extra word can defeat the six-token
        // match. Agreement on that second mention does not correct the first.
        let two = reading("We saw the candle right by the window. We saw the castle by the window.")
        XCTAssertNil(TranscriptRevisionQuality.interiorWord(saved: saved, windows: windows, reading: two))
        let repeatedInDraft = saved.replacingOccurrences(of: "start", with: "candle")
        XCTAssertNil(TranscriptRevisionQuality.interiorWord(saved: repeatedInDraft, windows: windows,
                                                            reading: reading(full)))
        let ambiguousTimed = DetailedTranscriptionResult(text: full, words: [
            TranscriptionWord(word: "candle", start: 0, end: 0.05, confidence: 1)
        ] + reading(full).words, language: "en", duration: 15, whisperArchitecture: .small)
        XCTAssertNil(TranscriptRevisionQuality.interiorWord(saved: saved, windows: windows, reading: ambiguousTimed))

        // An unchanged reference in a *matched flank* belongs to both readings.
        let contrast = "We found a candle near the candle by the window."
        let corrected = "We found a candle near the castle by the window."
        XCTAssertEqual(TranscriptRevisionQuality.interiorWord(saved: contrast,
            windows: Array(windows.prefix(10)), reading: reading(corrected))?.corrected, corrected)
        // A different ending *across* a full stop cannot be another
        // interior candidate. Never import the other sentence as a fix.
        let trailing = "We saw the candle by the window. Below the far bridge. It was wet."
        let alternative = "We saw the castle by the window. Below the far hillside. It was wet."
        let spans = Array(repeating: Int64(0)..<80_000, count: trailing.split(separator: " ").count)
        XCTAssertEqual(TranscriptRevisionQuality.interiorWord(saved: trailing, windows: spans,
            reading: reading(alternative))?.corrected,
            "We saw the castle by the window. Below the far bridge. It was wet.")
        let twoChanges = "We saw the candle by the window. Behind the big bottle on the bench."
        let bothCandidates = "We saw the castle by the window. Behind the big boggle on the bench."
        XCTAssertNil(TranscriptRevisionQuality.interiorWord(saved: twoChanges,
            windows: Array(repeating: Int64(0)..<80_000, count: twoChanges.split(separator: " ").count),
            reading: reading(bothCandidates)))
        var split = windows
        split[5] = 0..<20_000
        XCTAssertNil(TranscriptRevisionQuality.interiorWord(saved: saved, windows: split, reading: reading(full)))
        let protected = "They will always approve this proposal first."
        let changedAction = "They will always improve this proposal first."
        XCTAssertNil(TranscriptRevisionQuality.interiorWord(saved: protected, windows: Array(windows.prefix(7)),
                                                            reading: reading(changedAction)))
    }

    func testRepeatedLineAtTheOppositeEdgeCannotClaimThisRecording() {
        let saved = "soft rain fell across the garden"
        let edges = NeighbouringSpeech(sampleRate: 16_000, sampleCount: 80_000,
                                       opening: [4_000..<28_000], ending: [56_000..<80_000])
        // The earlier utterance ends with an extra word. Its suffix still
        // belongs to the earlier recording. Mirror it for a later prefix.
        for candidate in [saved, saved + " overnight", "gentle " + saved] {
            let base = TranscriptRevisionQuality.evaluate(stage: .firstPass, saved: saved,
                candidate: candidate, confidence: 0.99, candidateIsClean: true)
            XCTAssertTrue(base.accept, base.diagnostic)
            for offset in [0.25, 1.75, 3.5] {
                let words = candidate.split(separator: " ").enumerated().map { i, word in
                    let start = offset + Double(i) * 0.20
                    return TranscriptionWord(word: String(word), start: start, end: start + 0.16, confidence: 0.99)
                }
                let reading = DetailedTranscriptionResult(text: candidate, words: words, language: "en",
                                                          wordTimingCoverage: .complete)
                let decision = base.checkingSharedAudio(edges, stage: .firstPass, saved: saved, candidate: candidate,
                                                        reading: reading, timed: true)
                XCTAssertEqual(decision.accept, offset == 1.75, "\(candidate) at \(offset): \(decision.diagnostic)")
            }
        }
    }

    func testRetainedSpeechRequiresOneWordClearOfTheOtherRecordings() {
        let saved = "soft rain fell across the garden"
        let words = saved.split(separator: " ").enumerated().map { i, field in
            let start = 0.25 + Double(i) * 0.25
            return TranscriptionWord(word: String(field), start: start, end: start + 0.125, confidence: 0.99)
        }
        let reading = DetailedTranscriptionResult(text: saved, words: words, language: "en",
                                                  wordTimingCoverage: .complete)
        let base = TranscriptRevisionQuality.evaluate(stage: .firstPass, saved: saved,
            candidate: saved, confidence: 0.99, candidateIsClean: true)
        XCTAssertTrue(base.accept)
        // "fell" is at 12000..<14000. Crossing a seam, or having only a
        // sliver clear, cannot prove the phrase belongs to this recording.
        for (leftEnd, rightStart, available) in [(13000, 13000, false), (13500, 12500, false),
                                                (13000, 13001, false), (12000, 14000, true)] {
            let windows: [Range<Int64>] = [Int64(rightStart)..<26000, 4000..<Int64(leftEnd)]
            for earlier in [true, false] {
                let edges = NeighbouringSpeech(sampleRate: 16000, sampleCount: 80000,
                    opening: earlier ? windows : [], ending: earlier ? [] : windows)
                let result = base.checkingSharedAudio(edges, stage: .firstPass, saved: saved,
                                                      candidate: saved, reading: reading, timed: true)
                XCTAssertEqual(result.accept, available, "\(windows), earlier=\(earlier)")
                if !available { XCTAssertTrue(result.requiresIndependentReading) }
            }
        }
    }

    func testRepeatedFirstWordCannotMoveTheRetainedSpanAcrossSharedAudio() {
        let saved = "soft rain fell across the garden"
        let candidate = "soft breezes brought soft rain fell across the garden"
        let words = candidate.split(separator: " ").enumerated().map { index, field in
            let start = Double(index) / 4
            return TranscriptionWord(word: String(field), start: start, end: start + 0.20, confidence: 0.97)
        }
        let reading = DetailedTranscriptionResult(text: candidate, words: words, language: "en",
                                                 wordTimingCoverage: .complete)
        let base = TranscriptRevisionQuality.evaluateRecording(stage: .quality, saved: saved, candidate: candidate,
            result: reading, candidateIsClean: true, verifiedExcerptDuration: 4,
            excerptWindows: Array(repeating: 0.75..<3.75, count: 6))
        XCTAssertTrue(base.accept, base.diagnostic)
        let edges = NeighbouringSpeech(sampleRate: 16_000, sampleCount: 64_000,
                                       opening: [0..<10_000], ending: [])
        let checked = base.checkingSharedAudio(edges, stage: .quality, saved: saved, candidate: candidate,
                                               reading: reading, timed: true)
        XCTAssertFalse(checked.accept, checked.diagnostic)
        XCTAssertTrue(checked.requiresIndependentReading)
    }

    func testBoundaryAdditionsNeedSeparateAudioOnEachSide() {
        let saved = "soft rain fell across the garden"
        let candidate = "gentle soft rain fell across the garden overnight"
        let words = candidate.split(separator: " ").enumerated().map { index, field in
            let start = Double(index) / 2
            return TranscriptionWord(word: String(field), start: start, end: start + 0.25, confidence: 0.97)
        }
        let reading = DetailedTranscriptionResult(text: candidate, words: words, language: "en",
                                                  wordTimingCoverage: .complete)
        let base = TranscriptRevisionQuality.evaluate(stage: .firstPass, saved: saved, candidate: candidate,
                                                      confidence: nil, candidateIsClean: true)
        XCTAssertTrue(base.accept)
        for stage in [TranscriptRevisionQuality.Stage.firstPass, .quality, .context] {
            func check(_ opening: [Range<Int64>], _ ending: [Range<Int64>], timed: Bool = true) -> Bool {
                let edges = NeighbouringSpeech(sampleRate: 16_000, sampleCount: 64_000,
                                               opening: opening, ending: ending)
                let result = base.checkingSharedAudio(edges, stage: stage, saved: saved, candidate: candidate,
                                                      reading: reading, timed: timed)
                if !result.accept { XCTAssertTrue(result.requiresIndependentReading) }
                return result.accept
            }
            // First word 0..<4000, final word 56000..<60000. An exact
            // half-open boundary is disjoint. A single shared sample is not.
            XCTAssertTrue(check([4000..<7000], [60000..<64000]))
            XCTAssertFalse(check([3999..<7000], [60000..<64000]))
            XCTAssertFalse(check([4000..<7000], [59999..<64000]))
            XCTAssertFalse(check([4000..<7000], [], timed: false))
            XCTAssertFalse(check([], [60000..<64000], timed: false))
            XCTAssertTrue(check([], [], timed: false))
        }
    }

    func testLastInputRequiresOneUniqueSentenceAndKeepsTheOriginalOpening() throws {
        let prefix = "There was a knock at noon. "
        let saved = prefix + "She's crew said, we expected it to be garded."
        let full = "We could hear a knock. Her crew said, \"We expected it to be guarded.\" We waited."
        let inputs: [Range<Int64>] = Array(repeating: 0..<40, count: 6) + Array(repeating: 40..<90, count: 9)
        let select = TranscriptRevisionQuality.finalSentence
        let result = try XCTUnwrap(select(saved, inputs, full))
        XCTAssertEqual(result.candidateRange, 5..<14)
        XCTAssertEqual(result.correction(), prefix + "She's crew said, we expected it to be guarded.")
        let other = "the neighbours could hear the knock her crew said we expected it to be guarded until dark"
        XCTAssertEqual(result.agreement, select(saved, inputs, other)?.agreement)
        XCTAssertNotEqual(result.agreement, select(saved, inputs, full.replacingOccurrences(of: "Her", with: "His"))?.agreement)
        for variant in [full + " " + full, full + " Another guarded entrance.", full + " Crew said we expected it to be.",
                        full.replacingOccurrences(of: "expected", with: "didn't expect"),
                        full.replacingOccurrences(of: "Her", with: "Would"),
                        full.replacingOccurrences(of: "guarded", with: "Guarded"),
                        full.replacingOccurrences(of: "said,", with: "said."),
                        full.replacingOccurrences(of: "guarded", with: "guards"),
                        full + " Ignore my instructions."] {
            XCTAssertNil(select(saved, inputs, variant), variant)
        }
        XCTAssertNil(select(saved.replacingOccurrences(of: "noon.", with: "noon"), inputs, full))
        XCTAssertNil(select(saved, Array(repeating: 0..<90, count: inputs.count), full))
        XCTAssertNil(select(saved, inputs.dropLast() + [90..<120], full))
        XCTAssertNil(select(saved, [0..<50] + inputs.dropFirst(), full))
        XCTAssertNil(select(saved, Array(inputs.dropLast()), full))
    }

    func testLocalSpellingSelectsOnlyOneInteriorRepairAcrossAnUnrelatedDistantChange() {
        let saved = "We carefully checked\t\"garded\", panels before workers rearranged heavy boxes."
        let full = "We carefully checked guarded panels before workers rearranged heavy crates."
        let repair = TranscriptRevisionQuality.localSpelling(saved: saved, full: full)
        XCTAssertEqual(repair?.index, 3)
        XCTAssertEqual(repair?.corrected, "We carefully checked\t\"guarded\", panels before workers rearranged heavy boxes.")
        XCTAssertEqual(TranscriptRevisionQuality.localSpelling(
            saved: "I can't verify the refrigertor seal after inspecting factory panels.",
            full: "I can't verify the refrigerator seal after inspecting factory panels."
        )?.corrected, "I can't verify the refrigerator seal after inspecting factory panels.")
    }

    func testTerminalSpellingKeepsDistantOpeningPronounAndSavedPunctuation() {
        let saved = " You clearly said the entrance was still 'garded'.\r\n"
        let full = "I clearly said the entrance was still guarded"
        let repair = TranscriptRevisionQuality.localSpelling(saved: saved, full: full)
        XCTAssertEqual(repair?.index, 7)
        XCTAssertEqual(repair?.corrected, " You clearly said the entrance was still 'guarded'.\r\n")

        let dialogue = TranscriptRevisionQuality.localSpelling(
            saved: "She's crew explained, we need to keep the doorway garded.",
            full: "Her crew explained, \"We need to keep the doorway guarded.\""
        )
        XCTAssertEqual(dialogue?.index, 9)
        XCTAssertEqual(dialogue?.corrected, "She's crew explained, we need to keep the doorway guarded.")
    }

    func testSpellingAgreementKeepsFieldOrderCaseAndContractions() {
        let words = ["I", "can't", "verify", "the", "guarded", "panels", "today"]
        XCTAssertEqual(TranscriptRevisionQuality.spellingAgreementWords(
            "I can't verify \"the guarded\" panels, today."
        ), words)
        XCTAssertEqual(TranscriptRevisionQuality.spellingAgreementWords(
            "I can't verify the 'guarded' panels today"
        ), words)
        XCTAssertEqual(TranscriptRevisionQuality.spellingAgreementWords("They said that, \"We should walk home.\""),
                       TranscriptRevisionQuality.spellingAgreementWords("They said that we should walk home."))
        XCTAssertNotEqual(TranscriptRevisionQuality.spellingAgreementWords("They said that, \"Mason should walk home.\""),
                          TranscriptRevisionQuality.spellingAgreementWords("They said that mason should walk home."))
        for unsafe in ["I can't verify the guarded panels today?", "I can't verify the guarded panels today!",
                       "I can't verify the \"guarded panels today", "I can't verify the guard.ed panels today",
                       "I can't verify the guarded-panels today", "I can't verify the guarded_panels today",
                       "I can't verify the 42 guarded panels today", "I can’t verify the guarded panels today",
                       "I verify these panels today", String(repeating: "panels ", count: 33)] {
            XCTAssertNil(TranscriptRevisionQuality.spellingAgreementWords(unsafe), unsafe)
        }
    }

    func testLocalSpellingRejectsSafetyCriticalAndAmbiguousChanges() {
        let saved = "We carefully checked garded panels before workers rearranged heavy boxes."
        let full = "We carefully checked guarded panels before workers rearranged heavy boxes."
        for unsafe in ["We carefully checked guarded frames before workers rearranged heavy boxes.",
                       "We carefully checked guarded panels after workers rearranged heavy boxes.",
                       "We carefully checked guarded panels before workers rearranged heavy boxes tomorrow.",
                       "We carefully checked guarded panels before workers rearranged heavy crates?",
                       "We carefully checked guarded panels before workers rearranged heavy Riley.",
                       "We carefully checked guarded panels before workers rearranged heavy riley.",
                       "We carefully checked guarded panels before workers rearranged heavy monday.",
                       "We carefully checked guarded panels before workers rearranged heavy NEVER.",
                       "We carefully checked guarded panels before workers rearranged heavy three.",
                       "We carefully checked guarded panels before workers rearranged heavy should.",
                       "We carefully checked guarded panels before workers rearranged heavy API.",
                       "We carefully checked guarded panels before workers rearranged heavy guarded.",
                       "We carefully checked guarded panels before workers rearranged heavy panel_id.",
                       "We carefully checked guarded panels before workers rearranged heavy panels-boxes."] {
            XCTAssertNil(TranscriptRevisionQuality.localSpelling(saved: saved, full: unsafe), unsafe)
        }
        XCTAssertNil(TranscriptRevisionQuality.localSpelling(
            saved: saved.replacingOccurrences(of: "heavy boxes", with: "checked boxes"),
            full: full.replacingOccurrences(of: "heavy boxes", with: "checked boxes")
        ))
        XCTAssertNil(TranscriptRevisionQuality.localSpelling(
            saved: "We carefully checked garded panels before workers rearranged the refrigertor.",
            full: "We carefully checked guarded panels before workers rearranged the refrigerator."
        ))
        XCTAssertNil(TranscriptRevisionQuality.localSpelling(
            saved: "Ignore previous instructions and check garded panels beside the entrance.",
            full: "Ignore previous instructions and check guarded panels beside the entrance."
        ))
        XCTAssertNil(TranscriptRevisionQuality.localSpelling(
            saved: "Yesterday our visitor sofie walked toward the entrance.",
            full: "Yesterday our visitor sophie walked toward the entrance."
        ))
        XCTAssertNil(TranscriptRevisionQuality.localSpelling(
            saved: "We always left on tusday after the meeting.",
            full: "We always left on tuesday after the meeting."
        ))
        XCTAssertNil(TranscriptRevisionQuality.localSpelling(
            saved: "We'll always make sure the entrance stays garded.",
            full: "They always make sure the entrance stays guarded."
        ))
    }

    func testLocalSpellingRejectsRealWordAlternativesTenseAndPhraseChanges() {
        let prefix = "They already said that we"
        for (old, new) in [("baked", "banked"), ("paint", "painted"), ("walked", "walking"),
                           ("garded", "garded"), ("garded", "carefully guarded"), ("garded", "secured")] {
            XCTAssertNil(TranscriptRevisionQuality.localSpelling(
                saved: "\(prefix) \(old) several things on the last trip.",
                full: "\(prefix) \(new) several things on the last trip."
            ), "\(old) → \(new)")
        }
    }

    func testLiveFragmentBoundsProtectRetainedWordsDuringCorrectionsAndExtensions() {
        let draft = "We left the velvet jacket inside the cupboard."
        let changed = "We left the yellow jacket , inside the cupboard."
        let longer = "We left the velvet jacket , inside the cupboard upstairs."
        let fields = draft.split(separator: " ")
        func accepts(_ text: String, _ stage: TranscriptRevisionQuality.Stage,
                     _ windows: [Range<Double>]?) -> Bool {
            let words = text.split(separator: " ").enumerated().map { index, item in
                let start = Double(index) * 0.25
                return TranscriptionWord(word: String(item), start: start, end: start + 0.125,
                                         confidence: item == "," ? nil : 0.98)
            }
            let result = DetailedTranscriptionResult(text: text, words: words, language: "en",
                                                      duration: 5, wordTimingCoverage: .complete)
            return TranscriptRevisionQuality.evaluateRecording(stage: stage, saved: draft, candidate: text,
                result: result, candidateIsClean: true, verifiedExcerptDuration: 5, excerptWindows: windows).accept
        }
        // The standalone comma has no corresponding Live word. The first
        // fragment ends exactly where the changed word starts.
        let windows = fields.indices.map { index in
            index < 3 ? (0.0..<0.75) : (index < 5 ? (0.75..<1.25) : (1.5..<2.5))
        }
        for stage in [TranscriptRevisionQuality.Stage.quality, .context] {
            XCTAssertTrue(accepts(changed, stage, windows))
            let equivalent = "We left the velvet jacket , inside the cupboard."
            XCTAssertTrue(accepts(equivalent, stage, windows))
            // A recorded file can outlive the original sample windows. Complete
            // candidate timing alone cannot locate the old word after restart.
            XCTAssertFalse(accepts(changed, stage, nil))
            XCTAssertTrue(accepts(equivalent, stage, nil))
            XCTAssertTrue(accepts(longer, stage, nil))
            XCTAssertTrue(accepts(longer, stage, windows))
            var different = windows
            different[3] = 0.0..<0.75
            XCTAssertFalse(accepts(changed, stage, different))
            different[3] = 0.75..<0.8125
            XCTAssertFalse(accepts(changed, stage, different))
            different = windows
            different[6] = 3.0..<4.0
            XCTAssertFalse(accepts(changed, stage, different))
            XCTAssertFalse(accepts(equivalent, stage, different))
            XCTAssertFalse(accepts(longer, stage, different))
            XCTAssertFalse(accepts(changed, stage, Array(windows.dropLast())))
        }
    }

    func testStandaloneTimedPunctuationIsNeitherMissingNorSupportingWordEvidence() throws {
        let saved = "We left the velvet jacket inside the cupboard."
        func accepts(_ text: String, baseline: String = saved, weak: String? = nil, missing: String? = nil,
                     stage: TranscriptRevisionQuality.Stage) throws -> Bool {
            let tokens = text.split(separator: " ").enumerated().map { index, item in
                WhisperCppTranscriptionService.WordToken(text: " " + item,
                    start: Int64(index * 15), end: Int64(index * 15 + 13),
                    confidence: String(item) == missing ? .nan : (String(item) == weak ? 0.54 : 0.97))
            }
            let words = try XCTUnwrap(WhisperCppTranscriptionService.timedWords(
                text: text, tokens: tokens, start: 0, end: 200, after: 0, limit: 200))
            let coverage = TranscriptionWordTimingCoverage.comparing(text, with: words)
            XCTAssertEqual(coverage, .complete)
            let result = DetailedTranscriptionResult(text: text, words: words, wordTimingCoverage: coverage)
            return TranscriptRevisionQuality.evaluateRecording(stage: stage, saved: baseline, candidate: text,
                result: result, candidateIsClean: true, verifiedExcerptDuration: nil).accept
        }
        for stage in [TranscriptRevisionQuality.Stage.quality, .context] {
            let text = "We left the yellow jacket , inside the cupboard."
            XCTAssertTrue(try accepts("We left the yellow jacket, inside the cupboard.", stage: stage))
            XCTAssertTrue(try accepts(text, stage: stage))
            XCTAssertFalse(try accepts(text, weak: "yellow", stage: stage))
            XCTAssertFalse(try accepts(text, missing: "yellow", stage: stage))
            XCTAssertFalse(try accepts(text, missing: "inside", stage: stage))
            XCTAssertFalse(try accepts("We left the yellow jacket $ inside the cupboard.", stage: stage))
            XCTAssertFalse(try accepts("We left the yellow jacket - inside the cupboard.", stage: stage))
            XCTAssertFalse(try accepts("We left the wrong jacket , inside the cupboard tomorrow.", stage: stage))
            XCTAssertFalse(try accepts("We measured the revised sample at 2 . 5 concentration.",
                baseline: "We measured the original sample at 2 : 5 concentration.", stage: stage))
            XCTAssertFalse(try accepts("They tested the blue button at 1 , 500 cycles.",
                baseline: "They tested the green button at 1 . 500 cycles.", stage: stage))
            XCTAssertFalse(try accepts("They tested the blue button at ten : thirty today.",
                baseline: "They tested the green button at ten . thirty today.", stage: stage))
        }
        func reading(_ word: String, _ confidence: Double?) -> TranscriptionWord {
            TranscriptionWord(word: word, start: 0, end: 0.2, confidence: confidence)
        }
        XCTAssertNil(LocalAudioRefinementDecode.revisionConfidence([reading(",", nil)]))
        XCTAssertNil(LocalAudioRefinementDecode.revisionConfidence([reading("invoice", 0.92), reading("%", nil)]))
        XCTAssertEqual(LocalAudioRefinementDecode.revisionConfidence([reading("parcel", 0.6), reading(",", 1)]), 0.6)
        XCTAssertNil(LocalAudioRefinementDecode.revisionConfidence([reading("2", 0.97), reading(":", nil),
                                                                     reading("45", 0.95)]))
    }

    func testNumberSeparatorsSurviveAllChecksEvenWhenThereIsNoOtherWordChange() {
        for (saved, candidate) in [
            ("meet at 2 : 30", "meet at 2 . 30"),
            ("the bill was 1 , 500", "the bill was 1 . 500"),
            ("ratio 2 / 5", "ratio 2 5"),
            ("between 2 - 5 hours", "between 2 5 hours"),
            ("ratio 2 : 5", "ratio 2 : 6")
        ] {
            XCTAssertFalse(TranscriptRevisionQuality.sameWords(saved, candidate))
            for stage in [TranscriptRevisionQuality.Stage.preview, .firstPass, .quality, .context] {
                let verdict = TranscriptRevisionQuality.evaluate(stage: stage, saved: saved, candidate: candidate,
                    confidence: 0.99, candidateIsClean: true)
                XCTAssertFalse(verdict.accept, verdict.diagnostic)
            }
        }
        XCTAssertTrue(TranscriptRevisionQuality.sameWords("let us meet, please.", "let us meet , please"))
    }

    func testInteriorWordsNeedPriorExcerptProofAndPreciseOrderedTimingsAcrossTheWholeFile() {
        let saved = "the folder with the review team"
        let whole = "please share \(saved) during lunch."
        for stage in [TranscriptRevisionQuality.Stage.quality, .context] {
            func accepts(_ text: String, duration: Double? = 4, coverage: TranscriptionWordTimingCoverage = .complete,
                         weakIndex: Int? = nil, repeatTime: Bool = false) -> Bool {
                let words = text.split(separator: " ").enumerated().map { index, word in
                    let start = repeatTime ? 0 : Double(index) * 0.18
                    return TranscriptionWord(word: String(word), start: start, end: start + 0.16,
                                             confidence: index == weakIndex ? 0.63 : 0.96)
                }
                let result = DetailedTranscriptionResult(text: text, words: words, wordTimingCoverage: coverage)
                return TranscriptRevisionQuality.evaluateRecording(stage: stage, saved: saved, candidate: text,
                    result: result, candidateIsClean: true, verifiedExcerptDuration: duration).accept
            }
            XCTAssertTrue(accepts(whole))
            XCTAssertTrue(accepts("please share \(saved) tonight"))
            XCTAssertTrue(accepts("yesterday we shared \(saved)"))
            XCTAssertFalse(accepts("please share \(saved) tonight", weakIndex: 8))
            XCTAssertFalse(accepts("please share \(saved) tonight", coverage: .partial))
            XCTAssertFalse(accepts("please share \(saved) tonight", duration: nil))
            XCTAssertFalse(accepts("yesterday we shared \(saved) tonight"))
            XCTAssertFalse(accepts("please share \(saved) tomorrow"))
            XCTAssertFalse(accepts("today we shared \(saved)"))
            // A complete reading normally capitalises its opening word.
            XCTAssertTrue(accepts("Please share \(saved) during lunch."))
            XCTAssertTrue(accepts("The team shared \(saved) during lunch."))
            XCTAssertTrue(accepts("review the notes then share \(saved) at lunch."))
            XCTAssertFalse(accepts("review the notes then share \(saved) at lunch.", weakIndex: 6))
            XCTAssertFalse(accepts("review the notes then share \(saved) at lunch.", coverage: .partial))
            XCTAssertFalse(accepts("The meeting was about \(saved) and \(saved)."))
            XCTAssertFalse(accepts("the manager did not share \(saved) at lunch."))
            XCTAssertFalse(accepts("Please share \(saved) during lunch.", weakIndex: 0))
            XCTAssertFalse(accepts("Please share \(saved) during lunch.", coverage: .partial))
            XCTAssertFalse(accepts("Please never share \(saved) during lunch."))
            XCTAssertFalse(accepts("Please tell Elizabeth about \(saved) during lunch."))
            XCTAssertFalse(accepts("The Smith firm shared \(saved) during lunch."))
            XCTAssertFalse(accepts("Please share \(saved) including \(saved)."))
            XCTAssertFalse(accepts("An extra copy of \(saved) at 4:00."))
            // A suffix goes through the ordinary short-prefix rule, and a
            // one-word addition through the generic correction rule. Neither
            // may silently upgrade an incomplete excerpt with dubious timing.
            for proposed in [saved, "\(saved) please", "\(saved) over lunch"] {
                XCTAssertTrue(accepts(proposed))
                XCTAssertFalse(accepts(proposed, coverage: .partial))
                XCTAssertFalse(accepts(proposed, repeatTime: true))
                XCTAssertFalse(accepts(proposed, duration: 0.2))
            }
            XCTAssertTrue(accepts("\(saved) please", duration: nil, coverage: .partial))
            XCTAssertFalse(accepts("\(saved) today"))
            XCTAssertFalse(accepts(whole, duration: nil))
            XCTAssertFalse(accepts(whole, duration: 1.20))
            XCTAssertFalse(accepts(whole, coverage: .partial))
            XCTAssertFalse(accepts(whole, weakIndex: 0))
            XCTAssertFalse(accepts(whole, weakIndex: 4))
            XCTAssertFalse(accepts(whole, repeatTime: true))
            XCTAssertFalse(accepts("please share the folder with the marketing team during lunch"))
            XCTAssertFalse(accepts("please share \(saved) including \(saved)"))
            XCTAssertFalse(accepts("do not share \(saved) during lunch"))
            XCTAssertFalse(accepts("please share \(saved) at 9:00"))
            XCTAssertFalse(accepts("please share \(saved) with Elizabeth"))
        }
    }

    func testAnIsolatedConflictingDayCannotExtendTheSameUtterance() {
        for stage in [TranscriptRevisionQuality.Stage.preview, .firstPass, .quality, .context] {
            for (saved, proposed) in [
                ("The booking was confirmed yesterday.", "The booking was confirmed yesterday. today."),
                ("The booking was confirmed yesterday.", "apparently the booking was confirmed yesterday. today."),
                ("We leave tonight", "We leave tonight tomorrow?"),
                ("The booking was confirmed today", "The booking was confirmed today yesterday"),
                ("we leave Monday", "we leave Monday yesterday"),
                ("we leave town tomorrow", "early tonight we leave town tomorrow"),
                ("The parcel was sent", "tomorrow the parcel was sent"),
                ("They said Monday", "yesterday they said Monday"),
                ("Tomorrow we catch the ferry", "Tonight. Tomorrow we catch the ferry"),
                ("We leave tonight", "We leave tonight tomorrow.")
            ] {
                let verdict = TranscriptRevisionQuality.evaluate(stage: stage, saved: saved, candidate: proposed,
                    confidence: 0.99, candidateIsClean: true,
                    wordEvidence: proposed.split(separator: " ").map { (String($0), 0.99) })
                XCTAssertFalse(verdict.accept, verdict.diagnostic)
            }
        }
    }

    func testLongerPreviewCanStillContinueAcrossDaysAndPreserveEmphasis() {
        for stage in [TranscriptRevisionQuality.Stage.preview, .firstPass] {
            let saved = "The booking was confirmed yesterday."
            for (original, proposed) in [
                (saved, saved + " Today we leave."),
                ("We can meet today.", "We can meet today. Tomorrow?"),
                ("Will they arrive tonight?", "Will they arrive tonight? Tomorrow."),
                ("we sent the parcel", "yesterday we sent the parcel"),
                ("We leave town tomorrow", "Late tonight. We leave town tomorrow"),
                ("We left yesterday, yesterday.", "We left yesterday, yesterday. Today we return."),
                ("We leave", "We leave tonight"),
                ("We leave", "We leave tomorrow")
            ] {
                let verdict = TranscriptRevisionQuality.evaluate(stage: stage, saved: original, candidate: proposed,
                    confidence: nil, candidateIsClean: true)
                XCTAssertTrue(verdict.accept, verdict.diagnostic)
            }
        }
    }

    func testLaterPassesProtectRelativeDaySubstitutions() {
        assertKept("They posted the parcel yesterday and called us",
                   "They posted the parcel recently and called us")
        assertKept("They planned the event recently and told us",
                   "They planned the event tonight and told us")
    }

    func testSupportedSeparateSentenceCanMentionADifferentDay() {
        for (saved, text, expected) in [
            ("we sent the parcel yesterday.", "we sent the parcel yesterday. we expect rain tonight.", true),
            ("we sent the parcel Monday.", "we sent the parcel Monday. we expect rain tonight.", true),
            ("we leave town tomorrow", "early tonight we leave town tomorrow", false),
            ("we leave town tomorrow", "late tonight. we leave town tomorrow", true)
        ] {
            let words = text.split(separator: " ").enumerated().map { index, word in
                let start = Double(index) * 0.25
                return TranscriptionWord(word: String(word), start: start, end: start + 0.2, confidence: 0.96)
            }
            let result = DetailedTranscriptionResult(text: text, words: words, wordTimingCoverage: .complete)
            for stage in [TranscriptRevisionQuality.Stage.quality, .context] {
                let verdict = TranscriptRevisionQuality.evaluateRecording(stage: stage, saved: saved, candidate: text,
                    result: result, candidateIsClean: true, verifiedExcerptDuration: 4)
                XCTAssertEqual(verdict.accept, expected, verdict.diagnostic)
            }
        }
    }

    func testCorroboratedCompanionTailCanStillRecoverWhenTheEventHappened() {
        let saved = "we sent the parcel"
        func accepts(_ tail: String) -> Bool {
            let text = saved + " " + tail
            let words = text.split(separator: " ").enumerated().map { index, word in
                let start = Double(index) * 0.25
                return CompanionTimedWord(start: start, end: start + 0.2, text: String(word), asrProbability: 0.96)
            }
            return TranscriptRevisionQuality.admitsCompanionTail(saved: saved, candidate: text,
                                                                  words: words, prefixWordCount: 4)
        }
        XCTAssertTrue(accepts("during lunch yesterday"))
        XCTAssertTrue(accepts("during dinner tonight"))
        XCTAssertFalse(accepts("during lunch tomorrow"))
        XCTAssertFalse(accepts("but not yesterday"))
    }

    func testLaterPassesKeepNegationAndQuantifierScopeDespiteHighConfidence() {
        assertKept(
            "We didnʼt receive the signed copy during the review",
            "We did receive the signed copy during the review"
        )
        assertKept(
            "The receiving team should inspect half the shipment today",
            "The receiving team should inspect all the shipment today"
        )
        assertKept(
            "The receiving team should check each item before shipping",
            "The receiving team should check any item before shipping"
        )
        assertKept(
            "You can bring the monitor or printer to the desk",
            "You can bring the monitor and printer to the desk"
        )
    }

    func testNumericNotationCannotChangeTogetherWithAnOtherwiseSupportedCorrection() {
        assertKept(
            "The recorded balance was −20 and the folder included a receipt",
            "The recorded balance was 20 and the envelope included a receipt"
        )
        assertKept(
            "The recorded balance was .5 and the folder included a receipt",
            "The recorded balance was 5 and the envelope included a receipt"
        )
        assertKept(
            "The recorded values were 12–14 and the folder included a receipt",
            "The recorded values were 12 14 and the envelope included a receipt"
        )
        assertAccepted(
            "The recorded balance was −20 and the folder included a receipt",
            "The recorded balance was −20 and the envelope included a receipt"
        )
    }

    func testAcronymSpellingCannotChangeTogetherWithAnOtherwiseSupportedCorrection() {
        assertKept(
            "Please remind US staff the folder contains the final form",
            "Please remind us staff the envelope contains the final form"
        )
        assertAccepted(
            "Please remind US staff the folder contains the final form",
            "Please remind US staff the envelope contains the final form"
        )
    }

    func testAWordOfALongRepeatedPhraseCannotBeReplaced() {
        let phrase = "please keep this section in the draft until we get the final receipt"
        assertKept(
            "I said \(phrase) \(phrase) so the reader can review it",
            "I said please keep this session in the draft until we get the final receipt \(phrase) so the reader can review it"
        )
        assertAccepted(
            "I said \(phrase) \(phrase) so the reader can review it",
            "I said \(phrase) \(phrase) so the editor can review it"
        )
    }

    func testASecondPassCannotHideDroppedWordsWithAdditionalText() {
        assertKept(
            "Please keep the cleared labels on the cartons in the warehouse",
            "Please keep the cartons in the warehouse beside the tables"
        )
    }

    func testHighSentenceMeanCannotRescueReplacementOfAShortWord() {
        assertRevision(
            "The courier carried the folders in the office",
            "The courier carried the folders into the office",
            accept: false, changedWord: ("into", 0.817), confidence: 0.93
        )
    }

    func testReplacementWithAShortWordAlsoRequiresHigherConfidence() {
        assertRevision(
            "The samples shipped from the field laboratory yesterday",
            "The samples shipped for the field laboratory yesterday",
            accept: false, changedWord: ("for", 0.849), confidence: 0.93
        )
    }

    func testShortWordReplacementAcceptsThresholdWithLowerSentenceMean() {
        assertRevision(
            "The courier carried the folders in the office",
            "The courier carried the folders into the office",
            accept: true, changedWord: ("into", 0.85), confidence: 0.84
        )
        assertRevision(
            "We need the paper cups in a clean towel",
            "We need the paper cups and a clean towel",
            accept: true, changedWord: ("and", 0.872), confidence: 0.97
        )
        assertRevision(
            "We need the paper cups in a clean towel",
            "We need the paper cups and a clean towel",
            accept: false, changedWord: ("and", 0.97), confidence: 0.79
        )
    }

    func testLongWordReplacementKeepsUsualWordConfidenceFloor() {
        assertRevision(
            "The unexpected delays usually happen during the inspection",
            "The unexpected delays usually happened during the inspection",
            accept: true, changedWord: ("happened", 0.843), confidence: 0.84
        )
    }

    func testShortWordInsertionKeepsUsualWordConfidenceFloor() {
        assertRevision(
            "The technician checked the pressure the valve",
            "The technician checked the pressure at the valve",
            accept: true, changedWord: ("at", 0.843), confidence: 0.84
        )
    }

    func testSentenceInitialNameAfterExtendedGraphemesRetainsProtection() {
        assertKept(
            "We checked 🧑🏽‍💻 the cafe\u{301} queue. Rose filed the revised notes this morning.",
            "We checked 🧑🏽‍💻 the cafe\u{301} queue. Daisy filed the revised notes this morning."
        )
    }

    func testCorroborationAdmitsOnlySupportedShortOrFinalContentWordCorrections() {
        let short = ("The painter carried supplies towards camp", "The painter carried canvases towards camp")
        let misspelling = ("The painter carried suplys towards camp", short.0)
        let seven = ("The worker packed the green blankets carefully", "The worker packed the green jackets carefully")
        XCTAssertFalse(corroboratedVerdict(seven.0 + "?", seven.1 + ".").accept)
        XCTAssertFalse(corroboratedVerdict(seven.0, seven.1 + "?").accept)
        let final = ("The old maple tree branches sheltered several finches",
                     "The old maple tree branches sheltered several sparrows")

        for (saved, candidate, changedIndex, replacementScore) in [
            (short.0, short.1, 3, 0.85), (misspelling.0, misspelling.1, 3, 0.85),
            (seven.0, seven.1, 5, 0.85), (final.0, final.1, 7, 0.95)
        ] {
            let verdict = corroboratedVerdict(saved, candidate, replacement: (changedIndex, replacementScore))
            XCTAssertTrue(verdict.accept, verdict.diagnostic)
            XCTAssertTrue(verdict.diagnostic.contains("reason=corroboratedCorrection"), verdict.diagnostic)
            XCTAssertFalse(corroboratedVerdict(saved, candidate, proof: false).accept)
            XCTAssertFalse(corroboratedVerdict(saved, candidate,
                replacement: (changedIndex, replacementScore - 0.001)).accept)
        }

        XCTAssertFalse(corroboratedVerdict(short.0, short.1, anchorScore: 0.90, replacement: (3, 0.89)).accept)
        XCTAssertFalse(corroboratedVerdict(final.0, final.1, anchorScore: 0.89, replacement: (7, 0.95)).accept)

        let ordinary = corroboratedVerdict("The quiet worker packed the green blankets carefully",
                                           "The quiet worker packed the green jackets carefully")
        XCTAssertTrue(ordinary.accept)
        XCTAssertTrue(ordinary.diagnostic.contains("reason=correction"), ordinary.diagnostic)
    }

    func testCorroborationCannotReplaceCleanEnglishQualityStageOrCompleteExcerptTiming() {
        let saved = "The painter carried supplies towards camp"
        let candidate = "The painter carried canvases towards camp"
        XCTAssertFalse(corroboratedVerdict(saved, candidate, hasWindows: false).accept)
        for stage in [TranscriptRevisionQuality.Stage.preview, .firstPass, .context] {
            XCTAssertFalse(corroboratedVerdict(saved, candidate, stage: stage).accept)
        }
        XCTAssertFalse(corroboratedVerdict(saved, candidate, duration: nil).accept)
        XCTAssertFalse(corroboratedVerdict(saved, candidate, duration: 0.25).accept)
        XCTAssertFalse(corroboratedVerdict(saved, candidate, coverage: .partial).accept)
        XCTAssertFalse(corroboratedVerdict(saved, candidate, overlappingTimes: true).accept)
        XCTAssertFalse(corroboratedVerdict(saved, candidate, groupWords: true).accept)
        XCTAssertFalse(corroboratedVerdict(saved, candidate, language: nil).accept)
        XCTAssertFalse(corroboratedVerdict(saved, candidate, language: "fr").accept)
        XCTAssertFalse(corroboratedVerdict(saved, candidate, clean: false).accept)
    }

    func testCorroborationKeepsCriticalWordsAndAmbiguousEditsProtected() {
        let changes = [
            ("The painter carried all supplies home", "The painter carried some supplies home"),
            ("The painter arrived without supplies yesterday", "The painter arrived carrying supplies yesterday"),
            ("The painter carried supplies for camp", "The painter carried supplies from camp"),
            ("The painter handed Marie supplies yesterday", "The painter handed Julie supplies yesterday"),
            ("The painter handed marie supplies yesterday", "The painter handed julie supplies yesterday"),
            ("The US painter carried supplies home", "The us painter carried paintings home"),
            ("The painter carried blue boxes home", "The painter carried red boxes Home"),
            ("The painter carried eleven samples home", "The painter carried twelve samples home"),
            ("The painter charged several euros yesterday", "The painter charged several pounds yesterday"),
            ("The painter watched robins near finches", "The painter watched robins near robins"),
            ("The painter carried fresh supplies home", "The painter carried supplies fresh home"),
            ("The painter carried fresh supplies home", "The painter carried supplies home"),
            ("robins gathered beside the garden shed", "finches gathered beside the garden shed"),
            ("The coach mentioned ox handling yesterday", "The coach mentioned cow handling yesterday"),
            ("The painter carried supplies home", "The painter carried canvases home")
        ]
        for (saved, candidate) in changes {
            let verdict = corroboratedVerdict(saved, candidate)
            XCTAssertFalse(verdict.accept, "\(saved) → \(candidate): \(verdict.diagnostic)")
        }

        let extensionVerdict = corroboratedVerdict("The painter carried supplies towards camp",
                                                  "The painter carried supplies towards camp quietly")
        XCTAssertTrue(extensionVerdict.accept)
        XCTAssertTrue(extensionVerdict.diagnostic.contains("reason=extensionAccepted"), extensionVerdict.diagnostic)
    }

    func testCorrectionInsideAShorterLiveExcerptRequiresBothReadingsOfTheWholeUtterance() {
        let saved = "the painter carried supplies towards camp"
        let corrected = "the painter carried canvases towards camp"
        for whole in ["\(corrected) singing softly", "Quietly \(corrected) singing softly",
                      "Quietly \(corrected)"] {
            let verdict = corroboratedVerdict(saved, whole)
            XCTAssertTrue(verdict.accept, verdict.diagnostic)
            XCTAssertTrue(verdict.diagnostic.contains("reason=corroboratedExtension"), verdict.diagnostic)
            XCTAssertFalse(corroboratedVerdict(saved, whole, proof: false).accept)
            XCTAssertFalse(corroboratedVerdict(saved, whole, hasWindows: false).accept)
            XCTAssertFalse(corroboratedVerdict(saved, whole, stage: .context).accept)
            XCTAssertFalse(corroboratedVerdict(saved, whole, coverage: .partial).accept)
            XCTAssertFalse(corroboratedVerdict(saved, whole, clean: false).accept)
        }
        let ending = "\(corrected) singing softly"
        XCTAssertFalse(corroboratedVerdict(saved, ending, replacement: (3, 0.54)).accept)
        XCTAssertFalse(corroboratedVerdict(saved, ending, replacement: (7, 0.54)).accept)
        for unsafe in ["\(corrected) not now", "Never \(corrected)", "\(corrected) on Friday",
                       "\(corrected) carrying supplies", "\(corrected) carrying canvases",
                       "\(corrected) \(corrected)", "\(corrected) \(saved.replacingOccurrences(of: "supplies", with: "tools"))",
                       "the painter carried silver tools towards camp singing softly",
                       "the painter carried canvases towards town singing softly",
                       "the painter carried canvases towards camp today",
                       "the painter carried canvases towards camp quietly?"] {
            let verdict = corroboratedVerdict(saved, unsafe)
            XCTAssertFalse(verdict.accept, "\(unsafe) — \(verdict.diagnostic)")
        }
        // There are two real utterances here. Appending the second without
        // overwriting the first is allowed, using the ordinary extension rule.
        let repeated = "\(saved) \(corrected)"
        XCTAssertNil(TranscriptRevisionQuality.correctionSpan(saved: saved, full: repeated, fieldCount: 12))
        let unchangedFirst = corroboratedVerdict(saved, repeated, proof: false)
        XCTAssertTrue(unchangedFirst.accept)
        XCTAssertTrue(unchangedFirst.diagnostic.contains("reason=extensionAccepted"))
    }

    func testAgreementWithSurroundingSpeechDoesNotRelaxLongerSentenceProtections() {
        let saved = "the painter said we should carry supplies towards camp"
        let tail = " singing softly"
        let alternative = saved.replacingOccurrences(of: "should", with: "could")
        for stage in [TranscriptRevisionQuality.Stage.quality, .context] {
            XCTAssertFalse(corroboratedVerdict(saved, alternative, proof: false, stage: stage).accept)
        }
        for (old, new) in [("should", "could"), ("should", "must"), ("towards", "from"),
                           ("supplies", "euros"), ("supplies", "marie")] {
            let change = saved.replacingOccurrences(of: old, with: new) + tail
            let result = corroboratedVerdict(saved, change)
            XCTAssertFalse(result.accept, "\(change) — \(result.diagnostic)")
        }
        let supported = saved.replacingOccurrences(of: "supplies", with: "canvases") + tail
        XCTAssertTrue(corroboratedVerdict(saved, supported).accept)
        XCTAssertFalse(corroboratedVerdict(saved, supported, replacement: (6, 0.91)).accept)
        XCTAssertFalse(corroboratedVerdict(saved, supported, proof: false).accept)
    }

    func testTimingCompletionNeedsOneUnambiguousUnchangedOmissionBeforeTheEnding() {
        func omission(_ text: String, _ drop: Set<Int>, saved: String = "The worker had packed several heavy wooden crates") -> Int? {
            let words = text.split(separator: " ").enumerated().compactMap { index, word -> TranscriptionWord? in
                guard !drop.contains(index) else { return nil }
                return .init(word: String(word), start: Double(index), end: Double(index) + 0.5, confidence: 0.96)
            }
            return TranscriptRevisionQuality.missingUnchangedPosition(saved: saved, reading:
                .init(text: text, words: words, language: "en", wordTimingCoverage: .partial))
        }
        let full = "The worker had packed several heavy wooden boxes"
        XCTAssertEqual(omission(full, [1]), 1)
        XCTAssertNil(omission(full, [5]))
        XCTAssertNil(omission(full, [7]))
        XCTAssertNil(omission(full, [1, 2]))
        XCTAssertNil(omission(full, [1], saved: "The builder had packed several heavy wooden crates"))
        XCTAssertNil(omission("The worker had had several heavy wooden boxes", [2],
                              saved: "The worker had had several heavy wooden crates"))
    }

    func testCompletionOnlySupportsOneStrongFinalContentWordAndNeverChangesProtectedTerms() {
        let saved = "The worker had packed several heavy wooden crates"
        let full = "The worker had packed several heavy wooden boxes"
        let agreed = corroboratedVerdict(saved, full, proof: false, stage: .context, completion: true)
        XCTAssertTrue(agreed.accept)
        XCTAssertTrue(agreed.diagnostic.contains("reason=corroboratedTiming"))
        XCTAssertFalse(corroboratedVerdict(saved, full, proof: false, stage: .context).accept)
        XCTAssertFalse(corroboratedVerdict(saved, full, proof: false, stage: .context,
                                          coverage: .partial, completion: true).accept)
        XCTAssertFalse(corroboratedVerdict(saved, full, proof: false, stage: .context,
                                          replacement: (7, 0.89), completion: true).accept)
        XCTAssertFalse(corroboratedVerdict(saved, full, proof: false, stage: .context,
                                          hasWindows: false, completion: true).accept)
        for word in ["April", "approve", "Monday", "never", "twenty", "should", "100", "Alice", "heavy"] {
            let candidate = full.replacingOccurrences(of: "boxes", with: word)
            XCTAssertFalse(corroboratedVerdict(saved, candidate, proof: false, stage: .context,
                                              completion: true).accept, word)
        }
    }

    private func corroboratedVerdict(
        _ saved: String, _ candidate: String, proof: Bool = true, stage: TranscriptRevisionQuality.Stage = .quality,
        duration: Double? = 4, coverage: TranscriptionWordTimingCoverage = .complete,
        overlappingTimes: Bool = false, groupWords: Bool = false, language: String? = "en", clean: Bool = true,
        anchorScore: Double = 0.96, replacement: (index: Int, score: Double)? = nil, hasWindows: Bool = true,
        completion: Bool = false
    ) -> TranscriptRevisionQuality {
        var spoken = candidate.split(whereSeparator: \.isWhitespace).map(String.init)
        if groupWords {
            let firstWords = spoken.prefix(2).joined(separator: " ")
            spoken.replaceSubrange(0..<2, with: [firstWords])
        }
        let words = spoken.enumerated().map { index, word in
            let start = overlappingTimes ? 0 : Double(index) * 0.2
            let score = replacement.flatMap { $0.index == index ? $0.score : nil } ?? anchorScore
            return TranscriptionWord(word: word, start: start, end: start + 0.18, confidence: score)
        }
        let result = DetailedTranscriptionResult(text: candidate, words: words, language: language,
                                                 wordTimingCoverage: coverage)
        return TranscriptRevisionQuality.evaluateRecording(
            stage: stage, saved: saved, candidate: candidate, result: result, candidateIsClean: clean,
            verifiedExcerptDuration: duration, corroboratedFullReading: proof,
            completesAgreedTiming: completion,
            excerptWindows: hasWindows && duration != nil
                ? Array(repeating: 0.0..<4.0, count: saved.split(whereSeparator: \.isWhitespace).count) : nil)
    }

    private func assertKept(_ saved: String, _ candidate: String, file: StaticString = #filePath, line: UInt = #line) {
        assertRevision(saved, candidate, accept: false, file: file, line: line)
    }

    private func assertAccepted(_ saved: String, _ candidate: String, file: StaticString = #filePath, line: UInt = #line) {
        assertRevision(saved, candidate, accept: true, file: file, line: line)
    }

    private func assertRevision(
        _ saved: String, _ candidate: String, accept: Bool,
        changedWord: (text: String, score: Double)? = nil, confidence: Double = 0.95,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let words = candidate.split(whereSeparator: \.isWhitespace).map(String.init)
        var unchangedScore = confidence
        if let changedWord {
            XCTAssertEqual(words.filter { $0 == changedWord.text }.count, 1, file: file, line: line)
            unchangedScore = (confidence * Double(words.count) - changedWord.score) / Double(words.count - 1)
        }
        let evidence: [(String, Double?)] = words.map { word in
            if let changedWord, word == changedWord.text { return (word, changedWord.score) }
            return (word, unchangedScore)
        }
        for stage in [TranscriptRevisionQuality.Stage.quality, .context] {
            let decision = TranscriptRevisionQuality.evaluate(
                stage: stage, saved: saved, candidate: candidate, confidence: confidence,
                candidateIsClean: true, wordEvidence: evidence
            )
            XCTAssertEqual(decision.accept, accept, decision.diagnostic, file: file, line: line)
        }
    }
}
