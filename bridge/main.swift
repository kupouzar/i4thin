// i4bridge: shows a vphone guest (or a test picture) to an iPhone 4 browser.
//   i4bridge --test            synthetic 640x960 picture, touches drawn on it
//   i4bridge --vphone host:port  token from VPHONE_API_TOKEN
// Options: --listen ADDR (default 127.0.0.1) --port N (8099) --quality 0.6 --fps 30
import Foundation
import CryptoKit
import CoreGraphics
import CoreImage
import CoreText
import ImageIO
import VideoToolbox

setvbuf(stdout, nil, _IOLBF, 0)
signal(SIGPIPE, SIG_IGN)

// MARK: - Options

func option(_ name: String) -> String? {
    guard let i = CommandLine.arguments.firstIndex(of: name), i + 1 < CommandLine.arguments.count else { return nil }
    return CommandLine.arguments[i + 1]
}
func die(_ s: String) -> Never { FileHandle.standardError.write(Data((s + "\n").utf8)); exit(1) }

let listenAddress = option("--listen") ?? "127.0.0.1"
let micPort = UInt16(option("--mic-port") ?? "") ?? 8103
let mic = Mic()
/// The address of the VM this bridge serves. Every VM shares the 192.168.64 network, and another
/// one (a test copy) would otherwise buzz the phone and take over the camera feed.
let guestAddress = option("--guest-ip").flatMap { s -> in_addr_t? in var a = in_addr(); return inet_pton(AF_INET, s, &a) == 1 ? a.s_addr : nil }
func fromGuest(_ a: sockaddr_in) -> Bool {
    if let guestAddress { return a.sin_addr.s_addr == guestAddress }
    return UInt32(bigEndian: a.sin_addr.s_addr) >> 8 == 0xC0A840             // 192.168.64.x
}
let camera = CameraRelay()
let cameraPort = UInt16(option("--camera-port") ?? "") ?? 8106
let hapticPort = UInt16(option("--haptic-port") ?? "") ?? 8102
let port = UInt16(option("--port") ?? "8099") ?? 8099
let quality = Double(option("--quality") ?? "0.6") ?? 0.6
// The virtual iPhone draws 60 a second. Level 3.1, what the iPhone 4 is specified for, allows 45 at
// 640x960, but its decoder needs about 7 ms a frame: see Encoder for how 60 gets through.
let fps = max(1, min(60, Int(option("--fps") ?? "60") ?? 60))
let panel = (w: 640, h: 960)
let appPort = UInt16(option("--app-port") ?? "8100") ?? 8100
// Picture data a second for the phone: level 3.1 goes to 14 Mbit/s; Wi-Fi to the iPhone 4 carried 16.
let bitrate = Int(option("--bitrate") ?? "") ?? 0                  // 0: by the kind of link
let cableBitrate = bitrate > 0 ? bitrate : 14_000_000, wirelessBitrate = bitrate > 0 ? bitrate : 10_000_000
let root = URL(fileURLWithPath: option("--root") ?? FileManager.default.currentDirectoryPath)

/// The client key: whoever has it can see and control the virtual phone.
let clientKey: String = {
    let url = root.appendingPathComponent(".client-key")
    if let s = try? String(contentsOf: url, encoding: .utf8), s.count >= 16 { return s.trimmingCharacters(in: .whitespacesAndNewlines) }
    let s = (0..<12).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    guard FileManager.default.createFile(atPath: url.path, contents: Data(s.utf8), attributes: [.posixPermissions: 0o600])
    else { die("cannot write \(url.path)") }
    return s
}()

// MARK: - Timings

/// Average milliseconds per stage, printed with the client's frame rate.
final class Timings: @unchecked Sendable {
    private let l = NSLock()
    private var sum: [String: Double] = [:], count: [String: Int] = [:]
    func add(_ k: String, _ ms: Double) { l.lock(); sum[k, default: 0] += ms; count[k, default: 0] += 1; l.unlock() }
    private var all: [String: [Double]] = [:]
    /// Like add, but also reports the slowest twentieth: an average hides stutter.
    func spread(_ k: String, _ ms: Double) { add(k, ms); l.lock(); all[k, default: []].append(ms); l.unlock() }
    func since(_ k: String, _ t: Date) { add(k, -t.timeIntervalSinceNow * 1000) }
    func report() -> String {
        l.lock(); defer { sum = [:]; count = [:]; all = [:]; l.unlock() }
        return sum.keys.sorted().map { k in
            var s = String(format: "%@ %.1f ms x%d", k, sum[k]! / Double(count[k]!), count[k]!)
            if let v = all[k]?.sorted(), !v.isEmpty { s += String(format: " (p95 %.0f, max %.0f)", v[v.count * 95 / 100], v[v.count - 1]) }
            return s
        }.joined(separator: ", ")
    }
}
let timings = Timings()

// MARK: - Frames

/// Holds the newest JPEG; clients wait for one newer than they have.
final class FrameStore: @unchecked Sendable {
    private let c = NSCondition()
    private var jpeg = Data(), seq = 0, waiting = 0
    func put(_ d: Data) { c.lock(); jpeg = d; seq += 1; c.broadcast(); c.unlock() }
    func next(after: Int, timeout: TimeInterval) -> (Data, Int)? {
        c.lock(); defer { waiting -= 1; c.unlock() }
        waiting += 1
        c.broadcast()
        let end = Date().addingTimeInterval(timeout)
        while seq <= after { if !c.wait(until: end) { return nil } }
        return (jpeg, seq)
    }
    var wanted: Bool { c.lock(); defer { c.unlock() }; return waiting > 0 }
}
let store = FrameStore()

/// The newest uncompressed frame, for the native app's H.264 channel.
final class RawStore: @unchecked Sendable {
    private let c = NSCondition()
    private var image: CVPixelBuffer?, seq = 0, waiting = 0
    func put(_ b: CVPixelBuffer) { c.lock(); image = b; seq += 1; c.broadcast(); c.unlock() }
    var wanted: Bool { c.lock(); defer { c.unlock() }; return waiting > 0 }
    func next(after: Int, timeout: TimeInterval) -> (CVPixelBuffer, Int)? {
        c.lock(); waiting += 1; defer { waiting -= 1; c.unlock() }
        let end = Date().addingTimeInterval(timeout)
        while seq <= after || image == nil { if !c.wait(until: end) { return nil } }
        return (image!, seq)
    }
}
let raw = RawStore()

/// Who is connected: frames are captured only for someone, and JPEGs made only for a browser.
final class Viewers: @unchecked Sendable {
    private let l = NSLock()
    private var browsers = 0, apps = 0
    func change(browser: Int = 0, app: Int = 0) { l.lock(); browsers += browser; apps += app; l.unlock() }
    var any: Bool { l.lock(); defer { l.unlock() }; return browsers + apps > 0 }
    var browser: Bool { l.lock(); defer { l.unlock() }; return browsers > 0 }
}
let viewers = Viewers()

/// Captures run ahead of the viewers, which always take the newest frame.
func waitForDemand() { while !viewers.any || dozing.value { Thread.sleep(forTimeInterval: 0.02) } }

/// Set while the virtual screen is off: nothing is captured or encoded then.
final class Flag: @unchecked Sendable {
    private let l = NSLock(); private var v = false
    var value: Bool { get { l.lock(); defer { l.unlock() }; return v } set { l.lock(); v = newValue; l.unlock() } }
}
let dozing = Flag()
/// How long the video keeps running after the virtual screen goes off, so a quick wake is instant.
let sleepAfter = Double(option("--sleep-after") ?? "60") ?? 60
let screenOff = Flag()

