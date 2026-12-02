// The microphone: the virtual iPhone's sound plugin (layout/mic.m) asks over the VM's NAT
// network while something there records. The phone is told to record only then, and what
// it hears goes back to the plugin. The Mac's own microphone and sound settings are not touched.
import Foundation

final class Mic: @unchecked Sendable {
    private let lock = NSLock()
    private var listeners: [Int: @Sendable (Bool) -> Void] = [:], nextID = 0, started = false
    private var fd: Int32 = -1, peer: sockaddr_in?, seen = Date.distantPast
    func add(_ port: UInt16, _ l: @escaping @Sendable (Bool) -> Void) -> Int {
        lock.lock(); defer { lock.unlock() }
        nextID += 1; listeners[nextID] = l
        if !started { started = true; Thread.detachNewThread { self.listen(port) } }
        if peer != nil { l(true) }
        return nextID
    }
    func remove(_ id: Int) { lock.lock(); listeners[id] = nil; lock.unlock() }
    /// 16-bit mono 48 kHz from the phone. Dropped unless the guest is asking.
    func feed(_ pcm: Data) {
        lock.lock(); let to = peer, s = fd; lock.unlock()
        guard var to else { return }
        var at = pcm.startIndex
        while at < pcm.endIndex {
            let part = [UInt8](pcm[at..<min(at + 960, pcm.endIndex)])
            _ = withUnsafePointer(to: &to) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(s, part, part.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            at += part.count
        }
    }
    private func change(_ to: sockaddr_in?) {
        lock.lock(); defer { lock.unlock() }
        let was = peer != nil
        peer = to; seen = Date()
        guard was != (to != nil) else { return }
        print("[mic] \(to != nil ? "the virtual iPhone is recording" : "recording ended")")
        for l in listeners.values { l(to != nil) }
    }
    private func listen(_ port: UInt16) {
        let s = socket(AF_INET, SOCK_DGRAM, 0)
        var a = sockaddr_in()
        a.sin_family = sa_family_t(AF_INET); a.sin_port = port.bigEndian
        inet_pton(AF_INET, "192.168.64.1", &a.sin_addr)          // only the VM network, never Wi-Fi
        while withUnsafePointer(to: &a, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }) != 0 {
            Thread.sleep(forTimeInterval: 2)
        }
        var tv = timeval(tv_sec: 0, tv_usec: 200_000)
        setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        lock.lock(); fd = s; lock.unlock()
        var m = [UInt8](repeating: 0, count: 8)
        while true {
            var from = sockaddr_in(), n = socklen_t(MemoryLayout<sockaddr_in>.size)
            let r = withUnsafeMutablePointer(to: &from) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(s, &m, m.count, 0, $0, &n) } }
            if r == 5, m[0] == 0x69, m[1] == 0x34, m[2] == 0x6D, fromGuest(from) {    // "i4m 0|1"
                change(m[4] == 0x31 ? from : nil)
            } else {
                lock.lock(); let late = peer != nil && -seen.timeIntervalSinceNow > 1.5; lock.unlock()
                if late { change(nil) }
            }
        }
    }
}
