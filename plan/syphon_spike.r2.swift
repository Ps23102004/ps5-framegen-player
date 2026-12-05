// Build from the project root (zsh or bash):
// (scratch=$(mktemp -d) && trap 'find "$scratch" -depth -delete' EXIT &&
//  sed -n '/^<?xml/,/^<\/plist>/p' research/probes/syphon_spike.swift > "$scratch/Info.plist" &&
//  xcrun swiftc -O -swift-version 5 -target arm64-apple-macos27.0 -F vendor/Frameworks -framework Syphon \
//    -module-cache-path "$scratch/modules" \
//    -Xlinker -rpath -Xlinker @executable_path/../../vendor/Frameworks \
//    -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$scratch/Info.plist" \
//    research/probes/syphon_spike.swift -o research/probes/syphon_spike)
/*
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key>
    <string>local.ps5-framegen.syphon-spike</string>
    <key>NSCameraUsageDescription</key>
    <string>Read video from the Elgato 4K S for the PS5 Capture Syphon server.</string>
</dict>
</plist>
*/

import AppKit
import AVFoundation
import CoreMedia
import CoreVideo
import Darwin
import Metal
import Syphon

private struct ProbeError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private struct Options {
    var capture = CGSize(width: 2560, height: 1440)
    var publish = CGSize(width: 2560, height: 1440)
    var seconds: Double?
    var selftest = false

    init(_ arguments: [String]) throws {
        var args = arguments.makeIterator()
        while let flag = args.next() {
            if flag == "--selftest" {
                selftest = true
                continue
            }
            guard let value = args.next() else { throw ProbeError("Missing value for \(flag)") }
            switch flag {
            case "--format":
                switch value {
                case "2160p60": capture = CGSize(width: 3840, height: 2160)
                case "1440p60": capture = CGSize(width: 2560, height: 1440)
                case "1080p60": capture = CGSize(width: 1920, height: 1080)
                default: throw ProbeError("Expected --format 2160p60|1440p60|1080p60")
                }
            case "--publish":
                let dimensions = value.lowercased().split(separator: "x", omittingEmptySubsequences: false)
                guard dimensions.count == 2,
                      let width = Int(dimensions[0]), let height = Int(dimensions[1]),
                      (1...16384).contains(width), (1...16384).contains(height) else {
                    throw ProbeError("Expected --publish WxH with dimensions in 1...16384")
                }
                publish = CGSize(width: width, height: height)
            case "--seconds":
                guard let duration = Double(value), duration.isFinite, duration > 0,
                      duration < Double(Int.max) / 1_000_000_000 else {
                    throw ProbeError("Expected a positive duration in seconds")
                }
                seconds = duration
            default:
                throw ProbeError("Unknown option \(flag)")
            }
        }
    }
}

private func fourCC(_ value: OSType) -> String {
    let bytes = [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: value >> $0) }
    return bytes.allSatisfy { (32...126).contains($0) }
        ? String(decoding: bytes, as: UTF8.self)
        : String(format: "0x%08x", value)
}

private func describe(_ format: AVCaptureDevice.Format) -> String {
    let description = format.formatDescription
    let size = CMVideoFormatDescriptionGetDimensions(description)
    let ranges = format.videoSupportedFrameRateRanges.map {
        String(format: "%.3f–%.3f", $0.minFrameRate, $0.maxFrameRate)
    }.joined(separator: ", ")
    return "\(size.width)x\(size.height) '\(fourCC(description.mediaSubType.rawValue))' [\(ranges)] fps"
}

private func activeFormat(_ device: AVCaptureDevice) -> String {
    let min = device.activeVideoMinFrameDuration
    let max = device.activeVideoMaxFrameDuration
    return "\(describe(device.activeFormat)), active durations \(min.value)/\(min.timescale)–\(max.value)/\(max.timescale) s"
}

// nil = compressed or unknown FourCC, never eligible.
private func formatPreference(_ subtype: OSType) -> Int? {
    switch subtype {
    case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange: return 0
    case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange: return 1
    case kCVPixelFormatType_422YpCbCr8, kCVPixelFormatType_422YpCbCr8_yuvs: return 2
    case kCVPixelFormatType_422YpCbCr8FullRange,
         kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_422YpCbCr8BiPlanarFullRange,
         kCVPixelFormatType_420YpCbCr8Planar, kCVPixelFormatType_420YpCbCr8PlanarFullRange: return 3
    default: return nil
    }
}

