//
//  VTEncoder.swift — hardware HEVC / H.264 for the AndroidFinder tablet app, via VideoToolbox.
//
//  The battery option: the M1's media engine encodes and the tablet's Qualcomm block decodes, so
//  neither side spends CPU on video (AV1 is software on both). Configuration, measured at 2960x1848
//  on desktop content with this file's own submit path (docs/streaming-notes.md, "Codecs"):
//    * constant quality (kVTCompressionPropertyKey_Quality), the CRF equivalent, and NO rate limit:
//      a bitrate target starved the keyframe a still desktop shows after connecting (47.6 vs
//      55.8 dB), and DataRateLimits acts as a per-frame budget (keyframe 53.4 -> 44.5 dB);
//    * RealTime = false: in real-time mode the encoder learns the input rate and, after ~3x
//      ExpectedFrameRate frames, drops to the slowest clock that keeps up (13 -> 28 ms a frame at
//      30 fps input, 39 ms at 60). Non-real-time holds a flat ~17 ms (HEVC) / ~16 ms (H.264).
//      PrioritizeEncodingSpeedOverQuality would give ~11 ms but needs 45-90% more bits for the
//      same picture (156 Mbit/s on full-screen motion, the tablet decoder's limit is 160);
//    * not low-latency rate control: it runs one encoder pipe (65 fps max at 2960x1848);
//    * no B-frames, every frame emitted without waiting for the next; frames overlap in the engine
//      (submit), keyframes only at start and on request;
//    * input is ScreenCaptureKit's NV12 IOSurface as-is; output is Annex-B with VPS/SPS/PPS before
//      every keyframe (PROTOCOL.md, VIDEO); BT.709 signalled in the VUI.
//

import Foundation
import CoreMedia
import CoreVideo
import VideoToolbox

/// What the engine needs from a video encoder (SVT-AV1 or VideoToolbox).
protocol StreamEncoder: AnyObject {
    /// STREAM_START.codec: "av01", "hvc1" or "avc1".
    var codecTag: String { get }
    /// Human-readable, e.g. "VideoToolbox HEVC (hardware)".
    var name: String { get }
    var bitrateKbps: Int { get }
    /// Synchronous: returns the access unit for this picture.
    func encode(nv12 pixelBuffer: CVPixelBuffer, keyframe: Bool) throws -> (data: Data, isKey: Bool)
    /// Starts encoding; `done` runs exactly once per call, in submission order. SVT finishes before
    /// returning (default implementation); VideoToolbox returns at once and calls `done` on its own
    /// thread, so consecutive frames overlap in the media engine (one 2960x1848 HEVC frame takes
    /// ~18 ms, so encoding them one at a time could not reach 60 fps).
    func submit(nv12 pixelBuffer: CVPixelBuffer, keyframe: Bool,
                done: @escaping (Result<(data: Data, isKey: Bool), Error>) -> Void)
    /// Where the time of the last encode went, for the slow-frame log.
    var stageSummary: String { get }
    /// Stops the encoder; frames still inside it have called back when this returns. Called by the
    /// owner's thread when it drops the encoder, never from a `submit` callback.
    func invalidate()
}

extension StreamEncoder {
    func submit(nv12 pixelBuffer: CVPixelBuffer, keyframe: Bool,
                done: @escaping (Result<(data: Data, isKey: Bool), Error>) -> Void) {
        done(Result { try encode(nv12: pixelBuffer, keyframe: keyframe) })
    }
    func invalidate() {}
}

final class VTEncoder: StreamEncoder {
    enum Codec { case hevc, h264 }

    let codec: Codec
    /// Quality-driven, no bitrate target: 0 (STREAM_START.bitrateKbps / stats "no cap").
    let bitrateKbps = 0
    private let session: VTCompressionSession
    private let fps: Int
    private var frameIndex: Int64 = 0
    private var lastEncodeMs = 0.0

