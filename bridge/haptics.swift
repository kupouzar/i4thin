// Haptic requests from inside the virtual iPhone (layout/haptic.m): a small datagram
// on the VM's NAT network, passed on to the phone.
import Foundation

final class Haptics: @unchecked Sendable {
    private let lock = NSLock()
    private var listeners: [Int: @Sendable (UInt8) -> Void] = [:], nextID = 0, started = false
    var port: UInt16 = 8102
    /// Whether an app in the virtual iPhone wants the proximity sensor (layout/sensors.m).
    private var near: [Int: @Sendable (Bool) -> Void] = [:], wanted = false, asked = Date.distantPast
    func addProximity(_ l: @escaping @Sendable (Bool) -> Void) -> Int {
        lock.lock(); defer { lock.unlock() }
        nextID += 1; near[nextID] = l
        if wanted { l(true) }
        return nextID
    }
    /// Which sensors an app in the virtual iPhone uses: 1 location, 2 motion, 4 heading (layout/sensors.m).
    private var sensors: [Int: @Sendable (UInt8) -> Void] = [:], inUse: UInt8 = 0, inUseAsked = Date.distantPast
    func addSensors(_ l: @escaping @Sendable (UInt8) -> Void) -> Int {
        lock.lock(); defer { lock.unlock() }
        nextID += 1; sensors[nextID] = l
        l(inUse)
        return nextID
    }
    func removeSensors(_ id: Int) { lock.lock(); sensors[id] = nil; lock.unlock() }
    private func useSensors(_ which: UInt8) {
        lock.lock(); defer { lock.unlock() }
        if which != 0 { inUseAsked = Date() }
        guard which != inUse else { return }
        inUse = which
        print("[sensors] in use:\(which & 1 != 0 ? " location" : "")\(which & 2 != 0 ? " motion" : "")\(which & 4 != 0 ? " heading" : "")\(which == 0 ? " none" : "")")
        for l in sensors.values { l(which) }
    }
    /// The icons in the virtual iPhone (ios7/): 1 i4thin should close, 2 it should show its video settings.
    private var exits: [Int: @Sendable (UInt8) -> Void] = [:]
    func addExit(_ l: @escaping @Sendable (UInt8) -> Void) -> Int {
        lock.lock(); defer { lock.unlock() }
        nextID += 1; exits[nextID] = l
        return nextID
    }
    func removeExit(_ id: Int) { lock.lock(); exits[id] = nil; lock.unlock() }
    private func icon(_ which: UInt8) {
        lock.lock(); defer { lock.unlock() }
        print(which == 2 ? "[icon] video settings" : "[exit] the iOS 7 icon was opened")
        for l in exits.values { l(which) }
    }
    func removeProximity(_ id: Int) { lock.lock(); near[id] = nil; lock.unlock() }
    /// Which camera an app in the virtual iPhone is using: 0 none, 1 back, 2 front (layout/camera.m).
    private var cameras: [Int: @Sendable (UInt8) -> Void] = [:], camera: UInt8 = 0, cameraAsked = Date.distantPast
    func addCamera(_ l: @escaping @Sendable (UInt8) -> Void) -> Int {
        lock.lock(); defer { lock.unlock() }
        nextID += 1; cameras[nextID] = l
        if camera != 0 { l(camera) }
        return nextID
    }
    func removeCamera(_ id: Int) { lock.lock(); cameras[id] = nil; lock.unlock() }
    private func wantCamera(_ which: UInt8) {
        lock.lock(); defer { lock.unlock() }
        if which != 0 { cameraAsked = Date() }
        guard which != camera else { return }
        camera = which
        print("[camera] \(which == 0 ? "no longer used" : which == 2 ? "front wanted" : "back wanted")")
        for l in cameras.values { l(which) }
    }
    /// An app's use of the LED as a lamp (video light, scanners), 0 to 255.
    var lamp: @Sendable (UInt8) -> Void = { _ in }
    private func light(_ level: UInt8) { print("[flash] lamp \(level)"); lamp(level) }
    /// The virtual iPhone's shutter: the phone should take a full still.
    private func still(_ flash: UInt8) {
        lock.lock(); defer { lock.unlock() }
        print("[camera] shutter: asking for a full still, flash \(flash == 2 ? "on" : flash == 3 ? "automatic" : "off")")
        for l in cameras.values { l(3 | (flash == 2 ? 1 : flash == 3 ? 2 : 0) << 4) }
    }
    private func want(_ on: Bool) {
        lock.lock(); defer { lock.unlock() }
        if on { asked = Date() }
        guard on != wanted else { return }
        wanted = on
        print("[proximity] \(on ? "wanted" : "no longer wanted")")
        for l in near.values { l(on) }
    }
    func add(_ l: @escaping @Sendable (UInt8) -> Void) -> Int {
        lock.lock(); defer { lock.unlock() }
        nextID += 1; listeners[nextID] = l
        if !started { started = true; Thread.detachNewThread { self.listen() } }
        return nextID
    }
    func remove(_ id: Int) { lock.lock(); listeners[id] = nil; lock.unlock() }
    private func listen() {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        var a = sockaddr_in()
        a.sin_family = sa_family_t(AF_INET); a.sin_port = port.bigEndian
        inet_pton(AF_INET, "192.168.64.1", &a.sin_addr)          // only the VM network, never Wi-Fi
        // The interface appears with the VM.
        while withUnsafePointer(to: &a, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }) != 0 {
            Thread.sleep(forTimeInterval: 2)
        }
        var tv = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var last = Date.distantPast, lastLong = Date.distantPast
        var m = [UInt8](repeating: 0, count: 8)
        while true {
            var from = sockaddr_in(), n = socklen_t(MemoryLayout<sockaddr_in>.size)
            let r = withUnsafeMutablePointer(to: &from) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &m, m.count, 0, $0, &n) } }
            lock.lock(); let late = wanted && -asked.timeIntervalSinceNow > 5; lock.unlock()
            if late { want(false) }
            lock.lock(); let idle = camera != 0 && -cameraAsked.timeIntervalSinceNow > 4; lock.unlock()
            if idle { wantCamera(0) }
            lock.lock(); let unused = inUse != 0 && -inUseAsked.timeIntervalSinceNow > 5; lock.unlock()
            if unused { useSensors(0) }
            guard r == 4, m[0] == 0x69, m[1] == 0x34, fromGuest(from) else { continue }
            if m[2] == 0x70 { want(m[3] == 1); continue }
            if m[2] == 0x73 { still(m[3]); continue }
            if m[2] == 0x74 { light(m[3]); continue }
            if m[2] == 0x78 { icon(m[3]); continue }
            if m[2] == 0x64 { useSensors(m[3] & 7); continue }
            if m[2] == 0x76 { wantCamera(m[3] <= 2 ? m[3] : 0); continue }
            guard m[2] == 0x68,
                  -last.timeIntervalSinceNow > 0.035 else { continue }
            // One event can reach us twice (a long buzz from two places): once is enough.
            if m[3] >= 90 { if -lastLong.timeIntervalSinceNow < 0.6 { continue }; lastLong = Date() }
            last = Date()
            lock.lock(); let all = Array(listeners.values); lock.unlock()
            if !all.isEmpty {                      // with the time, to match a buzz to what happened
                let t = DateFormatter(); t.dateFormat = "HH:mm:ss"
                print("[haptic] \(t.string(from: Date())) \(m[3]) ms")
            }
            for l in all { l(m[3]) }
        }
    }
}
