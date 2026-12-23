import AVFoundation
import CVPX
import Foundation
import os

/// Instagram makes its 1080p only in VP9, which Photos can't play and iOS doesn't open for apps. So it's
/// decoded here with Google's libvpx and encoded again as H.265 by the iPhone's own chip, with bits to spare,
/// so the picture keeps what it had. Frame times stay exactly the same.
enum VP9 {
    /// VP9 video file → H.265 video file without sound. `progress` goes from 0 to 1.
    static func convert(_ source: URL, to out: URL, progress: @escaping (Double) -> Void) async throws {
        let work = Task.detached(priority: .userInitiated) { try encode(source, out, progress) }
        try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    private static func encode(_ source: URL, _ out: URL, _ progress: (Double) -> Void) throws {
        let file = try VP9File(source)
        // The Share button only gets about 120 MB; being over it closes it without a word.
        let needed = file.width * file.height * 36
        let free = os_proc_available_memory()
        if free > 0 && free < needed { throw AppError("not enough memory here to convert to 1080p; the app itself can") }

        let decoder = try VP9Decoder()
        let writer = try AVAssetWriter(outputURL: out, fileType: .mp4)
        let bits = min(max(file.bitrate * 5, 8_000_000), 30_000_000)
        let colors = [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2, AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                      AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2]
        #if targetEnvironment(simulator)
        let codec = AVVideoCodecType.h264   // a simulator has no video chip, and H.265 takes it minutes
        #else
        let codec = AVVideoCodecType.hevc
        #endif
        let settings: [String: Any] = [
            AVVideoCodecKey: codec, AVVideoWidthKey: file.width, AVVideoHeightKey: file.height,
            AVVideoColorPropertiesKey: colors,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: bits, AVVideoExpectedSourceFrameRateKey: Int(file.frameRate.rounded())],
        ]
        guard writer.canApply(outputSettings: settings, forMediaType: .video) else { throw AppError("this iPhone can't make H.265 video") }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        input.mediaTimeScale = file.timescale
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey as String: file.width, kCVPixelBufferHeightKey as String: file.height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ])
        writer.add(input)
        var finished = false
        defer { if !finished { writer.cancelWriting(); try? FileManager.default.removeItem(at: out) } }
        guard writer.startWriting() else { throw writer.error ?? AppError("couldn't start converting") }
        writer.startSession(atSourceTime: .zero)

        var decoding = 0.0, waiting = 0.0, copying = 0.0; let began = Date()
        func timed<T>(_ sum: inout Double, _ work: () throws -> T) rethrows -> T { let t = Date(); defer { sum += Date().timeIntervalSince(t) }; return try work() }
        for (n, sample) in file.samples.enumerated() {
            try Task.checkCancellation()
            if free > 0 && n % 30 == 0 && os_proc_available_memory() < 12_000_000 { throw AppError("not enough memory here to convert to 1080p") }
            try autoreleasepool {
                guard let image = try timed(&decoding, { try decoder.decode(file.data(sample)) }) else { return }
                try timed(&waiting) {
                    while !input.isReadyForMoreMediaData {
                        if writer.status != .writing { throw writer.error ?? AppError("converting was cut off") }
                        try Task.checkCancellation()
                        Thread.sleep(forTimeInterval: 0.002)
                    }
                }
                var made: CVPixelBuffer?
                guard let pool = adaptor.pixelBufferPool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made) == kCVReturnSuccess,
                      let buffer = made else { throw writer.error ?? AppError("no memory for the picture") }
                try timed(&copying) { try copy(image, to: buffer, file.width, file.height) }
                guard adaptor.append(buffer, withPresentationTime: CMTime(value: sample.time, timescale: file.timescale)) else {
                    throw writer.error ?? AppError("converting was cut off")
                }
            }
            if n % 100 == 0 { debugNote("vp9 \(n) of \(file.samples.count): \(Date().timeIntervalSince(began)) s, decoding \(decoding), waiting for the encoder \(waiting), copying \(copying)") }
            if n % 15 == 0 { progress(Double(n) / Double(file.samples.count)) }
        }

        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: file.duration, timescale: file.timescale))
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        guard writer.status == .completed else { throw writer.error ?? AppError("couldn't finish converting") }
        finished = true
    }

    /// Three separate planes → the two that the encoder takes.
    private static func copy(_ image: vpx_image_t, to buffer: CVPixelBuffer, _ width: Int, _ height: Int) throws {
        guard Int(image.d_w) == width, Int(image.d_h) == height, let y = image.planes.0, let u = image.planes.1, let v = image.planes.2 else {
            throw AppError("the picture changes size halfway")
        }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let luma = CVPixelBufferGetBaseAddressOfPlane(buffer, 0), let chroma = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else {
            throw AppError("no memory for the picture")
        }
        savemax_copy_nv12(y, image.stride.0, u, image.stride.1, v, image.stride.2,
                          luma, Int32(CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)),
                          chroma, Int32(CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)), Int32(width), Int32(height))
    }
}

/// libvpx, set up for ordinary 8-bit VP9.
final class VP9Decoder {
    private var context = vpx_codec_ctx_t()

    init() throws {
        let threads = min(max(ProcessInfo.processInfo.activeProcessorCount, 2), 6)
        guard savemax_vp9_open(&context, Int32(threads)) == 0 else { throw AppError("couldn't start the VP9 decoder") }
    }

    deinit { vpx_codec_destroy(&context) }

