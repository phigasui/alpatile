import Foundation

public struct SocketPathError: Error, Equatable, CustomStringConvertible, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}

public struct SocketProtocol {
    public static let defaultPath = "/tmp/alpatile.sock"

    public static var maxSocketPathUTF8Bytes: Int {
        MemoryLayout.size(ofValue: sockaddr_un().sun_path) - 1
    }

    public static func socketPath(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        if let custom = environment["ALPATILE_SOCKET"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !custom.isEmpty {
            return custom
        }
        return defaultPath
    }

    public static var socketPath: String {
        socketPath()
    }

    public static func validateSocketPath(_ path: String) -> String? {
        let byteCount = path.utf8.count
        guard byteCount > 0 else {
            return "Socket path must not be empty"
        }
        guard byteCount <= maxSocketPathUTF8Bytes else {
            return "Socket path is too long (\(byteCount) bytes; max \(maxSocketPathUTF8Bytes) bytes): \(path)"
        }
        return nil
    }

    /// Builds a `sockaddr_un` for `path`, throwing `SocketPathError` if the path is empty or too long.
    public static func makeAddr(path: String) throws -> sockaddr_un {
        if let validationError = validateSocketPath(path) {
            throw SocketPathError(validationError)
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)

        let pathBytes = Array(path.utf8)
        withUnsafeMutablePointer(to: &addr.sun_path) { sunPathPtr in
            let ptr = UnsafeMutableRawPointer(sunPathPtr).assumingMemoryBound(to: UInt8.self)
            for i in 0..<pathBytes.count {
                ptr[i] = pathBytes[i]
            }
            ptr[pathBytes.count] = 0
        }
        return addr
    }

    /// Maximum request size the daemon accepts (one command line).
    public static let maxRequestBytes = 4096

    /// Writes all of `data` to `fd`, retrying on EINTR and continuing after short writes.
    /// Returns false if the peer is gone or another write error occurs.
    public static func writeAll(fd: Int32, data: [UInt8]) -> Bool {
        var offset = 0
        while offset < data.count {
            let n = data.withUnsafeBytes { rawBuf -> Int in
                guard let base = rawBuf.baseAddress else { return 0 }
                return write(fd, base + offset, rawBuf.count - offset)
            }
            if n < 0 {
                if errno == EINTR { continue }
                return false
            }
            if n == 0 { return false }
            offset += n
        }
        return true
    }

    public enum ReadRequestResult: Equatable {
        case data([UInt8])
        case timedOut
        case failed
    }

    /// Reads one request from `fd`: until a read chunk contains a newline, EOF, or `maxBytes` bytes, whichever comes first.
    /// (Like the previous single-read behaviour, bytes after the newline in the same chunk are kept.)
    /// Relies on SO_RCVTIMEO being set on `fd`; a timeout yields `.timedOut`.
    public static func readRequest(fd: Int32, maxBytes: Int = maxRequestBytes) -> ReadRequestResult {
        var collected = [UInt8]()
        var buffer = [UInt8](repeating: 0, count: maxBytes)
        while collected.count < maxBytes {
            let n = read(fd, &buffer, maxBytes - collected.count)
            if n < 0 {
                let err = errno
                if err == EINTR { continue }
                if err == EAGAIN || err == EWOULDBLOCK { return .timedOut }
                return .failed
            }
            if n == 0 { break }
            collected.append(contentsOf: buffer[0..<n])
            if buffer[0..<n].contains(UInt8(ascii: "\n")) { break }
        }
        return .data(collected)
    }

    /// Sets receive/send timeouts and suppresses SIGPIPE for a connected socket.
    public static func configureConnection(fd: Int32, receiveTimeoutSeconds: Int) {
        var tv = timeval(tv_sec: receiveTimeoutSeconds, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        // A client that never reads the response must not block the daemon's write forever.
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    }

    public static func sendClientCommand(_ commandLine: String, path: String = socketPath) -> (success: Bool, message: String) {
        var addr: sockaddr_un
        do {
            addr = try makeAddr(path: path)
        } catch {
            return (false, "\(error)")
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            return (false, "Failed to create UNIX domain socket")
        }
        defer { close(fd) }
        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        let connectRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockAddrPtr in
                connect(fd, sockAddrPtr, addrLen)
            }
        }

        guard connectRes == 0 else {
            return (false, "Could not connect to alpatiled daemon at \(path). Is it running?")
        }

        let payload = commandLine.hasSuffix("\n") ? commandLine : commandLine + "\n"
        guard writeAll(fd: fd, data: Array(payload.utf8)) else {
            return (false, "Failed to send command to daemon")
        }

        var responseData = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 { break }
            responseData.append(buffer, count: n)
        }

        let response = String(data: responseData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if response.isEmpty {
            return (false, "No response from alpatiled at \(path)")
        }
        let isSuccess = response.hasPrefix("OK")
        return (isSuccess, response)
    }
}
