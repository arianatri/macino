import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Darwin
import ScreenCaptureKit

/// Captures the main display and its system audio in one ScreenCaptureKit stream.
/// Both raw inputs advance on the selected video clock at 48 kHz audio.
final class ScreenMediaCapture: NSObject, SCStreamOutput, SCStreamDelegate {
    static let width = 1280
    static let height = 720
    private let video: MediaFIFO
    private let audio: MediaFIFO?
    private let displayID: CGDirectDisplayID
    private let frameRate: MirrorFrameRate
    private let selectedFilter: SCContentFilter?
    private let queue = DispatchQueue(label: "macino.tv.media", qos: .userInitiated)
    private let lock = NSLock()
    private let stopGroup = DispatchGroup()
    private var stopped = false
    private var stream: SCStream?
    private var timer: DispatchSourceTimer?
    private var frame: Data?
    private var frames: [(position: Int64, data: Data)] = []
    private var origin: CMTime?
    private var audioPosition: Int64 = 0
    private var tickPosition: Int64 = 0
    private var pcm = Data()
    private var pendingAudio = Data()
    private var converter: AVAudioConverter?
    private var inputFormat: AVAudioFormat?
    private let outputFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000,
                                             channels: 2, interleaved: true)!
    var onFailure: ((String) -> Void)?

    init(videoFIFO: URL, audioFIFO: URL?, displayID: CGDirectDisplayID, filter: SCContentFilter? = nil, frameRate: MirrorFrameRate = .fps25) {
        video = MediaFIFO(url: videoFIFO)
        audio = audioFIFO.map { MediaFIFO(url: $0) }
        self.displayID = displayID
        self.frameRate = frameRate
        self.selectedFilter = filter
    }

    func start() {
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        stopGroup.enter()
        lock.unlock()
        _ = signal(SIGPIPE, SIG_IGN)
        guard video.prepare(), audio?.prepare() ?? true else {
            stop(); stopGroup.leave()
            onFailure?("macino couldn't prepare the media stream."); return
        }
        video.onFailure = { [weak self] in self?.fail($0) }
        audio?.onFailure = { [weak self] in self?.fail($0) }
        video.connect(); audio?.connect()
        // Include startup in shutdown so a late start cannot outlive cleanup.
        Task { [self] in
            if !isStopped { await capture() }
            stopGroup.leave()
        }
    }

    private func capture() async {
        do {
            let filter: SCContentFilter
            if let selectedFilter {
                filter = selectedFilter
            } else {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
                    fail("The selected display is unavailable. Choose another display and try again."); return
                }
                filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
            }
            let config = SCStreamConfiguration()
            config.width = Self.width; config.height = Self.height
            config.pixelFormat = kCVPixelFormatType_32BGRA
            config.minimumFrameInterval = CMTime(value: 1, timescale: Int32(frameRate.rawValue))
            config.showsCursor = true
            config.capturesAudio = audio != nil
            config.excludesCurrentProcessAudio = true
            config.sampleRate = 48_000; config.channelCount = 2
            let capture = SCStream(filter: filter, configuration: config, delegate: self)
            try capture.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            if audio != nil { try capture.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue) }
            guard install(capture) else { return }
            try await capture.startCapture()
            if isStopped { try? await capture.stopCapture() }
        } catch {
            fail("Screen capture couldn't start. Allow macino under System Settings → Privacy & Security → Screen Recording, then reopen macino.")
        }
    }

    private var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
    private func install(_ capture: SCStream) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !stopped else { return false }; stream = capture; return true
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard !isStopped, sample.isValid else { return }
        autoreleasepool {
            if type == .screen { receiveVideo(sample) }
            if type == .audio { receiveAudio(sample) }
        }
    }

    private func receiveVideo(_ sample: CMSampleBuffer) {
        guard let pixel = sample.imageBuffer, CVPixelBufferGetWidth(pixel) == Self.width,
              CVPixelBufferGetHeight(pixel) == Self.height,
              CVPixelBufferGetPixelFormatType(pixel) == kCVPixelFormatType_32BGRA else { return }
        CVPixelBufferLockBaseAddress(pixel, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixel, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixel) else { return }
        let stride = CVPixelBufferGetBytesPerRow(pixel), row = Self.width * 4
        var data = Data(count: row * Self.height)
        data.withUnsafeMutableBytes { dest in
            guard let ptr = dest.baseAddress else { return }
            for y in 0..<Self.height { memcpy(ptr.advanced(by: y * row), base.advanced(by: y * stride), row) }
        }
        let timestamp = CMSampleBufferGetPresentationTimeStamp(sample)
        guard timestamp.isValid else { return }
        if timer == nil {
            origin = timestamp
            frame = data
            let source = DispatchSource.makeTimerSource(queue: queue)
            // Give both capture outputs time to arrive before playing their timestamps.
            source.schedule(deadline: .now() + .milliseconds(240), repeating: .nanoseconds(frameRate.intervalNanoseconds), leeway: .milliseconds(2))
            source.setEventHandler { [weak self] in self?.tick() }
            timer = source; source.resume()
            return
        }
        if let origin {
            let position = CMTimeConvertScale(CMTimeSubtract(timestamp, origin), timescale: 48_000,
                                              method: .roundHalfAwayFromZero).value
            frames.append((position, data))
            if frames.count > 12 { frames.removeFirst(frames.count - 12) }
        }
    }

    private func receiveAudio(_ sample: CMSampleBuffer) {
        guard let origin, let description = sample.formatDescription?.audioStreamBasicDescription else { return }
        let timestamp = CMSampleBufferGetPresentationTimeStamp(sample)
        guard timestamp.isValid else { return }
        let relative = CMTimeSubtract(timestamp, origin)
        let position = CMTimeConvertScale(relative, timescale: 48_000, method: .roundHalfAwayFromZero).value
        do {
            try sample.withAudioBufferList { buffers, _ in
                var desc = description
                guard let input = AVAudioFormat(streamDescription: &desc),
                      let buffer = AVAudioPCMBuffer(pcmFormat: input, bufferListNoCopy: buffers.unsafePointer) else { return }
                if inputFormat != input { converter = AVAudioConverter(from: input, to: outputFormat); inputFormat = input }
                guard let converter, let out = AVAudioPCMBuffer(pcmFormat: outputFormat,
                    frameCapacity: AVAudioFrameCount(Double(buffer.frameLength) * 48_000 / input.sampleRate + 64)) else { return }
                var supplied = false, error: NSError?
                let result = converter.convert(to: out, error: &error) { _, status in
                    guard !supplied else { status.pointee = .noDataNow; return nil }
                    supplied = true; status.pointee = .haveData; return buffer
                }
                guard result != .error, out.frameLength > 0, let data = out.audioBufferList.pointee.mBuffers.mData else { return }
                var bytes = Data(bytes: data, count: Int(out.frameLength) * 4)
                let end = position + Int64(out.frameLength)
                guard end > tickPosition, position < tickPosition + 48_000 else { return }
                let start = max(position, tickPosition)
                if start > position { bytes.removeFirst(Int(start - position) * 4) }
                let bufferedEnd = tickPosition + Int64(pcm.count / 4)
                if start > bufferedEnd { pcm.append(Data(count: Int(start - bufferedEnd) * 4)) }
                let overlap = max(0, bufferedEnd - start)
                if overlap < Int64(bytes.count / 4) {
                    pcm.append(bytes.dropFirst(Int(overlap) * 4))
                }
                if pcm.count > 192_000 { pcm.removeLast(pcm.count - 192_000) }
            }
        } catch { fail("System audio could not be captured. Check Screen Recording access.") }
    }

    private func tick() {
        guard !isStopped, video.isConnected else { return }
        while let next = frames.first, next.position <= tickPosition {
            frame = next.data
            frames.removeFirst()
        }
        guard let frame else { return }
        video.send(frame)
        if let audio {
            let count = Int(frameRate.audioFramesPerTick) * 4
            let available = min(count, pcm.count)
            var data = Data(pcm.prefix(available))
            pcm.removeFirst(available)
            if available < count { data.append(Data(count: count - available)) }
            pendingAudio.append(data)
            if audio.isConnected {
                audio.send(pendingAudio)
                pendingAudio.removeAll(keepingCapacity: true)
            } else if pendingAudio.count > 384_000 {
                fail("FFmpeg couldn't open the audio stream. Try sharing again.")
                return
            }
        }
        tickPosition += frameRate.audioFramesPerTick
    }

    private func fail(_ message: String) { if !isStopped { onFailure?(message) } }
    func stream(_ stream: SCStream, didStopWithError error: Error) { fail("Screen capture stopped. Check Screen Recording access and try again.") }

    func stop(completion: @escaping () -> Void = {}) {
        lock.lock()
        if stopped {
            lock.unlock()
            stopGroup.notify(queue: .global(qos: .utility), execute: completion)
            return
        }
        stopped = true
        let capture = stream; stream = nil
        // Register every cleanup before another caller can observe the stopped state.
        stopGroup.enter(); stopGroup.enter()
        if audio != nil { stopGroup.enter() }
        if capture != nil { stopGroup.enter() }
        lock.unlock()
        queue.async { [self] in
            timer?.cancel(); timer = nil
            frame = nil; frames.removeAll(keepingCapacity: false)
            pcm = Data(); pendingAudio = Data()
            converter = nil; inputFormat = nil
            stopGroup.leave()
        }
        video.stop { [stopGroup] in stopGroup.leave() }
        audio?.stop { [stopGroup] in stopGroup.leave() }
        if let capture {
            Task { [stopGroup] in
                try? await capture.stopCapture()
                stopGroup.leave()
            }
        }
        stopGroup.notify(queue: .global(qos: .utility), execute: completion)
    }
}