private func selectFormat(_ device: AVCaptureDevice, size: CGSize) throws
    -> (format: AVCaptureDevice.Format, range: AVFrameRateRange) {
    let candidates = device.formats.compactMap { format -> (AVCaptureDevice.Format, AVFrameRateRange, Int)? in
        print("Candidate \(describe(format))")
        let description = format.formatDescription
        let dimensions = CMVideoFormatDescriptionGetDimensions(description)
        guard let rank = formatPreference(description.mediaSubType.rawValue),
              dimensions.width == Int(size.width), dimensions.height == Int(size.height),
              let range = format.videoSupportedFrameRateRanges.max(by: { $0.maxFrameRate < $1.maxFrameRate }),
              range.maxFrameRate >= 59.9 else { return nil }
        return (format, range, rank)
    }
    // Only uncompressed 8-bit 4:2:0/4:2:2 remain: maximize fps, then break rate ties by FourCC preference.
    guard let chosen = candidates.min(by: { lhs, rhs in
        if lhs.1.maxFrameRate != rhs.1.maxFrameRate { return lhs.1.maxFrameRate > rhs.1.maxFrameRate }
        return lhs.2 < rhs.2
    }) else {
        throw ProbeError("No uncompressed 8-bit 4:2:0/4:2:2 \(Int(size.width))x\(Int(size.height)) Elgato format "
            + "at ≥59.9 fps (compressed and unknown FourCCs are not eligible)")
    }
    print("Chosen \(describe(chosen.0)) at \(String(format: "%.3f", chosen.1.maxFrameRate)) fps")
    return (chosen.0, chosen.1)
}

private let shader = #"""
#include <metal_stdlib>
using namespace metal;

struct VertexOut {
    float4 position [[position]];
    float2 uv;
};

struct ColorParameters {
    float4 offsetAndScale;
    float2 krKb;
    float2 chromaOffset;
    uint layout;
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
    return float4(saturate(float3(r, g, b)), 1.0);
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

    init(buffer: CVPixelBuffer, description: CMFormatDescription?, layout: UInt32, tenBit: Bool,
         chromaOffset: SIMD2<Float>) {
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
        switch matrix {
        case let value where value == (kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String):
            krKb = SIMD2(0.299, 0.114)
        case let value where value == (kCVImageBufferYCbCrMatrix_ITU_R_2020 as String):
            krKb = SIMD2(0.2627, 0.0593)
        case let value where value == (kCVImageBufferYCbCrMatrix_SMPTE_240M_1995 as String):
            krKb = SIMD2(0.2122, 0.0865)
        default: krKb = SIMD2(0.2126, 0.0722)
        }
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

// Per-frame outcome; the case name is the CSV `result` value.
private enum Outcome: UInt8, Error {
    case pending, published, dropped, superseded, gpuBackpressure, noPixelBuffer, noIOSurface,
         unsupportedPixelFormat, unexpectedPlaneCount, textureCache, noCommandBuffer, noRenderEncoder, gpuError
}

// Used only by the conversion worker thread.
private final class Converter {
    let commandQueue: MTLCommandQueue
    let target: MTLTexture
    private let pipeline: MTLRenderPipelineState
    private let textureCache: CVMetalTextureCache
    private let pass = MTLRenderPassDescriptor()
    private var bound: [MTLTexture?] = [nil, nil, nil]
    private var reportedCacheError = false

    init(device: MTLDevice, size: CGSize) throws {
        guard let queue = device.makeCommandQueue() else { throw ProbeError("Cannot create Metal command queue") }
        commandQueue = queue
        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(nil, nil, device, nil, &cache) == kCVReturnSuccess,
              let cache else { throw ProbeError("Cannot create CVMetalTextureCache") }
        textureCache = cache

        let library = try device.makeLibrary(source: shader, options: nil)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "fullscreen")
        descriptor.fragmentFunction = library.makeFunction(name: "convert")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        pipeline = try device.makeRenderPipelineState(descriptor: descriptor)

        let texture = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: Int(size.width), height: Int(size.height), mipmapped: false
        )
        texture.storageMode = .private
        texture.usage = [.renderTarget, .shaderRead]
        guard let target = device.makeTexture(descriptor: texture) else {
            throw ProbeError("Cannot allocate publish texture")
        }
        self.target = target
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
    }

