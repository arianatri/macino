import Foundation
import Darwin

/// Direct HTTP for the discovered TV. System internet proxies must not handle
/// UPnP requests to a local renderer.
enum LANHTTP {
    static func request(_ url: URL, method: String = "GET", headers: [String: String] = [:],
                        body: Data = Data(), timeout: Int = 10, action: String = "request") throws -> Data {
        guard url.scheme?.lowercased() == "http", let host = url.host,
              let port = UInt16(exactly: url.port ?? 80), port > 0 else {
            throw DLNAError.network("The TV supplied an invalid HTTP address.")
        }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &address.sin_addr) == 1 else {
            throw DLNAError.network("The TV's address isn't a valid IPv4 address.")
        }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw DLNAError.network("Couldn't open a local network connection.") }
        defer { close(fd) }
        var timeoutValue = timeval(tv_sec: timeout, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeoutValue, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeoutValue, socklen_t(MemoryLayout<timeval>.size))
        var noSignal: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
            throw DLNAError.network("Couldn't configure the local network connection.")
        }
        let connected = withUnsafePointer(to: &address) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if connected != 0 {
            guard errno == EINPROGRESS else { throw socketError() }
            var pollFD = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            guard poll(&pollFD, 1, Int32(timeout * 1000)) > 0 else {
                throw DLNAError.network("The TV didn't respond in time. Check the local network connection.")
            }
            var error: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) == 0 else { throw socketError() }
            if error != 0 { throw socketError(error) }
        }
        guard fcntl(fd, F_SETFL, flags) == 0 else { throw socketError() }
        let path = url.path.isEmpty ? "/" : (URLComponents(url: url, resolvingAgainstBaseURL: true)?.percentEncodedPath ?? url.path)
        let query = url.query.map { "?\($0)" } ?? ""
        var head = "\(method) \(path)\(query) HTTP/1.1\r\nHost: \(host):\(port)\r\nConnection: close\r\n"
        for (key, value) in headers { head += "\(key): \(value)\r\n" }
        if !body.isEmpty { head += "Content-Length: \(body.count)\r\n" }
        head += "\r\n"
        var request = Data(head.utf8); request.append(body)
        try request.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < raw.count {
                let n = send(fd, base.advanced(by: sent), raw.count - sent, 0)
                guard n > 0 else { throw socketError() }
                sent += n
            }
        }
        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while response.count < 2 * 1024 * 1024 {
            let n = recv(fd, &buffer, buffer.count, 0)
            if n == 0 { break }
            guard n > 0 else { throw socketError() }
            response.append(contentsOf: buffer[..<n])
            if let separator = response.range(of: Data("\r\n\r\n".utf8)),
               let header = String(data: response[..<separator.lowerBound], encoding: .utf8),
               let length = rxFirst(header, #"(?im)^Content-Length:\s*(\d+)"#).flatMap(Int.init),
               response.count - separator.upperBound >= length { break }
        }
        guard let separator = response.range(of: Data("\r\n\r\n".utf8)),
              let statusLine = String(data: response[..<separator.lowerBound], encoding: .utf8)?.components(separatedBy: "\r\n").first,
              let status = statusLine.split(separator: " ").dropFirst().first.flatMap({ Int($0) }) else {
            throw DLNAError.network("The TV returned an invalid HTTP response.")
        }
        let payload = Data(response[separator.upperBound...])
        guard (200..<300).contains(status) else {
            let code = Int(rxFirst(String(decoding: payload, as: UTF8.self), #"<errorCode>(\d+)</errorCode>"#) ?? "") ?? status
            if method == "GET" { throw DLNAError.network("The TV returned HTTP \(status) while reading its settings.") }
            throw DLNAError.http(code, action)
        }
        return payload
    }

    private static func socketError(_ code: Int32 = errno) -> DLNAError {
        .network("Couldn't reach the TV on the local network: \(String(cString: strerror(code))).")
    }
}
