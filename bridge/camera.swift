// The phone's camera pictures, passed to the virtual iPhone (layout/camera.m), which
// connects here over the VM network: [u32 big-endian length][JPEG] each.
import Foundation

final class CameraRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var guest: Int32 = -1, started = false, busy = false, announced = false
    private let queue = DispatchQueue(label: "i4.camera")
    func start(_ port: UInt16) {
        lock.lock(); defer { lock.unlock() }
        guard !started else { return }
        started = true
        Thread.detachNewThread { self.listen(port) }
    }
    /// Dropped if the one before is still going out: late pictures are worth nothing.
    func feed(_ jpeg: Data, still: Bool = false, whole: Bool = false) {
        lock.lock(); let fd = guest, skip = busy && !still && !whole; if fd >= 0 && !skip { busy = true }; lock.unlock()
        if still || whole { print("[camera] \(whole ? "whole photo" : "still"): \(jpeg.count / 1024) KB") }
        guard fd >= 0, !skip else { return }
        queue.async {
            let n = UInt32(jpeg.count) | (still ? 0x8000_0000 : 0) | (whole ? 0x4000_0000 : 0)     // the top bit marks a still for the virtual camera, the next the photo itself
            let all = [UInt8(truncatingIfNeeded: n >> 24), UInt8(truncatingIfNeeded: n >> 16), UInt8(truncatingIfNeeded: n >> 8), UInt8(truncatingIfNeeded: n)] + [UInt8](jpeg)
            var at = 0
            while at < all.count {
                let w = all.withUnsafeBytes { send(fd, $0.baseAddress! + at, all.count - at, 0) }
                if w <= 0 { shutdown(fd, SHUT_RDWR); break }
                at += w
            }
            self.lock.lock(); self.busy = false; self.lock.unlock()
        }
    }
    private func listen(_ port: UInt16) {
        let s = socket(AF_INET, SOCK_STREAM, 0)
        var yes: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &yes, 4)
        var a = sockaddr_in()
        a.sin_family = sa_family_t(AF_INET); a.sin_port = port.bigEndian
        inet_pton(AF_INET, "192.168.64.1", &a.sin_addr)          // only the VM network, never Wi-Fi
        while withUnsafePointer(to: &a, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }) != 0 {
            Thread.sleep(forTimeInterval: 2)
        }
        Darwin.listen(s, 2)
        while true {
            var from = sockaddr_in(), n = socklen_t(MemoryLayout<sockaddr_in>.size)
            let fd = withUnsafeMutablePointer(to: &from) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(s, $0, &n) } }
            guard fd >= 0 else { continue }
            guard fromGuest(from) else { close(fd); continue }
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, 4)
            // The newest connection is the one: SpringBoard may have restarted.
            lock.lock(); let old = guest; guest = fd; lock.unlock()
            if old >= 0 { queue.async { close(old) } }
            if !announced { announced = true; print("[camera] the virtual iPhone is ready for pictures") }
        }
    }
}
