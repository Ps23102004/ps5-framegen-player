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

    init(_ arguments: [String]) throws {
        var args = arguments.makeIterator()
        while let flag = args.next() {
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

private func formatPreference(_ subtype: OSType) -> Int {
    switch subtype {
    case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange: return 0
    case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange: return 1
    case kCVPixelFormatType_422YpCbCr8, kCVPixelFormatType_422YpCbCr8_yuvs: return 2
    case kCVPixelFormatType_422YpCbCr8FullRange,
         kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_422YpCbCr8BiPlanarFullRange,
         kCVPixelFormatType_420YpCbCr8Planar, kCVPixelFormatType_420YpCbCr8PlanarFullRange: return 3
    default: return 4
    }
}

private func selectFormat(_ device: AVCaptureDevice, size: CGSize) throws
    -> (format: AVCaptureDevice.Format, range: AVFrameRateRange) {
    let candidates = device.formats.compactMap { format -> (AVCaptureDevice.Format, AVFrameRateRange, Int)? in
        print("Candidate \(describe(format))")
        let description = format.formatDescription
        let dimensions = CMVideoFormatDescriptionGetDimensions(description)
        guard dimensions.width == Int(size.width), dimensions.height == Int(size.height),
              let range = format.videoSupportedFrameRateRanges.max(by: { $0.maxFrameRate < $1.maxFrameRate }),
              range.maxFrameRate >= 59.9 else { return nil }
        return (format, range, formatPreference(description.mediaSubType.rawValue))
    }
    // Prefer native 8-bit 4:2:0/4:2:2, then maximize fps and break rate ties by FourCC preference.
    guard let chosen = candidates.min(by: { lhs, rhs in
        if (lhs.2 < 4) != (rhs.2 < 4) { return lhs.2 < 4 }
        if lhs.1.maxFrameRate != rhs.1.maxFrameRate { return lhs.1.maxFrameRate > rhs.1.maxFrameRate }
        return lhs.2 < rhs.2
    }) else {
        throw ProbeError("No \(Int(size.width))x\(Int(size.height)) Elgato format at ≥59.9 fps")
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
    // Metal's packed 4:2:2 formats sample as (Cr, Y, Cb, 1).
    float3 yuv = color.layout == 2 ? a.gbr
        : float3(a.r, second.sample(linear, in.uv).r,
                 color.layout == 1 ? third.sample(linear, in.uv).r : second.sample(linear, in.uv).g);
    float y = (yuv.x - color.offsetAndScale.x) * color.offsetAndScale.z;
    float2 cbcr = (yuv.yz - color.offsetAndScale.y) * color.offsetAndScale.w;
    float kr = color.krKb.x, kb = color.krKb.y;
    float r = y + (2.0 - 2.0 * kr) * cbcr.y;
    float b = y + (2.0 - 2.0 * kb) * cbcr.x;
    float g = (y - kr * r - kb * b) / (1.0 - kr - kb);
    return float4(saturate(float3(r, g, b)), 1.0);
}
"""#

private struct ColorParameters {
    let offsetAndScale: SIMD4<Float>
    let krKb: SIMD2<Float>
    let layout: UInt32

    init(buffer: CVPixelBuffer, description: CMFormatDescription?, layout: UInt32, tenBit: Bool) {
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
        self.layout = layout
    }
}

private final class Converter {
    let commandQueue: MTLCommandQueue
    let target: MTLTexture
    private let pipeline: MTLRenderPipelineState
    private let textureCache: CVMetalTextureCache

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
    }

    func encode(_ pixelBuffer: CVPixelBuffer, description: CMFormatDescription?, on commands: MTLCommandBuffer)
        throws -> [CVMetalTexture] {
        guard CVPixelBufferGetIOSurface(pixelBuffer) != nil else { throw ProbeError("no_iosurface") }
        let layout: UInt32
        let formats: [MTLPixelFormat]
        let subtype = CVPixelBufferGetPixelFormatType(pixelBuffer)
        switch subtype {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
             kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_422YpCbCr8BiPlanarFullRange:
            layout = 0
            formats = [.r8Unorm, .rg8Unorm]
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
             kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_422YpCbCr10BiPlanarFullRange:
            layout = 0
            formats = [.r16Unorm, .rg16Unorm]
        case kCVPixelFormatType_420YpCbCr8Planar, kCVPixelFormatType_420YpCbCr8PlanarFullRange:
            layout = 1
            formats = [.r8Unorm, .r8Unorm, .r8Unorm]
        case kCVPixelFormatType_422YpCbCr8, kCVPixelFormatType_422YpCbCr8_yuvs, kCVPixelFormatType_422YpCbCr8FullRange:
            layout = 2
            formats = [subtype == kCVPixelFormatType_422YpCbCr8 ? .bgrg422 : .gbgr422]
        case kCVPixelFormatType_32BGRA:
            layout = 3
            formats = [.bgra8Unorm]
        default:
            throw ProbeError("unsupported_pixel_format")
        }
        let planeCount = CVPixelBufferGetPlaneCount(pixelBuffer)
        guard planeCount == (layout < 2 ? formats.count : 0) else { throw ProbeError("unexpected_plane_count") }
        var wrappers: [CVMetalTexture] = []
        var textures: [MTLTexture] = []
        for (plane, format) in formats.enumerated() {
            let width = planeCount == 0 ? CVPixelBufferGetWidth(pixelBuffer) : CVPixelBufferGetWidthOfPlane(pixelBuffer, plane)
            let height = planeCount == 0 ? CVPixelBufferGetHeight(pixelBuffer) : CVPixelBufferGetHeightOfPlane(pixelBuffer, plane)
            var wrapper: CVMetalTexture?
            let result = CVMetalTextureCacheCreateTextureFromImage(
                nil, textureCache, pixelBuffer, nil, format, width, height, plane, &wrapper
            )
            guard result == kCVReturnSuccess, let wrapper, let texture = CVMetalTextureGetTexture(wrapper) else {
                throw ProbeError("texture_cache_\(result)")
            }
            wrappers.append(wrapper)
            textures.append(texture)
        }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else {
            throw ProbeError("no_render_encoder")
        }
        var color = ColorParameters(buffer: pixelBuffer, description: description, layout: layout,
                                    tenBit: formats[0] == .r16Unorm)
        encoder.setRenderPipelineState(pipeline)
        for index in 0..<3 {
            encoder.setFragmentTexture(textures[min(index, textures.count - 1)], index: index)
        }
        encoder.setFragmentBytes(&color, length: MemoryLayout<ColorParameters>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        return wrappers
    }
}

private struct Frame {
    let callback: Double
    let hostPTS: Double
    let ageMS: Double
    let pixelFormat: OSType?
    let clients: Bool
    var result: String
    var gpuMS = Double.nan
}

private final class FrameLog {
    private let lock = NSLock()
    private let capacity = 262_144
    private var ring: [Frame?]
    private var events = 0
    private var delivered = 0
    private var dropped = 0
    private var unpublished = 0
    private var firstDelivery = Double.nan
    private var lastDelivery = Double.nan

    init() { ring = Array(repeating: nil, count: capacity) }

    func append(_ frame: Frame, dropped isDrop: Bool) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let index = events
        ring[index % capacity] = frame
        events += 1
        if isDrop {
            dropped += 1
        } else {
            if delivered == 0 { firstDelivery = frame.callback }
            lastDelivery = frame.callback
            delivered += 1
        }
        return index
    }

    func complete(_ index: Int, result: String, gpuMS: Double = .nan) {
        lock.lock()
        defer { lock.unlock() }
        if result != "published" { unpublished += 1 }
        guard index >= events - capacity else { return }
        ring[index % capacity]?.result = result
        ring[index % capacity]?.gpuMS = gpuMS
    }

    // All producers are drained before this call.
    func report() throws {
        let start = max(0, events - capacity)
        let frames = (start..<events).compactMap { ring[$0 % capacity] }
        let span = lastDelivery - firstDelivery
        let fps = span > 0 ? Double(delivered - 1) / span : 0
        let age = frames.filter { $0.result != "dropped" }.map(\.ageMS).filter(\.isFinite).sorted()
        let gpu = frames.map(\.gpuMS).filter(\.isFinite).sorted()
        func percentile(_ values: [Double], _ p: Double) -> String {
            guard !values.isEmpty else { return "n/a" }
            return String(format: "%.3f", values[Int(ceil(p * Double(values.count))) - 1])
        }
        print("Delivered fps: \(String(format: "%.3f", fps)) (\(delivered) frames)")
        print("Drops (didDrop): \(dropped)")
        print("Delivered frames not published: \(unpublished)")
        print("Frame age ms (\(age.count) samples): p50 \(percentile(age, 0.50)), p99 \(percentile(age, 0.99)), max \(percentile(age, 1))")
        print("GPU convert+publish ms (\(gpu.count) samples): p50 \(percentile(gpu, 0.50)), p99 \(percentile(gpu, 0.99))")
        print("Ring: \(frames.count) rows retained, \(start) overwritten")

        let path = "syphon_spike-\(Int(Date().timeIntervalSince1970))-\(getpid()).csv"
        var csv = "sequence,callback_host_s,pts_host_s,frame_age_ms,gpu_ms,pixel_format,has_clients,result\n"
        func number(_ value: Double) -> String { value.isFinite ? String(value) : "" }
        for (offset, frame) in frames.enumerated() {
            let subtype = frame.pixelFormat.map(fourCC)?.replacingOccurrences(of: "\"", with: "\"\"") ?? ""
            csv += "\(start + offset),\(number(frame.callback)),\(number(frame.hostPTS)),\(number(frame.ageMS)),"
            csv += "\(number(frame.gpuMS)),\"\(subtype)\",\(frame.clients ? 1 : 0),\(frame.result)\n"
        }
        try csv.write(to: URL(fileURLWithPath: path), atomically: true, encoding: .utf8)
        print("CSV: \(path)")
    }
}

private final class Capture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let delivery = DispatchQueue(label: "syphon-spike.video", qos: .userInteractive)
    let log = FrameLog()
    private let session: AVCaptureSession
    private let converter: Converter
    private let server: SyphonMetalServer
    private let region: CGRect
    private let hostClock = CMClockGetHostTimeClock()
    private let gpu = DispatchGroup()
    private let inFlight = DispatchSemaphore(value: 3)

    init(session: AVCaptureSession, converter: Converter, server: SyphonMetalServer, size: CGSize) {
        self.session = session
        self.converter = converter
        self.server = server
        region = CGRect(origin: .zero, size: size)
    }

    func drain() {
        delivery.sync {}
        gpu.wait()
    }

    func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let callback = CMClockGetTime(hostClock)
        _ = log.append(frame(sampleBuffer, at: callback, result: "dropped"), dropped: true)
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let callback = CMClockGetTime(hostClock)
        let index = log.append(frame(sampleBuffer, at: callback, result: "pending"), dropped: false)
        guard let image = sampleBuffer.imageBuffer else {
            log.complete(index, result: "no_pixel_buffer")
            return
        }
        // Bound the retained camera buffers. If the GPU falls behind, AVFoundation drops late frames.
        inFlight.wait()
        do {
            guard let commands = converter.commandQueue.makeCommandBuffer() else { throw ProbeError("no_command_buffer") }
            let textures = try converter.encode(image, description: sampleBuffer.formatDescription, on: commands)
            server.publishFrameTexture(converter.target, on: commands, imageRegion: region, flipped: false)
            gpu.enter()
            commands.addCompletedHandler { [log, inFlight, gpu] completed in
                defer {
                    inFlight.signal()
                    gpu.leave()
                }
                // CVMetalTextureCache requires retaining the wrappers through GPU execution.
                withExtendedLifetime((image, textures)) {
                    let start = completed.gpuStartTime
                    let end = completed.gpuEndTime
                    let success = completed.status == .completed
                    let duration = success && start > 0 && end >= start ? (end - start) * 1_000 : .nan
                    log.complete(index, result: success ? "published" : "gpu_error", gpuMS: duration)
                }
            }
            commands.commit()
        } catch {
            log.complete(index, result: error.localizedDescription)
            inFlight.signal()
        }
    }

    private func frame(_ sample: CMSampleBuffer, at callback: CMTime, result: String) -> Frame {
        let pts = sample.presentationTimeStamp
        let hostPTS: CMTime
        if pts.isNumeric, let clock = session.synchronizationClock {
            hostPTS = CMSyncConvertTime(pts, from: clock, to: hostClock)
        } else {
            hostPTS = .invalid
        }
        let age = hostPTS.isNumeric ? (callback - hostPTS).seconds * 1000 : .nan
        let subtype = sample.imageBuffer.map(CVPixelBufferGetPixelFormatType)
            ?? sample.formatDescription?.mediaSubType.rawValue
        return Frame(callback: callback.seconds, hostPTS: hostPTS.seconds, ageMS: age,
                     pixelFormat: subtype, clients: server.hasClients, result: result)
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

private func run() throws {
    let options = try Options(Array(CommandLine.arguments.dropFirst()))
    let framework = Bundle(for: SyphonMetalServer.self).bundleURL.resolvingSymlinksInPath().path
    print("Syphon framework: \(framework)")
    let devices = AVCaptureDevice.DiscoverySession(deviceTypes: [.external], mediaType: .video, position: .unspecified)
    guard let device = devices.devices.first(where: { $0.localizedName.contains("Elgato 4K S") }) else {
        print("Elgato 4K S not found")
        return
    }
    let chosen = try selectFormat(device, size: options.capture)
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
    try configure(session, device: device, output: output, format: chosen.format, duration: chosen.range.minFrameDuration)
    // The vendored header documents nil on failure, but imports the initializer as nonfailable.
    let created: SyphonMetalServer? = SyphonMetalServer(name: "PS5 Capture", device: metal, options: nil)
    guard let server = created else {
        throw ProbeError("Cannot start PS5 Capture Syphon server")
    }
    defer { server.stop() }
    let capture = Capture(session: session, converter: converter, server: server, size: options.publish)
    output.setSampleBufferDelegate(capture, queue: capture.delivery)

    let runLoop = CFRunLoopGetMain()
    signal(SIGINT, SIG_IGN)
    let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    interrupt.setEventHandler { CFRunLoopStop(runLoop) }
    interrupt.resume()
    defer { interrupt.cancel() }

    session.startRunning()
    guard session.isRunning else { throw ProbeError("Elgato capture session failed to start") }
    print("Active format at start: \(activeFormat(device))")

    let timer = options.seconds.map { duration in
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + duration)
        timer.setEventHandler { CFRunLoopStop(runLoop) }
        timer.resume()
        return timer
    }
    defer { timer?.cancel() }
    CFRunLoopRun()

    // Read the final negotiated format before stopping, which can change the device format.
    let finalFormat = activeFormat(device)
    session.stopRunning()
    output.setSampleBufferDelegate(nil, queue: nil)
    capture.drain()
    print("Active format at exit: \(finalFormat)")
    print("Syphon clients connected: \(server.hasClients)")
    try capture.log.report()
}

do {
    try run()
} catch {
    FileHandle.standardError.write(Data("syphon_spike: \(error.localizedDescription)\n".utf8))
    exit(EXIT_FAILURE)
}
