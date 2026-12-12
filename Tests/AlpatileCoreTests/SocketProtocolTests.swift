import Foundation
import Darwin
import Testing
@testable import AlpatileCore

struct SocketProtocolTests {
    private func makePair() -> (Int32, Int32) {
        var fds: [Int32] = [0, 0]
        let res = socketpair(AF_UNIX, SOCK_STREAM, 0, &fds)
        #expect(res == 0)
        return (fds[0], fds[1])
    }

    private func makeTempSocketPath() throws -> (dir: URL, path: String) {
        // Keep the path under the sockaddr_un.sun_path limit.
        let shortID = String(UUID().uuidString.prefix(8))
        let dir = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("at-sock-\(shortID)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (dir, dir.appendingPathComponent("s.sock").path)
    }

    private func startServer(path: String, handler: @escaping @Sendable (Int32) -> Void) -> Int32 {
        let serverFd = socket(AF_UNIX, SOCK_STREAM, 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutablePointer(to: &addr.sun_path) { p in
            let ptr = UnsafeMutableRawPointer(p).assumingMemoryBound(to: UInt8.self)
            for i in 0..<bytes.count { ptr[i] = bytes[i] }
            ptr[bytes.count] = 0
        }
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        _ = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(serverFd, $0, len) }
        }
        _ = listen(serverFd, 4)
        DispatchQueue.global().async {
            let clientFd = accept(serverFd, nil, nil)
            if clientFd >= 0 {
                handler(clientFd)
                close(clientFd)
            }
        }
        return serverFd
    }

    @Test func writeAllWritesEverythingAcrossShortWrites() throws {
        let (a, b) = makePair()
        defer { close(a); close(b) }

        // Larger than the socket buffer, so write() must be short at least once.
        let payload = [UInt8](repeating: 0x41, count: 1_000_000)
        let reader = DispatchQueue.global()
        let received = LockedBox<Int>(0)
        let done = DispatchSemaphore(value: 0)
        reader.async {
            var buf = [UInt8](repeating: 0, count: 65536)
            while true {
                let n = read(b, &buf, buf.count)
                if n <= 0 { break }
                received.value += n
            }
            done.signal()
        }

        #expect(SocketProtocol.writeAll(fd: a, data: payload))
        shutdown(a, SHUT_WR)
        done.wait()
        #expect(received.value == payload.count)
    }

    @Test func writeAllReturnsFalseWhenPeerClosed() {
        let (a, b) = makePair()
        var one: Int32 = 1
        setsockopt(a, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        close(b)
        defer { close(a) }
        #expect(SocketProtocol.writeAll(fd: a, data: [UInt8](repeating: 1, count: 1024)) == false)
    }

    @Test func readRequestStopsAtNewline() {
        let (a, b) = makePair()
        defer { close(a); close(b) }
        SocketProtocol.configureConnection(fd: b, receiveTimeoutSeconds: 1)
        _ = SocketProtocol.writeAll(fd: a, data: Array("query windows\n".utf8))
        #expect(SocketProtocol.readRequest(fd: b) == .data(Array("query windows\n".utf8)))
    }

    @Test func readRequestReturnsDataOnEOFWithoutNewline() {
        let (a, b) = makePair()
        defer { close(b) }
        SocketProtocol.configureConnection(fd: b, receiveTimeoutSeconds: 1)
        _ = SocketProtocol.writeAll(fd: a, data: Array("focus left".utf8))
        close(a)
        #expect(SocketProtocol.readRequest(fd: b) == .data(Array("focus left".utf8)))
    }

    @Test func readRequestTimesOutOnSilentClient() {
        let (a, b) = makePair()
        defer { close(a); close(b) }
        SocketProtocol.configureConnection(fd: b, receiveTimeoutSeconds: 1)
        let start = Date()
        #expect(SocketProtocol.readRequest(fd: b) == .timedOut)
        #expect(Date().timeIntervalSince(start) < 5)
    }

    @Test func readRequestCapsAtMaxBytes() {
        let (a, b) = makePair()
        defer { close(a); close(b) }
        SocketProtocol.configureConnection(fd: b, receiveTimeoutSeconds: 1)
        _ = SocketProtocol.writeAll(fd: a, data: [UInt8](repeating: 0x61, count: 6_000))
        guard case .data(let bytes) = SocketProtocol.readRequest(fd: b) else {
            Issue.record("expected data")
            return
        }
        #expect(bytes.count == SocketProtocol.maxRequestBytes)
    }

    @Test func sendClientCommandRoundTripsLargeResponse() throws {
        let (dir, path) = try makeTempSocketPath()
        defer { try? FileManager.default.removeItem(at: dir) }

        let big = "OK " + String(repeating: "x", count: 500_000)
        let serverFd = startServer(path: path) { clientFd in
            SocketProtocol.configureConnection(fd: clientFd, receiveTimeoutSeconds: 1)
            guard case .data(let req) = SocketProtocol.readRequest(fd: clientFd), !req.isEmpty else { return }
            _ = SocketProtocol.writeAll(fd: clientFd, data: Array((big + "\n").utf8))
        }
        defer { close(serverFd) }

        let result = SocketProtocol.sendClientCommand("query windows", path: path)
        #expect(result.success)
        #expect(result.message == big)
    }
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T
    init(_ value: T) { _value = value }
    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return _value }
        set { lock.lock(); defer { lock.unlock() }; _value = newValue }
    }
}
