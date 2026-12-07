import App
import Database
import Shared
import SwiftUI

/// Capture stops on the first click. Only the two labelled choices below decide the saved interval.
struct AudioPrivacyReviewButton: View {
    let coordinator: AppCoordinator
    @AppStorage("audioPrivacyReviewEnabled", store: UserDefaults(suiteName: "io.retrace.app"))
    private var enabled = false
    @State private var progress: AudioPrivacyProgress?
    @State private var reviewing = false
    @State private var working = false
    @State private var message: String?

    var body: some View {
        Group {
            if enabled || progress?.interval.state == .held {
                Button {
                    if progress?.interval.state == .held {
                        reviewing = true
                    } else {
                        let mark = AudioPrivacyInstant.now(), click = mark?.date ?? Date()
                        reviewing = true
                        run { progress = try await coordinator.pauseForAudioReview(clickedAt: click, clock: mark) }
                    }
                } label: {
                    Label(progress?.interval.state == .held ? "Review paused audio" : "Pause & review", systemImage: "hand.raised")
                }
                .disabled(working)
                .help("Pause capture and review the last five minutes of audio")
            }
            if progress?.interval.state == .deletedInterval {
                Button("Erasure status") { reviewing = true }
            }
        }
        .popover(isPresented: $reviewing) { reviewContent }
        .task(id: enabled) { progress = try? await coordinator.audioPrivacyStatus() }
        .onReceive(NotificationCenter.default.publisher(for: .retraceAudioPrivacyChanged)) { _ in
            Task { progress = try? await coordinator.audioPrivacyStatus() }
        }
    }

    @ViewBuilder private var reviewContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let value = progress, value.interval.state == .held {
                Text("Review paused audio").font(.headline)
                Text("\(value.interval.start.formatted(date: .abbreviated, time: .standard)) – \(value.interval.clickedAt.formatted(date: .omitted, time: .standard))")
                Text("Microphone and Mac audio in this interval are hidden. Keeping them restores the saved recordings. Capture stays paused.")
                HStack {
                    Button("Keep recordings") {
                        run { try await coordinator.cancelAudioReview(id: value.interval.id)
                            progress = try await coordinator.audioPrivacyStatus(); reviewing = false }
                    }
                    Button("Erase these five minutes", role: .destructive) {
                        run { progress = try await coordinator.confirmAudioErasure(id: value.interval.id) }
                    }
                }.disabled(working)
            } else if let value = progress, value.interval.state == .deletedInterval {
                Text("Audio erasure").font(.headline)
                Text(value.localCleanupComplete ? "Local cleanup complete" : "Local cleanup pending")
                if value.transcriptPagesClean { Text("Confirmed transcript rows and their search index were cleaned up.") }
                if value.remainingMediaPaths > 0 {
                    Text("\(value.remainingMediaPaths) audio file references still need verification.")
                }
                Text(value.remoteReceived ? "Companion Mac confirmed erasure" : "Remote deletion pending")
                Button("Refresh") { run { progress = try await coordinator.audioPrivacyStatus() } }
            } else if working {
                ProgressView("Pausing capture…")
            }
            if let message { Text(message).foregroundStyle(.secondary) }
        }
        .font(.callout).padding(16).frame(width: 345, alignment: .leading)
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard !working else { return }
        working = true; message = nil
        Task { @MainActor in
            defer { working = false }
            do { try await action() }
            catch {
                progress = try? await coordinator.audioPrivacyStatus()
                message = "Retrace could not finish this step. Check the current status and retry."
            }
        }
    }
}
