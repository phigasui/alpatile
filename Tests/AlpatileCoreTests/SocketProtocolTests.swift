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

    private func makeTempSocketPath(fileName: String = "s.sock") throws -> (dir: URL, path: String) {
        // Keep path well under macOS sockaddr_un.sun_path limit (103 bytes).
        let shortID = String(UUID().uuidString.prefix(8))
        let dir = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("at-sock-\(shortID)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (dir, dir.appendingPathComponent(fileName).path)
    }

    /// Starts a one-shot AF_UNIX server at `path`, runs `handler` with the accepted client fd, then closes it.
    /// The socket is already listening when this returns, so a client may connect immediately.
    private func startServer(
        path: String,
        handler: @escaping @Sendable (Int32) -> Void
    ) throws -> (listenFd: Int32, done: DispatchSemaphore) {
        let serverFd = socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(serverFd >= 0)
        var listening = false
        defer {
            if !listening {
                close(serverFd)
            }
        }

        var addr = try SocketProtocol.makeAddr(path: path)
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bindRes = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(serverFd, $0, len) }
        }
        try #require(bindRes == 0)
        try #require(listen(serverFd, 4) == 0)
        listening = true

        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            defer { done.signal() }
            let clientFd = accept(serverFd, nil, nil)
            if clientFd >= 0 {
                defer { close(clientFd) }
                handler(clientFd)
            }
        }
        return (serverFd, done)
    }

    /// Starts a one-shot AF_UNIX server at `path` that reads one request, replies with `response`, then closes.
    private func startResponseServer(
        path: String,
        response: String
    ) throws -> (listenFd: Int32, received: LockedBox<String>, done: DispatchSemaphore) {
        let received = LockedBox("")
        let server = try startServer(path: path) { clientFd in
            SocketProtocol.configureConnection(fd: clientFd, receiveTimeoutSeconds: 1)
            if case .data(let req) = SocketProtocol.readRequest(fd: clientFd) {
                received.value = String(decoding: req, as: UTF8.self)
            }
            _ = SocketProtocol.writeAll(fd: clientFd, data: Array(response.utf8))
        }
        return (server.listenFd, received, server.done)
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
        #expect(done.wait(timeout: .now() + 5) == .success, "reader did not finish")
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
        let server = try startServer(path: path) { clientFd in
            SocketProtocol.configureConnection(fd: clientFd, receiveTimeoutSeconds: 1)
            guard case .data(let req) = SocketProtocol.readRequest(fd: clientFd), !req.isEmpty else { return }
            _ = SocketProtocol.writeAll(fd: clientFd, data: Array((big + "\n").utf8))
        }
        defer { shutdown(server.listenFd, SHUT_RDWR); close(server.listenFd) }

        let result = SocketProtocol.sendClientCommand("query windows", path: path)
        #expect(server.done.wait(timeout: .now() + 5) == .success, "fake server did not finish")
        #expect(result.success)
        #expect(result.message == big)
    }

    @Test func makeAddrRejectsEmptyAndTooLongPaths() {
        #expect(throws: SocketPathError.self) { try SocketProtocol.makeAddr(path: "") }

        let tooLong = String(repeating: "a", count: SocketProtocol.maxSocketPathUTF8Bytes + 1)
        #expect(throws: SocketPathError.self) { try SocketProtocol.makeAddr(path: tooLong) }

        let maxLen = String(repeating: "a", count: SocketProtocol.maxSocketPathUTF8Bytes)
        #expect(throws: Never.self) { try SocketProtocol.makeAddr(path: maxLen) }
    }

    @Test func makeAddrFillsFamilyAndNulTerminatedPath() throws {
        let addr = try SocketProtocol.makeAddr(path: "/tmp/x.sock")
        #expect(addr.sun_family == sa_family_t(AF_UNIX))
        var sunPath = addr.sun_path
        let capacity = MemoryLayout.size(ofValue: sunPath)
        let stored = withUnsafePointer(to: &sunPath) {
            $0.withMemoryRebound(to: CChar.self, capacity: capacity) {
                String(cString: $0)
            }
        }
        #expect(stored == "/tmp/x.sock")
    }

    @Test func sendClientCommandReportsSuccessForOKResponse() throws {
        let (dir, path) = try makeTempSocketPath()
        defer { try? FileManager.default.removeItem(at: dir) }

        let server = try startResponseServer(path: path, response: "OK pong\n")
        defer { shutdown(server.listenFd, SHUT_RDWR); close(server.listenFd) }

        let result = SocketProtocol.sendClientCommand("ping", path: path)
        #expect(server.done.wait(timeout: .now() + 5) == .success, "fake server did not finish")

        #expect(result.success)
        #expect(result.message == "OK pong")
        #expect(server.received.value == "ping\n")
    }

    @Test func sendClientCommandReportsFailureForErrorResponse() throws {
        let (dir, path) = try makeTempSocketPath()
        defer { try? FileManager.default.removeItem(at: dir) }

        let server = try startResponseServer(path: path, response: "ERROR: nope\n")
        defer { shutdown(server.listenFd, SHUT_RDWR); close(server.listenFd) }

        let result = SocketProtocol.sendClientCommand("window --maximize\n", path: path)
        #expect(server.done.wait(timeout: .now() + 5) == .success, "fake server did not finish")

        #expect(!result.success)
        #expect(result.message == "ERROR: nope")
        // A trailing newline in the input must not be doubled.
        #expect(server.received.value == "window --maximize\n")
    }

    @Test func sendClientCommandFailsWhenNoDaemonListening() throws {
        let (dir, path) = try makeTempSocketPath(fileName: "missing.sock")
        defer { try? FileManager.default.removeItem(at: dir) }

        let result = SocketProtocol.sendClientCommand("ping", path: path)
        #expect(!result.success)
        #expect(result.message.contains("Could not connect"))
    }

    @Test func sendClientCommandRejectsInvalidPath() {
        let result = SocketProtocol.sendClientCommand("ping", path: "")
        #expect(!result.success)
        #expect(result.message.contains("must not be empty"))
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
