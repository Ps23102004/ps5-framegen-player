import CoreMedia
import CoreVideo
import Foundation
import Metal
import Synchronization

private let videoShaders = #"""
#include <metal_stdlib>
using namespace metal;
\#(HDR.msl)

struct VertexOut {
    float4 position [[position]];
    float2 uv;
};

struct ColorParameters {
    float4 offsetAndScale;
    float2 krKb;
    float2 chromaOffset;
    uint layout;
    uint transfer;     // 0 SDR, 1 PQ, 2 HLG (tone mapped to SDR)
    float hdrPeak, hdrWhite;
};

vertex VertexOut fullscreen(uint id [[vertex_id]]) {
    float2 uv = float2((id << 1) & 2, id & 2);
    return { float4(2.0 * uv.x - 1.0, 1.0 - 2.0 * uv.y, 0.0, 1.0), uv };
}

fragment float4 convert(VertexOut in [[stage_in]],
                        texture2d<float> first [[texture(0)]],
                        texture2d<float> second [[texture(1)]],
                        texture2d<float> third [[texture(2)]],
                        constant ColorParameters &color [[buffer(0)]]) {
    constexpr sampler linear(coord::normalized, address::clamp_to_edge, filter::linear);
    float4 a = first.sample(linear, in.uv);
    if (color.layout == 3) return float4(a.rgb, 1.0);
    // Chroma planes are sampled at the luma position shifted by the buffer's chroma siting.
    float2 cuv = in.uv + color.chromaOffset;
    // Metal's packed 4:2:2 formats sample as (Cr, Y, Cb, 1).
    float3 yuv = color.layout == 2 ? a.gbr
        : float3(a.r, second.sample(linear, cuv).r,
                 color.layout == 1 ? third.sample(linear, cuv).r : second.sample(linear, cuv).g);
    float y = (yuv.x - color.offsetAndScale.x) * color.offsetAndScale.z;
    float2 cbcr = (yuv.yz - color.offsetAndScale.y) * color.offsetAndScale.w;
    float kr = color.krKb.x, kb = color.krKb.y;
    float r = y + (2.0 - 2.0 * kr) * cbcr.y;
    float b = y + (2.0 - 2.0 * kb) * cbcr.x;
    float g = (y - kr * r - kb * b) / (1.0 - kr - kb);
    return float4(saturate(toSDR(float3(r, g, b), color.transfer, color.hdrPeak, color.hdrWhite)), 1.0);
}

// Integrate each source texel's overlap with this destination cell. Integer
// boundaries in units of 1/640 (x) and 1/360 (y) avoid rounding at cell edges.
constant uint lowWidth = 640;
constant uint lowHeight = 360;
constant uint groupSize = 128;
constant uint cellCount = lowWidth * lowHeight;

kernel void downsampleLuma(texture2d<float, access::read> source [[texture(0)]],
                           device float *current [[buffer(0)]],
                           const device float *previous [[buffer(1)]],
                           device float *partial [[buffer(2)]],
                           constant uint &hasPrevious [[buffer(3)]],
                           constant ColorParameters &color [[buffer(4)]],
                           uint i [[thread_position_in_grid]],
                           uint lane [[thread_index_in_threadgroup]],
                           uint group [[threadgroup_position_in_grid]]) {
    threadgroup float differences[groupSize];
    uint width = source.get_width(), height = source.get_height();
    uint left = (i % lowWidth) * width, right = left + width;
    uint top = (i / lowWidth) * height, bottom = top + height;
    float sum = 0;
    for (uint y = top / lowHeight; y * lowHeight < bottom; ++y) {
        uint yw = min(bottom, (y + 1) * lowHeight) - max(top, y * lowHeight);
        for (uint x = left / lowWidth; x * lowWidth < right; ++x) {
            uint xw = min(right, (x + 1) * lowWidth) - max(left, x * lowWidth);
            sum += source.read(uint2(x, y)).r * float(xw * yw);
        }
    }
    float average = sum * (255.0f / (float(width) * float(height)));
    if ((color.transfer & 3u) != 0u) {
        // HDR: tone-mapped luma of the cell average, in 8-bit video-range codes, so cadence thresholds stay SDR-like.
        // ponytail: average-then-map (Astra P2 asked map-then-average); per-texel mapping measured no change in holds and
        // +3-6 ms motion p99 under GPU load (2026-11-29). A 1024-entry LUT would make it free if hardware shows a need.
        float y = (average / 255.0f - color.offsetAndScale.x) * color.offsetAndScale.z;
        average = 16.0f + 219.0f * toSDR(float3(y), color.transfer & ~32u, color.hdrPeak, color.hdrWhite).g;   // SDR luma, not PQ
    }
    current[i] = average;
    if (!hasPrevious) return;
    differences[lane] = abs(average - previous[i]);
    for (uint stride = groupSize / 2; stride; stride /= 2) {
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (lane < stride) differences[lane] += differences[lane + stride];
    }
    if (lane == 0) partial[group] = differences[0];
}

