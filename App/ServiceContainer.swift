import Foundation
import Metal
import Shared
import Database
import Storage
import Capture
import Processing
import Search
import Migration
import SQLCipher

/// Dependency injection container for all app services
/// Owner: APP integration
public actor ServiceContainer {

    /// One CPU profile has matched full public replays. A stored false is
    /// an explicit off switch. A malformed preference never opts a Mac in.
    static func reviewEncoderProfile(preference: Any?, chip: String?, osBuild: String?,
                                     useGPU: Bool) -> WhisperCppTranscriptionService.ReviewEncoder {
        if let preference {
            guard let value = preference as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID(),
                  value.boolValue else { return .stock }
        }
        guard !useGPU, chip == "Apple M1 Max", osBuild == "25B78" else { return .stock }
        return .measuredTurbo
    }

    private static func hardwareString(_ name: String) -> String? {
        var length = 0
        guard sysctlbyname(name, nil, &length, nil, 0) == 0, (2...128).contains(length) else { return nil }
        var bytes = [UInt8](repeating: 0, count: length)
        guard sysctlbyname(name, &bytes, &length, nil, 0) == 0, length == bytes.count, bytes.last == 0 else { return nil }
        return String(bytes: bytes.dropLast(), encoding: .utf8)
    }

    static func scheduledQualityModel(path: String, useGPU: Bool,
                                      reusePreference: Any?) -> WhisperCppTranscriptionService {
        let profile: WhisperCppTranscriptionService.ReviewEncoder
        #if arch(arm64)
        profile = reviewEncoderProfile(preference: reusePreference, chip: hardwareString("machdep.cpu.brand_string"),
            osBuild: hardwareString("kern.osversion"), useGPU: useGPU)
        #else
        profile = .stock
        #endif
        // The governor spaces busy-Mac reviews by a minute. Keep Turbo
        // warm through that interval plus a short scheduling delay.
        return WhisperCppTranscriptionService(modelPath: path, samplingStrategy: .beamSearch(beamSize: 5),
            useGPU: useGPU, modelResidency: .onDemand(idleTimeout: .seconds(90)), reviewEncoder: profile)
    }

    // MARK: - Services

    nonisolated let audioPrivacyOutput = AudioPrivacyOutput()
    public let database: DatabaseManager
    public let ftsEngine: FTSManager
    public let storage: StorageManager
    public let capture: CaptureManager
    public let audioCapture: AudioCaptureManager
    public let processing: ProcessingManager
    public let audioProcessing: AudioProcessingManager
    nonisolated let liveSpellingHints = LiveSpellingHints()
    nonisolated let conversationLineage = ConversationAudioLineage()
    public let resourceUsage: ResourceUsageMonitor
    public let storageUsage: StorageUsageService
    public let backgroundProcessing: BackgroundProcessingGovernor
    let manualAudioWork = ManualAudioWorkOwner()
    public let dictation: DictationManager
    public let search: SearchManager
    public let migration: MigrationManager
    public let modelManager: ModelManager
    nonisolated public let onboardingManager: OnboardingManager
    public let retentionManager: RetentionManager
    public var dataAdapter: DataAdapter?
    public var processingQueue: FrameProcessingQueue?
    public var audioBackfill: AudioBackfillManager?
    public var audioRefinement: AudioRefinementManager?
    public var audioContextualRefinement: AudioContextualRefinementManager?
    private var standaloneQualityService: BackgroundTranscriptionService?
    private var transcriptionService: (any TranscriptionProtocol)?
    private var markerService: TimelineMarkerService?
    private var voiceMarkerOwner: VoiceMarkerController?
    private var liveTranscriptionOwner: LiveTranscriptionController?
    private var windowedRecordingExcerpts: WindowedRecordingExcerpts?
    private var audioSessionOwner: AudioSessionOwner?
    private var markerAudioMedia: MarkerAudioMediaService?
    private var markerAudioPlayback: MarkerAudioPlayback?
    private var companionTurnPlaybackOwner: CompanionTurnPlayback?
    private var audioObservation: Task<Void, Error>?
    private var companionOwner: CompanionController?
    private var companionSettingsOwner: CompanionSettingsService?
    private var sourceConfigurationOwner: SourceConfigurationService?
    private var liveAudioContextReader: LiveAudioContextReader?
    private var automaticRefinementSelectionReader: LiveAudioContextReader?
    private var pendingAudioSelectionReader: LiveAudioContextReader?
    private var liveAudioContextClosing = false
    private var markerAccessClosed = false

    // MARK: - Configuration

    private let databasePath: String
    private let storageConfig: StorageConfig
    private let captureConfig: CaptureConfig
    private let audioCaptureConfig: AudioCaptureConfig
    private let processingConfig: ProcessingConfig
    private let audioWriterPolicy: AudioWriterPolicy
    private let audioProcessingConfig: AudioProcessingConfig
    private let searchConfig: SearchConfig

    private var isInitialized = false
    private let initializationLifecycle = RecordingLifecycle()

    #if DEBUG
    // Owned test initialization opens only its private SQLite writer. The hook
    // replaces unrelated native/audio/storage setup, not policy ownership.
    private var initializationRequestForTesting: (@Sendable () -> Void)?
    private var initializationRemainderForTesting: (@Sendable () async throws -> Void)?
    private var shutdownRequestForTesting: (@Sendable () -> Void)?
    private var beforeDatabaseCloseForTesting: (@Sendable () async throws -> Void)?

    func setInitializationBoundaryForTesting(request: (@Sendable () -> Void)? = nil,
        shutdownRequest: (@Sendable () -> Void)? = nil,
        remainder: @escaping @Sendable () async throws -> Void) {
        initializationRequestForTesting = request
        shutdownRequestForTesting = shutdownRequest
        initializationRemainderForTesting = remainder
    }

    func setBeforeDatabaseCloseForTesting(_ receipt: @escaping @Sendable () async throws -> Void) {
        beforeDatabaseCloseForTesting = receipt
    }
    #endif

    // MARK: - Initialization

    public init(
        databasePath: String = AppPaths.databasePath,
        storageConfig: StorageConfig = .default,
        captureConfig: CaptureConfig = .default,
        audioCaptureConfig: AudioCaptureConfig = .default,
        processingConfig: ProcessingConfig = .default,
        audioProcessingConfig: AudioProcessingConfig = .default,
        searchConfig: SearchConfig = .default
    ) {
        let audioWriterPolicy = AudioWriterPolicy.production()
        self.audioWriterPolicy = audioWriterPolicy
        self.databasePath = databasePath
        self.storageConfig = storageConfig
        self.captureConfig = captureConfig
        self.audioCaptureConfig = audioCaptureConfig
        self.processingConfig = processingConfig
        self.audioProcessingConfig = audioProcessingConfig
        self.searchConfig = searchConfig

        // Initialize all managers
        let resourceUsage = ResourceUsageMonitor()
        self.resourceUsage = resourceUsage
        self.backgroundProcessing = BackgroundProcessingGovernor(resourceUsage: resourceUsage)
        self.database = DatabaseManager(databasePath: databasePath)
        self.ftsEngine = FTSManager(databasePath: databasePath)
        // Use the correct storage root (respects custom path setting)
        let storageRootURL = URL(fileURLWithPath: NSString(string: storageConfig.storageRootPath).expandingTildeInPath, isDirectory: true)
        self.storageUsage = StorageUsageService(
            roots: StorageUsageService.roots(native: storageRootURL, includeRelatedLibraries: true), resources: resourceUsage)
        self.storage = StorageManager(storageRoot: storageRootURL)
        let systemAudioPrivacy = SystemAudioPrivacyGate()
        self.capture = CaptureManager(config: captureConfig,
            configurationAdmission: ScreenEvidenceAdmissionCoordinator(database: database), systemAudioPrivacy: systemAudioPrivacy)
        self.audioCapture = AudioCaptureManager(config: audioCaptureConfig, systemAudioPrivacy: systemAudioPrivacy)
        self.processing = ProcessingManager(config: processingConfig)

        // Audio processing: load model path from config or use default
        let modelPath = WhisperConfigLoader.getModelPath()
        if WhisperConfigLoader.loadConfig() != nil {
            Log.info("Using whisper.cpp config from: \(WhisperConfigLoader.defaultConfigPath)", category: .app)
            Log.info("Model: \(modelPath)", category: .app)
            if WhisperConfigLoader.isCoreMLEnabled() {
                Log.info("CoreML acceleration: enabled", category: .app)
            }
        } else {
            Log.warning("whisper_config.json not found, using default model path", category: .app)
            Log.info("Model: \(modelPath)", category: .app)
        }

        // Use real transcription service if model exists, otherwise mock.
        // The whisper.cpp dylib is built with Metal-only (no CoreML) so no companion model is needed.
        let transcriptionService: any TranscriptionProtocol
        let expandedModelPath = NSString(string: modelPath).expandingTildeInPath
        let modelExists = FileManager.default.fileExists(atPath: expandedModelPath)

        if modelExists {
            transcriptionService = WhisperCppTranscriptionService(
                modelPath: modelPath,
                modelResidency: .onDemand(idleTimeout: .seconds(45))
            )
        } else {
            Log.warning("Whisper model not found at \(expandedModelPath), using mock transcription service (audio will be recorded but not transcribed)", category: .app)
            transcriptionService = MockTranscriptionService()
        }

        // Audio storage writer
        let audioWriter = audioWriterPolicy.makeWriter(storageRoot: storageRootURL)

        // Store transcription service for backfill manager
        self.transcriptionService = transcriptionService

        self.audioProcessing = AudioProcessingManager(
            transcriptionService: Self.firstPassService(cpu: transcriptionService, modelPath: modelPath),
            transcriptionQueries: nil,  // Set during initialization
            audioWriter: audioWriter,
            governor: backgroundProcessing,
            config: audioProcessingConfig,
            blankStorageEnabledSince: { (UserDefaults(suiteName: "io.retrace.app") ?? .standard).double(forKey: AudioBlankStoragePolicy.enabledSinceKey) }
        )
        self.dictation = DictationManager(transcriptionService: transcriptionService)

        // FTS-only search manager
        self.search = SearchManager(
            database: database,
            ftsEngine: ftsEngine
        )

        // Migration depends on database and processing
        self.migration = MigrationManager(
            database: database,
            processing: processing
        )

        // Model and onboarding managers
        self.modelManager = ModelManager()
        self.onboardingManager = OnboardingManager()

        // Retention manager for data cleanup
        self.retentionManager = RetentionManager(
            database: database,
            storage: storage,
            search: search
        )

        Log.info("ServiceContainer created", category: .app)
    }

    /// Convenience initializer for in-memory/testing
    public init(inMemory: Bool) {
        // This unique URI keeps tests off disk. Tests needing the same writer
        // inject its connection; bundled SQLCipher may omit shared-cache support.
        let sharedMemoryPath = "file:memdb_test_\(UUID().uuidString)?mode=memory&cache=shared"
        let testStorageRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("retrace-services-\(UUID().uuidString)", isDirectory: true)
        let audioWriterPolicy = AudioWriterPolicy.isolatedTest
        self.audioWriterPolicy = audioWriterPolicy
        self.databasePath = sharedMemoryPath
        self.storageConfig = StorageConfig(storageRootPath: testStorageRoot.path)
        self.captureConfig = CaptureConfig()
        self.audioCaptureConfig = .default
        self.processingConfig = .default
        self.audioProcessingConfig = .default
        self.searchConfig = .default

        self.resourceUsage = ResourceUsageMonitor()
        self.backgroundProcessing = BackgroundProcessingGovernor(observeSystem: false)

        self.database = DatabaseManager(databasePath: sharedMemoryPath)
        self.ftsEngine = FTSManager(databasePath: sharedMemoryPath)
        self.storage = StorageManager(storageRoot: testStorageRoot)
        self.storageUsage = StorageUsageService(
            roots: StorageUsageService.roots(native: testStorageRoot, includeRelatedLibraries: false), resources: resourceUsage)
        let systemAudioPrivacy = SystemAudioPrivacyGate()
        self.capture = CaptureManager(config: captureConfig,
            configurationAdmission: ScreenEvidenceAdmissionCoordinator(database: database), systemAudioPrivacy: systemAudioPrivacy)
        self.audioCapture = AudioCaptureManager(systemAudioPrivacy: systemAudioPrivacy)
        self.processing = ProcessingManager()

        // Use mock transcription service in test mode to avoid loading heavy Whisper model
        let transcriptionService: any TranscriptionProtocol = MockTranscriptionService()
        self.transcriptionService = transcriptionService
        let audioWriter = audioWriterPolicy.makeWriter(storageRoot: testStorageRoot)
        self.audioProcessing = AudioProcessingManager(
            transcriptionService: transcriptionService,
            transcriptionQueries: nil,  // Set during initialization
            audioWriter: audioWriter,
            config: .default
        )
        self.dictation = DictationManager(transcriptionService: transcriptionService)

        // FTS-only search manager
        self.search = SearchManager(
            database: database,
            ftsEngine: ftsEngine
        )

        self.migration = MigrationManager(
            database: database,
            processing: processing
        )

        // Model and onboarding managers
        self.modelManager = ModelManager(modelsDirectory: testStorageRoot.appendingPathComponent("models"))
        self.onboardingManager = OnboardingManager()

        // Retention manager for data cleanup
        self.retentionManager = RetentionManager(
            database: database,
            storage: storage,
            search: search
        )

        Log.info("ServiceContainer created (in-memory mode)", category: .app)
    }

    // MARK: - Lifecycle

    /// Initialize all services in the correct order
    public func initialize() async throws {
        #if DEBUG
        initializationRequestForTesting?()
        #endif
        // Every caller crosses the terminal fence, including an already-open
        // container. Duplicate requests join the same owning startup task.
        try await initializationLifecycle.start(operation: { [self] in
            try await initializeServices()
        }, rollback: { [self] in
            // A cancelled startup still owns cleanup. Its rollback must not
            // inherit cancellation at a late native/database boundary.
            try await Task { try await self.shutdownServices() }.value
        })
    }

    private func initializeServices() async throws {
        try Task.checkCancellation()
        guard !isInitialized else {
            Log.warning("ServiceContainer already initialized", category: .app)
            return
        }

        Log.info("Initializing all services...", category: .app)
        try await backgroundProcessing.reopenAfterJoinedClose()
        try await manualAudioWork.reopen()

        // 1. Initialize database first (creates schema)
        try await database.initialize()
        try Task.checkCancellation()
        if liveAudioContextClosing {
            // A failed startup may be retried after its joined rollback. Old
            // views retain a terminal reader; the reopened store gets a new one.
            liveAudioContextReader = nil
            automaticRefinementSelectionReader = nil
            pendingAudioSelectionReader = nil
            liveAudioContextClosing = false
        }
        await resourceUsage.start { [database] minute in
            do { try await database.recordResourceUsageMinute(minute) }
            catch { Log.warning("Could not save CPU usage aggregate", category: .app) }
        }
        // Suppress legacy repair only after the quality owner proves this exact
        // saved row belongs to durable, still-valid companion work. Merely being
        // configured or offline never makes a recording ineligible for fallback.
        await audioProcessing.setDeferredRepairOwner { [weak self] rowID in
            guard let owner = await self?.companionOwner else { return false }
            return await owner.ownsFirstPassRepair(rowID: rowID)
        }
        await audioProcessing.setWindowedQualityReader(windowedQualityReader())
        // Only an enabled Live preview can publish saved text. A prior explicit opt-out wins.
        if Self.nativeSavedDraftsEnabled() {
            await audioProcessing.setNativeDraftProvider(when: {
                UserDefaults.standard.bool(forKey: "liveMicrophoneDraftTrialEnabled")
            }) { [weak self] batch in
                guard let owner = await self?.liveTranscriptionOwner else { return .immediate(nil) }
                return try await owner.firstPassReply(for: batch)
            }
        }
        if let storeID = try? await database.activityStoreID() {
            let excerpts = WindowedRecordingExcerpts(storeID: storeID, enabled: Self.windowedSavedExcerptsEnabled())
            windowedRecordingExcerpts = excerpts
            await liveTranscriptionOwner?.useSavedWindows(excerpts)
            await audioProcessing.setWindowedExcerptProvider(when: {
                excerpts.isEnabled && UserDefaults.standard.bool(forKey: "liveMicrophoneDraftTrialEnabled")
            }, late: { excerpts.awaitWindow(for: $0, originalPCM: $1) }) { recording, pcm in
                excerpts.take(for: recording, originalPCM: pcm)
            }
        }
        Log.info("✓ Database initialized", category: .app)
        await storageUsage.start()
        try? await database.recordMetricEvent(metricType: .storageUsage, metadata: "{\"action\":\"started\"}")

        // Historical evidence has an owning policy even while recording is
        // paused. Install it before any remaining service can claim derived work.
        try await capture.initializeConfigurationAdmission()
        try Task.checkCancellation()

        #if DEBUG
        if let initializationRemainderForTesting {
            try await initializationRemainderForTesting()
            try Task.checkCancellation()
            isInitialized = true
            return
        }
        #endif

        // 2. Initialize FTS engine (shares same database)
        try await ftsEngine.initialize()
        try Task.checkCancellation()
        Log.info("✓ FTS engine initialized", category: .app)

        // 3. Initialize storage (creates directories, loads encryption key)
        try await storage.initialize(config: storageConfig)
        try Task.checkCancellation()
        Log.info("✓ Storage initialized", category: .app)

        // DIAGNOSTIC: Log critical paths for troubleshooting database/storage mismatches
        Log.info("=== Storage Configuration ===", category: .app)
        Log.info("Storage Root: \(AppPaths.storageRoot)", category: .app)
        Log.info("Expanded Root: \(AppPaths.expandedStorageRoot)", category: .app)
        Log.info("Database Path: \(AppPaths.databasePath)", category: .app)
        let fm = FileManager.default
        let chunksPath = "\(AppPaths.expandedStorageRoot)/chunks"
        let dbPath = NSString(string: AppPaths.databasePath).expandingTildeInPath
        Log.info("Database exists: \(fm.fileExists(atPath: dbPath))", category: .app)
        Log.info("Chunks folder exists: \(fm.fileExists(atPath: chunksPath))", category: .app)

        // SAFETY: If database exists but chunks folder is missing, clear processing queue
        // This prevents infinite retry loops from orphaned frame records
        if fm.fileExists(atPath: dbPath) && !fm.fileExists(atPath: chunksPath) {
            Log.error("⚠️ CRITICAL: Database exists but chunks folder missing!", category: .app)
            Log.warning("Clearing processing queue to prevent failures...", category: .app)

            // Clear processing queue - frames can't be processed without video files
            // Note: WAL is relative to storageRoot so it's already at the correct location
            try await database.clearProcessingQueue()

            Log.info("✓ Cleared processing queue (frames have no video files)", category: .app)
        }
        Log.info("============================", category: .app)

        // 4. Initialize processing (sets config)
        try await processing.initialize(config: processingConfig)
        try Task.checkCancellation()
        Log.info("✓ Processing initialized", category: .app)

        // 5. Initialize audio processing (loads whisper.cpp model and connects to database)
        do {
            guard let audioDbPointer = await database.getConnection() else {
                throw ServiceError.databaseNotReady
            }
            let audioTranscriptionQueries = AudioTranscriptionQueries(db: audioDbPointer, conversationLineage: conversationLineage)
            let dictationSessionQueries = DictationSessionQueries(db: audioDbPointer)
            let audioStorageRoot = await storage.getStorageDirectory()
            let audioWriter = audioWriterPolicy.makeWriter(storageRoot: audioStorageRoot)
            try await audioProcessing.initialize(
                transcriptionQueries: audioTranscriptionQueries,
                audioWriter: audioWriter,
                automaticQueueReader: getPendingAudioSelectionReader()
            )
            await dictation.updateSessionStore(dictationSessionQueries)
            Log.info("✓ Audio processing initialized", category: .app)

            // Create backfill manager only if real whisper service is available
            if let service = self.transcriptionService, !(service is MockTranscriptionService) {
                self.audioBackfill = AudioBackfillManager(
                    transcriptionService: BackgroundTranscriptionService(service: service, governor: backgroundProcessing),
                    transcriptionQueries: audioTranscriptionQueries,
                    audioWriter: audioWriter,
                    storageRoot: audioStorageRoot, windowedQualityReader: windowedQualityReader()
                )
                Log.info("✓ Audio backfill manager initialized", category: .app)
            }

            _ = try await installAudioRefinementManagersIfAvailable()
        } catch {
            Log.warning("Audio processing initialization failed (will record without transcription): \(error)", category: .app)
        }
        try Task.checkCancellation()

        // 6. Initialize search manager
        try await search.initialize(config: searchConfig)
        try Task.checkCancellation()
        Log.info("✓ Search initialized", category: .app)

        // 7. Initialize processing queue (workers started after full initialization)
        let queue = FrameProcessingQueue(
            database: database,
            storage: storage,
            processing: processing,
            search: search,
            config: .default,
            governor: backgroundProcessing
        )
        self.processingQueue = queue
        Log.info("✓ Processing queue initialized", category: .app)

        // 8. Migration doesn't need explicit initialization
        Log.info("✓ Migration ready", category: .app)

        // 9. Initialize DataAdapter with connections directly
        // Create connections and config for Retrace
        let retraceConnection = try await database.makeRecallReadConnection()
        let retraceConfig = DatabaseConfig(dateFormatter: nil,
            storageRoot: await storage.getStorageDirectory().path, source: .native, cutoffDate: nil)
        let retraceImageExtractor = HEVCStorageExtractor(storageManager: storage)

        let adapter = DataAdapter(
            retraceConnection: retraceConnection,
            retraceConfig: retraceConfig,
            retraceImageExtractor: retraceImageExtractor,
            database: database
        )

        // Register Rewind source if user opted in
        let defaults = UserDefaults(suiteName: "io.retrace.app") ?? .standard
        let useRewindData = defaults.bool(forKey: "useRewindData")
        Log.info("Checking Rewind source during initialization: useRewindData=\(useRewindData)", category: .app)

        // Initialize the adapter
        try await adapter.initialize()
        self.dataAdapter = adapter
        if useRewindData {
            do { try await registerRewindSourceIfEnabled() }
            catch is CancellationError { throw CancellationError() }
            catch { Log.warning("[ServiceContainer] Rewind source unavailable; native recording remains available", category: .app) }
        }
        try Task.checkCancellation()
        Log.info("✓ DataAdapter initialized", category: .app)

        // 10. Start retention manager (runs periodic cleanup based on user settings)
        await retentionManager.start()
        try Task.checkCancellation()
        Log.info("✓ Retention manager started", category: .app)

        // Capture is initialized when startCapture() is called

        isInitialized = true
        Log.info("All services initialized successfully", category: .app)

        // AppCoordinator starts workers after WAL/interrupted-claim recovery.
        // Starting here lets recovery mistake this process's live claims for
        // interrupted work and reset them while OCR is still running.
    }

    /// Install pass-2/pass-3 audio refinement managers once the turbo Whisper model is available.
    /// This is idempotent so startup and post-download installation use the same path.
    @discardableResult
    public func installAudioRefinementManagersIfAvailable() async throws -> Bool {
        guard audioRefinement == nil || audioContextualRefinement == nil else {
            return true
        }

        guard let turboPath = await modelManager.getWhisperTurboModelPath() else {
            return false
        }

        guard let audioDbPointer = await database.getConnection() else {
            throw ServiceError.databaseNotReady
        }

        let audioTranscriptionQueries = AudioTranscriptionQueries(db: audioDbPointer, conversationLineage: conversationLineage)
        let audioStorageRoot = await storage.getStorageDirectory()
        let audioWriter = audioWriterPolicy.makeWriter(storageRoot: audioStorageRoot)
        // Independent trials leave dictation, Live and first pass on their own settings.
        let defaults = UserDefaults(suiteName: "io.retrace.app") ?? .standard
        let metalTrial = defaults.bool(forKey: "localAudioRefinementMetalTrialEnabled")
        let reusePreference = defaults.object(forKey: "localAudioReviewEncoderReuseTrialEnabled")
        func makeTurbo(useGPU: Bool) -> WhisperCppTranscriptionService {
            Self.scheduledQualityModel(path: turboPath.path, useGPU: useGPU,
                reusePreference: reusePreference)
        }
        let turboNativeService: any TranscriptionProtocol
        if metalTrial, MTLCreateSystemDefaultDevice() != nil {
            turboNativeService = LocalQualityBackend(accelerator: makeTurbo(useGPU: true), cpu: makeTurbo(useGPU: false))
        } else {
            turboNativeService = makeTurbo(useGPU: false)
        }
        let turboService: BackgroundTranscriptionService
        if let standaloneQualityService {
            turboService = standaloneQualityService
        } else {
            turboService = BackgroundTranscriptionService(service: turboNativeService, governor: backgroundProcessing,
                qualityModelURL: turboPath)
            standaloneQualityService = turboService
        }
        let refinementMedia = AudioRefinementMediaReader(agreement: audioPrivacyOutput.readingAgreement,
            privacyPermit: { [audioPrivacyOutput] in try audioPrivacyOutput.permit() },
            authorizeLegacy: { [database] interval in
            try await database.requireAudioPrivacyAccess(from: interval.start.timeIntervalSince1970,
                to: interval.end.timeIntervalSince1970)
        }) { [weak self] path, source in
            guard let self else { throw CancellationError() }
            let fence = try self.audioPrivacyOutput.permit()
            let markers = try await self.timelineMarkers()
            guard let manifest = try await markers.audioManifest(relativePath: path, recordMetrics: false) else {
                try fence.withAdmission {}
                throw AudioRefinementMediaError.missingManifest(fence)
            }
            let reader = try await self.registeredAudioReader()
            let bytes = try await Self.verifiedReviewBytes(for: manifest, source: source, reader: reader)
            if manifest.hasRecoveryPCMOrigin {
                guard let connection = await self.database.getConnection(),
                      try await AudioTranscriptionQueries(db: connection).recoveryReviewMediaMatches(manifest)
                else { throw MarkerAudioMediaError.invalidMedia }
            }
            return (manifest, bytes)
        }
        let automaticReader: AutomaticAudioReviewReader = { [weak self] in
            guard let self else { throw CancellationError() }
            return try await self.getAutomaticRefinementSelectionReader()
        }

        if audioRefinement == nil {
            let refinement = AudioRefinementManager(
                transcriptionService: turboService,
                transcriptionQueries: audioTranscriptionQueries,
                audioWriter: audioWriter,
                storageRoot: audioStorageRoot,
                mediaReader: refinementMedia,
                automaticReader: automaticReader
            )
            let processingRef = self.audioProcessing
            await refinement.setPass1ActiveCheck {
                await processingRef.isTranscribing
            }
            self.audioRefinement = refinement
            Log.info("✓ Audio refinement manager initialized (turbo model loads on demand)", category: .app)
        }

        if audioContextualRefinement == nil {
            self.audioContextualRefinement = AudioContextualRefinementManager(
                transcriptionService: turboService,
                transcriptionQueries: audioTranscriptionQueries,
                audioWriter: audioWriter,
                storageRoot: audioStorageRoot,
                mediaReader: refinementMedia,
                automaticReader: automaticReader
            )
            Log.info("✓ Audio contextual refinement manager initialized", category: .app)
        }

        return true
    }

    /// Shared owner for the existing locally selected Rewind source. Reading it
    /// opens no library or device; connection is an explicit previewed command.
    public func sourceConfiguration() throws -> SourceConfigurationService {
        guard !markerAccessClosed else { throw SourceConfigurationError.closed }
        guard let adapter = dataAdapter else { throw DataAdapterError.notInitialized }
        if let sourceConfigurationOwner { return sourceConfigurationOwner }
        let owner = SourceConfigurationService(backend: .init(observe: { [weak self] in
            guard let self else { throw SourceConfigurationError.closed }
            return try await self.sourceConfigurationEnvironment(adapter: adapter)
        }, connect: { [weak self] fingerprint, fences in
            guard let self else { throw SourceConfigurationError.closed }
            try await self.configureRewindSource(adapter: adapter, expectedFingerprint: fingerprint, fences: fences)
        }, disconnectAndDrain: {
            await adapter.disconnectRewind()
            await MainActor.run {
                NotificationCenter.default.post(name: Notification.Name("dataSourceDidChange"), object: nil)
            }
        }, commitPreference: { enabled, expectedFingerprint in
            guard SourceConfigurationSelectionIdentity.fingerprint(databasePath: AppPaths.rewindDBPath) == expectedFingerprint else {
                throw SourceConfigurationError.stalePreview
            }
            let defaults = UserDefaults(suiteName: "io.retrace.app") ?? .standard
            defaults.set(enabled, forKey: "useRewindData")
            guard defaults.synchronize(), defaults.bool(forKey: "useRewindData") == enabled else {
                throw SourceConfigurationError.persistenceFailed
            }
        }))
        sourceConfigurationOwner = owner
        return owner
    }

    private func sourceConfigurationEnvironment(adapter: DataAdapter) async throws -> SourceConfigurationEnvironment {
        guard !markerAccessClosed, dataAdapter === adapter else { throw SourceConfigurationError.closed }
        let available = await adapter.isSourceAvailable(.rewind)
        guard !markerAccessClosed, dataAdapter === adapter else { throw SourceConfigurationError.closed }
        let defaults = UserDefaults(suiteName: "io.retrace.app") ?? .standard
        return .init(configuredEnabled: defaults.bool(forKey: "useRewindData"), effectiveEnabled: available,
            selectionFingerprint: SourceConfigurationSelectionIdentity.fingerprint(databasePath: AppPaths.rewindDBPath))
    }

    /// Register an existing opt-in after startup/onboarding, without pretending a
    /// missing or unreadable source connected successfully.
    public func registerRewindSourceIfEnabled() async throws {
        let owner = try sourceConfiguration(), state = try await owner.read()
        guard state.configuredEnabled, !state.effectiveEnabled else { return }
        _ = try await setRewindSourceEnabled(true)
    }

    @discardableResult
    public func setRewindSourceEnabled(_ enabled: Bool) async throws -> SourceConfigurationReceipt {
        let owner = try sourceConfiguration(), state = try await owner.read()
        let preview = try await owner.preview(clientID: "local-settings", expectedRevision: state.revision, enabled: enabled)
        return try await owner.apply(clientID: "local-settings", requestID: UUID(), previewID: preview.id)
    }

    /// A native Settings folder choice, never a remote path-setting operation.
    public func changeLocalRewindLocation(_ folder: String?) async throws -> SourceConfigurationSnapshot {
        if let folder {
            guard folder.hasPrefix("/"), !folder.contains("\0"), folder.utf8.count <= 16_384 else {
                throw SourceConfigurationError.invalidRequest
            }
        }
        let owner = try sourceConfiguration()
        return try await owner.changeLocalSelection {
            let defaults = UserDefaults(suiteName: "io.retrace.app") ?? .standard
            if let folder { defaults.set(folder, forKey: "customRewindDBLocation") }
            else { defaults.removeObject(forKey: "customRewindDBLocation") }
            guard defaults.synchronize(), defaults.string(forKey: "customRewindDBLocation") == folder else {
                throw SourceConfigurationError.persistenceFailed
            }
        }
    }

    /// Opening/decryption uses the already selected local path. The exact file
    /// identity and command fences are checked again at adapter publication.
    private func configureRewindSource(adapter: DataAdapter, expectedFingerprint: String,
                                       fences: [NativeMutationFence]) async throws {
        guard !markerAccessClosed, dataAdapter === adapter else { throw SourceConfigurationError.closed }
        let path = NSString(string: AppPaths.rewindDBPath).expandingTildeInPath
        guard SourceConfigurationSelectionIdentity.fingerprint(databasePath: path) == expectedFingerprint else {
            throw SourceConfigurationError.stalePreview
        }
        var raw: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(path, &raw, flags, nil) == SQLITE_OK, let db = raw else {
            if let raw { sqlite3_close_v2(raw) }
            throw SourceConfigurationError.connectionFailed
        }
        var transferred = false
        defer { if !transferred { sqlite3_close_v2(db) } }
        guard sqlite3_db_readonly(db, "main") == 1, sqlite3_busy_timeout(db, 1_000) == SQLITE_OK else {
            throw SourceConfigurationError.connectionFailed
        }
        let rewindPassword = "soiZ58XZJhdka55hLUp18yOtTUTDXz7Diu7Z4JzuwhRwGG13N6Z9RTVU1fGiKkuF"
        let keySQL = "PRAGMA key = '\(rewindPassword)'"
        guard sqlite3_exec(db, keySQL, nil, nil, nil) == SQLITE_OK,
              sqlite3_exec(db, "PRAGMA cipher_compatibility = 4", nil, nil, nil) == SQLITE_OK else {
            throw SourceConfigurationError.connectionFailed
        }
        // Fully finalize verification before handing the owned connection over.
        try {
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(db, "SELECT name FROM sqlite_master WHERE type='table' AND name IN ('frame','segment','video')", -1, &statement, nil) == SQLITE_OK else {
                throw SourceConfigurationError.connectionFailed
            }
            var tables: Set<String> = []
            var status = sqlite3_step(statement)
            while status == SQLITE_ROW {
                if let name = sqlite3_column_text(statement, 0) { tables.insert(String(cString: name)) }
                status = sqlite3_step(statement)
            }
            guard status == SQLITE_DONE, tables == ["frame", "segment", "video"] else {
                throw SourceConfigurationError.connectionFailed
            }
        }()
        let connection = SQLCipherConnection(takingOwnershipOf: db)
        transferred = true
        let directory = (path as NSString).deletingLastPathComponent
        let chunks = directory + "/chunks"
        let cutoff = Date(timeIntervalSince1970: 1766217600)
        let config = DatabaseConfig(dateFormatter: DatabaseConfig.rewind.dateFormatter,
            storageRoot: chunks, source: .rewind, cutoffDate: cutoff)
        try await adapter.configureRewindChecked(connection: connection, config: config,
            imageExtractor: AVAssetExtractor(storageRoot: chunks), cutoffDate: cutoff,
            fences: fences, selectionIsCurrent: {
                guard SourceConfigurationSelectionIdentity.fingerprint(databasePath: AppPaths.rewindDBPath) == expectedFingerprint,
                      let opened = connection.getConnection() else { return false }
                // Also bind the actual open handle. A path swapped away and back
                // during decryption must not publish a different library.
                var moved: Int32 = 0
                return sqlite3_file_control(opened, "main", SQLITE_FCNTL_HAS_MOVED, &moved) == SQLITE_OK && moved == 0
            })
        await MainActor.run {
            NotificationCenter.default.post(name: Notification.Name("dataSourceDidChange"), object: nil)
        }
    }

    /// Saved first drafts only, off unless chosen. Dictation keeps the CPU service, which is
    /// also the fallback here, so a failed Metal model costs time rather than a recording.
    static func firstPassService(cpu: any TranscriptionProtocol, modelPath: String,
                                 defaults: UserDefaults = UserDefaults(suiteName: "io.retrace.app") ?? .standard) -> any TranscriptionProtocol {
        guard defaults.bool(forKey: "firstPassMetalTrialEnabled"), !(cpu is MockTranscriptionService),
              MTLCreateSystemDefaultDevice() != nil else { return cpu }
        return LocalQualityBackend(accelerator: WhisperCppTranscriptionService(modelPath: modelPath, useGPU: true,
            modelResidency: .onDemand(idleTimeout: .seconds(45))), cpu: cpu)
    }

    /// Upgrade from MockTranscriptionService to real WhisperCppTranscriptionService
    /// Called after whisper model is downloaded at runtime
    public func upgradeToRealTranscription() async throws {
        guard transcriptionService is MockTranscriptionService else {
            Log.info("[ServiceContainer] Already using real transcription service, skipping upgrade", category: .app)
            return
        }

        guard let modelURL = await modelManager.getWhisperModelPath() else {
            Log.warning("[ServiceContainer] Cannot upgrade transcription: whisper model not found", category: .app)
            return
        }

        let realService = WhisperCppTranscriptionService(modelPath: modelURL.path,
            modelResidency: .onDemand(idleTimeout: .seconds(45)))
        self.transcriptionService = realService

        // Hot-swap the service in the audio processing manager
        await audioProcessing.updateTranscriptionService(Self.firstPassService(cpu: realService, modelPath: modelURL.path))
        await dictation.updateTranscriptionService(realService)
        Log.info("[ServiceContainer] Upgraded to real WhisperCppTranscriptionService", category: .app)

        // Create backfill manager if not already present
        if self.audioBackfill == nil {
            guard let audioDbPointer = await database.getConnection() else {
                Log.warning("[ServiceContainer] Cannot create backfill manager: database not ready", category: .app)
                return
            }
            let audioTranscriptionQueries = AudioTranscriptionQueries(db: audioDbPointer, conversationLineage: conversationLineage)
            let audioStorageRoot = await storage.getStorageDirectory()
            let audioWriter = audioWriterPolicy.makeWriter(storageRoot: audioStorageRoot)
            self.audioBackfill = AudioBackfillManager(
                transcriptionService: BackgroundTranscriptionService(service: realService, governor: backgroundProcessing),
                transcriptionQueries: audioTranscriptionQueries,
                audioWriter: audioWriter,
                storageRoot: audioStorageRoot, windowedQualityReader: windowedQualityReader()
            )
            Log.info("[ServiceContainer] Audio backfill manager created after transcription upgrade", category: .app)
        }
    }

    /// Shutdown all services gracefully
    public func shutdown() async throws {
        markerAccessClosed = true
        liveAudioContextClosing = true
        await liveTranscriptionOwner?.close()
        await liveAudioContextReader?.close()
        await automaticRefinementSelectionReader?.close()
        await pendingAudioSelectionReader?.close()
        // A failed drain keeps both owners and their databases available for a
        // joined cleanup retry. No processor/context close may pass it.
        try await audioSessionOwner?.close()
        sourceConfigurationOwner?.invalidate()
        await sourceConfigurationOwner?.close()
        companionOwner?.invalidate()
        await companionTurnPlaybackOwner?.close()
        // Failed companion cleanup preserves its reader and canonical writer for a retry.
        try await companionSettingsOwner?.close()
        await markerAudioPlayback?.close()
        await voiceMarkerOwner?.close()
        await initializationLifecycle.beginShutdown()
        #if DEBUG
        shutdownRequestForTesting?()
        #endif
        try await initializationLifecycle.stop(onRequest: { [capture, backgroundProcessing] in
            await backgroundProcessing.cancelAutomaticWork()
            // Establish the policy fence before joining a late initialization.
            // Teardown below retries this close and finishes other resources even
            // if this first attempt fails; both errors remain in the task result.
            try await capture.shutdownConfigurationAdmission()
        }, operation: { [self] in
            try await shutdownServices()
        })
    }

    private func shutdownServices() async throws {
        isInitialized = false
        // Startup rollback also reaches this path without public shutdown().
        liveAudioContextClosing = true
        await liveTranscriptionOwner?.close()
        await liveAudioContextReader?.close()
        await automaticRefinementSelectionReader?.close()
        await pendingAudioSelectionReader?.close()
        var failures: [any Error] = []
        Log.info("Shutting down all services...", category: .app)
        await backgroundProcessing.cancelAutomaticWork()

        // Partial startup and paused recording still have an owning policy.
        do { try await capture.shutdownConfigurationAdmission() }
        catch { failures.append(error) }

        do { try await capture.stopCapture() }
        catch { failures.append(error) }
        do { try await audioCapture.stopCapture() }
        catch { failures.append(error) }

        await audioProcessing.stopProcessing()
        await manualAudioWork.close()

        // Stop processing queue workers
        await processingQueue?.stopWorkers()
        processingQueue = nil
        Log.info("✓ Processing queue workers stopped", category: .app)

        // Wait for processing queue to drain (legacy OCR queue)
        await processing.waitForQueueDrain()
        Log.info("✓ Processing queue drained", category: .app)

        await backgroundProcessing.close()
        await standaloneQualityService?.cleanup()
        await storageUsage.close()
        await resourceUsage.close()

        // Audio ingestion, native work and metric delivery are joined above.
        Log.info("✓ Audio processing drained", category: .app)

        // Stop retention manager
        await retentionManager.stop()
        Log.info("✓ Retention manager stopped", category: .app)

        // Marker operations include their canonical metric tails. A failed release keeps
        // the adapter/writer available for an explicit cleanup retry and admission stays closed.
        do { try await markerService?.close() }
        catch {
            failures.append(error)
            if failures.count == 1 { throw error }
            throw ServiceCleanupFailure(failures: failures)
        }

        // Release the container's adapter after shutting down its state.
        await dataAdapter?.shutdown()
        dataAdapter = nil
        Log.info("✓ DataAdapter shutdown", category: .app)

        // Close database connections
        do { try await ftsEngine.close() }
        catch { failures.append(error) }
        #if DEBUG
        if let receipt = beforeDatabaseCloseForTesting {
            beforeDatabaseCloseForTesting = nil
            do { try await receipt() }
            catch { failures.append(error) }
        }
        #endif
        do { try await database.close() }
        catch { failures.append(error) }

        if failures.count == 1 { throw failures[0] }
        if !failures.isEmpty { throw ServiceCleanupFailure(failures: failures) }
        Log.info("All services shutdown successfully", category: .app)
    }

    // MARK: - Service Access

    public func getLiveAudioContextReader() throws -> LiveAudioContextReader {
        guard !markerAccessClosed, !liveAudioContextClosing else { throw AudioContextReadError.closed }
        if let liveAudioContextReader { return liveAudioContextReader }
        let reader = LiveAudioContextReader(database: database)
        liveAudioContextReader = reader
        return reader
    }

    func getAutomaticRefinementSelectionReader() throws -> LiveAudioContextReader {
        guard !markerAccessClosed, !liveAudioContextClosing else { throw AudioContextReadError.closed }
        if let automaticRefinementSelectionReader { return automaticRefinementSelectionReader }
        // Let automatic work defer instead of blocking on SQLite's busy timeout.
        let reader = LiveAudioContextReader(database: database, busyTimeoutMilliseconds: 0,
                                            conversationLineage: conversationLineage)
        automaticRefinementSelectionReader = reader
        return reader
    }

    func getPendingAudioSelectionReader() throws -> LiveAudioContextReader {
        guard !markerAccessClosed, !liveAudioContextClosing else { throw AudioContextReadError.closed }
        if let pendingAudioSelectionReader { return pendingAudioSelectionReader }
        let reader = LiveAudioContextReader(database: database, busyTimeoutMilliseconds: 0)
        pendingAudioSelectionReader = reader
        return reader
    }

    /// Check if services are initialized
    public var initialized: Bool {
        isInitialized
    }

    /// Returns the shared lazy owner. Getting it does not open or create a context database.
    public func timelineMarkers() throws -> TimelineMarkerService {
        guard !markerAccessClosed else { throw ContextStoreError.closed }
        guard isInitialized, let adapter = dataAdapter else { throw DataAdapterError.notInitialized }
        if let markerService { return markerService }
        let canonicalDatabase = database
        let owner = TimelineMarkerService(
            storageRoot: URL(fileURLWithPath: storageConfig.expandedStorageRootPath, isDirectory: true),
            nativeStoreID: { try await adapter.evidenceStoreID(source: .native) },
            privacyWindows: { from, to in try await canonicalDatabase.audioPrivacyIntervals(from: from, to: to) },
            privacyFence: { [audioPrivacyOutput] in try audioPrivacyOutput.permit() },
            metrics: { action, outcome in
                let metadata = "{\"action\":\"\(action.rawValue)\",\"outcome\":\"\(outcome.rawValue)\"}"
                try? await canonicalDatabase.recordMetricEvent(metricType: .timelineMarkerAction, metadata: metadata)
            })
        markerService = owner
        return owner
    }

    /// Recognition is App-owned and remains dormant unless recording and enabled rules both permit it.
    public func voiceMarkers() async throws -> VoiceMarkerController {
        guard !markerAccessClosed else { throw ContextStoreError.closed }
        if let voiceMarkerOwner { return voiceMarkerOwner }
        let marker = try timelineMarkers()
        guard let adapter = dataAdapter else { throw DataAdapterError.notInitialized }
        let resource = resourceUsage
        let owner = VoiceMarkerController(markers: marker,
            nativeStoreID: { try await adapter.evidenceStoreID(source: .native) },
            usesSharedPreview: UserDefaults.standard.bool(forKey: "liveMicrophoneDraftTrialEnabled"),
            underPressure: {
                let snapshot = await resource.snapshot()
                return ProcessInfo.processInfo.thermalState == .serious || ProcessInfo.processInfo.thermalState == .critical ||
                    (snapshot.isCurrent && (snapshot.systemFiveSecondCPUPercent ?? 0) > 85)
            })
        voiceMarkerOwner = owner
        let media = try registeredAudioReader()
        let lineage = conversationLineage
        let installed = await audioProcessing.setPersistedBatchRegistration { receipt in
            guard receipt.source.isNativeCaptureTrack else { return nil }
            if receipt.sourceMappingIncomplete, receipt.source == .microphone { await owner.markMediaMappingIncomplete() }
            guard !receipt.sourceRanges.isEmpty else { return nil }
            do {
                let coverage = receipt.source == .microphone && !receipt.sourceMappingIncomplete
                    ? owner.input.admittedRecoverySpans(for: receipt.sourceRanges) : []
                let manifest = try await media.register(receipt, markerCoverage: coverage)
                if !receipt.sourceMappingIncomplete { lineage.register(manifest, rawID: receipt.rawBatchID) }
                return manifest
            }
            catch {
                if receipt.source == .microphone { await owner.markMediaMappingIncomplete() }
                throw error
            }
        }
        if !installed { await owner.markMediaMappingIncomplete() }
        await owner.start()
        return owner
    }

    /// Trial is independent of voice rules; merely viewing status never creates a recognizer.
    public func liveTranscription() async -> LiveTranscriptionController {
        if let liveTranscriptionOwner { return liveTranscriptionOwner }
        guard !markerAccessClosed else {
            let closed = LiveTranscriptionController(); await closed.close(); return closed
        }
        let resource = resourceUsage
        let hints = LiveSpellingSettings.current()
        liveSpellingHints.configure(hints.enabled ? FuseIntelSpellingClient.endpoint(hints.endpoint) : nil)
        let owner = LiveTranscriptionController(previewGovernor: backgroundProcessing,
            savedWindows: windowedRecordingExcerpts, spellingHints: liveSpellingHints, underPressure: {
            let thermal = ProcessInfo.processInfo.thermalState
            return thermal == .serious || thermal == .critical || ThermalPressure.shared.isHoldingBack
        }, cpuUsage: { await resource.snapshot() }, microphoneEvent: { [weak self] event in
            await self?.voiceMarkerOwner?.receiveSharedPreview(event)
        })
        liveTranscriptionOwner = owner
        await owner.setNativeFirstPassEnabled(Self.nativeSavedDraftsEnabled())
        await owner.setEnabled(UserDefaults.standard.bool(forKey: "liveMicrophoneDraftTrialEnabled"))
        return owner
    }

    func livePreviewLatency() async -> [LivePreviewLatencyGroup]? {
        guard let owner = liveTranscriptionOwner else { return nil }
        return await LivePreviewLatencyGroup.summarise(owner.measuredTraces())
    }

    public func liveTranscriptionSnapshot() async -> LiveTranscriptionSnapshot {
        await liveTranscriptionOwner?.snapshot() ?? LiveTranscriptionSnapshot()
    }

    public func reloadWindowedPreviewDecoder() async {
        await liveTranscriptionOwner?.reloadWindowedPreviewDecoder()
    }

    public func windowedDecoderStatus() async -> LivePreviewDecoderRuntime? {
        await liveTranscriptionOwner?.windowedDecoderStatus()
    }

    public func liveTranscriptionUpdates() async -> AsyncStream<LiveTranscriptionSnapshot> {
        let owner = await liveTranscription()
        return await owner.updates()
    }

    public func liveTranscriptionDidPaint(_ id: UUID, continuousNanos: UInt64) async {
        await liveTranscriptionOwner?.didPaint(id, continuousNanos: continuousNanos)
    }

    static func verifiedReviewBytes(for manifest: AudioMediaManifest, source: AudioSource,
                                    reader: MarkerAudioMediaService) async throws -> Data {
        guard manifest.source == source,
              AudioTranscriptionQueries.permitsReviewMedia(manifest) else {
            throw MarkerAudioMediaError.invalidMedia
        }
        try BackgroundProcessingContext.checkCancellation()
        return try await reader.verifiedBytes(for: manifest, recordMetrics: false)
    }

    /// Local playback and corrections can open before the companion service. Install
    /// one relay per connection even if both readers initialise at the same time.
    func observeNativeAudio() async throws {
        guard !markerAccessClosed, !liveAudioContextClosing else { throw CancellationError() }
        if let audioObservation { return try await audioObservation.value }
        let sessions = audioPrivacyOutput.wordingSessions
        let task = Task { [database, ftsEngine] in
            try await database.setSourceMutationObserver { [weak sessions] in sessions?.sourceChanged($0) }
            try await ftsEngine.setSourceMutationObserver { [weak sessions] in sessions?.sourceChanged($0) }
        }
        audioObservation = task
        do { try await task.value }
        catch { audioObservation = nil; throw error }
        guard !markerAccessClosed, !liveAudioContextClosing else { throw CancellationError() }
    }

    func localReviewAuthority() -> LocalReviewAuthority? {
        guard !liveAudioContextClosing, !markerAccessClosed else { return nil }
        return companionOwner?.localReviewAuthority
    }

    /// The background loop alone checks the store. Live reads this snapshot
    /// even when a newer AAC save has cleared the recording format banner.
    private weak var recoveryWorkOwner: LocalReviewAuthority?
    private var recoveryWorkAvailable: Bool?

    private var earlierWorkAvailable: Bool?

    enum PairedReviewAvailability: Sendable {
        case ready, checkingEarlier, waiting
    }
    private var checkingEarlier = false

    func pairedReviewAvailability(_ authority: LocalReviewAuthority,
                                  continuing: Bool = false) async -> PairedReviewAvailability {
        guard authority === localReviewAuthority(), authority.route == .recoveryOnly else { return .waiting }
        let recovery: Bool?
        if continuing {
            // Fast rechecks only advance the unfinished metadata walk. They
            // neither reconcile the catalogue nor poll the recovery queue.
            guard authority === recoveryWorkOwner, checkingEarlier, recoveryWorkAvailable == false else { return .waiting }
            recovery = false
        } else {
            recovery = try? await getAutomaticRefinementSelectionReader().hasRecoveryRecordingsForReview()
        }
        guard authority === localReviewAuthority(), !Task.isCancelled else { return .waiting }
        var earlier: Bool? = false
        var more = false
        if let scan = authority.earlier {
            earlier = try? await scan.prepare(reader: getAutomaticRefinementSelectionReader(),
                                               recoveryWaiting: recovery == true, continuing: continuing)
            if earlier == false { more = await scan.hasMoreToCheck }
        }
        guard authority === localReviewAuthority(), !Task.isCancelled else { return .waiting }
        recoveryWorkOwner = authority
        recoveryWorkAvailable = recovery
        earlierWorkAvailable = earlier
        checkingEarlier = more
        if recovery == true || earlier == true { return .ready }
        return more && recovery == false ? .checkingEarlier : .waiting
    }

    func hasRecentStandaloneQualityResult() async -> Bool {
        guard !liveAudioContextClosing, let standaloneQualityService,
              await standaloneQualityService.hasRecentUsableQualityResult() else { return false }
        return !liveAudioContextClosing
    }

    public func liveAudioHealth() async -> LiveAudioHealthSnapshot {
        let runtime = await audioSessionOwner?.snapshot().runtime
        let saves = await audioProcessing.recordingSaves
        let uncompressed = await audioProcessing.uncompressedSources
        let preparation = await audioProcessing.preparationStatus
        let companion = await companionOwner?.status()
        var notices = [companion?.qualityWorkerNotice ?? companion?.processing?.message,
                       companion?.processing?.repairNotice].compactMap { $0 }
        var attention = companion?.qualityWorkerNeedsAttention == true
        if await audioProcessing.recoveryRegistrationPending {
            notices.append("An interrupted recording still needs to be linked to its audio. Retrace will retry.")
            attention = true
        }
        let authority = localReviewAuthority()
        let checkedRecovery = authority?.route == .recoveryOnly && authority === recoveryWorkOwner
        let localRecovery = checkedRecovery && recoveryWorkAvailable == true
        if checkedRecovery && recoveryWorkAvailable == nil {
            notices.append("Couldn’t check this Mac’s recovery recordings. Retrying.")
            attention = true
        }
        let localEarlier = checkedRecovery && earlierWorkAvailable == true
        if checkedRecovery && checkingEarlier {
            notices.append("Checking earlier recordings on this Mac.")
        }
        if checkedRecovery && earlierWorkAvailable == nil {
            notices.append("Couldn’t check earlier recordings on this Mac. Retrying.")
            attention = true
        }
        if authority?.route == .standalone || localRecovery || localEarlier {
            if localEarlier { notices.append("Earlier recordings are waiting for review on this Mac.") }
            if localRecovery { notices.append("Recovery recordings are waiting for review on this Mac.") }
            if !AppCoordinator.shouldStartAutomaticRefinementLoop() {
                notices.append("Automatic transcript review is off.")
            } else if audioRefinement == nil || audioContextualRefinement == nil {
                notices.append("Local review unavailable. Check the Whisper Turbo model in Settings.")
                attention = true
            } else {
                let status = await backgroundProcessing.automaticReviewStatus()
                let fault = await standaloneQualityService?.reviewFault
                if let fault {
                    attention = true
                    switch fault {
                    case .model:
                        notices.append("The local speech model couldn’t start. Check Whisper Turbo in Settings.")
                    case .recognition:
                        notices.append("The last local transcript check failed. The saved wording is unchanged.")
                    }
                }
                if fault == nil || status != .idle {
                    notices.append(Self.localAudioReviewNotice(status))
                }
            }
        }
        return .init(runtime: runtime, microphoneLastSavedAt: saves.dates[.microphone],
                     systemLastSavedAt: saves.dates[.system], recordingSaveFailures: saves.failures,
                     workerNotice: notices.isEmpty ? nil : notices.joined(separator: " · "),
                     qualityWorkerNeedsAttention: attention,
                     pendingBySource: preparation?.pendingBySource ?? [:],
                     pendingCountsAreLowerBounds: preparation?.hasMorePending == true,
                     uncompressedSources: uncompressed)
    }

    static func localAudioReviewNotice(_ status: BackgroundProcessingGovernor.AutomaticReviewStatus) -> String {
        switch status {
        case .idle:
            return "This Mac checks recent speech during pauses and revisits uncertain words with context."
        case .admitted:
            return "Checking saved speech on this Mac."
        case .waiting(let reason):
            let condition: String
            switch reason {
            case .cpuLoad: condition = "the Mac’s CPU load to ease"
            case .measurements: condition = "current CPU measurements"
            case .temperature: condition = "the Mac to cool down"
            case .memory: condition = "memory pressure to ease"
            case .resourcePressure: condition = "memory or temperature to recover"
            case .captureStorage: condition = "saved screen captures to be processed"
            case .activityMeasurement: condition = "macOS to report activity"
            case .activeInput: condition = "a pause in Mac activity"
            case .liveSpeech: condition = "a pause in live speech"
            case .cooldown: condition = "the pause between review turns to end"
            case .longerPause: condition = "a longer pause after two checks ran out of time"
            case .lowPowerMode: condition = "a longer idle period in Low Power Mode"
            case .macOS: condition = "macOS background time"
            case .admission: condition = "its next turn"
            }
            return "Local transcript review is waiting for \(condition)."
        }
    }

    public func setLiveTranscriptionEnabled(_ enabled: Bool) async {
        guard !markerAccessClosed else { return }
        if !enabled { windowedRecordingExcerpts?.revokeSavedComparisons(for: [.microphone, .system]) }
        UserDefaults.standard.set(enabled, forKey: "liveMicrophoneDraftTrialEnabled")
        let owner = await liveTranscription()
        if enabled { await voiceMarkerOwner?.setSharedPreviewEnabled(true) }
        await owner.setEnabled(enabled)
        if !enabled { await voiceMarkerOwner?.setSharedPreviewEnabled(false) }
    }

    func setWindowedSavedExcerptsEnabled(_ enabled: Bool, in defaults: UserDefaults = .standard) async {
        defaults.set(enabled, forKey: WindowedRecordingExcerpts.preferenceKey)
        windowedRecordingExcerpts?.setEnabled(enabled)
        await liveTranscriptionOwner?.useSavedWindows(windowedRecordingExcerpts)
    }

    static func windowedSavedExcerptsEnabled(in defaults: UserDefaults = .standard) -> Bool {
        // Live itself is opt-in. Honour an explicit choice to keep local preview words transient.
        (defaults.object(forKey: WindowedRecordingExcerpts.preferenceKey) as? Bool) ?? true
    }

    static func nativeSavedDraftsEnabled(in defaults: UserDefaults = .standard) -> Bool {
        (defaults.object(forKey: "nativeFirstPassReuseTrialEnabled") as? Bool) ?? true
    }

    /// Explicit user action from Live: Apple speech assets are granted per app, so
    /// drafts stay in `missingAssets` until Retrace itself requests them once.
    public func prepareLiveTranscriptionAssets() async throws {
        guard !markerAccessClosed else { throw AudioSessionError.closed }
        guard #available(macOS 26.0, *) else { throw VoiceRecognitionError.unavailable }
        try await NativeStreamingSpeechService.prepareAssets()
        let owner = await liveTranscription()
        await owner.setEnabled(UserDefaults.standard.bool(forKey: "liveMicrophoneDraftTrialEnabled"))
    }

    public func pauseVoiceMarkers() async { await voiceMarkerOwner?.setRecording(false) }

    /// Stop both publications before the audio owner drains already accepted
    /// PCM. Neither recogniser is created just to stop a recording.
    func pauseAudioRecognition() async {
        await Self.pauseAudioRecognition(live: liveTranscriptionOwner, markers: voiceMarkerOwner)
    }

    nonisolated static func pauseAudioRecognition(live: LiveTranscriptionController?, markers: VoiceMarkerController?) async {
        async let liveStop: Void? = live?.setRecording(false)
        await markers?.setRecording(false)
        _ = await liveStop
    }

    func audioSession(pipeline: AudioSessionOwner.Pipeline) async throws -> AudioSessionOwner {
        guard !markerAccessClosed else { throw AudioSessionError.closed }
        if let audioSessionOwner { return audioSessionOwner }
        let store = try await timelineMarkers().audioSessionSettingsStore()
        guard !markerAccessClosed else { throw AudioSessionError.closed }
        if let audioSessionOwner { return audioSessionOwner }
        let savedConsent = UserDefaults.standard.object(forKey: Self.meetingConsentKey) as? Bool
        let base = audioCaptureConfig.withMeetingAudioConsent(savedConsent ?? audioCaptureConfig.hasConsentedToMeetingRecording)
        let owner = AudioSessionOwner(store: store, baseConfig: base, pipeline: pipeline,
            restrictSavedReads: { [windowedRecordingExcerpts] settings in
                windowedRecordingExcerpts?.applySourceRestrictions(settings)
            })
        audioSessionOwner = owner
        return owner
    }

    static let meetingConsentKey = "recordMeetingAudioWithLocalConsent"

    func pauseAudioSession() async throws {
        try await audioSessionOwner?.setRecordingRequested(false)
    }

    /// Cheap status only; unlike voiceMarkers(), this never initializes recognition.
    public func existingVoiceMarkerStatus() async -> VoiceMarkerStatus? {
        await voiceMarkerOwner?.status()
    }

    /// Looking up saved audio requires only the registered context store. Capture
    /// owns recognition observers and installs its writer separately.
    func stopPrivacyAudioOutputs() async throws {
        await liveTranscriptionOwner?.setRecording(false)
        await voiceMarkerOwner?.setRecording(false)
        await markerAudioPlayback?.stop()
        await companionTurnPlaybackOwner?.stop()
    }

    func registeredAudioReader() throws -> MarkerAudioMediaService {
        guard !markerAccessClosed, let adapter = dataAdapter else { throw ContextStoreError.closed }
        if let markerAudioMedia { return markerAudioMedia }
        let media = MarkerAudioMediaService(storageRoot: URL(fileURLWithPath: storageConfig.expandedStorageRootPath, isDirectory: true),
            markers: try timelineMarkers(), nativeStoreID: { try await adapter.evidenceStoreID(source: .native) },
            output: audioPrivacyOutput, check: { [database] manifest in try await database.requireAudioPrivacyAccess(to: manifest) },
            registerClock: { [database] manifest in try await database.registerAudioPrivacyClock(manifest) })
        markerAudioMedia = media
        return media
    }

    func conversationOverlapWhisper() -> WhisperCppTranscriptionService? {
        transcriptionService as? WhisperCppTranscriptionService
    }

    func windowedQualityReader() -> WindowedExcerptQualityReader {
        WindowedExcerptQualityReader(agreement: audioPrivacyOutput.readingAgreement,
            privacyPermit: { [audioPrivacyOutput] in try audioPrivacyOutput.permit() },
            registeredOriginal: { [weak self] path in
                guard let self else { throw MarkerAudioMediaError.unavailable }
                let permit = try self.audioPrivacyOutput.permit()
                let present = try await self.timelineMarkers().audioManifest(relativePath: path, recordMetrics: false) != nil
                return try permit.withAdmission { present }
            }) { [weak self] batch in
            guard let self else { throw MarkerAudioMediaError.unavailable }
            return try await self.readWindowedQualityAudio(batch)
        }
    }

    private func readWindowedQualityAudio(_ batch: UntranscribedBatch) async throws -> (manifest: AudioMediaManifest, bytes: Data) {
        guard let connection = await database.getConnection() else {
            throw MarkerAudioMediaError.unavailable
        }
        let queries = AudioTranscriptionQueries(db: connection)
        let markers = try timelineMarkers(), media = try registeredAudioReader()
        return try await WindowedExcerptAudio.readRegistered(batch, storeID: database.activityStoreID(),
            queries: queries, markers: markers, media: media)
    }

    public func markerMedia() async throws -> MarkerAudioMediaService {
        guard !markerAccessClosed else { throw ContextStoreError.closed }
        _ = try await voiceMarkers()
        guard !markerAccessClosed, let markerAudioMedia else { throw ContextStoreError.closed }
        return markerAudioMedia
    }

    public func markerPlayback() async throws -> MarkerAudioPlayback {
        guard !markerAccessClosed else { throw ContextStoreError.closed }
        if let markerAudioPlayback { return markerAudioPlayback }
        let media = try await markerMedia()
        guard !markerAccessClosed else { throw ContextStoreError.closed }
        if let markerAudioPlayback { return markerAudioPlayback }
        let owner = MarkerAudioPlayback(media: media, markers: try timelineMarkers())
        markerAudioPlayback = owner
        return owner
    }

    func companionTurnPlayback(controller: CompanionController) async throws -> CompanionTurnPlayback {
        guard !markerAccessClosed, companionOwner === controller else { throw CompanionError.closed }
        if let companionTurnPlaybackOwner { return companionTurnPlaybackOwner }
        let media = try await markerMedia()
        guard !markerAccessClosed, companionOwner === controller else { throw CompanionError.closed }
        if let companionTurnPlaybackOwner { return companionTurnPlaybackOwner }
        // Register a stable controller drain before publishing any player. Every
        // competing initializer installs the same semantics, so a losing candidate
        // cannot replace retention's callback with a different player instance.
        await retentionManager.setSourceMutationDrain { [weak controller] in await controller?.drainSpeakerOutput() }
        guard !markerAccessClosed, companionOwner === controller else { throw CompanionError.closed }
        if let companionTurnPlaybackOwner { return companionTurnPlaybackOwner }
        let owner = CompanionTurnPlayback(controller: controller, media: media)
        companionTurnPlaybackOwner = owner
        return owner
    }

    /// A fresh native store can serve saved drafts before a speaker library exists.
    func hasStoredSpeakerHistory() throws -> Bool {
        let path = URL(fileURLWithPath: storageConfig.expandedStorageRootPath)
            .appendingPathComponent("context/companion/delivery").path
        var info = stat()
        guard lstat(path, &info) == 0 else {
            if errno == ENOENT { return false }
            throw CompanionError.unsafeStorage
        }
        guard (info.st_mode & S_IFMT) == S_IFDIR else { throw CompanionError.unsafeStorage }
        return true
    }

    /// Only an explicitly saved configuration activates remote delivery.
    func companionOwners(recall: ProgressiveRecallService,
                         policy: @escaping @Sendable () async throws -> Void) async throws
        -> (CompanionController, CompanionSettingsService) {
        guard !markerAccessClosed, let adapter = dataAdapter else { throw ContextStoreError.closed }
        if let companionOwner, let companionSettingsOwner { return (companionOwner, companionSettingsOwner) }
        let media = try registeredAudioReader()
        let nativeID = try await adapter.evidenceStoreID(source: .native)
        guard !markerAccessClosed else { throw ContextStoreError.closed }
        if let companionOwner, let companionSettingsOwner { return (companionOwner, companionSettingsOwner) }
        let database = self.database
        let qualityGovernor = backgroundProcessing
        let routingRoot = URL(fileURLWithPath: storageConfig.expandedStorageRootPath, isDirectory: true)
            .appendingPathComponent("context/companion/execution-routing", isDirectory: true)
        let owner = CompanionController(
            storageRoot: URL(fileURLWithPath: storageConfig.expandedStorageRootPath, isDirectory: true)
                .appendingPathComponent("context/companion", isDirectory: true),
            nativeStoreID: nativeID, databasePath: databasePath, adapter: adapter, recall: recall,
            markers: try timelineMarkers(), verifiedBytes: { manifest in
                // Companion objects currently have an AAC-only contract.
                guard !manifest.hasRecoveryPCMOrigin else { throw CompanionError.unsafeStorage }
                return try await media.verifiedBytes(for: manifest)
            }, policy: policy,
            metric: { action, outcome in
                // Action/outcome originate from fixed App enums/literals; never retain evidence or credentials.
                guard ["configured", "operation", "speaker_correction"].contains(action),
                      ["ready", "succeeded", "saved"].contains(outcome) else { return }
                let bytes = try? JSONEncoder().encode(["action": action, "outcome": outcome])
                if let bytes, let metadata = String(data: bytes, encoding: .utf8) {
                    try? await database.recordMetricEvent(metricType: .companionAction, metadata: metadata)
                }
            }, transportWrapper: { remote in
                CompanionLocalRuntime.wrap(remote, root: routingRoot,
                    nativeStoreID: nativeID, governor: qualityGovernor)
            })
        let settings = CompanionSettingsService(controller: owner, nativeStoreID: nativeID)
        // Writer callbacks only revoke a cheap transmission epoch. They never perform a read,
        // enqueue inference, or enter an App actor while SQLite owns its connection mutex.
        try await observeNativeAudio()
        audioPrivacyOutput.wordingSessions.attach(owner)
        let installed = await audioProcessing.setCommittedBatchHandler { receipt in
            guard receipt.source.isNativeCaptureTrack else { return }
            // The durable enrollment/candidate ledger owns delivery. This callback
            // accelerates it; a missed callback cannot lose eligible saved speech.
            owner.textCommitted()
        }
        guard installed, !markerAccessClosed else {
            try await settings.close()
            throw CompanionError.unavailable
        }
        companionOwner = owner; companionSettingsOwner = settings
        return (owner, settings)
    }

    /// Get database statistics
    public func getDatabaseStats() async throws -> DatabaseStatistics {
        try await database.getStatistics()
    }

    /// Get app session count (distinct from video segment count)
    public func getAppSessionCount() async throws -> Int {
        try await database.getAppSessionCount()
    }

    /// Get quick database statistics (single query, for feedback diagnostics)
    public func getDatabaseStatsQuick() async throws -> (frameCount: Int, sessionCount: Int) {
        try await database.getStatisticsQuick()
    }

    /// Get search statistics
    public func getSearchStats() async -> SearchStatistics {
        await search.getStatistics()
    }

    /// Get capture statistics
    public func getCaptureStats() async -> CaptureStatistics {
        await capture.getStatistics()
    }

    /// Get processing statistics
    public func getProcessingStats() async -> ProcessingStatistics {
        await processing.getStatistics()
    }
}

