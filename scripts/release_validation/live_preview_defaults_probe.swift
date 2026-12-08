import Foundation

// Run the frozen production selector against the sealed model, using only process-local settings.
let arguments = CommandLine.arguments
let model = URL(fileURLWithPath: arguments[1])
let configured = URL(fileURLWithPath: arguments[2])
let defaults = UserDefaults(suiteName: "io.retrace.release-validation.\(UUID().uuidString)")!
typealias Selector = LivePreviewDecoderSelection
guard defaults.object(forKey: Selector.metalTrialKey) == nil,
      defaults.object(forKey: Selector.localModelKey) == nil else { exit(2) }
if arguments[3] == "explicitCPU" {
    defaults.register(defaults: [Selector.metalTrialKey: false])
}
#if CAN_SELECT_BUNDLED_MODEL
let selection = Selector.read(from: defaults, configuredPath: configured.path, includedModel: model)
#else
let selection = Selector.read(from: defaults, configuredPath: configured.path)
#endif
let result = [
    "requestsMetal": selection.requestsMetal,
    "selectedIncludedModel": selection.modelURL == model,
    "selectedConfiguredModel": selection.modelURL == configured,
]
FileHandle.standardOutput.write(try JSONEncoder().encode(result))