func pixelBuffer(_ image: CGImage) -> CVPixelBuffer? {
    var b: CVPixelBuffer?
    CVPixelBufferCreate(nil, image.width, image.height, kCVPixelFormatType_32BGRA,
                        [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &b)
    guard let b else { return nil }
    CVPixelBufferLockBaseAddress(b, []); defer { CVPixelBufferUnlockBaseAddress(b, []) }
    guard let g = CGContext(data: CVPixelBufferGetBaseAddress(b), width: image.width, height: image.height, bitsPerComponent: 8,
                            bytesPerRow: CVPixelBufferGetBytesPerRow(b), space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
    g.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    return b
}

func encodeJPEG(_ image: CGImage) -> Data? {
    let out = NSMutableData()
    guard let d = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(d, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
    return CGImageDestinationFinalize(d) ? out as Data : nil
}

/// The way the phone is held, in the guest's interface degrees.
final class Turn: @unchecked Sendable {
    private let l = NSLock(); private var v = 0
    var degrees: Int { get { l.lock(); defer { l.unlock() }; return v } set { l.lock(); v = newValue; l.unlock() } }
}
let held = Turn()

/// A landscape picture arrives upright; the phone is turned, so turn it back to the
/// panel's 640x960, which is also the space touches are in.
final class Upright {
    private var session: VTPixelRotationSession?
    func panel(_ b: CVPixelBuffer) -> CVPixelBuffer {
        guard CVPixelBufferGetWidth(b) > CVPixelBufferGetHeight(b) else { return b }
        if session == nil { VTPixelRotationSessionCreate(nil, &session) }
        var out: CVPixelBuffer?
        CVPixelBufferCreate(nil, CVPixelBufferGetHeight(b), CVPixelBufferGetWidth(b), CVPixelBufferGetPixelFormatType(b),
                            [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &out)
        guard let session, let out else { return b }
        VTSessionSetProperty(session, key: kVTPixelRotationPropertyKey_Rotation, value: held.degrees == 270 ? kVTRotation_CW90 : kVTRotation_CCW90)
        return VTPixelRotationSessionRotateImage(session, b, out) == 0 ? out : b
    }
}

/// vphone encodes with Display P3 primaries. The iPhone 4's panel and our shader are
/// sRGB, where P3 numbers shown as they are look washed out: convert them.
final class ToSRGB {
    private var session: VTPixelTransferSession?
    private var told = false
    func convert(_ b: CVPixelBuffer) -> CVPixelBuffer {
        if !told { told = true; print("[colour] decoder says primaries \(CVBufferCopyAttachment(b, kCVImageBufferColorPrimariesKey, nil) as? String ?? "untagged"); treating as Display P3") }
        // The decoder labels these BT.709, but the values are Display P3 (vphone's encoder uses it): say so.
        CVBufferSetAttachment(b, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_P3_D65, .shouldPropagate)
        CVBufferSetAttachment(b, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
        CVBufferSetAttachment(b, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        if session == nil {
            VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &session)
            if let session {
                VTSessionSetProperty(session, key: kVTPixelTransferPropertyKey_DestinationColorPrimaries, value: kCVImageBufferColorPrimaries_ITU_R_709_2)
                VTSessionSetProperty(session, key: kVTPixelTransferPropertyKey_DestinationTransferFunction, value: kCVImageBufferTransferFunction_sRGB)
                VTSessionSetProperty(session, key: kVTPixelTransferPropertyKey_DestinationYCbCrMatrix, value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
            }
        }
        var out: CVPixelBuffer?
        CVPixelBufferCreate(nil, CVPixelBufferGetWidth(b), CVPixelBufferGetHeight(b), kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &out)
        guard let session, let out, VTPixelTransferSessionTransferImage(session, from: b, to: out) == 0 else { return b }
        return out
    }
}

protocol Device: AnyObject, Sendable {
    func start()
    func input(_ method: String, _ params: [String: Any])
}

// MARK: - Test picture

final class TestDevice: Device, @unchecked Sendable {
    private let lock = NSLock()
    private var points: [CGPoint] = []
    private var last = "no input yet"
    func input(_ method: String, _ p: [String: Any]) {
        lock.lock(); defer { lock.unlock() }
        func pt(_ a: String, _ b: String) -> CGPoint { CGPoint(x: (p[a] as? Double ?? 0) * 640, y: (p[b] as? Double ?? 0) * 960) }
        let up = p["phase"] as? String == "up"
        switch method {
        case "input.touch": points = up ? [] : [pt("x", "y")]
        case "input.touch2": points = up ? [] : [pt("x1", "y1"), pt("x2", "y2")]
        default: break
        }
        last = "\(method) \(p["phase"] ?? p["name"] ?? "")"
        print("[input] \(method) \(p)")
    }
    func start() {
        Thread.detachNewThread { [self] in
            let start = Date()
            let ctx = CGContext(data: nil, width: 640, height: 960, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue)!
            var n = 0
            while true {
                waitForDemand()
                let t = Date().timeIntervalSince(start); n += 1
                lock.lock(); let pts = points, text = last; lock.unlock()
                ctx.setFillColor(CGColor(red: 0.09, green: 0.1, blue: 0.13, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 640, height: 960))
                // Single-pixel frame: visible on all four sides only at true 1:1.
                ctx.setFillColor(CGColor(red: 1, green: 0.3, blue: 0.3, alpha: 1))
                for r in [CGRect(x: 0, y: 0, width: 640, height: 1), CGRect(x: 0, y: 959, width: 640, height: 1),
                          CGRect(x: 0, y: 0, width: 1, height: 960), CGRect(x: 639, y: 0, width: 1, height: 960)] { ctx.fill(r) }
                ctx.setFillColor(CGColor(red: 0.3, green: 0.7, blue: 1, alpha: 1))
                ctx.fill(CGRect(x: 320 + 200 * sin(t * 2) - 40, y: 500, width: 80, height: 80))
                ctx.setFillColor(CGColor(red: 1, green: 0.8, blue: 0.2, alpha: 1))
                for p in pts { ctx.fillEllipse(in: CGRect(x: p.x - 40, y: 960 - p.y - 40, width: 80, height: 80)) }
                for (i, s) in ["i4thin 640x960", String(format: "frame %d  %.1fs", n, t), text].enumerated() {
                    let a = NSAttributedString(string: s, attributes: [
                        .init(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 34, nil),
                        .init(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1)])
                    ctx.textPosition = CGPoint(x: 40, y: 800 - i * 50)
                    CTLineDraw(CTLineCreateWithAttributedString(a), ctx)
                }
                if let i = ctx.makeImage() {
                    if let j = encodeJPEG(i) { store.put(j) }
                    if let b = pixelBuffer(i) { raw.put(b) }
                }
                Thread.sleep(forTimeInterval: 1 / Double(fps))
            }
        }
    }
}

// MARK: - vphone

final class Brightness: @unchecked Sendable {
    private let l = NSLock(); private var listeners: [Int: @Sendable (UInt8) -> Void] = [:], n = 0
    func add(_ f: @escaping @Sendable (UInt8) -> Void) -> Int { l.lock(); defer { l.unlock() }; n += 1; listeners[n] = f; return n }
    func remove(_ id: Int) { l.lock(); listeners[id] = nil; l.unlock() }
    func publish(_ v: UInt8) { l.lock(); let all = Array(listeners.values); l.unlock(); for f in all { f(v) } }
}

final class VPhoneDevice: Device, @unchecked Sendable {
    let host: String, token: String
    private let ci = CIContext()
    private let upright = Upright()
    private let srgb = ToSRGB()
    let brightness = Brightness()
    let sleeping = Brightness()          // the same fan-out: 1 = screen off
    let flashlight = Brightness()        // and the LED level
    private let cond = NSCondition()
    private var queue: [(String, [String: Any])] = []
    init(host: String, token: String) { self.host = host; self.token = token }

    private func socket(_ path: String) -> URLSessionWebSocketTask {
        var r = URLRequest(url: URL(string: "ws://\(host)\(path)")!)
        r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let s = URLSession.shared.webSocketTask(with: r)
        s.maximumMessageSize = 16 << 20
        s.resume()
        return s
    }

    func input(_ method: String, _ params: [String: Any]) {
        cond.lock(); defer { cond.unlock() }
        // Only the newest pending move matters; downs and ups are kept in order.
        if params["phase"] as? String == "move", let l = queue.last, l.0 == method, l.1["phase"] as? String == "move" { queue.removeLast() }
        // Likewise only the newest motion sample.
        if method.hasPrefix("motion."), method.hasSuffix(".set") { queue.removeAll { $0.0 == method } }
        queue.append((method, params)); cond.signal()
    }
    private func nextInput() -> (String, [String: Any]) {
        cond.lock(); defer { cond.unlock() }
        while queue.isEmpty { cond.wait() }
        return queue.removeFirst()
    }

    func start() {
        Task.detached(priority: .high) { await self.frames() }
        Task.detached { await self.watch("i4brightness", self.brightness) }
        Task.detached { await self.watch("i4flash", self.flashlight) }
        Task.detached { await self.watchScreen() }
        Task.detached { await self.inputs() }
    }

    // vphoned may answer requests out of order, so each input waits for the last.
    private func inputs() async {
        var ws: URLSessionWebSocketTask?
        var n = 0
        while true {
            let (m, p) = await withCheckedContinuation { (k: CheckedContinuation<(String, [String: Any]), Never>) in
                Thread.detachNewThread { k.resume(returning: self.nextInput()) }
            }
            do {
                let s = ws ?? socket("/v1/events"); ws = s; n += 1
                let body = try JSONSerialization.data(withJSONObject: ["id": "\(n)", "method": m, "params": p])
                try await s.send(.string(String(decoding: body, as: UTF8.self)))
                while true {
                    let msg = try await s.receive()
                    let d: Data
                    switch msg { case let .string(t): d = Data(t.utf8); case let .data(b): d = b; @unknown default: continue }
                    guard let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                          o["type"] as? String == "response", o["id"] as? String == "\(n)" else { continue }
                    if let e = o["error"] { print("[input] \(m): \(e)") }
                    break
                }
            } catch { print("[input] \(error.localizedDescription)"); ws?.cancel(); ws = nil }
        }
    }

    /// A phone that has just connected wants to see something: wake the virtual iPhone, and
    /// unlock it as far as a press of Home does (a passcode is still asked for).
    func wake() async {
        let ws = socket("/v1/events")
        defer { ws.cancel() }
        for attempt in 0..<2 {
            do {
                let body: [String: Any] = ["id": "w\(attempt)", "method": "device.screen", "params": [String: Any]()]
                try await ws.send(.string(String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)))
                var state: [String: Any]?
                while state == nil {
                    guard case let .string(t) = try await ws.receive(), let o = try? JSONSerialization.jsonObject(with: Data(t.utf8)) as? [String: Any],
                          o["type"] as? String == "response", o["id"] as? String == "w\(attempt)" else { continue }
                    state = o["result"] as? [String: Any] ?? [:]
                }
                guard state?["screen_off"] as? Bool == true || state?["locked"] as? Bool == true else { return }
                print("[screen] waking for the phone")
                input("input.hid", ["page": 12, "usage": 64])
                try await Task.sleep(nanoseconds: 1_200_000_000)
            } catch { print("[screen] wake: \(error.localizedDescription)"); return }
        }
    }

    /// Whether the virtual screen is on: the video sleeps while it is not.
    private func watchScreen() async {
        var ws: URLSessionWebSocketTask?, n = 0, offSince = Date()
        while true {
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard viewers.any else { dozing.value = false; screenOff.value = false; continue }
            do {
                let s = ws ?? socket("/v1/events"); ws = s; n += 1
                let body: [String: Any] = ["id": "s\(n)", "method": "device.screen", "params": [String: Any]()]
                try await s.send(.string(String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)))
                while true {
                    guard case let .string(t) = try await s.receive(), let o = try? JSONSerialization.jsonObject(with: Data(t.utf8)) as? [String: Any],
                          o["type"] as? String == "response", o["id"] as? String == "s\(n)" else { continue }
                    if let off = (o["result"] as? [String: Any])?["screen_off"] as? Bool {
                        if off != screenOff.value {
                            screenOff.value = off
                            if off { offSince = Date() } else { dozing.value = false }
                            print(off ? "[screen] off" : "[screen] on")
                            sleeping.publish(off ? 1 : 0)          // the phone darkens at once
                        }
                        if off, !dozing.value, -offSince.timeIntervalSinceNow >= sleepAfter { dozing.value = true; print("[screen] video paused") }
                    }
                    break
                }
            } catch { ws?.cancel(); ws = nil }
        }
    }

    /// Follows the virtual iPhone's brightness slider (layout/brightness.m writes it to a file).
    private func watch(_ file: String, _ out: Brightness) async {
        var ws: URLSessionWebSocketTask?, n = 0, last: UInt8?
        while true {
            try? await Task.sleep(nanoseconds: 100_000_000)       // follow a dragged slider closely
            guard viewers.any else { continue }
            do {
                let s = ws ?? socket("/v1/events"); ws = s; n += 1
                let body: [String: Any] = ["id": "\(file)\(n)", "method": "files.read", "params": ["path": "/var/mobile/Library/Caches/" + file]]
                try await s.send(.string(String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)))
                while true {
                    guard case let .string(t) = try await s.receive(), let o = try? JSONSerialization.jsonObject(with: Data(t.utf8)) as? [String: Any],
                          o["type"] as? String == "response", o["id"] as? String == "\(file)\(n)" else { continue }
                    if let text = (o["result"] as? [String: Any])?["content"] as? String, let f = Double(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                        let v = UInt8(max(0, min(1, f)) * 255)
                        // Only a change moves the phone's screen, so a stale value does not override it.
                        if let l = last, l != v { out.publish(v) }
                        last = v
                    }
                    break
                }
            } catch { ws?.cancel(); ws = nil }
        }
    }

    private func frames() async {
        while true {
            do { try await pull() } catch { print("[screen] \(error.localizedDescription)") }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
    }

    private func pull() async throws {
        let ws = socket("/v1/host/screen")
        defer { ws.cancel() }
        var id = 0, key = true, session = -1, hadBrowser = false
        var due = Date(), still = 0
        var decoder: VTDecompressionSession?, format: CMVideoFormatDescription?
        defer { if let decoder { VTDecompressionSessionInvalidate(decoder) } }
        while true {
            await withCheckedContinuation { (k: CheckedContinuation<Void, Never>) in
                Thread.detachNewThread { waitForDemand(); k.resume() }
            }
            if viewers.browser && !hadBrowser { key = true }
            hadBrowser = viewers.browser
            if dozing.value { key = true; try await Task.sleep(nanoseconds: 100_000_000); continue }
            let t0 = Date(); id += 1
            let req: [String: Any] = ["id": id, "codec": "h264", "box": [panel.h, panel.h], "fps": fps, "bitrate": 40_000_000, "key": key]      // stays on this Mac; 8 Mbit/s cost 3 dB
            try await ws.send(.string(String(decoding: try JSONSerialization.data(withJSONObject: req), as: UTF8.self)))
            guard case let .data(d) = try await ws.receive(), d.count >= 4 else { continue }
            let n = Int(d[0]) | Int(d[1]) << 8 | Int(d[2]) << 16 | Int(d[3]) << 24
            guard n >= 0, 4 + n <= d.count,
                  let h = try JSONSerialization.jsonObject(with: d.subdata(in: 4..<4 + n)) as? [String: Any] else { continue }
            if let e = h["error"] { throw NSError(domain: "screen", code: 1, userInfo: [NSLocalizedDescriptionKey: "\(e)"]) }
            timings.since("pull", t0)
            timings.add("vm-capture", (h["captureUs"] as? Double ?? 0) / 1000)
            timings.add("vm-encode", (h["encodeUs"] as? Double ?? 0) / 1000)
            if h["status"] as? String == "frame" {
                if let r = h["record"] as? String, let avcC = Data(base64Encoded: r) {
                    let w = h["width"] as? Int ?? 0, ht = h["height"] as? Int ?? 0
                    if session != h["session"] as? Int { print("[screen] \(w)x\(ht), guest display \(h["sourceWidth"] ?? 0)x\(h["sourceHeight"] ?? 0) @\(h["scale"] ?? 0)x"); session = h["session"] as? Int ?? -1 }
                    if let decoder { VTDecompressionSessionInvalidate(decoder) }
                    decoder = nil; format = nil
                    CMVideoFormatDescriptionCreate(allocator: nil, codecType: kCMVideoCodecType_H264, width: Int32(w), height: Int32(ht),
                        extensions: [kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: ["avcC": avcC]] as CFDictionary, formatDescriptionOut: &format)
                    if let format { VTDecompressionSessionCreate(allocator: nil, formatDescription: format, decoderSpecification: nil,
                        imageBufferAttributes: [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, outputCallback: nil, decompressionSessionOut: &decoder) }
                }
                key = false
                let td = Date()
                if let decoder, let format, let j = decode(d.subdata(in: 4 + n..<d.count), format, decoder) { if !j.isEmpty { store.put(j) } } else { key = true }
                timings.since("decode", td)
            }
            // In step with the virtual iPhone: asking on a fixed beat of its own drifts against the
            // guest's 60 a second and misses some of its frames (49 to 57 arrived). So after a new
            // picture wait a little less than a frame, after "unchanged" ask again soon, and more
            // slowly once the screen has been still (an answer costs about 1.5 ms of work).
            let fresh = h["status"] as? String == "frame"
            still = fresh ? 0 : still + 1
            let step = fresh ? 0.95 / Double(fps) : still < 12 ? 0.003 : still < 400 ? 0.010 : 0.018
            due = fresh ? max(due.addingTimeInterval(step), t0) : Date().addingTimeInterval(step)
            let rest = due.timeIntervalSinceNow
            if rest > 0 { try await Task.sleep(nanoseconds: UInt64(rest * 1e9)) }
        }
    }

    private func decode(_ au: Data, _ f: CMVideoFormatDescription, _ s: VTDecompressionSession) -> Data? {
        var block: CMBlockBuffer?, sample: CMSampleBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: au.count, blockAllocator: nil, customBlockSource: nil,
                offsetToData: 0, dataLength: au.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == 0, let block else { return nil }
        _ = au.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: au.count) }
        var size = au.count
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: f, sampleCount: 1, sampleTimingEntryCount: 0,
                sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == 0, let sample else { return nil }
        var image: CVImageBuffer?
        VTDecompressionSessionDecodeFrame(s, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { _, _, b, _, _ in image = b }
        guard var image else { return nil }
        image = srgb.convert(upright.panel(image))
        raw.put(image)
        if !viewers.browser { return Data() }
        let c = CIImage(cvImageBuffer: image)
        guard let cg = ci.createCGImage(c, from: c.extent, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!) else { return nil }
        return encodeJPEG(cg)
    }
}

// MARK: - HTTP and WebSocket server

func readN(_ fd: Int32, _ n: Int) -> [UInt8]? {
    var b = [UInt8](repeating: 0, count: n), got = 0
    while got < n { let r = b.withUnsafeMutableBytes { recv(fd, $0.baseAddress! + got, n - got, 0) }; if r <= 0 { return nil }; got += r }
    return b
}
func writeAll(_ fd: Int32, _ d: Data) -> Bool {
    d.withUnsafeBytes { p in
        var o = 0
        while o < p.count { let r = send(fd, p.baseAddress! + o, p.count - o, 0); if r <= 0 { return false }; o += r }
        return true
    }
}
func http(_ fd: Int32, _ status: String, _ type: String, _ body: Data) {
    let h = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nConnection: close\r\n\r\n"
    _ = writeAll(fd, Data(h.utf8) + body)
}
func same(_ a: String, _ b: String) -> Bool {
    let x = Array(SHA256.hash(data: Data(a.utf8))), y = Array(SHA256.hash(data: Data(b.utf8)))
    return zip(x, y).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
}

final class Client: @unchecked Sendable {
    let fd: Int32; let sem = DispatchSemaphore(value: 0); var open = true
    private let wl = NSLock()
    init(_ fd: Int32) { self.fd = fd; sem.signal() }
    func frame(_ op: UInt8, _ d: Data) -> Bool {
        var h = Data([0x80 | op])
        if d.count < 126 { h.append(UInt8(d.count)) }
        else if d.count < 65536 { h.append(126); h.append(contentsOf: [UInt8(d.count >> 8), UInt8(d.count & 255)]) }
        else { h.append(127); for s in stride(from: 56, through: 0, by: -8) { h.append(UInt8(truncatingIfNeeded: d.count >> s)) } }
        wl.lock(); defer { wl.unlock() }
        return writeAll(fd, h + d)
    }
    func run() {
        viewers.change(browser: 1); defer { viewers.change(browser: -1) }
        let sendGroup = DispatchGroup()
        sendGroup.enter()
        Thread.detachNewThread { [self] in
            defer { sendGroup.leave() }
            var seq = 0, n = 0, bytes = 0, t = Date()
            while open {
                sem.wait()                       // one frame in flight; the client acks after drawing
                var f: (Data, Int)?
                while open, f == nil { f = store.next(after: seq, timeout: 1) }
                guard open, let f else { break }
                seq = f.1
                if !frame(2, f.0) { break }
                n += 1; bytes += f.0.count
                let dt = Date().timeIntervalSince(t)
                if dt > 5 { print(String(format: "[client] %.1f fps, %.0f KB/frame", Double(n) / dt, Double(bytes) / Double(n) / 1000)); n = 0; bytes = 0; t = Date() }
            }
            shutdown(fd, SHUT_RDWR)
        }
        let input = Input()
        while let h = readN(fd, 2) {
            let op = h[0] & 15
            guard h[0] & 0x80 != 0, h[1] & 0x80 != 0 else { break }   // whole, masked frames only
            var len = Int(h[1] & 127)
            if len == 126 { guard let e = readN(fd, 2) else { break }; len = Int(e[0]) << 8 | Int(e[1]) }
            guard len <= 4096, let mask = readN(fd, 4), var p = len == 0 ? [] : readN(fd, len) else { break }
            for i in 0..<p.count { p[i] ^= mask[i & 3] }
            if op == 8 { break }
            if op == 9 { _ = frame(10, Data(p)); continue }
            guard op == 1 else { continue }
            let l = String(decoding: p, as: UTF8.self)
            if l == "a" { sem.signal() } else { input.line(l) }
        }
        open = false; shutdown(fd, SHUT_RDWR); sem.signal(); sendGroup.wait()
        input.release()
    }
}

/// The t/p/b input lines both channels share.
final class Input {
    private var touching: String?
    private var edge = 0
    private var located = false, moving = false, near = false
    private var pressed: Set<Int> = []        // volume usages currently down in the guest
    func line(_ text: String) {
        let a = text.split(separator: " ").map(String.init)
        let v = a.dropFirst().dropFirst().compactMap(Double.init).filter { $0.isFinite }.map { min(1, max(0, $0)) }
        let phases = ["d": "down", "m": "move", "u": "up"]
        switch a.first {
        case "t" where a.count == 4 && v.count == 2:
            guard let ph = phases[a[1]] else { return }
            touching = ph == "up" ? nil : "input.touch"
            // A touch starting at the very bottom or top is a screen-edge swipe: iOS only opens
            // Control Center or Notification Center for one that says so.
            if ph == "down" { edge = held.degrees != 0 ? 0 : v[1] > 0.965 ? 2 : v[1] < 0.02 ? 1 : 0 }
            var t: [String: Any] = ["phase": ph, "x": v[0], "y": v[1], "normalized": true]
            if edge != 0 { t["edge"] = edge }
            device.input("input.touch", t)
        case "p" where a.count == 6 && v.count == 4:
            guard let ph = phases[a[1]] else { return }
            touching = ph == "up" ? nil : "input.touch2"
            device.input("input.touch2", ["phase": ph, "x1": v[0], "y1": v[1], "x2": v[2], "y2": v[3], "normalized": true])
        case "r" where a.count == 2:
            guard let d = Int(a[1]), [0, 90, 270].contains(d) else { return }
            held.degrees = d
            device.input("display.rotation", ["orientation": a[1]])
        case "v" where a.count == 3 && (a[1] == "u" || a[1] == "d") && (a[2] == "0" || a[2] == "1"):
            // Press and release as they happen: the guest repeats a held button itself.
            let usage = a[1] == "u" ? 233 : 234, down = a[2] == "1"
            if down { pressed.insert(usage) } else { pressed.remove(usage) }
            device.input("input.hid", ["page": 12, "usage": usage, "down": down])
        case "q" where a.count == 2 && (a[1] == "0" || a[1] == "1"):        // ring/silent switch
            device.input("files.write", ["path": "/var/mobile/Library/Caches/i4ringer", "content": a[1]])
        case "w" where a.count == 2:                                        // the phone's Wi-Fi bars, -1 none
            guard let n = Int(a[1]), (-1...3).contains(n) else { return }
            device.input("files.write", ["path": "/var/mobile/Library/Caches/i4wifi", "content": "\(n)"])
        case "b" where a.count == 2:
            guard let name = ["home": "home", "power": "power", "volup": "volume-up", "voldown": "volume-down"][a[1]] else { return }
            device.input("input.button", ["name": name])
        case "e" where a.count == 3:                                        // the phone's battery
            guard let level = Int(a[1]), let state = Int(a[2]), (0...100).contains(level), (0...2).contains(state) else { return }
            device.input("files.write", ["path": "/var/mobile/Library/Caches/i4battery", "content": "\(level) \(state)\n"])
        case "x" where a.count == 2 && (a[1] == "0" || a[1] == "1"):        // proximity
            near = a[1] == "1"
            device.input("files.write", ["path": "/var/mobile/Library/Caches/i4proximity", "content": a[1]])
        case "c" where a.count == 4:                                        // compass: magnetic true accuracy
            let n = a.dropFirst().compactMap(Double.init).filter { $0.isFinite }
            guard n.count == 3, n[0] >= 0, n[0] <= 360, n[1] <= 360 else { return }
            device.input("files.write", ["path": "/var/mobile/Library/Caches/i4heading", "content": "\(n[0]) \(n[1]) \(n[2])\n"])
        case "u" where a.count == 2:                                        // ambient light, lux
            guard let lux = Int(a[1]), (0...1_000_000).contains(lux) else { return }
            device.input("files.write", ["path": "/var/mobile/Library/Caches/i4lux", "content": "\(lux)\n"])
        case "o" where a.count == 7:                                        // the phone's motion
            let n = a.dropFirst().compactMap(Double.init).filter { $0.isFinite }
            guard n.count == 6, abs(n[0]) <= 180, abs(n[1]) <= 90, abs(n[2]) <= 180, n[3...].allSatisfy({ abs($0) <= 100 }) else { return }
            moving = true
            device.input("motion.attitude.set", ["roll": n[0], "pitch": n[1], "yaw": n[2]])
            device.input("motion.gyroscope.set", ["enabled": true, "x": n[3], "y": n[4], "z": n[5]])
        case "g" where a.count == 7:                                        // the phone's location
            let n = a.dropFirst().compactMap(Double.init).filter { $0.isFinite }
            guard n.count == 6, abs(n[0]) <= 90, abs(n[1]) <= 180, n[3] >= 0 else { return }
            if !located { located = true; device.input("location.services", ["enabled": true]) }
            var l: [String: Any] = ["latitude": n[0], "longitude": n[1], "horizontal_accuracy": n[3]]
            if n[4] >= 0 { l["altitude"] = n[2]; l["vertical_accuracy"] = n[4] }
            if n[5] >= 0 { l["speed"] = n[5] }
            device.input("location.set", l)
        default: break
        }
    }
    /// A dropped connection must not leave a finger down in the guest.
    func release() {
        device.input("files.write", ["path": "/var/mobile/Library/Caches/i4wifi", "content": "-1"])     // no phone, no bars
        if near { device.input("files.write", ["path": "/var/mobile/Library/Caches/i4proximity", "content": "0"]); near = false }
        if moving { device.input("motion.attitude.clear", [:]); device.input("motion.gyroscope.clear", [:]); moving = false }
        for usage in pressed { device.input("input.hid", ["page": 12, "usage": usage, "down": false]) }
        pressed = []
        if touching == "input.touch" { device.input("input.touch", ["phase": "up", "x": 0.5, "y": 0.5, "normalized": true]) }
        if touching == "input.touch2" { device.input("input.touch2", ["phase": "up", "x1": 0.5, "y1": 0.5, "x2": 0.5, "y2": 0.5, "normalized": true]) }
        touching = nil
    }
}

func serve(_ fd: Int32) {
    defer { close(fd) }
    var one: Int32 = 1
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, 4)
    var tv = timeval(tv_sec: 10, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    var req = [UInt8]()
    while req.count < 8192 { guard let b = readN(fd, 1) else { return }; req += b; if req.suffix(4) == [13, 10, 13, 10] { break } }
    let lines = String(decoding: req, as: UTF8.self).components(separatedBy: "\r\n")
    let r = lines[0].split(separator: " ")
    guard r.count == 3, r[0] == "GET", let u = URLComponents(string: String(r[1])) else { return http(fd, "400 Bad Request", "text/plain", Data()) }
    var hd: [String: String] = [:]
    for l in lines.dropFirst() { if let i = l.firstIndex(of: ":") { hd[l[..<i].lowercased()] = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces) } }
    guard same(u.queryItems?.first { $0.name == "k" }?.value ?? "", clientKey) else { return http(fd, "403 Forbidden", "text/plain", Data("wrong key\n".utf8)) }
    switch u.path {
    case "/":
        guard let d = try? Data(contentsOf: root.appendingPathComponent("web/index.html")) else { return http(fd, "404 Not Found", "text/plain", Data()) }
        http(fd, "200 OK", "text/html; charset=utf-8", d)
    case "/ws":
        guard let k = hd["sec-websocket-key"] else { return http(fd, "400 Bad Request", "text/plain", Data()) }
        if let o = hd["origin"], o != "http://\(hd["host"] ?? "")" { return http(fd, "403 Forbidden", "text/plain", Data()) }
        let acc = Data(Insecure.SHA1.hash(data: Data((k + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
        guard writeAll(fd, Data("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(acc)\r\n\r\n".utf8)) else { return }
        tv = timeval(tv_sec: 30, tv_usec: 0)     // the page sends a keepalive every 5 s
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        print("[client] connected"); Client(fd).run(); print("[client] gone")
    default: http(fd, "404 Not Found", "text/plain", Data())
    }
}

let audioTap = AudioTap()
let haptics: Haptics = { let h = Haptics(); h.port = hapticPort; h.lamp = { v in (device as? VPhoneDevice)?.flashlight.publish(v) }; return h }()

// MARK: - Native app channel
// TCP. The app sends text lines: "k <key>" first, then "a" (frame shown), "i"
// (send a key frame), "n" (keepalive) and the same t/p/b input lines as the page.
// The bridge sends [u32 BE length][u8 type][payload]: type 1 is the avcC record,
// type 2 is [u8 isKey][length-prefixed NAL units], type 3 (after the app sends "s")
// is [u32 BE sample rate][interleaved stereo Int16, little endian], type 4 (also after
// "s") is [u8 milliseconds to vibrate], type 5 is [u8 screen brightness, 0-255],
// type 6 is [u8 1 = the virtual screen is off (no video until it is on again), 0 = on].

/// H.264 as the iPhone 4's decoder takes it: Main profile, level 3.1, no reordering. Above 45 frames
/// a second the encoder refuses level 3.1, so it is made as 3.2 and labelled 3.1: apart from the
/// rate the stream keeps to 3.1 (picture size, references).
func labelled31(_ avcC: Data) -> Data {
    var d = [UInt8](avcC)
    // version, profile, compatibility, level, length size, SPS count, SPS length (2), SPS: 67 profile compatibility level
    if d.count > 11, d[8] & 0x1F == 7, d[3] == 32, d[11] == 32 { d[3] = 31; d[11] = 31 }
    return Data(d)
}
final class Encoder {
    private var session: VTCompressionSession?
    private var n: Int64 = 0
    private var rate: Int
    func set(bitrate: Int) {
        guard bitrate != rate, let session else { return }
        rate = bitrate
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: bitrate as CFTypeRef)
    }
    init?(bitrate: Int) {
        rate = bitrate
        guard VTCompressionSessionCreate(allocator: nil, width: Int32(panel.w), height: Int32(panel.h), codecType: kCMVideoCodecType_H264,
            encoderSpecification: [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true] as CFDictionary, imageBufferAttributes: nil,
            compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &session) == 0, let s = session else { return nil }
        for (k, v) in [(kVTCompressionPropertyKey_RealTime, true as CFTypeRef), (kVTCompressionPropertyKey_AllowFrameReordering, false as CFTypeRef),
                       (kVTCompressionPropertyKey_ProfileLevel, (fps > 45 ? kVTProfileLevel_H264_Main_3_2 : kVTProfileLevel_H264_Main_3_1) as CFTypeRef),
                       (kVTCompressionPropertyKey_AverageBitRate, rate as CFTypeRef), (kVTCompressionPropertyKey_ExpectedFrameRate, fps as CFTypeRef),
                       (kVTCompressionPropertyKey_MaxKeyFrameInterval, 100_000 as CFTypeRef)] {
            let r = VTSessionSetProperty(s, key: k, value: v)
            if r != 0 { print("[encoder] property \(k): \(r)") }
        }
        // As many references as level 3.1 has room for (3.2 would use 8): with this the parameter
        // sets are, byte for byte, those of a 45-a-second level 3.1 stream.
        if fps > 45, VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ReferenceBufferCount, value: 7 as CFTypeRef) != 0 { print("[encoder] cannot limit references") }
    }
    deinit { if let session { VTCompressionSessionInvalidate(session) } }
    func encode(_ b: CVPixelBuffer, key: Bool) -> (config: Data?, frame: Data, isKey: Bool)? {
        guard let session else { return nil }
        n += 1
        var out: (Data?, Data, Bool)?
        VTCompressionSessionEncodeFrame(session, imageBuffer: b, presentationTimeStamp: CMTime(value: n, timescale: CMTimeScale(fps)), duration: .invalid,
            frameProperties: key ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil, infoFlagsOut: nil) { status, _, sample in
            guard status == 0, let sample, let block = CMSampleBufferGetDataBuffer(sample) else { return }
            var d = Data(count: CMBlockBufferGetDataLength(block))
            let count = d.count
            _ = d.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count, destination: $0.baseAddress!) }
            let list = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
            let isKey = !((list?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false)
            var config: Data?
            if isKey, let f = CMSampleBufferGetFormatDescription(sample),
               let atoms = CMFormatDescriptionGetExtension(f, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any] {
                config = (atoms["avcC"] as? Data).map(labelled31)
            }
            out = (config, d, isKey)
        }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        return out
    }
}

/// The iPhone 4's Wi-Fi dozes between packets: measured from here, a round trip took 60 to 80 ms
/// (up to 300) when quiet and 8 ms with something arriving every 15 ms. So something does.
/// True when the client is on Wi-Fi.
func keepAwake(_ fd: Int32, quiet: @escaping @Sendable () -> Bool, while open: @escaping @Sendable () -> Bool) -> Bool {
    var peer = sockaddr_in(), n = socklen_t(MemoryLayout<sockaddr_in>.size)
    let ok = withUnsafeMutablePointer(to: &peer) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getpeername(fd, $0, &n) } }
    // Over the cable the peer is not an internet address.
    guard ok == 0, peer.sin_family == sa_family_t(AF_INET), UInt32(bigEndian: peer.sin_addr.s_addr) >> 24 != 127 else { return false }
    var video: Int32 = 2                                       // NET_SERVICE_TYPE_VI: the Wi-Fi video queue
    setsockopt(fd, SOL_SOCKET, 0x1116 /* SO_NET_SERVICE_TYPE */, &video, 4)
    Thread.detachNewThread {
        let s = socket(AF_INET, SOCK_DGRAM, 0)
        defer { close(s) }
        setsockopt(s, SOL_SOCKET, 0x1116, &video, 4)
        var to = peer
        to.sin_port = UInt16(9).bigEndian                      // discard
        var byte: UInt8 = 0
        while open() {
            if !screenOff.value, quiet() {               // the video itself does it while it runs
                _ = withUnsafePointer(to: &to) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(s, &byte, 1, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            }
            usleep(screenOff.value ? 200_000 : 15_000)
        }
    }
    return true
}

/// The iPhone 4's 5 megapixel JPEG, upright and small enough for the shared camera frame
/// (1600 on the long side, 1200 on the other).
func fitStill(_ full: Data) -> Data? {
    guard let source = CGImageSourceCreateWithData(full as CFData, nil),
          let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
              kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 1600] as CFDictionary) else { return nil }
    let out = NSMutableData()
    guard let to = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(to, image, [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary)
    return CGImageDestinationFinalize(to) ? out as Data : nil
}

/// The same photo whole, upright, with what the camera wrote into it: what the Camera app saves.
func wholeStill(_ full: Data) -> Data? {
    guard let source = CGImageSourceCreateWithData(full as CFData, nil),
          let p = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int,
          let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
              kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: max(w, h)] as CFDictionary) else { return nil }
    var keep = p
    keep[kCGImagePropertyOrientation] = 1
    if var t = keep[kCGImagePropertyTIFFDictionary] as? [CFString: Any] { t[kCGImagePropertyTIFFOrientation] = 1; keep[kCGImagePropertyTIFFDictionary] = t }
    for q in [0.92, 0.8, 0.65] {
        let out = NSMutableData()
        guard let to = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil) else { return nil }
        keep[kCGImageDestinationLossyCompressionQuality] = q
        CGImageDestinationAddImage(to, image, keep as CFDictionary)
        if CGImageDestinationFinalize(to), out.length < 3_900_000 { return out as Data }
    }
    return nil
}