    // Fills `wrappers` (which the caller must keep until GPU completion) and returns the chroma siting
    // applied, or nil when the layout has no separate chroma planes.
    func encode(_ pixelBuffer: CVPixelBuffer, description: CMFormatDescription?,
                wrappers: inout [CVMetalTexture?], on commands: MTLCommandBuffer)
        throws -> (siting: ChromaSiting, defaulted: Bool)? {
        guard CVPixelBufferGetIOSurface(pixelBuffer) != nil else { throw Outcome.noIOSurface }
        let subtype = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let layout: UInt32, planes: Int, tenBit: Bool
        switch subtype {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
             kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_422YpCbCr8BiPlanarFullRange:
            (layout, planes, tenBit) = (0, 2, false)
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
             kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_422YpCbCr10BiPlanarFullRange:
            (layout, planes, tenBit) = (0, 2, true)
        case kCVPixelFormatType_420YpCbCr8Planar, kCVPixelFormatType_420YpCbCr8PlanarFullRange:
            (layout, planes, tenBit) = (1, 3, false)
        case kCVPixelFormatType_422YpCbCr8, kCVPixelFormatType_422YpCbCr8_yuvs, kCVPixelFormatType_422YpCbCr8FullRange:
            (layout, planes, tenBit) = (2, 1, false)
        case kCVPixelFormatType_32BGRA:
            (layout, planes, tenBit) = (3, 1, false)
        default:
            throw Outcome.unsupportedPixelFormat
        }
        let planeCount = CVPixelBufferGetPlaneCount(pixelBuffer)
        guard planeCount == (layout < 2 ? planes : 0) else { throw Outcome.unexpectedPlaneCount }
        var lumaSize = SIMD2<Float>(1, 1)
        var chromaSize = SIMD2<Float>(1, 1)
        for plane in 0..<planes {
            let format: MTLPixelFormat
            switch layout {
            case 0: format = plane == 0 ? (tenBit ? .r16Unorm : .r8Unorm) : (tenBit ? .rg16Unorm : .rg8Unorm)
            case 1: format = .r8Unorm
            case 2: format = subtype == kCVPixelFormatType_422YpCbCr8 ? .bgrg422 : .gbgr422
            default: format = .bgra8Unorm
            }
            let width = planeCount == 0 ? CVPixelBufferGetWidth(pixelBuffer) : CVPixelBufferGetWidthOfPlane(pixelBuffer, plane)
            let height = planeCount == 0 ? CVPixelBufferGetHeight(pixelBuffer) : CVPixelBufferGetHeightOfPlane(pixelBuffer, plane)
            if plane == 0 { lumaSize = SIMD2(Float(width), Float(height)) } else { chromaSize = SIMD2(Float(width), Float(height)) }
            var wrapper: CVMetalTexture?
            let result = CVMetalTextureCacheCreateTextureFromImage(
                nil, textureCache, pixelBuffer, nil, format, width, height, plane, &wrapper
            )
            guard result == kCVReturnSuccess, let wrapper, let texture = CVMetalTextureGetTexture(wrapper) else {
                if !reportedCacheError {
                    reportedCacheError = true
                    FileHandle.standardError.write(Data("syphon_spike: CVMetalTextureCache error \(result) (reported once)\n".utf8))
                }
                throw Outcome.textureCache
            }
            wrappers[plane] = wrapper
            bound[plane] = texture
        }

        // A sample co-sited with the first luma sample of each subsampled pair sits 0.5/chroma − 0.5/luma
        // (normalized) further along than a centred one; this is 0 when a dimension is not subsampled.
        var siting: (siting: ChromaSiting, defaulted: Bool)?
        var chromaOffset = SIMD2<Float>(0, 0)
        if layout < 2 {
            let found = chromaSiting(pixelBuffer, description)
            siting = found
            chromaOffset = SIMD2(found.siting.horizontal, found.siting.vertical) * (0.5 / chromaSize - 0.5 / lumaSize)
        }

        guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { throw Outcome.noRenderEncoder }
        var color = ColorParameters(buffer: pixelBuffer, description: description, layout: layout,
                                    tenBit: tenBit, chromaOffset: chromaOffset)
        encoder.setRenderPipelineState(pipeline)
        for index in 0..<3 {
            encoder.setFragmentTexture(bound[min(index, planes - 1)], index: index)
        }
        encoder.setFragmentBytes(&color, length: MemoryLayout<ColorParameters>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        for index in 0..<3 { bound[index] = nil }
        return siting
    }
}

private struct Frame {
    var callback = Double.nan
    var hostPTS = Double.nan
    var ageMS = Double.nan
    var pixelFormat: OSType = 0
    // Set on the delivery queue: .pending means handed to the worker, whose outcome is stored separately.
    var capture = Outcome.pending
}

private final class FrameLog {
    private let capacity = 262_144
    // Capture side: written only on the serial delivery queue, so it takes no lock.
    private var ring: [Frame]
    private var events = 0
    private var delivered = 0
    private var dropped = 0
    private var superseded = 0
    private var noImage = 0
    private var firstDelivery = Double.nan
    private var lastDelivery = Double.nan
    // Worker and GPU-completion side: its own lock, never taken on the delivery queue.
    private let resultLock = NSLock()
    private var outcomes: [Outcome]
    private var gpuMS: [Double]
    private var clients: [Bool]
    private var backpressure = 0
    private var failed = 0

    init() {
        ring = Array(repeating: Frame(), count: capacity)
        outcomes = Array(repeating: .pending, count: capacity)
        gpuMS = Array(repeating: .nan, count: capacity)
        clients = Array(repeating: false, count: capacity)
    }

