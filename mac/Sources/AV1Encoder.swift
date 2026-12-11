//
//  AV1Encoder.swift — in-process SVT-AV1 encoder for the AV1 delivery mode.
//
//  Apple Silicon up to M4 has no AV1 *encoder* in VideoToolbox, so this links libSvtAv1Enc
//  directly (bundled into the app by build.sh). Compared to piping raw BGRA into an ffmpeg
//  subprocess this removes a 9 MB/frame pipe copy and a BGRA->YUV software conversion,
//  signals BT.709 colour correctly, and allows keyframes on demand.
//
//  Real-time configuration (measured, see docs/streaming-notes.md):
//    * pred-struct=1 (low delay) + rtc: one packet out per picture in, no reordering, no lookahead.
//      In low-delay mode svt_av1_enc_get_packet blocks until the packet for the picture just sent
//      is ready, so encode() is synchronous.
//    * scm=1 requests the screen-content tools (palette, intra block copy), but SVT 4.2 turns them
//      off in real-time mode at preset 9 and above (it logs so), i.e. at every preset used here.
//    * tiles: lets the tablet's software dav1d decode one frame on several cores.
//    * keyint=-1 + force_key_frames: keyframes only at start and when the tablet asks.
//    * hierarchical-levels=0: every frame on one temporal layer. The low-delay default is a 4-frame
//      hierarchy whose base frame costs ~4x (measured 29 ms vs 6-7 ms at 2960x1848), which drops
//      every 4th frame at 60 Hz and makes quality pulse; flat frames are uniform (p95 ~11 ms).
//

import Foundation
import CoreVideo

struct AV1EncoderSettings {
    var width: Int
    var height: Int
    var fps: Int
    var preset: Int
    var crf: Int
    /// Capped-CRF ceiling, kbit/s.
    var maxBitrateKbps: Int
    /// log2 tile columns/rows. 4x2 tiles measured on the SM-X900 (software dav1d, 1920x1200@60):
    /// decode p50 26 -> 14 ms, p95 39 -> 22 ms versus a single tile.
    var tileColumnsLog2 = 2
    var tileRowsLog2 = 1
    var screenContent = true
}

enum AV1EncoderError: Error, CustomStringConvertible {
    case svt(String, Int32)
    var description: String {
        switch self {
        case .svt(let what, let code): return "SVT-AV1 \(what) failed (0x\(String(UInt32(bitPattern: code), radix: 16)))"
        }
    }
}

final class AV1Encoder {
    let settings: AV1EncoderSettings
    private var handle: UnsafeMutablePointer<EbComponentType>?
    private var initialised = false
    /// De-interleaved chroma planes (SVT wants planar I420; ScreenCaptureKit gives NV12).
    private var cb: [UInt8]
    private var cr: [UInt8]
    private var frameIndex: Int64 = 0
    /// Milliseconds spent in each stage of the last encode(nv12:) call: surface lock, chroma
    /// de-interleave, SVT send_picture, SVT get_packet. Logged by the engine for slow frames.
    private(set) var lastStages = (lock: 0.0, deinterleave: 0.0, send: 0.0, packet: 0.0)
    private static func ms(_ since: UInt64) -> Double { Double(DispatchTime.now().uptimeNanoseconds - since) / 1e6 }