/// The WireGuard profile for the phone (vpn/phone.conf, the standard format). It holds the
/// phone's private key, so it only ever goes over the USB cable: never Wi-Fi, never a tunnel.
/// What is printed about it leaves the keys out.
func vpnProfile() -> Data? {
    guard let text = try? String(contentsOf: root.appendingPathComponent("../vpn/phone.conf"), encoding: .utf8), text.utf8.count < 8192 else { return nil }
    var found: [String: String] = [:]
    for line in text.split(whereSeparator: \.isNewline) {
        let pair = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
        if pair.count == 2 { found[pair[0].lowercased()] = pair[1] }
    }
    let missing = ["privatekey", "address", "publickey", "endpoint", "allowedips"].filter { found[$0] == nil }
    guard missing.isEmpty else { print("[vpn] vpn/phone.conf is missing: \(missing.joined(separator: ", "))"); return nil }
    print("[vpn] profile for the phone: address \(found["address"]!), server \(found["endpoint"]!), routes \(found["allowedips"]!)")
    // The Mac's own address inside the VPN, for the phone to reach (I4_VPN_MAC in config.env).
    let mac = ProcessInfo.processInfo.environment["I4_VPN_MAC"] ?? ""
    return Data((text + "\n# i4thin-mac = \(mac)\n").utf8)
}

