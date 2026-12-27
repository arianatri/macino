//
//  MirrorEngine.swift — glues capture, streaming and DLNA control together.
//
//  MirrorCast for macOS · Powered by Greenstein.Design
//

import Foundation
import CoreGraphics
import ScreenCaptureKit

enum MirrorState {
    case idle
    case preparing(String)
    case mirroring(String)
    case failed(String)
}

final class MirrorEngine {

    static let streamPort: UInt16 = 8790

    private(set) var state: MirrorState = .idle {
        didSet {
            let update = state
            DispatchQueue.main.async { self.onState?(update) }
        }
    }
    var onState: ((MirrorState) -> Void)?
    var onLog: ((String) -> Void)?

    private var hub: StreamHub?
    private var server: HTTPStreamServer?
    private var transport: AVTransport?
    private var watchdog: DispatchSourceTimer?
    private var streamURL: String = ""
    private var profile: MirrorProfile = .all[0]
    private var stoppedByUser = false
    private var mediaCapture: ScreenMediaCapture?
    private let lifecycle = NSRecursiveLock()
    private var session = UUID()

    private func isCurrent(_ id: UUID) -> Bool {
        lifecycle.lock(); defer { lifecycle.unlock() }
        return session == id && !stoppedByUser
    }

    var isRunning: Bool {
        if case .idle = state { return false }
        if case .failed = state { return false }
        return true
    }

    // MARK: - Environment

