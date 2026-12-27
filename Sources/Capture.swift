import AVFoundation
import CoreAudio

struct AudioError: Error, CustomStringConvertible {
    let description: String
    init(_ what: String, _ status: OSStatus) { description = "\(what) failed (\(status))" }
}
func check(_ s: OSStatus, _ what: String) throws { if s != noErr { throw AudioError(what, s) } }

func address(_ sel: AudioObjectPropertySelector,
             _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}
func property<T>(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ initial: T) -> T? {
    var a = address(sel), v = initial, size = UInt32(MemoryLayout<T>.size)
    let s = withUnsafeMutablePointer(to: &v) { AudioObjectGetPropertyData(obj, &a, 0, nil, &size, $0) }
    return s == noErr ? v : nil
}
let systemObject = AudioObjectID(kAudioObjectSystemObject)

func nowSamples() -> Int64 { samples(hostTime: mach_absolute_time()) }
func samples(hostTime: UInt64) -> Int64 {
    Int64(Double(AudioConvertHostTimeToNanos(hostTime)) / 1e9 * kRate)
}

/// Runs an IO proc on one device and writes 48 kHz stereo into a ring.
final class DeviceReader {
    private let device: AudioObjectID
    private var proc: AudioDeviceIOProcID?
    private let queue = DispatchQueue(label: "clipvc.io", qos: .userInteractive)

    init(device: AudioObjectID, rate: Double, ring: Ring, mono: Bool = false,
         tee: ((UnsafePointer<Float>, Int) -> Void)? = nil) throws {
        self.device = device
        let inFmt = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
        let outFmt = AVAudioFormat(standardFormatWithSampleRate: kRate, channels: 2)!
        let converter = rate == kRate ? nil : AVAudioConverter(from: inFmt, to: outFmt)

        try check(AudioDeviceCreateIOProcIDWithBlock(&proc, device, queue) { inNow, input, inTime, _, _ in
            // Collect up to two channels, whatever the interleaving.
            var chans: [(UnsafePointer<Float>, Int)] = []
            var frames = 0
            for b in UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input)) {
                guard let d = b.mData, b.mNumberChannels > 0 else { continue }
                let n = Int(b.mNumberChannels), base = d.assumingMemoryBound(to: Float.self)
                let f = Int(b.mDataByteSize) / 4 / n
                if chans.isEmpty { frames = f } else if f != frames { continue }
                for c in 0..<n where chans.count < 2 { chans.append((UnsafePointer(base + c), n)) }
            }
            guard frames > 0, let l = chans.first,
                  let src = AVAudioPCMBuffer(pcmFormat: inFmt, frameCapacity: AVAudioFrameCount(frames)) else { return }
            let r = chans.count > 1 ? chans[1] : l
            src.frameLength = AVAudioFrameCount(frames)
            let sl = src.floatChannelData![0], sr = src.floatChannelData![1]
            for i in 0..<frames { sl[i] = l.0[i * l.1]; sr[i] = r.0[i * r.1] }
            // Keep a voice in the middle, even from a one-sided mic.
            if mono { for i in 0..<frames { let m = (sl[i] + sr[i]) / 2; sl[i] = m; sr[i] = m } }

            let ts = inTime.pointee.mFlags.contains(.hostTimeValid) ? inTime.pointee.mHostTime : inNow.pointee.mHostTime
            let at = samples(hostTime: ts)
            guard let converter else { ring.write(sl, sr, count: frames, at: at); tee?(sl, frames); return }
            let room = AVAudioFrameCount(Double(frames) * kRate / rate) + 64
            guard let dst = AVAudioPCMBuffer(pcmFormat: outFmt, frameCapacity: room) else { return }
            var given = false
            converter.convert(to: dst, error: nil) { _, status in
                if given { status.pointee = .noDataNow; return nil }
                given = true; status.pointee = .haveData; return src
            }
            ring.write(dst.floatChannelData![0], dst.floatChannelData![1], count: Int(dst.frameLength), at: at)
            tee?(dst.floatChannelData![0], Int(dst.frameLength))
        }, "Creating the audio reader")
        do { try check(AudioDeviceStart(device, proc), "Starting audio capture") }
        catch { stop(); throw error }
    }
    func stop() {
        guard let p = proc else { return }
        AudioDeviceStop(device, p); AudioDeviceDestroyIOProcID(device, p); proc = nil
    }
    deinit { stop() }
}

