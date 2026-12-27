import Foundation
import Darwin
verifyFrameRates()

// Run with Scripts/verify-streaming-cleanup.sh. No screen permission or TV is needed.
let hub = StreamHub(ffmpeg: URL(fileURLWithPath: "/bin/cat"), arguments: ["/dev/zero"])
hub.start()
precondition(hub.waitForBuffer(bytes: 52 * 1024 * 1024, timeout: 15), "Encoder did not fill the ring")
precondition(hub.tail(128).allSatisfy { $0 == 0 })

let server = HTTPStreamServer(port: 18790, hub: hub)
try server.start()
let client = socket(AF_INET, SOCK_STREAM, 0)
precondition(client >= 0)
var address = sockaddr_in()
address.sin_family = sa_family_t(AF_INET)
address.sin_port = UInt16(18790).bigEndian
address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
let connected = withUnsafePointer(to: &address) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        connect(client, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
    }
}
precondition(connected == 0)
let done = DispatchGroup()
done.enter(); server.stop { done.leave() }
done.enter(); hub.stop { done.leave() }
precondition(done.wait(timeout: .now() + 8) == .success, "Streaming workers did not stop")
close(client)
precondition(hub.tail(128).prefix(4).elementsEqual([0, 0, 1, 0xBE]), "Ring was not cleared")
print("Streaming cleanup passed")