    // Delivery queue only.
    func capture(_ frame: Frame) -> Int {
        let index = events
        ring[index % capacity] = frame
        events += 1
        if frame.capture == .dropped {
            dropped += 1
        } else {
            if delivered == 0 { firstDelivery = frame.callback }
            lastDelivery = frame.callback
            delivered += 1
            if frame.capture == .noPixelBuffer { noImage += 1 }
        }
        return index
    }

    // Delivery queue only: a newer frame replaced this one in the mailbox before the worker took it.
    func supersede(_ index: Int) {
        superseded += 1
        if index >= events - capacity { ring[index % capacity].capture = .superseded }
    }

    // Worker and GPU completion handlers.
    func complete(_ index: Int, _ outcome: Outcome, gpuMS duration: Double = .nan, clients hasClients: Bool) {
        resultLock.lock()
        defer { resultLock.unlock() }
        if outcome == .gpuBackpressure { backpressure += 1 } else if outcome != .published { failed += 1 }
        let slot = index % capacity
        outcomes[slot] = outcome
        gpuMS[slot] = duration
        clients[slot] = hasClients
    }

    // All producers are drained before this call.
    func report(csv writeCSV: Bool) throws {
        let start = max(0, events - capacity)
        var age: [Double] = []
        var gpu: [Double] = []
        var csv = "sequence,callback_host_s,pts_host_s,frame_age_ms,gpu_ms,pixel_format,has_clients,result\n"
        func number(_ value: Double) -> String { value.isFinite ? String(value) : "" }
        for sequence in start..<events {
            let slot = sequence % capacity
            let frame = ring[slot]
            let handed = frame.capture == .pending
            let outcome = handed ? outcomes[slot] : frame.capture
            let duration = handed ? gpuMS[slot] : .nan
            if frame.capture != .dropped, frame.ageMS.isFinite { age.append(frame.ageMS) }
            if duration.isFinite { gpu.append(duration) }
            guard writeCSV else { continue }
            let subtype = frame.pixelFormat == 0 ? "" : fourCC(frame.pixelFormat).replacingOccurrences(of: "\"", with: "\"\"")
            csv += "\(sequence),\(number(frame.callback)),\(number(frame.hostPTS)),\(number(frame.ageMS)),"
            csv += "\(number(duration)),\"\(subtype)\",\(handed && clients[slot] ? 1 : 0),\(outcome)\n"
        }
        age.sort()
        gpu.sort()
        func percentile(_ values: [Double], _ p: Double) -> String {
            guard !values.isEmpty else { return "n/a" }
            return String(format: "%.3f", values[Int(ceil(p * Double(values.count))) - 1])
        }
        let span = lastDelivery - firstDelivery
        let fps = span > 0 ? Double(delivered - 1) / span : 0
        print("Delivered fps: \(String(format: "%.3f", fps)) (\(delivered) frames)")
        print("Drops (didDrop): \(dropped)")
        print("Drops (superseded in newest-wins mailbox before conversion): \(superseded)")
        print("Drops (GPU backpressure, 3 frames in flight): \(backpressure)")
        print("Delivered frames not published: \(superseded + backpressure + noImage + failed) "
            + "(superseded \(superseded), GPU backpressure \(backpressure), no pixel buffer \(noImage), other errors \(failed))")
        print("Frame age ms (\(age.count) samples): p50 \(percentile(age, 0.50)), p99 \(percentile(age, 0.99)), max \(percentile(age, 1))")
        print("GPU convert+publish ms (\(gpu.count) samples): p50 \(percentile(gpu, 0.50)), p99 \(percentile(gpu, 0.99))")
        print("Ring: \(events - start) rows retained, \(start) overwritten")
        guard writeCSV else { return }
        let path = "syphon_spike-\(Int(Date().timeIntervalSince1970))-\(getpid()).csv"
        try csv.write(to: URL(fileURLWithPath: path), atomically: true, encoding: .utf8)
        print("CSV: \(path)")
    }
}

// Retains the camera buffer and its texture wrappers until the GPU has finished with them.
private final class Slot {
    var image: CVPixelBuffer?
    var wrappers: [CVMetalTexture?] = [nil, nil, nil]

    func clear() {
        image = nil
        for index in wrappers.indices { wrappers[index] = nil }
    }
}

private final class Pipeline: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let delivery = DispatchQueue(label: "syphon-spike.video", qos: .userInteractive)
    let log = FrameLog()
    private(set) var chromaNote: String?
    private let session: AVCaptureSession?
    private let converter: Converter
    private let server: SyphonMetalServer
    private let region: CGRect
    private let hostClock = CMClockGetHostTimeClock()
    // Single-slot, newest-wins mailbox from the delivery queue to the conversion worker.
    private let mailboxLock = NSLock()
    private var mailbox: (index: Int, image: CVPixelBuffer, description: CMFormatDescription?)?
    private var closed = false
    private let wake = DispatchSemaphore(value: 0)
    private let workerDone = DispatchSemaphore(value: 0)
    // At most three frames on the GPU; the worker never waits for a slot.
    private let inFlight = DispatchSemaphore(value: 3)
    private let slots = [Slot(), Slot(), Slot()]
    private let slotLock = NSLock()
    private var freeSlots = [2, 1, 0]
    private let gpu = DispatchGroup()