func ownProcessObject() -> AudioObjectID? {
    var a = address(kAudioHardwarePropertyTranslatePIDToProcessObject), pid = getpid()
    var obj = AudioObjectID(kAudioObjectUnknown), size = UInt32(MemoryLayout<AudioObjectID>.size)
    let s = AudioObjectGetPropertyData(systemObject, &a, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &obj)
    return s == noErr && obj != kAudioObjectUnknown ? obj : nil
}

/// Everything every app plays, through a Core Audio process tap.
final class SystemAudio {
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var aggregate = AudioObjectID(kAudioObjectUnknown)
    private var reader: DeviceReader?

    init(ring: Ring) throws {
        // Leave ourselves out, so previewing a clip doesn't land in the next one.
        let me = ownProcessObject()
        if me == nil { NSLog("system audio: own playback can't be excluded") }
        let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: me.map { [$0] } ?? [])
        desc.name = "clipvc"
        desc.isPrivate = true
        desc.muteBehavior = .unmuted
        do {
            try check(AudioHardwareCreateProcessTap(desc, &tap), "Creating the system audio tap")
            guard let fmt = property(tap, kAudioTapPropertyFormat, AudioStreamBasicDescription()),
                  fmt.mSampleRate > 0 else { throw AudioError("Reading the tap format", -1) }
            let spec: [String: Any] = [
                kAudioAggregateDeviceNameKey: "clipvc",
                kAudioAggregateDeviceUIDKey: UUID().uuidString,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceTapAutoStartKey: false,
                kAudioAggregateDeviceTapListKey: [[
                    kAudioSubTapUIDKey: desc.uuid.uuidString,
                    kAudioSubTapDriftCompensationKey: true,
                ]],
            ]
            try check(AudioHardwareCreateAggregateDevice(spec as CFDictionary, &aggregate), "Creating the capture device")
            let rate = property(aggregate, kAudioDevicePropertyNominalSampleRate, 0.0) ?? 0
            NSLog("system audio: tap %.0f Hz, device %.0f Hz", fmt.mSampleRate, rate)
            reader = try DeviceReader(device: aggregate, rate: rate > 0 ? rate : fmt.mSampleRate, ring: ring)
        } catch { stop(); throw error }
    }
    func stop() {
        reader?.stop(); reader = nil
        if aggregate != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggregate); aggregate = AudioObjectID(kAudioObjectUnknown) }
        if tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap); tap = AudioObjectID(kAudioObjectUnknown) }
    }
    deinit { stop() }
}

struct Microphone {
    let id: AudioObjectID, uid: String, name: String, transport: UInt32
    var bluetooth: Bool { transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE }
}
func text(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> String? {
    property(obj, sel, nil as Unmanaged<CFString>?)??.takeRetainedValue() as String?
}
func microphones() -> [Microphone] {
    var a = address(kAudioHardwarePropertyDevices), size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(systemObject, &a, 0, nil, &size) == noErr else { return [] }
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / 4)
    guard AudioObjectGetPropertyData(systemObject, &a, 0, nil, &size, &ids) == noErr else { return [] }
    return ids.prefix(Int(size) / 4).compactMap { d in
        var s = address(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput), n: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(d, &s, 0, nil, &n) == noErr, n > 0,
              let uid = text(d, kAudioDevicePropertyDeviceUID) else { return nil }
        let t = property(d, kAudioDevicePropertyTransportType, UInt32(0)) ?? 0
        guard t != kAudioDeviceTransportTypeAggregate else { return nil }
        return Microphone(id: d, uid: uid, name: text(d, kAudioObjectPropertyName) ?? uid, transport: t)
    }
}
/// The chosen mic if connected, else the Mac's default. Bluetooth is only used
/// when chosen: holding a headset mic open drops the headphones to call quality.
func pickMicrophone(preferred uid: String?) -> Microphone? {
    let all = microphones()
    if let uid, let m = all.first(where: { $0.uid == uid }) { return m }
    let ok = all.filter { !$0.bluetooth && $0.transport != kAudioDeviceTransportTypeVirtual }
    let def = property(systemObject, kAudioHardwarePropertyDefaultInputDevice, AudioObjectID(0))
    return ok.first { $0.id == def } ?? ok.first { $0.transport == kAudioDeviceTransportTypeUSB }
        ?? ok.first { $0.transport == kAudioDeviceTransportTypeBuiltIn } ?? ok.first
}