/// Colour modes of the app's Video settings, done on the Mac before encoding: 1 grey, 2 few colours,
/// 3 the four greens of a Game Boy.
final class Look {
    private let fourGreens: [UInt8] = [40, 92, 150, 202]
    private var pool: CVPixelBufferPool?
    private var levels = [UInt8](repeating: 0, count: 256), chroma = [UInt8](repeating: 0, count: 256), greens = [UInt8](repeating: 0, count: 256)
    init() {
        for i in 0..<256 {
            let shade: Int = min(7, max(0, (i - 16) * 8 / 220))                  // 8 shades
            levels[i] = UInt8(16 + (shade * 219 + 3) / 7)
            let colour: Double = ((Double(i) - 128) / 56).rounded()              // 5 steps of colour
            chroma[i] = UInt8(clamping: Int(128 + colour * 56))
            let fourth: Int = min(3, max(0, (i - 16) * 4 / 220))
            greens[i] = fourGreens[fourth]
        }
    }
    func apply(_ b: CVPixelBuffer, _ mode: Int) -> CVPixelBuffer {
        guard (1...3).contains(mode), CVPixelBufferGetPlaneCount(b) == 2 else { return b }
        if pool == nil {
            CVPixelBufferPoolCreate(nil, nil, [kCVPixelBufferWidthKey: CVPixelBufferGetWidth(b), kCVPixelBufferHeightKey: CVPixelBufferGetHeight(b),
                kCVPixelBufferPixelFormatTypeKey: CVPixelBufferGetPixelFormatType(b), kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &pool)
        }
        var o: CVPixelBuffer?
        guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &o) == 0, let o else { return b }
        CVBufferPropagateAttachments(b, o)
        CVPixelBufferLockBaseAddress(b, .readOnly); CVPixelBufferLockBaseAddress(o, [])
        defer { CVPixelBufferUnlockBaseAddress(b, .readOnly); CVPixelBufferUnlockBaseAddress(o, []) }
        for plane in 0..<2 {
            guard let s = CVPixelBufferGetBaseAddressOfPlane(b, plane), let d = CVPixelBufferGetBaseAddressOfPlane(o, plane) else { return b }
            let sr = CVPixelBufferGetBytesPerRowOfPlane(b, plane), dr = CVPixelBufferGetBytesPerRowOfPlane(o, plane)
            let w = min(sr, dr), h = CVPixelBufferGetHeightOfPlane(b, plane)
            let table: [UInt8]? = plane == 0 ? (mode == 1 ? nil : mode == 2 ? levels : greens) : mode == 2 ? chroma : nil
            for y in 0..<h {
                let from = s + y * sr, to = d + y * dr
                if let table {
                    let f = from.assumingMemoryBound(to: UInt8.self), t = to.assumingMemoryBound(to: UInt8.self)
                    table.withUnsafeBufferPointer { p in for x in 0..<w { t[x] = p[Int(f[x])] } }
                } else if plane == 0 { memcpy(to, from, w) }
                else if mode == 1 { memset(to, 128, w) }
                else { let t = to.assumingMemoryBound(to: UInt8.self); for x in 0..<w { t[x] = x & 1 == 0 ? 92 : 116 } }      // Cb, Cr of the greens
            }
        }
        return o
    }
}
/// The rate a phone gets: as fast as the picture changes until its answers take clearly longer than
/// they can, which means frames are queueing (a slow link or a busy phone) and touches lag. Then the
/// rate steps down, and after a quiet while up again; a step that fails waits longer the next time.
final class Pace: @unchecked Sendable {
    private let l = NSLock()
    private struct Step { let fps: Double, bitrate: Int }
    private var steps: [Step] = []
    private var at = 0, trips: [Double] = [], second = Date(), bad = 0, patience = 5.0, trouble = Date(), best = Double.infinity
    private var overCable = false, chosenBitrate = 0, chosenFps = fps, adapting = true
    init() { plan() }
    private func plan() {
        let top = chosenBitrate > 0 ? chosenBitrate : overCable ? cableBitrate : wirelessBitrate, most = Double(min(chosenFps, fps))
        steps = [Step(fps: most, bitrate: top)]
        if adapting {
            steps.append(Step(fps: most, bitrate: top * 6 / 10))
            for f in [45.0, 30.0] where f < most { steps.append(Step(fps: f, bitrate: top * 5 / 10)) }
        }
        at = 0; bad = 0
    }
    /// The cable has room for more.
    func cable() { l.lock(); defer { l.unlock() }; overCable = true; plan() }
    /// The app's Video settings; bitrate 0 is automatic.
    func tune(bitrate: Int, fps wanted: Int, adapt: Bool) {
        l.lock(); defer { l.unlock() }
        chosenBitrate = bitrate; chosenFps = wanted; adapting = adapt; plan()
        print(String(format: "[pace] from the app: %.1f Mbit/s%@, at most %d a second, %@", Double(steps[0].bitrate) / 1e6, bitrate == 0 ? " (automatic)" : "", min(wanted, fps), adapt ? "adapting" : "fixed"))
    }
    /// Seconds between frames.
    var interval: Double { l.lock(); defer { l.unlock() }; return steps[at].fps >= Double(fps) ? 0 : 1 / steps[at].fps }
    /// The encoder counts on the full rate, so fewer frames may each be larger.
    var bitrate: Int { l.lock(); defer { l.unlock() }; return Int(Double(steps[at].bitrate) * Double(fps) / min(Double(fps), steps[at].fps)) }
    func answered(_ ms: Double) {
        l.lock(); defer { l.unlock() }
        trips.append(ms)
        guard -second.timeIntervalSinceNow >= 1 else { return }
        let many = trips.count >= 15, middle = trips.sorted()[trips.count / 2]     // too few: a still screen says nothing
        second = Date(); trips = []
        guard many else { return }
        best = min(best, middle)
        if middle > best + 50 { bad += 1; trouble = Date() } else { bad = 0 }
        let quiet = -trouble.timeIntervalSinceNow
        if bad >= 3, at + 1 < steps.count {
            at += 1; bad = 0; patience = min(patience * 2, 120)
            print(String(format: "[pace] answers take %.0f ms (%.0f at best): down to %.0f a second at %.1f Mbit/s", middle, best, steps[at].fps, Double(steps[at].bitrate) / 1e6))
        } else if at == 0, quiet >= 60 { patience = 5
        } else if quiet >= patience, at > 0 {
            at -= 1; trouble = Date()
            print(String(format: "[pace] up to %.0f a second at %.1f Mbit/s", steps[at].fps, Double(steps[at].bitrate) / 1e6))
        }
    }
}