    init(session: AVCaptureSession?, converter: Converter, server: SyphonMetalServer, size: CGSize) {
        self.session = session
        self.converter = converter
        self.server = server
        region = CGRect(origin: .zero, size: size)
        super.init()
        let worker = Thread { [unowned self] in self.work() }
        worker.name = "syphon-spike.convert"
        worker.qualityOfService = .userInteractive
        worker.start()
    }

    // Call after the delegate is detached (or the synthetic feeder cancelled).
    func drain() {
        delivery.sync {}
        mailboxLock.lock()
        closed = true
        mailboxLock.unlock()
        wake.signal()
        workerDone.wait()
        gpu.wait()
    }

    func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let callback = CMClockGetTime(hostClock)
        let hostPTS = hostTime(sampleBuffer.presentationTimeStamp)
        _ = log.capture(Frame(callback: callback.seconds, hostPTS: hostPTS.seconds,
                              ageMS: hostPTS.isNumeric ? (callback - hostPTS).seconds * 1000 : .nan,
                              pixelFormat: sampleBuffer.formatDescription?.mediaSubType.rawValue ?? 0,
                              capture: .dropped))
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let callback = CMClockGetTime(hostClock)
        submit(sampleBuffer.imageBuffer, description: sampleBuffer.formatDescription,
               hostPTS: hostTime(sampleBuffer.presentationTimeStamp), callback: callback)
    }

    // Delivery queue only. Allocation-free: logs into the preallocated ring and swaps the mailbox slot.
    func submit(_ image: CVPixelBuffer?, description: CMFormatDescription?, hostPTS: CMTime, callback: CMTime) {
        let index = log.capture(Frame(
            callback: callback.seconds, hostPTS: hostPTS.seconds,
            ageMS: hostPTS.isNumeric ? (callback - hostPTS).seconds * 1000 : .nan,
            pixelFormat: image.map(CVPixelBufferGetPixelFormatType) ?? description?.mediaSubType.rawValue ?? 0,
            capture: image == nil ? .noPixelBuffer : .pending
        ))
        guard let image else { return }
        mailboxLock.lock()
        let replaced = mailbox?.index
        mailbox = (index, image, description)
        mailboxLock.unlock()
        if let replaced { log.supersede(replaced) }
        wake.signal()
    }

    private func hostTime(_ pts: CMTime) -> CMTime {
        guard pts.isNumeric, let clock = session?.synchronizationClock else { return .invalid }
        return CMSyncConvertTime(pts, from: clock, to: hostClock)
    }

    private func work() {
        while true {
            wake.wait()
            mailboxLock.lock()
            let job = mailbox
            mailbox = nil
            let done = closed
            mailboxLock.unlock()
            if let job { convert(job.index, job.image, job.description) }
            if done { break }
        }
        workerDone.signal()
    }

    private func convert(_ index: Int, _ image: CVPixelBuffer, _ description: CMFormatDescription?) {
        let clients = server.hasClients
        guard inFlight.wait(timeout: .now()) == .success else {
            log.complete(index, .gpuBackpressure, clients: clients)
            return
        }
        slotLock.lock()
        let slotIndex = freeSlots.removeLast()
        slotLock.unlock()
        let slot = slots[slotIndex]
        do {
            guard let commands = converter.commandQueue.makeCommandBuffer() else { throw Outcome.noCommandBuffer }
            let siting = try converter.encode(image, description: description, wrappers: &slot.wrappers, on: commands)
            if chromaNote == nil { chromaNote = Pipeline.note(siting, CVPixelBufferGetPixelFormatType(image)) }
            server.publishFrameTexture(converter.target, on: commands, imageRegion: region, flipped: false)
            slot.image = image
            gpu.enter()
            commands.addCompletedHandler { [self] completed in
                let start = completed.gpuStartTime
                let end = completed.gpuEndTime
                let success = completed.status == .completed
                let duration = success && start > 0 && end >= start ? (end - start) * 1_000 : .nan
                log.complete(index, success ? .published : .gpuError, gpuMS: duration, clients: clients)
                release(slotIndex)
                gpu.leave()
            }
            commands.commit()
        } catch {
            log.complete(index, error as? Outcome ?? .gpuError, clients: clients)
            release(slotIndex)
        }
    }

    private func release(_ slotIndex: Int) {
        slots[slotIndex].clear()
        slotLock.lock()
        freeSlots.append(slotIndex)
        slotLock.unlock()
        inFlight.signal()
    }

    private static func note(_ siting: (siting: ChromaSiting, defaulted: Bool)?, _ subtype: OSType) -> String {
        guard let siting else {
            return subtype == kCVPixelFormatType_32BGRA
                ? "n/a (BGRA input)"
                : "not applied ('\(fourCC(subtype))' packed 4:2:2 is reconstructed by Metal's 4:2:2 sampler)"
        }
        return siting.defaulted
            ? "\(siting.siting.rawValue) (default: no recognised kCVImageBufferChromaLocationTopFieldKey attachment "
                + "or format-description extension; left is the BT.709/H.273 default for 4:2:0 video)"
            : "\(siting.siting.rawValue) (from kCVImageBufferChromaLocationTopFieldKey)"
    }
}