    /// VideoToolbox's real-time mode: it learns the frame rate and clocks the media engine to just keep
    /// up. Slower per frame at moderate loads (M1 Pro: 1920x1200@120 7.5 -> 13.7 ms, 2960x1848@60
    /// 17.6 -> 22.9 ms) but the only mode that keeps up at 2960x1848@120 (16.6 ms; without it 39 ms
    /// and ~75 fps). Used on battery (power saving) and when the encoder cannot keep up otherwise.
    /// Set from the session thread before each frame; applied only when it changes.
    var realTime = false {
        didSet {
            guard realTime != oldValue else { return }
            let r = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime,
                                         value: realTime ? kCFBooleanTrue : kCFBooleanFalse)
            log("VideoToolbox: real-time mode \(realTime ? "on" : "off")\(r == noErr ? "" : " rejected (\(r))")")
        }
    }

    var codecTag: String { codec == .hevc ? "hvc1" : "avc1" }
    var name: String { codec == .hevc ? "VideoToolbox HEVC (hardware)" : "VideoToolbox H.264 (hardware)" }
    var stageSummary: String { String(format: "VideoToolbox %.1f ms", lastEncodeMs) }

    /// `quality` 0...1 (VideoToolbox scale).
    init(codec: Codec, width: Int, height: Int, fps: Int, quality: Double) throws {
        self.codec = codec
        self.fps = fps
        let spec: [CFString: Any] = [
            kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true,
        ]
        var s: VTCompressionSession?
        let st = VTCompressionSessionCreate(
            allocator: nil, width: Int32(width), height: Int32(height),
            codecType: codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
            encoderSpecification: spec as CFDictionary, imageBufferAttributes: nil,
            compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &s)
        guard st == noErr, let s else { throw VTEncoderError.create(st) }
        session = s

        let profile = codec == .hevc ? kVTProfileLevel_HEVC_Main_AutoLevel : kVTProfileLevel_H264_High_AutoLevel
        let props: [(CFString, Any)] = [
            (kVTCompressionPropertyKey_RealTime, kCFBooleanFalse!),
            (kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse!),
            (kVTCompressionPropertyKey_ProfileLevel, profile),
            (kVTCompressionPropertyKey_Quality, quality),
            (kVTCompressionPropertyKey_ExpectedFrameRate, fps),
            (kVTCompressionPropertyKey_MaxKeyFrameInterval, Int(Int32.max)),
            (kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, 0),
            (kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2),
            (kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2),
            (kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2),
        ]
        for (key, value) in props {
            let r = VTSessionSetProperty(s, key: key, value: value as CFTypeRef)
            if r != noErr { log("VideoToolbox: \(key) rejected (\(r))") }
        }
        VTCompressionSessionPrepareToEncodeFrames(s)
    }

    /// Flushes and invalidates the session on the calling thread (the session thread retiring it).
    func invalidate() {
        guard invalidated.claim() else { return }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        VTCompressionSessionInvalidate(session)
    }

    /// The owner normally invalidated the session already. Either way, teardown and the final release
    /// happen on a queue of their own: deinit can run inside one of this session's output callbacks
    /// (whoever held the last reference), and invalidating there destroys the session under
    /// VideoToolbox, which then crashes in VTEncoderSessionEmitEncodedFrame unlocking its mutex.
    deinit {
        let s = session
        let pending = invalidated.claim()
        VTEncoder.teardown.async {
            if pending {
                VTCompressionSessionCompleteFrames(s, untilPresentationTimeStamp: .invalid)
                VTCompressionSessionInvalidate(s)
            }
            withExtendedLifetime(s) {}
        }
    }

    private let invalidated = OnceFlag()
    private static let teardown = DispatchQueue(label: "androidfinder.vtencoder.teardown")

    func encode(nv12 pixelBuffer: CVPixelBuffer, keyframe: Bool) throws -> (data: Data, isKey: Bool) {
        let finished = DispatchSemaphore(value: 0)
        var result: Result<(data: Data, isKey: Bool), Error> = .failure(VTEncoderError.noOutput)
        submit(nv12: pixelBuffer, keyframe: keyframe) { r in
            result = r
            finished.signal()
        }
        guard finished.wait(timeout: .now() + 2) == .success else { throw VTEncoderError.timeout }
        return try result.get()
    }

    func submit(nv12 pixelBuffer: CVPixelBuffer, keyframe: Bool,
                done: @escaping (Result<(data: Data, isKey: Bool), Error>) -> Void) {
        let t0 = DispatchTime.now().uptimeNanoseconds
        let pts = CMTime(value: frameIndex, timescale: CMTimeScale(fps))
        frameIndex += 1
        let options = keyframe ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue!] as CFDictionary : nil
        // Whether the handler also fires when EncodeFrame itself fails is undocumented: report once.
        let once = OnceFlag()
        let st = VTCompressionSessionEncodeFrame(
            session, imageBuffer: pixelBuffer, presentationTimeStamp: pts, duration: .invalid,
            frameProperties: options, infoFlagsOut: nil
        ) { [weak self, codec] status, _, sample in
            guard once.claim() else { return }
            self?.lastEncodeMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
            guard status == noErr else {
                done(.failure(VTEncoderError.encode(status)))
                return
            }
            guard let sample else {   // the encoder dropped this frame
                done(.failure(VTEncoderError.noOutput))
                return
            }
            done(Result { try VTEncoder.annexB(sample, codec: codec) })
        }
        if st != noErr, once.claim() { done(.failure(VTEncoderError.encode(st))) }
    }

    /// Length-prefixed NAL units -> Annex-B; parameter sets prepended on keyframes.
    private static func annexB(_ sample: CMSampleBuffer, codec: Codec) throws -> (Data, Bool) {
        guard let block = CMSampleBufferGetDataBuffer(sample),
              let format = CMSampleBufferGetFormatDescription(sample) else { throw VTEncoderError.noOutput }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let isKey = !((attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false)
        let startCode: [UInt8] = [0, 0, 0, 1]
        var out = Data()

        var headerLength: Int32 = 4
        if isKey {
            var count = 0
            var index = 0
            repeat {
                var ptr: UnsafePointer<UInt8>?
                var size = 0
                let r: OSStatus = codec == .hevc
                    ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: index,
                        parameterSetPointerOut: &ptr, parameterSetSizeOut: &size,
                        parameterSetCountOut: &count, nalUnitHeaderLengthOut: &headerLength)
                    : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: index,
                        parameterSetPointerOut: &ptr, parameterSetSizeOut: &size,
                        parameterSetCountOut: &count, nalUnitHeaderLengthOut: &headerLength)
                guard r == noErr, let ptr else { break }
                out.append(contentsOf: startCode)
                out.append(ptr, count: size)
                index += 1
            } while index < count
        }

        var lengthAtOffset = 0
        var total = 0
        var raw: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: &lengthAtOffset,
                                          totalLengthOut: &total, dataPointerOut: &raw) == noErr,
              let raw else { throw VTEncoderError.noOutput }
        let bytes = UnsafeRawPointer(raw).assumingMemoryBound(to: UInt8.self)
        let n = Int(headerLength)
        var offset = 0
        out.reserveCapacity(out.count + total + 16)
        while offset + n <= total {
            var len = 0
            for i in 0..<n { len = (len << 8) | Int(bytes[offset + i]) }
            offset += n
            guard len > 0, offset + len <= total else { break }
            out.append(contentsOf: startCode)
            out.append(bytes + offset, count: len)
            offset += len
        }
        return (out, isKey)
    }
}

private final class OnceFlag {
    private let lock = NSLock()
    private var claimed = false
    /// True for the first caller only.
    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}

enum VTEncoderError: Error, CustomStringConvertible {
    case create(OSStatus), encode(OSStatus), noOutput, timeout
    var description: String {
        switch self {
        case .create(let s): return "VideoToolbox session could not be created (\(s))"
        case .encode(let s): return "VideoToolbox encode failed (\(s))"
        case .noOutput: return "VideoToolbox returned no frame"
        case .timeout: return "VideoToolbox did not return the frame within 2 s"
        }
    }
}

extension AV1Encoder: StreamEncoder {
    var codecTag: String { "av01" }
    var name: String { "SVT-AV1 (software)" }
    var bitrateKbps: Int { settings.maxBitrateKbps }
    var stageSummary: String {
        let s = lastStages
        return String(format: "lock %.1f + deinterleave %.1f + svt send %.1f + svt packet %.1f ms",
                      s.lock, s.deinterleave, s.send, s.packet)
    }
}