    init(_ s: AV1EncoderSettings) throws {
        settings = s
        cb = [UInt8](repeating: 128, count: (s.width / 2) * (s.height / 2))
        cr = cb

        let threadsBefore = Self.threadPorts()
        var cfg = EbSvtAv1EncConfiguration()
        var h: UnsafeMutablePointer<EbComponentType>?
        var err = svt_av1_enc_init_handle(&h, &cfg)
        guard err == EB_ErrorNone, let h else { throw AV1EncoderError.svt("init_handle", err.rawValue) }
        handle = h

        cfg.source_width = UInt32(s.width)
        cfg.source_height = UInt32(s.height)
        cfg.frame_rate_numerator = UInt32(s.fps)
        cfg.frame_rate_denominator = 1
        cfg.encoder_bit_depth = 8
        cfg.encoder_color_format = EB_YUV420
        cfg.force_key_frames = true

        let params: [(String, String)] = [
            ("preset", "\(s.preset)"),
            ("pred-struct", "1"),
            ("hierarchical-levels", "0"),
            ("rtc", "1"),
            ("crf", "\(s.crf)"),
            ("mbr", "\(s.maxBitrateKbps)"),
            ("keyint", "-1"),
            ("scd", "0"),
            // Decoder-friendly tool choices; the tablet decodes in software (dav1d).
            ("fast-decode", "1"),
            ("scm", s.screenContent ? "1" : "0"),
            ("tile-columns", "\(s.tileColumnsLog2)"),
            ("tile-rows", "\(s.tileRowsLog2)"),
            ("color-primaries", "1"),
            ("transfer-characteristics", "1"),
            ("matrix-coefficients", "1"),
            ("color-range", "0"),
        ]
        for (name, value) in params {
            let r = svt_av1_enc_parse_parameter(&cfg, name, value)
            if r != EB_ErrorNone { log("AV1 encoder: parameter \(name)=\(value) rejected (0x\(String(UInt32(bitPattern: r.rawValue), radix: 16)))") }
        }

        err = svt_av1_enc_set_parameter(h, &cfg)
        guard err == EB_ErrorNone else { throw AV1EncoderError.svt("set_parameter", err.rawValue) }
        err = svt_av1_enc_init(h)
        guard err == EB_ErrorNone else { throw AV1EncoderError.svt("init", err.rawValue) }
        initialised = true
        let threadsAfter = Self.threadPorts()
        Self.raisePriority(of: threadsAfter.subtracting(threadsBefore))
        // task_threads hands out one reference per thread per call: release the rest.
        for t in threadsBefore { mach_port_deallocate(mach_task_self_, t) }
        for t in threadsAfter.intersection(threadsBefore) { mach_port_deallocate(mach_task_self_, t) }
    }

    /// SVT runs one frame through a pipeline of ~50 worker threads it creates itself, at normal
    /// priority (31) and without inheriting the caller's QoS. During a live window drag WindowServer
    /// and the foreground app outrank them, one starved pipeline stage stalls the whole frame, and
    /// `get_packet` was measured blocking for 0.3–1 s. Precedence +15 puts them at 46: above ordinary
    /// app work, still below the foreground app's UI threads (47) and WindowServer.
    private static let workerImportance: integer_t = 15

    private static func raisePriority(of threads: Set<thread_act_t>) {
        var raised = 0
        for t in threads {
            var policy = thread_precedence_policy_data_t(importance: workerImportance)
            let r = withUnsafeMutablePointer(to: &policy) {
                $0.withMemoryRebound(to: integer_t.self, capacity: 1) {
                    thread_policy_set(t, thread_policy_flavor_t(THREAD_PRECEDENCE_POLICY), $0,
                                      mach_msg_type_number_t(MemoryLayout<thread_precedence_policy_data_t>.size
                                                             / MemoryLayout<integer_t>.size))
                }
            }
            if r == KERN_SUCCESS { raised += 1 }
            mach_port_deallocate(mach_task_self_, t)
        }
        log("AV1 encoder: \(raised)/\(threads.count) SVT worker threads raised to priority 46")
    }

    /// Send rights for every thread in this process (the caller owns them).
    private static func threadPorts() -> Set<thread_act_t> {
        var list: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS, let list else { return [] }
        var ports = Set<thread_act_t>()
        for i in 0..<Int(count) { ports.insert(list[i]) }
        vm_deallocate(mach_task_self_, vm_address_t(bitPattern: list),
                      vm_size_t(Int(count) * MemoryLayout<thread_act_t>.size))
        return ports
    }

    deinit {
        guard let h = handle else { return }
        if initialised {
            // Signal end of stream and drain, otherwise deinit can wait on in-flight pictures.
            var eos = EbBufferHeaderType()
            eos.size = UInt32(MemoryLayout<EbBufferHeaderType>.size)
            eos.flags = UInt32(EB_BUFFERFLAG_EOS)
            _ = svt_av1_enc_send_picture(h, &eos)
            while true {
                var out: UnsafeMutablePointer<EbBufferHeaderType>?
                let r = svt_av1_enc_get_packet(h, &out, 1)
                if r != EB_ErrorNone || out == nil { break }
                let last = (out!.pointee.flags & UInt32(EB_BUFFERFLAG_EOS)) != 0
                svt_av1_enc_release_out_buffer(&out)
                if last { break }
            }
            _ = svt_av1_enc_deinit(h)
        }
        _ = svt_av1_enc_deinit_handle(h)
    }

