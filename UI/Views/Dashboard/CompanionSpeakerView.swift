import App
import Shared
import SwiftUI

struct CompanionSpeakerView: View {
    @ObservedObject var model: CompanionWorkspaceModel
    let selected: CompanionSpeakerPresentation?
    let dismiss: () -> Void
    @State private var editingJob: String?
    @State private var editingSpeaker: String?
    @State private var name = ""
    @State private var editingWords: CompanionTurnReference?
    @State private var words = ""
    @State private var linking: CompanionTurnReference?
    @State private var sharedName = ""

    private var presentations: [CompanionSpeakerPresentation] {
        guard let selected else { return model.presentations }
        guard let current = model.selectedPresentation, current.jobID == selected.jobID else { return [] }
        guard linking != nil else { return [current] }
        return [current] + model.presentations.filter { $0.jobID != current.jobID }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack { Text("Edit transcript").font(.title2.weight(.semibold)); Spacer(); Button("Done", action: dismiss) }
            Text("You can correct the wording or name a speaker. Your edits stay with this part of the recording.")
                .font(.callout).foregroundStyle(.secondary)
            Text(model.title).font(.caption).foregroundStyle(.secondary)
            if let message = model.message { Text(message).font(.caption).foregroundStyle(.secondary) }
            if linking != nil {
                HStack {
                    TextField("Name for the linked voices", text: $sharedName).textFieldStyle(.roundedBorder)
                    Button("Cancel link") { linking = nil; sharedName = "" }
                }
                Text("Choose the other tracked voice below.").font(.caption).foregroundStyle(.secondary)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    ForEach(presentations, id: \.jobID) { presentation in
                        VStack(alignment: .leading, spacing: 9) {
                            let source = presentation.enhancement.sourceIdentity
                            Text("\(presentation.enhancement.captureTrack.displayName) · \(source.approximateOrigin.addingTimeInterval(Double(source.startSample) / Double(source.sampleRate)).formatted(date: .abbreviated, time: .standard))")
                                .font(.headline)
                            if !presentation.firstPassText.isEmpty,
                               presentation.enhancement.enhancedText != presentation.firstPassText {
                                DisclosureGroup("Compare with the original draft") {
                                    Text(presentation.firstPassText).textSelection(.enabled)
                                    Text("This editor includes suggested wording that may have been kept out of the conversation.")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            if !presentation.pendingWording.isEmpty {
                                DisclosureGroup("Wording awaiting alignment around an edit") {
                                    ForEach(Array(presentation.pendingWording.enumerated()), id: \.offset) { _, idea in
                                        Text(idea.text).font(.caption).textSelection(.enabled)
                                    }
                                }
                            }
                            ForEach(Array(presentation.enhancement.turns.enumerated()), id: \.offset) { index, turn in
                                let correction = presentation.corrections.first { $0.speakerID == turn.speakerID }
                                let matched = TranscriptPreparation.automaticSpeakerName(turn, in: presentation)
                                let linked = presentation.linkedVoices[turn.speakerID]
                                VStack(alignment: .leading, spacing: 5) {
                                    HStack {
                                        Text(presentation.manualName(for: turn) ?? matched ?? turn.anonymousDisplayLabel).font(.callout.weight(.semibold))
                                        Text(correction?.displayName == nil ?
                                            (linked?.displayName != nil ? "Linked by you" : matched != nil ? "Voice match" : turn.speakerStatus == .suggested ? "Suggested: \(turn.candidateName ?? "unconfirmed")" : turn.speakerStatus.rawValue.capitalized) : "Manual name")
                                            .font(.caption).foregroundStyle(.secondary)
                                        Spacer()
                                        Button("Name") { editingJob = presentation.jobID; editingSpeaker = turn.speakerID; name = correction?.displayName ?? "" }
                                            .disabled(model.isSaving)
                                        if correction?.displayName != nil {
                                            Button("Undo name") { model.correct(presentation, speakerID: turn.speakerID, name: nil) }.disabled(model.isSaving)
                                        }
                                    }
                                    if presentation.turnReferences.indices.contains(index) {
                                        let reference = presentation.turnReferences[index]
                                        if turn.continuitySpeakerID != nil {
                                            HStack {
                                                if let linking {
                                                    Button("Same speaker as selected voice") {
                                                        model.changeVoiceLink(linking, change: .link(with: reference, displayName: sharedName))
                                                    }.disabled(model.isSaving || linking == reference || sharedName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                                                } else {
                                                    Button("Link this voice across recordings") { linking = reference; sharedName = presentation.manualName(for: turn) ?? "" }
                                                        .disabled(model.isSaving)
                                                }
                                                if let links = linked?.links, !links.isEmpty {
                                                    Menu("Undo voice link") {
                                                        ForEach(links, id: \.id) { link in
                                                            Button(link.otherLabel) { model.changeVoiceLink(reference, change: .unlink(id: link.id)) }
                                                        }
                                                    }.disabled(model.isSaving)
                                                }
                                            }.controlSize(.small)
                                        }
                                        if editingWords == reference {
                                            TextField("Words spoken", text: $words, axis: .vertical).textFieldStyle(.roundedBorder)
                                            HStack {
                                                Button("Save wording") { model.correctWords(reference, text: words) }
                                                    .disabled(model.isSaving || words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                                                Button("Cancel") { editingWords = nil; words = "" }.disabled(model.isSaving)
                                            }
                                        } else {
                                            Text(turn.text).textSelection(.enabled)
                                            HStack {
                                                Button("Edit words") { editingWords = reference; words = turn.text }.disabled(model.isSaving)
                                                if presentation.wordingRevisions[index] != nil {
                                                    Button("Undo wording") { model.correctWords(reference, text: nil) }.disabled(model.isSaving)
                                                }
                                            }.controlSize(.small)
                                        }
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
                            DisclosureGroup("Retained first pass · full original recording") {
                                Text("The original batch may include an overlapping tail outside the enhanced interval.").font(.caption).foregroundStyle(.secondary)
                                Text(presentation.firstPassText).textSelection(.enabled)
                            }
                                .font(.callout)
                        }
                    }
                    if presentations.isEmpty { Text("No speaker enrichment is available in this interval.").foregroundStyle(.secondary) }
                }
            }
        }.padding(20).frame(width: 720, height: 620)
            .onChange(of: model.savedRevision) { _ in editingJob = nil; editingSpeaker = nil; name = ""; editingWords = nil; words = ""; linking = nil; sharedName = "" }
    }
}
