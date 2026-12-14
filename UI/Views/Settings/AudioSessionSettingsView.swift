import App
import Capture
import Shared
import SwiftUI

/// Reads and updates the same owned configuration used by native MCP commands.
/// Opening Settings does not start capture or request a system-audio permission.
struct AudioSessionSettingsView: View {
    private let session: @Sendable () async throws -> AudioSessionOwner
    private let readMeetingConsent: @Sendable () async -> Bool
    private let writeMeetingConsent: @Sendable (Bool) async throws -> Void
    private let readMicrophoneInputs: (@Sendable () async -> MicrophoneInputPreference.AvailableInputs)?
    @AppStorage(AudioBlankStoragePolicy.enabledSinceKey, store: UserDefaults(suiteName: "io.retrace.app")) private var blankStorageSince: Double = 0
    @State private var meetingConsent: Bool?
    @State private var refreshID = UUID()
    @State private var snapshot: AudioSessionSnapshot?
    @State private var busy = false
    @State private var message: String?
    @State private var microphoneInputs: MicrophoneInputPreference.AvailableInputs?
    @State private var preferredInputUID: String?

    init(coordinator: AppCoordinator) {
        session = { try await coordinator.audioSession() }
        readMeetingConsent = { await coordinator.meetingAudioConsent() }
        writeMeetingConsent = { try await coordinator.setMeetingAudioConsent($0) }
        readMicrophoneInputs = { await MicrophoneInputPreference.availableInputs() }
    }

