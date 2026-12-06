import Foundation
import Darwin
import Testing
@testable import AlpatileCore

struct SocketProtocolTests {
    private func makeTempDir() throws -> URL {
        // Keep path well under macOS sockaddr_un.sun_path limit (103 bytes).
        let shortID = String(UUID().uuidString.prefix(8))
        let dir = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("at-sp-\(shortID)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Thread-safe holder for what the fake server received from the client.
    private final class Received: @unchecked Sendable {
        private let lock = NSLock()
        private var value = ""
        let done = DispatchSemaphore(value: 0)

        func set(_ newValue: String) {
            lock.lock()
            value = newValue
            lock.unlock()
        }

        func get() -> String {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    /// Starts a one-shot AF_UNIX server at `path` that reads one line, replies with `response`, then closes.
    /// The socket is already listening when this returns, so a client may connect immediately.
    private func startFakeServer(path: String, response: String) throws -> (listenFd: Int32, received: Received) {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(fd >= 0)

        var addr = try SocketProtocol.makeAddr(path: path)
        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        try #require(bindRes == 0)
        try #require(listen(fd, 1) == 0)

        let received = Received()
        DispatchQueue.global().async {
            defer { received.done.signal() }
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            defer { close(client) }

            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 1024)
            while !data.contains(UInt8(ascii: "\n")) {
                let n = read(client, &buffer, buffer.count)
                if n <= 0 { break }
                data.append(buffer, count: n)
            }
            received.set(String(data: data, encoding: .utf8) ?? "")

            let bytes = Array(response.utf8)
            _ = bytes.withUnsafeBytes { write(client, $0.baseAddress, $0.count) }
        }
        return (fd, received)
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
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("s.sock").path

        let server = try startFakeServer(path: path, response: "OK pong\n")
        defer { shutdown(server.listenFd, SHUT_RDWR); close(server.listenFd) }

        let result = SocketProtocol.sendClientCommand("ping", path: path)
        #expect(server.received.done.wait(timeout: .now() + 5) == .success, "fake server did not finish")

        #expect(result.success)
        #expect(result.message == "OK pong")
        #expect(server.received.get() == "ping\n")
    }

    @Test func sendClientCommandReportsFailureForErrorResponse() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("s.sock").path

        let server = try startFakeServer(path: path, response: "ERROR: nope\n")
        defer { shutdown(server.listenFd, SHUT_RDWR); close(server.listenFd) }

        let result = SocketProtocol.sendClientCommand("window --maximize\n", path: path)
        #expect(server.received.done.wait(timeout: .now() + 5) == .success, "fake server did not finish")

        #expect(!result.success)
        #expect(result.message == "ERROR: nope")
        // A trailing newline in the input must not be doubled.
        #expect(server.received.get() == "window --maximize\n")
    }

    @Test func sendClientCommandFailsWhenNoDaemonListening() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("missing.sock").path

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
