import App
import Foundation
import Shared
import SwiftUI

struct CompanionSpeakerView: View {
    @ObservedObject var model: CompanionWorkspaceModel
    @ObservedObject var playback: TranscriptAudioPlayback
    let dismiss: () -> Void
    @State private var editingJob: String?
    @State private var editingSpeaker: String?
    @State private var name = ""
    @State private var editingWords: CompanionTurnReference?
    @State private var words = ""
    @State private var linking: CompanionTurnReference?
    @State private var sharedName = ""
    @State private var reviewPlaybackRequest: TranscriptAudioRequest?

    private var isRecordingReview: Bool {
        if case .recording = model.editingScope { return true }
        return false
    }

    private var presentations: [CompanionSpeakerPresentation] {
        guard let selected = model.selectedJobID, linking == nil else { return model.presentations }
        return model.presentations.filter { $0.jobID == selected }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(isRecordingReview ? "Review wording" : "Edit transcript").font(.title2.weight(.semibold))
                Spacer()
                Button("Done") { stopReviewPlayback(); dismiss() }
            }
            if !model.isLocalWordingEditor {
                Text("Play the original turn to check its words. To keep a suggestion as shown, choose Edit words, then Save wording.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if case .history = model.editingScope {
                Text("Suggestions held back from the conversation are marked for review. Saving applies to the words you select.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let message = model.message { Text(message).font(.caption).foregroundStyle(.secondary) }
            if let message = model.playbackMessage { Text(message).font(.caption).foregroundStyle(Color.retraceWarning) }
            if model.editingScope != nil, linking != nil {
                HStack {
                    TextField("Name for the linked voices", text: $sharedName).textFieldStyle(.roundedBorder)
                    Button("Cancel link") { linking = nil; sharedName = "" }
                }
                Text("Choose the other tracked voice below.").font(.caption).foregroundStyle(.secondary)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    if let review = model.localWordingReview {
                        localWordingCard(review)
                    }
                    ForEach(presentations, id: \.jobID) { recording($0) }
                    if model.isLoading || (model.isSaving && presentations.isEmpty) {
                        ProgressView("Checking saved wordings…").controlSize(.small)
                    } else if presentations.isEmpty && model.localWordingReview == nil && model.message == nil {
                        Text(isRecordingReview ? "There are no wordings to review for this recording." :
                                "There are no wordings to review in this interval.")
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }.padding(20).frame(width: 720, height: 620)
            .onChange(of: model.savedRevision) { _ in resetEditorFields() }
            .onChange(of: model.localWordingReview?.id) { _ in stopReviewPlayback() }
            .onDisappear { stopReviewPlayback(); resetEditorFields() }
            .task(id: model.localWordingReview?.id) {
                guard model.localWordingReview != nil else { return }
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                    model.discardStaleLocalWordingReview()
                }
            }
    }

    private func localWordingCard(_ review: LocalWordingReview) -> some View {
        let comparison = LocalWordingComparison(original: review.original, proposed: review.proposed)
        let request = TranscriptAudioRequest(transcription: review.recording)
        let selected = playback.state.request == request
        let loading = selected && playback.state.phase == .loading
        let playing = selected && playback.state.phase == .playing
        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("\(LiveSourcePresentation.name(review.recording.source)) · \(review.recording.startTime.formatted(date: .abbreviated, time: .standard))")
                    .font(.headline)
                    .foregroundStyle(.primary)
                Spacer()
                Button {
                    guard !model.isSaving, model.localWordingReview?.id == review.id else { return }
                    if loading || playing { stopReviewPlayback() }
                    else {
                        reviewPlaybackRequest = request
                        playback.toggle(request)
                    }
                } label: {
                    Label(loading ? "Cancel playback" : playing ? "Stop playback" : "Play original recording",
                          systemImage: loading || playing ? "stop.fill" : "play.fill")
                }
                .disabled(model.isSaving || !request.requiresVerifiedExcerpt || request.excerpt == nil)
                .accessibilityIdentifier("local-wording-play-original")
            }
            if selected, let message = playback.state.message {
                Text(message).font(.caption).foregroundStyle(Color.retraceWarning)
            }
            HStack(alignment: .top, spacing: 12) {
                comparisonText(review.isConfirmed ? "Original draft" : "Saved draft", comparison.original)
                comparisonText(review.isConfirmed ? "Your saved wording" : "Proposed wording", comparison.proposed)
            }
            if !review.isConfirmed {
                Text("The draft stays searchable unless you choose the new wording. Suggestions are available for up to 15 minutes after processing.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Button(review.isConfirmed ? "Undo wording" : "Use wording") {
                stopReviewPlayback()
                model.changeLocalWording(review.id)
            }
            .disabled(model.isSaving)
            .accessibilityIdentifier(review.isConfirmed ? "local-wording-undo" : "local-wording-use")
            .help(review.isConfirmed ? "Restore the original draft for this recording" : "Save this exact wording for this recording")
        }
    }

    private func comparisonText(_ label: String, _ passage: LocalWordingComparison.Passage) -> some View {
        let changedWords = passage.changedWords
        return VStack(alignment: .leading, spacing: 6) {
            Text(label).font(.subheadline.weight(.semibold))
            Text(passage.attributedText).font(.body).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                .accessibilityCustomContent(AccessibilityCustomContentKey("Words that differ"),
                    changedWords.isEmpty ? nil : Text(verbatim: changedWords.joined(separator: ", ")), importance: .high)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .padding(12)
        .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .contain)
    }

    private func stopReviewPlayback() {
        if let reviewPlaybackRequest, playback.state.request == reviewPlaybackRequest {
            playback.stop(reason: .selectionChanged)
        }
        reviewPlaybackRequest = nil
    }

    private func recording(_ presentation: CompanionSpeakerPresentation) -> some View {
        let source = presentation.enhancement.sourceIdentity
        let started = source.approximateOrigin.addingTimeInterval(Double(source.startSample) / Double(source.sampleRate))
        let held = model.heldJobIDs.contains(presentation.jobID)
        return VStack(alignment: .leading, spacing: 9) {
            Text("\(presentation.enhancement.captureTrack.displayName) · \(started.formatted(date: .abbreviated, time: .standard))")
                .font(.headline)
            if held {
                Text("Suggested wording held for review").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            }
            if !presentation.firstPassText.isEmpty {
                DisclosureGroup("Original saved draft") {
                    Text(presentation.firstPassText).textSelection(.enabled)
                    Text("The full draft may include speech after the words shown here.")
                        .font(.caption).foregroundStyle(.secondary)
                }.font(.callout)
            }
            if !presentation.pendingWording.isEmpty {
                DisclosureGroup("Suggestions awaiting alignment with an edit") {
                    ForEach(Array(presentation.pendingWording.enumerated()), id: \.offset) { _, idea in
                        Text(idea.text).font(.caption).textSelection(.enabled)
                    }
                }
            }
            if presentation.enhancement.turns.isEmpty {
                Text(presentation.enhancement.enhancedText).textSelection(.enabled)
                Text("Recording-level wording").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(Array(presentation.enhancement.turns.enumerated()), id: \.offset) { index, turn in
                speakerTurn(turn, at: index, in: presentation)
            }
        }
    }

    private func speakerTurn(_ turn: CompanionSpeakerTurn, at index: Int, in presentation: CompanionSpeakerPresentation) -> some View {
        let correction = presentation.corrections.first { $0.speakerID == turn.speakerID }
        let matched = TranscriptPreparation.automaticSpeakerName(turn, in: presentation)
        let linked = presentation.linkedVoices[turn.speakerID]
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(presentation.manualName(for: turn) ?? matched ?? turn.anonymousDisplayLabel).font(.callout.weight(.semibold))
                Text(correction?.displayName == nil ?
                    (linked?.displayName != nil ? "Linked by you" : matched != nil ? "Voice match" : turn.speakerStatus == .suggested ? "Suggested: \(turn.candidateName ?? "unconfirmed")" : turn.speakerStatus.rawValue.capitalized) : "Manual name")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                if let reference = model.playableReference(presentation, index: index) {
                    let playing = model.playingTurn == reference
                    let loading = model.loadingTurn == reference
                    Button {
                        model.toggleEditorPlayback(reference)
                    } label: {
                        Label(loading ? "Cancel playback" : playing ? "Stop playback" : "Play original turn",
                              systemImage: playing || loading ? "stop.fill" : "play.fill")
                    }
                    .controlSize(.small)
                    .disabled(model.isSaving)
                    .accessibilityIdentifier("speaker-review-play-\(presentation.jobID)-\(index)")
                }
                Button("Name") { editingJob = presentation.jobID; editingSpeaker = turn.speakerID; name = correction?.displayName ?? "" }
                    .disabled(model.isSaving)
                if correction?.displayName != nil {
                    Button("Undo name") { model.correct(presentation, speakerID: turn.speakerID, name: nil) }.disabled(model.isSaving)
                }
            }
            if presentation.turnReferences.indices.contains(index) {
                let reference = presentation.turnReferences[index]
                if presentation.supportsTurnEdits, turn.continuitySpeakerID != nil {
                    voiceLinks(turn, reference: reference, in: presentation)
                }
                turnWording(turn, reference: reference, in: presentation)
            } else { Text(turn.text).textSelection(.enabled) }
            if editingJob == presentation.jobID, editingSpeaker == turn.speakerID {
                HStack {
                    TextField("Name for this recording", text: $name).textFieldStyle(.roundedBorder)
                    Button("Save") { model.correct(presentation, speakerID: turn.speakerID, name: name) }
                        .disabled(model.isSaving || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("Cancel") { editingJob = nil; editingSpeaker = nil }.disabled(model.isSaving)
                }
            }
        }.padding(10).background(Color.secondary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
    }

    private func turnWording(_ turn: CompanionSpeakerTurn, reference: CompanionTurnReference,
                             in presentation: CompanionSpeakerPresentation) -> some View {
        let edited = presentation.wordingRevisions[reference.turnIndex] != nil
        let editIssue = model.wordingEditIssue(for: reference)
        return VStack(alignment: .leading, spacing: 5) {
            if edited {
                Text("Your saved wording").font(.caption).foregroundStyle(.secondary)
            } else if isRecordingReview && !model.heldJobIDs.contains(presentation.jobID) {
                Text("Current refined wording").font(.caption).foregroundStyle(.secondary)
            }
            if editingWords == reference {
                let inputIssue = CompanionWorkspaceModel.wordingInputIssue(words)
                TextField("Words spoken", text: $words, axis: .vertical).textFieldStyle(.roundedBorder)
                if let issue = editIssue ?? inputIssue {
                    Text(issue.message).font(.caption).foregroundStyle(Color.retraceWarning)
                }
                HStack {
                    Button("Save wording") { model.correctWords(reference, text: words) }
                        .disabled(model.isSaving || editIssue != nil || inputIssue != nil)
                        .help("The saved wording stays in this review and can be undone.")
                    Button("Cancel") { editingWords = nil; words = "" }.disabled(model.isSaving)
                }.controlSize(.small)
            } else {
                Text(turn.text).textSelection(.enabled)
                HStack {
                    if let editIssue {
                        Text(editIssue.message).font(.caption).foregroundStyle(.secondary)
                    } else {
                        Button("Edit words") { editingWords = reference; words = turn.text }.disabled(model.isSaving)
                    }
                    if edited {
                        Button("Undo wording edit") { model.correctWords(reference, text: nil) }.disabled(model.isSaving)
                    }
                }.controlSize(.small)
            }
        }
    }

    private func voiceLinks(_ turn: CompanionSpeakerTurn, reference: CompanionTurnReference,
                            in presentation: CompanionSpeakerPresentation) -> some View {
        HStack {
            if let linking {
                Button("Same speaker as selected voice") {
                    model.changeVoiceLink(linking, change: .link(with: reference, displayName: sharedName))
                }.disabled(model.isSaving || linking == reference || sharedName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } else if !isRecordingReview && model.presentations.count > 1 {
                Button("Link this voice across recordings") { linking = reference; sharedName = presentation.manualName(for: turn) ?? "" }
                    .disabled(model.isSaving)
            }
            if let links = presentation.linkedVoices[turn.speakerID]?.links, !links.isEmpty {
                Menu("Undo voice link") {
                    ForEach(links, id: \.id) { link in
                        Button(link.otherLabel) { model.changeVoiceLink(reference, change: .unlink(id: link.id)) }
                    }
                }.disabled(model.isSaving)
            }
        }.controlSize(.small)
    }

    private func resetEditorFields() {
        editingJob = nil; editingSpeaker = nil; name = ""; editingWords = nil; words = ""; linking = nil; sharedName = ""
    }
}

struct LocalWordingComparison {
    struct Passage {
        let text: String
        fileprivate let changedRanges: [Range<String.Index>]

        var changedWords: [String] { changedRanges.map { String(text[$0]) } }

        var attributedText: AttributedString {
            var result = AttributedString()
            var start = text.startIndex
            for range in changedRanges {
                result.append(AttributedString(String(text[start..<range.lowerBound])))
                var word = AttributedString(String(text[range]))
                word.swiftUI.underlineStyle = .single
                result.append(word)
                start = range.upperBound
            }
            result.append(AttributedString(String(text[start...])))
            return result
        }
    }

    let original: Passage
    let proposed: Passage

    init(original: String, proposed: String) {
        let ranges = Self.changedRanges(original, proposed)
        self.original = Passage(text: original, changedRanges: ranges?.original ?? [])
        self.proposed = Passage(text: proposed, changedRanges: ranges?.proposed ?? [])
    }

    private struct Word {
        let value: String
        let range: Range<String.Index>
    }

    private static func words(_ text: String) -> [Word] {
        var words = [Word]()
        // Sentence punctuation and capitalisation may change when preview windows are joined.
        text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: [.byWords, .substringNotRequired]) {
            _, range, _, _ in
            words.append(Word(value: text[range].lowercased(), range: range))
        }
        return words
    }

    private static func changedRanges(_ original: String, _ proposed: String)
        -> (original: [Range<String.Index>], proposed: [Range<String.Index>])? {
        guard original.utf8.count <= 4_096, proposed.utf8.count <= 4_096 else { return nil }
        let left = words(original), right = words(proposed)
        // The local writer only offers substitutions. A moved or missing
        // token has no reliable partner and stays plain. Keep view refreshes linear.
        guard left.count == right.count, (3...256).contains(left.count) else { return nil }
        let changed = left.indices.filter { left[$0].value != right[$0].value }
        guard let first = changed.first, let last = changed.last, left.count - changed.count >= 2,
              last - first < 2 else { return nil }
        let oldWords = Set(left.map(\.value)), newWords = Set(right.map(\.value))
        guard changed.allSatisfy({ !newWords.contains(left[$0].value) && !oldWords.contains(right[$0].value) }) else {
            return nil
        }
        return (changed.map { left[$0].range }, changed.map { right[$0].range })
    }
}
