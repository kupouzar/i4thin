// The virtual iPhone's sound: a Core Audio tap on its processes (macOS 14.4+),
// muted on the Mac while tapped, handed on as 16-bit stereo.
import CoreAudio
import Foundation

private func address(_ s: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: s, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
}
private func read<T>(_ o: AudioObjectID, _ s: AudioObjectPropertySelector, _ initial: T) -> T {
    var a = address(s), v = initial, n = UInt32(MemoryLayout<T>.size)
    _ = withUnsafeMutablePointer(to: &v) { AudioObjectGetPropertyData(o, &a, 0, nil, &n, $0) }
    return v
}
private func processObjects(_ match: (pid_t, String) -> Bool) -> [AudioObjectID] {
    var a = address(kAudioHardwarePropertyProcessObjectList), n: UInt32 = 0
    let system = AudioObjectID(kAudioObjectSystemObject)
    AudioObjectGetPropertyDataSize(system, &a, 0, nil, &n)
    var list = [AudioObjectID](repeating: 0, count: Int(n) / 4)
    AudioObjectGetPropertyData(system, &a, 0, nil, &n, &list)
    return list.filter { o in
        let pid = read(o, kAudioProcessPropertyPID, pid_t(0))
        var path = [CChar](repeating: 0, count: 4096)
        proc_pidpath(pid, &path, 4096)
        return match(pid, String(cString: path))
    }.sorted()
}

final class AudioTap: @unchecked Sendable {
    /// (sample rate, interleaved stereo Int16) for each stretch that is not silence.
    typealias Listener = @Sendable (UInt32, Data) -> Void
    private let lock = NSLock()
    private var listeners: [Int: Listener] = [:], nextID = 0
    private var tap = AudioObjectID(0), device = AudioObjectID(0), proc: AudioDeviceIOProcID?
    private var objects: [AudioObjectID] = [], watching = false
    private var lastOutput = AudioObjectID(0), lastClock = 0.0
    private var tail = 0          // touched only on `queue`
    private let queue = DispatchQueue(label: "i4.audio", qos: .userInteractive)
    private let match: @Sendable (pid_t, String) -> Bool
    init(match: @escaping @Sendable (pid_t, String) -> Bool = { _, path in
        path.hasSuffix("/vphone-vm") || path.hasSuffix("/com.apple.Virtualization.VirtualMachine")
    }) { self.match = match }

    func add(_ l: @escaping Listener) -> Int {
        lock.lock(); defer { lock.unlock() }
        nextID += 1; listeners[nextID] = l
        if !watching { watching = true; Thread.detachNewThread { self.watch() } }
        return nextID
    }
    func remove(_ id: Int) { lock.lock(); listeners[id] = nil; lock.unlock() }
    private var anyListener: Bool { lock.lock(); defer { lock.unlock() }; return !listeners.isEmpty }

    /// Follows the set of processes (a VM restart brings new ones); the tap exists only while someone listens.
    private func watch() {
        while true {
            let want = anyListener ? processObjects(match) : []
            // A change of the Mac's output device changes the clock, so start over.
            let output = read(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultSystemOutputDevice, AudioObjectID(0))
            let clock = read(output, kAudioDevicePropertyNominalSampleRate, 0.0)
            if want != objects || output != lastOutput || clock != lastClock {
                stop(); objects = want; lastOutput = output; lastClock = clock
                if !want.isEmpty { start(want) }
            }
            Thread.sleep(forTimeInterval: 1)
        }
    }

    private func start(_ processes: [AudioObjectID]) {
        let d = CATapDescription(stereoMixdownOfProcesses: processes)
        d.uuid = UUID(); d.isPrivate = true; d.muteBehavior = .mutedWhenTapped
        var status = AudioHardwareCreateProcessTap(d, &tap)
        guard status == 0 else { print("[audio] tap: \(status)"); return }
        let output = read(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultSystemOutputDevice, AudioObjectID(0))
        let outputUID = read(output, kAudioDevicePropertyDeviceUID, "" as CFString) as String
        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "i4thin tap", kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID, kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false, kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: d.uuid.uuidString]],
        ]
        status = AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &device)
        guard status == 0 else { print("[audio] device: \(status)"); return }
        // The samples arrive at the rate of the device that clocks the aggregate (a 44.1 kHz
        // headset, say), whatever format the tap itself reports.
        let rate = UInt32(read(device, kAudioDevicePropertyNominalSampleRate, 48000.0))
        var frames: UInt32 = 256, size = address(kAudioDevicePropertyBufferFrameSize)    // about 6 ms a packet
        AudioObjectSetPropertyData(device, &size, 0, nil, 4, &frames)
        status = AudioDeviceCreateIOProcIDWithBlock(&proc, device, queue) { [weak self] _, input, _, _, _ in
            // The tap's stream comes after any streams of the output device itself.
            let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            guard let self, let b = buffers.last, let p = b.mData?.assumingMemoryBound(to: Float32.self), b.mNumberChannels == 2 else { return }
            let count = Int(b.mDataByteSize) / 4
            var samples = [Int16](repeating: 0, count: count), loud = false
            for i in 0..<count { let v = Int16(max(-1, min(1, p[i])) * 32767); samples[i] = v; if v != 0 { loud = true } }
            // Silence is not sent, except for a quarter second after a sound: the phone only starts
            // playing once it has a cushion buffered, and a key click alone never filled it.
            if loud { self.tail = Int(rate) / 4 } else { guard self.tail > 0 else { return }; self.tail -= count / 2 }
            let data = samples.withUnsafeBytes { Data($0) }
            self.lock.lock(); let all = Array(self.listeners.values); self.lock.unlock()
            for l in all { l(rate, data) }
        }
        if status == 0 { status = AudioDeviceStart(device, proc) }
        print(status == 0 ? "[audio] tapping the VM, \(rate) Hz" : "[audio] start: \(status)")
    }

    private func stop() {
        if device != 0 {
            if let proc { AudioDeviceStop(device, proc); AudioDeviceDestroyIOProcID(device, proc) }
            AudioHardwareDestroyAggregateDevice(device)
        }
        if tap != 0 { AudioHardwareDestroyProcessTap(tap) }
        device = 0; tap = 0; proc = nil
    }
}