private func configure(_ session: AVCaptureSession, device: AVCaptureDevice, output: AVCaptureVideoDataOutput,
                       format: AVCaptureDevice.Format, duration: CMTime) throws {
    guard !device.isInUseByAnotherApplication else { throw ProbeError("Elgato 4K S is already in use") }
    let input = try AVCaptureDeviceInput(device: device)
    session.beginConfiguration()
    var locked = false
    defer {
        session.commitConfiguration()
        if locked { device.unlockForConfiguration() }
    }
    guard session.canAddInput(input) else { throw ProbeError("Cannot attach Elgato video input") }
    session.addInput(input)
    output.alwaysDiscardsLateVideoFrames = true
    output.videoSettings = [:]
    guard session.canAddOutput(output) else { throw ProbeError("Cannot attach native video output") }
    session.addOutput(output)

    try device.lockForConfiguration()
    locked = true
    device.activeFormat = format
    device.activeVideoMinFrameDuration = duration
    device.activeVideoMaxFrameDuration = duration
}

private enum Ending {
    case requested
    case failed(String)
    case mismatch(String)
}

private func run() throws {
    let options = try Options(Array(CommandLine.arguments.dropFirst()))
    let framework = Bundle(for: SyphonMetalServer.self).bundleURL.resolvingSymlinksInPath().path
    print("Syphon framework: \(framework)")
    if options.selftest { return try selftest(options) }
    let devices = AVCaptureDevice.DiscoverySession(deviceTypes: [.external], mediaType: .video, position: .unspecified)
    guard let device = devices.devices.first(where: { $0.localizedName.contains("Elgato 4K S") }) else {
        print("Elgato 4K S not found")
        return
    }
    let chosen = try selectFormat(device, size: options.capture)
    let duration = chosen.range.minFrameDuration
    if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
        let permission = DispatchSemaphore(value: 0)
        AVCaptureDevice.requestAccess(for: .video) { _ in permission.signal() }
        permission.wait()
    }
    guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
        throw ProbeError("Elgato video access denied")
    }

    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    guard let metal = MTLCreateSystemDefaultDevice() else { throw ProbeError("Metal device unavailable") }
    let converter = try Converter(device: metal, size: options.publish)
    let session = AVCaptureSession()
    let output = AVCaptureVideoDataOutput()
    try configure(session, device: device, output: output, format: chosen.format, duration: duration)
    // The vendored header documents nil on failure, but imports the initializer as nonfailable.
    let created: SyphonMetalServer? = SyphonMetalServer(name: "PS5 Capture", device: metal, options: nil)
    guard let server = created else {
        throw ProbeError("Cannot start PS5 Capture Syphon server")
    }
    defer { server.stop() }
    let pipeline = Pipeline(session: session, converter: converter, server: server, size: options.publish)
    output.setSampleBufferDelegate(pipeline, queue: pipeline.delivery)

    func mismatch() -> String? {
        let min = device.activeVideoMinFrameDuration
        let max = device.activeVideoMaxFrameDuration
        guard device.activeFormat != chosen.format || min != duration || max != duration else { return nil }
        return "requested \(describe(chosen.format)), durations \(duration.value)/\(duration.timescale) s; "
            + "actual \(activeFormat(device))"
    }

    let runLoop = CFRunLoopGetMain()
    var ending: Ending?
    let finish = { (reason: Ending) in
        if ending == nil { ending = reason }
        CFRunLoopStop(runLoop)
    }
    signal(SIGINT, SIG_IGN)
    let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    interrupt.setEventHandler { finish(.requested) }
    interrupt.resume()
    defer { interrupt.cancel() }
    // Registered before startup so device loss or a session error also reaches drain, report and server.stop().
    let center = NotificationCenter.default
    let observers = [
        center.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: device, queue: .main) { _ in
            finish(.failed("Elgato 4K S was disconnected"))
        },
        center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: .main) { note in
            let error = note.userInfo?[AVCaptureSessionErrorKey] as? NSError
            finish(.failed("Capture session runtime error: \(error.map { "\($0.localizedDescription) (\($0.domain) \($0.code))" } ?? "unknown")"))
        },
    ]
    defer { observers.forEach(center.removeObserver) }

    session.startRunning()
    guard session.isRunning else { throw ProbeError("Elgato capture session failed to start") }
    if let actual = mismatch() {
        session.stopRunning()
        output.setSampleBufferDelegate(nil, queue: nil)
        pipeline.drain()
        throw ProbeError("Active mode differs from the selection right after startRunning, no benchmark: \(actual)")
    }
    print("Active format at start: \(activeFormat(device))")
    DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
        guard ending == nil else { return }
        if let actual = mismatch() {
            finish(.mismatch("1 s after start: \(actual)"))
        } else {
            print("Active mode still matches the selection 1 s after start")
        }
    }

    let timer = options.seconds.map { duration in
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + duration)
        timer.setEventHandler { finish(.requested) }
        timer.resume()
        return timer
    }
    defer { timer?.cancel() }
    while ending == nil { CFRunLoopRun() }

    // Read the final negotiated format before stopping, which can change the device format.
    if case .requested? = ending, let actual = mismatch() { ending = .mismatch("at exit: \(actual)") }
    let finalFormat = activeFormat(device)
    session.stopRunning()
    output.setSampleBufferDelegate(nil, queue: nil)
    pipeline.drain()
    print("Active format at exit: \(finalFormat)")
    print("Syphon clients connected: \(server.hasClients)")
    if case .mismatch(let actual)? = ending {
        throw ProbeError("Active mode differs from the selection, no benchmark: \(actual)")
    }
    print("Chroma siting: \(pipeline.chromaNote ?? "n/a (no frame converted)")")
    try pipeline.log.report(csv: true)
    if case .failed(let reason)? = ending { throw ProbeError(reason) }
}