    /// Encode one NV12 (bi-planar 4:2:0, video range) picture. Returns the AV1 temporal unit.
    func encode(nv12 pixelBuffer: CVPixelBuffer, keyframe: Bool) throws -> (data: Data, isKey: Bool) {
        let t0 = DispatchTime.now().uptimeNanoseconds
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        lastStages.lock = Self.ms(t0)
        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0),
              let uvBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1) else {
            throw AV1EncoderError.svt("input plane access", -1)
        }
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        let uvStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)
        let w = min(settings.width, CVPixelBufferGetWidth(pixelBuffer))
        let h = min(settings.height, CVPixelBufferGetHeight(pixelBuffer))
        let t1 = DispatchTime.now().uptimeNanoseconds
        deinterleave(uv: uvBase.assumingMemoryBound(to: UInt8.self), stride: uvStride,
                     width: w / 2, height: h / 2)
        lastStages.deinterleave = Self.ms(t1)
        return try encodePlanes(y: yBase.assumingMemoryBound(to: UInt8.self), yStride: yStride,
                                keyframe: keyframe)
    }

    /// Encode an I420 picture whose chroma is already in `cb`/`cr` (benchmark path).
    func encode(y: UnsafeMutablePointer<UInt8>, yStride: Int, cbPlane: [UInt8], crPlane: [UInt8],
                keyframe: Bool) throws -> (data: Data, isKey: Bool) {
        cb = cbPlane
        cr = crPlane
        return try encodePlanes(y: y, yStride: yStride, keyframe: keyframe)
    }

    private func deinterleave(uv: UnsafeMutablePointer<UInt8>, stride: Int, width: Int, height: Int) {
        let cw = settings.width / 2
        cb.withUnsafeMutableBufferPointer { cbp in
            cr.withUnsafeMutableBufferPointer { crp in
                guard let cbb = cbp.baseAddress, let crb = crp.baseAddress else { return }
                for row in 0..<height {
                    let src = uv.advanced(by: row * stride)
                    let dcb = cbb.advanced(by: row * cw)
                    let dcr = crb.advanced(by: row * cw)
                    for x in 0..<width {
                        dcb[x] = src[2 * x]
                        dcr[x] = src[2 * x + 1]
                    }
                }
            }
        }
    }

    private func encodePlanes(y: UnsafeMutablePointer<UInt8>, yStride: Int,
                              keyframe: Bool) throws -> (data: Data, isKey: Bool) {
        guard let h = handle else { throw AV1EncoderError.svt("encode (no handle)", -1) }
        let cw = settings.width / 2
        return try cb.withUnsafeMutableBufferPointer { cbp in
            try cr.withUnsafeMutableBufferPointer { crp in
                var io = EbSvtIOFormat()
                io.luma = y
                io.cb = cbp.baseAddress
                io.cr = crp.baseAddress
                io.y_stride = UInt32(yStride)
                io.cb_stride = UInt32(cw)
                io.cr_stride = UInt32(cw)
                return try withUnsafeMutablePointer(to: &io) { ioPtr in
                    var pic = EbBufferHeaderType()
                    pic.size = UInt32(MemoryLayout<EbBufferHeaderType>.size)
                    pic.p_buffer = UnsafeMutableRawPointer(ioPtr).assumingMemoryBound(to: UInt8.self)
                    pic.n_filled_len = UInt32(yStride * settings.height + cw * (settings.height / 2) * 2)
                    pic.n_alloc_len = pic.n_filled_len
                    pic.pts = frameIndex
                    pic.pic_type = keyframe ? EB_AV1_KEY_PICTURE : EB_AV1_INVALID_PICTURE
                    frameIndex += 1
                    let ts = DispatchTime.now().uptimeNanoseconds
                    var err = svt_av1_enc_send_picture(h, &pic)
                    lastStages.send = Self.ms(ts)
                    guard err == EB_ErrorNone else { throw AV1EncoderError.svt("send_picture", err.rawValue) }

                    var out: UnsafeMutablePointer<EbBufferHeaderType>?
                    let tp = DispatchTime.now().uptimeNanoseconds
                    err = svt_av1_enc_get_packet(h, &out, 0)
                    lastStages.packet = Self.ms(tp)
                    guard err == EB_ErrorNone, let packet = out else {
                        throw AV1EncoderError.svt("get_packet", err.rawValue)
                    }
                    defer { svt_av1_enc_release_out_buffer(&out) }
                    let p = packet.pointee
                    let data = Data(bytes: p.p_buffer, count: Int(p.n_filled_len))
                    return (data, p.pic_type == EB_AV1_KEY_PICTURE || p.pic_type == EB_AV1_INTRA_ONLY_PICTURE)
                }
            }
        }
    }
}