/// Independent writers allow FFmpeg to open its inputs in order without blocking capture.
private final class MediaFIFO {
    let url: URL
    private let queue = DispatchQueue(label: "macino.tv.fifo", qos: .userInitiated)
    private let lock = NSLock()
    private var fd: Int32 = -1
    private var stopped = false
    private var pending = 0
    var onFailure: ((String) -> Void)?
    init(url: URL) { self.url = url }
    var isConnected: Bool { lock.lock(); defer { lock.unlock() }; return fd >= 0 && !stopped }
    func prepare() -> Bool { mkfifo(url.path, mode_t(S_IRUSR | S_IWUSR)) == 0 }
    func connect() {
        queue.async { [self] in
            let deadline = Date().addingTimeInterval(30)
            while Date() < deadline {
                lock.lock(); let done = stopped; lock.unlock()
                if done { return }
                let descriptor = open(url.path, O_WRONLY | O_NONBLOCK)
                if descriptor >= 0 {
                    lock.lock(); if stopped { close(descriptor) } else { fd = descriptor }; lock.unlock()
                    return
                }
                if errno != ENXIO && errno != EINTR { break }
                Thread.sleep(forTimeInterval: 0.05)
            }
            lock.lock(); let done = stopped; lock.unlock()
            if !done { onFailure?("macino couldn't connect the media stream to FFmpeg.") }
        }
    }
    func send(_ data: Data) {
        lock.lock()
        guard !stopped, fd >= 0 else { lock.unlock(); return }
        if pending >= 5 { lock.unlock(); onFailure?("The encoder can't keep up with screen capture."); return }
        pending += 1; lock.unlock()
        queue.async { [self] in
            defer { lock.lock(); pending -= 1; lock.unlock() }
            var offset = 0
            let ok = data.withUnsafeBytes { raw -> Bool in
                guard let base = raw.baseAddress else { return false }
                while offset < raw.count {
                    lock.lock(); let descriptor = fd; let done = stopped; lock.unlock()
                    if done || descriptor < 0 { return false }
                    let n = write(descriptor, base.advanced(by: offset), raw.count - offset)
                    if n > 0 { offset += n; continue }
                    if errno == EINTR { continue }
                    if errno == EAGAIN || errno == EWOULDBLOCK {
                        var item = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
                        if poll(&item, 1, 200) > 0 { continue }
                    }
                    return false
                }
                return true
            }
            lock.lock(); let done = stopped; lock.unlock()
            if !ok && !done { onFailure?("The media connection to FFmpeg stopped.") }
        }
    }
    func stop(completion: @escaping () -> Void) {
        lock.lock(); stopped = true; lock.unlock()
        queue.async { [self] in
            lock.lock(); let descriptor = fd; fd = -1; lock.unlock()
            if descriptor >= 0 { close(descriptor) }
            try? FileManager.default.removeItem(at: url)
            completion()
        }
    }
}
