// Run with "swift scripts/audio_storage_audit/mac_media_probe.swift" on a Mac.
// Reads no captures. One synthesised frame per session. The result describes
// only this process, format, resolution and configuration. Exit status tests
// hardware HEVC only. Audio inventory is advisory, including missing encoders.
import Foundation
import VideoToolbox
import AudioToolbox

private final class Output: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes = 0
    func record(_ count: Int) { lock.lock(); bytes += count; lock.unlock() }
    func total() -> Int { lock.lock(); defer { lock.unlock() }; return bytes }
}

private func video(width: Int, height: Int) -> Bool {
    let spec = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary
    let label = "HEVC \(width)x\(height)"
    var session: VTCompressionSession?
    let status = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
        codecType: kCMVideoCodecType_HEVC, encoderSpecification: spec, imageBufferAttributes: nil,
        compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &session)
    guard status == noErr, let session else { print(label, "creation error", status); return false }
    defer { VTCompressionSessionInvalidate(session) }
    let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
    var input: CVPixelBuffer?
    guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attrs, &input) == kCVReturnSuccess,
          let input, CVPixelBufferLockBaseAddress(input, []) == kCVReturnSuccess else { return false }
    if let base = CVPixelBufferGetBaseAddress(input) {
        memset(base, 127, height * CVPixelBufferGetBytesPerRow(input))
    } else {
        CVPixelBufferUnlockBaseAddress(input, [])
        return false
    }
    CVPixelBufferUnlockBaseAddress(input, [])
    let output = Output()
    let encode = VTCompressionSessionEncodeFrame(session, imageBuffer: input,
        presentationTimeStamp: .zero, duration: CMTime(value: 1, timescale: 30),
        frameProperties: nil, infoFlagsOut: nil) { result, flags, buffer in
            if result == noErr, !flags.contains(.frameDropped), let buffer {
                output.record(CMSampleBufferGetTotalSampleSize(buffer))
            }
        }
    let finish = VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
    var property: Unmanaged<CFTypeRef>?
    let read = withUnsafeMutablePointer(to: &property) { pointer in
        VTSessionCopyProperty(session,
            key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
            allocator: nil, valueOut: pointer)
    }
    let actual = (property?.takeRetainedValue() as? NSNumber)?.boolValue == true
    print(label, "encode", encode, "finish", finish, "property", read, "hardware", actual, "bytes", output.total())
    return encode == noErr && finish == noErr && read == noErr && actual && output.total() > 0
}

private func audio(_ name: String, _ format: AudioFormatID) {
    var id = format
    let size = UInt32(MemoryLayout<AudioFormatID>.size)
    var bytes: UInt32 = 0
    let property = kAudioFormatProperty_Encoders
    let status = AudioFormatGetPropertyInfo(property, size, &id, &bytes)
    let stride = UInt32(MemoryLayout<AudioClassDescription>.stride)
    guard status == noErr, bytes > 0, bytes % stride == 0, bytes / stride < 1024 else {
        print(name, "no encoder inventory", status); return
    }
    var entries = Array(repeating: AudioClassDescription(), count: Int(bytes / stride))
    let read = entries.withUnsafeMutableBytes { raw in
        AudioFormatGetProperty(property, size, &id, &bytes, raw.baseAddress!)
    }
    guard read == noErr else { print(name, "inventory error", read); return }
    let valid = entries.prefix(Int(bytes / stride)).filter { $0.mSubType == format }
    // AudioFormat.h documents the hardware/software manufacturer distinction
    // for iPhoneOS. Inventory alone cannot prove the hardware path on a Mac.
    let manufacturers = valid.map { String($0.mManufacturer, radix: 16) }
    print(name, "encoders", valid.count, "manufacturer codes", manufacturers)
}

audio("AAC", kAudioFormatMPEG4AAC)
audio("HE-AAC", kAudioFormatMPEG4AAC_HE)
audio("Opus", kAudioFormatOpus)
var failed = false
for (width, height) in [(1920, 1080), (5120, 2880), (6400, 3600)] {
    if !autoreleasepool(invoking: { video(width: width, height: height) }) { failed = true }
}
if failed { exit(1) }
