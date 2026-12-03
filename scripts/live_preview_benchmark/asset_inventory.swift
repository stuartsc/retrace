// Reads public readiness and existing permission only. No capture, authorisation or asset request.
import Foundation
import Speech

@main struct Inventory {
    static func main() async throws {
        let locale = Locale(identifier: "en-AU")
        var rows: [[String: Any]] = []
        func matches(_ locale: Locale) -> Bool { locale.identifier(.bcp47).lowercased() == "en-au" }
        func check(_ name: String, _ kind: String, _ module: any SpeechModule, _ selected: [Locale]) async {
            let status = await AssetInventory.status(forModules: [module])
            rows.append(["engine": kind, "configuration": name, "selectedLocales": selected.map { $0.identifier(.bcp47) },
                         "assetStatus": String(describing: status)])
        }

        for (name, preset) in [("progressive", SpeechTranscriber.Preset.progressiveTranscription),
            ("timeIndexedProgressive", .timeIndexedProgressiveTranscription), ("transcription", .transcription),
            ("transcriptionWithAlternatives", .transcriptionWithAlternatives),
            ("timeIndexedTranscriptionWithAlternatives", .timeIndexedTranscriptionWithAlternatives)] {
            let module = SpeechTranscriber(locale: locale, preset: preset)
            await check(name, "SpeechTranscriber", module, module.selectedLocales)
        }
        for (name, fields) in [("noAttributes", Set<SpeechTranscriber.ResultAttributeOption>()),
                         ("timed", [.audioTimeRange]), ("confidence", [.transcriptionConfidence]),
                         ("timedConfidence", [.audioTimeRange, .transcriptionConfidence])] {
            for preferFast in [false, true] {
                let module = SpeechTranscriber(locale: locale, transcriptionOptions: [],
                    reportingOptions: preferFast ? [.volatileResults, .fastResults] : [.volatileResults], attributeOptions: fields)
                await check("volatile-\(preferFast ? "fast-" : "")\(name)", "SpeechTranscriber", module, module.selectedLocales)
            }
        }
        for (name, preset) in [("progressiveShort", DictationTranscriber.Preset.progressiveShortDictation),
            ("progressiveLong", .progressiveLongDictation), ("timeIndexedLong", .timeIndexedLongDictation),
            ("short", .shortDictation), ("long", .longDictation), ("phrase", .phrase)] {
            let module = DictationTranscriber(locale: locale, preset: preset)
            await check(name, "DictationTranscriber", module, module.selectedLocales)
        }
        for (name, fields) in [("noAttributes", Set<DictationTranscriber.ResultAttributeOption>()),
                         ("timed", [.audioTimeRange]), ("confidence", [.transcriptionConfidence]),
                         ("timedConfidence", [.audioTimeRange, .transcriptionConfidence])] {
            let module = DictationTranscriber(locale: locale, contentHints: [], transcriptionOptions: [],
                                reportingOptions: [.volatileResults], attributeOptions: fields)
            await check("volatile-\(name)", "DictationTranscriber", module, module.selectedLocales)
        }
        let auth = SFSpeechRecognizer.authorizationStatus()
        let rec = SFSpeechRecognizer(locale: locale)
        let authName: String
        switch auth {
        case .authorized: authName = "authorized"
        case .denied: authName = "denied"
        case .notDetermined: authName = "notDetermined"
        case .restricted: authName = "restricted"
        @unknown default: authName = "unrecognized"
        }
        let legacyLocale = rec?.locale.identifier(.bcp47) ?? "none"
        let reserved = await AssetInventory.reservedLocales.map { $0.identifier(.bcp47) }.sorted()
        let output: [String: Any] = [
            "measuredAt": ISO8601DateFormatter().string(from: Date()),
            "appIdentity": Bundle.main.bundleIdentifier ?? "unbundled",
            "os": ProcessInfo.processInfo.operatingSystemVersionString, "requestedLocale": "en-AU",
            "exactLocaleReservedForIdentity": reserved.contains("en-AU"),
            "speechTranscriberAvailable": SpeechTranscriber.isAvailable,
            "speechExactLocaleSupported": await SpeechTranscriber.supportedLocales.contains(where: matches),
            "speechExactLocaleInInstalledList": await SpeechTranscriber.installedLocales.contains(where: matches),
            "dictationExactLocaleSupported": await DictationTranscriber.supportedLocales.contains(where: matches),
            "dictationExactLocaleInInstalledList": await DictationTranscriber.installedLocales.contains(where: matches),
            "legacy": ["authorization": authName, "recognizerLocale": legacyLocale, "serviceAvailable": rec?.isAvailable ?? false,
                       "supportsOnDeviceRecognition": rec?.supportsOnDeviceRecognition ?? false],
            "modules": rows,
        ]
        try FileHandle.standardOutput.write(contentsOf: JSONSerialization.data(withJSONObject: output, options: [.prettyPrinted, .sortedKeys]))
    }
}
