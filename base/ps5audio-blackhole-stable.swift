// ps5audio: Elgato 4K S audio -> BlackHole 2ch, so OBS's "PS5 Audio" source reads BlackHole instead of the card.
// Why: OBS's CoreAudio input drops chunks (0.3-1.9 s gaps) of the Elgato's audio; AVCaptureSession reads it clean.
// Path: AVCaptureSession (Elgato) -> ring buffer -> output-only AVAudioEngine (BlackHole).
// (Previous version used one AVAudioEngine for both devices: it ran but output silence. Kept as main.swift.bak-avengine.)
// Exits on device loss; run it under a restart loop.
import AVFoundation
import CoreAudio

let rate = 48000.0
let targetFrames = Int(rate * 0.09)
let fadeFrames = Int(rate * 0.005)

final class Ring {
  private let capacity = 48_000
  private var buffer = [Float](repeating: 0, count: 96_000)
  private var head = 0, tail = 0, available = 0
  private var phase = 0.0, speed = 1.0
  private var primed = false
  private var gain: Float = 0
  private var lastLeft: Float = 0, lastRight: Float = 0
  private var underruns = 0, overruns = 0
  private let lock = NSLock()

  func write(_ source: UnsafePointer<Float>, _ count: Int) {
    lock.lock(); defer { lock.unlock() }
    for frame in 0..<(count / 2) {
      if available == capacity {
        head = (head + 1) % capacity
        available -= 1
        overruns += 1
      }
      buffer[tail * 2] = source[frame * 2]
      buffer[tail * 2 + 1] = source[frame * 2 + 1]
      tail = (tail + 1) % capacity
      available += 1
    }
  }

  func read(_ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>, _ frames: Int) {
    lock.lock(); defer { lock.unlock() }
    if !primed && available >= targetFrames {
      primed = true
      phase = 0
      speed = 1
    }
    // Reconcile the independent capture and playback clocks without hard skips.
    let desired = 1 + max(-0.005, min(0.005, Double(available - targetFrames) / rate * 0.25))
    speed += (desired - speed) * 0.03
    let fadeStep = 1 / Float(fadeFrames)
    for frame in 0..<frames {
      if primed && available < 3 {
        primed = false
        underruns += 1
      }
      if primed {
        let i = head * 2, j = ((head + 1) % capacity) * 2
        let mix = Float(phase)
        lastLeft = buffer[i] + (buffer[j] - buffer[i]) * mix
        lastRight = buffer[i + 1] + (buffer[j + 1] - buffer[i + 1]) * mix
        gain = min(1, gain + fadeStep)
        phase += speed
        let consumed = Int(phase)
        head = (head + consumed) % capacity
        available -= consumed
        phase -= Double(consumed)
      } else {
        gain = max(0, gain - fadeStep)
      }
      left[frame] = lastLeft * gain
      right[frame] = lastRight * gain
    }
  }

  func status() -> (frames: Int, underruns: Int, overruns: Int) {
    lock.lock(); defer { lock.unlock() }
    return (available, underruns, overruns)
  }
}
let ring = Ring()

func outputDevice(_ match: String) -> AudioDeviceID? {
  var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
  var s: UInt32 = 0; AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &s)
  var ids = [AudioDeviceID](repeating: 0, count: Int(s) / 4); AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &s, &ids)
  for id in ids {
    var na = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var name: Unmanaged<CFString>?; var z = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    AudioObjectGetPropertyData(id, &na, 0, nil, &z, &name)
    var sa = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
    var ss: UInt32 = 0; AudioObjectGetPropertyDataSize(id, &sa, 0, nil, &ss)
    if let n = name?.takeRetainedValue() as String?, n.contains(match), ss > 0 { return id }
  }
  return nil
}

final class Sink: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
  func captureOutput(_ o: AVCaptureOutput, didOutput sb: CMSampleBuffer, from c: AVCaptureConnection) {
    guard let bb = CMSampleBufferGetDataBuffer(sb) else { return }
    var len = 0; var ptr: UnsafeMutablePointer<CChar>?
    guard CMBlockBufferGetDataPointer(bb, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &len, dataPointerOut: &ptr) == noErr, let p = ptr else { return }
    p.withMemoryRebound(to: Float.self, capacity: len / 4) { ring.write($0, len / 4) }
  }
}

func die(_ msg: String) -> Never { print(msg); fflush(stdout); exit(1) }

// Input: Elgato via AVCaptureSession, forced to 48 kHz float32 interleaved stereo.
let found = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified)
  .devices.first { $0.localizedName.contains("Elgato 4K S") }
guard let elgato = found else { die("Elgato 4K S not found") }
let session = AVCaptureSession()
guard let input = try? AVCaptureDeviceInput(device: elgato), session.canAddInput(input) else { die("cannot open Elgato") }
session.addInput(input)
let dataOut = AVCaptureAudioDataOutput()
dataOut.audioSettings = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 2,
                         AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false]
let sink = Sink()
dataOut.setSampleBufferDelegate(sink, queue: DispatchQueue(label: "elgato"))
guard session.canAddOutput(dataOut) else { die("cannot add audio output") }
session.addOutput(dataOut)

// Output: engine that only plays (never touches inputNode) into BlackHole.
guard let bh = outputDevice("BlackHole 2ch") else { die("BlackHole 2ch not found") }
let engine = AVAudioEngine()
let fmt = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
let src = AVAudioSourceNode(format: fmt) { _, _, frames, abl in
  let b = UnsafeMutableAudioBufferListPointer(abl)
  ring.read(b[0].mData!.assumingMemoryBound(to: Float.self), b[1].mData!.assumingMemoryBound(to: Float.self), Int(frames))
  return noErr
}
engine.attach(src)
engine.connect(src, to: engine.mainMixerNode, format: fmt)
do {
  try engine.outputNode.auAudioUnit.setDeviceID(bh)
  try engine.start()
  guard engine.outputNode.auAudioUnit.deviceID == bh else { die("output route changed") }
} catch { die("engine start failed: \(error)") }
session.startRunning()
print("running: Elgato 4K S -> BlackHole 2ch"); fflush(stdout)

// Exit if either side dies (card unplugged, sleep); the restart loop brings it back.
Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
  if !session.isRunning || !engine.isRunning || !elgato.isConnected { die("lost device, exiting") }
}
Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in
  let state = ring.status()
  print("buffer: \(state.frames) frames, underruns: \(state.underruns), overruns: \(state.overruns)")
  fflush(stdout)
}
RunLoop.main.run()
