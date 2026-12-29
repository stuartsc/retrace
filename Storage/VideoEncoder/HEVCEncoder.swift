import AVFoundation
import CoreMedia
import Foundation
import VideoToolbox
import Shared

/// HEVC encoder using AVAssetWriter for proper MP4/MOV container format.
/// This ensures frames can be seeked and read reliably with AVAssetImageGenerator.
///
/// Availability and requested selection are reported separately; AVAssetWriter does not expose its VTSession.
public actor HEVCEncoder {
    private var assetWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var isFinalized = false
    private var closeFailure: StorageModuleError?
    private var outputURL: URL?
    private var segmentStartTime: Date?
    public enum HardwareSelection: String, Sendable {
        case automatic, preferHardware, requireHardware, softwareOnly
    }

    public struct AccelerationStatus: Sendable {
        public let selection: HardwareSelection
        /// nil means the encoder inventory has not been queried or that query failed.
        public let hardwareAvailable: Bool?
        /// AVAssetWriter does not expose VTSessionCopyProperty; availability is not actual use.
        public let actualHardwareUse: Bool?
        /// Permission to fall back, not proof that software was selected.
        public let softwareFallbackPermitted: Bool
    }

    private let hardwareSelection: HardwareSelection
    private let readyLimit: Duration
    private let isReady: @Sendable (AVAssetWriterInput) -> Bool
    private var hardwareAvailable: Bool?

    // Store initialization parameters for potential re-initialization if file is deleted
    private var initWidth: Int = 0
    private var initHeight: Int = 0
    private var initConfig: VideoEncoderConfig?

    // Fragment tracking for logging
    private var lastLoggedFileSize: Int64 = 0
    private var frameCount: Int = 0
    private var fragmentCount: Int = 0

    // Track how many frames have been confirmed flushed to disk
    // This is updated when a fragment write is detected (file size increase > 1KB)
    private var flushedFrameCount: Int = 0

    public init(selection: HardwareSelection = .automatic) {
        self.init(selection: selection, readyLimit: .seconds(5), isReady: { $0.isReadyForMoreMediaData })
    }

    init(selection: HardwareSelection = .automatic, readyLimit: Duration,
         isReady: @escaping @Sendable (AVAssetWriterInput) -> Bool) {
        self.hardwareSelection = selection
        self.readyLimit = readyLimit
        self.isReady = isReady
    }

    /// These supported VideoToolbox keys belong at the top level of AVVideoSettings,
    /// beneath AVVideoEncoderSpecificationKey, never in compression properties.
    static func encoderSpecification(for selection: HardwareSelection) -> [String: Any]? {
        switch selection {
        case .automatic: return nil // Preserve the existing platform choice.
        case .preferHardware:
            return [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: true]
        case .requireHardware:
            return [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String: true]
        case .softwareOnly:
            return [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: false]
        }
    }

    /// Check if hardware encoding is available for the given codec
    private static func isHardwareEncodingAvailable(for codecType: CMVideoCodecType) -> Bool? {
        // Query VideoToolbox for hardware encoder support
        var encoderListOut: CFArray?
        let status = VTCopyVideoEncoderList(nil, &encoderListOut)

        guard status == noErr, let encoderList = encoderListOut as? [[String: Any]] else {
            return nil
        }

        // Look for hardware encoder matching our codec
        for encoder in encoderList {
            if let encoderID = encoder[kVTVideoEncoderList_CodecType as String] as? UInt32,
               let isHardwareAccelerated = encoder[kVTVideoEncoderList_IsHardwareAccelerated as String] as? Bool,
               encoderID == codecType,
               isHardwareAccelerated {
                return true
            }
        }

        return false
    }

    public func initialize(width: Int, height: Int, config: VideoEncoderConfig, outputURL: URL, segmentStartTime: Date) throws {
        guard assetWriter == nil else { return }

        self.outputURL = outputURL
        self.segmentStartTime = segmentStartTime
        self.initWidth = width
        self.initHeight = height
        self.initConfig = config

        // Remove any existing file (should only happen if re-using a path, which shouldn't occur)
        if FileManager.default.fileExists(atPath: outputURL.path) {
            Log.warning("🗑️ [HEVCEncoder.initialize] Removing existing file at: \(outputURL.path)", category: .storage)
            do {
                try FileManager.default.removeItem(at: outputURL)
            } catch {
                Log.warning("[HEVCEncoder] Could not remove existing file: \(outputURL.lastPathComponent) | Error: \(error.localizedDescription)", category: .storage)
                // Continue - we'll try to overwrite
            }
        }

        // Configure video codec
        let codecType: AVVideoCodecType = (config.codec == .h264) ? .h264 : .hevc
        let cmCodecType: CMVideoCodecType = (config.codec == .h264) ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC

        // Inventory cannot prove which encoder this writer will select.
        self.hardwareAvailable = Self.isHardwareEncodingAvailable(for: cmCodecType)
        let availability = hardwareAvailable.map { $0 ? "available" : "unavailable" } ?? "unknown"
        let fallback = hardwareSelection == .automatic || hardwareSelection == .preferHardware
        Log.info("Video encoder hardware=\(availability), selection=\(hardwareSelection.rawValue), actualUse=unverified, softwareFallbackPermitted=\(fallback)", category: .storage)

        // Create AVAssetWriter with MP4 format
        let writer: AVAssetWriter
        do { writer = try AVAssetWriter(url: outputURL, fileType: .mp4) } catch {
            throw StorageModuleError.encodingFailed(underlying: "Cannot create writer: \(error.localizedDescription)")
        }

        // Video output settings
        // Automatic selection preserves existing behavior. Explicit requests use the
        // supported top-level encoder specification rather than compressionProperties.

        // Use quality-based encoding (CRF-style) for consistent quality regardless of content complexity
        // AVVideoQualityKey: 0.0 = max compression (lowest quality), 1.0 = min compression (highest quality)
        let quality = config.quality
        Log.info("Video encoder using quality-based encoding: \(quality) for \(width)x\(height)", category: .storage)

        var compressionProperties: [String: Any] = [
            AVVideoQualityKey: quality,
            AVVideoMaxKeyFrameIntervalKey: 30,  // Keyframe every 30 frames (like Rewind) for better compression
            // Enable frame reordering (B-frames) for better compression efficiency.
            AVVideoAllowFrameReorderingKey: true,
            AVVideoExpectedSourceFrameRateKey: 30
        ]

        // Add profile level - must use String for HEVC
        if codecType == .hevc {
            compressionProperties[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main_AutoLevel as String
        } else {
            compressionProperties[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
        }

        var videoSettings: [String: Any] = [
            AVVideoCodecKey: codecType,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: compressionProperties
        ]

        if let specification = Self.encoderSpecification(for: hardwareSelection) {
            videoSettings[AVVideoEncoderSpecificationKey] = specification
        }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        // Live capture source: enable real-time mode to reduce deep internal buffering.
        input.expectsMediaDataInRealTime = true

        // Create pixel buffer adaptor
        let sourcePixelBufferAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height
        ]

        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: sourcePixelBufferAttributes
        )

        guard writer.canAdd(input) else {
            throw StorageModuleError.encodingFailed(underlying: "Cannot add video input to writer")
        }

        writer.add(input)

        // Enable movie fragment interval for incremental readability
        // This writes moof/mdat pairs every 0.1 seconds of video time, allowing AVAssetImageGenerator
        // to read frames before finalization. With 2-second capture intervals and 30fps encoding,
        // each frame is 1/30s of video time, so first fragment writes after ~3 frames (~6 real seconds)
        writer.movieFragmentInterval = CMTime(seconds: 0.1, preferredTimescale: 600)

        // Add metadata including segment start time
        let metadataItem = AVMutableMetadataItem()
        metadataItem.identifier = .quickTimeMetadataCreationDate
        metadataItem.dataType = kCMMetadataBaseDataType_RawData as String

        // Use ISO 8601 date format for creation date
        let dateFormatter = ISO8601DateFormatter()
        dateFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let dateString = dateFormatter.string(from: segmentStartTime)
        metadataItem.value = dateString as NSString

        writer.metadata = [metadataItem]

        // Start writing session
        guard writer.startWriting() else {
            throw StorageModuleError.encodingFailed(underlying: "Failed to start writing: \(writer.error?.localizedDescription ?? "unknown")")
        }

        writer.startSession(atSourceTime: .zero)

        self.assetWriter = writer
        self.videoInput = input
        self.adaptor = adaptor
        self.isFinalized = false
        self.closeFailure = nil
        self.frameCount = 0
        self.fragmentCount = 0
        self.lastLoggedFileSize = 0
        self.flushedFrameCount = 0

        Log.info("Video encoder initialized with movieFragmentInterval=0.1s (frames readable after ~3 captures)", category: .storage)
    }

    public func encode(pixelBuffer: CVPixelBuffer, timestamp: CMTime) async throws {
        guard var input = videoInput, var adaptor = adaptor, !isFinalized else {
            Log.error("[HEVCEncoder] encode() called but encoder is in bad state: videoInput=\(videoInput != nil), adaptor=\(self.adaptor != nil), isFinalized=\(isFinalized), frameCount=\(frameCount), outputURL=\(outputURL?.lastPathComponent ?? "nil")", category: .storage)
            throw StorageModuleError.encodingFailed(underlying: "Encoder not initialized or finalized")
        }

        // Check if the output file still exists - it may have been deleted by another process
        // If deleted, recreate the encoder to continue writing
        if let url = outputURL, !FileManager.default.fileExists(atPath: url.path) {
            Log.warning("⚠️ Video file was deleted externally, recreating encoder: \(url.path)", category: .storage)
            try await recreateEncoder()

            // Re-fetch input and adaptor after recreation
            guard let newInput = videoInput, let newAdaptor = self.adaptor else {
                throw StorageModuleError.encodingFailed(underlying: "Failed to recreate encoder after file deletion")
            }
            input = newInput
            adaptor = newAdaptor
        }

        // Time awake, not a count of sleeps: on a stalled Mac a 1 ms sleep can take seconds.
        // The clock is read before each look, so the encoder always gets one more after the limit.
        let deadline = SuspendingClock.now.advanced(by: readyLimit)
        while true {
            let expired = SuspendingClock.now >= deadline
            if isReady(input) { break }
            if expired {
                Log.error("[HEVCEncoder] Encoder timeout: isReadyForMoreMediaData never became true after \(readyLimit), auto-finalizing. frameCount=\(frameCount), outputURL=\(outputURL?.lastPathComponent ?? "nil")", category: .storage)
                do { try await finalize() } catch { throw StorageModuleError.encoderTimedOut(videoClosed: false) }
                throw StorageModuleError.encoderTimedOut(videoClosed: true)
            }
            try await Task.sleep(for: .nanoseconds(Int64(1_000_000)), clock: .continuous) // 1ms
        }

        guard adaptor.append(pixelBuffer, withPresentationTime: timestamp) else {
            Log.error("[HEVCEncoder] adaptor.append() failed at frameCount=\(frameCount), timestamp=\(timestamp.seconds)s, writerStatus=\(assetWriter?.status.rawValue ?? -1), outputURL=\(outputURL?.lastPathComponent ?? "nil")", category: .storage)
            throw StorageModuleError.encodingFailed(underlying: "Failed to append pixel buffer")
        }

        frameCount += 1

        // Check if a new fragment was written by monitoring file size changes
        // Fragments are written every ~4 seconds of video time
        if let url = outputURL {
            // Also check if file was deleted after append - if so, recreate immediately
            // This minimizes frame loss to at most 1 frame
            if !FileManager.default.fileExists(atPath: url.path) {
                Log.warning("⚠️ Video file deleted after append, recreating encoder: \(url.path)", category: .storage)
                try await recreateEncoder()
                return
            }

            let currentSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
            let sizeIncrease = currentSize - lastLoggedFileSize

            // A fragment write typically causes a significant size jump (>1KB)
            // Log when we detect a new fragment has been flushed to disk
            if sizeIncrease > 1024 && lastLoggedFileSize > 0 {
                fragmentCount += 1
                // The fragment we just detected was written BEFORE this frame's append
                // With B-frame reordering, we can't be certain the previous frame is in the fragment either
                // frameCount is already incremented (includes current frame), so:
                // - frameCount-1 = index of current frame (not yet flushed)
                // - frameCount-2 = index of previous frame (may not be flushed due to B-frames)
                // To be safe, only mark frames up to frameCount-2 as flushed
                // This means indices 0 to frameCount-3 are readable (< frameCount-2)
                flushedFrameCount = max(0, frameCount - 2)
                Log.info("📦 Fragment \(fragmentCount) written: +\(sizeIncrease / 1024)KB (total: \(currentSize / 1024)KB, \(flushedFrameCount) frames flushed, video time: \(String(format: "%.1f", timestamp.seconds))s) - frames now readable!", category: .storage)
                lastLoggedFileSize = currentSize
            } else if lastLoggedFileSize == 0 && currentSize > 0 {
                // First write - initialization
                lastLoggedFileSize = currentSize
            }
        }
    }

    public func finalize() async throws {
        // Returning would tell the caller the video is safe, and its recovery folder would be deleted.
        if let closeFailure { throw closeFailure }
        guard let writer = assetWriter, let input = videoInput, !isFinalized else { return }

        let preSize = (try? FileManager.default.attributesOfItem(atPath: outputURL?.path ?? "")[.size] as? Int64) ?? 0

        Log.info("[HEVCEncoder] Finalizing: outputURL=\(outputURL?.lastPathComponent ?? "nil"), frameCount=\(frameCount), fragmentCount=\(fragmentCount), preFinalizeSize=\(preSize / 1024)KB, writerStatus=\(writer.status.rawValue)", category: .storage)

        isFinalized = true
        input.markAsFinished()
        await writer.finishWriting()

        if writer.status == .failed {
            let failure = StorageModuleError.encodingFailed(underlying: "Writer failed: \(writer.error?.localizedDescription ?? "unknown")")
            closeFailure = failure
            throw failure
        }

        let postSize = (try? FileManager.default.attributesOfItem(atPath: outputURL?.path ?? "")[.size] as? Int64) ?? 0
        Log.info("✅ Video finalized: \(frameCount) frames, \(fragmentCount) fragments written during recording, final size: \(postSize / 1024)KB (defragmented: +\((postSize - preSize) / 1024)KB)", category: .storage)

        assetWriter = nil
        videoInput = nil
        adaptor = nil
    }

    /// Recreate the encoder if the output file was deleted externally
    /// This preserves the frame count so timestamps continue correctly
    private func recreateEncoder() async throws {
        guard let url = outputURL,
              let startTime = segmentStartTime,
              let config = initConfig else {
            throw StorageModuleError.encodingFailed(underlying: "Cannot recreate encoder: missing initialization parameters")
        }

        // Clean up old writer without deleting file (it's already gone)
        if let writer = assetWriter {
            videoInput?.markAsFinished()
            await writer.finishWriting()
        }

        // Clear state but preserve frame count for correct timestamps
        let savedFrameCount = frameCount
        assetWriter = nil
        videoInput = nil
        adaptor = nil
        isFinalized = false
        fragmentCount = 0
        lastLoggedFileSize = 0

        // Reinitialize with same parameters
        try initialize(width: initWidth, height: initHeight, config: config, outputURL: url, segmentStartTime: startTime)

        // Restore frame count so timestamps continue from where we left off
        frameCount = savedFrameCount

        Log.info("✅ Encoder recreated successfully, continuing from frame \(frameCount)", category: .storage)
    }

    public func reset() async {
        if let writer = assetWriter {
            videoInput?.markAsFinished()
            await writer.finishWriting()
        }
        assetWriter = nil
        videoInput = nil
        adaptor = nil
        isFinalized = false
        closeFailure = nil
        hardwareAvailable = nil
        if let url = outputURL {
            try? FileManager.default.removeItem(at: url)
        }
        outputURL = nil
        segmentStartTime = nil
    }

    public func accelerationStatus() -> AccelerationStatus {
        AccelerationStatus(selection: hardwareSelection, hardwareAvailable: hardwareAvailable,
            actualHardwareUse: nil,
            softwareFallbackPermitted: hardwareSelection == .automatic || hardwareSelection == .preferHardware)
    }

    /// Compatibility predicate: false also means unverified, never proof of software use.
    @available(*, deprecated, message: "Use accelerationStatus() to distinguish availability from verified use")
    public func isHardwareAccelerated() -> Bool {
        accelerationStatus().actualHardwareUse == true
    }

    /// Returns true if at least one fragment has been written to disk
    /// The fragmented MP4 is only readable after the first fragment is flushed
    public func hasFragmentWritten() -> Bool {
        return fragmentCount > 0
    }

    /// Returns the number of frames that have been confirmed flushed to disk
    /// Frames with index < this value are guaranteed to be readable from the video file
    public func framesFlushedToDisk() -> Int {
        return flushedFrameCount
    }
}
