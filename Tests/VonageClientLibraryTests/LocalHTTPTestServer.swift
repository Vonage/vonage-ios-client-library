//
//  LocalHTTPTestServer.swift
//
//  A minimal, local-only TCP server used by tests to exercise the SDK's real socket path
//  (NWConnection) rather than calling its internal parsing helpers directly. Binds to
//  127.0.0.1 on an OS-assigned ephemeral port. Not for production use.
//

import Darwin
import Foundation

final class LocalHTTPTestServer {
    enum ServerError: Error {
        case socketCreationFailed
        case bindFailed
        case listenFailed
        case portLookupFailed
    }

    private var listenSocket: Int32 = -1
    private let acceptQueue = DispatchQueue(label: "LocalHTTPTestServer.accept")

    /// Starts listening on 127.0.0.1 and returns the ephemeral port the OS assigned.
    func start() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ServerError.socketCreationFailed }

        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0 // ask the OS for a free ephemeral port
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        let bindResult = withUnsafePointer(to: &addr) { pointer -> Int32 in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                bind(fd, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else { close(fd); throw ServerError.bindFailed }
        guard listen(fd, 1) == 0 else { close(fd); throw ServerError.listenFailed }

        var boundAddr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &boundAddr) { pointer -> Int32 in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                getsockname(fd, sockaddrPointer, &len)
            }
        }
        guard nameResult == 0 else { close(fd); throw ServerError.portLookupFailed }

        listenSocket = fd
        return UInt16(bigEndian: boundAddr.sin_port)
    }

    /// Accepts exactly one connection on a background queue and hands the accepted socket to
    /// `handler`. `handler` owns the socket: it must write whatever response it wants and close
    /// it when done. A 2 second receive timeout is set on the accepted socket so a client that
    /// never sends anything can't hang the server thread.
    func acceptOnce(handler: @escaping (Int32) -> Void) {
        let fd = listenSocket
        acceptQueue.async {
            let clientFd = accept(fd, nil, nil)
            guard clientFd >= 0 else { return }
            var receiveTimeout = timeval(tv_sec: 2, tv_usec: 0)
            setsockopt(clientFd, SOL_SOCKET, SO_RCVTIMEO, &receiveTimeout, socklen_t(MemoryLayout<timeval>.size))
            handler(clientFd)
        }
    }

    /// Closes the listening socket. Safe to call more than once.
    func stop() {
        if listenSocket >= 0 {
            close(listenSocket)
            listenSocket = -1
        }
    }
}

/// Writes every byte of `data` to `fd`, looping over short/partial writes.
func writeAll(_ fd: Int32, _ data: Data) {
    data.withUnsafeBytes { (rawBuffer: UnsafeRawBufferPointer) in
        guard let base = rawBuffer.bindMemory(to: UInt8.self).baseAddress else { return }
        var offset = 0
        while offset < data.count {
            let written = write(fd, base + offset, data.count - offset)
            if written <= 0 { break }
            offset += written
        }
    }
}

/// Reads and discards bytes from `fd` until the full HTTP request header is seen (terminated by
/// "\r\n\r\n"). A real HTTP server reads the request before responding; skipping this step
/// leaves the SDK's GET request sitting unread in the kernel's receive buffer, and closing a
/// socket with unread data queued causes BSD to send a TCP RST instead of a clean FIN -- which
/// races with and can clobber the deliberate response this test is trying to send. Bounded by
/// `maxBytes` and the accepted socket's receive timeout so a missing/malformed request can't hang.
func readRequestHeader(_ fd: Int32, maxBytes: Int = 8192) {
    var buffer = Data()
    var chunk = [UInt8](repeating: 0, count: 1024)
    let terminator = Data("\r\n\r\n".utf8)
    while buffer.count < maxBytes {
        let n = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, 1024) }
        if n <= 0 { break }
        buffer.append(contentsOf: chunk[0..<n])
        if buffer.range(of: terminator) != nil { break }
    }
}
