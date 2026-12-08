import App
import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct LivePreviewDecoderSettingsView: View {
    let coordinator: AppCoordinator
    @AppStorage(WindowedRecordingExcerpts.preferenceKey, store: .standard) private var saveExcerpts = true
    @State private var changingExcerpts = false
    @State private var selection: LivePreviewDecoderSelection?
    @State private var runtime: LivePreviewDecoderRuntime?
    @State private var choosingModel = false
    @State private var applying = false
    @State private var spellingEnabled = false
    @State private var spellingEndpoint = ""
    @State private var spellingError: String?
    @State private var applyingSpelling = false
    @State private var inputError: String?
    @State private var refreshID = UUID()
    private var metalEnabled: Bool { selection?.requestsMetal == true }
    private var modelChoice: String { selection?.modelChoice ?? "" }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("Save searchable preview words", isOn: Binding(
                get: { saveExcerpts }, set: { enabled in
                    changingExcerpts = true
                    Task { @MainActor in
                        await coordinator.setWindowedSavedExcerptsEnabled(enabled)
                        changingExcerpts = false
                    }
                }))
                .disabled(changingExcerpts)
            Text("While Live is on, Retrace can save a short draft with each new recording. Search opens the whole recording. Full transcription continues in the background.")
                .font(.caption).foregroundStyle(.secondary)
            Toggle("Use Metal for local previews", isOn: Binding(
                get: { metalEnabled }, set: { enabled in
                    chooseDecoder(metal: enabled, model: modelChoice)
                }))
                .disabled(applying || selection == nil)
            Text("Live uses Apple Speech when available. These settings apply to the local Whisper fallback.")
                .font(.caption).foregroundStyle(.secondary)
            if selection != nil, LivePreviewDecoderSelection.includedModelURL != nil,
               !metalEnabled || modelChoice != LivePreviewDecoderSelection.includedModelChoice {
                Button("Use included fast preview model") {
                    chooseDecoder(metal: true, model: LivePreviewDecoderSelection.includedModelChoice)
                }
                .disabled(applying)
                .help("Use the included on-device model for draft words when Apple Speech is unavailable.")
            }
            if let selection {
                Text("Configured fallback · \(selection.requestsMetal ? "Metal requested" : "CPU") · \(selection.modelURL.lastPathComponent)")
                    .help(selection.modelURL.path)
                if selection.selectedFileUnavailable {
                    Text("The selected model is unavailable. Retrace has selected the configured Whisper model.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if !selection.modelIsReadable {
                    Text("The fallback model is unavailable on disk.").font(.caption).foregroundStyle(.secondary)
                }
            }
            if let runtime {
                Text("\(runtimeLabel(runtime.state)) · \(runtime.requestsMetal ? "Metal requested" : "CPU") · \(runtime.modelURL.lastPathComponent)")
                    .font(.caption).help(runtime.modelURL.path)
                if let replaced = runtime.replacedModelURL {
                    Text("\(replaced.lastPathComponent) could not be loaded. This session selected \(runtime.modelURL.lastPathComponent).")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if metalEnabled {
                HStack {
                    Button("Choose local model…") { choosingModel = true }
                    if !modelChoice.isEmpty {
                        Button("Use configured model") { chooseDecoder(metal: true, model: "") }
                    }
                }
                .disabled(applying)
                Text("Choose an existing whisper.cpp GGML file (.bin) for live drafts. Whisper can use CPU if Metal is unavailable.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Divider()
            Toggle("Use Outlook and Teams spelling hints", isOn: Binding(
                get: { spellingEnabled }, set: { applySpelling($0) }))
                .disabled(applyingSpelling)
            Text("Local Whisper previews can use recent names and terms from FuseIntel. Only the time window and sources are sent. Terms expire after 15 minutes.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                TextField("FuseIntel MCP address", text: $spellingEndpoint)
                    .accessibilityLabel("FuseIntel MCP address")
                    .onSubmit { if spellingEnabled { applySpelling(true) } }
                if spellingEnabled {
                    Button("Apply address") { applySpelling(true) }.disabled(applyingSpelling)
                }
            }
            if let spellingError { Text(spellingError).font(.caption).foregroundStyle(.secondary) }
            if applying { ProgressView("Applying to local previews…").controlSize(.small) }
            if let inputError { Text(inputError).font(.caption).foregroundStyle(.secondary) }
        }
        .task {
            let spelling = await coordinator.liveSpellingSettings()
            spellingEndpoint = spelling.endpoint
            spellingEnabled = spelling.enabled
            await refresh()
            while !Task.isCancelled {
                runtime = await coordinator.windowedDecoderStatus()
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await refresh() }
        }
        .fileImporter(isPresented: $choosingModel, allowedContentTypes: [UTType(filenameExtension: "bin") ?? .data]) { result in
            guard case .success(let url) = result else { return }
            Task { @MainActor in
                guard metalEnabled, !applying else { return }
                applying = true
                guard await Task.detached(priority: .utility, operation: { LivePreviewDecoderSelection.isLocalModel(url) }).value else {
                    inputError = "Choose a readable GGML .bin file on local storage."
                    applying = false
                    return
                }
                chooseDecoder(metal: true, model: url.path)
            }
        }
    }

    @MainActor private func applySpelling(_ enabled: Bool) {
        guard !applyingSpelling else { return }
        applyingSpelling = true
        spellingError = nil
        let address = spellingEndpoint
        Task { @MainActor in
            defer { applyingSpelling = false }
            do {
                let result = try await coordinator.setLiveSpellingHints(enabled: enabled, endpoint: address)
                spellingEnabled = result.enabled
                spellingEndpoint = result.endpoint
            } catch {
                spellingError = "Use a local or private Tailscale HTTPS address ending in /mcp."
            }
        }
    }

    @MainActor private func refresh() async {
        let id = UUID()
        refreshID = id
        let value = await Task.detached(priority: .utility) { LivePreviewDecoderSelection.current() }.value
        guard !Task.isCancelled, id == refreshID else { return }
        selection = value
    }

    private func runtimeLabel(_ state: LivePreviewDecoderRuntime.State) -> String {
        switch state {
        case .selected: "Selected for local preview"
        case .decoded: "Last used for local preview"
        case .unavailable: "Local decoder failed to load"
        }
    }

    @MainActor private func chooseDecoder(metal: Bool, model: String) {
        UserDefaults.standard.set(model, forKey: LivePreviewDecoderSelection.localModelKey)
        UserDefaults.standard.set(metal, forKey: LivePreviewDecoderSelection.metalTrialKey)
        refreshID = UUID()
        inputError = nil
        applying = true
        Task { @MainActor in
            await coordinator.reloadWindowedPreviewDecoder()
            await refresh()
            applying = false
        }
    }
}