kernel void finishMAD(const device float *partial [[buffer(0)]],
                      device float &mad [[buffer(1)]],
                      uint lane [[thread_index_in_threadgroup]]) {
    threadgroup float sums[groupSize];
    float sum = 0;
    for (uint i = lane; i < cellCount / groupSize; i += groupSize) sum += partial[i];
    sums[lane] = sum;
    for (uint stride = groupSize / 2; stride; stride /= 2) {
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (lane < stride) sums[lane] += sums[lane + stride];
    }
    if (lane == 0) mad = sums[0] / float(cellCount);
}
"""#

private enum ChromaSiting: String {
    case left, center, topLeft = "top-left", top, bottomLeft = "bottom-left", bottom

    // +1 = chroma co-sited with the first (left/top) luma sample, -1 = with the second, 0 = centred.
    var horizontal: Float { self == .left || self == .topLeft || self == .bottomLeft ? 1 : 0 }
    var vertical: Float {
        switch self {
        case .topLeft, .top: return 1
        case .bottomLeft, .bottom: return -1
        default: return 0
        }
    }
}

private let sitingTable: [(CFString, ChromaSiting)] = [
    (kCVImageBufferChromaLocation_Left, .left), (kCVImageBufferChromaLocation_Center, .center),
    (kCVImageBufferChromaLocation_TopLeft, .topLeft), (kCVImageBufferChromaLocation_Top, .top),
    (kCVImageBufferChromaLocation_BottomLeft, .bottomLeft), (kCVImageBufferChromaLocation_Bottom, .bottom),
]

// Buffer attachment first, then the format description extension (same key). Absent or unrecognised
// (including DV 4:2:0) falls back to left, the BT.709 / H.273 default for 4:2:0 video.
private func chromaSiting(_ buffer: CVPixelBuffer, _ description: CMFormatDescription?)
    -> (siting: ChromaSiting, defaulted: Bool) {
    let key = kCVImageBufferChromaLocationTopFieldKey
    let value = CVBufferCopyAttachment(buffer, key, nil) as? String ?? description?.extensions[key] as? String
    if let value, let match = sitingTable.first(where: { ($0.0 as String) == value }) { return (match.1, false) }
    return (.left, true)
}

private struct ColorParameters {
    let offsetAndScale: SIMD4<Float>
    let krKb: SIMD2<Float>
    let chromaOffset: SIMD2<Float>
    let layout: UInt32
    let transfer: UInt32
    let hdrPeak: Float
    let hdrWhite: Float

    init(buffer: CVPixelBuffer, description: CMFormatDescription?, layout: UInt32, tenBit: Bool,
         chromaOffset: SIMD2<Float>) {
        transfer = HDR.transfer(buffer, description)
        hdrPeak = HDR.peak
        hdrWhite = HDR.white
        let matrixKey = kCVImageBufferYCbCrMatrixKey
        let rangeKey = kCMFormatDescriptionExtension_FullRangeVideo
        let matrix = CVBufferCopyAttachment(buffer, matrixKey, nil) as? String
            ?? description?.extensions[matrixKey] as? String
        let attachedRange = CVBufferCopyAttachment(buffer, rangeKey, nil) as? Bool
            ?? description?.extensions[rangeKey] as? Bool
        let nativeFullRange: Bool
        switch CVPixelBufferGetPixelFormatType(buffer) {
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, kCVPixelFormatType_422YpCbCr8BiPlanarFullRange,
             kCVPixelFormatType_420YpCbCr8PlanarFullRange, kCVPixelFormatType_422YpCbCr8FullRange,
             kCVPixelFormatType_420YpCbCr10BiPlanarFullRange, kCVPixelFormatType_422YpCbCr10BiPlanarFullRange:
            nativeFullRange = true
        default:
            nativeFullRange = false
        }
        let full = attachedRange ?? nativeFullRange
        var krKb: SIMD2<Float>
        switch matrix {
        case let value where value == (kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String):
            krKb = SIMD2(0.299, 0.114)
        case let value where value == (kCVImageBufferYCbCrMatrix_ITU_R_2020 as String):
            krKb = SIMD2(0.2627, 0.0593)
        case let value where value == (kCVImageBufferYCbCrMatrix_SMPTE_240M_1995 as String):
            krKb = SIMD2(0.2122, 0.0865)
        default: krKb = SIMD2(0.2126, 0.0722)
        }
        // HDR is BT.2020 when the matrix tag is missing, and always under --hdr pq|hlg: that flag says the card's tags are wrong,
        // and macOS attaches default BT.709 matrix/primaries/transfer tags to untagged video (measured 2026-11-29).
        if transfer & 3 != 0 && (matrix == nil || HDR.mode != .auto) { krKb = SIMD2(0.2627, 0.0593) }
        self.krKb = krKb
        if tenBit {
            // Ten-bit bi-planar samples occupy the high ten bits of a normalized UInt16.
            let units: Float = 65535 / 64
            offsetAndScale = full
                ? SIMD4(0, 512 / units, units / 1023, units / 1023)
                : SIMD4(64 / units, 512 / units, units / 876, units / 896)
        } else {
            offsetAndScale = full
                ? SIMD4(0, 128.0 / 255, 1, 1)
                : SIMD4(16.0 / 255, 128.0 / 255, 255.0 / 219, 255.0 / 224)
        }
        self.chromaOffset = chromaOffset
        self.layout = layout
    }
}

final class Video: @unchecked Sendable {
    private struct Job: @unchecked Sendable {
        let frame: Frame
        let pixelFormat: OSType
        let done: (Picture, Double) -> Void
    }

    private struct Mailbox {
        var pending: Job?
        var scheduled = false
    }

    private static let cells = 640 * 360
    private static let threads = MTLSize(width: 128, height: 1, depth: 1)
    private static let poolDepth = 6

    private let work = DispatchQueue(label: "ps5.video", qos: .userInteractive)
    private let queue: MTLCommandQueue
    private let convert: MTLRenderPipelineState
    private let downsample: MTLComputePipelineState
    private let reduce: MTLComputePipelineState
    private let pass = MTLRenderPassDescriptor()
    private let luma: [MTLBuffer]
    private let partial: MTLBuffer
    private let result: MTLBuffer
    private let mailbox = Mutex(Mailbox())
    private let dropCount = Atomic<Int>(0)
    private let unsupportedFormatCount = Atomic<Int>(0)

    // All mutable conversion state belongs to work. Only a successfully
    // delivered frame advances history, even if a conversion failed on the GPU.
    private var pool: TexturePool?
    private var sourcePixelFormat: OSType?
    private var sourceTransfer: UInt32?
    private var previousSlot: Int?
    private var reportedHDR = false

    var dropped: Int { dropCount.load(ordering: .relaxed) }
    var unsupportedFormat: Int { unsupportedFormatCount.load(ordering: .relaxed) }

    init(_ c: Config) throws {
        let gpu = GPU.shared
        queue = gpu.makeQueue("ps5.video.gpu")
        let library = try gpu.library(source: videoShaders)
        guard let vertex = library.makeFunction(name: "fullscreen"),
              let fragment = library.makeFunction(name: "convert"),
              let area = library.makeFunction(name: "downsampleLuma"),
              let mad = library.makeFunction(name: "finishMAD") else {
            throw PlayerError.gpu("missing video shader")
        }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = fragment
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        convert = try gpu.device.makeRenderPipelineState(descriptor: descriptor)
        downsample = try gpu.device.makeComputePipelineState(function: area)
        reduce = try gpu.device.makeComputePipelineState(function: mad)

        let cellBytes = Self.cells * MemoryLayout<Float>.stride
        let partialBytes = cellBytes / Self.threads.width
        guard let a = gpu.device.makeBuffer(length: cellBytes, options: .storageModePrivate),
              let b = gpu.device.makeBuffer(length: cellBytes, options: .storageModePrivate),
              let partial = gpu.device.makeBuffer(length: partialBytes, options: .storageModePrivate),
              let result = gpu.device.makeBuffer(length: MemoryLayout<Float>.stride, options: .storageModeShared) else {
            throw PlayerError.gpu("cannot allocate video luma history")
        }
        luma = [a, b]
        self.partial = partial
        self.result = result
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
    }

    /// A successful callback owns one lease on its real picture.
    func prepare(_ f: Frame, done: @escaping (Picture, Double) -> Void) {
        let format = CVPixelBufferGetPixelFormatType(f.image)
        guard HDR.biPlanar.contains(format) else {
            if unsupportedFormatCount.wrappingAdd(1, ordering: .relaxed).oldValue == 0 {
                DispatchQueue.global(qos: .utility).async {
                    let bytes = [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: format >> $0) }
                    let fourCC = bytes.allSatisfy { (32...126).contains($0) }
                        ? String(decoding: bytes, as: UTF8.self) : String(format: "0x%08x", format)
                    fputs("Video: unsupported pixel format \(fourCC); capture must deliver 420v/420f/x420/xf20/x422/xf22\n", stderr)
                }
            }
            return
        }

        let (wake, discarded) = mailbox.withLock { state -> (Bool, Job?) in
            let discarded = state.pending
            state.pending = Job(frame: f, pixelFormat: format, done: done)
            let wake = !state.scheduled
            state.scheduled = true
            return (wake, discarded)
        }
        if discarded != nil { recordDrop() }
        if wake { work.async { [self] in runPending() } }
    }

    private func recordDrop() {
        dropCount.wrappingAdd(1, ordering: .relaxed)
    }

    private func runPending() {
        while let job = takePending() {
            if encode(job) { return }
            recordDrop()
        }
    }

    private func takePending() -> Job? {
        mailbox.withLock { state in
            let job = state.pending
            state.pending = nil
            state.scheduled = job != nil
            return job
        }
    }

    private func encode(_ job: Job) -> Bool {
        let frame = job.frame
        let image = frame.image
        guard CVPixelBufferGetPlaneCount(image) == 2 else { return false }

        let transfer = HDR.transfer(image, frame.format)
        if transfer & 3 != 0 && !reportedHDR {
            reportedHDR = true
            let line = "Video: HDR input (\(HDR.name(transfer)), \(HDR.mode == .auto ? "tagged" : "forced by --hdr")) "
                + (HDR.display ? "shown as HDR (PQ) on the screen; OBS/Syphon gets SDR: " : "tone mapped to SDR: ")
                + "peak \(Int(HDR.peak)) nits, white \(Int(HDR.white)) nits\n"
            DispatchQueue.global(qos: .utility).async { fputs(line, stderr) }
        }
        let tenBit = HDR.isTenBit(job.pixelFormat)

        let width = CVPixelBufferGetWidth(image), height = CVPixelBufferGetHeight(image)
        let gpu = GPU.shared
        if sourceTransfer != transfer { previousSlot = nil; sourceTransfer = transfer }   // SDR <-> HDR: MAD history is not comparable
        if pool?.width != width || pool?.height != height || sourcePixelFormat != job.pixelFormat {
            previousSlot = nil
            pool = nil
            pool = try? TexturePool(count: Self.poolDepth, width: width, height: height, label: "video.real")
            sourcePixelFormat = job.pixelFormat
        }

        guard let target = pool?.checkout() else { return false }
        guard let y = gpu.texture(from: image, plane: 0, format: tenBit ? .r16Unorm : .r8Unorm),
              let uv = gpu.texture(from: image, plane: 1, format: tenBit ? .rg16Unorm : .rg8Unorm),
              let commands = queue.makeCommandBuffer() else {
            target.lease.release()
            return false
        }
        let found = chromaSiting(image, frame.format)
        let lumaSize = SIMD2(Float(y.0.width), Float(y.0.height))
        let chromaSize = SIMD2(Float(uv.0.width), Float(uv.0.height))
        let chromaOffset = SIMD2(found.siting.horizontal, found.siting.vertical) * (0.5 / chromaSize - 0.5 / lumaSize)
        var color = ColorParameters(buffer: image, description: frame.format, layout: 0,
                                    tenBit: tenBit, chromaOffset: chromaOffset)
        let encoded = encodeConversion(commands, target.texture, y.0, uv.0, &color)

        let previous = previousSlot
        let slot = previous.map { 1 - $0 } ?? 0
        let hasPrevious = previous != nil
        guard encoded, encodeMAD(commands, y.0, &color, slot: slot, hasPrevious: hasPrevious) else {
            target.lease.release()
            return false
        }

        commands.addCompletedHandler { [self] completed in
            let ready = hostNow()
            // CVMetalTexture retains the Core Video mapping for its Metal view.
            withExtendedLifetime((image, y.1, uv.1)) {}
            let ok = completed.status == .completed
            let mad = hasPrevious && ok ? Double(result.contents().load(as: Float.self)) : 255
            work.async { [self] in
                if ok {
                    previousSlot = slot
                    let picture = Picture(kind: .real, epoch: 0, id: frame.id, fraction: 0, alpha: 0,
                                          texture: target.texture, lease: target.lease,
                                          arrival: frame.arrival, due: frame.arrival, ready: ready)
                    job.done(picture, mad)
                } else {
                    target.lease.release()
                    recordDrop()
                }
                runPending()
            }
        }
        commands.commit()
        return true
    }

    private func encodeConversion(_ commands: MTLCommandBuffer, _ target: MTLTexture,
                                  _ y: MTLTexture, _ uv: MTLTexture, _ color: inout ColorParameters) -> Bool {
        pass.colorAttachments[0].texture = target
        let encoder = commands.makeRenderCommandEncoder(descriptor: pass)
        pass.colorAttachments[0].texture = nil
        guard let encoder else { return false }
        encoder.setRenderPipelineState(convert)
        encoder.setFragmentTexture(y, index: 0)
        encoder.setFragmentTexture(uv, index: 1)
        encoder.setFragmentTexture(uv, index: 2)
        encoder.setFragmentBytes(&color, length: MemoryLayout<ColorParameters>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        return true
    }

    private func encodeMAD(_ commands: MTLCommandBuffer, _ source: MTLTexture, _ color: inout ColorParameters,
                           slot: Int, hasPrevious: Bool) -> Bool {
        guard let area = commands.makeComputeCommandEncoder() else { return false }
        var compare: UInt32 = hasPrevious ? 1 : 0
        area.setComputePipelineState(downsample)
        area.setTexture(source, index: 0)
        area.setBuffer(luma[slot], offset: 0, index: 0)
        area.setBuffer(luma[1 - slot], offset: 0, index: 1)
        area.setBuffer(partial, offset: 0, index: 2)
        area.setBytes(&compare, length: MemoryLayout<UInt32>.size, index: 3)
        area.setBytes(&color, length: MemoryLayout<ColorParameters>.stride, index: 4)
        let groups = MTLSize(width: Self.cells / Self.threads.width, height: 1, depth: 1)
        area.dispatchThreadgroups(groups, threadsPerThreadgroup: Self.threads)
        area.endEncoding()
        guard hasPrevious else { return true }

        guard let sum = commands.makeComputeCommandEncoder() else { return false }
        sum.setComputePipelineState(reduce)
        sum.setBuffer(partial, offset: 0, index: 0)
        sum.setBuffer(result, offset: 0, index: 1)
        sum.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: Self.threads)
        sum.endEncoding()
        return true
    }
}

extension Video {
    static func selftest() -> Bool {
        guard MTLCreateSystemDefaultDevice() != nil else {
            print("Video.selftest: Metal unavailable")
            return false
        }
        do {
            let bars: [SIMD3<Double>] = [
                SIMD3(0.75, 0.75, 0.75), SIMD3(0.75, 0.75, 0), SIMD3(0, 0.75, 0.75),
                SIMD3(0, 0.75, 0), SIMD3(0.75, 0, 0.75), SIMD3(0.75, 0, 0),
                SIMD3(0, 0, 0.75), SIMD3(0, 0, 0)
            ]
            let variants = [(false, false), (true, false), (true, true)]
            for (full, tagVideoRangeBufferAsFull) in variants {
                let video = try Video(Config())
                let image = try makeBars(bars, full: full, tagVideoRangeBufferAsFull: tagVideoRangeBufferAsFull, lift: 0)
                let brighter = try makeBars(bars, full: full, tagVideoRangeBufferAsFull: tagVideoRangeBufferAsFull, lift: 5)
                let firstMAD = try video.testFrame(image, id: 1) { picture in
                    let error = try maxBarError(picture.texture, bars: bars, queue: video.queue)
                    let range = tagVideoRangeBufferAsFull ? "full (tagged 420v)" : (full ? "full (420f)" : "limited (420v)")
                    print("Video.selftest: measured BT.709 \(range) max RGB error \(error) codes")
                    guard error <= 2 else { throw PlayerError.gpu("color bar error exceeds two codes") }
                }
                let identicalMAD = try video.testFrame(image, id: 2)
                let changedMAD = try video.testFrame(brighter, id: 3)
                print("Video.selftest: measured MAD first=\(firstMAD), identical=\(identicalMAD), luma +5=\(changedMAD)")
                guard firstMAD == 255, identicalMAD == 0, abs(changedMAD - 5) < 0.001, video.dropped == 0 else {
                    throw PlayerError.gpu("unexpected video MAD or dropped frame")
                }
                if !full {
                    let fullRange = try makeBars(bars, full: true, tagVideoRangeBufferAsFull: false, lift: 0)
                    let resized = try makeBars(bars, full: true, tagVideoRangeBufferAsFull: false, lift: 0,
                                               width: 1280, height: 720)
                    let changedFormatMAD = try video.testFrame(fullRange, id: 4)
                    let resizedMAD = try video.testFrame(resized, id: 5) { picture in
                        guard picture.texture.width == 1280, picture.texture.height == 720 else {
                            throw PlayerError.gpu("incorrect video texture size after resize")
                        }
                    }
                    guard changedFormatMAD == 255, resizedMAD == 255 else {
                        throw PlayerError.gpu("video MAD history survived a format or size change")
                    }
                }
            }
            return true
        } catch {
            print("Video.selftest: \(error)")
            return false
        }
    }

    private func testFrame(_ image: CVPixelBuffer, id: UInt64,
                           check: (Picture) throws -> Void = { _ in }) throws -> Double {
        let delivered = DispatchSemaphore(value: 0)
        let output = Mutex((waiting: true, result: Optional<(Picture, Double)>.none))
        let time = hostNow()
        prepare(Frame(id: id, pts: time, arrival: time, image: image, format: nil)) { picture, mad in
            let saved = output.withLock { state -> Bool in
                guard state.waiting else { return false }
                state.result = (picture, mad)
                return true
            }
            if saved { delivered.signal() } else { picture.lease.release() }
        }
        let signalled = delivered.wait(timeout: .now() + 5) == .success
        let result = output.withLock { state -> (Picture, Double)? in
            state.waiting = false
            let value = state.result
            state.result = nil
            return value
        }
        guard let (picture, mad) = result else {
            throw PlayerError.gpu("timed out waiting for video selftest frame \(id)")
        }
        defer { picture.lease.release() }
        guard signalled, picture.kind == .real, picture.id == id, picture.fraction == 0, picture.alpha == 0,
              picture.arrival == time, picture.due == time, picture.ready >= time else {
            throw PlayerError.gpu("incorrect video picture metadata")
        }
        try check(picture)
        return mad
    }

    private static func makeBars(_ bars: [SIMD3<Double>], full: Bool,
                                 tagVideoRangeBufferAsFull: Bool, lift: Int,
                                 width: Int = 1296, height: Int = 722) throws -> CVPixelBuffer {
        // The default dimensions exercise non-integer scale factors for the area filter.
        let attrs: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true
        ]
        let type = full && !tagVideoRangeBufferAsFull ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                                                     : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        var buffer: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, width, height, type, attrs as CFDictionary, &buffer) == kCVReturnSuccess,
              let buffer else { throw PlayerError.gpu("cannot make color bar pixel buffer") }
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        if tagVideoRangeBufferAsFull {
            CVBufferSetAttachment(buffer, kCMFormatDescriptionExtension_FullRangeVideo, kCFBooleanTrue, .shouldPropagate)
        }
        guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else {
            throw PlayerError.gpu("cannot lock color bar pixel buffer")
        }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let luma = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)?.assumingMemoryBound(to: UInt8.self),
              let chroma = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)?.assumingMemoryBound(to: UInt8.self) else {
            throw PlayerError.gpu("missing color bar pixel buffer planes")
        }
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let uvStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        let codes = bars.map { rgb -> (UInt8, UInt8, UInt8) in
            let y = 0.2126 * rgb.x + 0.7152 * rgb.y + 0.0722 * rgb.z
            let yCode = (full ? 0.0 : 16.0) + (full ? 255.0 : 219.0) * y
            let cRange = full ? 255.0 : 224.0
            return (UInt8(Int(yCode.rounded()) + lift),
                    UInt8((128 + cRange * (rgb.z - y) / 1.8556).rounded()),
                    UInt8((128 + cRange * (rgb.x - y) / 1.5748).rounded()))
        }
        for y in 0..<height {
            for x in 0..<width { luma[y * yStride + x] = codes[x * bars.count / width].0 }
        }
        for y in 0..<(height / 2) {
            for x in stride(from: 0, to: width, by: 2) {
                let code = codes[x * bars.count / width]
                chroma[y * uvStride + x] = code.1
                chroma[y * uvStride + x + 1] = code.2
            }
        }
        return buffer
    }

    private static func maxBarError(_ texture: MTLTexture, bars: [SIMD3<Double>],
                                    queue: MTLCommandQueue) throws -> Int {
        let rowBytes = (texture.width * 4 + 255) & ~255
        guard let bytes = queue.device.makeBuffer(length: rowBytes, options: .storageModeShared),
              let commands = queue.makeCommandBuffer(), let blit = commands.makeBlitCommandEncoder() else {
            throw PlayerError.gpu("cannot encode color bar readback")
        }
        blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0,
                  sourceOrigin: MTLOrigin(x: 0, y: texture.height / 2, z: 0),
                  sourceSize: MTLSize(width: texture.width, height: 1, depth: 1),
                  to: bytes, destinationOffset: 0, destinationBytesPerRow: rowBytes, destinationBytesPerImage: rowBytes)
        blit.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        guard commands.status == .completed else { throw PlayerError.gpu("color bar readback failed") }

        let row = bytes.contents().assumingMemoryBound(to: UInt8.self)
        var maximum = 0
        for (i, rgb) in bars.enumerated() {
            let center = (2 * i + 1) * texture.width / (2 * bars.count)
            for (channel, value) in [rgb.z, rgb.y, rgb.x, 1].enumerated() {
                maximum = max(maximum, abs(Int(row[4 * center + channel]) - Int((255 * value).rounded())))
            }
        }
        return maximum
    }
}

// MARK: - HDR selftest (lead): PQ x420 patches -> Video (real) and Motion (predicted) both equal the CPU tone map
// Integrated build only (needs the real Motion); Tests.swift shims it otherwise.

#if PLAYER_INTEGRATED
extension Video {
    static func hdrSelftest() -> Bool {
        // Linear BT.2020 nits per patch: greys (shadow, 100, SDR white, 1000 = peak, 4000 = above peak), saturated R/G/B, a dark blue.
        let patches: [SIMD3<Float>] = [SIMD3(1, 1, 1), SIMD3(100, 100, 100), SIMD3(203, 203, 203), SIMD3(1000, 1000, 1000),
                                       SIMD3(4000, 4000, 4000), SIMD3(300, 20, 10), SIMD3(15, 250, 30), SIMD3(5, 10, 6)]
        func pqEncode(_ n: Float) -> Float {
            let m1: Float = 0.1593017578125, m2: Float = 78.84375, c1: Float = 0.8359375, c2: Float = 18.8515625, c3: Float = 18.6875
            let y = powf(max(n, 0) / 10000, m1)
            return powf((c1 + c2 * y) / (1 + c3 * y), m2)
        }
        let (w, h) = (1920, 1080)
        var failures = 0
        func check(_ name: String, _ ok: Bool, _ detail: String) {
            print("HDR.selftest: \(ok ? "ok  " : "FAIL") \(name): \(detail)")
            if !ok { failures += 1 }
        }
        do {
            // Exact 10-bit codes per patch, and the CPU expectation from those same (quantised) codes.
            let codes = patches.map { lin -> (y: UInt16, cb: UInt16, cr: UInt16) in
                let e = SIMD3(pqEncode(lin.x), pqEncode(lin.y), pqEncode(lin.z))
                let y = 0.2627 * e.x + 0.6780 * e.y + 0.0593 * e.z
                return (UInt16((64 + 876 * y).rounded()), UInt16((512 + 896 * (e.z - y) / 1.8814).rounded()),
                        UInt16((512 + 896 * (e.x - y) / 1.4746).rounded()))
            }
            let expected = codes.map { c -> SIMD3<Float> in
                let y = (Float(c.y) - 64) / 876, cb = (Float(c.cb) - 512) / 896, cr = (Float(c.cr) - 512) / 896
                let r = y + 1.4746 * cr, b = y + 1.8814 * cb, g = (y - 0.2627 * r - 0.0593 * b) / 0.6780
                return HDR.toSDR(SIMD3(r, g, b), transfer: 1, peak: HDR.peak, white: HDR.white) * 255
            }
            var pbo: CVPixelBuffer?
            let attrs = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](), kCVPixelBufferMetalCompatibilityKey as String: true] as CFDictionary
            guard CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, attrs, &pbo) == kCVReturnSuccess, let pb = pbo else {
                throw PlayerError.gpu("cannot make x420 buffer")
            }
            CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
            CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
            CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, .shouldPropagate)
            CVPixelBufferLockBaseAddress(pb, [])
            let yp = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt16.self)
            let cp = CVPixelBufferGetBaseAddressOfPlane(pb, 1)!.assumingMemoryBound(to: UInt16.self)
            let ys = CVPixelBufferGetBytesPerRowOfPlane(pb, 0) / 2, cs = CVPixelBufferGetBytesPerRowOfPlane(pb, 1) / 2
            for y in 0..<h { for x in 0..<w { yp[y * ys + x] = codes[x * patches.count / w].y << 6 } }
            for y in 0..<(h / 2) { for x in 0..<(w / 2) {
                let c = codes[2 * x * patches.count / w]
                cp[y * cs + 2 * x] = c.cb << 6; cp[y * cs + 2 * x + 1] = c.cr << 6
            } }
            CVPixelBufferUnlockBaseAddress(pb, [])
            let now = hostNow()
            let frame = Frame(id: 1, pts: now, arrival: now, image: pb, format: nil)

            let video = try Video(Config())
            var real: [UInt8] = []
            _ = try video.testFrame(pb, id: 1) { picture in real = try readAll(picture.texture, queue: video.queue) }
            let motion = try Motion(Config())
            guard let out = motion.forecastSync(frame, frame, alpha: 0), let predicted = motion.readBGRA(out) else {
                throw PlayerError.gpu("Motion gave no HDR prediction")
            }
            var worstReal = 0, worstPredicted = 0, report: [String] = []
            for (i, e) in expected.enumerated() {
                let x = (2 * i + 1) * w / (2 * patches.count), o = ((h / 2) * w + x) * 4   // BGRA
                let want = [Int(e.z.rounded()), Int(e.y.rounded()), Int(e.x.rounded())]
                let r = (0..<3).map { abs(Int(real[o + $0]) - want[$0]) }.max()!
                let p = (0..<3).map { abs(Int(predicted[o + $0]) - want[$0]) }.max()!
                worstReal = max(worstReal, r); worstPredicted = max(worstPredicted, p)
                report.append("\(Int(patches[i].x))/\(Int(patches[i].y))/\(Int(patches[i].z)) nits -> RGB \(want[2]),\(want[1]),\(want[0])")
            }
            print("HDR.selftest: patches (PQ, peak \(Int(HDR.peak)), white \(Int(HDR.white))): " + report.joined(separator: "; "))
            check("real (Video) vs CPU tone map", worstReal <= 2, "max \(worstReal) codes at patch centres")
            check("predicted (Motion) vs CPU tone map", worstPredicted <= 2, "max \(worstPredicted) codes at patch centres")
            var mx = 0
            for i in 0..<min(real.count, predicted.count) where i % 4 != 3 { mx = max(mx, abs(Int(real[i]) - Int(predicted[i]))) }
            check("real vs predicted, whole frame", mx <= 1 && real.count == predicted.count, "max \(mx) codes (no flicker between real and predicted)")
            let white = Int(expected[2].x.rounded()), peak = Int(expected[3].x.rounded()), above = Int(expected[4].x.rounded())
            check("curve shape", white >= 220 && white <= 235 && peak == 255 && above == 255 && Int(expected[1].x) < white,
                  "203 nits -> \(white), 1000 -> \(peak), 4000 -> \(above)")
            check("no dropped frames", video.dropped == 0, "\(video.dropped)")

            // Card that sends HDR10 with wrong tags: macOS-style default BT.709 matrix/primaries/transfer + --hdr pq must give
            // the same picture as correctly tagged PQ (forced mode ignores the tags).
            let saved = HDR.mode
            defer { HDR.mode = saved }
            HDR.mode = .pq
            for k in [kCVImageBufferYCbCrMatrixKey, kCVImageBufferColorPrimariesKey, kCVImageBufferTransferFunctionKey] {
                CVBufferSetAttachment(pb, k, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)   // same string for all three keys
            }
            var forced: [UInt8] = []
            _ = try video.testFrame(pb, id: 2) { picture in forced = try readAll(picture.texture, queue: video.queue) }
            var fx = 0
            for i in 0..<min(real.count, forced.count) where i % 4 != 3 { fx = max(fx, abs(Int(real[i]) - Int(forced[i]))) }
            check("--hdr pq on 709-tagged buffer == tagged PQ", fx <= 1 && forced.count == real.count, "max \(fx) codes")

            // --hdr-display: pictures keep the PQ signal (real and predicted alike) for an HDR screen.
            HDR.mode = .auto
            for (k, v) in [(kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020), (kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020),
                           (kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ)] { CVBufferSetAttachment(pb, k, v, .shouldPropagate) }
            let savedDisplay = HDR.display
            defer { HDR.display = savedDisplay }
            HDR.display = true
            var pqReal: [UInt8] = []
            _ = try video.testFrame(pb, id: 3) { picture in pqReal = try readAll(picture.texture, queue: video.queue) }
            guard let pqOut = motion.forecastSync(frame, frame, alpha: 0), let pqPred = motion.readBGRA(pqOut) else { throw PlayerError.gpu("no HDR-display prediction") }
            var dReal = 0, dPred = 0, dRP = 0
            for (i, c) in codes.enumerated() {
                let x = (2 * i + 1) * w / (2 * patches.count), o = ((h / 2) * w + x) * 4
                let y = (Float(c.y) - 64) / 876, cb = (Float(c.cb) - 512) / 896, cr = (Float(c.cr) - 512) / 896
                let r = y + 1.4746 * cr, b = y + 1.8814 * cb, g = (y - 0.2627 * r - 0.0593 * b) / 0.6780
                let e = HDR.toSDR(SIMD3(r, g, b), transfer: 1 | HDR.displayPQ, peak: HDR.peak, white: HDR.white) * 255
                let want = [Int(e.z.rounded()), Int(e.y.rounded()), Int(e.x.rounded())]
                dReal = max(dReal, (0..<3).map { abs(Int(pqReal[o + $0]) - want[$0]) }.max()!)
                dPred = max(dPred, (0..<3).map { abs(Int(pqPred[o + $0]) - want[$0]) }.max()!)
            }
            for i in 0..<min(pqReal.count, pqPred.count) where i % 4 != 3 { dRP = max(dRP, abs(Int(pqReal[i]) - Int(pqPred[i]))) }
            check("--hdr-display keeps PQ (real, predicted vs CPU; real vs predicted)", dReal <= 1 && dPred <= 1 && dRP <= 1,
                  "max \(dReal) / \(dPred) / \(dRP) codes")
            let sdrWhite = HDR.toPQ(SIMD3<Float>(repeating: 1), transfer: 0, peak: HDR.peak, white: HDR.white)
            check("SDR white on an HDR screen = 203 nits", abs(sdrWhite.x - 0.5806) < 0.003, "PQ \(sdrWhite.x)")
        } catch {
            print("HDR.selftest: \(error)")
            return false
        }
        return failures == 0
    }

    private static func readAll(_ texture: MTLTexture, queue: MTLCommandQueue) throws -> [UInt8] {
        let rowBytes = texture.width * 4
        guard let bytes = queue.device.makeBuffer(length: rowBytes * texture.height, options: .storageModeShared),
              let commands = queue.makeCommandBuffer(), let blit = commands.makeBlitCommandEncoder() else {
            throw PlayerError.gpu("cannot encode readback")
        }
        blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: texture.width, height: texture.height, depth: 1),
                  to: bytes, destinationOffset: 0, destinationBytesPerRow: rowBytes, destinationBytesPerImage: rowBytes * texture.height)
        blit.endEncoding(); commands.commit(); commands.waitUntilCompleted()
        return Array(UnsafeBufferPointer(start: bytes.contents().assumingMemoryBound(to: UInt8.self), count: rowBytes * texture.height))
    }
}
#endif


/// Raw luma (Y plane) samples on a grid, and their mean absolute difference in 8-bit codes (10-bit: top 8 bits).
/// Used by the quality test and by the live whip detector (Pipeline.whipMAD): a camera whip faster than the block search
/// reaches shows as a large MAD between the two frames an in-between spans. 4x2 and 8x4 grids agree (ratio 1.004).
enum LumaGrid {
    static func grid(_ pb: CVPixelBuffer, rowStep: Int, colStep: Int) -> [UInt8] {
        guard CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess, let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0) else { return [] }
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let w = CVPixelBufferGetWidthOfPlane(pb, 0), h = CVPixelBufferGetHeightOfPlane(pb, 0), bpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        let n = ((w + colStep - 1) / colStep) * ((h + rowStep - 1) / rowStep)
        let ten = HDR.isTenBit(CVPixelBufferGetPixelFormatType(pb))   // 10-bit in the high bits of 16-bit words: keep the top 8
        return [UInt8](unsafeUninitializedCapacity: n) { buf, count in
            var i = 0
            for y in stride(from: 0, to: h, by: rowStep) {
                if ten {
                    let row = (base + y * bpr).assumingMemoryBound(to: UInt16.self)
                    for x in stride(from: 0, to: w, by: colStep) { buf[i] = UInt8(row[x] >> 8); i += 1 }
                } else {
                    let row = (base + y * bpr).assumingMemoryBound(to: UInt8.self)
                    for x in stride(from: 0, to: w, by: colStep) { buf[i] = row[x]; i += 1 }
                }
            }
            count = i
        }
    }

    static func mad(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return .nan }
        var s: UInt64 = 0
        a.withUnsafeBufferPointer { pa in b.withUnsafeBufferPointer { pb in
            var i = 0
            while i < pa.count {   // 4096-sample chunks: the UInt32 sum cannot overflow
                var acc: UInt32 = 0; let e = min(pa.count, i + 4096)
                while i < e { let d = Int16(pa[i]) - Int16(pb[i]); acc &+= UInt32(d < 0 ? -d : d); i += 1 }
                s &+= UInt64(acc)
            }
        } }
        return Double(s) / Double(a.count)
    }
}