// MARK: - Hidden --selftest: synthetic 420v colour bars through the same submit → convert → publish path.

private struct Bar {
    let name: String
    let rgb: SIMD3<Double>
    // BT.709 limited-range 8-bit Y'CbCr for this R'G'B'.
    var ycbcr: (y: UInt8, cb: UInt8, cr: UInt8) {
        let luma = 0.2126 * rgb.x + 0.7152 * rgb.y + 0.0722 * rgb.z
        return (UInt8((16 + 219 * luma).rounded()),
                UInt8((128 + 224 * (rgb.z - luma) / 1.8556).rounded()),
                UInt8((128 + 224 * (rgb.x - luma) / 1.5748).rounded()))
    }
    var expectedBGRA: [Int] { [rgb.z, rgb.y, rgb.x, 1].map { Int(($0 * 255).rounded()) } }
}

// EBU 75% bars.
private let bars = [
    ("white", SIMD3(0.75, 0.75, 0.75)), ("yellow", SIMD3(0.75, 0.75, 0)), ("cyan", SIMD3(0, 0.75, 0.75)),
    ("green", SIMD3(0, 0.75, 0)), ("magenta", SIMD3(0.75, 0, 0.75)), ("red", SIMD3(0.75, 0, 0)),
    ("blue", SIMD3(0, 0, 0.75)), ("black", SIMD3(0, 0, 0)),
].map { Bar(name: $0.0, rgb: $0.1) }

private func makeColourBars(width: Int, height: Int) throws -> CVPixelBuffer {
    let attributes: [CFString: Any] = [
        kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        kCVPixelBufferMetalCompatibilityKey: true,
    ]
    var created: CVPixelBuffer?
    guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                              attributes as CFDictionary, &created) == kCVReturnSuccess,
          let buffer = created else { throw ProbeError("Cannot create IOSurface-backed 420v buffer") }
    // Matrix is attached; chroma siting deliberately is not, so the default path is exercised.
    CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    guard let lumaBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
          let chromaBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { throw ProbeError("No plane addresses") }
    let luma = lumaBase.assumingMemoryBound(to: UInt8.self)
    let chroma = chromaBase.assumingMemoryBound(to: UInt8.self)
    let lumaStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
    let chromaStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
    let codes = bars.map(\.ycbcr)
    for row in 0..<height {
        for x in 0..<width { luma[row * lumaStride + x] = codes[x * bars.count / width].y }
    }
    for row in 0..<CVPixelBufferGetHeightOfPlane(buffer, 1) {
        for cx in 0..<CVPixelBufferGetWidthOfPlane(buffer, 1) {
            let code = codes[2 * cx * bars.count / width]
            chroma[row * chromaStride + 2 * cx] = code.cb
            chroma[row * chromaStride + 2 * cx + 1] = code.cr
        }
    }
    return buffer
}