final class NativeClient: @unchecked Sendable {
    private let pace = Pace()
    let fd: Int32
    private let credit = DispatchSemaphore(value: 0)   // frames in flight (3 rides out Wi-Fi jitter)
    private let lock = NSLock()
    private var open = true, wantKey = true, sharpen = true, look = 0
    private var onTheWay: [Date] = []          // when each unanswered frame was sent
    private var lastSent = Date.distantPast
    init(_ fd: Int32) { self.fd = fd; credit.signal(); credit.signal(); credit.signal() }
    private func flag2(_ f: () -> Int) -> Int { lock.lock(); defer { lock.unlock() }; return f() }
    private func flag(_ f: () -> Bool) -> Bool { lock.lock(); defer { lock.unlock() }; return f() }
    private let writing = NSLock()
    private let audioQueue = DispatchQueue(label: "i4.audio.send", qos: .userInteractive)
    private var audioPending = 0, audioID: Int?, hapticID: Int?, brightnessID: Int?, sleepID: Int?, micID: Int?, flashID: Int?, nearID: Int?, cameraID: Int?, exitID: Int?, sensorsID: Int?
    /// Sound goes out between frames; when the network falls behind it is dropped, not queued.
    private func playSound() {
        guard audioID == nil else { return }
        if let vphone = device as? VPhoneDevice {
            let tell: @Sendable (UInt8) -> Void = { [weak self] v in
                self?.audioQueue.async { if let self, self.flag({ self.open }) { _ = self.send(6, Data([v])) } }
            }
            sleepID = vphone.sleeping.add(tell)
            if screenOff.value { tell(1) }
            Task.detached { await vphone.wake() }
            flashID = vphone.flashlight.add { [weak self] v in
                self?.audioQueue.async { if let self, self.flag({ self.open }) { _ = self.send(8, Data([v])) } }
            }
            brightnessID = vphone.brightness.add { [weak self] v in
                self?.audioQueue.async { if let self, self.flag({ self.open }) { _ = self.send(5, Data([v])) } }
            }
        }
        micID = mic.add(micPort) { [weak self] on in
            self?.audioQueue.async { if let self, self.flag({ self.open }) { _ = self.send(7, Data([on ? 1 : 0])) } }
        }
        nearID = haptics.addProximity { [weak self] on in
            self?.audioQueue.async { if let self, self.flag({ self.open }) { _ = self.send(9, Data([on ? 1 : 0])) } }
        }
        sensorsID = haptics.addSensors { [weak self] which in
            self?.audioQueue.async { if let self, self.flag({ self.open }) { _ = self.send(13, Data([which])) } }
        }
        exitID = haptics.addExit { [weak self] which in
            self?.audioQueue.async { if let self, self.flag({ self.open }) { _ = self.send(12, Data([which])) } }
        }
        camera.start(cameraPort)
        cameraID = haptics.addCamera { [weak self] which in
            self?.audioQueue.async { if let self, self.flag({ self.open }) { _ = self.send(10, Data([which & 15, which >> 4])) } }
        }
        hapticID = haptics.add { [weak self] ms in
            self?.audioQueue.async { if let self, self.flag({ self.open }) { _ = self.send(4, Data([ms])) } }
        }
        audioID = audioTap.add { [weak self] rate, pcm in
            guard let self else { return }
            guard self.flag({ guard self.open, self.audioPending < 48 else { return false }; self.audioPending += 1; return true }) else { return }
            self.audioQueue.async {
                if rate != self.soundRate { self.flushSound(); self.soundRate = rate }
                self.sound.append(pcm)
                // The tap delivers every 6 ms. Over Wi-Fi that was some 170 tiny packets a second,
                // crowding out the video: send 40 ms at a time there. The cable takes them as they come.
                if !self.wifi || self.sound.count >= Int(rate) * 4 / 25 { self.flushSound() }
                else {
                    let mine = self.sent
                    self.audioQueue.asyncAfter(deadline: .now() + 0.05) { if self.sent == mine { self.flushSound() } }   // the end of a sound
                }
                _ = self.flag { self.audioPending -= 1; return true }
            }
        }
    }
    private var sound = Data(), soundRate: UInt32 = 0, sent = 0, wifi = false     // the sound ones on audioQueue
    private func flushSound() {
        guard !sound.isEmpty else { return }
        var d = Data([UInt8(truncatingIfNeeded: soundRate >> 24), UInt8(truncatingIfNeeded: soundRate >> 16), UInt8(truncatingIfNeeded: soundRate >> 8), UInt8(truncatingIfNeeded: soundRate)])
        d.append(sound)
        sound.removeAll(keepingCapacity: true); sent += 1
        if flag({ open }) { _ = send(3, d) }
    }
    private func send(_ type: UInt8, _ d: Data) -> Bool {
        writing.lock(); defer { writing.unlock() }
        let n = d.count + 1
        return writeAll(fd, Data([UInt8(truncatingIfNeeded: n >> 24), UInt8(truncatingIfNeeded: n >> 16), UInt8(truncatingIfNeeded: n >> 8), UInt8(truncatingIfNeeded: n), type]) + d)
    }
    private func sendFrames() {
        guard let encoder = Encoder(bitrate: pace.bitrate) else { print("[app] no encoder"); return }
        var seq = 0, last: CVPixelBuffer?, count = 0, bytes = 0, t = Date()
        let looks = Look()
        var refined = 8                          // nothing to refine yet
        var moving = 0.0, moved = 0, sentAt = Date.distantPast      // the rate while the picture changes
        while flag({ open }) {
            let waiting = Date()
            if credit.wait(timeout: .now() + 1) != .success { continue }
            timings.since("app-wait", waiting)       // how long the phone held the stream up
            var sent = false
            while !sent, flag({ open }) {
                var b: CVPixelBuffer?
                let rest = pace.interval - 0.004 + sentAt.timeIntervalSinceNow      // reduced rate: wait, then take the newest
                if rest > 0, rest < 0.1 { Thread.sleep(forTimeInterval: rest) }
                var refining = false
                if let f = raw.next(after: seq, timeout: refined > 0 && refined < 8 ? 0.04 : 0.1) { b = f.0; seq = f.1; last = f.0; refined = 0 }
                else if flag({ wantKey }) { b = last }        // a still screen
                // The screen stopped: the last frame was made in a hurry. Send it again a few times, each
                // time with what the encoder can still improve (small, and nothing else is waiting).
                else if refined < 8, last != nil, flag({ sharpen }) { b = last; refined += 1; refining = true }
                guard let b else { continue }
                let key = flag { let k = wantKey; wantKey = false; return k }
                encoder.set(bitrate: pace.bitrate)
                let te = Date()
                guard let e = encoder.encode(looks.apply(b, flag2 { look }), key: key) else { continue }
                timings.since("app-encode", te)
                if let c = e.config, !send(1, c) { return }
                _ = flag { lastSent = Date(); onTheWay.append(lastSent); return true }
                if !send(2, Data([e.isKey ? 1 : 0]) + e.frame) { return }
                sent = true; count += 1; bytes += e.frame.count
                let gap = -sentAt.timeIntervalSinceNow
                if gap < 0.06, !refining { moving += gap; moved += 1 }           // slower than 16 a second: a still screen
                sentAt = Date()
            }
            let dt = Date().timeIntervalSince(t)
            if dt > 5 { print(String(format: "[app] %.1f fps (%.1f moving, %.1f s of it), %.1f KB/frame", Double(count) / dt, moving > 0 ? Double(moved) / moving : 0, moving, Double(bytes) / Double(max(count, 1)) / 1000) + "; " + timings.report()); count = 0; bytes = 0; moving = 0; moved = 0; t = Date() }
        }
    }
    func run() {
        var buffer = [UInt8]()
        func line() -> String? {
            while true {
                if let i = buffer.firstIndex(of: 10) { let l = String(decoding: buffer[..<i], as: UTF8.self); buffer.removeSubrange(...i); return l }
                if buffer.count > 4_000_000 { return nil }      // a camera still is one long line
                var chunk = [UInt8](repeating: 0, count: 16384)
                let n = recv(fd, &chunk, chunk.count, 0)
                if n <= 0 { return nil }
                buffer += chunk[0..<n]
            }
        }
        var photo = Data()
        func bytes(_ n: Int) -> Bool {              // the next n bytes, as they are, to the end of `photo`
            while buffer.count < n {
                var chunk = [UInt8](repeating: 0, count: 65536)
                let r = recv(fd, &chunk, chunk.count, 0)
                if r <= 0 { return false }
                buffer += chunk[0..<r]
            }
            photo.append(contentsOf: buffer[..<n]); buffer.removeSubrange(..<n)
            return true
        }
        guard let hello = line(), hello.hasPrefix("k "), same(String(hello.dropFirst(2)), clientKey) else { print("[app] refused: wrong key"); return }
        print("[app] connected")
        viewers.change(app: 1); defer { viewers.change(app: -1) }
        var tv = timeval(tv_sec: 30, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        let done = DispatchGroup(); done.enter()
        let sender = Thread { self.sendFrames(); shutdown(self.fd, SHUT_RDWR); done.leave() }
        sender.qualityOfService = .userInteractive
        sender.start()
        var kind = sockaddr(), kindSize = socklen_t(MemoryLayout<sockaddr>.size)
        let overCable = getpeername(fd, &kind, &kindSize) == 0 && kind.sa_family != sa_family_t(AF_INET) && kind.sa_family != sa_family_t(AF_INET6)
        if overCable { pace.cable() }
        audioQueue.async { _ = self.send(14, Data([1])) }            // photos may come as bytes
        if overCable, let profile = vpnProfile() { audioQueue.async { if self.send(11, profile) { print("[vpn] profile sent to the phone over USB") } } }
        if keepAwake(fd, quiet: { [weak self] in self?.flag { -(self?.lastSent ?? .distantPast).timeIntervalSinceNow > 0.013 } ?? true }, while: { [weak self] in self?.flag { self?.open ?? false } ?? false }) {
            // Wi-Fi delays come in bursts. With three frames on the way a single late reply stops the
            // stream; the link has room (16 Mbit/s measured, a few used), so keep more in flight.
            for _ in 0..<5 { credit.signal() }
            audioQueue.async { self.wifi = true }
            print("[app] over Wi-Fi: eight frames in flight")
        }
        let input = Input()
        var still = ""                           // a photo on its way, in pieces
        while let l = line() {
            if l == "a" {
                lock.lock(); let sentAt = onTheWay.isEmpty ? nil : onTheWay.removeFirst(); lock.unlock()
                if let sentAt { let ms = -sentAt.timeIntervalSinceNow * 1000; timings.spread("app-roundtrip", ms); pace.answered(ms) }      // send to the phone's answer
                credit.signal()
            }
            else if l == "i" { _ = flag { wantKey = true; return true } }
            else if l == "s" { playSound() }
            else if l.hasPrefix("y ") {          // Video settings: tenths of Mbit/s (0 automatic), fps, adapt, sharpen, colours
                let v = l.dropFirst(2).split(separator: " ").compactMap { Int($0) }
                if v.count >= 4, (0...200).contains(v[0]), (10...60).contains(v[1]) {
                    pace.tune(bitrate: v[0] * 100_000, fps: v[1], adapt: v[2] != 0)
                    _ = flag { sharpen = v[3] != 0; let k = v.count > 4 ? v[4] : 0; if k != look { wantKey = true }; look = k; return true }
                }
            }
            else if l.hasPrefix("l ") {          // the phone's own measurements
                let t = DateFormatter(); t.dateFormat = "HH:mm:ss"
                print("[phone] \(t.string(from: Date())) \(l.dropFirst(2).prefix(240))")
            }
            else if l.hasPrefix("q "), l.count > 3 { if still.utf8.count < 8_000_000 { still += l.dropFirst(2) } }   // "q 0"/"q 1" is the ring switch, not a photo piece
            else if l.hasPrefix("Q ") {           // the same as bytes: "Q <n>", then n of them
                guard let n = Int(l.dropFirst(2)), n > 0, n <= 1 << 20, photo.count < 8_000_000, bytes(n) else { break }
            }
            else if l == "p" {                    // the whole still has arrived: size it for the virtual camera
                let t = Date()
                if let full = photo.isEmpty ? Data(base64Encoded: still) : photo, let jpeg = fitStill(full) {
                    if let whole = wholeStill(full) { camera.feed(whole, whole: true) }
                    camera.feed(jpeg, still: true)
                    print("[camera] still sized in \(Int(-t.timeIntervalSinceNow * 1000)) ms")
                }
                still = ""; photo = Data()
            }
            else if l.hasPrefix("j ") { if let jpeg = Data(base64Encoded: String(l.dropFirst(2))) { camera.feed(jpeg) } }
            else if l.hasPrefix("m ") { if let pcm = Data(base64Encoded: String(l.dropFirst(2))) { mic.feed(pcm) } }
            else { input.line(l) }
        }
        _ = flag { open = false; return true }
        shutdown(fd, SHUT_RDWR); credit.signal(); done.wait()
        if let micID { mic.remove(micID) }
        if let audioID { audioTap.remove(audioID) }
        if let hapticID { haptics.remove(hapticID) }
        if let nearID { haptics.removeProximity(nearID) }
        if let exitID { haptics.removeExit(exitID) }
        if let sensorsID { haptics.removeSensors(sensorsID) }
        if let cameraID { haptics.removeCamera(cameraID) }
        if let flashID, let vphone = device as? VPhoneDevice { vphone.flashlight.remove(flashID) }
        if let brightnessID, let vphone = device as? VPhoneDevice { vphone.brightness.remove(brightnessID) }
        if let sleepID, let vphone = device as? VPhoneDevice { vphone.sleeping.remove(sleepID) }
        audioQueue.sync {}                       // nothing may write to a closed descriptor
        input.release()
        print("[app] gone")
    }
}

func listenSocket(_ port: UInt16) -> Int32 {
    let lfd = socket(AF_INET, SOCK_STREAM, 0)
    var yes: Int32 = 1
    setsockopt(lfd, SOL_SOCKET, SO_REUSEADDR, &yes, 4)
    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET); addr.sin_port = port.bigEndian
    guard inet_pton(AF_INET, listenAddress, &addr.sin_addr) == 1 else { die("bad --listen") }
    let ok = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(lfd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    guard ok == 0, listen(lfd, 8) == 0 else { die("cannot listen on \(port): \(String(cString: strerror(errno)))") }
    return lfd
}

// MARK: - Main

let device: Device
if CommandLine.arguments.contains("--test") { device = TestDevice() }
else if let h = option("--vphone") {
    guard let t = ProcessInfo.processInfo.environment["VPHONE_API_TOKEN"], !t.isEmpty else { die("set VPHONE_API_TOKEN") }
    device = VPhoneDevice(host: h, token: t)
} else { die("usage: i4bridge --test | --vphone host:port [--listen addr] [--port n] [--quality q] [--fps n] [--root dir] [--sleep-after seconds]") }

let lfd = listenSocket(port)
let nativeFD = listenSocket(appPort)
Thread.detachNewThread {
    while true {
        let fd = accept(nativeFD, nil, nil)
        if fd < 0 { continue }
        Thread.detachNewThread {
            defer { close(fd) }
            var one: Int32 = 1
            setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, 4)
            var tv = timeval(tv_sec: 10, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            NativeClient(fd).run()
        }
    }
}
// Over the cable the app waits and the bridge calls; the rest of the protocol is the same.
if !CommandLine.arguments.contains("--no-usb") { Thread.detachNewThread {
    while true {
        if let fd = USB.connect(port: 8101) {
            var tv = timeval(tv_sec: 10, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            print("[usb] iPhone connected")
            NativeClient(fd).run()
            close(fd)
        }
        Thread.sleep(forTimeInterval: 2)
    }
} }
device.start()
print("[bridge] http://\(listenAddress):\(port)/?k=<key in .client-key>")
while true {
    let fd = accept(lfd, nil, nil)
    if fd >= 0 { Thread.detachNewThread { serve(fd) } }
}
