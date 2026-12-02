// Reaches the app over the USB cable: macOS's usbmuxd opens a TCP connection to a
// port on the phone, where the app listens on loopback only.
import Foundation

enum USB {
    private static func connectMux() -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var a = sockaddr_un()
        a.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &a.sun_path) { p in "/var/run/usbmuxd".utf8.enumerated().forEach { p[$0.offset] = $0.element } }
        let r = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        if r != 0 { close(fd); return -1 }
        var tv = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        return fd
    }
    private static func request(_ fd: Int32, _ message: [String: Any]) -> [String: Any]? {
        var m = message
        m["ProgName"] = "i4bridge"; m["ClientVersionString"] = "i4bridge"
        guard let body = try? PropertyListSerialization.data(fromPropertyList: m, format: .xml, options: 0) else { return nil }
        var d = Data()
        for v in [UInt32(16 + body.count), 1, 8, 1] { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        d.append(body)
        guard writeAll(fd, d), let h = readN(fd, 16) else { return nil }
        let n = Int(h[0]) | Int(h[1]) << 8 | Int(h[2]) << 16
        guard n > 16, n < 1 << 20, let r = readN(fd, n - 16) else { return nil }
        return try? PropertyListSerialization.propertyList(from: Data(r), format: nil) as? [String: Any]
    }
    /// Connected sockets to `port` on each physical iPhone that is plugged in and listening.
    static func connect(port: UInt16) -> Int32? {
        let list = connectMux()
        if list < 0 { return nil }
        let devices = request(list, ["MessageType": "ListDevices"])?["DeviceList"] as? [[String: Any]]
        close(list)
        for device in devices ?? [] {
            guard let p = device["Properties"] as? [String: Any], p["ConnectionType"] as? String == "USB",
                  (p["SerialNumber"] as? String)?.count == 40,      // not the virtual iPhone, which is listed too
                  let id = p["DeviceID"] as? Int else { continue }
            let fd = connectMux()
            if fd < 0 { continue }
            if request(fd, ["MessageType": "Connect", "DeviceID": id, "PortNumber": Int(port.bigEndian)])?["Number"] as? Int == 0 { return fd }
            close(fd)
        }
        return nil
    }
}