// MARK: - Default Configurations

extension StorageConfig {
    public static var `default`: StorageConfig {
        // Read settings from UserDefaults (synced with Settings UI)
        // Defaults: retention = forever (0/nil), storage = unlimited (500GB max)
        let defaults = UserDefaults(suiteName: "io.retrace.app") ?? .standard
        let retentionDays = defaults.object(forKey: "retentionDays") as? Int ?? 0
        let maxStorageGB = defaults.object(forKey: "maxStorageGB") as? Double ?? 500.0

        return StorageConfig(
            storageRootPath: AppPaths.storageRoot,
            retentionDays: retentionDays == 0 ? nil : retentionDays, // 0 = forever
            maxStorageGB: maxStorageGB,
            segmentDurationSeconds: 300  // 5 minutes
        )
    }
}

extension CaptureConfig {
    public static var `default`: CaptureConfig {
        if let saved = CaptureSettingsPersistence.application.load() { return saved }
        // Read settings from UserDefaults (synced with Settings UI)
        let defaults = UserDefaults(suiteName: "io.retrace.app") ?? .standard
        let captureIntervalSeconds = defaults.object(forKey: "captureIntervalSeconds") as? Double ?? 2.0
        // TODO: Re-enable once private window detection is more reliable
        // Currently disabled because detection has false positives and doesn't reliably detect incognito
        let excludePrivateWindows = defaults.object(forKey: "excludePrivateWindows") as? Bool ?? false
        // excludeCursor = true means hide cursor, so showCursor = !excludeCursor
        let excludeCursor = defaults.object(forKey: "excludeCursor") as? Bool ?? false
        let showCursor = !excludeCursor
        // Delete duplicate frames setting controls adaptive capture (deduplication)
        // Default to true - deduplication enabled by default
        let deleteDuplicateFrames = defaults.object(forKey: "deleteDuplicateFrames") as? Bool ?? true
        // Deduplication threshold - how similar frames must be to be considered duplicates
        let deduplicationThreshold = defaults.object(forKey: "deduplicationThreshold") as? Double ?? CaptureConfig.defaultDeduplicationThreshold

        // Parse excluded apps from settings (stored as JSON array of ExcludedAppInfo)
        var excludedBundleIDs: Set<String> = ["com.apple.loginwindow"] // Always exclude login screen
        if let excludedAppsString = defaults.string(forKey: "excludedApps"),
           !excludedAppsString.isEmpty,
           let data = excludedAppsString.data(using: .utf8) {
            // Decode the JSON array and extract bundle IDs
            struct ExcludedAppInfo: Codable {
                let bundleID: String
            }
            if let apps = try? JSONDecoder().decode([ExcludedAppInfo].self, from: data) {
                for app in apps {
                    excludedBundleIDs.insert(app.bundleID)
                }
            }
        }

        let redactWindowTitlePatterns = parseRedactionPatterns(defaults.string(forKey: "redactWindowTitlePatterns"))
        let redactBrowserURLPatterns = parseRedactionPatterns(defaults.string(forKey: "redactBrowserURLPatterns"))

        // Capture on window change - instantly capture when switching apps/windows
        let captureOnWindowChange = defaults.object(forKey: "captureOnWindowChange") as? Bool ?? true

        return CaptureConfig(
            captureIntervalSeconds: captureIntervalSeconds,
            adaptiveCaptureEnabled: deleteDuplicateFrames, // Controlled by "Delete duplicate frames" setting
            deduplicationThreshold: deduplicationThreshold, // Controlled by "Similarity threshold" slider in settings
            maxResolution: .uhd4K,
            excludedAppBundleIDs: excludedBundleIDs,
            excludePrivateWindows: excludePrivateWindows,
            showCursor: showCursor,
            redactWindowTitlePatterns: redactWindowTitlePatterns,
            redactBrowserURLPatterns: redactBrowserURLPatterns,
            captureOnWindowChange: captureOnWindowChange
        )
    }

    private static func parseRedactionPatterns(_ raw: String?) -> [String] {
        guard let raw, !raw.isEmpty else { return [] }
        return raw
            .split(whereSeparator: { $0 == "," || $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}

extension ProcessingConfig {
    public static var `default`: ProcessingConfig {
        ProcessingConfig(
            accessibilityEnabled: false,  // Disabled - reads live screen, not video frames
            ocrAccuracyLevel: .accurate,
            recognitionLanguages: ["en-US"],
            minimumConfidence: 0.5
        )
    }
}

extension SearchConfig {
    public static var `default`: SearchConfig {
        SearchConfig(
            semanticSearchEnabled: false,  // Semantic search disabled
            defaultResultLimit: 50,
            minimumRelevanceScore: 0.1
        )
    }
}


// MARK: - Errors

private struct ServiceCleanupFailure: Error {
    let failures: [any Error]
}

enum ServiceError: Error {
    case databaseNotReady
}