    /// The picture to show for this sample; it's only valid until the next call.
    func decode(_ data: Data) throws -> vpx_image_t? {
        let result = data.withUnsafeBytes {
            vpx_codec_decode(&context, $0.bindMemory(to: UInt8.self).baseAddress, UInt32($0.count), nil, 0)
        }
        guard result == VPX_CODEC_OK else { throw AppError("the video is damaged") }
        var place: vpx_codec_iter_t?
        var last: vpx_image_t?
        while let image = vpx_codec_get_frame(&context, &place) { last = image.pointee }
        if let last, last.fmt != VPX_IMG_FMT_I420 { throw AppError("this kind of VP9 can't be converted") }
        return last
    }
}

/// Reads the frames out of an MP4 with VP9 in it, of the kind streaming sites use (in fragments).
final class VP9File {
    struct Sample { let offset: Int, size: Int, time: Int64 }

    private(set) var width = 0, height = 0
    private(set) var timescale: Int32 = 0
    private(set) var samples: [Sample] = []
    private(set) var duration: Int64 = 0
    private let bytes: Data
    private var usualDuration: Int64 = 0, usualSize = 0

    var seconds: Double { Double(duration) / Double(max(timescale, 1)) }
    var bitrate: Int { seconds > 0 ? Int(Double(samples.reduce(0) { $0 + $1.size }) * 8 / seconds) : 0 }
    var frameRate: Double { seconds > 0 ? Double(samples.count) / seconds : 30 }

    init(_ url: URL) throws {
        bytes = try Data(contentsOf: url, options: .alwaysMapped)
        try read(0..<bytes.count, fragment: 0)
        guard width > 0, height > 0, timescale > 0, !samples.isEmpty else { throw AppError("the VP9 file couldn't be read") }
        // Starts at zero, like the sound does.
        let start = samples[0].time
        samples = samples.map { Sample(offset: $0.offset, size: $0.size, time: $0.time - start) }
        duration -= start
    }

    func data(_ s: Sample) -> Data { bytes.subdata(in: s.offset..<(s.offset + s.size)) }

    private func number(_ at: Int, _ count: Int) throws -> Int {
        guard at >= 0, at + count <= bytes.count else { throw AppError("the VP9 file is cut off") }
        return bytes[at..<(at + count)].reduce(0) { $0 << 8 | Int($1) }
    }

    /// Goes through the boxes of an MP4. `fragment` is where the current moof starts; places are counted from there.
    private func read(_ range: Range<Int>, fragment: Int) throws {
        var at = range.lowerBound
        while at + 8 <= range.upperBound {
            var size = try number(at, 4), head = 8
            let kind = try number(at + 4, 4)
            if size == 1 { size = try number(at + 8, 8) & Int.max; head = 16 } else if size == 0 { size = range.upperBound - at }
            guard size >= head, size <= range.upperBound - at else { throw AppError("the VP9 file is cut off") }
            let body = (at + head)..<(at + size), b = body.lowerBound
            switch kind {
            case Self.code("moof"): try read(body, fragment: at)
            case Self.code("moov"), Self.code("trak"), Self.code("mdia"), Self.code("minf"), Self.code("stbl"), Self.code("mvex"):
                try read(body, fragment: fragment)
            case Self.code("mdhd"): timescale = Int32(truncatingIfNeeded: try number(b + (try number(b, 1) == 1 ? 20 : 12), 4))
            case Self.code("stsd"):
                guard try number(b + 12, 4) == Self.code("vp09") else { throw AppError("this isn't VP9") }
                width = try number(b + 40, 2)
                height = try number(b + 42, 2)
            case Self.code("trex"):
                usualDuration = Int64(try number(b + 12, 4))
                usualSize = try number(b + 16, 4)
            case Self.code("traf"): try readTrack(body, fragment)
            default: break
            }
            at += size
        }
    }

    private func readTrack(_ range: Range<Int>, _ fragment: Int) throws {
        var at = range.lowerBound, base = fragment
        var time = duration, usualDuration = usualDuration, usualSize = usualSize
        while at + 8 <= range.upperBound {
            let size = try number(at, 4), kind = try number(at + 4, 4), b = at + 8
            guard size >= 8, size <= range.upperBound - at else { throw AppError("the VP9 file is cut off") }
            switch kind {
            case Self.code("tfhd"):
                let flags = try number(b, 4)
                var p = b + 8
                if flags & 1 != 0 { base = try number(p, 8); p += 8 }
                if flags & 2 != 0 { p += 4 }
                if flags & 8 != 0 { usualDuration = Int64(try number(p, 4)); p += 4 }
                if flags & 16 != 0 { usualSize = try number(p, 4) }
            case Self.code("tfdt"): time = Int64(try number(b, 1) == 1 ? try number(b + 4, 8) : try number(b + 4, 4))
            case Self.code("trun"):
                let flags = try number(b, 4) & 0xffffff, count = try number(b + 4, 4)
                var p = b + 8, place = base
                if flags & 1 != 0 { place = base + Int(Int32(truncatingIfNeeded: try number(p, 4))); p += 4 }
                if flags & 4 != 0 { p += 4 }
                for _ in 0..<count {
                    var length = usualDuration, bytes = usualSize
                    if flags & 0x100 != 0 { length = Int64(try number(p, 4)); p += 4 }
                    if flags & 0x200 != 0 { bytes = try number(p, 4); p += 4 }
                    if flags & 0x400 != 0 { p += 4 }
                    if flags & 0x800 != 0 { p += 4 }
                    guard bytes > 0, place >= 0, place + bytes <= self.bytes.count else { throw AppError("the VP9 file is cut off") }
                    samples.append(Sample(offset: place, size: bytes, time: time))
                    place += bytes
                    time += length
                }
                base = place
                duration = time
            default: break
            }
            at += size
        }
    }

    private static func code(_ s: String) -> Int { s.utf8.reduce(0) { $0 << 8 | Int($1) } }
}