    /// ffmpeg is not bundled (licensing); we locate a user-installed copy.
    static func findFFmpeg() -> URL? {
        let candidates = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg",
                          "/opt/local/bin/ffmpeg", "/usr/bin/ffmpeg"]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    /// Raw output of `ffmpeg -f avfoundation -list_devices true -i ""`.
    static func deviceListing() -> String {
        guard let ffmpeg = findFFmpeg() else { return "" }
        let proc = Process()
        proc.executableURL = ffmpeg
        proc.arguments = ["-f", "avfoundation", "-list_devices", "true", "-i", ""]
        let pipe = Pipe()
        proc.standardError = pipe
        proc.standardOutput = FileHandle.nullDevice
        do { try proc.run() } catch { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    static func screenIndex(from listing: String) -> String {
        rxFirst(listing, #"\[(\d+)\]\s+Capture screen 0"#) ?? "0"
    }

    private static func localAddress(towards host: String) -> String {
        var destination = in_addr()
        guard inet_pton(AF_INET, host, &destination) == 1 else { return "127.0.0.1" }
        // Advertise an address on the TV's physical subnet even when a VPN
        // supplies the default route. The VPN can still block LAN traffic.
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&interfaces) == 0 {
            defer { freeifaddrs(interfaces) }
            var cursor = interfaces
            while let entry = cursor {
                let item = entry.pointee
                defer { cursor = item.ifa_next }
                let flags = Int32(bitPattern: item.ifa_flags)
                guard let address = item.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                      let mask = item.ifa_netmask, flags & IFF_UP != 0,
                      flags & (IFF_LOOPBACK | IFF_POINTOPOINT) == 0 else { continue }
                let ip = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr
                let netmask = UnsafeRawPointer(mask).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr
                if netmask.s_addr != 0 && (ip.s_addr & netmask.s_addr) == (destination.s_addr & netmask.s_addr) {
                    return String(cString: inet_ntoa(ip))
                }
            }
        }
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        defer { if fd >= 0 { close(fd) } }
        guard fd >= 0 else { return "127.0.0.1" }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(9).bigEndian
        addr.sin_addr.s_addr = inet_addr(host)
        let ok = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard ok == 0 else { return "127.0.0.1" }
        var local = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let got = withUnsafeMutablePointer(to: &local) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getsockname(fd, sa, &len)
            }
        }
        guard got == 0 else { return "127.0.0.1" }
        // A tunnel address is not reachable by the TV on the local network.
        var list: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&list) == 0 {
            defer { freeifaddrs(list) }
            var cursor = list
            while let entry = cursor {
                let item = entry.pointee
                defer { cursor = item.ifa_next }
                guard let address = item.ifa_addr, address.pointee.sa_family == UInt8(AF_INET) else { continue }
                let ip = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr
                let flags = Int32(bitPattern: item.ifa_flags)
                if ip.s_addr == local.sin_addr.s_addr && flags & (IFF_LOOPBACK | IFF_POINTOPOINT) == 0 {
                    return String(cString: inet_ntoa(ip))
                }
            }
        }
        return "127.0.0.1"
    }

    // MARK: - Control

    func start(device: DLNADevice, profile: MirrorProfile, captureAudio: Bool, filter: SCContentFilter, frameRate: MirrorFrameRate = .fps25) {
        lifecycle.lock()
        defer { lifecycle.unlock() }
        guard !isRunning else { return }
        let id = UUID(); session = id
        stoppedByUser = false
        self.profile = profile
        state = .preparing("Starting the stream…")

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            guard self.isCurrent(id) else { return }
            guard let ffmpeg = Self.findFFmpeg() else {
                self.fail("FFmpeg isn't installed. Install it with Homebrew, then reopen macino.", session: id)
                return
            }
            let described = device.controlURL == nil ? SSDP.describe(device) : device
            guard described.controlURL != nil else {
                self.fail(described.descriptionError ?? "\(described.name) didn't provide a DLNA playback service.", session: id)
                return
            }
            self.lifecycle.lock()
            guard self.isCurrent(id) else { self.lifecycle.unlock(); return }
            let transport = AVTransport(device: described)
            self.transport = transport

            let videoFIFO = FileManager.default.temporaryDirectory.appendingPathComponent("macino-video-\(UUID().uuidString).bgra")
            let fifo = captureAudio ? FileManager.default.temporaryDirectory.appendingPathComponent("macino-audio-\(UUID().uuidString).pcm") : nil

            let hub = StreamHub(ffmpeg: ffmpeg,
                                arguments: profile.ffmpegArguments(videoFIFOPath: videoFIFO.path, audioFIFOPath: fifo?.path, frameRate: frameRate))
            hub.onEncoderFailure = { [weak self] message in
                self?.fail(message, session: id)
            }
            self.hub = hub
            let capture = ScreenMediaCapture(videoFIFO: videoFIFO, audioFIFO: fifo, displayID: CGMainDisplayID(), filter: filter, frameRate: frameRate)
            capture.onFailure = { [weak self] message in self?.fail(message, session: id) }
            self.mediaCapture = capture
            capture.start()
            guard self.isCurrent(id) else { self.lifecycle.unlock(); return }
            hub.start()

            let server = HTTPStreamServer(port: Self.streamPort, hub: hub)
            server.expectedClientIP = described.ip
            server.mime = profile.mime
            server.dlnaFlags = profile.dlnaFlags
            server.onLog = { [weak self] in self?.onLog?($0) }
            do {
                try server.start()
            } catch {
                self.fail(error.localizedDescription, session: id)
                self.lifecycle.unlock()
                return
            }
            self.server = server

            // Wait for real encoded data before asking the TV to open the URL.
            self.state = .preparing("Getting the stream ready for your TV…")
            self.lifecycle.unlock()
            let ready = hub.waitForBuffer(bytes: 256 * 1024, timeout: 30)
            guard self.isCurrent(id) else { return }
            guard ready else {
                self.fail("The Mac's video stream didn't start. Check Screen Recording access for macino, then try again.", session: id)
                return
            }

            let ip = Self.localAddress(towards: described.ip)
            guard ip != "127.0.0.1" else {
                self.fail("macino couldn't find a local network address for your TV. Check Wi-Fi and try again with your VPN disconnected.", session: id)
                return
            }
            self.streamURL = "http://\(ip):\(Self.streamPort)/screen.\(profile.fileExtension)"
            self.onLog?("Stream URL: \(self.streamURL)")

            do {
                try self.push()
            } catch {
                self.fail(error.localizedDescription, session: id)
                return
            }
            guard self.isCurrent(id) else { return }
            self.state = .preparing("Waiting for your TV to receive the stream…")
            let deadline = Date().addingTimeInterval(25)
            var confirmed = false
            while Date() < deadline && self.isCurrent(id) {
                if server.hasDeliveredStream, transport.transportState() == "PLAYING" {
                    confirmed = true
                    break
                }
                Thread.sleep(forTimeInterval: 1)
            }
            guard self.isCurrent(id) else { return }
            guard confirmed else {
                let message = server.hasDeliveredStream
                    ? "The TV received data but didn't confirm playback. Try a different video format."
                    : "The TV didn't receive the stream. Check the local network connection and try again."
                self.fail(message, session: id)
                return
            }
            self.lifecycle.lock()
            defer { self.lifecycle.unlock() }
            guard self.isCurrent(id) else { return }
            self.state = .mirroring(described.name)
            self.startWatchdog(session: id)
        }
    }

    func stop() {
        lifecycle.lock()
        defer { lifecycle.unlock() }
        stoppedByUser = true
        let currentTransport = transport
        teardown()
        state = .idle
        if let currentTransport { DispatchQueue.global(qos: .utility).async { currentTransport.stop() } }
    }

    private func fail(_ message: String, session id: UUID) {
        lifecycle.lock(); defer { lifecycle.unlock() }
        guard isCurrent(id) else { return }
        stoppedByUser = true
        let currentTransport = transport
        teardown()
        state = .failed(message)
        if let currentTransport { DispatchQueue.global(qos: .utility).async { currentTransport.stop() } }
    }

    /// Starts capture + HTTP server without pushing to a TV. Used to verify the
    /// local half of the pipeline:
    ///   MIRRORCAST_SELFTEST=1 open -a MirrorCast
    ///   curl -r 0-2000000 http://localhost:8790/screen.mpg -o probe.mpg
    func startSelfTest(profile: MirrorProfile, captureAudio: Bool) {
        lifecycle.lock(); defer { lifecycle.unlock() }
        guard !isRunning, let ffmpeg = Self.findFFmpeg() else {
            state = .failed("FFmpeg isn't installed, so the stream check can't start.")
            return
        }
        self.profile = profile
        stoppedByUser = false
        session = UUID()
        let id = session
        let videoFIFO = FileManager.default.temporaryDirectory.appendingPathComponent("macino-video-\(UUID().uuidString).bgra")
        let hub = StreamHub(ffmpeg: ffmpeg,
                            arguments: profile.ffmpegArguments(
                                videoFIFOPath: videoFIFO.path,
                                audioFIFOPath: nil))
        hub.onEncoderFailure = { [weak self] in self?.fail($0, session: id) }
        self.hub = hub
        let capture = ScreenMediaCapture(videoFIFO: videoFIFO, audioFIFO: nil, displayID: CGMainDisplayID())
        capture.onFailure = { [weak self] in self?.fail($0, session: id) }
        self.mediaCapture = capture
        capture.start()
        guard isCurrent(id) else { return }
        hub.start()
        let server = HTTPStreamServer(port: Self.streamPort, hub: hub)
        server.mime = profile.mime
        server.dlnaFlags = profile.dlnaFlags
        self.server = server
        do { try server.start() } catch {
            fail(error.localizedDescription, session: id); return
        }
        state = .preparing("Stream check ready on port \(Self.streamPort).")
    }

    private func push() throws {
        guard let transport else { return }
        server?.resetSession()
        try transport.play(url: streamURL,
                           title: "Mac screen",
                           mime: profile.mime,
                           dlnaFlags: profile.dlnaFlags,
                           size: HTTPStreamServer.fakeSize,
                           duration: HTTPStreamServer.fakeDuration)
    }

    private func teardown() {
        watchdog?.cancel(); watchdog = nil
        let capture = mediaCapture; mediaCapture = nil
        let streamServer = server; server = nil
        let streamHub = hub; hub = nil
        transport = nil; streamURL = ""

        // Wait off the UI thread until capture, sockets and the encoder have drained.
        let cleanup = DispatchGroup()
        if let capture {
            cleanup.enter()
            capture.stop { cleanup.leave() }
        }
        if let streamServer {
            cleanup.enter()
            streamServer.stop { cleanup.leave() }
        }
        if let streamHub {
            cleanup.enter()
            streamHub.stop { cleanup.leave() }
        }
        cleanup.notify(queue: .global(qos: .utility)) {
            // Return unused malloc pages after the media buffers have been released.
            _ = malloc_zone_pressure_relief(nil, 0)
        }
    }

    /// Re-pushes if the TV drops the session (it does so after seeking, after
    /// the advertised duration, or when it briefly loses the stream).
    private func startWatchdog(session id: UUID) {
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + 5, repeating: 5)
        var failures = 0
        timer.setEventHandler { [weak self] in
            guard let self, self.isCurrent(id), let transport = self.transport else { return }
            let current = transport.transportState() ?? "?"
            let lastDelivery = self.server?.lastStreamDelivery
            let streamIsActive = lastDelivery.map { Date().timeIntervalSince($0) < 15 } ?? false
            switch current {
            case "PLAYING" where streamIsActive:
                failures = 0
            case "PLAYING", "STOPPED", "NO_MEDIA_PRESENT", "?":
                failures += 1
                if failures >= 3 {
                    self.fail("The TV stopped receiving the stream. Check the network or try a different video format.", session: id)
                    return
                }
                self.onLog?("The TV stopped playback. Trying to reconnect…")
                do { try self.push() } catch { self.fail(error.localizedDescription, session: id) }
            default:
                break
            }
        }
        timer.resume()
        watchdog = timer
    }
}