    #if DEBUG
    /// Native fixture boundary: no AppCoordinator or capture owner is constructed.
    init(session: @escaping @Sendable () async throws -> AudioSessionOwner,
         readMeetingConsent: @escaping @Sendable () async -> Bool = { false },
         writeMeetingConsent: @escaping @Sendable (Bool) async throws -> Void = { _ in throw AudioSessionError.closed }) {
        self.session = session
        self.readMeetingConsent = readMeetingConsent
        self.writeMeetingConsent = writeMeetingConsent
        readMicrophoneInputs = nil
    }
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Audio sources", systemImage: "mic").font(.headline)
            Toggle("Record microphone", isOn: Binding(
                get: { snapshot?.configured?.microphoneEnabled ?? false },
                set: { update(microphone: $0, systemAudio: snapshot?.configured?.systemAudioEnabled ?? false) }))
                .disabled(busy || snapshot?.configured == nil)
            Text("Microphone recording supplies transcripts, dictation and spoken markers while recording is active.")
                .font(.caption).foregroundStyle(.secondary)
            if let snapshot {
                Text("Microphone: \(label(snapshot.runtime.microphone.state)) · Session: \(label(snapshot.phase))")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let microphoneInputs { microphonePicker(microphoneInputs) }
            Divider()
            Toggle("Record Mac audio", isOn: Binding(
                get: { snapshot?.configured?.systemAudioEnabled ?? false },
                set: { update(microphone: snapshot?.configured?.microphoneEnabled ?? false, systemAudio: $0) }))
                .disabled(busy || snapshot?.configured == nil)
            Text("Records permitted app audio, including calls heard through headphones. An open microphone can still hear sound from room speakers.")
                .font(.caption).foregroundStyle(.secondary)
            if let status = snapshot?.runtime.systemAudio {
                Text("Mac audio · \(label(status.state))").font(.caption).foregroundStyle(.secondary)
                if status.state == .blockedByPolicy {
                    Text("Your recording exclusions prevent Mac audio capture while an excluded source cannot be isolated.")
                        .font(.caption).foregroundStyle(Color.retraceWarning)
                } else if status.state == .permissionDenied {
                    Button("Open Mac audio permissions", action: SystemSettingsOpener.openScreenRecordingSettings)
                        .controlSize(.small)
                }
            }
            Toggle("Allow Mac audio during meetings", isOn: Binding(
                get: { meetingConsent ?? false }, set: updateMeetingConsent))
                .disabled(busy || meetingConsent == nil)
            Text("Enable when you have permission to record the other side of calls. This also covers headphones when Mac audio is on. Your recording exclusions still apply.")
                .font(.caption).foregroundStyle(.secondary)
            Divider()
            Toggle("Share disk space for new digitally blank recordings", isOn: Binding(
                get: { blankStorageSince > 0 }, set: { blankStorageSince = $0 ? Date().timeIntervalSince1970 : 0 }))
            Text("Identical silent recordings can share storage on APFS. Each one keeps its time, playback and markers.")
                .font(.caption).foregroundStyle(.secondary)
            if busy { ProgressView().controlSize(.small) }
            if let message { Text(message).font(.caption).foregroundStyle(.secondary) }
            if snapshot == nil { Button("Retry") { Task { await refresh() } }.disabled(busy) }
        }
        .padding(18).background(Color.secondary.opacity(0.04), in: RoundedRectangle(cornerRadius: 14))
        .task {
            repeat {
                if !busy { await refresh() }
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
            } while !Task.isCancelled
        }
    }

    private func microphonePicker(_ inputs: MicrophoneInputPreference.AvailableInputs) -> some View {
        let defaultName = inputs.devices.first(where: { $0.id == inputs.defaultUID })?.name
        let missing = preferredInputUID.map { uid in !inputs.devices.contains(where: { $0.id == uid }) } == true
        return VStack(alignment: .leading, spacing: 5) {
            Picker("Microphone input", selection: Binding(get: { preferredInputUID }, set: { uid in
                preferredInputUID = uid
                MicrophoneInputPreference.select(uid)
            })) {
                Text(defaultName.map { "System default (\($0))" } ?? "System default").tag(nil as String?)
                ForEach(inputs.devices) { input in Text(input.name).tag(Optional(input.id)) }
                if missing { Text("Selected microphone unavailable").tag(preferredInputUID) }
            }
            .accessibilityIdentifier("settings-microphone-input")
            Text(missing
                 ? "Reconnect the selected microphone or choose another input to resume recording."
                 : "This choice applies only to Retrace. You can change it while recording.")
                .font(.caption).foregroundStyle(missing ? Color.retraceWarning : .secondary)
            if snapshot?.runtime.microphone.state == .failed {
                Text("If the input remains unavailable after you choose it, pause and resume recording.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @MainActor private func refresh() async {
        let id = UUID()
        refreshID = id
        let readInputs = readMicrophoneInputs
        async let inputs = readInputs?()
        let consent = await readMeetingConsent()
        guard !Task.isCancelled, id == refreshID else { return }
        meetingConsent = consent
        if let available = await inputs, !Task.isCancelled, id == refreshID {
            microphoneInputs = available
            preferredInputUID = MicrophoneInputPreference.selectedUID
        }
        do {
            let value = try await session().snapshot()
            guard !Task.isCancelled, id == refreshID else { return }
            snapshot = value
        } catch {
            if !Task.isCancelled, id == refreshID { message = "Audio settings could not be read." }
        }
    }

    @MainActor private func update(microphone: Bool, systemAudio: Bool) {
        guard !busy, let configured = snapshot?.configured else { return }
        refreshID = UUID()
        busy = true; message = nil
        Task { @MainActor in
            defer { busy = false }
            do {
                _ = try await session().update(.init(expectedRevision: configured.revision,
                    microphoneEnabled: microphone, systemAudioEnabled: systemAudio))
                await refresh()
                message = snapshot?.phase == .degraded
                    ? "Setting saved. Check each source's capture status."
                    : "Audio setting saved."
            } catch AudioSessionError.systemAudioPolicyUnavailable {
                await refresh()
                message = "Mac audio could not be enabled under the current recording exclusions."
            } catch {
                await refresh()
                message = "Audio settings changed or could not be saved. Review the current values and try again."
            }
        }
    }

    @MainActor private func updateMeetingConsent(_ granted: Bool) {
        guard !busy, meetingConsent != nil else { return }
        refreshID = UUID()
        busy = true
        message = nil
        Task { @MainActor in
            defer { busy = false }
            do {
                try await writeMeetingConsent(granted)
                await refresh()
                message = meetingConsent == granted
                    ? "Meeting audio preference saved." : "Meeting audio preference changed. Check the current setting."
            } catch {
                await refresh()
                message = "Could not apply the meeting audio preference. Check the current setting."
            }
        }
    }

    private func label(_ state: AudioSourceRuntimeState) -> String {
        switch state {
        case .disabled: "Off"
        case .paused: "Paused"
        case .running: "Recording"
        case .mutedForMeeting: "Muted during meeting"
        case .permissionDenied: "Permission required"
        case .unavailable: "Input unavailable"
        case .failed: "Capture failed"
        case .blockedByPolicy: "Withheld by privacy settings"
        }
    }
    private func label(_ phase: AudioSessionPhase) -> String {
        switch phase {
        case .paused: "Paused"
        case .starting: "Starting"
        case .running: "Active"
        case .reconfiguring: "Updating"
        case .degraded: "Degraded"
        case .stopping: "Stopping"
        case .closed: "Closed"
        }
    }
}
