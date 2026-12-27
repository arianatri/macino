//
//  StreamHub.swift — one persistent ffmpeg encoder feeding a byte-addressed
//  ring buffer that many HTTP readers can join at an exact offset.
//
//  Why byte-addressed? Picky TV players reconnect mid-stream and ask for a
//  specific byte offset. Serving them *anything else* (e.g. the newest data)
//  makes playback jump forward and the audio crackle. Requests for bytes that
//  do not exist yet block until the encoder has produced them.
//
//  MirrorCast for macOS · Powered by Greenstein.Design
//

import Foundation
import Darwin

private final class EncoderDiagnostics {
    private let group = DispatchGroup()
    private let lock = NSLock()
    private var bytes = Data()
    init() { group.enter() }
    func append(_ data: Data) {
        lock.lock(); defer { lock.unlock() }
        bytes.append(data)
        if bytes.count > 4096 { bytes.removeFirst(bytes.count - 4096) }
    }
    func finish() { group.leave() }
    func wait() { _ = group.wait(timeout: .now() + 1) }
    var message: String {
        lock.lock(); defer { lock.unlock() }
        return String(decoding: bytes, as: UTF8.self).split(separator: "\n").last.map(String.init) ?? ""
    }
}

final class StreamHub {

    static let chunkSize = 64 * 1024
    static let ringChunks = 768                       // ≈ 48 MiB history
    static let maxRingBytes = 48 * 1024 * 1024
    static let burstBytes = 320 * chunkSize           // ≈ 20 MiB head start

    private let condition = NSCondition()
    private let workerGroup = DispatchGroup()
    private var ring: [(offset: Int, data: Data)] = []
    private var ringBytes = 0
    private var producedTotal = 0
    private var stopping = false
    private var process: Process?

    private let ffmpeg: URL
    private let arguments: [String]

    /// Called when the encoder dies repeatedly (e.g. missing screen permission).
    var onEncoderFailure: ((String) -> Void)?

    var total: Int {
        condition.lock(); defer { condition.unlock() }
        return producedTotal
    }

    init(ffmpeg: URL, arguments: [String]) {
        self.ffmpeg = ffmpeg
        self.arguments = arguments
    }

    // MARK: Lifecycle

    func start() {
        condition.lock()
        guard !stopping else { condition.unlock(); return }
        workerGroup.enter(); condition.unlock()
        let t = Thread { [self] in
            defer { workerGroup.leave() }
            pump()
        }
        t.name = "MirrorCast.Encoder"
        t.stackSize = 512 * 1024
        t.start()
    }

    func stop(completion: @escaping () -> Void = {}) {
        condition.lock()
        stopping = true
        let child = process
        process = nil
        // Readers wake below and cannot take any more references to these blocks.
        ring.removeAll(keepingCapacity: false)
        ringBytes = 0
        condition.broadcast()
        condition.unlock()
        if let child, child.isRunning {
            child.terminate()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
                if child.isRunning { kill(child.processIdentifier, SIGKILL) }
            }
        }
        workerGroup.notify(queue: .global(qos: .utility), execute: completion)
    }

    /// Blocks until `bytes` have been produced (or the timeout expires).
    @discardableResult
    func waitForBuffer(bytes: Int, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if total >= bytes { return true }
            condition.lock(); let stopped = stopping; condition.unlock()
            if stopped { return false }
            Thread.sleep(forTimeInterval: 0.25)
        }
        return total >= bytes
    }

    // MARK: Producer

    private func pump() {
        do {
            condition.lock(); let done = stopping; condition.unlock()
            if done { return }

            let proc = Process()
            proc.executableURL = ffmpeg
            proc.arguments = arguments
            let out = Pipe()
            let errors = Pipe()
            proc.standardOutput = out
            proc.standardError = errors
            let diagnostics = EncoderDiagnostics()
            do { try proc.run() } catch {
                onEncoderFailure?("Couldn't start FFmpeg: \(error.localizedDescription)")
                return
            }
            condition.lock()
            if stopping {
                condition.unlock()
                if proc.isRunning {
                    proc.terminate()
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
                        if proc.isRunning { kill(proc.processIdentifier, SIGKILL) }
                    }
                }
                proc.waitUntilExit()
                return
            }
            process = proc
            condition.unlock()
            DispatchQueue.global(qos: .utility).async {
                let handle = errors.fileHandleForReading
                while true {
                    let data = handle.availableData
                    if data.isEmpty { break }
                    diagnostics.append(data)
                }
                diagnostics.finish()
            }
            let handle = out.fileHandleForReading

            while true {
                let data = handle.availableData
                if data.isEmpty { break }
                condition.lock()
                if stopping { condition.unlock(); break }
                ring.append((offset: producedTotal, data: data))
                ringBytes += data.count
                producedTotal += data.count
                while ring.count > Self.ringChunks || ringBytes > Self.maxRingBytes {
                    ringBytes -= ring.removeFirst().data.count
                }
                condition.broadcast()
                condition.unlock()
            }

            if proc.isRunning { proc.terminate() }
            proc.waitUntilExit()
            diagnostics.wait()
            condition.lock(); let stoppingNow = stopping; process = nil; condition.unlock()
            if stoppingNow { return }
            let detail = diagnostics.message
            onEncoderFailure?(detail.isEmpty ? "The video encoder stopped. Check Screen Recording access and try again."
                : "The video encoder stopped: \(detail)")
        }
    }

    // MARK: Consumer

    /// Streams from `wantByte` (or from a burst position when unknown/stale).
    /// `onBase` reports the absolute offset a fresh session starts at, so the
    /// caller can map the client's file offsets onto hub offsets.
    func stream(from wantByte: Int?,
                onBase: ((Int) -> Void)?,
                write: (Data) throws -> Void) rethrows {
        var position: Int
        condition.lock()
        let oldest = ring.first?.offset ?? producedTotal
        if let want = wantByte, want >= oldest {
            position = want                       // exact resume (may be in the future)
        } else if wantByte != nil {
            position = oldest                     // stale: continue with what we still have
        } else {
            position = max(oldest, producedTotal - Self.burstBytes)
            onBase?(position)
        }
        condition.unlock()

        while true {
            var pending: [Data] = []
            condition.lock()
            while producedTotal <= position && !stopping {
                condition.wait(until: Date().addingTimeInterval(5))
            }
            if stopping { condition.unlock(); return }
            let first = ring.first?.offset ?? producedTotal
            if position < first { position = first }
            for entry in ring where entry.offset + entry.data.count > position {
                if entry.offset >= position {
                    pending.append(entry.data)
                } else {
                    pending.append(entry.data.subdata(in: (position - entry.offset)..<entry.data.count))
                }
            }
            position = producedTotal
            condition.unlock()

            for block in pending { try write(block) }
        }
    }

    /// Newest `count` bytes — used to answer small bounded probe requests.
    func tail(_ count: Int) -> Data {
        condition.lock(); defer { condition.unlock() }
        var collected = Data()
        for entry in ring.reversed() {
            collected = entry.data + collected
            if collected.count >= count { break }
        }
        if collected.count >= count {
            return collected.suffix(count)
        }
        // Not enough material yet: pad with an MPEG padding packet.
        var padded = Data([0x00, 0x00, 0x01, 0xBE])
        let padLength = max(0, count - collected.count - 6)
        padded.append(UInt8((padLength >> 8) & 0xFF))
        padded.append(UInt8(padLength & 0xFF))
        padded.append(Data(repeating: 0xFF, count: padLength))
        padded.append(collected)
        return padded.prefix(count)
    }
}