private func readRow(_ texture: MTLTexture, row: Int, queue: MTLCommandQueue) throws -> [UInt8] {
    let bytes = texture.width * 4
    guard let buffer = queue.device.makeBuffer(length: bytes, options: .storageModeShared),
          let commands = queue.makeCommandBuffer(), let blit = commands.makeBlitCommandEncoder() else {
        throw ProbeError("Cannot encode readback blit")
    }
    blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: row, z: 0),
              sourceSize: MTLSize(width: texture.width, height: 1, depth: 1),
              to: buffer, destinationOffset: 0, destinationBytesPerRow: bytes, destinationBytesPerImage: bytes)
    blit.endEncoding()
    commands.commit()
    commands.waitUntilCompleted()
    return Array(UnsafeBufferPointer(start: buffer.contents().assumingMemoryBound(to: UInt8.self), count: bytes))
}

private func selftest(_ options: Options) throws {
    let seconds = options.seconds ?? 2
    guard let metal = MTLCreateSystemDefaultDevice() else { throw ProbeError("Metal device unavailable") }
    let (width, height) = (2560, 1440)
    print("Self-test on \(metal.name): synthetic \(width)x\(height) '420v' IOSurface buffer, EBU 75% bars, "
        + "BT.709 limited range, 60 Hz for \(seconds) s, published as \(Int(options.publish.width))x\(Int(options.publish.height))")
    let converter = try Converter(device: metal, size: options.publish)
    let created: SyphonMetalServer? = SyphonMetalServer(name: "PS5 Capture selftest", device: metal, options: nil)
    guard let server = created else { throw ProbeError("Cannot start PS5 Capture selftest Syphon server") }
    defer { server.stop() }
    let pipeline = Pipeline(session: nil, converter: converter, server: server, size: options.publish)
    let image = try makeColourBars(width: width, height: height)

    let hostClock = CMClockGetHostTimeClock()
    let feeder = DispatchSource.makeTimerSource(queue: pipeline.delivery)
    feeder.schedule(deadline: .now(), repeating: .nanoseconds(16_666_667), leeway: .nanoseconds(0))
    feeder.setEventHandler {
        let now = CMClockGetTime(hostClock)
        pipeline.submit(image, description: nil, hostPTS: now, callback: now)
    }
    let runLoop = CFRunLoopGetMain()
    let stop = DispatchSource.makeTimerSource(queue: .main)
    stop.schedule(deadline: .now() + seconds)
    stop.setEventHandler { CFRunLoopStop(runLoop) }
    feeder.resume()
    stop.resume()
    CFRunLoopRun()
    feeder.cancel()
    pipeline.drain()
    print("Chroma siting: \(pipeline.chromaNote ?? "n/a (no frame converted)")")
    try pipeline.log.report(csv: false)

    let row = Int(options.publish.height) / 2
    let output = try readRow(converter.target, row: row, queue: converter.commandQueue)
    guard let published = server.newFrameImage() else { throw ProbeError("Syphon server has no published frame") }
    print("Syphon frame image: \(published.width)x\(published.height), pixel format raw \(published.pixelFormat.rawValue) "
        + "(bgra8Unorm = \(MTLPixelFormat.bgra8Unorm.rawValue))")
    let syphon = try readRow(published, row: published.height / 2, queue: converter.commandQueue)
    let tolerance = 2
    var worst = 0
    print("Bar (Y,Cb,Cr)          expected BGRA       output texture      Syphon frame        max|Δ|")
    for (index, bar) in bars.enumerated() {
        func pixel(_ data: [UInt8], _ width: Int) -> [Int] {
            let x = Int((Double(index) + 0.5) * Double(width) / Double(bars.count))
            return (0..<4).map { Int(data[4 * x + $0]) }
        }
        let expected = bar.expectedBGRA
        let fromTarget = pixel(output, converter.target.width)
        let fromSyphon = pixel(syphon, published.width)
        let delta = zip(expected + expected, fromTarget + fromSyphon).map { abs($0 - $1) }.max() ?? 0
        worst = max(worst, delta)
        let code = bar.ycbcr
        func show(_ value: [Int]) -> String { value.map(String.init).joined(separator: ",").padding(toLength: 20, withPad: " ", startingAt: 0) }
        print("\(bar.name.padding(toLength: 8, withPad: " ", startingAt: 0))(\(code.y),\(code.cb),\(code.cr))".padding(toLength: 24, withPad: " ", startingAt: 0)
            + show(expected) + show(fromTarget) + show(fromSyphon) + "\(delta)")
    }
    guard worst <= tolerance else { throw ProbeError("Self-test FAILED: max |Δ| \(worst) > \(tolerance)") }
    print("Self-test passed: max |Δ| \(worst) ≤ \(tolerance) on all bars")
}

do {
    try run()
} catch {
    FileHandle.standardError.write(Data("syphon_spike: \(error.localizedDescription)\n".utf8))
    exit(EXIT_FAILURE)
}
